//! Pending "sign in by QR code" requests. A new device starts one and shows a
//! QR code (or a 6-digit code); a signed-in device approves it; the new device
//! then collects a session once. Requests live in memory for two minutes, so a
//! restart simply expires them and no session token is ever stored.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use rand::{Rng, rngs::OsRng};
use sha2::{Digest, Sha256};
use uuid::Uuid;

pub const DEFAULT_LIFETIME: Duration = Duration::from_secs(120);
/// Pending requests kept at once; also keeps the 6-digit space sparse.
pub const MAX_PENDING: usize = 1024;

/// How the approving device names the request: the QR link or the short code.
pub enum Target<'a> {
    Link { id: Uuid, approve_key: &'a str },
    Code(&'a str),
}

#[derive(Debug, Clone)]
pub struct Started {
    pub id: Uuid,
    pub poll_key: String,
    pub approve_key: String,
    pub code: String,
    pub expires_in: Duration,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairInfo {
    pub device_name: String,
    pub platform: String,
    pub expires_in: Duration,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Poll {
    Pending,
    /// The approving account; the request is gone after this.
    Approved(String),
    Gone,
}

struct Request {
    poll_hash: [u8; 32],
    approve_key: String,
    code: String,
    device_name: String,
    platform: String,
    started: Instant,
    approved_by: Option<String>,
}

pub struct PairingStore {
    requests: Mutex<HashMap<Uuid, Request>>,
    lifetime_ms: AtomicU64,
}

impl Default for PairingStore {
    fn default() -> Self {
        Self {
            requests: Mutex::new(HashMap::new()),
            lifetime_ms: AtomicU64::new(DEFAULT_LIFETIME.as_millis() as u64),
        }
    }
}

fn digest(secret: &str) -> [u8; 32] {
    Sha256::digest(secret.as_bytes()).into()
}

impl PairingStore {
    fn lifetime(&self) -> Duration {
        Duration::from_millis(self.lifetime_ms.load(Ordering::Relaxed))
    }

    /// For tests: how long new and existing requests stay valid.
    pub fn set_lifetime(&self, lifetime: Duration) {
        self.lifetime_ms
            .store(lifetime.as_millis() as u64, Ordering::Relaxed);
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<Uuid, Request>> {
        let mut map = self.requests.lock().unwrap_or_else(|p| p.into_inner());
        let lifetime = self.lifetime();
        map.retain(|_, r| r.started.elapsed() < lifetime);
        map
    }

    /// Opens a request; `None` when too many are pending.
    pub fn start(&self, device_name: &str, platform: &str) -> Option<Started> {
        let mut map = self.lock();
        if map.len() >= MAX_PENDING {
            return None;
        }
        let code = loop {
            let candidate = format!("{:06}", OsRng.gen_range(0..1_000_000u32));
            if !map.values().any(|r| r.code == candidate) {
                break candidate;
            }
        };
        let id = Uuid::new_v4();
        let poll_key = crate::google_login::random_secret();
        let approve_key = crate::google_login::random_secret();
        map.insert(
            id,
            Request {
                poll_hash: digest(&poll_key),
                approve_key: approve_key.clone(),
                code: code.clone(),
                device_name: device_name.to_string(),
                platform: platform.to_string(),
                started: Instant::now(),
                approved_by: None,
            },
        );
        Some(Started {
            id,
            poll_key,
            approve_key,
            code,
            expires_in: self.lifetime(),
        })
    }

    fn find<'m>(map: &'m mut HashMap<Uuid, Request>, target: &Target) -> Option<&'m mut Request> {
        let found = match target {
            Target::Link { id, approve_key } => map
                .get_mut(id)
                .filter(|r| digest(&r.approve_key) == digest(approve_key)),
            Target::Code(code) => map.values_mut().find(|r| r.code == *code),
        };
        // An approved request is no longer open to anyone.
        found.filter(|r| r.approved_by.is_none())
    }

    /// The device asking to sign in, for the approval screen.
    pub fn inspect(&self, target: &Target) -> Option<PairInfo> {
        let lifetime = self.lifetime();
        let mut map = self.lock();
        Self::find(&mut map, target).map(|r| PairInfo {
            device_name: r.device_name.clone(),
            platform: r.platform.clone(),
            expires_in: lifetime.saturating_sub(r.started.elapsed()),
        })
    }

    /// Lets the new device into `user_id`'s account. `false` when there is no
    /// open request (unknown, expired, or already approved).
    pub fn approve(&self, target: &Target, user_id: &str) -> bool {
        let mut map = self.lock();
        match Self::find(&mut map, target) {
            Some(request) => {
                request.approved_by = Some(user_id.to_string());
                true
            }
            None => false,
        }
    }

    pub fn poll(&self, id: Uuid, poll_key: &str) -> Poll {
        let mut map = self.lock();
        let Some(request) = map.get(&id).filter(|r| r.poll_hash == digest(poll_key)) else {
            return Poll::Gone;
        };
        match request.approved_by.clone() {
            None => Poll::Pending,
            Some(user) => {
                map.remove(&id);
                Poll::Approved(user)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_are_unique_and_the_pool_is_bounded() {
        let store = PairingStore::default();
        let mut codes = std::collections::HashSet::new();
        for _ in 0..MAX_PENDING {
            assert!(codes.insert(store.start("d", "ios").unwrap().code));
        }
        assert!(store.start("d", "ios").is_none());
    }

    #[test]
    fn a_session_is_collected_once() {
        let store = PairingStore::default();
        let s = store.start("Mac", "macos").unwrap();
        assert_eq!(store.poll(s.id, &s.poll_key), Poll::Pending);
        assert!(store.approve(&Target::Code(&s.code), "u1"));
        assert_eq!(store.poll(s.id, "wrong"), Poll::Gone);
        assert_eq!(store.poll(s.id, &s.poll_key), Poll::Approved("u1".into()));
        assert_eq!(store.poll(s.id, &s.poll_key), Poll::Gone);
    }
}
