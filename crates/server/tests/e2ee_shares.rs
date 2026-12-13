//! Share links to end-to-end encrypted items (docs/E2EE.md §4.4): the link
//! carries wrapped content keys for its items, the public page gets only
//! those (never the account-wrapped copy), and paths that would lose the
//! link's `#k=` key or hand plaintext to someone else are closed.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

const WRAPPED: usize = 60;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("e2ee-shares.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn send(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Body) -> (StatusCode, Vec<u8>) {
    let mut req = Request::builder().method(method).uri(uri).header("x-forwarded-for", "203.0.113.9");
    if let Some(token) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let resp = app.clone().oneshot(req.header(header::CONTENT_TYPE, "application/json").body(body).unwrap()).await.unwrap();
    let status = resp.status();
    (status, axum::body::to_bytes(resp.into_body(), 1 << 22).await.unwrap().to_vec())
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let body = body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty);
    let (status, bytes) = send(app, method, uri, token, body).await;
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

fn key(byte: u8, len: usize) -> String {
    STANDARD.encode(vec![byte; len])
}

async fn register_device(app: &Router) -> (String, String) {
    let (_, user) = call(app, "POST", "/api/auth/register", None, Some(json!({"username": "alice", "password": "test-password"}))).await;
    let token = user["token"].as_str().unwrap().to_string();
    let (_, dev) = call(app, "POST", "/api/devices", Some(&token), Some(json!({"name": "Mac", "platform": "macos"}))).await;
    let device = dev["id"].as_str().unwrap().to_string();
    (token, device)
}

/// An account with encryption on, its device, an encrypted file of `plain`
/// bytes uploaded as ciphertext, and an encrypted text.
async fn setup(app: &Router) -> (String, String, String, u64) {
    let (token, device) = register_device(app).await;
    let enable = json!({"device_id": device, "public_key": key(1, 32), "wrapped_account_key": key(2, 80), "recovery_wrapped_key": key(3, WRAPPED)});
    assert_eq!(call(app, "POST", "/api/e2ee/enable", Some(&token), Some(enable)).await.0, StatusCode::OK);

    let plain = 5000u64;
    let size = 17 + plain + 16;
    let record = |plain: u64| json!({"scheme": "dde1", "chunk_size": 1048576, "key_epoch": 1, "wrapped_key": key(8, WRAPPED), "key_id": "c1", "plain_size": plain});
    let file = json!({"device_id": device, "kind": "file", "name": "plan.pdf", "size": size, "transfer_mode": "cloud_cached", "encryption": record(plain)});
    let (status, file) = call(app, "POST", "/api/drawer/items", Some(&token), Some(file)).await;
    assert_eq!(status, StatusCode::OK, "{file}");
    let file_id = file["id"].as_str().unwrap().to_string();
    let (status, _) = send(app, "PUT", &format!("/api/drawer/items/{file_id}/upload"), Some(&token), Body::from(vec![9u8; size as usize])).await;
    assert_eq!(status, StatusCode::OK);

    let sealed_text = STANDARD.encode([b"DDE1".as_slice(), &[0u8; 34]].concat());
    let text = json!({"device_id": device, "kind": "text", "name": "Text", "size": 17 + 5 + 16, "text_content": sealed_text,
        "transfer_mode": "cloud_cached", "encryption": record(5)});
    let (status, text) = call(app, "POST", "/api/drawer/items", Some(&token), Some(text)).await;
    assert_eq!(status, StatusCode::OK, "{text}");
    (token, file_id, text["id"].as_str().unwrap().to_string(), plain)
}

