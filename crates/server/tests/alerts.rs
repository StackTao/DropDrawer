//! Owners hear when a share is downloaded, and an account's devices hear when
//! one of them finished sending an item to another.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use protocol::WsEvent;
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::sync::mpsc;
use tower::ServiceExt;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("alerts.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<Value>,
) -> (StatusCode, Value) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let req = match body {
        Some(body) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_string()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

async fn account(app: &Router) -> (String, String) {
    let (_, auth) = call(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "alice", "password": "test-password"})),
    )
    .await;
    (
        auth["token"].as_str().unwrap().to_string(),
        auth["user"]["id"].as_str().unwrap().to_string(),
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
async fn owners_hear_each_counted_download_without_the_shared_text() {
    let (app, state, _tmp) = server();
    let (token, user) = account(&app).await;
    let mut phone = listen(&state, &user, "phone");
    let (_, item) = call(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(
            json!({"device_id": "mac", "kind": "text", "name": "secret plan", "size": 11,
                    "text_content": "secret plan", "transfer_mode": "cloud_cached"}),
        ),
    )
    .await;
    let (_, share) = call(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item["id"].as_str().unwrap()),
        Some(&token),
        Some(json!({"max_downloads": 2})),
    )
    .await;
    let code = share["code"].as_str().unwrap();
    drain(&mut phone);

    let download = format!("/api/s/{code}/download");
    assert_eq!(
        call(&app, "GET", &download, None, None).await.0,
        StatusCode::OK
    );
    let events = drain(&mut phone);
    let [
        WsEvent::ShareDownloaded {
            code: got,
            name,
            download_count,
            max_downloads,
        },
    ] = events.as_slice()
    else {
        panic!("expected one download event, got {events:?}");
    };
    assert_eq!(
        (got.as_str(), *download_count, *max_downloads),
        (code, 1, Some(2))
    );
    assert_eq!(*name, None, "shared text never leaves in an alert");

    assert_eq!(
        call(&app, "GET", &download, None, None).await.0,
        StatusCode::OK
    );
    assert_eq!(drain(&mut phone).len(), 1);
    assert_eq!(
        call(&app, "GET", &download, None, None).await.0,
        StatusCode::GONE
    );
    assert!(
        drain(&mut phone).is_empty(),
        "nothing when the download is refused"
    );
}

#[tokio::test]
async fn a_finished_p2p_send_is_relayed_to_the_other_devices() {
    let (app, state, _tmp) = server();
    let (token, user) = account(&app).await;
    let mut ids = Vec::new();
    for name in ["Mac", "Phone", "iPad"] {
        let (_, device) = call(
            &app,
            "POST",
            "/api/devices",
            Some(&token),
            Some(
                json!({"name": name, "platform": "macos", "iroh_node_id": format!("node-{name}")}),
            ),
        )
        .await;
        ids.push(device["id"].as_str().unwrap().to_string());
    }
    let (mac, phone, ipad) = (&ids[0], &ids[1], &ids[2]);
    let (_, item) = call(&app, "POST", "/api/drawer/items", Some(&token),
        Some(json!({"device_id": mac, "kind": "file", "name": "a.pdf", "size": 3, "transfer_mode": "p2p_only"}))).await;
    let item_id = item["id"].as_str().unwrap();
    let mut at_mac = listen(&state, &user, mac);
    let mut at_ipad = listen(&state, &user, ipad);

    dropdrawer_server::alerts::item_delivered(&state, &user, mac, item_id, Some("node-Phone"));
    let events = drain(&mut at_ipad);
    let [
        WsEvent::ItemDelivered {
            item_id: got,
            from_device_id,
            to_device_id,
        },
    ] = events.as_slice()
    else {
        panic!("expected one delivery event, got {events:?}");
    };
    assert_eq!(
        (got.as_str(), from_device_id.as_str()),
        (item_id, mac.as_str())
    );
    assert_eq!(to_device_id.as_deref(), Some(phone.as_str()));
    assert!(drain(&mut at_mac).is_empty(), "the sender already knows");

    dropdrawer_server::alerts::item_delivered(&state, &user, mac, "not-an-item", None);
    dropdrawer_server::alerts::item_delivered(&state, "someone-else", mac, item_id, None);
    assert!(drain(&mut at_ipad).is_empty());
}
