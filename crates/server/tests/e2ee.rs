//! End-to-end encryption, server side (docs/E2EE.md §4): turning it on,
//! handing the account key to other devices (directly and while pairing),
//! and checking encrypted items. The server only sees wrapped keys.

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

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("e2ee.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let mut req = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-forwarded-for", "203.0.113.7");
    if let Some(token) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let body = body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty);
    let resp = app.clone().oneshot(req.body(body).unwrap()).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn register(app: &Router, name: &str) -> String {
    let (status, body) = call(app, "POST", "/api/auth/register", None, Some(json!({"username": name, "password": "test-password"}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().into()
}

async fn device(app: &Router, token: &str, name: &str) -> String {
    let (status, body) = call(app, "POST", "/api/devices", Some(token), Some(json!({"name": name, "platform": "macos"}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["id"].as_str().unwrap().into()
}

fn key(byte: u8, len: usize) -> String {
    STANDARD.encode(vec![byte; len])
}

const PUBLIC: usize = 32;
const SEALED: usize = 80;
const WRAPPED: usize = 60;

async fn enable(app: &Router, token: &str, device: &str) -> (StatusCode, Value) {
    let body = json!({
        "device_id": device,
        "public_key": key(1, PUBLIC),
        "wrapped_account_key": key(2, SEALED),
        "recovery_wrapped_key": key(3, WRAPPED),
    });
    call(app, "POST", "/api/e2ee/enable", Some(token), Some(body)).await
}

fn find<'a>(state: &'a Value, device: &str) -> &'a Value {
    state["devices"].as_array().unwrap().iter().find(|d| d["device_id"] == device).unwrap_or(&Value::Null)
}

#[tokio::test]
async fn devices_get_the_account_key_only_from_the_account() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let mac = device(&app, &alice, "Mac").await;
    let phone = device(&app, &alice, "Phone").await;
    let mallory = register(&app, "mallory").await;
    let mallory_mac = device(&app, &mallory, "Evil").await;

    let (status, off) = call(&app, "GET", "/api/e2ee/state", Some(&alice), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(off["enabled"], false);
    // A copy of the key before there is a key: refused.
    let early = json!({"public_key": key(4, PUBLIC), "wrapped_account_key": key(5, SEALED)});
    let uri = format!("/api/e2ee/devices/{phone}");
    assert_eq!(call(&app, "PUT", &uri, Some(&alice), Some(early)).await.0, StatusCode::CONFLICT);

    // Turning it on: shapes are checked, and only for one's own device.
    let bad = json!({"device_id": mac, "public_key": "short", "wrapped_account_key": key(2, SEALED), "recovery_wrapped_key": key(3, WRAPPED)});
    assert_eq!(call(&app, "POST", "/api/e2ee/enable", Some(&alice), Some(bad)).await.0, StatusCode::BAD_REQUEST);
    assert_eq!(enable(&app, &alice, &mallory_mac).await.0, StatusCode::NOT_FOUND);
    let (status, on) = enable(&app, &alice, &mac).await;
    assert_eq!(status, StatusCode::OK, "{on}");
    assert_eq!(on["enabled"], true);
    assert_eq!(on["key_epoch"], 1);
    assert_eq!(on["recovery_wrapped_key"], key(3, WRAPPED));
    assert_eq!(find(&on, &mac)["wrapped_account_key"], key(2, SEALED));
    assert_eq!(enable(&app, &alice, &mac).await.0, StatusCode::CONFLICT);
    // Mallory's account is untouched.
    assert_eq!(call(&app, "GET", "/api/e2ee/state", Some(&mallory), None).await.1["enabled"], false);

    // The phone asks for the key, the Mac hands it over.
    let ask = json!({"public_key": key(4, PUBLIC)});
    let (status, pending) = call(&app, "PUT", &uri, Some(&alice), Some(ask.clone())).await;
    assert_eq!(status, StatusCode::OK, "{pending}");
    assert_eq!(find(&pending, &phone)["wrapped_account_key"], Value::Null);
    let stale = json!({"public_key": key(9, PUBLIC), "wrapped_account_key": key(5, SEALED)});
    assert_eq!(call(&app, "PUT", &uri, Some(&alice), Some(stale)).await.0, StatusCode::CONFLICT);
    let grant = json!({"public_key": key(4, PUBLIC), "wrapped_account_key": key(5, SEALED)});
    let (_, granted) = call(&app, "PUT", &uri, Some(&alice), Some(grant)).await;
    assert_eq!(find(&granted, &phone)["wrapped_account_key"], key(5, SEALED));
    assert_eq!(find(&granted, &phone)["key_epoch"], 1);
    // Asking again with the same key keeps the copy; a new key drops it.
    let (_, same) = call(&app, "PUT", &uri, Some(&alice), Some(ask)).await;
    assert_eq!(find(&same, &phone)["wrapped_account_key"], key(5, SEALED));
    let (_, reset) = call(&app, "PUT", &uri, Some(&alice), Some(json!({"public_key": key(6, PUBLIC)}))).await;
    assert_eq!(find(&reset, &phone)["wrapped_account_key"], Value::Null);
    // Nobody else can write keys for Alice's devices.
    let theft = json!({"public_key": key(7, PUBLIC)});
    assert_eq!(call(&app, "PUT", &uri, Some(&mallory), Some(theft)).await.0, StatusCode::NOT_FOUND);
}

fn encrypted_item(device: &str, plain: u64, epoch: i64, size: u64) -> Value {
    json!({
        "device_id": device, "kind": "file", "name": "secret.pdf", "size": size,
        "transfer_mode": "cloud_cached",
        "encryption": {"scheme": "dde1", "chunk_size": 1048576, "key_epoch": epoch, "wrapped_key": key(8, WRAPPED), "key_id": "9b2e4c", "plain_size": plain},
    })
}

#[tokio::test]
async fn encrypted_items_must_fit_the_account() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let mac = device(&app, &alice, "Mac").await;
    // 3 MiB + 1 byte: four chunks.
    let plain = 3 * 1024 * 1024 + 1;
    let size = 17 + plain + 4 * 16;
    let item = encrypted_item(&mac, plain, 1, size);
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&alice), Some(item.clone())).await.0, StatusCode::CONFLICT);
    assert_eq!(enable(&app, &alice, &mac).await.0, StatusCode::OK);

    let wrong_size = encrypted_item(&mac, plain, 1, plain);
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&alice), Some(wrong_size)).await.0, StatusCode::BAD_REQUEST);
    let stale = encrypted_item(&mac, plain, 2, size);
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&alice), Some(stale)).await.0, StatusCode::CONFLICT);
    let (status, created) = call(&app, "POST", "/api/drawer/items", Some(&alice), Some(item.clone())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    assert_eq!(created["encryption"]["plain_size"], plain);
    assert_eq!(created["size"], size);
    let (_, listed) = call(&app, "GET", "/api/drawer/items", Some(&alice), None).await;
    assert_eq!(listed[0]["encryption"]["wrapped_key"], key(8, WRAPPED));

    // Plain text in an "encrypted" text item is refused; DDE1 ciphertext is fine.
    let mut text = encrypted_item(&mac, 5, 1, 17 + 5 + 16);
    text["kind"] = json!("text");
    text["text_content"] = json!(STANDARD.encode("hello"));
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&alice), Some(text.clone())).await.0, StatusCode::BAD_REQUEST);
    text["text_content"] = json!(STANDARD.encode([b"DDE1".as_slice(), &[0u8; 34]].concat()));
    assert_eq!(call(&app, "POST", "/api/drawer/items", Some(&alice), Some(text)).await.0, StatusCode::OK);

    // A link to encrypted items must carry their share-wrapped keys (tests/e2ee_shares.rs).
    let id = created["id"].as_str().unwrap();

    // Only the ciphertext the item was made for can be uploaded: a plaintext
    // upload has a different size.
    let upload = |bytes: usize| {
        Request::builder()
            .method("PUT")
            .uri(format!("/api/drawer/items/{id}/upload"))
            .header(header::AUTHORIZATION, format!("Bearer {alice}"))
            .body(Body::from(vec![0u8; bytes]))
            .unwrap()
    };
    let status = app.clone().oneshot(upload(plain as usize)).await.unwrap().status();
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let plan = json!({"size": plain});
    let (status, _) = call(&app, "POST", &format!("/api/drawer/items/{id}/upload-plan"), Some(&alice), Some(plan)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (_, listed) = call(&app, "GET", "/api/drawer/items", Some(&alice), None).await;
    let stored = listed.as_array().unwrap().iter().find(|i| i["id"] == id).unwrap();
    assert_eq!(stored["cloud_ready"], false);
    let status = app.clone().oneshot(upload(size as usize)).await.unwrap().status();
    assert_eq!(status, StatusCode::OK);

    let (status, _) = call(&app, "POST", &format!("/api/drawer/items/{id}/share"), Some(&alice), Some(json!({}))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    // A team without its own key cannot use the personal account key.
    let (_, team) = call(&app, "POST", "/api/teams", Some(&alice), Some(json!({"name": "T"}))).await;
    let team_uri = format!("/api/drawer/items?space=team:{}", team["id"].as_str().unwrap());
    assert_eq!(call(&app, "POST", &team_uri, Some(&alice), Some(item)).await.0, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn pairing_carries_the_account_key_to_the_new_device() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let start = json!({"device_name": "New Phone", "platform": "ios", "e2ee_public_key": key(4, PUBLIC)});
    let (status, started) = call(&app, "POST", "/api/auth/pair/start", None, Some(start)).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    let bad = json!({"device_name": "x", "platform": "ios", "e2ee_public_key": "nope"});
    assert_eq!(call(&app, "POST", "/api/auth/pair/start", None, Some(bad)).await.0, StatusCode::BAD_REQUEST);

    let target = json!({"id": started["id"], "approve_key": started["approve_key"]});
    let (_, info) = call(&app, "POST", "/api/auth/pair/inspect", Some(&alice), Some(target.clone())).await;
    assert_eq!(info["e2ee_public_key"], key(4, PUBLIC));
    let mut approve = target.clone();
    approve["e2ee_sealed_key"] = json!("short");
    assert_eq!(call(&app, "POST", "/api/auth/pair/approve", Some(&alice), Some(approve.clone())).await.0, StatusCode::BAD_REQUEST);
    approve["e2ee_sealed_key"] = json!(key(5, SEALED));
    assert_eq!(call(&app, "POST", "/api/auth/pair/approve", Some(&alice), Some(approve)).await.0, StatusCode::NO_CONTENT);

    let poll = json!({"id": started["id"], "poll_key": started["poll_key"]});
    let (status, session) = call(&app, "POST", "/api/auth/pair/poll", None, Some(poll)).await;
    assert_eq!(status, StatusCode::OK);
    assert!(session["token"].is_string());
    assert_eq!(session["user"]["username"], "alice");
    assert_eq!(session["e2ee_key_epoch"], 1);
    assert_eq!(session["e2ee_sealed_key"], key(5, SEALED));
}
