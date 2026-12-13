//! E2EE phase 4 (docs/E2EE.md §3, §4.2–4.5): encrypted file names, clipboard
//! texts only in encrypted form, and replacing the account key.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use dropdrawer_server::{clipboard, db::Database, routes::build_router, state::AppState};
use protocol::WsEvent;
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::sync::mpsc;
use tower::ServiceExt;

const WRAPPED: usize = 60;
const SEALED: usize = 80;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("e2ee-rotation.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let mut req = Request::builder().method(method).uri(uri).header(header::CONTENT_TYPE, "application/json");
    if let Some(token) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let body = body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty);
    let resp = app.clone().oneshot(req.body(body).unwrap()).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 22).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

fn key(byte: u8, len: usize) -> String {
    STANDARD.encode(vec![byte; len])
}

fn sealed(len: usize) -> String {
    STANDARD.encode([b"DDE1".as_slice(), &vec![0u8; len]].concat())
}

struct Account {
    token: String,
    user: String,
    devices: Vec<String>,
}

/// Alice with encryption on and three devices holding the account key.
async fn account(app: &Router) -> Account {
    let (_, user) = call(app, "POST", "/api/auth/register", None, Some(json!({"username": "alice", "password": "test-password"}))).await;
    let token = user["token"].as_str().unwrap().to_string();
    let mut devices = Vec::new();
    for name in ["Mac", "Phone", "Old laptop"] {
        let (_, dev) = call(app, "POST", "/api/devices", Some(&token), Some(json!({"name": name, "platform": "macos"}))).await;
        devices.push(dev["id"].as_str().unwrap().to_string());
    }
    let enable = json!({"device_id": devices[0], "public_key": key(1, 32), "wrapped_account_key": key(2, SEALED), "recovery_wrapped_key": key(3, WRAPPED)});
    assert_eq!(call(app, "POST", "/api/e2ee/enable", Some(&token), Some(enable)).await.0, StatusCode::OK);
    for (i, device) in devices.iter().enumerate().skip(1) {
        let approve = json!({"public_key": key(10 + i as u8, 32), "wrapped_account_key": key(20 + i as u8, SEALED)});
        let (status, body) = call(app, "PUT", &format!("/api/e2ee/devices/{device}"), Some(&token), Some(approve)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    let user_id = user["user"]["id"].as_str().unwrap().to_string();
    Account { token, user: user_id, devices }
}

fn record(epoch: i64, name: Option<String>) -> Value {
    json!({"scheme": "dde1", "chunk_size": 1048576, "key_epoch": epoch, "wrapped_key": key(8, WRAPPED),
        "key_id": "c1", "plain_size": 10, "sealed_name": name})
}

async fn encrypted_file(app: &Router, a: &Account, epoch: i64, name: Option<String>) -> (StatusCode, Value) {
    let item = json!({"device_id": a.devices[0], "kind": "file", "name": "Tax return 2026.pdf", "mime_type": "application/pdf",
        "size": 17 + 10 + 16, "transfer_mode": "cloud_cached", "encryption": record(epoch, name)});
    call(app, "POST", "/api/drawer/items", Some(&a.token), Some(item)).await
}

#[tokio::test]
async fn encrypted_names_never_reach_the_server() {
    let (app, _state, _tmp) = server();
    let a = account(&app).await;
    let (status, item) = encrypted_file(&app, &a, 1, Some(sealed(40))).await;
    assert_eq!(status, StatusCode::OK, "{item}");
    assert_eq!(item["name"], protocol::SEALED_FILE_NAME);
    assert!(item["mime_type"].is_null());
    assert_eq!(item["encryption"]["sealed_name"], sealed(40));
    let (_, listed) = call(&app, "GET", "/api/drawer/items", Some(&a.token), None).await;
    assert!(!listed.to_string().contains("Tax return"), "{listed}");

    let (status, _) = encrypted_file(&app, &a, 1, Some(STANDARD.encode("Tax return.pdf"))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "a plain name passed off as sealed");

    // The share page gets the sealed name and rebuilds the title itself.
    let id = item["id"].as_str().unwrap();
    let keys = json!({"key_id": "s1", "items": { id: key(4, WRAPPED) }});
    let (status, share) = call(&app, "POST", "/api/shares", Some(&a.token), Some(json!({"item_ids": [id], "e2ee": keys}))).await;
    assert_eq!(status, StatusCode::OK, "{share}");
    assert_eq!(share["e2ee_key_epoch"], 1);
    assert_eq!(share["titled"], false, "clients show the opened name instead");
    let (_, titled) = call(&app, "POST", "/api/shares", Some(&a.token),
        Some(json!({"item_ids": [id], "title": "Q3", "e2ee": {"key_id": "s9", "items": { id: key(4, WRAPPED) }}}))).await;
    assert_eq!(titled["titled"], true, "{titled}");
    let (_, links) = call(&app, "GET", "/api/shares", Some(&a.token), None).await;
    let listed: Vec<_> = links.as_array().unwrap().iter().map(|l| (l["item_name"].as_str().unwrap(), l["titled"].as_bool().unwrap())).collect();
    assert!(listed.contains(&("encrypted", false)) && listed.contains(&("Q3", true)), "{links}");
    let (_, meta) = call(&app, "GET", &format!("/api/s/{}/meta", share["code"].as_str().unwrap()), None, None).await;
    assert_eq!(meta["titled"], false);
    assert_eq!(meta["items"][0]["encryption"]["sealed_name"], sealed(40));
}

fn listen(state: &AppState, user: &str, device: &str) -> mpsc::Receiver<WsEvent> {
    let (tx, rx) = mpsc::channel(16);
    state.connections.insert((user.to_string(), device.to_string()), tx.into());
    rx
}

#[tokio::test]
async fn encrypted_accounts_reject_plain_personal_items() {
    let (app, _state, _tmp) = server();
    let a = account(&app).await;
    let plain = json!({"device_id": a.devices[0], "kind": "text", "name": "test",
        "size": 4, "text_content": "test", "transfer_mode": "cloud_cached"});
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&a.token), Some(plain)).await.0, StatusCode::CONFLICT);
}

