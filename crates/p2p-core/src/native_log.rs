//! A small log file for the P2P core inside apps: warnings, errors and panics
//! from any thread go to `<dir>/p2p.log`, next to the app's own log, so the
//! app's "Export diagnostics" can include them. Nothing is sent anywhere.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

const FILE_NAME: &str = "p2p.log";
/// Size at which the file is moved to `p2p.log.1` (one old file is kept).
pub const MAX_BYTES: u64 = 512 * 1024;

static PATH: OnceLock<PathBuf> = OnceLock::new();
static WRITE: Mutex<()> = Mutex::new(());

/// Starts logging into `dir`. Only the first call takes effect, so restarting
/// the node keeps one hook and one subscriber.
pub fn init(dir: &Path) -> io::Result<()> {
    if PATH.get().is_some() {
        return Ok(());
    }
    fs::create_dir_all(dir)?;
    let path = dir.join(FILE_NAME);
    if PATH.set(path).is_err() {
        return Ok(());
    }
    install_panic_hook();
    // The host may already have a subscriber (tests, the server); keep it.
    let _ = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("warn,dropdrawer_p2p=info"))
        .with_ansi(false)
        .with_target(true)
        .with_writer(|| LogSink)
        .try_init();
    Ok(())
}

fn install_panic_hook() {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let line = panic_line("p2p", "native panic");
        if let Some(path) = PATH.get() {
            let _ = append(path, &line, MAX_BYTES);
        }
        previous(info);
    }));
}

/// One log line for a panic, with the time and the thread it happened on.
pub fn panic_line(thread: &str, message: &str) -> String {
    let message = message.replace('\n', " | ");
    format!("{} PANIC [{thread}] {message}\n", chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true))
}

/// Appends `text`, first moving a file that would grow past `max_bytes` aside.
pub fn append(path: &Path, text: &str, max_bytes: u64) -> io::Result<()> {
    let _guard = WRITE.lock().unwrap_or_else(|p| p.into_inner());
    if fs::metadata(path).map(|m| m.len() + text.len() as u64 > max_bytes).unwrap_or(false) {
        let mut old = path.as_os_str().to_owned();
        old.push(".1");
        fs::rename(path, PathBuf::from(old))?;
    }
    OpenOptions::new().create(true).append(true).open(path)?.write_all(text.as_bytes())
}

struct LogSink;

impl Write for LogSink {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if let Some(path) = PATH.get() {
            let text = String::from_utf8_lossy(buf);
            let lower = text.to_ascii_lowercase();
            let sensitive = text.contains(['/', '\\', '?'])
                || ["bearer ", "token", "password", "secret", "passcode", "key="]
                    .iter().any(|key| lower.contains(key));
            if sensitive {
                let level = if text.contains("ERROR") { "ERROR" } else { "WARN" };
                let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
                append(path, &format!("{now} {level} p2p <redacted>\n"), MAX_BYTES)?;
            } else {
                append(path, &text, MAX_BYTES)?;
            }
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rotates_into_one_previous_file() {
        let dir = std::env::temp_dir().join(format!("p2p-log-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(FILE_NAME);
        for i in 0..20 {
            append(&path, &format!("line {i} {}\n", "x".repeat(20)), 200).unwrap();
        }
        let current = fs::read_to_string(&path).unwrap();
        let previous = fs::read_to_string(dir.join("p2p.log.1")).unwrap();
        assert!(current.contains("line 19"));
        assert!(current.len() <= 200 && previous.len() <= 200);
        assert!(!dir.join("p2p.log.1.1").exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn panic_lines_stay_on_one_line() {
        let line = panic_line("tokio-worker", "boom\nat src/lib.rs:1");
        assert!(line.contains(" PANIC [tokio-worker] boom | at src/lib.rs:1"));
        assert_eq!(line.matches('\n').count(), 1);
    }
}
