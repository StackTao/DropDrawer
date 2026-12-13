//! Telling an account about things that happened elsewhere: a share was
//! downloaded, or one of its devices finished sending an item to another.

use std::sync::Arc;
use std::time::{Duration, Instant};

use dashmap::mapref::entry::Entry;
use protocol::{DrawerItemKind, WsEvent};

use crate::state::AppState;

/// At most one push per share in this window; WebSocket events always go out.
const PUSH_EVERY: Duration = Duration::from_secs(30 * 60);
/// Remembered shares before the memory is reset (a reset can repeat one alert).
const MAX_REMEMBERED: usize = 50_000;

/// Call after a download of `code` was counted. Announces it once per new
/// count, so a page that is charged again for the same visit stays quiet.
pub fn share_counted(state: &Arc<AppState>, code: &str) {
    let Ok(Some(share)) = state.db.get_share_link(code) else {
        return;
    };
    if state.share_counts_seen.len() > MAX_REMEMBERED {
        state.share_counts_seen.clear();
        state.share_pushes.clear();
    }
    let count = share.download_count;
    let fresh = match state.share_counts_seen.entry(code.to_string()) {
        Entry::Occupied(mut seen) if *seen.get() < count => {
            seen.insert(count);
            true
        }
        Entry::Occupied(_) => false,
        Entry::Vacant(seen) => {
            seen.insert(count);
            true
        }
    };
    if !fresh {
        return;
    }
    let items = state
        .db
        .get_share_link_items(code, &share.item_id)
        .unwrap_or_default();
    // The title or a file name; text items are named after their content.
    let name = share.title.clone().or_else(|| {
        items
            .iter()
            .find(|i| i.kind == DrawerItemKind::File)
            .filter(|i| i.encryption_record().is_none_or(|e| e.sealed_name.is_none()))
            .map(|i| i.name.clone())
    });
    state.broadcast_user(
        &share.user_id,
        WsEvent::ShareDownloaded {
            code: code.to_string(),
            name: name.clone(),
            download_count: share.download_count,
            max_downloads: share.max_downloads,
        },
    );
    let recently = state
        .share_pushes
        .get(code)
        .is_some_and(|at| at.elapsed() < PUSH_EVERY);
    if !recently {
        state.share_pushes.insert(code.to_string(), Instant::now());
        crate::push::notify_share_downloaded(state, &share.user_id, &share.item_id, name);
    }
}

/// `from_device` reports that it delivered `item_id`; the account's other
/// devices are told. Unknown items and items of other accounts are ignored.
pub fn item_delivered(
    state: &AppState,
    user_id: &str,
    from_device: &str,
    item_id: &str,
    recipient_node_id: Option<&str>,
) {
    if !matches!(state.db.get_drawer_item(item_id, user_id), Ok(Some(_))) {
        return;
    }
    let to_device_id = recipient_node_id.and_then(|node| {
        state
            .db
            .list_devices(user_id)
            .ok()?
            .into_iter()
            .find(|d| d.iroh_node_id.as_deref() == Some(node))
            .map(|d| d.id)
    });
    state.broadcast_user_except(
        user_id,
        from_device,
        WsEvent::ItemDelivered {
            item_id: item_id.to_string(),
            from_device_id: from_device.to_string(),
            to_device_id,
        },
    );
}