#[tokio::test]
async fn an_encrypted_account_syncs_only_encrypted_clipboard_texts() {
    let (app, state, _tmp) = server();
    let a = account(&app).await;
    let mut phone = listen(&state, &a.user, &a.devices[1]);
    let clip = STANDARD.encode([[7u8; 16].as_slice(), b"DDE1", &[0u8; 40]].concat());
    assert!(!clipboard::relay(&state, &a.user, &a.devices[0], "plain text", false));
    assert!(!clipboard::relay(&state, &a.user, &a.devices[0], "c2VjcmV0", true), "not salt ‖ DDE1");
    assert!(clipboard::relay(&state, &a.user, &a.devices[0], &clip, true));
    match phone.try_recv().unwrap() {
        WsEvent::ClipboardChanged { text, sealed, .. } => assert!(sealed && text == clip),
        other => panic!("{other:?}"),
    }
    assert!(phone.try_recv().is_err());
    // An account without encryption has nothing to open it with.
    let (_, bob) = call(&app, "POST", "/api/auth/register", None, Some(json!({"username": "bob", "password": "test-password"}))).await;
    let bob = bob["user"]["id"].as_str().unwrap();
    assert!(!clipboard::relay(&state, bob, "pc", &clip, true));
    assert!(clipboard::relay(&state, bob, "pc", "hello", false));
}

