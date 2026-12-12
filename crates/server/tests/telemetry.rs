//! Transfer reports from clients, the Prometheus `/metrics` endpoint and the
//! admin transfer summary.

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
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

const METRICS_TOKEN: &str = "test-metrics-token-0123456789";

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("telemetry.db")).unwrap();
    db.create_admin_account("super-id", "test.super@gmail.com", &hash_password("test-super-password").unwrap(), AdminRole::Super)
        .unwrap();
    let state = AppState::with_full_config(db, "test-jwt-secret".into(), tmp.path().join("blobs"), RuntimeSettings::default(), true);
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, String) {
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
    (status, String::from_utf8_lossy(&bytes).into_owned())
}

async fn register(app: &Router) -> String {
    let (status, body) = call(app, "POST", "/api/auth/register", None, Some(json!({"username": "alice", "password": "test-password"}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"].as_str().unwrap().to_string()
}

fn report(path: &str, outcome: &str, bytes: u64, ms: u64) -> Value {
    json!({"direction": "receive", "path": path, "outcome": outcome, "bytes": bytes, "duration_ms": ms, "platform": "macos"})
}

#[tokio::test]
async fn clients_report_transfers_and_metrics_need_the_token() {
    let (app, state, _tmp) = server();
    let user = register(&app).await;

    // Without a configured token the endpoint does not exist.
    assert_eq!(call(&app, "GET", "/metrics", None, None).await.0, StatusCode::NOT_FOUND);
    state.set_metrics_token(METRICS_TOKEN.to_string());
    assert_eq!(call(&app, "GET", "/metrics", None, None).await.0, StatusCode::UNAUTHORIZED);
    assert_eq!(call(&app, "GET", "/metrics", Some("wrong"), None).await.0, StatusCode::UNAUTHORIZED);

    let batch = json!({"reports": [
        report("p2p_direct", "ok", 1000, 200),
        report("p2p_relay", "ok", 3000, 1500),
        report("cloud", "failed", 0, 100),
        json!({"direction": "send", "path": "p2p_direct", "outcome": "cancelled", "bytes": 10, "duration_ms": 5, "error": "user_cancel"}),
    ]});
    assert_eq!(call(&app, "POST", "/api/telemetry/transfers", None, Some(batch.clone())).await.0, StatusCode::UNAUTHORIZED);
    let (status, body) = call(&app, "POST", "/api/telemetry/transfers", Some(&user), Some(batch)).await;
    assert_eq!(status, StatusCode::NO_CONTENT, "{body}");

    let (status, metrics) = call(&app, "GET", "/metrics", Some(METRICS_TOKEN), None).await;
    assert_eq!(status, StatusCode::OK);
    for line in [
        r#"dropdrawer_transfers_total{direction="receive",path="p2p_direct",outcome="ok"} 1"#,
        r#"dropdrawer_transfers_total{direction="receive",path="p2p_relay",outcome="ok"} 1"#,
        r#"dropdrawer_transfers_total{direction="receive",path="cloud",outcome="failed"} 1"#,
        r#"dropdrawer_transfers_total{direction="send",path="p2p_direct",outcome="cancelled"} 1"#,
        r#"dropdrawer_transfer_bytes_total{direction="receive",path="p2p_relay"} 3000"#,
        r#"dropdrawer_transfer_duration_seconds_sum{direction="receive",path="p2p_relay"} 1.5"#,
        "dropdrawer_websocket_connections 0",
    ] {
        assert!(metrics.contains(line), "missing {line}\n{metrics}");
    }
    assert!(metrics.contains("# TYPE dropdrawer_transfers_total counter"));

    // Daily totals survive a restart and feed the admin console.
    let (_, login) = call(&app, "POST", "/api/admin/login", None, Some(json!({"username": "test.super@gmail.com", "password": "test-super-password"}))).await;
    let admin: Value = serde_json::from_str(&login).unwrap();
    let (status, summary) = call(&app, "GET", "/api/admin/transfers?days=7", Some(admin["token"].as_str().unwrap()), None).await;
    assert_eq!(status, StatusCode::OK, "{summary}");
    let summary: Value = serde_json::from_str(&summary).unwrap();
    let relay = summary.as_array().unwrap().iter().find(|r| r["path"] == "p2p_relay").unwrap();
    assert_eq!(relay["ok"], 1);
    assert_eq!(relay["bytes"], 3000);
}

#[tokio::test]
async fn malformed_or_oversized_reports_are_rejected() {
    let (app, _state, _tmp) = server();
    let user = register(&app).await;
    let post = |body: Value| {
        let (app, user) = (app.clone(), user.clone());
        async move { call(&app, "POST", "/api/telemetry/transfers", Some(&user), Some(body)).await.0 }
    };
    assert_eq!(post(json!({"reports": [report("carrier_pigeon", "ok", 1, 1)]})).await, StatusCode::BAD_REQUEST);
    assert_eq!(post(json!({"reports": [report("cloud", "maybe", 1, 1)]})).await, StatusCode::BAD_REQUEST);
    let mut bad_error = report("cloud", "failed", 0, 1);
    bad_error["error"] = json!("C:\\Users\\alice\\secret.docx not found");
    assert_eq!(post(json!({"reports": [bad_error]})).await, StatusCode::BAD_REQUEST, "error codes carry no paths");
    let many: Vec<Value> = (0..51).map(|_| report("cloud", "ok", 1, 1)).collect();
    assert_eq!(post(json!({"reports": many})).await, StatusCode::PAYLOAD_TOO_LARGE);
    assert_eq!(post(json!({"reports": []})).await, StatusCode::NO_CONTENT);
}
