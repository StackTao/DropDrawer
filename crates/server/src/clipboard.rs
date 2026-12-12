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
pub fn relay(state: &AppState, user_id: &str, device: &str, text: &str) -> bool {
    if text.is_empty() || text.len() > MAX_BYTES {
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
    state.broadcast_user_except(
        user_id,
        device,
        WsEvent::ClipboardChanged {
            text: text.to_string(),
            from_device_id: device.to_string(),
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
