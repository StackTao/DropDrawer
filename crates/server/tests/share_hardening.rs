//! Public share hardening: expired items, text download headers, passcode
//! tickets and the browser-share fallback after a completed LAN transfer.

use std::sync::Arc;
use std::time::Duration;

use axum::{
    body::Body,
    http::{header, HeaderMap, Request, StatusCode},
    Router,
};
use dropdrawer_server::{db::Database, routes::build_router, state::AppState};
use futures_util::{SinkExt, StreamExt};
use protocol::{AuthResponse, DeviceInfo, DrawerItem, ShareLinkInfo, UploadPlan};
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

fn test_server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("test.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("local_blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn request(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    extra: &[(&str, &str)],
    body: Option<Value>,
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    for (name, value) in extra {
        builder = builder.header(*name, *value);
    }
    let req = match body {
        Some(body) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&body).unwrap()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let (status, headers) = (resp.status(), resp.headers().clone());
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024).await.unwrap();
    (status, headers, bytes.to_vec())
}

async fn json<T: serde::de::DeserializeOwned>(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<Value>,
) -> (StatusCode, T) {
    let (status, _, bytes) = request(app, method, uri, token, &[], body).await;
    let parsed = serde_json::from_slice(&bytes)
        .unwrap_or_else(|e| panic!("{status}: {e}: {}", String::from_utf8_lossy(&bytes)));
    (status, parsed)
}

async fn register(app: &Router, name: &str) -> String {
    let (_, auth): (_, AuthResponse) = json(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "test-password"})),
    )
    .await;
    auth.token
}

async fn create_item(app: &Router, token: &str, device: &str, item: Value) -> DrawerItem {
    let mut body = item;
    body["device_id"] = json!(device);
    let (status, item) = json(app, "POST", "/api/drawer/items", Some(token), Some(body)).await;
    assert_eq!(status, StatusCode::OK);
    item
}

async fn upload_local(app: &Router, token: &str, item_id: &str, bytes: &'static [u8]) {
    let (_, plan): (_, UploadPlan) = json(
        app,
        "POST",
        &format!("/api/drawer/items/{item_id}/upload-plan"),
        Some(token),
        Some(json!({})),
    )
    .await;
    let UploadPlan::ServerStreamPut { url, .. } = plan else {
        panic!("expected local disk upload");
    };
    let req = Request::builder()
        .method("PUT")
        .uri(url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(bytes))
        .unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::OK);
}

