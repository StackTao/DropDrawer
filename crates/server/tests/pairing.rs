//! Signing in a new device by scanning a QR code (or typing a 6-digit code)
//! on a device that is already signed in.

use std::sync::Arc;
use std::time::Duration;

use axum::{
    Router,
    body::Body,
    http::{Request, StatusCode, header},
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use serde_json::{Value, json};
use tempfile::TempDir;
use tower::ServiceExt;

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("pairing.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn call(app: &Router, uri: &str, token: Option<&str>, body: Value) -> (StatusCode, Value) {
    let mut builder = Request::builder()
        .method("POST")
        .uri(uri)
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-forwarded-for", "203.0.113.9");
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let req = builder
        .body(Body::from(serde_json::to_vec(&body).unwrap()))
        .unwrap();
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

async fn register(app: &Router, name: &str) -> String {
    let (status, body) = call(
        app,
        "/api/auth/register",
        None,
        json!({"username": name, "password": "test-password"}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().to_string()
}

async fn start(app: &Router) -> Value {
    let (status, body) = call(
        app,
        "/api/auth/pair/start",
        None,
        json!({"device_name": "Office Mac", "platform": "macos"}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    for key in ["id", "poll_key", "approve_key", "code"] {
        assert!(
            body[key].as_str().is_some_and(|v| !v.is_empty()),
            "{key}: {body}"
        );
    }
    assert_eq!(body["code"].as_str().unwrap().len(), 6);
    body
}

fn poll_body(started: &Value) -> Value {
    json!({"id": started["id"], "poll_key": started["poll_key"]})
}

fn link_body(started: &Value) -> Value {
    json!({"id": started["id"], "approve_key": started["approve_key"]})
}

#[tokio::test]
async fn scanning_the_code_signs_the_new_device_in_once() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let started = start(&app).await;

    let (status, pending) = call(&app, "/api/auth/pair/poll", None, poll_body(&started)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        pending,
        Value::Null,
        "nothing until a signed-in device approves"
    );

    // The approving device sees which device it is letting in.
    let (status, info) = call(
        &app,
        "/api/auth/pair/inspect",
        Some(&alice),
        link_body(&started),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{info}");
    assert_eq!(info["device_name"], "Office Mac");
    assert_eq!(info["platform"], "macos");

    assert_eq!(
        call(&app, "/api/auth/pair/approve", None, link_body(&started))
            .await
            .0,
        StatusCode::UNAUTHORIZED
    );
    let (status, body) = call(
        &app,
        "/api/auth/pair/approve",
        Some(&alice),
        link_body(&started),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT, "{body}");

    let (status, auth) = call(&app, "/api/auth/pair/poll", None, poll_body(&started)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(auth["user"]["username"], "alice");
    let token = auth["token"].as_str().unwrap();
    let (status, _) = call(
        &app,
        "/api/auth/me/terms",
        Some(token),
        json!({"version": "none"}),
    )
    .await;
    assert_ne!(status, StatusCode::UNAUTHORIZED, "the issued session works");

    // The session is handed out once.
    assert_eq!(
        call(&app, "/api/auth/pair/poll", None, poll_body(&started))
            .await
            .0,
        StatusCode::GONE
    );
    assert_eq!(
        call(
            &app,
            "/api/auth/pair/approve",
            Some(&alice),
            link_body(&started)
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn the_six_digit_code_works_and_wrong_secrets_do_not() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let started = start(&app).await;

    let wrong_key = json!({"id": started["id"], "approve_key": "not-the-key"});
    assert_eq!(
        call(&app, "/api/auth/pair/inspect", Some(&alice), wrong_key)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let wrong_poll = json!({"id": started["id"], "poll_key": "not-the-key"});
    assert_eq!(
        call(&app, "/api/auth/pair/poll", None, wrong_poll).await.0,
        StatusCode::GONE
    );

    let by_code = json!({"code": started["code"]});
    let (status, info) = call(&app, "/api/auth/pair/inspect", Some(&bob), by_code.clone()).await;
    assert_eq!(status, StatusCode::OK, "{info}");
    assert_eq!(
        call(&app, "/api/auth/pair/approve", Some(&bob), by_code.clone())
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    // A second account cannot take over a request that is already approved.
    assert_eq!(
        call(&app, "/api/auth/pair/approve", Some(&alice), by_code)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
    let (_, auth) = call(&app, "/api/auth/pair/poll", None, poll_body(&started)).await;
    assert_eq!(auth["user"]["username"], "bob");
}

#[tokio::test]
async fn requests_expire_and_code_guessing_is_limited() {
    let (app, state, _tmp) = server();
    let alice = register(&app, "alice").await;

    state.pairing.set_lifetime(Duration::ZERO);
    let started = start(&app).await;
    assert_eq!(
        call(&app, "/api/auth/pair/poll", None, poll_body(&started))
            .await
            .0,
        StatusCode::GONE
    );
    assert_eq!(
        call(
            &app,
            "/api/auth/pair/approve",
            Some(&alice),
            link_body(&started)
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );
    state.pairing.set_lifetime(Duration::from_secs(120));

    let started = start(&app).await;
    let real = started["code"].as_str().unwrap().to_string();
    let mut guesses = 0;
    let mut limited = false;
    for n in 0..30u32 {
        let guess = format!("{:06}", (n * 7919) % 1_000_000);
        if guess == real {
            continue;
        }
        guesses += 1;
        let (status, _) = call(
            &app,
            "/api/auth/pair/approve",
            Some(&alice),
            json!({"code": guess}),
        )
        .await;
        if status == StatusCode::TOO_MANY_REQUESTS {
            limited = true;
            break;
        }
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    assert!(
        limited && guesses <= 11,
        "guessing stops after a few tries ({guesses})"
    );
    let (status, _) = call(
        &app,
        "/api/auth/pair/approve",
        Some(&alice),
        json!({"code": real}),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::TOO_MANY_REQUESTS,
        "even the right code waits out the lock"
    );

    let (status, _) = call(
        &app,
        "/api/auth/pair/start",
        None,
        json!({"device_name": "", "platform": "macos"}),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}
