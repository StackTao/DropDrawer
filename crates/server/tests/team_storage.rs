//! Team storage and limits (docs/TEAMS.md §7): a team's own backends, where
//! team uploads land, and the per-team item and disk limits.

use std::{path::Path, sync::Arc};

use axum::{
    Router,
    body::Body,
    http::{Method, Request, StatusCode, header},
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("teams.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, method: Method, uri: &str, token: &str, body: Option<Value>) -> (StatusCode, Value) {
    let req = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(body.map(|b| Body::from(serde_json::to_vec(&b).unwrap())).unwrap_or_else(Body::empty))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn get(app: &Router, uri: &str, token: &str) -> (StatusCode, Value) {
    call(app, Method::GET, uri, token, None).await
}

async fn post(app: &Router, uri: &str, token: &str, body: Value) -> (StatusCode, Value) {
    call(app, Method::POST, uri, token, Some(body)).await
}

async fn register(app: &Router, name: &str) -> String {
    let req = Request::builder()
        .method(Method::POST)
        .uri("/api/auth/register")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(json!({"username": name, "password": "test-password"}).to_string()))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    serde_json::from_slice::<Value>(&bytes).unwrap()["token"].as_str().unwrap().to_string()
}

/// A team owned by the first token with the others as plain members.
async fn team(app: &Router, owner: &str, members: &[&str]) -> String {
    let (_, team) = post(app, "/api/teams", owner, json!({"name": "Studio"})).await;
    let team = team["id"].as_str().unwrap().to_string();
    for member in members {
        let (_, invite) = post(app, &format!("/api/teams/{team}/invites"), owner, json!({})).await;
        let (status, _) = post(app, "/api/teams/join", member, json!({"code": invite["code"]})).await;
        assert_eq!(status, StatusCode::OK);
    }
    team
}

async fn device(app: &Router, token: &str) -> String {
    let (_, body) = post(app, "/api/devices", token, json!({"name": "Mac", "platform": "macos"})).await;
    body["id"].as_str().unwrap().to_string()
}

async fn new_item(app: &Router, token: &str, space: &str, device: &str, extra: Value) -> (StatusCode, Value) {
    let mut body = json!({"device_id": device, "kind": "file", "name": "plan.pdf", "size": 4,
                          "transfer_mode": "cloud_cached"});
    body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    post(app, &format!("/api/drawer/items?space={space}"), token, body).await
}

async fn upload(app: &Router, token: &str, item: &str, bytes: &[u8]) -> (StatusCode, Value) {
    let req = Request::builder()
        .method(Method::PUT)
        .uri(format!("/api/drawer/items/{item}/upload"))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(bytes.to_vec()))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn download(app: &Router, token: &str, item: &str) -> Vec<u8> {
    let req = Request::builder()
        .uri(format!("/api/drawer/items/{item}/download"))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap().to_vec()
}

fn files(dir: &Path) -> Vec<std::path::PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .flat_map(|e| if e.path().is_dir() { files(&e.path()) } else { vec![e.path()] })
        .collect()
}

fn ids(list: &Value) -> Vec<String> {
    list.as_array().unwrap().iter().map(|b| b["id"].as_str().unwrap().to_string()).collect()
}

#[tokio::test]
async fn admins_manage_team_storage_that_members_only_see() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let mallory = register(&app, "mallory").await;
    let team = team(&app, &alice, &[&bob]).await;
    let space = format!("?space=team:{team}");

    let (status, created) = post(&app, &format!("/api/storage{space}"), &alice,
        json!({"name": "Team disk", "config": {"kind": "local", "root_dir": "/etc"}, "is_default": true})).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    let backend = created["id"].as_str().unwrap().to_string();
    // The server picks the directory: the team's own, never a client path.
    assert!(created["display_target"].as_str().unwrap().ends_with(&format!("team-{team}")));

    let (status, listed) = get(&app, &format!("/api/storage{space}"), &bob).await;
    assert_eq!((status, ids(&listed)), (StatusCode::OK, vec![backend.clone()]));
    // The team backend is not part of anyone's own storage.
    assert!(!ids(&get(&app, "/api/storage", &alice).await.1).contains(&backend));

    // Members read, admins change; outsiders learn nothing.
    let member_create = post(&app, &format!("/api/storage{space}"), &bob,
        json!({"name": "x", "config": {"kind": "local", "root_dir": ""}})).await;
    assert_eq!(member_create.0, StatusCode::FORBIDDEN);
    let member_delete = call(&app, Method::DELETE, &format!("/api/storage/{backend}{space}"), &bob, None).await;
    assert_eq!(member_delete.0, StatusCode::FORBIDDEN);
    assert_eq!(get(&app, &format!("/api/storage{space}"), &mallory).await.0, StatusCode::NOT_FOUND);
    // Without the space, the ID is someone else's: not found.
    let personal_delete = call(&app, Method::DELETE, &format!("/api/storage/{backend}"), &alice, None).await;
    assert_eq!(personal_delete.0, StatusCode::NOT_FOUND);

    let (_, audit) = get(&app, &format!("/api/teams/{team}/audit"), &alice).await;
    assert!(audit.as_array().unwrap().iter().any(|e| e["action"] == "storage.create"));
}

