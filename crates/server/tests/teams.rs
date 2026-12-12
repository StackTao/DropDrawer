//! Team drawers (docs/TEAMS.md): teams, roles, invites and the audit log.

use std::sync::Arc;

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

async fn call(app: &Router, method: Method, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let mut builder = Request::builder()
        .method(method)
        .uri(uri)
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-forwarded-for", "203.0.113.7");
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    let body = body.map(|b| Body::from(serde_json::to_vec(&b).unwrap())).unwrap_or_else(Body::empty);
    let resp = app.clone().oneshot(builder.body(body).unwrap()).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn post(app: &Router, uri: &str, token: &str, body: Value) -> (StatusCode, Value) {
    call(app, Method::POST, uri, Some(token), Some(body)).await
}

async fn get(app: &Router, uri: &str, token: &str) -> (StatusCode, Value) {
    call(app, Method::GET, uri, Some(token), None).await
}

async fn register(app: &Router, name: &str) -> String {
    let (status, body) = call(
        app,
        Method::POST,
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "test-password"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().to_string()
}

async fn create_team(app: &Router, token: &str, name: &str) -> String {
    let (status, body) = post(app, "/api/teams", token, json!({"name": name})).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["role"], "owner");
    body["id"].as_str().unwrap().to_string()
}

async fn invite(app: &Router, token: &str, team: &str, body: Value) -> String {
    let (status, invite) = post(app, &format!("/api/teams/{team}/invites"), token, body).await;
    assert_eq!(status, StatusCode::OK, "{invite}");
    invite["code"].as_str().unwrap().to_string()
}

async fn join(app: &Router, token: &str, code: &str) -> (StatusCode, Value) {
    post(app, "/api/teams/join", token, json!({"code": code})).await
}

fn roles(members: &Value) -> Vec<(String, String)> {
    let mut out: Vec<_> = members
        .as_array()
        .unwrap()
        .iter()
        .map(|m| (m["username"].as_str().unwrap().to_string(), m["role"].as_str().unwrap().to_string()))
        .collect();
    out.sort();
    out
}

#[tokio::test]
async fn an_invite_adds_members_and_everyone_sees_the_team() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = create_team(&app, &alice, "Design").await;

    let code = invite(&app, &alice, &team, json!({})).await;
    let (status, joined) = join(&app, &bob, &code).await;
    assert_eq!(status, StatusCode::OK, "{joined}");
    assert_eq!((joined["id"].as_str(), joined["role"].as_str()), (Some(team.as_str()), Some("member")));

    let (_, teams) = get(&app, "/api/teams", &bob).await;
    assert_eq!(teams[0]["name"], "Design");
    assert_eq!(teams[0]["member_count"], 2);
    let (status, members) = get(&app, &format!("/api/teams/{team}/members"), &bob).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(roles(&members), [("alice".into(), "owner".into()), ("bob".into(), "member".into())]);

    // Single-use by default: a third account cannot reuse the code.
    let carol = register(&app, "carol").await;
    assert_eq!(join(&app, &carol, &code).await.0, StatusCode::NOT_FOUND);
    // Joining again with a fresh code is harmless.
    let again = invite(&app, &alice, &team, json!({"max_uses": 5})).await;
    assert_eq!(join(&app, &bob, &again).await.0, StatusCode::OK);
    assert_eq!(join(&app, &carol, &again).await.0, StatusCode::OK);
    let (_, members) = get(&app, &format!("/api/teams/{team}/members"), &alice).await;
    assert_eq!(members.as_array().unwrap().len(), 3);
}

