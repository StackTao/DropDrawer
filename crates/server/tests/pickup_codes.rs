//! One-time 6-digit pickup codes that lead to a share link.

use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    extract::ConnectInfo,
    http::{Request, StatusCode, header},
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("pickup.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<Value>,
    ip: &str,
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
    let resp = app.clone().oneshot(at(req, ip)).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

/// The request as if it came from `ip`.
fn at(mut req: Request<Body>, ip: &str) -> Request<Body> {
    let addr: std::net::SocketAddr = format!("{ip}:40000").parse().unwrap();
    req.extensions_mut().insert(ConnectInfo(addr));
    req
}

async fn share(app: &Router, name: &str) -> (String, String) {
    let (_, auth) = call(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "test-password"})),
        "198.51.100.1",
    )
    .await;
    let token = auth["token"].as_str().unwrap().to_string();
    let (_, item) = call(app, "POST", "/api/drawer/items", Some(&token),
        Some(json!({"device_id": "d", "kind": "text", "name": "note", "size": 4, "text_content": "note",
                    "transfer_mode": "cloud_cached"})), "198.51.100.1").await;
    let (status, link) = call(
        app,
        "POST",
        &format!("/api/drawer/items/{}/share", item["id"].as_str().unwrap()),
        Some(&token),
        Some(json!({})),
        "198.51.100.1",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{link}");
    (token, link["code"].as_str().unwrap().to_string())
}

#[tokio::test]
async fn a_pickup_code_opens_the_share_once() {
    let (app, _state, _tmp) = server();
    let (token, code) = share(&app, "alice").await;
    let (other, _) = share(&app, "bob").await;

    let path = format!("/api/shares/{code}/pickup-code");
    assert_eq!(
        call(&app, "POST", &path, Some(&other), None, "198.51.100.1")
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let (status, pickup) = call(&app, "POST", &path, Some(&token), None, "198.51.100.1").await;
    assert_eq!(status, StatusCode::OK, "{pickup}");
    let pickup_code = pickup["pickup_code"].as_str().unwrap().to_string();
    assert_eq!(pickup_code.len(), 6);
    assert_eq!(pickup["expires_in"], 600);

    let (status, found) = call(
        &app,
        "POST",
        "/api/pickup",
        None,
        Some(json!({"code": pickup_code})),
        "203.0.113.5",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{found}");
    assert_eq!(found["share_path"], format!("/s/{code}"));
    let (status, _) = call(
        &app,
        "POST",
        "/api/pickup",
        None,
        Some(json!({"code": pickup_code})),
        "203.0.113.5",
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "used up");

    // A new code replaces the old one; revoking the share removes it.
    let (_, first) = call(&app, "POST", &path, Some(&token), None, "198.51.100.1").await;
    let (_, second) = call(&app, "POST", &path, Some(&token), None, "198.51.100.1").await;
    let redeem = |c: &Value| json!({"code": c["pickup_code"]});
    if first["pickup_code"] != second["pickup_code"] {
        assert_eq!(
            call(
                &app,
                "POST",
                "/api/pickup",
                None,
                Some(redeem(&first)),
                "203.0.113.6"
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
    }
    assert_eq!(
        call(
            &app,
            "DELETE",
            &format!("/api/shares/{code}"),
            Some(&token),
            None,
            "198.51.100.1"
        )
        .await
        .0
        .is_success(),
        true
    );
    assert_eq!(
        call(
            &app,
            "POST",
            "/api/pickup",
            None,
            Some(redeem(&second)),
            "203.0.113.6"
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn pickup_codes_expire_and_guessing_is_locked_out() {
    let (app, state, _tmp) = server();
    let (token, code) = share(&app, "alice").await;
    let (_, pickup) = call(
        &app,
        "POST",
        &format!("/api/shares/{code}/pickup-code"),
        Some(&token),
        None,
        "198.51.100.1",
    )
    .await;
    let real = pickup["pickup_code"].as_str().unwrap().to_string();

    let mut limited = false;
    for n in 0..20u32 {
        let guess = format!("{:06}", (n * 7919 + 13) % 1_000_000);
        if guess == real {
            continue;
        }
        let (status, _) = call(
            &app,
            "POST",
            "/api/pickup",
            None,
            Some(json!({"code": guess})),
            "203.0.113.7",
        )
        .await;
        if status == StatusCode::TOO_MANY_REQUESTS {
            limited = true;
            break;
        }
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    assert!(limited, "an address is locked out after repeated misses");
    let (status, _) = call(
        &app,
        "POST",
        "/api/pickup",
        None,
        Some(json!({"code": real})),
        "203.0.113.7",
    )
    .await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);

    state.db.expire_pickup_codes_for_test().unwrap();
    let (status, _) = call(
        &app,
        "POST",
        "/api/pickup",
        None,
        Some(json!({"code": real})),
        "203.0.113.8",
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "expired");
}

#[tokio::test]
async fn the_pickup_page_redirects_to_the_share() {
    let (app, _state, _tmp) = server();
    let (token, code) = share(&app, "alice").await;
    let (_, pickup) = call(
        &app,
        "POST",
        &format!("/api/shares/{code}/pickup-code"),
        Some(&token),
        None,
        "198.51.100.1",
    )
    .await;

    let page = Request::get("/p")
        .header(header::ACCEPT_LANGUAGE, "en")
        .body(Body::empty())
        .unwrap();
    let resp = app.clone().oneshot(page).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let csp = resp.headers()[header::CONTENT_SECURITY_POLICY]
        .to_str()
        .unwrap()
        .to_string();
    assert!(
        csp.contains("script-src 'none'") && csp.contains("form-action 'self'"),
        "{csp}"
    );
    let html = String::from_utf8(
        axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(html.contains("<html lang=\"en\"") && html.contains("name=\"code\""));

    let form = format!("code={}", pickup["pickup_code"].as_str().unwrap());
    let post = Request::post("/p")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(form.clone()))
        .unwrap();
    let resp = app.clone().oneshot(at(post, "203.0.113.9")).await.unwrap();
    assert_eq!(resp.status(), StatusCode::SEE_OTHER);
    assert_eq!(resp.headers()[header::LOCATION], format!("/s/{code}"));

    let again = Request::post("/p")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(form))
        .unwrap();
    let resp = app.clone().oneshot(at(again, "203.0.113.9")).await.unwrap();
    assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    let html = String::from_utf8(
        axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(
        html.contains("name=\"code\""),
        "the form is shown again with the error"
    );
}
