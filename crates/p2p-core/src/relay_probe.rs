use super::{DROPDRAWER_ALPN, P2pPathKind, detect_path_kind, transfers::PROBE_CODE};
use iroh::{Endpoint, EndpointAddr, endpoint::Connection};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::Mutex;

// Bridge the gap until iroh's own periodic upgrade check (60s).
const PROBE_DELAYS_SECS: [u64; 3] = [6, 12, 24];
// A busy relay can delay even the auxiliary QUIC handshake.
const RELAY_PROBE_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const RELAY_PROBE_PATH_GRACE: Duration = Duration::from_secs(10);
const PATH_POLL_INTERVAL: Duration = Duration::from_millis(200);
const RELAY_PROBE_COOLDOWN: Duration = Duration::from_secs(10);

#[derive(Default)]
pub(super) struct ProbeSchedule {
    since: Option<Instant>,
    attempts: usize,
}

impl ProbeSchedule {
    pub(super) fn poll(&mut self, path: P2pPathKind, now: Instant, start: impl FnOnce() -> bool) {
        match path {
            P2pPathKind::Direct => *self = Self::default(),
            P2pPathKind::Unknown => self.since = None,
            P2pPathKind::Relay => {
                let Some(&delay) = PROBE_DELAYS_SECS.get(self.attempts) else {
                    return;
                };
                let since = self.since.get_or_insert(now);
                // Busy endpoints defer to a later path poll without spending an attempt.
                if now.duration_since(*since) >= Duration::from_secs(delay) && start() {
                    self.attempts += 1;
                    self.since = Some(now);
                }
            }
        }
    }
}

pub(super) struct RelayProbe {
    endpoint: Endpoint,
    last_probe: Arc<Mutex<Option<Instant>>>,
}

impl RelayProbe {
    pub(super) fn new(endpoint: Endpoint) -> Self {
        Self {
            endpoint,
            last_probe: Arc::default(),
        }
    }

    pub(super) fn try_start(&self, conn: &Connection, remote_addr: &EndpointAddr) -> bool {
        // Reserve the only probe slot before spawning, including the path grace period.
        let Ok(mut slot) = self.last_probe.clone().try_lock_owned() else {
            return false;
        };
        if slot.is_some_and(|last| last.elapsed() < RELAY_PROBE_COOLDOWN) {
            return false;
        }
        *slot = Some(Instant::now());

        let conn = conn.weak_handle();
        let endpoint = self.endpoint.clone();
        let target_addr = remote_addr.clone();
        tokio::spawn(async move {
            let _slot = slot;
            // Adding a connection prompts iroh to retry hole punching. It shares
            // discovered paths across connections to a peer, so the original
            // stream can migrate without a second file request.
            let mut auxiliary_conn: Option<Connection> = None;
            let retry = async {
                let connect = endpoint.connect(target_addr, DROPDRAWER_ALPN);
                if let Ok(Ok(auxiliary)) =
                    tokio::time::timeout(RELAY_PROBE_CONNECT_TIMEOUT, connect).await
                {
                    auxiliary_conn = Some(auxiliary);
                    tokio::time::sleep(RELAY_PROBE_PATH_GRACE).await;
                }
            };
            let wait_for_direct = async {
                while conn
                    .upgrade()
                    .is_some_and(|primary| detect_path_kind(&primary) != P2pPathKind::Direct)
                {
                    tokio::time::sleep(PATH_POLL_INTERVAL).await;
                }
            };
            tokio::select! {
                _ = conn.closed() => {}
                _ = wait_for_direct => {}
                _ = retry => {}
            }
            if let Some(auxiliary) = auxiliary_conn {
                auxiliary.close(PROBE_CODE.into(), b"relay probe done");
            }
        });
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use P2pPathKind::{Direct, Relay, Unknown};

    #[test]
    fn late_udp_recovery_gets_bounded_retries() {
        let start = Instant::now();
        let mut schedule = ProbeSchedule::default();
        let mut attempts = Vec::new();
        for t in 0..=120 {
            schedule.poll(Relay, start + Duration::from_secs(t), || {
                attempts.push(t);
                true
            });
        }
        assert_eq!(attempts, [6, 18, 42]);
    }

    #[test]
    fn direct_loss_rearms_and_contention_does_not_consume_a_retry() {
        let start = Instant::now();
        let mut schedule = ProbeSchedule::default();
        let mut attempts = Vec::new();
        for t in 0..=40 {
            let path = match t {
                0..=5 | 16..=19 => Direct,
                20 => Unknown,
                _ => Relay,
            };
            schedule.poll(path, start + Duration::from_secs(t), || {
                attempts.push(t);
                t != 27
            });
        }
        assert_eq!(attempts, [12, 27, 28, 40]);
    }
}