async fn share(app: &Router, token: &str, item_id: &str, terms: Value) -> ShareLinkInfo {
    let (status, share) = json(
        app,
        "POST",
        &format!("/api/drawer/items/{item_id}/share"),
        Some(token),
        Some(terms),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    share
}

fn file_item(size: u64) -> Value {
    json!({"kind": "file", "name": "report.bin", "size": size, "transfer_mode": "cloud_cached"})
}

#[tokio::test]
async fn incomplete_batch_does_not_create_a_share() {
    let (app, state, _tmp) = test_server();
    let token = register(&app, "batch").await;
    let item = create_item(&app, &token, "mac", file_item(4)).await;
    let existing = share(&app, &token, &item.id, json!({})).await;
    let mut row = state.db.get_share_link(&existing.code).unwrap().unwrap();
    row.code = "newBatchCode".into();
    let result = state.db.create_share_link(&row, &[item.id, "missing-item".into()]);
    assert!(result.is_err());
    assert!(state.db.get_share_link(&row.code).unwrap().is_none());
}

#[tokio::test]
async fn expired_items_are_no_longer_shared_or_downloadable() {
    let (app, state, tmp) = test_server();
    let token = register(&app, "expiry").await;
    let item = create_item(&app, &token, "mac", file_item(4)).await;
    upload_local(&app, &token, &item.id, b"data").await;
    let share = share(&app, &token, &item.id, json!({})).await;
    let base = format!("/api/s/{}", share.code);
    let download = format!("{base}/download");
    assert_eq!(request(&app, "GET", &download, None, &[], None).await.0, StatusCode::OK);

    // Past its TTL, before the cleanup task has run.
    let past = (chrono::Utc::now() - chrono::Duration::minutes(1)).to_rfc3339();
    rusqlite::Connection::open(tmp.path().join("test.db"))
        .unwrap()
        .execute("UPDATE drawer_items SET expires_at = ?1", [past])
        .unwrap();

    let (status, listed): (_, Vec<DrawerItem>) =
        json(&app, "GET", "/api/drawer/items", Some(&token), None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(listed.is_empty());
    assert_eq!(state.db.list_all_drawer_items(&item.user_id).unwrap().len(), 1);
    assert_eq!(
        request(&app, "POST", &format!("/api/drawer/items/{}/share", item.id), Some(&token), &[], Some(json!({}))).await.0,
        StatusCode::NOT_FOUND
    );
    for uri in [format!("{base}/meta"), download] {
        assert_eq!(request(&app, "GET", &uri, None, &[], None).await.0, StatusCode::NOT_FOUND, "{uri}");
    }
    for uri in [
        format!("/api/drawer/items/{}/download-plan?requester_device_id=mac", item.id),
        format!("/api/drawer/items/{}/download", item.id),
    ] {
        assert_eq!(
            request(&app, "GET", &uri, Some(&token), &[], None).await.0,
            StatusCode::NOT_FOUND,
            "{uri}"
        );
    }
}

#[tokio::test]
async fn shared_text_downloads_cannot_run_as_pages() {
    let (app, _state, _tmp) = test_server();
    let token = register(&app, "text-share").await;
    let item = create_item(
        &app,
        &token,
        "mac",
        json!({"kind": "text", "name": "note", "size": 22, "transfer_mode": "cloud_cached",
            "text_content": "<script>alert(1)</script>"}),
    )
    .await;
    let share = share(&app, &token, &item.id, json!({})).await;
    let (status, headers, body) =
        request(&app, "GET", &format!("/api/s/{}/download", share.code), None, &[], None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, b"<script>alert(1)</script>");
    assert_eq!(headers[header::X_CONTENT_TYPE_OPTIONS], "nosniff");
    assert_eq!(headers[header::CONTENT_SECURITY_POLICY], "sandbox");
}

#[tokio::test]
async fn passcodes_stay_out_of_download_urls() {
    let (app, _state, _tmp) = test_server();
    let token = register(&app, "ticket").await;
    let item = create_item(&app, &token, "mac", file_item(6)).await;
    upload_local(&app, &token, &item.id, b"secret").await;
    let share = share(&app, &token, &item.id, json!({"passcode": "提取 1"})).await;
    let base = format!("/api/s/{}", share.code);

    // Metadata unlocks with the percent-encoded header.
    let (status, headers, meta) = request(
        &app,
        "GET",
        &format!("{base}/meta"),
        None,
        &[("x-share-passcode", "%E6%8F%90%E5%8F%96%201")],
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::CACHE_CONTROL], "private, no-store");
    let meta: Value = serde_json::from_slice(&meta).unwrap();
    assert_eq!(meta["locked"], false);
    assert_eq!(meta["items"][0]["id"], item.id);

    let ticket_path = format!("{base}/ticket");
    let (status, _, _) =
        request(&app, "POST", &ticket_path, None, &[], Some(json!({"passcode": "wrong"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, grant): (_, Value) =
        json(&app, "POST", &ticket_path, None, Some(json!({"passcode": "提取 1"}))).await;
    assert_eq!(status, StatusCode::OK);
    let ticket = grant["ticket"].as_str().unwrap();

    let (status, _, body) =
        request(&app, "GET", &format!("{base}/download?ticket={ticket}"), None, &[], None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, b"secret");
    for bad in ["", "1.AAAA", "99999999999.forged"] {
        let (status, _, _) =
            request(&app, "GET", &format!("{base}/download?ticket={bad}"), None, &[], None).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{bad}");
    }
}

#[tokio::test]
async fn delivered_browser_share_has_no_free_fallback() {
    browser_transfer(false, false).await;
}

#[tokio::test]
async fn one_use_preview_can_switch_between_lan_and_cloud_in_either_order() {
    browser_transfer(true, false).await;
    browser_transfer(true, true).await;
}

async fn browser_transfer(use_grant: bool, cloud_first: bool) {
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let (app, state, _tmp) = test_server();
    let token = register(&app, "delivered").await;
    let (_, device): (_, DeviceInfo) = json(
        &app,
        "POST",
        "/api/devices",
        Some(&token),
        Some(json!({"name": "Sender", "platform": "macos", "iroh_node_id": "test-node"})),
    )
    .await;
    let item = create_item(
        &app,
        &token,
        &device.id,
        json!({"kind": "file", "name": "share.txt", "size": 4, "transfer_mode": "p2p_only"}),
    )
    .await;
    upload_local(&app, &token, &item.id, b"test").await;
    let share = share(&app, &token, &item.id, json!({"max_downloads": 1})).await;
    let base = format!("/api/s/{}", share.code);

    let preview = if use_grant {
        let mut body = json!({"item_id": item.id});
        if cloud_first { body["visit"] = visit(&app, &base).await; }
        let (status, issued) = grant(&app, &base, body).await;
        assert_eq!(status, StatusCode::OK);
        issued["grant"].clone()
    } else {
        Value::Null
    };
    let url = format!("{base}/preview/{}?grant={}", item.id, preview.as_str().unwrap_or_default());
    if cloud_first {
        assert_eq!(request(&app, "GET", &url, None, &[], None).await.2, b"test");
    }

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let router = app.clone();
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let (mut sender, _) = connect_async(format!(
        "ws://127.0.0.1:{port}/ws?token={token}&device_id={}",
        device.id
    ))
    .await
    .unwrap();

    // Waits until the server has handled every command sent before.
    async fn sync<S>(sender: &mut S)
    where
        S: SinkExt<Message> + StreamExt<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
        <S as futures_util::Sink<Message>>::Error: std::fmt::Debug,
    {
        sender.send(Message::text(r#"{"type":"ping"}"#)).await.unwrap();
        while let Some(Ok(Message::Text(text))) = sender.next().await {
            if serde_json::from_str::<Value>(&text).unwrap()["type"] == "pong" {
                return;
            }
        }
        panic!("socket closed before pong");
    }

    let session = tokio::time::timeout(Duration::from_secs(4), async {
        sender
            .send(Message::text(r#"{"type":"browser_share_ready","payload":{}}"#))
            .await
            .unwrap();
        sync(&mut sender).await;
        let offer = json!({"item_id": item.id, "preview_grant": preview,
            "sdp": "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"});
        let answer = async {
            while let Some(Ok(Message::Text(text))) = sender.next().await {
                let event: Value = serde_json::from_str(&text).unwrap();
                if event["type"] != "browser_share_offer" {
                    continue;
                }
                sender
                    .send(Message::text(
                        json!({"type": "browser_share_answer", "payload": {
                            "session_id": event["payload"]["session_id"],
                            "sdp": "v=0\r\na=ice-lite\r\na=candidate:1 1 udp 100 192.168.1.3 7777 typ host\r\n",
                        }})
                        .to_string(),
                    ))
                    .await
                    .unwrap();
                return;
            }
            panic!("sender closed before the offer");
        };
        let offer_path = format!("{base}/peer");
        let ((status, answer), ()) = tokio::join!(
            json::<Value>(&app, "POST", &offer_path, None, Some(offer)),
            answer
        );
        assert_eq!(status, StatusCode::OK);
        answer["session"].as_str().unwrap().to_owned()
    })
    .await
    .unwrap();

    let (status, _, _) = request(
        &app,
        "POST",
        &format!("{base}/peer/{session}/claim"),
        None,
        &[],
        Some(json!({"item_id": item.id, "preview_grant": preview})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    if use_grant {
        let fallback = format!("{base}/download?item_id={}&peer_session={session}", item.id);
        assert_eq!(request(&app, "GET", &fallback, None, &[], None).await.0, StatusCode::GONE);
        for suffix in ["", "&download=1"] {
            assert_eq!(request(&app, "GET", &format!("{url}{suffix}"), None, &[], None).await.2, b"test");
        }
    }

    // The source reports that every byte went out over the LAN.
    sender
        .send(Message::text(
            json!({"type": "browser_share_delivered", "payload": {"session_id": session}}).to_string(),
        ))
        .await
        .unwrap();
    sync(&mut sender).await;

    let fallback = format!("{base}/download?item_id={}&peer_session={session}", item.id);
    let (status, _, _) = request(&app, "GET", &fallback, None, &[], None).await;
    assert_eq!(status, StatusCode::GONE, "the one allowed download was used");
    assert_eq!(state.db.get_share_link(&share.code).unwrap().unwrap().download_count, 1);
    server.abort();
    let _ = server.await;
}

const CLIP: &[u8] = b"0123456789abcdef";

/// A shared, cloud-backed clip.mp4 and the share's API base.
async fn shared_clip(app: &Router, terms: Value) -> (String, String, String) {
    let token = register(app, "viewer").await;
    let item = create_item(
        app,
        &token,
        "mac",
        json!({"kind": "file", "name": "clip.mp4", "size": CLIP.len(), "transfer_mode": "cloud_cached"}),
    )
    .await;
    upload_local(app, &token, &item.id, CLIP).await;
    let share = share(app, &token, &item.id, terms).await;
    (token, format!("/api/s/{}", share.code), item.id)
}

async fn grant(app: &Router, base: &str, body: Value) -> (StatusCode, Value) {
    let (status, _, bytes) = request(app, "POST", &format!("{base}/preview-grant"), None, &[], Some(body)).await;
    (status, serde_json::from_slice(&bytes).unwrap_or_else(|_| json!(String::from_utf8_lossy(&bytes))))
}

fn download_count(state: &AppState, base: &str) -> u64 {
    let code = base.rsplit('/').next().unwrap();
    state.db.get_share_link(code).unwrap().unwrap().download_count
}

#[tokio::test]
async fn one_preview_grant_pays_for_every_ranged_read() {
    let (app, state, _tmp) = test_server();
    let (_, base, item_id) = shared_clip(&app, json!({"max_downloads": 2})).await;
    let (status, first) = grant(&app, &base, json!({"item_id": item_id})).await;
    assert_eq!(status, StatusCode::OK, "{first}");
    assert!(first["expires_in"].as_u64().unwrap() > 3600);
    let (_, again) = grant(&app, &base, json!({"item_id": item_id})).await;
    assert_ne!(again["grant"], first["grant"], "two pages behind one IP are independent");
    assert_eq!(download_count(&state, &base), 0);

    let url = format!("{base}/preview/{item_id}?grant={}", first["grant"].as_str().unwrap());
    assert_eq!(request(&app, "HEAD", &url, None, &[], None).await.0, StatusCode::OK);
    assert_eq!(request(&app, "GET", &url, None, &[("range", "bytes=99-")], None).await.0, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(download_count(&state, &base), 0);
    let (status, headers, body) = request(&app, "GET", &url, None, &[("range", "bytes=2-5")], None).await;
    assert_eq!(status, StatusCode::PARTIAL_CONTENT);
    assert_eq!(body, b"2345");
    assert_eq!(headers[header::CONTENT_RANGE], "bytes 2-5/16");
    assert_eq!(headers[header::ACCEPT_RANGES], "bytes");
    assert_eq!(headers[header::CONTENT_TYPE], "video/mp4");
    assert_eq!(headers[header::CONTENT_SECURITY_POLICY], "sandbox");
    assert_eq!(headers["cross-origin-resource-policy"], "same-origin");
    let (status, _, body) = request(&app, "GET", &url, None, &[("range", "bytes=-3")], None).await;
    assert_eq!((status, body.as_slice()), (StatusCode::PARTIAL_CONTENT, &b"def"[..]));
    let (status, headers, _) = request(&app, "GET", &url, None, &[("range", "bytes=16-")], None).await;
    assert_eq!(status, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(headers[header::CONTENT_RANGE], "bytes */16");
    let (status, _, body) = request(&app, "GET", &url, None, &[], None).await;
    assert_eq!((status, body.as_slice()), (StatusCode::OK, CLIP));

    // Saving through the grant is a download, without counting again.
    let (status, headers, body) = request(&app, "GET", &format!("{url}&download=1"), None, &[], None).await;
    assert_eq!((status, body.as_slice()), (StatusCode::OK, CLIP));
    assert!(headers[header::CONTENT_DISPOSITION].to_str().unwrap().starts_with("attachment"));
    assert_eq!(headers[header::CONTENT_TYPE], "application/octet-stream");
    assert!(headers.get("cross-origin-resource-policy").is_none());
    assert_eq!(download_count(&state, &base), 1);

    // A grant reads only its own file of its own share.
    for bad in [
        format!("{base}/preview/{item_id}?grant=forged"),
        format!("{base}/preview/other-item?grant={}", first["grant"].as_str().unwrap()),
    ] {
        assert_eq!(request(&app, "GET", &bad, None, &[], None).await.0, StatusCode::FORBIDDEN, "{bad}");
    }
}

#[tokio::test]
async fn failed_storage_read_costs_nothing_and_paid_ranges_survive_restart() {
    let (app, state, tmp) = test_server();
    let (_, base, id) = shared_clip(&app, json!({"max_downloads": 1})).await;
    let (_, issued) = grant(&app, &base, json!({"item_id": id})).await;
    let url = format!("{base}/preview/{id}?grant={}", issued["grant"].as_str().unwrap());
    let root = tmp.path().join("local_blobs");
    let item = state.db.get_drawer_item_by_id(&id).unwrap().unwrap();
    let (_, _, meta) = request(&app, "GET", &format!("{base}/meta"), None, &[], None).await;
    assert_eq!(serde_json::from_slice::<Value>(&meta).unwrap()["items"][0]["ranges"], true);
    let file = state.user_local_storage_dir(&item.user_id).join(item.storage_path.unwrap());
    let offline = tmp.path().join("offline");
    std::fs::rename(&file, &offline).unwrap();
    let failed = request(&app, "GET", &url, None, &[], None).await.0;
    assert!(!failed.is_success());
    assert_eq!(download_count(&state, &base), 0);
    std::fs::rename(&offline, &file).unwrap();
    let (a, b) = tokio::join!(
        request(&app, "GET", &url, None, &[("range", "bytes=0-1")], None),
        request(&app, "GET", &url, None, &[("range", "bytes=2-3")], None)
    );
    assert_eq!((a.0, b.0), (StatusCode::PARTIAL_CONTENT, StatusCode::PARTIAL_CONTENT));
    assert_eq!(download_count(&state, &base), 1);
    drop(app);
    drop(state);
    // Reopen the schema from before issuance timestamps and range hints.
    let legacy = rusqlite::Connection::open(tmp.path().join("test.db")).unwrap();
    legacy.execute_batch("ALTER TABLE preview_grants DROP COLUMN issued;
                          ALTER TABLE preview_grants DROP COLUMN ranges;").unwrap();
    drop(legacy);
    let db = Database::open(tmp.path().join("test.db")).unwrap();
    let restarted = build_router(AppState::new(db, "test-jwt-secret".into(), root));
    let saved = request(&restarted, "GET", &format!("{url}&download=1"), None, &[], None).await;
    assert_eq!(saved.0, StatusCode::OK);
    assert_eq!(saved.2, CLIP);
}

#[tokio::test]
async fn grants_end_with_the_share_and_respect_settings() {
    let (app, state, _tmp) = test_server();
    let (token, base, item_id) = shared_clip(&app, json!({"max_downloads": 1})).await;
    let (_, granted) = grant(&app, &base, json!({"item_id": item_id})).await;
    let url = format!("{base}/preview/{item_id}?grant={}", granted["grant"].as_str().unwrap());
    let (_, other_page) = grant(&app, &base, json!({"item_id": item_id})).await;
    // Only the first page that reads data gets the last download.
    assert_eq!(request(&app, "GET", &url, None, &[("range", "bytes=0-1")], None).await.0, StatusCode::PARTIAL_CONTENT);
    let other_url = format!("{base}/preview/{item_id}?grant={}", other_page["grant"].as_str().unwrap());
    assert_eq!(request(&app, "GET", &other_url, None, &[], None).await.0, StatusCode::GONE);
    let mut other = Request::post(format!("{base}/preview-grant"))
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(json!({"item_id": item_id}).to_string()))
        .unwrap();
    let peer: std::net::SocketAddr = "203.0.113.9:4000".parse().unwrap();
    other.extensions_mut().insert(axum::extract::ConnectInfo(peer));
    assert_eq!(app.clone().oneshot(other).await.unwrap().status(), StatusCode::GONE);

    // Turning previews off in the admin console stops existing grants too.
    let mut settings = state.runtime_settings();
    settings.preview.enabled = false;
    state.apply_and_persist_settings(settings).unwrap();
    assert_eq!(request(&app, "GET", &url, None, &[], None).await.0, StatusCode::FORBIDDEN);
    let mut settings = state.runtime_settings();
    settings.preview.enabled = true;
    state.apply_and_persist_settings(settings).unwrap();
    assert_eq!(request(&app, "GET", &url, None, &[], None).await.0, StatusCode::OK);

    // Deleting the share ends its grants at once.
    let code = base.rsplit('/').next().unwrap();
    let (status, _, _) = request(&app, "DELETE", &format!("/api/shares/{code}"), Some(&token), &[], None).await;
    assert!(status.is_success());
    assert_eq!(request(&app, "GET", &url, None, &[], None).await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn passcode_shares_grant_previews_only_with_a_ticket() {
    let (app, state, _tmp) = test_server();
    let (_, base, item_id) = shared_clip(&app, json!({"passcode": "2468"})).await;
    let (status, _) = grant(&app, &base, json!({"item_id": item_id})).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, ticket): (_, Value) =
        json(&app, "POST", &format!("{base}/ticket"), None, Some(json!({"passcode": "2468"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (status, granted) = grant(&app, &base, json!({"item_id": item_id, "ticket": ticket["ticket"]})).await;
    assert_eq!(status, StatusCode::OK, "{granted}");
    assert_eq!(download_count(&state, &base), 0);
}

#[tokio::test]
async fn shared_network_has_a_short_issuance_window_and_preserves_paid_grants() {
    let (app, state, tmp) = test_server();
    let (_, base, id) = shared_clip(&app, json!({"max_downloads": 1})).await;
    let body = json!({"item_id": id});
    let (_, first) = grant(&app, &base, body.clone()).await;
    for _ in 1..64 {
        assert_eq!(grant(&app, &base, body.clone()).await.0, StatusCode::OK);
    }
    assert_eq!(grant(&app, &base, body.clone()).await.0, StatusCode::TOO_MANY_REQUESTS);
    let db = rusqlite::Connection::open(tmp.path().join("test.db")).unwrap();
    db.execute("UPDATE preview_grants SET issued=issued-61", []).unwrap();
    assert_eq!(grant(&app, &base, body.clone()).await.0, StatusCode::OK);
    // Fill active slots outside the minute window, first on one network,
    // then across many networks sharing the same link.
    for (count, same_network) in [(256 - 65, true), (512 - 257, false)] {
        if !same_network {
            db.execute("UPDATE preview_grants SET client=digest", []).unwrap();
            assert_eq!(grant(&app, &base, body.clone()).await.0, StatusCode::OK);
        }
        db.execute("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?1)
            INSERT INTO preview_grants(digest,code,item_id,client,expires,issued)
            SELECT hex(randomblob(32)),code,item_id,CASE WHEN ?2 THEN client ELSE hex(randomblob(16)) END,expires,0
            FROM (SELECT * FROM preview_grants LIMIT 1),n", (count, same_network)).unwrap();
        assert_eq!(grant(&app, &base, body.clone()).await.0, StatusCode::TOO_MANY_REQUESTS);
    }
    let url = format!("{base}/preview/{id}?grant={}", first["grant"].as_str().unwrap());
    assert_eq!(request(&app, "GET", &url, None, &[], None).await.2, CLIP);
    assert_eq!(download_count(&state, &base), 1);
}

#[tokio::test]
async fn webdav_ignoring_ranges_is_probed_once_without_spending_a_download() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let (app, state, tmp) = test_server();
    let (_, base, id) = shared_clip(&app, json!({"max_downloads": 1})).await;
    let item = state.db.get_drawer_item_by_id(&id).unwrap().unwrap();
    let probes = Arc::new(AtomicUsize::new(0));
    let seen = probes.clone();
    let dav = Router::new().fallback(move |headers: HeaderMap| {
        if headers.contains_key(header::RANGE) {
            seen.fetch_add(1, Ordering::SeqCst);
        }
        async { CLIP }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}/dav", listener.local_addr().unwrap());
    let server = tokio::spawn(async move { axum::serve(listener, dav).await.unwrap() });
    state.db.create_storage_backend("dav", &item.user_id, "DAV", &protocol::StorageBackendConfig::WebDav {
        base_url, username: "test".into(), password: "test".into(),
    }, false).unwrap();
    let db = rusqlite::Connection::open(tmp.path().join("test.db")).unwrap();
    db.execute("UPDATE drawer_items SET storage_backend_id='dav' WHERE id=?1", [&id]).unwrap();
    let (_, issued) = grant(&app, &base, json!({"item_id": id})).await;
    let url = format!("{base}/preview/{id}?grant={}", issued["grant"].as_str().unwrap());
    let (status, headers, _) = request(&app, "HEAD", &url, None, &[], None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::ACCEPT_RANGES], "none");
    assert_eq!(download_count(&state, &base), 0);
    let (status, headers, bytes) = request(&app, "GET", &url, None, &[("range", "bytes=1-2")], None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::ACCEPT_RANGES], "none");
    assert_eq!(bytes, CLIP);
    assert_eq!(probes.load(Ordering::SeqCst), 1);
    assert_eq!(download_count(&state, &base), 1);
    server.abort();
    let _ = server.await;
}

async fn visit(app: &Router, base: &str) -> Value {
    let (status, body): (_, Value) = json(app, "POST", &format!("{base}/visit"), None, None).await;
    assert_eq!(status, StatusCode::OK);
    body["visit"].clone()
}

#[tokio::test]
async fn one_visit_covers_the_bundle_but_delegates_cannot_access_siblings() {
    let (app, state, _tmp) = test_server();
    let (owner, other, clip) = shared_clip(&app, json!({})).await;
    let file = create_item(&app, &owner, "mac", file_item(3)).await;
    upload_local(&app, &owner, &file.id, b"xyz").await;
    let (_, bundle): (_, ShareLinkInfo) = json(
        &app,
        "POST",
        "/api/shares",
        Some(&owner),
        Some(json!({"item_ids":[clip,file.id],"max_downloads":1})),
    )
    .await;
    let base = format!("/api/s/{}", bundle.code);
    let first = visit(&app, &base).await;
    let second = visit(&app, &base).await;
    let (_, a) = grant(&app, &base, json!({"item_id":clip,"visit":first})).await;
    let (_, b) = grant(
        &app,
        &base,
        json!({"item_id":file.id,"visit":first,"download_only":true}),
    )
    .await;
    let (_, rival) = grant(&app, &base, json!({"item_id":clip,"visit":second})).await;
    let a = a["grant"].as_str().unwrap();
    let b = b["grant"].as_str().unwrap();
    let url = format!("{base}/preview/{clip}?grant={a}");
    let attachment = format!("{base}/preview/{}?grant={b}", file.id);
    for invalid in [
        attachment.clone(),
        attachment.replace("?grant=d.", "?grant=p."),
        format!("{base}/preview/{}?grant={a}", file.id),
        format!("{base}/preview/{clip}?grant={}", first.as_str().unwrap()),
    ] {
        assert!(
            !request(&app, "GET", &invalid, None, &[], None)
                .await
                .0
                .is_success()
        );
    }
    assert!(
        !grant(&app, &other, json!({"item_id":clip,"visit":first}))
            .await
            .0
            .is_success()
    );
    for invalid in [a, a.split('.').nth(1).unwrap()] {
        assert!(
            !grant(&app, &base, json!({"item_id":clip,"visit":invalid}))
                .await
                .0
                .is_success()
        );
    }
    assert_eq!(
        request(
            &app,
            "HEAD",
            &format!("{base}/download?item_id={clip}"),
            None,
            &[],
            None
        )
        .await
        .0,
        StatusCode::OK
    );
    assert_eq!(download_count(&state, &base), 0);
    let save = format!("{attachment}&download=1");
    let (read, download) = tokio::join!(
        request(&app, "GET", &url, None, &[], None),
        request(&app, "GET", &save, None, &[], None)
    );
    assert_eq!(read.2, CLIP);
    assert_eq!(download.2, b"xyz");
    assert!(
        download.1["content-disposition"]
            .to_str()
            .unwrap()
            .starts_with("attachment")
    );
    assert_eq!(
        grant(&app, &base, json!({"item_id":clip,"visit":first})).await.0,
        StatusCode::OK
    );
    let denied = format!("{base}/preview/{clip}?grant={}", rival["grant"].as_str().unwrap());
    assert!(
        !request(&app, "GET", &denied, None, &[], None)
            .await
            .0
            .is_success()
    );
    assert_eq!(download_count(&state, &base), 1);
    let mut settings = state.runtime_settings();
    settings.preview.enabled = false;
    state.apply_and_persist_settings(settings).unwrap();
    assert_eq!(
        request(&app, "GET", &url, None, &[], None).await.0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(request(&app, "GET", &save, None, &[], None).await.2, b"xyz");
    request(
        &app,
        "DELETE",
        &format!("/api/shares/{}", bundle.code),
        Some(&owner),
        &[],
        None,
    )
    .await;
    assert!(!request(&app, "GET", &save, None, &[], None).await.0.is_success());
}

#[tokio::test]
async fn mixed_share_charges_on_text_delivery_and_keeps_file_access() {
    let (app, state, _tmp) = test_server();
    let (owner, _, clip) = shared_clip(&app, json!({})).await;
    let note = create_item(
        &app,
        &owner,
        "mac",
        json!({"kind":"text","name":"note","size":3,
        "transfer_mode":"cloud_cached","text_content":"abc"}),
    )
    .await;
    let (_, bundle): (_, ShareLinkInfo) = json(
        &app,
        "POST",
        "/api/shares",
        Some(&owner),
        Some(json!({"item_ids":[note.id,clip],"max_downloads":1,"passcode":"2468"})),
    )
    .await;
    let base = format!("/api/s/{}", bundle.code);
    let meta = format!("{base}/meta");
    let headers = &[("x-share-passcode", "2468")];
    assert!(
        !request(&app, "POST", &format!("{base}/visit"), None, &[], None)
            .await
            .0
            .is_success()
    );
    assert_eq!(
        request(&app, "HEAD", &meta, None, headers, None).await.0,
        StatusCode::OK
    );
    assert_eq!(download_count(&state, &base), 0);
    let (_, _, bytes) = request(&app, "GET", &meta, None, headers, None).await;
    let data: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(download_count(&state, &base), 1);
    let (_, file) = grant(&app, &base, json!({"item_id":clip,"visit":data["visit"]})).await;
    let url = format!("{base}/preview/{clip}?grant={}", file["grant"].as_str().unwrap());
    assert_eq!(request(&app, "GET", &url, None, &[], None).await.2, CLIP);
    assert!(
        !request(&app, "GET", &meta, None, headers, None)
            .await
            .0
            .is_success()
    );
    assert_eq!(download_count(&state, &base), 1);
}
