//! The admin dashboard shows a QR code that points phones at this server.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use dropdrawer_server::{
    auth::hash_password,
    db::{AdminRole, Database},
    routes::build_router,
    settings::RuntimeSettings,
    state::AppState,
};
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

fn server(public_origin: &str) -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("link.db")).unwrap();
    db.create_admin_account(
        "viewer-id",
        "test.viewer@gmail.com",
        &hash_password("test-viewer-password").unwrap(),
        AdminRole::Viewer,
    )
    .unwrap();
    let mut settings = RuntimeSettings::default();
    settings.preview.public_origin = public_origin.to_string();
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".into(),
        tmp.path().join("blobs"),
        settings,
        true,
    );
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

async fn admin(app: &Router) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/api/admin/login",
        None,
        Some(json!({"username": "test.viewer@gmail.com", "password": "test-viewer-password"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().to_string()
}

#[tokio::test]
async fn the_dashboard_link_uses_the_page_origin_when_no_public_address_is_set() {
    let (app, _state, _tmp) = server("");
    let uri = "/api/admin/server-link?origin=https%3A%2F%2Fdrawer.example%3A8443";
    assert_eq!(
        call(&app, "GET", uri, None, None).await.0,
        StatusCode::UNAUTHORIZED
    );
    let token = admin(&app).await;
    let (status, body) = call(&app, "GET", uri, Some(&token), None).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["server"], "https://drawer.example:8443");
    assert_eq!(
        body["link"],
        "dropdrawer://server?url=https%3A%2F%2Fdrawer.example%3A8443"
    );
    assert!(
        body["qr"]
            .as_str()
            .unwrap()
            .starts_with("data:image/svg+xml;base64,")
    );

    for bad in [
        "javascript%3Aalert(1)",
        "https%3A%2F%2Fx.example%2Fpath",
        "",
    ] {
        let (status, _) = call(
            &app,
            "GET",
            &format!("/api/admin/server-link?origin={bad}"),
            Some(&token),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{bad}");
    }
}

#[tokio::test]
async fn a_configured_public_address_wins() {
    let (app, _state, _tmp) = server("https://drop.example");
    let token = admin(&app).await;
    let (status, body) = call(
        &app,
        "GET",
        "/api/admin/server-link?origin=http%3A%2F%2F10.0.0.2%3A8080",
        Some(&token),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["server"], "https://drop.example");
}
