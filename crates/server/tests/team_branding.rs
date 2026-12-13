//! Branded team share pages (#25, docs/TEAMS.md §12): who may brand them,
//! what the page shows, logos, plans, and custom domains.

use std::sync::Arc;

use axum::{
    body::Body,
    http::{header, Request, StatusCode},
    Router,
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

const PNG: &[u8] = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR";

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("brand.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn raw(app: &Router, method: &str, uri: &str, token: Option<&str>, host: Option<&str>, body: Body) -> (StatusCode, Vec<u8>) {
    let mut req = Request::builder().method(method).uri(uri).header(header::CONTENT_TYPE, "application/json");
    if let Some(token) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    if let Some(host) = host {
        req = req.header(header::HOST, host);
    }
    let resp = app.clone().oneshot(req.body(body).unwrap()).await.unwrap();
    let status = resp.status();
    (status, axum::body::to_bytes(resp.into_body(), 1 << 22).await.unwrap().to_vec())
}

async fn call(app: &Router, method: &str, uri: &str, token: &str, body: Option<Value>) -> (StatusCode, Value) {
    let body = body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty);
    let (status, bytes) = raw(app, method, uri, Some(token), Some("drop.example.com"), body).await;
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn page(app: &Router, code: &str, host: &str) -> (StatusCode, String) {
    let (status, bytes) = raw(app, "GET", &format!("/s/{code}"), None, Some(host), Body::empty()).await;
    (status, String::from_utf8_lossy(&bytes).into_owned())
}

async fn register(app: &Router, name: &str) -> String {
    let body = Body::from(json!({"username": name, "password": "test-password"}).to_string());
    let (_, bytes) = raw(app, "POST", "/api/auth/register", None, None, body).await;
    serde_json::from_slice::<Value>(&bytes).unwrap()["token"].as_str().unwrap().into()
}

/// A shared text item in `space`.
async fn shared(app: &Router, token: &str, space: &str) -> String {
    let item = json!({"device_id": "d", "kind": "text", "name": "note", "size": 5, "text_content": "hello", "transfer_mode": "cloud_cached"});
    let (status, item) = call(app, "POST", &format!("/api/drawer/items?space={space}"), token, Some(item)).await;
    assert_eq!(status, StatusCode::OK, "{item}");
    let (status, share) = call(app, "POST", &format!("/api/drawer/items/{}/share", item["id"].as_str().unwrap()), token, Some(json!({}))).await;
    assert_eq!(status, StatusCode::OK, "{share}");
    share["code"].as_str().unwrap().into()
}

/// Alice owns a team; Bob is a plain member.
async fn team(app: &Router) -> (String, String, String) {
    let alice = register(app, "alice").await;
    let bob = register(app, "bob").await;
    let (_, team) = call(app, "POST", "/api/teams", &alice, Some(json!({"name": "Studio"}))).await;
    let team = team["id"].as_str().unwrap().to_owned();
    let (_, invite) = call(app, "POST", &format!("/api/teams/{team}/invites"), &alice, Some(json!({}))).await;
    let (status, _) = call(app, "POST", "/api/teams/join", &bob, Some(json!({"code": invite["code"]}))).await;
    assert_eq!(status, StatusCode::OK);
    (alice, bob, team)
}

#[tokio::test]
async fn team_admins_brand_their_share_pages() {
    let (app, _state, _tmp) = server();
    let (alice, bob, team) = team(&app).await;
    let uri = format!("/api/teams/{team}/branding");
    let brand = json!({"display_name": "<Studio> & Co", "accent_color": "#FF3300", "background_color": "#101820"});
    assert_eq!(call(&app, "PUT", &uri, &bob, Some(brand.clone())).await.0, StatusCode::FORBIDDEN);
    let (status, saved) = call(&app, "PUT", &uri, &alice, Some(brand)).await;
    assert_eq!(status, StatusCode::OK, "{saved}");
    assert_eq!(saved["accent_color"], "#ff3300");
    assert_eq!(call(&app, "GET", &uri, &bob, None).await.1["display_name"], "<Studio> & Co");
    let bad = json!({"display_name": "x", "accent_color": "red;}body{display:none"});
    assert_eq!(call(&app, "PUT", &uri, &alice, Some(bad)).await.0, StatusCode::BAD_REQUEST);

    let team_code = shared(&app, &bob, &format!("team:{team}")).await;
    let (status, html) = page(&app, &team_code, "drop.example.com").await;
    assert_eq!(status, StatusCode::OK);
    assert!(html.contains("<span>&lt;Studio&gt; &amp; Co</span>"), "brand name is escaped");
    assert!(html.contains("--launch:#ff3300") && html.contains("--top:#101820"));
    assert!(!html.contains("<Studio>"));

    // Personal shares keep the default page.
    let own_code = shared(&app, &bob, "personal").await;
    let (_, html) = page(&app, &own_code, "drop.example.com").await;
    assert!(!html.contains("Studio") && !html.contains("--launch:#ff3300"));
    assert!(html.contains("/admin/assets/logo.svg"));
}

#[tokio::test]
async fn logos_are_images_only_and_served_inert() {
    let (app, _state, _tmp) = server();
    let (alice, bob, team) = team(&app).await;
    let uri = format!("/api/teams/{team}/branding/logo");
    let svg = Body::from("<svg xmlns='http://www.w3.org/2000/svg' onload='alert(1)'/>");
    assert_eq!(raw(&app, "PUT", &uri, Some(&alice), None, svg).await.0, StatusCode::BAD_REQUEST);
    assert_eq!(raw(&app, "PUT", &uri, Some(&bob), None, Body::from(PNG)).await.0, StatusCode::FORBIDDEN);
    let big = [PNG, &vec![0u8; 300 * 1024]].concat();
    assert_eq!(raw(&app, "PUT", &uri, Some(&alice), None, Body::from(big)).await.0, StatusCode::PAYLOAD_TOO_LARGE);
    let (status, body) = raw(&app, "PUT", &uri, Some(&alice), None, Body::from(PNG)).await;
    assert_eq!(status, StatusCode::OK);
    let info: Value = serde_json::from_slice(&body).unwrap();
    let logo_url = info["logo_url"].as_str().unwrap().to_owned();

    let resp = app.clone().oneshot(Request::get(&logo_url).body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    assert_eq!(resp.headers()[header::CONTENT_TYPE], "image/png");
    assert_eq!(resp.headers()[header::X_CONTENT_TYPE_OPTIONS], "nosniff");
    let code = shared(&app, &bob, &format!("team:{team}")).await;
    assert!(page(&app, &code, "drop.example.com").await.1.contains(&logo_url));

    assert_eq!(raw(&app, "DELETE", &uri, Some(&alice), None, Body::empty()).await.0, StatusCode::OK);
    let resp = app.clone().oneshot(Request::get(&logo_url).body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(resp.status(), StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn plans_without_branding_fall_back_to_the_default_page() {
    let (app, state, _tmp) = server();
    let (alice, bob, team) = team(&app).await;
    let uri = format!("/api/teams/{team}/branding");
    let (status, _) = call(&app, "PUT", &uri, &alice, Some(json!({"display_name": "Studio Brand"}))).await;
    assert_eq!(status, StatusCode::OK);
    let code = shared(&app, &bob, &format!("team:{team}")).await;
    assert!(page(&app, &code, "drop.example.com").await.1.contains("Studio Brand"));

    // Billing on, and the owner's (default) plan has no branded pages.
    let mut settings = state.runtime_settings();
    settings.billing = serde_json::from_value(json!({
        "enabled": true, "plans": [{"id": "free", "name": "Free", "is_default": true, "features": {"teams": true}}]
    }))
    .unwrap();
    state.apply_and_persist_settings(settings).unwrap();
    assert!(!page(&app, &code, "drop.example.com").await.1.contains("Studio Brand"));
    assert_eq!(call(&app, "PUT", &uri, &alice, Some(json!({"display_name": "x"}))).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&app, "GET", &uri, &bob, None).await.1["allowed"], false);
}

#[tokio::test]
async fn a_custom_domain_serves_only_its_teams_shares() {
    let (app, _state, _tmp) = server();
    let (alice, bob, team) = team(&app).await;
    let uri = format!("/api/teams/{team}/branding");
    // The address the API was reached on is the server's own.
    let own = json!({"display_name": "Studio", "custom_domain": "drop.example.com"});
    assert_eq!(call(&app, "PUT", &uri, &alice, Some(own)).await.0, StatusCode::BAD_REQUEST);
    let domain = json!({"display_name": "Studio", "custom_domain": "Files.Studio.example"});
    let (status, saved) = call(&app, "PUT", &uri, &alice, Some(domain.clone())).await;
    assert_eq!(status, StatusCode::OK, "{saved}");
    assert_eq!(saved["custom_domain"], "files.studio.example");

    // Another team can't claim it.
    let carol = register(&app, "carol").await;
    let (_, other) = call(&app, "POST", "/api/teams", &carol, Some(json!({"name": "Other"}))).await;
    let other_uri = format!("/api/teams/{}/branding", other["id"].as_str().unwrap());
    assert_eq!(call(&app, "PUT", &other_uri, &carol, Some(domain)).await.0, StatusCode::CONFLICT);

    let host = "files.studio.example";
    let team_code = shared(&app, &bob, &format!("team:{team}")).await;
    assert_eq!(page(&app, &team_code, host).await.0, StatusCode::OK);
    let (status, _) = raw(&app, "GET", &format!("/api/s/{team_code}/meta"), None, Some(host), Body::empty()).await;
    assert_eq!(status, StatusCode::OK);
    // Nothing else answers there: other shares, the API, the admin console.
    let own_code = shared(&app, &bob, "personal").await;
    assert_eq!(page(&app, &own_code, host).await.0, StatusCode::NOT_FOUND);
    assert_eq!(raw(&app, "GET", &format!("/api/s/{own_code}/meta"), None, Some(host), Body::empty()).await.0, StatusCode::NOT_FOUND);
    assert_eq!(raw(&app, "GET", "/api/teams", Some(&bob), Some(host), Body::empty()).await.0, StatusCode::NOT_FOUND);
    assert_eq!(raw(&app, "GET", "/admin/", None, Some(host), Body::empty()).await.0, StatusCode::NOT_FOUND);
    // The main address still serves everything.
    assert_eq!(page(&app, &own_code, "drop.example.com").await.0, StatusCode::OK);

    // Removing the domain (or the team) frees it.
    let (status, _) = call(&app, "PUT", &uri, &alice, Some(json!({"display_name": "Studio"}))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(page(&app, &own_code, host).await.0, StatusCode::OK);
}
