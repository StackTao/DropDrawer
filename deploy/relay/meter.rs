//! Compiled inside iroh-relay's server module by Dockerfile.metered.
//! Count inbound datagram payloads by authenticated sender. No payloads,
//! destinations or network addresses reach the metering thread.
use std::{
    collections::BTreeMap,
    fs, io,
    path::Path,
    sync::{Mutex, OnceLock},
    time::Duration,
};

use iroh_base::EndpointId;
use time::OffsetDateTime;

type Pending = BTreeMap<(i32, u8, EndpointId), u64>;
static PENDING: OnceLock<Mutex<Pending>> = OnceLock::new();

pub(super) fn record(node: EndpointId, bytes: u64) {
    let pending = PENDING.get_or_init(|| {
        std::thread::spawn(|| {
            loop {
                std::thread::sleep(Duration::from_secs(10));
                let mut batch = {
                    let mut guard = PENDING
                        .get()
                        .unwrap()
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    std::mem::take(&mut *guard)
                };
                while let Some(&(year, month, _)) = batch.keys().next() {
                    let mut delta = BTreeMap::new();
                    batch.retain(|&(y, m, node), n| {
                        if (y, m) == (year, month) {
                            delta.insert(node.to_string(), *n);
                            false
                        } else {
                            true
                        }
                    });
                    let root = std::env::var_os("DROPDRAWER_RELAY_USAGE_DIR")
                        .unwrap_or_else(|| "/usage".into());
                    let name = Path::new(&root).join(format!("{year}-{month:02}.json"));
                    while let Err(err) = flush(&name, &delta) {
                        tracing::warn!("cannot write relay counters: {err}");
                        std::thread::sleep(Duration::from_secs(10));
                    }
                }
            }
        });
        Mutex::new(Pending::new())
    });
    let now = OffsetDateTime::now_utc();
    let key = (now.year(), now.month() as u8, node);
    let mut guard = pending.lock().unwrap_or_else(|e| e.into_inner());
    *guard.entry(key).or_default() += bytes;
}

fn flush(file: &Path, delta: &BTreeMap<String, u64>) -> io::Result<()> {
    let mut totals: BTreeMap<String, u64> = match fs::read(file) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(e) if e.kind() == io::ErrorKind::NotFound => BTreeMap::new(),
        Err(e) => return Err(e),
    };
    for (id, n) in delta {
        let total = totals.entry(id.clone()).or_default();
        *total = total.saturating_add(*n);
    }
    let staging = file.with_extension("tmp");
    fs::write(&staging, serde_json::to_vec(&totals)?)?;
    fs::rename(staging, file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshots_survive_restarts_and_do_not_overwrite_bad_input() {
        let dir = std::env::temp_dir().join(format!("relay-meter-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("2026-12.json");
        flush(&path, &BTreeMap::from([("a".into(), 5)])).unwrap();
        flush(&path, &BTreeMap::from([("a".into(), 3), ("b".into(), 2)])).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), r#"{"a":8,"b":2}"#);
        fs::write(&path, "invalid").unwrap();
        assert!(flush(&path, &BTreeMap::new()).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "invalid");
        fs::remove_dir_all(dir).unwrap();
    }
}
