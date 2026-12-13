//! Clipboard text is relayed live to the account's other connected devices
//! and never stored.

use std::sync::Arc;

use dropdrawer_server::{clipboard, db::Database, state::AppState};
use protocol::WsEvent;
use tempfile::TempDir;
use tokio::sync::mpsc;

fn state() -> (Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("clip.db")).unwrap();
    (
        AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs")),
        tmp,
    )
}

fn listen(state: &AppState, user: &str, device: &str) -> mpsc::Receiver<WsEvent> {
    let (tx, rx) = mpsc::channel(16);
    state
        .connections
        .insert((user.to_string(), device.to_string()), tx.into());
    rx
}

fn drain(rx: &mut mpsc::Receiver<WsEvent>) -> Vec<WsEvent> {
    std::iter::from_fn(|| rx.try_recv().ok()).collect()
}

#[tokio::test]
async fn copied_text_reaches_the_other_devices_of_the_same_account_only() {
    let (state, _tmp) = state();
    let mut mac = listen(&state, "alice", "mac");
    let mut pc = listen(&state, "alice", "pc");
    let mut stranger = listen(&state, "bob", "pc");

    assert!(clipboard::relay(&state, "alice", "mac", "hello", false));
    let events = drain(&mut pc);
    let [
        WsEvent::ClipboardChanged {
            text,
            from_device_id,
            sealed: false,
        },
    ] = events.as_slice()
    else {
        panic!("expected one clipboard event, got {events:?}");
    };
    assert_eq!((text.as_str(), from_device_id.as_str()), ("hello", "mac"));
    assert!(drain(&mut mac).is_empty(), "the source already has it");
    assert!(drain(&mut stranger).is_empty());
}

#[tokio::test]
async fn empty_oversized_and_rapid_clips_are_dropped() {
    let (state, _tmp) = state();
    let mut pc = listen(&state, "alice", "pc");
    assert!(!clipboard::relay(&state, "alice", "mac", "", false));
    assert!(!clipboard::relay(
        &state,
        "alice",
        "mac",
        &"x".repeat(clipboard::MAX_BYTES + 1),
        false
    ));
    assert!(clipboard::relay(&state, "alice", "mac", "first", false));
    assert!(!clipboard::relay(&state, "alice", "mac", "too soon", false));
    assert!(clipboard::relay(
        &state,
        "alice",
        "phone",
        "another device is separate",
        false
    ));
    assert_eq!(drain(&mut pc).len(), 2);
}

#[tokio::test]
async fn selected_clipboard_devices_are_scoped_to_account_and_exclude_sender() {
    let (state, _tmp) = state();
    let mut mac = listen(&state, "alice", "mac");
    let mut pc = listen(&state, "alice", "pc");
    let mut phone = listen(&state, "alice", "phone");
    let mut stranger = listen(&state, "bob", "pc");
    let targets = ["pc".into(), "mac".into(), "pc".into()];
    assert!(clipboard::relay_to(&state, "alice", "mac", "hello", false, &targets));
    assert_eq!(drain(&mut pc).len(), 1);
    assert!(drain(&mut phone).is_empty());
    assert!(drain(&mut mac).is_empty());
    assert!(drain(&mut stranger).is_empty());
}
