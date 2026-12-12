//! Terms of service: shown at sign-up, required when the admin sets a version,
//! and re-accepted after the version changes.

use std::sync::Arc;

use axum::{
    body::Body,
    http::{header, Request, StatusCode},
    Router,
};
use dropdrawer_server::{db::Database, routes::build_router, settings::RuntimeSettings, state::AppState};
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

fn server(terms: Value) -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("terms.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    set_terms(&state, terms);
    (build_router(state.clone()), state, tmp)
}

fn set_terms(state: &AppState, terms: Value) {
    let mut settings: RuntimeSettings = state.runtime_settings();
    settings.terms = serde_json::from_value(terms).unwrap();
    state.apply_and_persist_settings(settings).unwrap();
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>, lang: &str) -> (StatusCode, String) {
    let mut builder = Request::builder().method(method).uri(uri).header(header::ACCEPT_LANGUAGE, lang);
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

async fn get_json(app: &Router, uri: &str, token: Option<&str>) -> Value {
    let (status, body) = call(app, "GET", uri, token, None, "zh-CN").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str(&body).unwrap()
}

async fn register(app: &Router, name: &str, accepted: Option<&str>) -> (StatusCode, Value) {
    let mut body = json!({"username": name, "password": "test-password"});
    if let Some(version) = accepted {
        body["accepted_terms_version"] = json!(version);
    }
    let (status, text) = call(app, "POST", "/api/auth/register", None, Some(body), "zh-CN").await;
    (status, serde_json::from_str(&text).unwrap_or(json!(text)))
}

#[tokio::test]
async fn servers_without_terms_keep_the_old_sign_up() {
    let (app, _state, _tmp) = server(json!({}));
    let config = get_json(&app, "/api/auth/config", None).await;
    assert!(config.get("terms").is_none_or(Value::is_null), "{config}");
    let (status, auth) = register(&app, "alice", None).await;
    assert_eq!(status, StatusCode::OK, "{auth}");
    let token = auth["token"].as_str().unwrap();
    let client = get_json(&app, "/api/client/config", Some(token)).await;
    assert_eq!(client["terms_outdated"], json!(false));
}

#[tokio::test]
async fn sign_up_requires_the_current_version_and_changes_ask_again() {
    let (app, state, _tmp) = server(json!({"version": "2026-12"}));
    let config = get_json(&app, "/api/auth/config", None).await;
    assert_eq!(config["terms"], json!({"version": "2026-12", "url": "/terms"}));

    assert_eq!(register(&app, "bob", None).await.0, StatusCode::BAD_REQUEST);
    assert_eq!(register(&app, "bob", Some("2026-01")).await.0, StatusCode::BAD_REQUEST);
    let (status, auth) = register(&app, "bob", Some("2026-12")).await;
    assert_eq!(status, StatusCode::OK, "{auth}");
    let token = auth["token"].as_str().unwrap().to_string();
    let client = get_json(&app, "/api/client/config", Some(&token)).await;
    assert_eq!(client["terms_outdated"], json!(false));
    assert_eq!(client["terms"]["version"], "2026-12");

    set_terms(&state, json!({"version": "2027-03", "url": "https://example.com/terms"}));
    let client = get_json(&app, "/api/client/config", Some(&token)).await;
    assert_eq!(client["terms_outdated"], json!(true));
    assert_eq!(client["terms"]["url"], "https://example.com/terms");
    let accept = |version: &'static str| {
        let (app, token) = (app.clone(), token.clone());
        async move { call(&app, "POST", "/api/auth/me/terms", Some(&token), Some(json!({"version": version})), "en").await.0 }
    };
    assert_eq!(accept("2026-12").await, StatusCode::BAD_REQUEST, "only the current version can be accepted");
    assert_eq!(accept("2027-03").await, StatusCode::NO_CONTENT);
    let client = get_json(&app, "/api/client/config", Some(&token)).await;
    assert_eq!(client["terms_outdated"], json!(false));
}

#[tokio::test]
async fn the_built_in_terms_page_follows_the_language() {
    let (app, _state, _tmp) = server(json!({"version": "2026-12"}));
    let (status, zh) = call(&app, "GET", "/terms", None, None, "zh-CN").await;
    assert_eq!(status, StatusCode::OK);
    assert!(zh.contains("<html lang=\"zh-CN\"") && zh.contains("服务条款") && zh.contains("2026-12"), "{zh}");
    let (_, en) = call(&app, "GET", "/terms", None, None, "en-US").await;
    assert!(en.contains("<html lang=\"en\"") && en.contains("Terms of Service"), "{en}");
    assert!(en.contains("/privacy"), "links to the privacy notice");
}
