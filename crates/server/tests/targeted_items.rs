//! Items sent to chosen devices reach only those devices (and the sender).
//! Session tokens are per account, so this limits delivery, not access.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use protocol::{DrawerItem, WsEvent};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::sync::mpsc;
use tower::ServiceExt;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("targets.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(
    app: &Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<Value>,
) -> (StatusCode, Value) {
    let builder = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::AUTHORIZATION, format!("Bearer {token}"));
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

async fn setup() -> (Router, Arc<AppState>, TempDir, String, String, [String; 3]) {
    let (app, state, tmp) = server();
    let req = Request::post("/api/auth/register")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(
            json!({"username": "alice", "password": "test-password"}).to_string(),
        ))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    let auth: Value = serde_json::from_slice(&bytes).unwrap();
    let token = auth["token"].as_str().unwrap().to_string();
    let user = auth["user"]["id"].as_str().unwrap().to_string();
    let mut ids = Vec::new();
    for name in ["Mac", "Phone", "PC"] {
        let (status, device) = call(
            &app,
            "POST",
            "/api/devices",
            &token,
            Some(
                json!({"name": name, "platform": "macos", "iroh_node_id": format!("node-{name}")}),
            ),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{device}");
        ids.push(device["id"].as_str().unwrap().to_string());
    }
    (app, state, tmp, token, user, ids.try_into().unwrap())
}

fn listen(state: &AppState, user: &str, device: &str) -> mpsc::Receiver<WsEvent> {
    let (tx, rx) = mpsc::channel(16);
    state
        .connections
        .insert((user.to_string(), device.to_string()), tx.into());
    rx
}

fn added(rx: &mut mpsc::Receiver<WsEvent>) -> Vec<String> {
    let mut ids = Vec::new();
    while let Ok(event) = rx.try_recv() {
        if let WsEvent::ItemAdded(item) = event {
            ids.push(item.id);
        }
    }
    ids
}

fn text_item(owner: &str, targets: &[&str]) -> Value {
    json!({"device_id": owner, "kind": "text", "name": "note", "size": 4, "text_content": "note",
           "transfer_mode": "cloud_cached", "target_device_ids": targets})
}

#[tokio::test]
async fn only_chosen_devices_receive_a_targeted_item() {
    let (app, state, _tmp, token, user, [mac, phone, pc]) = setup().await;
    let mut at_mac = listen(&state, &user, &mac);
    let mut at_phone = listen(&state, &user, &phone);
    let mut at_pc = listen(&state, &user, &pc);

    let (status, item) = call(
        &app,
        "POST",
        "/api/drawer/items",
        &token,
        Some(text_item(&mac, &[&phone])),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{item}");
    let item: DrawerItem = serde_json::from_value(item).unwrap();
    assert_eq!(item.target_device_ids, vec![phone.clone()]);
    assert_eq!(added(&mut at_phone), vec![item.id.clone()]);
    assert_eq!(
        added(&mut at_mac),
        vec![item.id.clone()],
        "the sender keeps seeing what it sent"
    );
    assert!(added(&mut at_pc).is_empty());

    let ids = |list: &Value| -> Vec<String> {
        list.as_array()
            .unwrap()
            .iter()
            .map(|i| i["id"].as_str().unwrap().to_string())
            .collect()
    };
    let (_, for_pc) = call(
        &app,
        "GET",
        &format!("/api/drawer/items?device_id={pc}"),
        &token,
        None,
    )
    .await;
    assert!(ids(&for_pc).is_empty());
    let (_, for_phone) = call(
        &app,
        "GET",
        &format!("/api/drawer/items?device_id={phone}"),
        &token,
        None,
    )
    .await;
    assert_eq!(ids(&for_phone), vec![item.id.clone()]);
    let (_, legacy) = call(&app, "GET", "/api/drawer/items", &token, None).await;
    assert_eq!(
        ids(&legacy),
        Vec::<String>::new(),
        "unidentified clients only receive untargeted items"
    );

    let plan = format!(
        "/api/drawer/items/{}/download-plan?requester_device_id={pc}",
        item.id
    );
    assert_eq!(
        call(&app, "GET", &plan, &token, None).await.0,
        StatusCode::NOT_FOUND
    );

    // Untargeted items still go everywhere.
    let (_, all) = call(
        &app,
        "POST",
        "/api/drawer/items",
        &token,
        Some(text_item(&mac, &[])),
    )
    .await;
    let all: DrawerItem = serde_json::from_value(all).unwrap();
    assert!(all.target_device_ids.is_empty());
    assert_eq!(added(&mut at_pc), vec![all.id]);
}

#[tokio::test]
async fn targets_must_be_devices_of_the_same_account() {
    let (app, _state, _tmp, token, _user, [mac, _, _]) = setup().await;
    let (status, _) = call(
        &app,
        "POST",
        "/api/drawer/items",
        &token,
        Some(text_item(&mac, &["someone-elses"])),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let many: Vec<String> = (0..40).map(|i| format!("d{i}")).collect();
    let many: Vec<&str> = many.iter().map(String::as_str).collect();
    let (status, _) = call(
        &app,
        "POST",
        "/api/drawer/items",
        &token,
        Some(text_item(&mac, &many)),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}
