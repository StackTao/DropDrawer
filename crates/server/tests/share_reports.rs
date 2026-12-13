//! Abuse reports on public shares, admin takedown and blocked content.

use std::sync::Arc;

use axum::{
    body::Body,
    http::{header, Request, StatusCode},
    Router,
};
use dropdrawer_server::{
    auth::hash_password,
    db::{AdminRole, Database},
    routes::build_router,
    settings::RuntimeSettings,
    state::AppState,
};
use protocol::{AuthResponse, DrawerItem, ShareLinkInfo, UploadPlan};
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

fn test_server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("reports.db")).unwrap();
    db.create_admin_account(
        "super-id",
        "test.super@gmail.com",
        &hash_password("test-super-password").unwrap(),
        AdminRole::Super,
    )
    .unwrap();
    db.create_admin_account(
        "viewer-id",
        "test.viewer@gmail.com",
        &hash_password("test-viewer-password").unwrap(),
        AdminRole::Viewer,
    )
    .unwrap();
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".into(),
        tmp.path().join("blobs"),
        RuntimeSettings::default(),
        true,
    );
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let req = match body {
        Some(body) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&body).unwrap()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    let value = serde_json::from_slice(&bytes).unwrap_or_else(|_| json!(String::from_utf8_lossy(&bytes)));
    (status, value)
}

async fn register(app: &Router, name: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "test-password"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_value::<AuthResponse>(body).unwrap().token
}

