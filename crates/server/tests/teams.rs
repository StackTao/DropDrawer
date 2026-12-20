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

// ---- Team items ----

async fn device(app: &Router, token: &str, name: &str) -> String {
    let (status, body) = post(app, "/api/devices", token, json!({"name": name, "platform": "macos"})).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["id"].as_str().unwrap().to_string()
}

async fn put_file(app: &Router, token: &str, team: Option<&str>, device: &str, bytes: &[u8]) -> Value {
    let uri = match team {
        Some(team) => format!("/api/drawer/items?space=team:{team}"),
        None => "/api/drawer/items".to_string(),
    };
    let (status, item) = post(
        app,
        &uri,
        token,
        json!({"device_id": device, "kind": "file", "name": "plan.pdf", "size": bytes.len(),
               "transfer_mode": "cloud_cached"}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{item}");
    let req = Request::builder()
        .method(Method::PUT)
        .uri(format!("/api/drawer/items/{}/upload", item["id"].as_str().unwrap()))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(bytes.to_vec()))
        .unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::OK);
    item
}

async fn download(app: &Router, token: &str, item: &str) -> (StatusCode, Vec<u8>) {
    let req = Request::builder()
        .uri(format!("/api/drawer/items/{item}/download"))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    (status, axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap().to_vec())
}

fn listen(state: &AppState, user: &str, device: &str) -> tokio::sync::mpsc::Receiver<protocol::WsEvent> {
    let (tx, rx) = tokio::sync::mpsc::channel(32);
    state.connections.insert((user.to_string(), device.to_string()), tx.into());
    rx
}

fn drain(rx: &mut tokio::sync::mpsc::Receiver<protocol::WsEvent>) -> Vec<protocol::WsEvent> {
    std::iter::from_fn(|| rx.try_recv().ok()).collect()
}

async fn user_id(app: &Router, token: &str) -> String {
    get(app, "/api/auth/me", token).await.1["id"].as_str().unwrap().to_string()
}