#[tokio::test]
async fn rotation_replaces_every_wrapped_key_at_once() {
    let (app, server_state, _tmp) = server();
    let a = account(&app).await;
    let mut items = Vec::new();
    for _ in 0..2 {
        let (_, item) = encrypted_file(&app, &a, 1, None).await;
        items.push(item["id"].as_str().unwrap().to_string());
    }
    let (_, old_share) = call(&app, "POST", "/api/shares", Some(&a.token),
        Some(json!({"item_ids": [items[0]], "e2ee": {"key_id": "s1", "items": { &items[0]: key(4, WRAPPED) }}}))).await;
    let (status, keys) = call(&app, "GET", "/api/e2ee/items", Some(&a.token), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(keys.as_array().unwrap().len(), 2);
    assert_eq!(keys[0]["key_id"], "c1");

    let rewrapped = |ids: &[String]| ids.iter().map(|id| (id.clone(), json!(key(9, WRAPPED)))).collect::<serde_json::Map<_, _>>();
    // Keep the Mac and the phone; the old laptop loses the key.
    let body = |epoch: i64, items: serde_json::Map<String, Value>, devices: Value| json!({
        "expected_epoch": epoch, "recovery_wrapped_key": key(30, WRAPPED), "rotation_proof": key(31, 32),
        "devices": devices, "items": items,
    });
    let keep = json!({ &a.devices[0]: key(40, SEALED), &a.devices[1]: key(41, SEALED) });
    let rotate = |b: Value| call(&app, "POST", "/api/e2ee/rotate", Some(&a.token), Some(b));
    assert_eq!(rotate(body(2, rewrapped(&items), keep.clone())).await.0, StatusCode::CONFLICT, "stale epoch");
    assert_eq!(rotate(body(1, rewrapped(&items[..1]), keep.clone())).await.0, StatusCode::CONFLICT, "an item left out");
    assert_eq!(rotate(body(1, rewrapped(&items), json!({"nope": key(40, SEALED)}))).await.0, StatusCode::NOT_FOUND);
    assert_eq!(rotate(body(1, rewrapped(&items), json!({}))).await.0, StatusCode::BAD_REQUEST);
    // Simulate a request already validated by the route but waiting for its INSERT.
    let mut pending = server_state.db.get_drawer_item(&items[0], &a.user).unwrap().unwrap();
    pending.id = "pending-at-rotation".into();
    let start = json!({"device_name": "Pending", "platform": "ios", "e2ee_public_key": key(4, 32)});
    let (_, pairing) = call(&app, "POST", "/api/auth/pair/start", None, Some(start)).await;
    let approval = json!({"id": pairing["id"], "approve_key": pairing["approve_key"],
        "e2ee_sealed_key": key(5, SEALED), "e2ee_key_epoch": 1});
    assert_eq!(call(&app, "POST", "/api/auth/pair/approve", Some(&a.token), Some(approval)).await.0, StatusCode::NO_CONTENT);
    let (status, state) = rotate(body(1, rewrapped(&items), keep)).await;
    assert_eq!(status, StatusCode::OK, "{state}");

    assert!(!server_state.db.create_drawer_item(&pending).unwrap());
    let poll = json!({"id": pairing["id"], "poll_key": pairing["poll_key"]});
    let (status, paired) = call(&app, "POST", "/api/auth/pair/poll", None, Some(poll)).await;
    assert_eq!(status, StatusCode::OK);
    assert!(paired.get("e2ee_sealed_key").is_none());

    assert_eq!(state["key_epoch"], 2);
    assert_eq!(state["recovery_wrapped_key"], key(30, WRAPPED));
    assert_eq!(state["rotation_proof"], key(31, 32));
    let devices = state["devices"].as_array().unwrap();
    assert_eq!(devices.len(), 2, "the old laptop is gone: {state}");
    assert!(devices.iter().all(|d| d["key_epoch"] == 2 && d["device_id"] != a.devices[2].as_str()));
    let (_, keys) = call(&app, "GET", "/api/e2ee/items", Some(&a.token), None).await;
    assert!(keys.as_array().unwrap().iter().all(|k| k["wrapped_key"] == key(9, WRAPPED) && k["key_id"] == "c1"));
    let (_, listed) = call(&app, "GET", "/api/drawer/items", Some(&a.token), None).await;
    assert!(listed.as_array().unwrap().iter().all(|i| i["encryption"]["key_epoch"] == 2));

    // What the old key made is refused from now on.
    assert_eq!(encrypted_file(&app, &a, 1, None).await.0, StatusCode::CONFLICT);
    let stale = json!({"public_key": key(12, 32), "wrapped_account_key": key(22, SEALED), "key_epoch": 1});
    let (status, _) = call(&app, "PUT", &format!("/api/e2ee/devices/{}", a.devices[2]), Some(&a.token), Some(stale)).await;
    assert_eq!(status, StatusCode::CONFLICT, "approving with the old key");
    // The old link still opens, but no device can rebuild its key.
    let (_, links) = call(&app, "GET", "/api/shares", Some(&a.token), None).await;
    let old = links.as_array().unwrap().iter().find(|l| l["code"] == old_share["code"]).unwrap();
    assert_eq!(old["e2ee_key_epoch"], 1);
    let (_, new_share) = call(&app, "POST", "/api/shares", Some(&a.token),
        Some(json!({"item_ids": [items[1]], "e2ee": {"key_id": "s2", "items": { &items[1]: key(4, WRAPPED) }}}))).await;
    assert_eq!(new_share["e2ee_key_epoch"], 2);
    let (_, links) = call(&app, "GET", "/api/shares", Some(&a.token), None).await;
    let new = links.as_array().unwrap().iter().find(|l| l["code"] == new_share["code"]).unwrap();
    assert_eq!(new["e2ee_key_epoch"], 2);
}