#[tokio::test]
async fn team_uploads_use_team_storage_whatever_the_member_asks_for() {
    let (app, _state, tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = team(&app, &alice, &[&bob]).await;
    let bob_mac = device(&app, &bob).await;
    // Bob's own default storage, which a team item must not use.
    let (_, mine) = get(&app, "/api/storage", &bob).await;
    let bob_backend = ids(&mine)[0].clone();

    let (status, item) = new_item(&app, &bob, &format!("team:{team}"), &bob_mac,
        json!({"storage_backend_id": bob_backend})).await;
    assert_eq!(status, StatusCode::OK, "{item}");
    assert!(item["storage_backend_id"].is_null());
    let item_id = item["id"].as_str().unwrap();
    let (status, uploaded) = upload(&app, &bob, item_id, b"team").await;
    assert_eq!(status, StatusCode::OK, "{uploaded}");

    let (_, team_backends) = get(&app, &format!("/api/storage?space=team:{team}"), &alice).await;
    assert_eq!(uploaded["storage_backend_id"].as_str().unwrap(), ids(&team_backends)[0]);
    let stored = files(&tmp.path().join("blobs").join(format!("team-{team}")));
    assert_eq!(stored.len(), 1, "{stored:?}");
    assert_eq!(download(&app, &alice, item_id).await, b"team");

    // Deleting the team removes the files and the team's storage.
    let (status, _) = call(&app, Method::DELETE, &format!("/api/teams/{team}"), &alice, None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(files(&tmp.path().join("blobs").join(format!("team-{team}"))).is_empty());
    let (_, after) = get(&app, "/api/storage", &bob).await;
    assert_eq!(ids(&after), [bob_backend]);
}

#[tokio::test]
async fn team_items_and_team_disk_have_their_own_limits() {
    let (app, state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let team = team(&app, &alice, &[]).await;
    let mac = device(&app, &alice).await;
    let mut settings = state.runtime_settings();
    settings.limits.max_items_per_user = Some(1);
    settings.limits.max_items_per_team = Some(2);
    settings.limits.team_local_quota_bytes = Some(6);
    state.apply_and_persist_settings(settings).unwrap();

    // The personal limit does not count team items, and the other way round.
    assert_eq!(new_item(&app, &alice, "personal", &mac, json!({})).await.0, StatusCode::OK);
    let space = format!("team:{team}");
    let (_, first) = new_item(&app, &alice, &space, &mac, json!({})).await;
    let (_, second) = new_item(&app, &alice, &space, &mac, json!({})).await;
    let (status, refused) = new_item(&app, &alice, &space, &mac, json!({})).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{refused}");
    assert_eq!(new_item(&app, &alice, "personal", &mac, json!({})).await.0, StatusCode::FORBIDDEN);

    // Six bytes of team disk: the first file fits, the second does not.
    assert_eq!(upload(&app, &alice, first["id"].as_str().unwrap(), b"four").await.0, StatusCode::OK);
    let (status, _) = upload(&app, &alice, second["id"].as_str().unwrap(), b"four").await;
    assert!(status.is_client_error() || status.is_server_error(), "{status}");
}

#[tokio::test]
async fn team_storage_survives_its_former_owner_leaving() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = team(&app, &alice, &[&bob]).await;
    let space = format!("?space=team:{team}");
    let (_, backend) = post(&app, &format!("/api/storage{space}"), &alice,
        json!({"name": "Team disk", "config": {"kind": "local", "root_dir": ""}})).await;

    let (_, members) = get(&app, &format!("/api/teams/{team}/members"), &alice).await;
    let bob_id = members.as_array().unwrap().iter().find(|m| m["username"] == "bob").unwrap()["user_id"]
        .as_str().unwrap().to_string();
    let (status, _) = call(&app, Method::PATCH, &format!("/api/teams/{team}/members/{bob_id}"), &alice,
        Some(json!({"role": "owner"}))).await;
    assert_eq!(status, StatusCode::OK);
    // Alice is now an admin; closing her account must not take the team's storage.
    let (status, _) = post(&app, "/api/auth/me/delete", &alice, json!({"password": "test-password"})).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    let (status, listed) = get(&app, &format!("/api/storage{space}"), &bob).await;
    assert_eq!(status, StatusCode::OK);
    assert!(ids(&listed).contains(&backend["id"].as_str().unwrap().to_string()));
}