#[tokio::test]
async fn links_to_encrypted_items_carry_only_share_wrapped_keys() {
    let (app, _state, _tmp) = server();
    let (token, file, text, plain) = setup(&app).await;
    let ids = json!([file, text]);
    let keys = |items: Value| json!({"item_ids": ids, "e2ee": {"key_id": "s7Kq2LmZ", "items": items}});

    // Every encrypted item needs its key, and only those items.
    let missing = json!({"item_ids": ids});
    assert_eq!(call(&app, "POST", "/api/shares", Some(&token), Some(missing)).await.0, StatusCode::BAD_REQUEST);
    let partial = keys(json!({ &file: key(4, WRAPPED) }));
    assert_eq!(call(&app, "POST", "/api/shares", Some(&token), Some(partial)).await.0, StatusCode::BAD_REQUEST);
    let short = keys(json!({ &file: key(4, 32), &text: key(5, WRAPPED) }));
    assert_eq!(call(&app, "POST", "/api/shares", Some(&token), Some(short)).await.0, StatusCode::BAD_REQUEST);

    let (status, share) = call(&app, "POST", "/api/shares", Some(&token), Some(keys(json!({ &file: key(4, WRAPPED), &text: key(5, WRAPPED) })))).await;
    assert_eq!(status, StatusCode::OK, "{share}");
    assert_eq!(share["e2ee_key_id"], "s7Kq2LmZ");
    assert_eq!(share["item_size"], plain + 5);
    let code = share["code"].as_str().unwrap().to_string();
    let (_, listed) = call(&app, "GET", "/api/shares", Some(&token), None).await;
    assert_eq!(listed[0]["e2ee_key_id"], "s7Kq2LmZ");

    // The page sees plaintext sizes, the stored size and the share-wrapped
    // key, never the copy wrapped by the account key.
    let (status, raw) = send(&app, "GET", &format!("/api/s/{code}/meta"), None, Body::empty()).await;
    assert_eq!(status, StatusCode::OK);
    let body = String::from_utf8(raw).unwrap();
    assert!(!body.contains(&key(8, WRAPPED)), "{body}");
    let meta: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(meta["size"], plain + 5);
    let item = meta["items"].as_array().unwrap().iter().find(|i| i["id"] == file.as_str()).unwrap();
    assert_eq!(item["size"], plain);
    assert_eq!(item["encryption"]["stored_size"], 17 + plain + 16);
    assert_eq!(item["encryption"]["chunk_size"], 1048576);
    assert_eq!(item["encryption"]["key_id"], "s7Kq2LmZ");
    assert_eq!(item["encryption"]["wrapped_key"], key(4, WRAPPED));
    let note = meta["items"].as_array().unwrap().iter().find(|i| i["id"] == text.as_str()).unwrap();
    assert!(note["text_content"].as_str().unwrap().starts_with("RERFMQ"), "sealed text passes through");

    // The download is the ciphertext.
    let (status, bytes) = send(&app, "GET", &format!("/api/s/{code}/download?item_id={file}"), None, Body::empty()).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(bytes.len() as u64, 17 + plain + 16);

    // A pickup code would lead to the page without `#k=`.
    let (status, _) = call(&app, "POST", &format!("/api/shares/{code}/pickup-code"), Some(&token), None).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn plain_links_stay_as_they_were() {
    let (app, _state, _tmp) = server();
    let (token, device) = register_device(&app).await;
    let item = json!({"device_id": device, "kind": "text", "name": "hi", "size": 2, "text_content": "hi", "transfer_mode": "cloud_cached"});
    let (_, item) = call(&app, "POST", "/api/drawer/items", Some(&token), Some(item)).await;
    let id = item["id"].as_str().unwrap();
    // An item created before encryption was enabled stays shareable.
    let enable = json!({"device_id": device, "public_key": key(1, 32), "wrapped_account_key": key(2, 80), "recovery_wrapped_key": key(3, WRAPPED)});
    assert_eq!(call(&app, "POST", "/api/e2ee/enable", Some(&token), Some(enable)).await.0, StatusCode::OK);
    // Keys for a link without encrypted items are a client mistake.
    let keyed = json!({"item_ids": [id], "e2ee": {"key_id": "s1", "items": { id: key(4, WRAPPED) }}});
    assert_eq!(call(&app, "POST", "/api/shares", Some(&token), Some(keyed)).await.0, StatusCode::BAD_REQUEST);
    let (status, share) = call(&app, "POST", "/api/shares", Some(&token), Some(json!({"item_ids": [id]}))).await;
    assert_eq!(status, StatusCode::OK);
    assert!(share.get("e2ee_key_id").is_none());
    let code = share["code"].as_str().unwrap();
    let (status, _) = call(&app, "POST", &format!("/api/shares/{code}/pickup-code"), Some(&token), None).await;
    assert_eq!(status, StatusCode::OK);
}