#[tokio::test]
async fn outsiders_see_nothing_and_members_cannot_manage() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let mallory = register(&app, "mallory").await;
    let team = create_team(&app, &alice, "Ops").await;
    let code = invite(&app, &alice, &team, json!({})).await;
    join(&app, &bob, &code).await;

    // Non-members get 404 everywhere, never a hint that the team exists.
    for uri in ["members", "audit"] {
        assert_eq!(get(&app, &format!("/api/teams/{team}/{uri}"), &mallory).await.0, StatusCode::NOT_FOUND);
    }
    assert_eq!(post(&app, &format!("/api/teams/{team}/invites"), &mallory, json!({})).await.0, StatusCode::NOT_FOUND);
    let (status, _) = call(&app, Method::DELETE, &format!("/api/teams/{team}"), Some(&mallory), None).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(get(&app, "/api/teams", &mallory).await.1, json!([]));

    // A member can read but not invite, rename, audit or change roles.
    assert_eq!(post(&app, &format!("/api/teams/{team}/invites"), &bob, json!({})).await.0, StatusCode::FORBIDDEN);
    assert_eq!(get(&app, &format!("/api/teams/{team}/audit"), &bob).await.0, StatusCode::FORBIDDEN);
    let (status, _) = call(&app, Method::PATCH, &format!("/api/teams/{team}"), Some(&bob), Some(json!({"name": "x"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let alice_id = member_id(&app, &alice, &team, "alice").await;
    let (status, _) = call(
        &app,
        Method::PATCH,
        &format!("/api/teams/{team}/members/{alice_id}"),
        Some(&bob),
        Some(json!({"role": "member"})),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}

async fn member_id(app: &Router, token: &str, team: &str, username: &str) -> String {
    let (_, members) = get(app, &format!("/api/teams/{team}/members"), token).await;
    members
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["username"] == username)
        .and_then(|m| m["user_id"].as_str())
        .unwrap()
        .to_string()
}

#[tokio::test]
async fn roles_follow_the_owner_admin_member_rules() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let carol = register(&app, "carol").await;
    let team = create_team(&app, &alice, "Lab").await;
    // Only the owner may invite admins.
    let admin_code = invite(&app, &alice, &team, json!({"role": "admin"})).await;
    join(&app, &bob, &admin_code).await;
    assert_eq!(
        post(&app, &format!("/api/teams/{team}/invites"), &bob, json!({"role": "admin"})).await.0,
        StatusCode::FORBIDDEN
    );
    let member_code = invite(&app, &bob, &team, json!({"role": "member"})).await;
    join(&app, &carol, &member_code).await;
    let (alice_id, bob_id, carol_id) = (
        member_id(&app, &alice, &team, "alice").await,
        member_id(&app, &alice, &team, "bob").await,
        member_id(&app, &alice, &team, "carol").await,
    );
    let members = |id: &str| format!("/api/teams/{team}/members/{id}");

    // An admin cannot remove the owner, and the owner cannot just leave.
    assert_eq!(call(&app, Method::DELETE, &members(&alice_id), Some(&bob), None).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&app, Method::DELETE, &members(&alice_id), Some(&alice), None).await.0, StatusCode::CONFLICT);
    // Admins cannot change roles; the owner can, and can hand over ownership.
    let promote = Some(json!({"role": "admin"}));
    assert_eq!(call(&app, Method::PATCH, &members(&carol_id), Some(&bob), promote.clone()).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&app, Method::PATCH, &members(&carol_id), Some(&alice), Some(json!({"role": "boss"}))).await.0, StatusCode::BAD_REQUEST);
    let (status, _) = call(&app, Method::PATCH, &members(&bob_id), Some(&alice), Some(json!({"role": "owner"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, list) = get(&app, &format!("/api/teams/{team}/members"), &alice).await;
    assert_eq!(
        roles(&list),
        [("alice".into(), "admin".into()), ("bob".into(), "owner".into()), ("carol".into(), "member".into())]
    );
    // Now alice may leave, and an admin removing a member works.
    assert_eq!(call(&app, Method::DELETE, &members(&carol_id), Some(&alice), None).await.0, StatusCode::OK);
    assert_eq!(call(&app, Method::DELETE, &members(&alice_id), Some(&alice), None).await.0, StatusCode::OK);
    // Removed members lose access on the very next request.
    assert_eq!(get(&app, &format!("/api/teams/{team}/members"), &carol).await.0, StatusCode::NOT_FOUND);
    assert_eq!(get(&app, "/api/teams", &alice).await.1, json!([]));

    let (status, audit) = get(&app, &format!("/api/teams/{team}/audit"), &bob).await;
    assert_eq!(status, StatusCode::OK, "{audit}");
    let actions: Vec<&str> = audit.as_array().unwrap().iter().map(|e| e["action"].as_str().unwrap()).collect();
    for expected in ["team.create", "invite.create", "member.join", "member.role", "member.remove", "member.leave"] {
        assert!(actions.contains(&expected), "{expected} missing from {actions:?}");
    }
}

#[tokio::test]
async fn invites_expire_and_bad_codes_are_rate_limited() {
    let (app, state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = create_team(&app, &alice, "Q").await;
    let code = invite(&app, &alice, &team, json!({})).await;
    state.db.expire_team_invites_for_test(&team).unwrap();
    assert_eq!(join(&app, &bob, &code).await.0, StatusCode::NOT_FOUND);

    assert_eq!(post(&app, &format!("/api/teams/{team}/invites"), &alice, json!({"max_uses": 0})).await.0, StatusCode::BAD_REQUEST);
    // The expired code was the first of ten misses.
    for _ in 0..9 {
        assert_eq!(join(&app, &bob, "not-a-real-code").await.0, StatusCode::NOT_FOUND);
    }
    let good = invite(&app, &alice, &team, json!({})).await;
    assert_eq!(join(&app, &bob, &good).await.0, StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn names_are_validated_and_the_owner_can_rename_and_delete() {
    let (app, _state, _tmp) = server();
    let alice = register(&app, "alice").await;
    for bad in ["", "   ", &"x".repeat(65)] {
        assert_eq!(post(&app, "/api/teams", &alice, json!({"name": bad})).await.0, StatusCode::BAD_REQUEST);
    }
    let team = create_team(&app, &alice, "  Old  ").await;
    let (_, teams) = get(&app, "/api/teams", &alice).await;
    assert_eq!(teams[0]["name"], "Old");
    let (status, _) = call(&app, Method::PATCH, &format!("/api/teams/{team}"), Some(&alice), Some(json!({"name": "New"}))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(get(&app, "/api/teams", &alice).await.1[0]["name"], "New");
    let (status, _) = call(&app, Method::DELETE, &format!("/api/teams/{team}"), Some(&alice), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(get(&app, "/api/teams", &alice).await.1, json!([]));
}