async fn admin_login(app: &Router, user: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/api/admin/login",
        None,
        Some(json!({"username": user, "password": password})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().to_string()
}

/// Uploads `bytes` to the user's local storage and shares it.
async fn shared_file(app: &Router, token: &str, bytes: &'static [u8]) -> (DrawerItem, ShareLinkInfo) {
    let (status, item) = call(
        app,
        "POST",
        "/api/drawer/items",
        Some(token),
        Some(json!({"kind": "file", "name": "movie.mp4", "size": bytes.len(), "transfer_mode": "cloud_cached", "device_id": "dev"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{item}");
    let item: DrawerItem = serde_json::from_value(item).unwrap();
    let (_, plan) = call(app, "POST", &format!("/api/drawer/items/{}/upload-plan", item.id), Some(token), Some(json!({}))).await;
    let UploadPlan::ServerStreamPut { url, .. } = serde_json::from_value(plan).unwrap() else {
        panic!("expected local disk upload");
    };
    let req = Request::builder()
        .method("PUT")
        .uri(url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(bytes))
        .unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::OK);
    let share = share_item(app, token, &item.id).await;
    (item, share.expect("share"))
}

async fn share_item(app: &Router, token: &str, item_id: &str) -> Result<ShareLinkInfo, (StatusCode, Value)> {
    let (status, body) = call(app, "POST", &format!("/api/drawer/items/{item_id}/share"), Some(token), Some(json!({}))).await;
    if status == StatusCode::OK {
        Ok(serde_json::from_value(body).unwrap())
    } else {
        Err((status, body))
    }
}

async fn report(app: &Router, code: &str, body: Value) -> StatusCode {
    call(app, "POST", &format!("/api/s/{code}/report"), None, Some(body)).await.0
}

async fn meta_status(app: &Router, code: &str) -> StatusCode {
    call(app, "GET", &format!("/api/s/{code}/meta"), None, None).await.0
}

#[tokio::test]
async fn reports_are_validated_deduplicated_and_rate_limited() {
    let (app, _state, _tmp) = test_server();
    let owner = register(&app, "owner").await;
    let (_, share) = shared_file(&app, &owner, b"first file").await;

    assert_eq!(report(&app, &share.code, json!({"reason": "copyright", "detail": "My film"})).await, StatusCode::ACCEPTED);
    // The same reporter reporting the same share again is accepted but stored once.
    assert_eq!(report(&app, &share.code, json!({"reason": "malware"})).await, StatusCode::ACCEPTED);
    assert_eq!(report(&app, &share.code, json!({"reason": "spam"})).await, StatusCode::BAD_REQUEST);
    let long = "x".repeat(2001);
    assert_eq!(report(&app, &share.code, json!({"reason": "other", "detail": long})).await, StatusCode::BAD_REQUEST);
    assert_eq!(report(&app, &share.code, json!({"reason": "other", "contact": "not an email"})).await, StatusCode::BAD_REQUEST);
    assert_eq!(report(&app, "ZZZZZZZZZZZZ", json!({"reason": "other"})).await, StatusCode::NOT_FOUND);

    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    let (status, list) = call(&app, "GET", "/api/admin/reports", Some(&admin), None).await;
    assert_eq!(status, StatusCode::OK, "{list}");
    let rows = list.as_array().unwrap();
    assert_eq!(rows.len(), 1, "{list}");
    assert_eq!(rows[0]["share_code"], share.code.as_str());
    assert_eq!(rows[0]["reason"], "copyright");
    assert_eq!(rows[0]["status"], "open");
    assert_eq!(rows[0]["owner_username"], "owner");
    assert_eq!(rows[0]["file_names"], json!(["movie.mp4"]));
    assert!(rows[0].get("reporter").is_none(), "reporter addresses are never exposed");

    // One reporter can file a handful of reports per hour.
    let mut statuses = Vec::new();
    for content in [&b"f2"[..], b"f3", b"f4", b"f5", b"f6"] {
        let bytes: &'static [u8] = Box::leak(content.to_vec().into_boxed_slice());
        let (_, other) = shared_file(&app, &owner, bytes).await;
        statuses.push(report(&app, &other.code, json!({"reason": "other"})).await);
    }
    assert_eq!(&statuses[..4], &[StatusCode::ACCEPTED; 4]);
    assert_eq!(statuses[4], StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn takedown_blocks_the_share_and_the_same_content_everywhere() {
    let (app, _state, _tmp) = test_server();
    let owner = register(&app, "owner").await;
    let other = register(&app, "other").await;
    let (_, share) = shared_file(&app, &owner, b"pirated bytes").await;
    let (copy, copy_share) = shared_file(&app, &other, b"pirated bytes").await;
    let (_, clean_share) = shared_file(&app, &other, b"clean bytes").await;
    assert_eq!(report(&app, &share.code, json!({"reason": "copyright"})).await, StatusCode::ACCEPTED);

    let viewer = admin_login(&app, "test.viewer@gmail.com", "test-viewer-password").await;
    let (_, list) = call(&app, "GET", "/api/admin/reports", Some(&viewer), None).await;
    let id = list[0]["id"].as_str().unwrap().to_string();
    let resolve = format!("/api/admin/reports/{id}/resolve");
    let takedown = json!({"action": "takedown", "block_content": true});
    let (status, _) = call(&app, "POST", &resolve, Some(&viewer), Some(takedown.clone())).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "viewers cannot take content down");

    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    let (status, body) = call(&app, "POST", &resolve, Some(&admin), Some(takedown)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["blocked_hashes"], 1);

    let removed = StatusCode::UNAVAILABLE_FOR_LEGAL_REASONS;
    let (_, fresh) = call(&app, "POST", "/api/drawer/items", Some(&other),
        Some(json!({"kind":"file", "name":"again.bin", "size":13, "transfer_mode":"cloud_cached", "device_id":"dev"}))).await;
    let upload = Request::put(format!("/api/drawer/items/{}/upload", fresh["id"].as_str().unwrap()))
        .header(header::AUTHORIZATION, format!("Bearer {other}"))
        .body(Body::from("pirated bytes")).unwrap();
    assert_eq!(app.clone().oneshot(upload).await.unwrap().status(), removed);
    assert_eq!(meta_status(&app, &share.code).await, removed);
    let (status, _) = call(&app, "GET", &format!("/api/s/{}/download", share.code), None, None).await;
    assert_eq!(status, removed);
    // Identical bytes shared by someone else are blocked too, and cannot be shared again.
    assert_eq!(meta_status(&app, &copy_share.code).await, removed);
    assert_eq!(share_item(&app, &other, &copy.id).await.unwrap_err().0, removed);
    assert_eq!(meta_status(&app, &clean_share.code).await, StatusCode::OK);

    let (_, list) = call(&app, "GET", "/api/admin/reports", Some(&admin), None).await;
    assert_eq!(list[0]["status"], "actioned");
    assert_eq!(list[0]["taken_down"], true);
    let (_, audit) = call(&app, "GET", "/api/admin/audit", Some(&admin), None).await;
    assert!(audit.to_string().contains("share.takedown"), "{audit}");

    // Both steps are reversible.
    let (status, blocked) = call(&app, "GET", "/api/admin/blocked-content", Some(&admin), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(blocked[0]["reason"], "copyright");
    let hash = blocked[0]["hash"].as_str().unwrap().to_string();
    let (status, _) = call(&app, "DELETE", &format!("/api/admin/blocked-content/{hash}"), Some(&admin), None).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert_eq!(meta_status(&app, &copy_share.code).await, StatusCode::OK);
    assert_eq!(meta_status(&app, &share.code).await, removed, "the reported link itself stays down");
    let (status, _) = call(&app, "POST", &format!("/api/admin/shares/{}/restore", share.code), Some(&admin), None).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::OK);
}

#[tokio::test]
async fn dismissing_keeps_the_share_online() {
    let (app, _state, _tmp) = test_server();
    let owner = register(&app, "owner").await;
    let (_, share) = shared_file(&app, &owner, b"holiday photos").await;
    assert_eq!(report(&app, &share.code, json!({"reason": "illegal", "contact": "someone@example.com"})).await, StatusCode::ACCEPTED);
    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    let (_, list) = call(&app, "GET", "/api/admin/reports?status=open", Some(&admin), None).await;
    assert_eq!(list[0]["contact"], "someone@example.com");
    let id = list[0]["id"].as_str().unwrap();
    let (status, _) = call(&app, "POST", &format!("/api/admin/reports/{id}/resolve"), Some(&admin), Some(json!({"action": "dismiss"}))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::OK);
    let (_, open) = call(&app, "GET", "/api/admin/reports?status=open", Some(&admin), None).await;
    assert_eq!(open, json!([]));
    let (_, all) = call(&app, "GET", "/api/admin/reports", Some(&admin), None).await;
    assert_eq!(all[0]["status"], "dismissed");
    let (status, _) = call(&app, "POST", &format!("/api/admin/reports/{id}/resolve"), Some(&admin), Some(json!({"action": "burn"}))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn admin_console_serves_the_reports_page_script() {
    let (app, _state, _tmp) = test_server();
    let req = Request::get("/admin/assets/admin-reports.js").body(Body::empty()).unwrap();
    let resp = app.oneshot(req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let body = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    let script = String::from_utf8(body.to_vec()).unwrap();
    assert!(script.contains("DDReportsAdmin"));
    assert!(!script.contains("innerHTML"), "report text from visitors must only be set as text");
}

fn server_with_policy(policy: Value) -> (Router, Arc<AppState>, TempDir) {
    let (_, state, tmp) = test_server();
    let mut settings = RuntimeSettings::default();
    settings.share_policy = serde_json::from_value(policy).unwrap();
    state.apply_and_persist_settings(settings).unwrap();
    (build_router(state.clone()), state, tmp)
}

async fn report_from(app: &Router, code: &str, ip: impl Into<std::net::IpAddr>) -> StatusCode {
    use axum::extract::ConnectInfo;
    let mut req = Request::post(format!("/api/s/{code}/report"))
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(r#"{"reason":"malware"}"#))
        .unwrap();
    req.extensions_mut().insert(ConnectInfo(std::net::SocketAddr::new(ip.into(), 40000)));
    app.clone().oneshot(req).await.unwrap().status()
}

#[tokio::test]
async fn ipv6_reporters_share_one_network_bucket() {
    let (app, _, _tmp) = server_with_policy(json!({"auto_takedown_reports": 2}));
    let owner = register(&app, "owner").await;
    let (_, share) = shared_file(&app, &owner, b"example").await;
    for ip in ["2001:db8::1", "2001:db8::2"] {
        assert_eq!(report_from(&app, &share.code, ip.parse::<std::net::IpAddr>().unwrap()).await, StatusCode::ACCEPTED);
    }
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::OK);
}

#[tokio::test]
async fn daily_share_cap_and_new_account_wait() {
    let (app, _state, _tmp) = server_with_policy(json!({"max_shares_per_day": 2}));
    let owner = register(&app, "owner").await;
    let (first, _) = shared_file(&app, &owner, b"one").await;
    share_item(&app, &owner, &first.id).await.expect("second share today");
    let (status, body) = share_item(&app, &owner, &first.id).await.unwrap_err();
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{body}");

    let (app, _state, _tmp) = server_with_policy(json!({"new_account_share_hours": 24}));
    let fresh = register(&app, "fresh").await;
    let (status, item) = call(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&fresh),
        Some(json!({"kind": "text", "name": "note", "size": 2, "transfer_mode": "cloud_cached", "text_content": "hi", "device_id": "dev"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{item}");
    let (status, body) = share_item(&app, &fresh, item["id"].as_str().unwrap()).await.unwrap_err();
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    assert!(body.to_string().contains("24"), "{body}");
}

#[tokio::test]
async fn enough_distinct_reporters_take_a_share_offline_until_reviewed() {
    let (app, state, _tmp) = server_with_policy(json!({"auto_takedown_reports": 2}));
    let owner = register(&app, "owner").await;
    let (_, share) = shared_file(&app, &owner, b"suspicious").await;
    assert_eq!(report_from(&app, &share.code, [10, 0, 0, 1]).await, StatusCode::ACCEPTED);
    assert_eq!(report_from(&app, &share.code, [10, 0, 0, 1]).await, StatusCode::ACCEPTED);
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::OK, "one reporter twice is not enough");
    assert_eq!(report_from(&app, &share.code, [10, 0, 0, 2]).await, StatusCode::ACCEPTED);
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::UNAVAILABLE_FOR_LEGAL_REASONS);
    assert!(state.db.list_audit(100).unwrap().iter().any(|e| e.action == "share.auto_takedown"));

    // Reports stay open for review; dismissing them brings the share back.
    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    let (_, open) = call(&app, "GET", "/api/admin/reports?status=open", Some(&admin), None).await;
    assert_eq!(open.as_array().unwrap().len(), 2);
    assert_eq!(open[0]["taken_down"], true);
    let id = open[0]["id"].as_str().unwrap();
    let (status, _) = call(&app, "POST", &format!("/api/admin/reports/{id}/resolve"), Some(&admin), Some(json!({"action": "dismiss"}))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::OK);
}

#[tokio::test]
async fn dismissing_later_reports_keeps_a_manual_takedown() {
    let (app, _state, _tmp) = server_with_policy(json!({}));
    let owner = register(&app, "owner").await;
    let (_, share) = shared_file(&app, &owner, b"bad").await;
    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    assert_eq!(report_from(&app, &share.code, [10, 0, 0, 1]).await, StatusCode::ACCEPTED);
    let (_, open) = call(&app, "GET", "/api/admin/reports?status=open", Some(&admin), None).await;
    let first = open[0]["id"].as_str().unwrap().to_string();
    call(&app, "POST", &format!("/api/admin/reports/{first}/resolve"), Some(&admin), Some(json!({"action": "takedown"}))).await;
    assert_eq!(report_from(&app, &share.code, [10, 0, 0, 2]).await, StatusCode::ACCEPTED);
    let (_, open) = call(&app, "GET", "/api/admin/reports?status=open", Some(&admin), None).await;
    let second = open[0]["id"].as_str().unwrap();
    call(&app, "POST", &format!("/api/admin/reports/{second}/resolve"), Some(&admin), Some(json!({"action": "dismiss"}))).await;
    assert_eq!(meta_status(&app, &share.code).await, StatusCode::UNAVAILABLE_FOR_LEGAL_REASONS);
}

#[tokio::test]
async fn share_traffic_and_optional_takedown_actions() {
    let (app, state, _tmp) = test_server();
    let owner = register(&app, "owner").await;
    let (item, share) = shared_file(&app, &owner, b"abc").await;
    let id = state.db.find_user_by_username("owner").unwrap().unwrap().id;
    let url = format!("/api/s/{}/download", share.code);
    assert_eq!(call(&app, "GET", &url, None, None).await.0, StatusCode::OK);
    assert_eq!(state.db.share_download_bytes(&id).unwrap(), 3);
    assert_eq!(report(&app, &share.code, json!({"reason":"other"})).await, StatusCode::ACCEPTED);
    let admin = admin_login(&app, "test.super@gmail.com", "test-super-password").await;
    let (_, list) = call(&app, "GET", "/api/admin/reports", Some(&admin), None).await;
    let path = format!("/api/admin/reports/{}/resolve", list[0]["id"].as_str().unwrap());
    let action = json!({"action":"takedown","delete_items":true,"disable_user":true});
    assert_eq!(call(&app, "POST", &path, Some(&admin), Some(action.clone())).await.0, StatusCode::OK);
    assert!(state.db.is_user_disabled_or_missing(&id).unwrap());
    assert!(state.db.get_drawer_item(&item.id, &id).unwrap().is_none());
    let reports = state.db.list_share_reports(Some("actioned")).unwrap();
    assert_eq!(reports[0].item_ids, [item.id]);
    assert_eq!(call(&app, "POST", &path, Some(&admin), Some(action)).await.0, StatusCode::NOT_FOUND);
}
