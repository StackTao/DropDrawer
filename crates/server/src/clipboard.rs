//! Clipboard sync: text copied on one device is relayed to the account's
//! other connected devices. It is never stored, logged or pushed; devices that
//! are offline simply miss it.

use std::time::{Duration, Instant};

use dashmap::mapref::entry::Entry;
use protocol::WsEvent;

use crate::state::AppState;

/// Larger text belongs in the drawer, not the clipboard channel.
pub const MAX_BYTES: usize = 64 * 1024;
/// A device relays at most one clip in this interval.
const MIN_INTERVAL: Duration = Duration::from_millis(300);

/// Relays `text` from `device` to the account's other devices. Returns false
/// when it was dropped (empty, too large or too soon after the last one).
/// With end-to-end encryption on, only `sealed` texts are relayed
/// (docs/E2EE.md §4.5): a device without the key can't sync the clipboard.
pub fn relay(state: &AppState, user_id: &str, device: &str, text: &str, sealed: bool) -> bool {
    relay_to(state, user_id, device, text, sealed, &[])
}

pub fn relay_to(state: &AppState, user_id: &str, device: &str, text: &str, sealed: bool, targets: &[String]) -> bool {
    let well_formed = if sealed {
        crate::e2ee::is_sealed_clip(text, MAX_BYTES)
    } else {
        !text.is_empty() && text.len() <= MAX_BYTES
    };
    if !well_formed {
        return false;
    }
    let Ok(account) = state.db.e2ee_account(user_id) else { return false };
    if account.is_some() != sealed {
        return false;
    }
    let now = Instant::now();
    match state
        .clipboard_sent
        .entry((user_id.to_string(), device.to_string()))
    {
        Entry::Occupied(last) if now.duration_since(*last.get()) < MIN_INTERVAL => return false,
        Entry::Occupied(mut last) => {
            last.insert(now);
        }
        Entry::Vacant(last) => {
            last.insert(now);
        }
    }
    state.deliver(
        |key| key.0 == user_id && key.1 != device && (targets.is_empty() || targets.contains(&key.1)),
        &WsEvent::ClipboardChanged {
            text: text.to_string(),
            from_device_id: device.to_string(),
            sealed,
        },
    );
    true
}

/// Forgets a device's rate limit when it disconnects.
pub fn forget(state: &AppState, user_id: &str, device: &str) {
    state
        .clipboard_sent
        .remove(&(user_id.to_string(), device.to_string()));
}
