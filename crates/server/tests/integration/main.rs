//! Server integration tests. Helpers live here; tests are grouped by area.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use axum::{
    body::Body,
    extract::{ConnectInfo, Path as AxumPath, State},
    http::{header, HeaderMap, Request, StatusCode},
    response::IntoResponse,
    routing::{get, post, put},
    Extension, Json, Router,
};
use chrono::{Duration, Utc};
use futures_util::StreamExt;
use dropdrawer_server::{
    admin::TrustProxy,
    db::{Database, DrawerItemRow},
    routes::build_router,
    run_ttl_cleanup_once,
    state::AppState,
};
use protocol::{
    AuthResponse, CreateBatchShareRequest, CreateDrawerItemRequest, CreateShareRequest,
    CreateStorageBackendRequest, DeviceInfo, DevicePlatform, DownloadPlan, DrawerItem,
    DrawerItemKind, LoginRequest, RegisterDeviceRequest, RegisterRequest, ShareLinkInfo,
    StorageBackendConfig, StorageBackendSummary, StorageHealthResponse, TransferMode, UploadPlan,
};
use serde_json::json;
use tempfile::TempDir;
use tower::ServiceExt;

mod devices;
mod storage;
mod cloud;
mod dedup;
mod shares;
mod previews;
mod accounts;
mod admin;
mod policies;

async fn spawn_test_server() -> (Router, Arc<AppState>, TempDir) {
    test_server_with_local_file_limit(None)
}

fn test_server_with_local_file_limit(
    limit: Option<u64>,
) -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("test.db")).unwrap();
    let state = AppState::with_google_login(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("local_blobs"),
        None,
        limit,
    );
    let app = build_router(state.clone());
    (app, state, tmp)
}

async fn send_json<T: serde::de::DeserializeOwned>(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<serde_json::Value>,
) -> (StatusCode, T) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(tok) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {tok}"));
    }
    let req = if let Some(b) = body {
        builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&b).unwrap()))
            .unwrap()
    } else {
        builder.body(Body::empty()).unwrap()
    };

    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024)
        .await
        .unwrap();
    let parsed: T = serde_json::from_slice(&bytes).unwrap_or_else(|e| {
        panic!(
            "failed decoding response ({status}): {e}, raw={}",
            String::from_utf8_lossy(&bytes)
        )
    });
    (status, parsed)
}

async fn send_raw(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<serde_json::Value>,
) -> (StatusCode, Vec<u8>) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(tok) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {tok}"));
    }
    let req = match body {
        Some(b) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&b).unwrap()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024)
        .await
        .unwrap();
    (status, bytes.to_vec())
}

/// A drawer file whose storage delete fails: a directory sits where the file should be.
fn stuck_cloud_file(state: &AppState, user_id: &str) -> std::path::PathBuf {
    let backend = state.resolve_backend(user_id, None).unwrap();
    let storage_key = format!("{user_id}/stuck.txt");
    let path = state.user_local_storage_dir(user_id).join(&storage_key);
    std::fs::create_dir_all(&path).unwrap();
    std::fs::write(path.join("keep"), b"x").unwrap();
    state
        .db
        .create_drawer_item(&DrawerItemRow {
            team_id: None,
            encryption: None,
            id: "stuck".into(),
            user_id: user_id.to_owned(),
            owner_device_id: "device".into(),
            kind: DrawerItemKind::File,
            name: "stuck.txt".into(),
            size: 1,
            mime_type: None,
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: Some(backend.id),
            storage_path: Some(storage_key),
            cloud_ready: true,
            expires_at: None,
            created_at: Utc::now(),
            target_device_ids: Vec::new(),
        })
        .unwrap();
    path
}

/// Baseline settings payload (what the admin page sends); tests patch individual fields.
fn admin_settings_payload() -> serde_json::Value {
    json!({
        "registration_mode": "open",
        "password_login_enabled": true,
        "email_verification_required": false,
        "email_allowed_domains": [],
        "email_blocked_domains": [],
        "local_max_file_bytes": null,
        "default_user_local_quota_bytes": null,
        "google": { "enabled": false, "client_id": "", "client_secret": null, "redirect_uri": "" },
        "smtp": {
            "enabled": false, "host": "", "port": 587, "security": "start_tls",
            "username": "", "password": null, "from_address": "", "from_name": "DropDrawer"
        }
    })
}

fn create_test_admin(db: &Database) {
    use dropdrawer_server::{auth::hash_password, db::AdminRole};
    db.create_admin_account(
        "test-super-id",
        "test.super@gmail.com",
        &hash_password("test-super-password").unwrap(),
        AdminRole::Super,
    ).unwrap();
}

fn test_admin_credentials() -> serde_json::Value {
    json!({"username": "test.super@gmail.com", "password": "test-super-password"})
}

fn admin_test_server() -> (Router, Arc<AppState>, TempDir) {
    use dropdrawer_server::settings::RuntimeSettings;
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("admin-policy.db")).unwrap();
    create_test_admin(&db);
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("blobs"),
        RuntimeSettings::default(),
        true,
    );
    (build_router(state.clone()), state, tmp)
}

async fn admin_login(app: &Router) -> String {
    let (st, body): (StatusCode, serde_json::Value) = send_json(
        app,
        "POST",
        "/api/admin/login",
        None,
        Some(test_admin_credentials()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    body["token"].as_str().unwrap().to_string()
}

async fn put_settings(app: &Router, admin: &str, patch: serde_json::Value) -> StatusCode {
    let mut payload = admin_settings_payload();
    for (k, v) in patch.as_object().unwrap() {
        payload[k] = v.clone();
    }
    send_raw(app, "PUT", "/api/admin/settings", Some(admin), Some(payload))
        .await
        .0
}

async fn register_user(app: &Router, name: &str) -> AuthResponse {
    let (st, auth): (StatusCode, AuthResponse) = send_json(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    auth
}

async fn create_text_item(app: &Router, token: &str, device: &str) -> (StatusCode, Vec<u8>) {
    send_raw(
        app,
        "POST",
        "/api/drawer/items",
        Some(token),
        Some(json!({
            "device_id": device, "kind": "text", "name": "note", "size": 5,
            "text_content": "hello", "transfer_mode": "p2p_only"
        })),
    )
    .await
}