#[tokio::test]
async fn members_share_a_drawer_that_outsiders_and_leavers_cannot_reach() {
    let (app, state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let mallory = register(&app, "mallory").await;
    let team = create_team(&app, &alice, "Studio").await;
    let code = invite(&app, &alice, &team, json!({})).await;
    join(&app, &bob, &code).await;
    let alice_mac = device(&app, &alice, "Alice Mac").await;
    let bob_mac = device(&app, &bob, "Bob Mac").await;
    let mut bob_socket = listen(&state, &user_id(&app, &bob).await, &bob_mac);
    let mut mallory_socket = listen(&state, &user_id(&app, &mallory).await, "m");

    let item = put_file(&app, &alice, Some(&team), &alice_mac, b"team bytes").await;
    let id = item["id"].as_str().unwrap();
    assert_eq!(item["team_id"], team.as_str());
    assert!(
        drain(&mut bob_socket).iter().any(|e| matches!(e, protocol::WsEvent::ItemAdded(i) if i.id == id)),
        "bob's device hears about the new team item"
    );
    assert!(drain(&mut mallory_socket).is_empty());

    // The team list has it, with who put it there; personal drawers do not.
    let space = format!("/api/drawer/items?space=team:{team}");
    let (status, listed) = get(&app, &space, &bob).await;
    assert_eq!(status, StatusCode::OK, "{listed}");
    assert_eq!(listed[0]["id"], id);
    assert_eq!(listed[0]["added_by"], "alice");
    assert_eq!(listed[0]["owner_device_name"], "Alice Mac");
    assert_eq!(get(&app, "/api/drawer/items", &alice).await.1, json!([]));
    assert_eq!(get(&app, &space, &mallory).await.0, StatusCode::NOT_FOUND);

    // Bob downloads from Alice's storage; outsiders get nothing.
    let plan = get(&app, &format!("/api/drawer/items/{id}/download-plan?requester_device_id={bob_mac}"), &bob).await.1;
    assert_eq!(plan["cloud"]["url"], format!("/api/drawer/items/{id}/download"));
    assert_eq!(download(&app, &bob, id).await, (StatusCode::OK, b"team bytes".to_vec()));
    assert_eq!(download(&app, &mallory, id).await.0, StatusCode::NOT_FOUND);
    assert_eq!(
        get(&app, &format!("/api/drawer/items/{id}/download-plan"), &mallory).await.0,
        StatusCode::NOT_FOUND
    );
    // Only the member who put it there uploads its content.
    let req = Request::builder()
        .method(Method::PUT)
        .uri(format!("/api/drawer/items/{id}/upload"))
        .header(header::AUTHORIZATION, format!("Bearer {bob}"))
        .body(Body::from("overwrite"))
        .unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::NOT_FOUND);
    // Outsiders cannot add to or share from the team either.
    let (status, _) = post(
        &app,
        &space,
        &mallory,
        json!({"device_id": "m", "kind": "text", "name": "x", "size": 1, "text_content": "x", "transfer_mode": "cloud_cached"}),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(post(&app, &format!("/api/drawer/items/{id}/share"), &mallory, json!({})).await.0, StatusCode::NOT_FOUND);
    let (status, share) = post(&app, &format!("/api/drawer/items/{id}/share"), &bob, json!({})).await;
    assert_eq!(status, StatusCode::OK, "{share}");

    // Once Bob leaves, the next request finds nothing.
    let bob_id = user_id(&app, &bob).await;
    let (status, _) = call(&app, Method::DELETE, &format!("/api/teams/{team}/members/{bob_id}"), Some(&bob), None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(drain(&mut bob_socket).iter().any(|e| matches!(e, protocol::WsEvent::TeamsChanged)));
    assert_eq!(download(&app, &bob, id).await.0, StatusCode::NOT_FOUND);
    assert_eq!(get(&app, &space, &bob).await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn any_member_can_remove_team_items_and_the_log_records_it() {
    let (app, state, _tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = create_team(&app, &alice, "Studio").await;
    join(&app, &bob, &invite(&app, &alice, &team, json!({})).await).await;
    let alice_mac = device(&app, &alice, "Alice Mac").await;
    let item = put_file(&app, &alice, Some(&team), &alice_mac, b"bytes").await;
    let id = item["id"].as_str().unwrap();
    let (status, text) = post(
        &app,
        &format!("/api/drawer/items?space=team:{team}"),
        &bob,
        json!({"device_id": "b", "kind": "text", "name": "wifi password", "size": 6,
               "text_content": "hunter", "transfer_mode": "cloud_cached"}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{text}");
    let mut alice_socket = listen(&state, &user_id(&app, &alice).await, &alice_mac);

    let (status, _) = call(&app, Method::DELETE, &format!("/api/drawer/items/{id}"), Some(&bob), None).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert!(drain(&mut alice_socket).iter().any(|e| matches!(e, protocol::WsEvent::ItemDeleted { item_id } if item_id == id)));
    assert!(state.db.list_all_items_put_by(&user_id(&app, &alice).await).unwrap().is_empty());

    let (_, audit) = get(&app, &format!("/api/teams/{team}/audit"), &alice).await;
    let entries: Vec<(String, Value)> = audit
        .as_array()
        .unwrap()
        .iter()
        .map(|e| (e["action"].as_str().unwrap().to_string(), e["detail"].clone()))
        .collect();
    assert!(entries.contains(&("item.add".into(), json!("plan.pdf"))));
    assert!(entries.contains(&("item.remove".into(), json!("plan.pdf"))));
    // Text items are logged without their name or content.
    assert!(entries.contains(&("item.add".into(), Value::Null)));
    assert!(!audit.to_string().contains("hunter") && !audit.to_string().contains("wifi"));
}

#[tokio::test]
async fn deleting_a_team_removes_its_stored_files() {
    let (app, state, tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = create_team(&app, &alice, "Temp").await;
    join(&app, &bob, &invite(&app, &alice, &team, json!({})).await).await;
    let bob_mac = device(&app, &bob, "Bob Mac").await;
    put_file(&app, &bob, Some(&team), &bob_mac, b"team copy").await;
    let personal = put_file(&app, &bob, None, &bob_mac, b"mine").await;
    let stored = |dir: &std::path::Path| {
        walk(dir).into_iter().filter(|p| p.is_file()).count()
    };
    assert_eq!(stored(&tmp.path().join("blobs")), 2);

    let (status, _) = call(&app, Method::DELETE, &format!("/api/teams/{team}"), Some(&alice), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(stored(&tmp.path().join("blobs")), 1);
    let left = state.db.list_all_items_put_by(&user_id(&app, &bob).await).unwrap();
    assert_eq!(left.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), [personal["id"].as_str().unwrap()]);
}

#[tokio::test]
async fn an_owner_closing_their_account_takes_the_team_with_it() {
    let (app, state, tmp) = server();
    let alice = register(&app, "alice").await;
    let bob = register(&app, "bob").await;
    let team = create_team(&app, &alice, "Gone").await;
    join(&app, &bob, &invite(&app, &alice, &team, json!({})).await).await;
    let bob_mac = device(&app, &bob, "Bob Mac").await;
    put_file(&app, &bob, Some(&team), &bob_mac, b"team copy").await;
    let mut bob_socket = listen(&state, &user_id(&app, &bob).await, &bob_mac);

    let (status, body) = post(&app, "/api/auth/me/delete", &alice, json!({"password": "test-password"})).await;
    assert_eq!(status, StatusCode::NO_CONTENT, "{body}");
    assert_eq!(get(&app, "/api/teams", &bob).await.1, json!([]));
    assert!(drain(&mut bob_socket).iter().any(|e| matches!(e, protocol::WsEvent::TeamsChanged)));
    assert_eq!(walk(&tmp.path().join("blobs")).into_iter().filter(|p| p.is_file()).count(), 0);
}

fn walk(dir: &std::path::Path) -> Vec<std::path::PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .flatten()
        .flat_map(|e| {
            let path = e.path();
            if path.is_dir() { walk(&path) } else { vec![path] }
        })
        .collect()
}

#[tokio::test]
async fn encrypted_team_approvals_removal_and_rotation() {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let (app, _, _tmp) = server();
    let key = |n, len| STANDARD.encode(vec![n; len]);
    let owner = register(&app, "owner").await;
    let member = register(&app, "member").await;
    let team = create_team(&app, &owner, "Encrypted").await;
    let endpoint = format!("/api/teams/{team}/keys");
    let items = format!("/api/drawer/items?space=team:{team}");
    assert_eq!(get(&app, &endpoint, &member).await.0, StatusCode::NOT_FOUND);
    let code = invite(&app, &owner, &team, json!({})).await;
    join(&app, &member, &code).await;
    let mut devices = vec![];
    for (user, n) in [(&owner, 1), (&member, 2)] {
        let (_, d) = post(
            &app,
            "/api/devices",
            user,
            json!({"name":"Mac","platform":"macos"}),
        )
        .await;
        assert_eq!(
            post(
                &app,
                "/api/e2ee/enable",
                user,
                json!({
                    "device_id":d["id"], "public_key":key(n,32), "wrapped_account_key":key(3,80),
                    "recovery_wrapped_key":key(4,60)
                })
            )
            .await
            .0,
            StatusCode::OK
        );
        devices.push(d["id"].as_str().unwrap().to_owned());
    }
    let (a, b) = (&devices[0], &devices[1]);
    let grant = |n| json!({"public_key":key(n,32),"sealed":key(n,80)});
    let mut change = json!({"expected_epoch":0,"devices":{a:grant(1)},"items":{},
        "backup_id":"backup","backup":key(5,60)});
    assert_eq!(
        post(&app, &endpoint, &member, change.clone()).await.0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        post(&app, &endpoint, &owner, change.clone()).await.0,
        StatusCode::OK
    );
    assert_eq!(
        post(&app, &endpoint, &owner, change.clone()).await.0,
        StatusCode::CONFLICT
    );
    let plain = json!({"kind":"text","name":"text","size":5,"text_content":"hello","device_id":a,"transfer_mode":"cloud_cached"});
    assert_eq!(
        post(&app, &items, &owner, plain).await.0,
        StatusCode::CONFLICT
    );
    let mut file = json!({"kind":"file","name":"encrypted","size":38,"device_id":b,"transfer_mode":"cloud_cached",
        "encryption":{"scheme":"dde1","plain_size":5,"key_id":"test","key_epoch":1,"chunk_size":4096,
        "wrapped_key":key(8,60),"sealed_name":STANDARD.encode([b"DDE1".as_slice(), &[0;34]].concat())}});
    assert_eq!(
        post(&app, &items, &member, file.clone()).await.0,
        StatusCode::CONFLICT
    );
    let (_, members) = get(&app, &format!("/api/teams/{team}/members"), &owner).await;
    let uid = members
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["username"] == "member")
        .unwrap()["user_id"]
        .as_str()
        .unwrap();
    // The only key holder must not hand over the team and leave it locked.
    let handover = format!("/api/teams/{team}/members/{uid}");
    let next = Some(json!({"role":"owner"}));
    assert_eq!(
        call(&app, Method::PATCH, &handover, Some(&owner), next).await.0,
        StatusCode::CONFLICT
    );
    let approve = json!({"expected_epoch":1,"devices":{b:grant(2)},"items":{}});
    assert_eq!(
        post(&app, &endpoint, &owner, approve.clone()).await.0,
        StatusCode::OK
    );
    let (_, own) = get(&app, &endpoint, &member).await;
    assert_eq!(own["devices"].as_array().unwrap().len(), 1);
    assert_eq!(own["devices"][0]["sealed"], key(2, 80));
    assert!(own["backup"].is_null());
    let (status, created) = post(&app, &items, &member, file.clone()).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    let id = created["id"].as_str().unwrap();
    assert_eq!(
        call(
            &app,
            Method::DELETE,
            &format!("/api/teams/{team}/members/{uid}"),
            Some(&owner),
            None
        )
        .await
        .0,
        StatusCode::OK
    );
    assert_eq!(get(&app, &endpoint, &member).await.0, StatusCode::NOT_FOUND);
    file["device_id"] = json!(a);
    assert_eq!(
        post(&app, &items, &owner, file.clone()).await.0,
        StatusCode::CONFLICT
    );
    assert_eq!(
        post(&app, &endpoint, &owner, approve).await.0,
        StatusCode::CONFLICT
    );
    change["expected_epoch"] = json!(1);
    change["proof"] = json!(key(9, 32));
    change["devices"][a]["sealed"] = json!(key(10, 80));
    assert_eq!(
        post(&app, &endpoint, &owner, change.clone()).await.0,
        StatusCode::CONFLICT
    );
    change["items"] = json!({id:key(11,60)});
    change["devices"][b] = grant(2);
    assert_eq!(
        post(&app, &endpoint, &owner, change.clone()).await.0,
        StatusCode::CONFLICT
    );
    change["devices"].as_object_mut().unwrap().remove(b);
    assert_eq!(
        post(&app, &endpoint, &owner, change).await.0,
        StatusCode::OK
    );
    assert_eq!(
        get(&app, &items, &owner).await.1[0]["encryption"]["wrapped_key"],
        key(11, 60)
    );
    assert_eq!(
        post(&app, &items, &owner, file.clone()).await.0,
        StatusCode::CONFLICT
    );
    file["encryption"]["key_epoch"] = json!(2);
    assert_eq!(post(&app, &items, &owner, file).await.0, StatusCode::OK);
}
