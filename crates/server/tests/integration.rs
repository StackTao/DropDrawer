use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use axum::{
    body::Body,
    extract::{ConnectInfo, Path as AxumPath, State},
    http::{header, HeaderMap, Request, StatusCode},
    response::IntoResponse,
    routing::{get, post, put},
    Extension, Json, Router,
};
use chrono::{Duration, Utc};
use futures_util::StreamExt;
use dropdrawer_server::{
    admin::TrustProxy,
    db::{Database, DrawerItemRow},
    routes::build_router,
    run_ttl_cleanup_once,
    state::AppState,
};
use protocol::{
    AuthResponse, CreateBatchShareRequest, CreateDrawerItemRequest, CreateShareRequest,
    CreateStorageBackendRequest, DeviceInfo, DevicePlatform, DownloadPlan, DrawerItem,
    DrawerItemKind, LoginRequest, RegisterDeviceRequest, RegisterRequest, ShareLinkInfo,
    StorageBackendConfig, StorageBackendSummary, StorageHealthResponse, TransferMode, UploadPlan,
};
use serde_json::json;
use tempfile::TempDir;
use tower::ServiceExt;

async fn spawn_test_server() -> (Router, Arc<AppState>, TempDir) {
    test_server_with_local_file_limit(None)
}

fn test_server_with_local_file_limit(
    limit: Option<u64>,
) -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("test.db")).unwrap();
    let state = AppState::with_google_login(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("local_blobs"),
        None,
        limit,
    );
    let app = build_router(state.clone());
    (app, state, tmp)
}

async fn send_json<T: serde::de::DeserializeOwned>(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<serde_json::Value>,
) -> (StatusCode, T) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(tok) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {tok}"));
    }
    let req = if let Some(b) = body {
        builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&b).unwrap()))
            .unwrap()
    } else {
        builder.body(Body::empty()).unwrap()
    };

    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024)
        .await
        .unwrap();
    let parsed: T = serde_json::from_slice(&bytes).unwrap_or_else(|e| {
        panic!(
            "failed decoding response ({status}): {e}, raw={}",
            String::from_utf8_lossy(&bytes)
        )
    });
    (status, parsed)
}

#[tokio::test]
async fn test_device_registration_reuses_persistent_node_and_scopes_ids() {
    let (app, state, _tmp) = spawn_test_server().await;
    let (_, first): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "first", "password": "test-password"})),
    )
    .await;
    let (_, second): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "second", "password": "test-password"})),
    )
    .await;
    let (status, original): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&first.token),
        Some(json!({
            "device_id": "saved-windows",
            "name": "PC",
            "platform": "windows",
            "iroh_node_id": "persistent-node",
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let (status, recovered): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&first.token),
        Some(json!({
            "name": "Renamed PC",
            "platform": "windows",
            "iroh_node_id": "persistent-node",
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(recovered.id, original.id);
    assert_eq!(recovered.name, "Renamed PC");

    let (_, homonym): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&first.token),
        Some(json!({
            "name": "Renamed PC",
            "platform": "windows",
            "iroh_node_id": "another-node",
        })),
    )
    .await;
    assert_ne!(homonym.id, original.id);
    assert_eq!(state.db.list_devices(&first.user.id).unwrap().len(), 2);

    let (status, other_account): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&second.token),
        Some(json!({
            "device_id": original.id,
            "name": "Renamed PC",
            "platform": "windows",
            "iroh_node_id": "persistent-node",
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_ne!(other_account.id, original.id);
    let devices = state.db.list_devices(&second.user.id).unwrap();
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].id, other_account.id);
}

#[tokio::test]
async fn test_replaced_websocket_cannot_mark_device_offline() {
    use std::time::Duration;
    use tokio::time::timeout;
    use tokio_tungstenite::connect_async;

    let (app, state, _tmp) = spawn_test_server().await;
    let (_, auth): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "reconnect", "password": "test-password"})),
    )
    .await;
    let (_, device): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&auth.token),
        Some(json!({"name": "Phone", "platform": "ios"})),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let ws_url = format!("ws://{addr}/ws?token={}&device_id={}", auth.token, device.id);
    let connection_timeout = Duration::from_secs(3);

    let invalid_url = format!("ws://{addr}/ws?token={}&device_id=unknown", auth.token);
    assert!(timeout(connection_timeout, connect_async(invalid_url))
        .await
        .unwrap()
        .is_err());

    let (mut previous, _) = timeout(connection_timeout, connect_async(&ws_url))
        .await
        .unwrap()
        .unwrap();
    timeout(connection_timeout, previous.next()).await.unwrap().unwrap().unwrap();

    // Current clients authenticate with a header instead of a query token.
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let bare_url = format!("ws://{addr}/ws?device_id={}", device.id);
    assert!(timeout(connection_timeout, connect_async(&bare_url))
        .await
        .unwrap()
        .is_err());
    let mut request = bare_url.into_client_request().unwrap();
    request.headers_mut().insert(
        header::AUTHORIZATION,
        format!("Bearer {}", auth.token).parse().unwrap(),
    );
    let (mut current, _) = timeout(connection_timeout, connect_async(request))
        .await
        .unwrap()
        .unwrap();
    timeout(connection_timeout, current.next()).await.unwrap().unwrap().unwrap();

    previous.close(None).await.unwrap();
    timeout(connection_timeout, async {
        while previous.next().await.is_some() {}
    })
    .await
    .unwrap();
    assert!(state.is_device_online(&auth.user.id, &device.id));

    current.close(None).await.unwrap();
    timeout(connection_timeout, async {
        while current.next().await.is_some() {}
    })
    .await
    .unwrap();
    assert!(!state.is_device_online(&auth.user.id, &device.id));
    // A connected, otherwise healthy session ends when its signed lifetime elapses.
    let mut claims = dropdrawer_server::auth::decode_jwt(&auth.token, &state.jwt_secret).unwrap();
    claims.exp = Utc::now().timestamp() as usize + 2;
    let short_token = jsonwebtoken::encode(&jsonwebtoken::Header::default(), &claims,
        &jsonwebtoken::EncodingKey::from_secret(state.jwt_secret.as_bytes())).unwrap();
    let (mut short_lived, _) = connect_async(format!("ws://{addr}/ws?token={short_token}&device_id={}", device.id)).await.unwrap();
    short_lived.next().await.unwrap().unwrap();
    timeout(Duration::from_secs(5), async {
        while short_lived.next().await.is_some() {}
    }).await.unwrap();
    assert!(!state.is_device_online(&auth.user.id, &device.id));
    server.abort();
}

#[tokio::test]
async fn same_account_lan_replica_requires_original_digest_and_a_live_session() {
    use futures_util::SinkExt;
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let (app, state, _tmp) = spawn_test_server().await;
    let (_, auth): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "replica-test", "password": "test-password"})),
    )
    .await;
    let token = Some(auth.token.as_str());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let router = app.clone();
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let mut peers = Vec::new();
    for (name, ip) in [
        ("source", "10.1.1.1"),
        ("copy", "192.168.1.2"),
        ("phone", "192.168.1.3"),
    ] {
        let (_, device): (_, DeviceInfo) = send_json(
            &app,
            "POST",
            "/api/devices",
            token,
            Some(
                json!({"name":name, "platform":"android", "iroh_node_id":name,
                "direct_addrs":[format!("{ip}:1234")]}),
            ),
        )
        .await;
        let url = format!(
            "ws://127.0.0.1:{port}/ws?token={}&device_id={}",
            auth.token, device.id
        );
        let (ws, _) = connect_async(url).await.unwrap();
        peers.push((device.id, ws));
    }
    let (_, item): (_, DrawerItem) = send_json(&app, "POST", "/api/drawer/items", token,
        Some(json!({"device_id":peers[0].0, "kind":"file", "name":"test", "size":4, "transfer_mode":"p2p_only"}))).await;
    let path = format!(
        "/api/drawer/items/{}/download-plan?requester_device_id={}",
        item.id, peers[2].0
    );
    let get = |prefer| {
        let url = format!("{path}&prefer_replica={prefer}");
        let app = &app;
        async move {
            send_json::<DownloadPlan>(app, "GET", &url, token, None)
                .await
                .1
                .p2p
        }
    };
    // An incomplete cloud upload holds the item's write lock. The receiving
    // phone must still be able to obtain fresh P2P grants before and after abort.
    let (_, upload): (_, UploadPlan) = send_json(&app, "POST",
        &format!("/api/drawer/items/{}/upload-plan", item.id), token, Some(json!({}))).await;
    let UploadPlan::ServerStreamPut { url, storage_backend_id } = upload else { panic!("expected stream upload") };
    let (started, reading) = tokio::sync::oneshot::channel();
    let (abort, aborted) = tokio::sync::oneshot::channel();
    let body = futures_util::stream::once(async { Ok(bytes::Bytes::from_static(b"x")) })
        .chain(futures_util::stream::once(async move {
            started.send(()).unwrap();
            aborted.await.unwrap();
            Err(std::io::Error::from(std::io::ErrorKind::ConnectionAborted))
        }));
    let put = Request::put(url).header(header::AUTHORIZATION, format!("Bearer {}", auth.token))
        .header(header::CONTENT_LENGTH, 4).body(Body::from_stream(body)).unwrap();
    let uploading = tokio::spawn(app.clone().oneshot(put));
    tokio::time::timeout(std::time::Duration::from_secs(3), reading).await.unwrap().unwrap();
    let remove_backend = || Request::delete(format!("/api/storage/{storage_backend_id}"))
        .header(header::AUTHORIZATION, format!("Bearer {}", auth.token)).body(Body::empty()).unwrap();
    assert_eq!(app.clone().oneshot(remove_backend()).await.unwrap().status(), StatusCode::CONFLICT);
    let during = tokio::time::timeout(std::time::Duration::from_secs(3), get(true)).await.unwrap().unwrap();
    assert_eq!(during.device_id, peers[0].0);
    abort.send(()).unwrap();
    assert!(!uploading.await.unwrap().unwrap().status().is_success());
    assert_eq!(app.clone().oneshot(remove_backend()).await.unwrap().status(), StatusCode::NO_CONTENT);
    let after = get(true).await.unwrap();
    assert_eq!(after.device_id, peers[0].0);
    assert_ne!(during.transfer_token, after.transfer_token);

    let hash = "a".repeat(64);
    let advertise = |hash: &str| {
        Message::text(
            json!({"type":"update_ready_files",
        "payload":{"files":{item.id.clone():hash}}})
            .to_string(),
        )
    };
    peers[1].1.send(advertise(&hash)).await.unwrap();
    // A ping/pong after the report is a barrier on the same WebSocket.
    async fn sync(
        ws: &mut tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
        >,
    ) {
        ws.send(Message::text(r#"{"type":"ping"}"#)).await.unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            while let Some(Ok(Message::Text(m))) = ws.next().await {
                if serde_json::from_str::<serde_json::Value>(&m).unwrap()["type"] == "pong" {
                    return;
                }
            }
            panic!("session closed");
        })
        .await
        .unwrap()
    }
    sync(&mut peers[1].1).await;
    assert_eq!(get(true).await.unwrap().device_id, peers[0].0); // unconfirmed digest
    peers[0].1.send(advertise(&hash)).await.unwrap();
    sync(&mut peers[0].1).await;
    let replica = get(true).await.unwrap();
    assert_eq!(replica.device_id, peers[1].0);
    assert_eq!(replica.replica_hash.as_ref(), Some(&hash));
    assert_eq!(replica.direct_addrs, ["192.168.1.2:1234"]);
    assert_eq!(get(false).await.unwrap().device_id, peers[0].0);
    peers[1].1.send(advertise(&"b".repeat(64))).await.unwrap();
    sync(&mut peers[1].1).await;
    assert_eq!(get(true).await.unwrap().device_id, peers[0].0);
    peers[1].1.send(advertise(&hash)).await.unwrap();
    sync(&mut peers[1].1).await;
    let edited = "c".repeat(64);
    peers[0].1.send(advertise(&edited)).await.unwrap();
    sync(&mut peers[0].1).await;
    assert_eq!(get(true).await.unwrap().device_id, peers[0].0);
    peers[1].1.send(advertise(&edited)).await.unwrap();
    sync(&mut peers[1].1).await;
    assert_eq!(get(true).await.unwrap().replica_hash.as_ref(), Some(&edited));
    peers[0].1.close(None).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while state.is_device_online(&auth.user.id, &peers[0].0) {
            tokio::task::yield_now().await;
        }
    }).await.unwrap();
    assert_eq!(get(true).await.unwrap().device_id, peers[1].0);
    assert!(get(false).await.is_none());
    peers[1].1.close(None).await.unwrap();
    peers[2].1.close(None).await.unwrap();
    server.abort();
}

#[tokio::test]
async fn retrying_a_queued_import_creates_one_drawer_item() {
    let (app, state, _tmp) = spawn_test_server().await;
    let (_, auth): (_, AuthResponse) = send_json(&app, "POST", "/api/auth/register", None,
        Some(json!({"username":"queue-test", "password":"test-password"}))).await;
    let request = || Request::post("/api/drawer/items")
        .header(header::AUTHORIZATION, format!("Bearer {}", auth.token))
        .header(header::CONTENT_TYPE, "application/json")
        .header("idempotency-key", "a".repeat(64))
        .body(Body::from(json!({"device_id":"phone", "kind":"text", "name":"note", "size":4,
            "text_content":"note", "transfer_mode":"cloud_cached"}).to_string())).unwrap();
    let submit = || async {
        let response = app.clone().oneshot(request()).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = axum::body::to_bytes(response.into_body(), 8192).await.unwrap();
        serde_json::from_slice::<DrawerItem>(&bytes).unwrap().id
    };
    let (first, retry) = tokio::join!(submit(), submit());
    assert_eq!(first, retry);
    assert_eq!(state.db.list_all_drawer_items(&auth.user.id).unwrap().len(), 1);
}

#[tokio::test]
async fn test_auth_device_local_storage_and_ttl_cleanup() {
    let (app, state, _tmp) = spawn_test_server().await;

    let (st, reg): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(serde_json::to_value(RegisterRequest {
            accepted_terms_version: None,
            username: "alice".to_string(),
            password: "password123".to_string(),
            email: None,
            email_code: None,
            invite_code: None,
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(reg.user.username, "alice");

    let (st, login): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(serde_json::to_value(LoginRequest {
            username: "alice".to_string(),
            password: "password123".to_string(),
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let token = login.token;

    let (st, device): (StatusCode, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&token),
        Some(serde_json::to_value(RegisterDeviceRequest {
            device_id: Some("mac-dev-1".to_string()),
            name: "Alice MacBook".to_string(),
            platform: DevicePlatform::Macos,
            iroh_node_id: Some("fake-node-id-123".to_string()),
            iroh_relay_url: None,
            direct_addrs: vec!["127.0.0.1:4433".to_string()],
            app_version: None,
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(device.id, "mac-dev-1");

    let (st, item): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: device.id.clone(),
            kind: DrawerItemKind::File,
            name: "hello.txt".to_string(),
            size: 16,
            mime_type: Some("text/plain".to_string()),
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::Hybrid,
            storage_backend_id: None,
            ttl_hours: Some(24),
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(!item.cloud_ready);

    let (st, plan): (StatusCode, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item.id),
        Some(&token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (upload_url, backend_id) = match plan {
        UploadPlan::ServerStreamPut { url, storage_backend_id } => (url, storage_backend_id),
        other => panic!("expected ServerStreamPut, got {other:?}"),
    };

    let delete_backend = || Request::delete(format!("/api/storage/{backend_id}"))
        .header(header::AUTHORIZATION, format!("Bearer {token}")).body(Body::empty()).unwrap();
    let payload = b"hello dropdrawer";
    let put_req = Request::builder()
        .method("PUT")
        .uri(&upload_url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header(header::CONTENT_LENGTH, payload.len())
        .body(Body::from(payload.to_vec()))
        .unwrap();
    let put_resp = app.clone().oneshot(put_req).await.unwrap();
    assert_eq!(put_resp.status(), StatusCode::OK);
    let uploaded: DrawerItem = serde_json::from_slice(
        &axum::body::to_bytes(put_resp.into_body(), 1024 * 1024)
            .await
            .unwrap(),
    )
    .unwrap();
    assert_eq!(app.clone().oneshot(delete_backend()).await.unwrap().status(), StatusCode::CONFLICT);
    assert!(uploaded.cloud_ready);
    assert_eq!(uploaded.size, payload.len() as u64);

    let (st, dl_plan): (StatusCode, DownloadPlan) = send_json(
        &app,
        "GET",
        &format!("/api/drawer/items/{}/download-plan", item.id),
        Some(&token),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let cloud = dl_plan.cloud.expect("expected cloud download info");

    let dl_req = Request::builder()
        .method("GET")
        .uri(&cloud.url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap();
    let dl_resp = app.clone().oneshot(dl_req).await.unwrap();
    assert_eq!(dl_resp.status(), StatusCode::OK);
    let downloaded_bytes = axum::body::to_bytes(dl_resp.into_body(), 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(&downloaded_bytes[..], payload);

    state
        .db
        .create_drawer_item(&DrawerItemRow {
            id: "expired-item-1".to_string(),
            user_id: reg.user.id.clone(),
            owner_device_id: device.id.clone(),
            kind: DrawerItemKind::Text,
            name: "old note".to_string(),
            size: 3,
            mime_type: Some("text/plain".to_string()),
            blake3_hash: None,
            text_content: Some("old".to_string()),
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            storage_path: None,
            cloud_ready: true,
            expires_at: Some(Utc::now() - Duration::minutes(5)),
            created_at: Utc::now() - Duration::hours(2),
            target_device_ids: Vec::new(),
        })
        .unwrap();

    let cleaned = run_ttl_cleanup_once(&state).await.unwrap();
    assert_eq!(cleaned, 1);
    assert!(state
        .db
        .get_drawer_item("expired-item-1", &reg.user.id)
        .unwrap()
        .is_none());
}

#[tokio::test]
async fn test_clear_drawer_removes_owned_files_and_retries_failed_deletions() {
    let (app, state, _tmp) = spawn_test_server().await;
    let owner = state.db.create_user("owner", "owner", "").unwrap();
    let other = state.db.create_user("other", "other", "").unwrap();
    let token =
        dropdrawer_server::auth::create_jwt(&owner.id, &owner.username, &state.jwt_secret).unwrap();

    let create_file = |user_id: &str, id: &str, expired: bool| {
        let backend = state.resolve_backend(user_id, None).unwrap();
        let storage_key = format!("{user_id}/{id}.txt");
        let path = state.user_local_storage_dir(user_id).join(&storage_key);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"uploaded file").unwrap();
        state
            .db
            .create_drawer_item(&DrawerItemRow {
                id: id.to_owned(),
                user_id: user_id.to_owned(),
                owner_device_id: "device".into(),
                kind: DrawerItemKind::File,
                name: format!("{id}.txt"),
                size: 13,
                mime_type: None,
                blake3_hash: None,
                text_content: None,
                thumbnail_base64: None,
                transfer_mode: TransferMode::CloudCached,
                storage_backend_id: Some(backend.id),
                storage_path: Some(storage_key),
                cloud_ready: true,
                expires_at: expired.then(|| Utc::now() - Duration::minutes(1)),
                created_at: Utc::now(),
                target_device_ids: Vec::new(),
            })
            .unwrap();
        path
    };

    let clean = create_file(&owner.id, "clean", false);
    let blocked = create_file(&owner.id, "blocked", true);
    let unrelated = create_file(&other.id, "unrelated", false);
    let saved = blocked.with_extension("saved");
    std::fs::rename(&blocked, &saved).unwrap();
    std::fs::create_dir(&blocked).unwrap();

    let clear = || {
        send_json::<serde_json::Value>(
            &app,
            "POST",
            "/api/drawer/items/batch-delete",
            Some(&token),
            Some(json!({"clear_all": true})),
        )
    };
    let (status, first) = clear().await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        first,
        json!({"deleted": 1, "item_ids": ["clean"], "failed_item_ids": ["blocked"]})
    );
    assert!(!clean.exists());
    assert!(
        state
            .db
            .get_drawer_item("clean", &owner.id)
            .unwrap()
            .is_none()
    );
    assert!(
        state
            .db
            .get_drawer_item("blocked", &owner.id)
            .unwrap()
            .is_some()
    );
    assert_eq!(run_ttl_cleanup_once(&state).await.unwrap(), 0);
    assert!(
        state
            .db
            .get_drawer_item("blocked", &owner.id)
            .unwrap()
            .is_some()
    );

    std::fs::remove_dir(&blocked).unwrap();
    std::fs::rename(&saved, &blocked).unwrap();
    let (status, retry) = clear().await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        retry,
        json!({"deleted": 1, "item_ids": ["blocked"], "failed_item_ids": []})
    );
    assert!(!blocked.exists());
    assert!(state.db.list_drawer_items(&owner.id).unwrap().is_empty());
    assert!(
        state
            .db
            .get_drawer_item("unrelated", &other.id)
            .unwrap()
            .is_some()
    );
    assert_eq!(std::fs::read(unrelated).unwrap(), b"uploaded file");

    let (_, empty) = clear().await;
    assert_eq!(
        empty,
        json!({"deleted": 0, "item_ids": [], "failed_item_ids": []})
    );
}

#[tokio::test]
async fn test_native_google_drive_resumable_upload_download_delete_and_s3() {
    // In-process mock Google OAuth2 + Google Drive API v3 server.
    type MockDriveFiles = Arc<Mutex<HashMap<String, Vec<u8>>>>;
    let files: MockDriveFiles = Arc::new(Mutex::new(HashMap::new()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mock_addr = listener.local_addr().unwrap();
    let mock_base = format!("http://{mock_addr}");
    let mock_base_for_init = mock_base.clone();

    let fail_first_head = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let mock_app = Router::new()
        .route(
            "/dropdrawer/cache/{*key}",
            axum::routing::head(move |State(store): State<MockDriveFiles>, AxumPath(key): AxumPath<String>| {
                let unavailable = fail_first_head.swap(false, std::sync::atomic::Ordering::Relaxed);
                async move {
                    if unavailable {
                        return StatusCode::SERVICE_UNAVAILABLE.into_response();
                    }
                    match store.lock().unwrap().get(&key) {
                        Some(bytes) => ([(header::CONTENT_LENGTH, bytes.len().to_string())], ()).into_response(),
                        None => StatusCode::NOT_FOUND.into_response(),
                    }
                }
            }).delete(|State(store): State<MockDriveFiles>, AxumPath(key): AxumPath<String>| async move {
                store.lock().unwrap().remove(&key);
                StatusCode::NO_CONTENT
            }),
        )
        .route(
            "/oauth/token",
            post(|| async {
                Json(json!({
                    "access_token": "mock-gdrive-access-token",
                    "expires_in": 3600,
                    "token_type": "Bearer"
                }))
            }),
        )
        .route(
            "/drive/v3/about",
            get(|headers: HeaderMap| async move {
                assert_eq!(
                    headers
                        .get(header::AUTHORIZATION)
                        .and_then(|v| v.to_str().ok()),
                    Some("Bearer mock-gdrive-access-token")
                );
                Json(json!({
                    "user": { "emailAddress": "demo@gmail.com" },
                    "storageQuota": { "limit": "16106127360", "usage": "2147483648" }
                }))
            }),
        )
        .route(
            "/upload/drive/v3/files",
            post(move || {
                let base = mock_base_for_init.clone();
                async move {
                    let mut resp = StatusCode::OK.into_response();
                    resp.headers_mut().insert(
                        header::LOCATION,
                        format!("{base}/upload/session/gdrive-file-99")
                            .parse()
                            .unwrap(),
                    );
                    resp
                }
            }),
        )
        .route(
            "/upload/session/{id}",
            put(
                |State(store): State<MockDriveFiles>,
                 AxumPath(id): AxumPath<String>,
                 body: bytes::Bytes| async move {
                    let len = body.len();
                    store.lock().unwrap().insert(id.clone(), body.to_vec());
                    Json(json!({ "id": id, "size": len.to_string() }))
                },
            ),
        )
        .route(
            "/drive/v3/files/{id}",
            get(
                |State(store): State<MockDriveFiles>,
                 AxumPath(id): AxumPath<String>| async move {
                    store.lock().unwrap().get(&id).cloned().unwrap_or_default()
                },
            )
            .delete(
                |State(store): State<MockDriveFiles>,
                 AxumPath(id): AxumPath<String>| async move {
                    store.lock().unwrap().remove(&id);
                    StatusCode::NO_CONTENT
                },
            ),
        )
        .with_state(files.clone());

    tokio::spawn(async move {
        axum::serve(listener, mock_app).await.unwrap();
    });

    let (app, state, tmp) = test_server_with_local_file_limit(Some(10));
    let (_, auth): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({ "username": "bob", "password": "password123" })),
    )
    .await;
    let token = auth.token;

    let (_, initial): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "GET", "/api/storage", Some(&token), None).await;
    let local = &initial[0];
    assert!(local.is_default);

    // Configure Drive and edit its credentials before using it as the default.
    let (st, backend): (StatusCode, StorageBackendSummary) = send_json(
        &app,
        "POST",
        "/api/storage",
        Some(&token),
        Some(serde_json::to_value(CreateStorageBackendRequest {
            name: "My Google Drive".to_string(),
            config: StorageBackendConfig::GoogleDrive {
                client_id: "cid".to_string(),
                client_secret: "csec".to_string(),
                refresh_token: "rtok".to_string(),
                folder_id: "root".to_string(),
                api_base_url: Some(mock_base.clone()),
                token_url: Some(format!("{mock_base}/oauth/token")),
            },
            is_default: false,
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let edit_url = format!("/api/storage/{}", backend.id);
    let (status, settings): (_, serde_json::Value) =
        send_json(&app, "GET", &edit_url, Some(&token), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(settings, json!({"max_bytes": null}));

    let (_, edited): (_, Vec<StorageBackendSummary>) = send_json(
        &app,
        "PATCH",
        &edit_url,
        Some(&token),
        Some(json!({
            "name": "Edited Google Drive",
            "config": { "client_secret": "", "refresh_token": "rotated-token" },
        })),
    )
    .await;
    assert_eq!(edited[0].id, local.id);
    assert!(edited[0].is_default);
    assert_eq!(edited[1].name, "Edited Google Drive");
    let record = state.db.get_storage_backend(&backend.id, &auth.user.id).unwrap().unwrap();
    let StorageBackendConfig::GoogleDrive { client_secret, refresh_token, .. } = record.config else {
        panic!("editing must preserve the provider type");
    };
    assert_eq!(client_secret, "csec");
    assert_eq!(refresh_token, "rotated-token");

    let (_, selected): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "PUT", &format!("{edit_url}/default"), Some(&token), None).await;
    assert_eq!(selected[0].id, backend.id);
    assert!(selected[0].is_default);
    assert!(!selected[1].is_default);

    // 2. Health check returns Google account + quota
    let (st, health): (StatusCode, StorageHealthResponse) = send_json(
        &app,
        "POST",
        &format!("/api/storage/{}/health", backend.id),
        Some(&token),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(health.ok, "gdrive health failed: {}", health.message);
    assert!(health.message.contains("demo@gmail.com"));

    // 3. Create item & stream upload via Google Drive Resumable Upload
    let (_, item): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: "mac-1".to_string(),
            kind: DrawerItemKind::File,
            name: "report.pdf".to_string(),
            size: 18,
            mime_type: Some("application/pdf".to_string()),
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            ttl_hours: Some(12),
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;

    let payload = b"google-drive-bytes";
    let put_req = Request::builder()
        .method("PUT")
        .uri(format!("/api/drawer/items/{}/upload", item.id))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(payload.to_vec()))
        .unwrap();
    let put_resp = app.clone().oneshot(put_req).await.unwrap();
    assert_eq!(put_resp.status(), StatusCode::OK);
    assert_eq!(
        files.lock().unwrap().get("gdrive-file-99").map(|v| v.as_slice()),
        Some(payload.as_slice())
    );

    let (_, selected): (_, Vec<StorageBackendSummary>) = send_json(
        &app,
        "PUT",
        &format!("/api/storage/{}/default", local.id),
        Some(&token),
        None,
    )
    .await;
    assert_eq!(selected[0].id, local.id);
    assert!(selected[0].is_default);

    // Files already uploaded to Drive are still available after switching back.
    let dl_req = Request::builder()
        .method("GET")
        .uri(format!("/api/drawer/items/{}/download", item.id))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap();
    let dl_resp = app.clone().oneshot(dl_req).await.unwrap();
    assert_eq!(dl_resp.status(), StatusCode::OK);
    let dl_bytes = axum::body::to_bytes(dl_resp.into_body(), 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(&dl_bytes[..], payload);

    // 5. Delete item also deletes file in Google Drive
    let del_req = Request::builder()
        .method("DELETE")
        .uri(format!("/api/drawer/items/{}", item.id))
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap();
    let del_resp = app.clone().oneshot(del_req).await.unwrap();
    assert_eq!(del_resp.status(), StatusCode::NO_CONTENT);
    assert!(files.lock().unwrap().get("gdrive-file-99").is_none());

    // 6. S3 Presigned PUT still works
    let (st, s3_backend): (StatusCode, StorageBackendSummary) = send_json(
        &app,
        "POST",
        "/api/storage",
        Some(&token),
        Some(serde_json::to_value(CreateStorageBackendRequest {
            name: "Cloudflare R2".to_string(),
            config: StorageBackendConfig::S3 {
                endpoint: mock_base.clone(),
                region: "auto".to_string(),
                bucket: "dropdrawer".to_string(),
                access_key_id: "AKIAEXAMPLE".to_string(),
                secret_access_key: "SECRETEXAMPLE".to_string(),
                prefix: "cache".to_string(),
                force_path_style: true,
            },
            is_default: false,
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(
        s3_backend.display_target,
        format!("{mock_base} · dropdrawer/cache")
    );

    let (_, item2): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: "mac-1".to_string(),
            kind: DrawerItemKind::File,
            name: "archive.zip".to_string(),
            size: 100,
            mime_type: None,
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            ttl_hours: None,
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;

    let (st, s3_plan): (StatusCode, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item2.id),
        Some(&token),
        Some(json!({ "storage_backend_id": s3_backend.id })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    // The client chose this backend in the plan, not at item creation.
    let remove = Request::delete(format!("/api/storage/{}", s3_backend.id))
        .header(header::AUTHORIZATION, format!("Bearer {token}")).body(Body::empty()).unwrap();
    assert_eq!(app.clone().oneshot(remove).await.unwrap().status(), StatusCode::CONFLICT);
    match s3_plan {
        UploadPlan::DirectPresignedPut { url, remote_key, .. } => {
            assert!(url.contains("X-Amz-Algorithm=AWS4-HMAC-SHA256"));
            assert!(url.contains("X-Amz-Signature="));
            let confirm_url = format!("/api/drawer/items/{}/confirm-upload", item2.id);
            let confirm = json!({"storage_backend_id": s3_backend.id, "remote_key": remote_key});
            // Missing, incomplete and incorrectly reported objects must leave the item pending.
            // Repeat the successful confirmation without size as older clients can do.
            for (stored, reported, expected) in [
                (None, None, StatusCode::BAD_GATEWAY),
                (None, None, StatusCode::CONFLICT),
                (Some(99), None, StatusCode::CONFLICT),
                (Some(100), Some(99), StatusCode::CONFLICT),
                (Some(100), Some(100), StatusCode::OK),
                (Some(100), None, StatusCode::OK),
            ] {
                if let Some(len) = stored {
                    files.lock().unwrap().insert(remote_key.clone(), vec![0; len]);
                }
                let mut body = confirm.clone();
                if let Some(size) = reported {
                    body["size"] = json!(size);
                }
                let (status, _) = send_raw(&app, "POST", &confirm_url, Some(&token), Some(body)).await;
                assert_eq!(status, expected);
                let saved = state.db.get_drawer_item(&item2.id, &auth.user.id).unwrap().unwrap();
                assert_eq!(saved.cloud_ready, expected == StatusCode::OK);
                assert_eq!(saved.size, 100);
            }

            let (_, next): (_, UploadPlan) = send_json(
                &app,
                "POST",
                &format!("/api/drawer/items/{}/upload-plan", item2.id),
                Some(&token),
                Some(json!({ "storage_backend_id": s3_backend.id })),
            )
            .await;
            let UploadPlan::DirectPresignedPut {
                remote_key: next_key,
                ..
            } = next
            else {
                panic!("expected another direct upload");
            };
            assert_ne!(remote_key, next_key);
            let (status, _) =
                send_raw(&app, "POST", &confirm_url, Some(&token), Some(confirm)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST);
            let saved = state
                .db
                .get_drawer_item(&item2.id, &auth.user.id)
                .unwrap()
                .unwrap();
            assert_eq!(saved.storage_path.as_ref(), Some(&remote_key));

            // An interrupted upload can finish after another plan supersedes it.
            // Keep its bytes until the signed URL expires, then collect only that version.
            let (_, _third): (_, UploadPlan) = send_json(
                &app,
                "POST",
                &format!("/api/drawer/items/{}/upload-plan", item2.id),
                Some(&token),
                Some(json!({ "storage_backend_id": s3_backend.id })),
            )
            .await;
            files.lock().unwrap().insert(next_key.clone(), vec![1; 100]);
            run_ttl_cleanup_once(&state).await.unwrap();
            assert!(files.lock().unwrap().contains_key(&next_key));
            rusqlite::Connection::open(tmp.path().join("test.db"))
                .unwrap()
                .execute("UPDATE direct_upload_objects SET expires_at = 0", [])
                .unwrap();
            run_ttl_cleanup_once(&state).await.unwrap();
            let files = files.lock().unwrap();
            assert!(!files.contains_key(&next_key));
            assert!(files.contains_key(&remote_key));
        }
        other => panic!("expected DirectPresignedPut, got {other:?}"),
    }
}

#[tokio::test]
async fn browser_share_without_upload_and_with_single_use_cloud_fallback() {
    use futures_util::SinkExt;
    use std::time::Duration;
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let (app, state, _tmp) = spawn_test_server().await;
    let (_, auth): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "browser-share", "password": "test-password"})),
    )
    .await;
    let token = Some(auth.token.as_str());
    let (_, device): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        token,
        Some(json!({"name": "Sender", "platform": "macos", "iroh_node_id": "test-node"})),
    )
    .await;
    let (_, item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        token,
        Some(
            json!({"device_id": device.id, "kind": "file", "name": "share.bin",
            "size": 4, "transfer_mode": "p2p_only"}),
        ),
    )
    .await;
    let (status, share): (_, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item.id),
        token,
        Some(json!({"passcode": "8421", "max_downloads": 1})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let base = format!("/api/s/{}", share.code);
    let (_, meta): (_, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("{base}/meta?passcode=8421"),
        None,
        None,
    )
    .await;
    assert_eq!(meta["items"][0]["cloud_ready"], false);
    let offer_path = format!("{base}/peer");
    let offer = json!({"item_id": item.id, "passcode":"8421",
        "sdp": "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=candidate:test\r\n"});
    let (status, _) = send_raw(&app, "POST", &offer_path, None, Some(offer.clone())).await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(
        state
            .db
            .get_share_link(&share.code)
            .unwrap()
            .unwrap()
            .download_count,
        0
    );

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let router = app.clone();
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let (mut sender, _) = connect_async(format!(
        "ws://127.0.0.1:{port}/ws?token={}&device_id={}",
        auth.token, device.id
    ))
    .await
    .unwrap();

    let session = tokio::time::timeout(Duration::from_secs(4), async {
        sender
            .send(Message::text(
                r#"{"type":"browser_share_ready","payload":{}}"#,
            ))
            .await
            .unwrap();
        sender
            .send(Message::text(r#"{"type":"ping"}"#))
            .await
            .unwrap();
        while let Some(Ok(Message::Text(text))) = sender.next().await {
            if serde_json::from_str::<serde_json::Value>(&text).unwrap()["type"] == "pong" {
                break;
            }
        }
        let signal = async {
            while let Some(Ok(Message::Text(text))) = sender.next().await {
                let event: serde_json::Value = serde_json::from_str(&text).unwrap();
                if event["type"] != "browser_share_offer" {
                    continue;
                }
                let session = &event["payload"];
                assert_eq!(session["item_id"], item.id);
                assert!(!session["sdp"].as_str().unwrap().contains("a=candidate:"));
                sender
                    .send(Message::text(
                        json!({"type":"browser_share_answer", "payload":{
                            "session_id":session["session_id"],
                        "sdp":"v=0\r\na=ice-lite:ice-lite\r\na=candidate:1 1 udp 100 192.168.1.3 7777 typ host\r\n",
                        }})
                        .to_string(),
                    ))
                    .await
                    .unwrap();
                return session["start_token"].clone();
            }
            panic!("sender closed before seeing the browser offer")
        };
        let ((status, answer), start_token) = tokio::join!(
            send_json::<serde_json::Value>(&app, "POST", &offer_path, None, Some(offer)),
            signal
        );
        assert_eq!(status, StatusCode::OK);
        (answer["session"].as_str().unwrap().to_owned(), start_token)
    })
    .await
    .unwrap();

    let claim_path = format!("{base}/peer/{}/claim", session.0);
    let claim = |passcode| Some(json!({"item_id":item.id, "passcode":passcode}));
    let (status, _) = send_raw(&app, "POST", &claim_path, None, claim("9999")).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(
        state
            .db
            .get_share_link(&share.code)
            .unwrap()
            .unwrap()
            .download_count,
        0
    );
    let (status, grant): (_, serde_json::Value) =
        send_json(&app, "POST", &claim_path, None, claim("8421")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(grant["start_token"], session.1);
    let (status, _) = send_raw(&app, "POST", &claim_path, None, claim("8421")).await;
    assert_eq!(status, StatusCode::GONE);

    // If a cloud copy appears, the same download can fall back once.
    let (_, plan): (_, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item.id),
        token,
        Some(json!({})),
    )
    .await;
    let UploadPlan::ServerStreamPut { url, .. } = plan else {
        panic!("expected local disk upload");
    };
    let request = Request::builder()
        .method("PUT")
        .uri(url)
        .header(header::AUTHORIZATION, format!("Bearer {}", auth.token))
        .body(Body::from("test"))
        .unwrap();
    assert_eq!(
        app.clone().oneshot(request).await.unwrap().status(),
        StatusCode::OK
    );
    let fallback_path = format!(
        "{base}/download?item_id={}&passcode=8421&peer_session={}",
        item.id, session.0
    );
    let (status, bytes) = send_raw(&app, "GET", &fallback_path, None, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(&bytes[..], b"test");
    let (status, _) = send_raw(&app, "GET", &fallback_path, None, None).await;
    assert_eq!(status, StatusCode::GONE);
    assert_eq!(
        state
            .db
            .get_share_link(&share.code)
            .unwrap()
            .unwrap()
            .download_count,
        1
    );
    server.abort();
    let _ = server.await;
}

#[tokio::test]
#[ignore = "requires Playwright Chromium and WebKit (see ci.yml)"]
async fn public_preview_browser_smoke() {
    use dropdrawer_server::{preview_providers::ExternalProvider, preview_settings::PreviewSettings};
    let (app, state, _tmp) = spawn_test_server().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    // Two external services on the test origin; smoke.mjs serves their pages.
    let service = |id: &str, kind: &str, url: String, ext: &str| ExternalProvider {
        id: id.into(), name: id.into(), enabled: true, kind: kind.into(), url, secret: String::new(),
        has_secret: false, extensions: vec![ext.into()], max_bytes: 1024 * 1024, open_mode: String::new(),
    };
    let mut settings = state.runtime_settings();
    settings.preview.interactive_html.enabled = true;
    // Same server under another host name: a separate origin for page scripts.
    let preview_origin = origin.replace("127.0.0.1", "localhost");
    settings.preview.interactive_html.preview_origin = preview_origin.clone();
    settings.preview.public_origin = origin.clone();
    settings.preview.providers = vec![
        service("Viewer", "url_template", format!("{origin}/fake-viewer?src={{url}}&n={{name}}"), "odt"),
        service("Docs", "onlyoffice", format!("{origin}/oo"), "pptx"),
    ];
    settings.preview = settings.preview.normalized(&PreviewSettings::default()).unwrap();
    state.apply_and_persist_settings(settings).unwrap();
    let server = tokio::spawn(async move {
        let service = app.into_make_service_with_connect_info::<std::net::SocketAddr>();
        axum::serve(listener, service).await.unwrap();
    });
    let status = tokio::process::Command::new("node")
        .arg("../../scripts/preview-assets/smoke.mjs")
        .arg(origin)
        .arg(preview_origin)
        .status().await.unwrap();
    server.abort();
    assert!(status.success());
}

#[tokio::test]
async fn document_preview_assets_are_embedded_and_typed() {
    let (app, _, _tmp) = spawn_test_server().await;
    let page = app.clone().oneshot(Request::builder().uri("/s/abcdefgh")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(page.headers()["x-dns-prefetch-control"], "off");
    let html = axum::body::to_bytes(page.into_body(), 1024 * 1024).await.unwrap();
    let version = std::str::from_utf8(&html).unwrap().split("/api/preview/docs/")
        .nth(1).unwrap().split('/').next().unwrap();
    assert_eq!(version.len(), 64);
    let base = format!("/api/preview/docs/{version}");
    let stale = app.clone().oneshot(Request::builder().uri("/api/preview/docs/old/viewer.mjs")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(stale.status(), StatusCode::NOT_FOUND);
    for (name, mime) in [
        ("viewer.mjs", "text/javascript"),
        ("share-viewer.js", "text/javascript"),
        ("pdf.min.mjs", "text/javascript"),
        ("pdf.worker.min.mjs", "text/javascript"),
        ("office.js", "text/javascript"),
        ("pdf_viewer.mjs", "text/javascript"),
        ("pdf_viewer.css", "text/css"),
        ("cmap-UniGB-UCS2-H.bcmap", "application/octet-stream"),
        ("font-FoxitFixed.pfb", "application/octet-stream"),
        ("LICENSES.txt", "text/plain"),
        ("images.mjs", "text/javascript"),
        ("text.mjs", "text/javascript"),
        ("highlight.mjs", "text/javascript"),
        ("markdown.mjs", "text/javascript"),
        ("papaparse.mjs", "text/javascript"),
        ("docx.mjs", "text/javascript"),
        ("utif.mjs", "text/javascript"),
        ("panzoom.mjs", "text/javascript"),
        ("libheif.js", "text/javascript"),
        ("libheif.wasm", "application/wasm"),
        ("archive.mjs", "text/javascript"),
        ("epub.mjs", "text/javascript"),
        ("model.mjs", "text/javascript"),
        ("font.mjs", "text/javascript"),
        ("fflate.mjs", "text/javascript"),
        ("three-addons.mjs", "text/javascript"),
    ] {
        let response = app.clone().oneshot(Request::builder()
            .uri(format!("{base}/{name}"))
            .header(header::ACCEPT_ENCODING, "gzip")
            .body(Body::empty()).unwrap()).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK, "{name}");
        assert_eq!(response.headers()["cache-control"], "public, max-age=31536000, immutable");
        assert_eq!(response.headers()["content-encoding"], "gzip");
        assert!(response.headers().get_all(header::VARY).iter().any(|value|
            value.to_str().unwrap().to_ascii_lowercase().contains("accept-encoding")));
        assert!(response.headers()["content-type"].to_str().unwrap().starts_with(mime));
        assert_eq!(response.headers()["x-content-type-options"], "nosniff");
        assert_eq!(response.headers()["content-security-policy"], "default-src 'none'; script-src 'self'");
    }
    // Only the HEIC worker may compile WebAssembly and fetch its module.
    let worker = app.clone().oneshot(Request::builder().uri(format!("{base}/heic_worker.js"))
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(worker.headers()["content-security-policy"],
        "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self'");
    let licenses = app.clone().oneshot(Request::builder().uri(format!("{base}/LICENSES.txt"))
        .body(Body::empty()).unwrap()).await.unwrap();
    let licenses = axum::body::to_bytes(licenses.into_body(), 4 * 1024 * 1024).await.unwrap();
    let licenses = String::from_utf8_lossy(&licenses);
    for notice in ["libde265", "GNU LESSER GENERAL PUBLIC LICENSE", "node_modules/highlight.js/", "node_modules/dompurify/", "node_modules/docx-preview/"] {
        assert!(licenses.contains(notice), "{notice}");
    }
    let response = app.oneshot(Request::builder()
        .uri(format!("{base}/unknown.js"))
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn preview_module_is_public_and_versioned() {
    let (app, _, _tmp) = spawn_test_server().await;
    let response = app.oneshot(Request::builder()
        .uri("/api/preview/three-0.160.0.js")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()["content-type"], "text/javascript; charset=utf-8");
    let bytes = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let module = std::str::from_utf8(&bytes).unwrap();
    assert!(module.contains("MIT License"));
    assert!(module.contains("REVISION"));
}

#[tokio::test]
async fn test_public_share_link_passcode_limit_and_revoke() {
    let (app, state, _tmp) = spawn_test_server().await;

    let (_, auth): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({ "username": "carol", "password": "password123" })),
    )
    .await;
    let token = auth.token;

    // 1. Create a file item and upload bytes to default local disk storage.
    let (_, item): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: "mac-carol".to_string(),
            kind: DrawerItemKind::File,
            name: "secret-doc.txt".to_string(),
            size: 21,
            mime_type: Some("text/plain".to_string()),
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            ttl_hours: Some(24),
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;

    let (_, plan): (StatusCode, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item.id),
        Some(&token),
        Some(json!({})),
    )
    .await;
    let upload_url = match plan {
        UploadPlan::ServerStreamPut { url, .. } => url,
        other => panic!("expected ServerStreamPut, got {other:?}"),
    };

    let payload = b"burn-after-one-shared";
    let put_req = Request::builder()
        .method("PUT")
        .uri(&upload_url)
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Body::from(payload.to_vec()))
        .unwrap();
    let put_resp = app.clone().oneshot(put_req).await.unwrap();
    assert_eq!(put_resp.status(), StatusCode::OK);

    // 2. Create share link with passcode & max_downloads = 1 (burn after download).
    let (st, share): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item.id),
        Some(&token),
        Some(serde_json::to_value(CreateShareRequest {
            passcode: Some("8421".to_string()),
            expires_hours: Some(24),
            max_downloads: Some(1),
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(share.has_passcode);
    assert_eq!(share.max_downloads, Some(1));
    assert_eq!(share.share_path, format!("/s/{}", share.code));
    assert_eq!(share.code.len(), 12);
    assert!(share.code.bytes().all(|byte| byte.is_ascii_alphanumeric()));

    // 3. List shares includes the newly created share.
    let (st, shares): (StatusCode, Vec<ShareLinkInfo>) =
        send_json(&app, "GET", "/api/shares", Some(&token), None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(shares.len(), 1);
    assert_eq!(shares[0].code, share.code);

    // The eight-character links created by older versions remain usable.
    let mut legacy = state.db.get_share_link(&share.code).unwrap().unwrap();
    legacy.code = "abcdefgh".into();
    state.db.create_share_link(&legacy, std::slice::from_ref(&item.id)).unwrap();
    let (status, _) = send_raw(&app, "GET", "/s/abcdefgh", None, None).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = send_raw(&app, "GET", "/api/s/abcdefgh/meta", None, None).await;
    assert_eq!(status, StatusCode::OK);

    // 4. Public HTML page loads cleanly and embeds the share code.
    let html_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(&share.share_path)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(html_resp.status(), StatusCode::OK);
    let headers = html_resp.headers();
    assert_eq!(headers["cache-control"], "private, no-store");
    assert_eq!(headers["cross-origin-opener-policy"], "same-origin");
    assert_eq!(headers["referrer-policy"], "no-referrer");
    let permissions = headers["permissions-policy"].to_str().unwrap();
    assert!(permissions.contains("camera=()"));
    assert!(permissions.contains("clipboard-write=(self)"));
    let html = String::from_utf8(
        axum::body::to_bytes(html_resp.into_body(), 1024 * 1024)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(html.contains(&share.code));

    // 5. Meta without passcode is locked; with passcode is unlocked.
    let (st, meta_locked): (StatusCode, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("/api/s/{}/meta", share.code),
        None,
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(meta_locked["locked"], json!(true));
    // Without a custom title, the file name stays hidden until the passcode.
    assert_eq!(meta_locked["name"], json!("此分享需要提取码"));
    assert_eq!(meta_locked["items"], json!([]));

    let (st, meta_open): (StatusCode, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("/api/s/{}/meta?passcode=8421", share.code),
        None,
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(meta_open["locked"], json!(false));

    // 6. Download without passcode returns 403.
    let dl_denied = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!("/api/s/{}/download", share.code))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(dl_denied.status(), StatusCode::FORBIDDEN);

    // 7. Download with valid passcode succeeds and streams exact payload.
    let dl_ok = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!("/api/s/{}/download?passcode=8421", share.code))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(dl_ok.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(dl_ok.into_body(), 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(&bytes[..], payload);

    // 8. Second download fails with 410 GONE due to max_downloads = 1.
    let dl_gone = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!("/api/s/{}/download?passcode=8421", share.code))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(dl_gone.status(), StatusCode::GONE);

    // 9. Revoking share removes it cleanly.
    let del_resp = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/shares/{}", share.code))
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(del_resp.status(), StatusCode::NO_CONTENT);

    let after_del = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!("/api/s/{}/meta", share.code))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(after_del.status(), StatusCode::NOT_FOUND);

    // 10. Multi-select batch share bundle (file + text) via POST /api/shares.
    let (_, note_item): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: "mac-carol".to_string(),
            kind: DrawerItemKind::Text,
            name: "release-notes".to_string(),
            size: 12,
            mime_type: Some("text/plain".to_string()),
            blake3_hash: None,
            text_content: Some("hello bundle".to_string()),
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            ttl_hours: None,
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;

    let (st, bundle): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        "/api/shares",
        Some(&token),
        Some(serde_json::to_value(CreateBatchShareRequest {
            item_ids: vec![item.id.clone(), note_item.id.clone()],
            title: Some("项目打包合集".to_string()),
            passcode: Some("9999".to_string()),
            expires_hours: Some(24),
            max_downloads: None,
        })
        .unwrap()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(bundle.item_count, 2);
    assert_eq!(bundle.item_name, "项目打包合集");

    // Before the passcode, only the title, count and total size are visible.
    let (st, locked_meta): (StatusCode, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("/api/s/{}/meta", bundle.code),
        None,
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(locked_meta["locked"], json!(true));
    assert_eq!(locked_meta["item_count"], json!(2));
    assert_eq!(locked_meta["items"].as_array().unwrap().len(), 0);

    let (st, bmeta): (StatusCode, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("/api/s/{}/meta?passcode=9999", bundle.code),
        None,
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(bmeta["item_count"], json!(2));
    assert_eq!(bmeta["items"].as_array().unwrap().len(), 2);

    // Download the first item explicitly by item_id from the bundle.
    let b_dl = app
        .clone()
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!(
                    "/api/s/{}/download?item_id={}&passcode=9999",
                    bundle.code, item.id
                ))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(b_dl.status(), StatusCode::OK);
    let b_bytes = axum::body::to_bytes(b_dl.into_body(), 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(&b_bytes[..], payload);
}

#[tokio::test]
async fn websocket_that_stops_reading_is_dropped_not_buffered() {
    let (_app, state, _tmp) = spawn_test_server().await;
    let key = ("user-1".to_string(), "slow".to_string());
    let (slow_tx, _slow_rx) = tokio::sync::mpsc::channel(1);
    let (fast_tx, mut fast_rx) = tokio::sync::mpsc::channel(8);
    let slow = dropdrawer_server::state::WsConnection::new(slow_tx);
    let slow_closed = slow.closed_signal();
    state.connections.insert(key.clone(), slow);
    state.connections.insert(("user-1".into(), "fast".into()), fast_tx.into());

    state.broadcast_user("user-1", protocol::WsEvent::ConfigChanged);
    assert!(state.connections.contains_key(&key), "one queued event fits");
    state.broadcast_user("user-1", protocol::WsEvent::ConfigChanged);
    assert!(!state.connections.contains_key(&key), "a full queue drops the connection");
    assert!(slow_closed.is_cancelled(), "its handler is told to stop without draining the queue");
    assert!(state.connections.contains_key(&("user-1".into(), "fast".into())));
    assert!(fast_rx.try_recv().is_ok() && fast_rx.try_recv().is_ok());
}

#[tokio::test]
async fn limited_text_share_counts_when_its_text_is_shown() {
    let (app, _state, _tmp) = spawn_test_server().await;
    let (_, auth): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({ "username": "tess", "password": "password123" })),
    )
    .await;
    let (_, note): (StatusCode, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&auth.token),
        Some(serde_json::to_value(CreateDrawerItemRequest {
            device_id: "mac-tess".to_string(),
            kind: DrawerItemKind::Text,
            name: "note".to_string(),
            size: 6,
            mime_type: Some("text/plain".to_string()),
            blake3_hash: None,
            text_content: Some("secret".to_string()),
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: None,
            ttl_hours: None,
            target_device_ids: Vec::new(),
        })
        .unwrap()),
    )
    .await;
    let (st, share): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", note.id),
        Some(&auth.token),
        Some(json!({ "max_downloads": 1 })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, meta): (StatusCode, serde_json::Value) =
        send_json(&app, "GET", &format!("/api/s/{}/meta", share.code), None, None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(meta["text_content"], json!("secret"));
    assert_eq!(meta["download_count"], json!(1));

    let (st, _) = send_raw(&app, "GET", &format!("/api/s/{}/meta", share.code), None, None).await;
    assert_eq!(st, StatusCode::GONE, "the limit covers viewing the text, not only downloading it");
}

async fn send_raw(
    app: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<serde_json::Value>,
) -> (StatusCode, Vec<u8>) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(tok) = token {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {tok}"));
    }
    let req = match body {
        Some(b) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&b).unwrap()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024)
        .await
        .unwrap();
    (status, bytes.to_vec())
}

#[tokio::test]
async fn test_local_file_upload_limit_checks_plans_and_streams() {
    const LIMIT: usize = 10 * 1024 * 1024;
    let (app, state, _tmp) = test_server_with_local_file_limit(Some(LIMIT as u64));
    let (_, owner): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "owner", "password": "password123"})),
    )
    .await;
    let token = Some(owner.token.as_str());

    for size in [LIMIT, LIMIT + 1] {
        let (_, item): (_, DrawerItem) = send_json(
            &app,
            "POST",
            "/api/drawer/items",
            token,
            Some(json!({
                "device_id": "test-device",
                "name": "file.bin",
                "kind": "file",
                "size": size,
                "transfer_mode": "p2p_only",
            })),
        )
        .await;
        let item_url = format!("/api/drawer/items/{}", item.id);
        let (plan_status, _) = send_raw(
            &app,
            "POST",
            &format!("{item_url}/upload-plan"),
            token,
            Some(json!({})),
        )
        .await;
        if size > LIMIT {
            assert_eq!(plan_status, StatusCode::PAYLOAD_TOO_LARGE);
            continue;
        }
        assert_eq!(plan_status, StatusCode::OK);
        let upload = || {
            Request::builder()
                .method("PUT")
                .uri(format!("{item_url}/upload"))
                .header(header::AUTHORIZATION, format!("Bearer {}", owner.token))
        };
        let payload = bytes::Bytes::from(vec![1; LIMIT]);
        let at_limit = upload()
            .header(header::CONTENT_LENGTH, LIMIT)
            .body(Body::from(payload.clone()))
            .unwrap();
        assert_eq!(
            app.clone().oneshot(at_limit).await.unwrap().status(),
            StatusCode::OK
        );
        let over_limit = upload()
            .header(header::CONTENT_LENGTH, LIMIT + 1)
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.clone().oneshot(over_limit).await.unwrap().status(),
            StatusCode::PAYLOAD_TOO_LARGE
        );

        // An upload that omits Content-Length can exceed its declared item size.
        let chunks = futures_util::stream::iter([
            Ok::<_, std::io::Error>(bytes::Bytes::from(vec![2; LIMIT])),
            Ok(bytes::Bytes::from_static(b"x")),
        ]);
        let chunked = upload().body(Body::from_stream(chunks)).unwrap();
        assert_eq!(
            app.clone().oneshot(chunked).await.unwrap().status(),
            StatusCode::PAYLOAD_TOO_LARGE
        );
        let owner_id = &owner.user.id;
        let file_dir = state.user_local_storage_dir(owner_id).join(owner_id);
        assert_eq!(std::fs::read_dir(&file_dir).unwrap().count(), 1);
        let (download_status, old_file) =
            send_raw(&app, "GET", &format!("{item_url}/download"), token, None).await;
        assert_eq!(download_status, StatusCode::OK);
        assert_eq!(old_file.as_slice(), payload.as_ref());
    }
}

#[tokio::test]
async fn test_edit_local_storage_preserves_ownership_and_path() {
    let (app, state, _tmp) = spawn_test_server().await;
    let (_, owner): (_, AuthResponse) = send_json(
        &app, "POST", "/api/auth/register", None,
        Some(json!({"username": "owner", "password": "password123"})),
    ).await;
    let (_, other): (_, AuthResponse) = send_json(
        &app, "POST", "/api/auth/register", None,
        Some(json!({"username": "other", "password": "password123"})),
    ).await;
    let (_, backends): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "GET", "/api/storage", Some(&owner.token), None).await;
    let local = &backends[0];
    let url = format!("/api/storage/{}", local.id);
    let edit = json!({"name": "Local archive", "config": {"max_bytes": 1024}});

    for (method, path, body) in [
        ("GET", url.clone(), None),
        ("PATCH", url.clone(), Some(edit.clone())),
        ("PUT", format!("{url}/default"), None),
    ] {
        let (status, _) = send_raw(&app, method, &path, Some(&other.token), body).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    for config in [json!({"root_dir": "/"}), json!({"max_bytes": 0})] {
        let (status, _) = send_raw(
            &app, "PATCH", &url, Some(&owner.token),
            Some(json!({"name": "Local archive", "config": config})),
        ).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
    }
    let (status, edited): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "PATCH", &url, Some(&owner.token), Some(edit)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(edited[0].id, local.id);
    assert_eq!(edited[0].name, "Local archive");
    assert_eq!(edited[0].display_target, local.display_target);
    assert!(edited[0].is_default);
    let (_, settings): (_, serde_json::Value) =
        send_json(&app, "GET", &url, Some(&owner.token), None).await;
    assert_eq!(settings, json!({"max_bytes": 1024}));

    let (status, _): (_, Vec<StorageBackendSummary>) = send_json(
        &app, "PATCH", &url, Some(&owner.token),
        Some(json!({"name": "Local archive", "config": {"max_bytes": null}})),
    ).await;
    assert_eq!(status, StatusCode::OK);
    let record = state.resolve_backend(&owner.user.id, None).unwrap();
    assert!(matches!(record.config, StorageBackendConfig::Local { max_bytes: None, .. }));
}

#[tokio::test]
async fn test_local_storage_cannot_escape_server_storage_area() {
    let (app, state, tmp) = spawn_test_server().await;
    let secret = tmp.path().join("server-secret.txt");
    std::fs::write(&secret, b"top secret").unwrap();

    let (_, mallory): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "mallory", "password": "password123"})),
    )
    .await;
    let (_, device): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&mallory.token),
        Some(json!({"device_id": "m1", "name": "M", "platform": "linux"})),
    )
    .await;

    // A client-chosen root directory is replaced with the caller's own storage directory.
    let (status, backend): (_, StorageBackendSummary) = send_json(
        &app,
        "POST",
        "/api/storage",
        Some(&mallory.token),
        Some(json!({
            "name": "root",
            "config": {"kind": "local", "root_dir": "/"},
            "is_default": false,
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let stored = state
        .db
        .get_storage_backend(&backend.id, &mallory.user.id)
        .unwrap()
        .unwrap();
    match stored.config {
        StorageBackendConfig::Local { root_dir, .. } => assert_eq!(
            std::path::PathBuf::from(root_dir),
            tmp.path().join("local_blobs").join(&mallory.user.id)
        ),
        other => panic!("unexpected config {other:?}"),
    }

    let (_, item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&mallory.token),
        Some(json!({
            "device_id": device.id,
            "kind": "file",
            "name": "x.bin",
            "size": 10,
            "transfer_mode": "p2p_only",
        })),
    )
    .await;

    // The client cannot pick an arbitrary key when confirming a direct upload.
    let forged_key = secret.to_string_lossy().trim_start_matches('/').to_string();
    let (status, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/confirm-upload", item.id),
        Some(&mallory.token),
        Some(json!({"storage_backend_id": backend.id, "remote_key": forged_key})),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    // A pre-existing record pointing outside the storage area is refused when used,
    // and keys outside the owner's namespace are refused even inside it.
    let escaped = state
        .db
        .create_storage_backend(
            "legacy-escape",
            &mallory.user.id,
            "legacy",
            &StorageBackendConfig::Local {
                root_dir: "/".to_string(),
                max_bytes: None,
            },
            false,
        )
        .unwrap();
    assert!(state.build_storage_provider(&escaped).is_err());
    for (backend_id, key) in [("legacy-escape", forged_key.as_str()), (backend.id.as_str(), "other-user/x")] {
        state
            .db
            .mark_item_cloud_ready(&item.id, &mallory.user.id, backend_id, key, None, None)
            .unwrap();
        let (status, body) = send_raw(
            &app,
            "GET",
            &format!("/api/drawer/items/{}/download", item.id),
            Some(&mallory.token),
            None,
        )
        .await;
        assert_ne!(status, StatusCode::OK, "{key}");
        assert!(!body.windows(10).any(|w| w == b"top secret"));
    }
    state
        .db
        .mark_item_cloud_ready(&item.id, &mallory.user.id, "legacy-escape", &forged_key, None, None)
        .unwrap();
    let (status, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/drawer/items/{}", item.id),
        Some(&mallory.token),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::BAD_GATEWAY);
    assert_eq!(std::fs::read(&secret).unwrap(), b"top secret");
    assert!(
        state.db.get_drawer_item(&item.id, &mallory.user.id).unwrap().is_some(),
        "retain the drawer record when its storage path is rejected"
    );

    state.set_registration_open(false);
    let (status, _) = send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "eve", "password": "password123"})),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn drive_authorization_limits_pending_requests_per_account() {
    let (app, _, _tmp) = spawn_test_server().await;
    let alice = register_user(&app, "drive-alice").await;
    let bob = register_user(&app, "drive-bob").await;
    let body = json!({"name":"Drive","client_id":"fixture","client_secret":"fixture","redirect_uri":"https://example.invalid/callback"});
    for expected in [StatusCode::OK, StatusCode::OK, StatusCode::OK, StatusCode::OK, StatusCode::TOO_MANY_REQUESTS] {
        assert_eq!(send_raw(&app, "POST", "/api/oauth/google/start", Some(&alice.token), Some(body.clone())).await.0, expected);
    }
    assert_eq!(send_raw(&app, "POST", "/api/oauth/google/start", Some(&bob.token), Some(body)).await.0, StatusCode::OK);
}

#[tokio::test]
async fn google_drive_callback_uses_static_html_and_expires_pending_states() {
    use std::time::{Duration, Instant};
    use dropdrawer_server::state::PendingGoogleOAuth;

    let (app, state, _tmp) = spawn_test_server().await;
    let pending = PendingGoogleOAuth {
        reconnect: None,
        confirmation: "12345678".into(),
        user_id: "test-user".into(),
        name: "test-drive".into(),
        client_id: "test-client".into(),
        client_secret: "test-secret".into(),
        folder_id: "root".into(),
        is_default: false,
        redirect_uri: "http://example.test/callback".into(),
        expires_at: Instant::now() + Duration::from_secs(60),
    };
    state.pending_google_oauth.lock().await.insert("cancelled".into(), pending.clone());
    let uri = "/api/oauth/google/callback?error=%3Cb%3Ecallback-marker%3C%2Fb%3E&state=cancelled";
    let response = app.clone().oneshot(Request::get(uri).body(Body::empty()).unwrap())
        .await.unwrap();
    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    assert!(response.headers()[header::CONTENT_SECURITY_POLICY]
        .to_str().unwrap().contains("default-src 'none'"));
    assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
    let body = axum::body::to_bytes(response.into_body(), 8192).await.unwrap();
    assert!(!String::from_utf8_lossy(&body).contains("callback-marker"));
    assert!(!state.pending_google_oauth.lock().await.contains_key("cancelled"));

    let nonce = uuid::Uuid::new_v4();
    state.pending_google_oauth.lock().await.insert(nonce.to_string(), pending.clone());
    let (status, page) = send_raw(&app, "GET", &format!("/api/oauth/google/callback?state={nonce}&code=fixture"), None, None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(!String::from_utf8_lossy(&page).contains(&pending.confirmation));
    let req = Request::post("/api/oauth/google/callback")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(format!("state={nonce}&code=fixture&confirmation=wrong"))).unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), StatusCode::BAD_REQUEST);
    assert!(!state.pending_google_oauth.lock().await.contains_key(&nonce.to_string()));

    let expired = PendingGoogleOAuth {
        expires_at: Instant::now() - Duration::from_secs(1),
        ..pending.clone()
    };
    state.pending_google_oauth.lock().await.insert("callback-expired".into(), expired.clone());
    let (status, body) = send_raw(
        &app, "GET", "/api/oauth/google/callback?state=callback-expired&code=unused", None, None,
    ).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("授权会话已过期"));
    assert!(!state.pending_google_oauth.lock().await.contains_key("callback-expired"));

    state.pending_google_oauth.lock().await.insert("cleanup-expired".into(), expired);
    state.pending_google_oauth.lock().await.insert("still-valid".into(), pending);
    run_ttl_cleanup_once(&state).await.unwrap();
    assert!(!state.pending_google_oauth.lock().await.contains_key("cleanup-expired"));
    assert!(state.pending_google_oauth.lock().await.contains_key("still-valid"));
}

#[tokio::test]
async fn public_share_misses_are_limited_across_endpoints() {
    let (app, _state, _tmp) = spawn_test_server().await;
    let peer = "192.168.50.10:12000".parse::<std::net::SocketAddr>().unwrap();
    let app_at_peer = app.clone().layer(Extension(ConnectInfo(peer)));
    for attempt in 0..60 {
        let uri = if attempt % 2 == 0 {
            format!("/api/s/{attempt:012}/meta")
        } else {
            format!("/api/s/{attempt:08}/download")
        };
        let (status, _) = send_raw(&app_at_peer, "GET", &uri, None, None).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    let uri = "/api/s/000000000061/download";
    let (status, _) = send_raw(&app_at_peer, "GET", uri, None, None).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
    let peer = "192.168.50.11:12000".parse::<std::net::SocketAddr>().unwrap();
    let (status, _) = send_raw(&app.layer(Extension(ConnectInfo(peer))), "GET", uri, None, None).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn forged_forwarded_entries_do_not_reset_the_login_limit() {
    let (app, _state, _tmp) = spawn_test_server().await;
    send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "alice", "password": "password123"})),
    )
    .await;
    // Behind nginx with `$proxy_add_x_forwarded_for`: the client may put anything
    // in front, the proxy appends the address it really saw.
    let proxy = "127.0.0.1:40000".parse::<std::net::SocketAddr>().unwrap();
    let behind_proxy = app.layer(Extension(ConnectInfo(proxy))).layer(Extension(TrustProxy(true)));
    let login = |forwarded: String, password: &str| {
        Request::post("/api/auth/login")
            .header(header::CONTENT_TYPE, "application/json")
            .header("x-forwarded-for", forwarded)
            .header("x-real-ip", "198.51.100.250")
            .body(Body::from(json!({"username": "alice", "password": password}).to_string()))
            .unwrap()
    };
    for attempt in 0..10 {
        let forged = format!("198.51.100.{attempt}, 203.0.113.20");
        let response = behind_proxy.clone().oneshot(login(forged, "wrong-password")).await.unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
    }
    let response = behind_proxy
        .clone()
        .oneshot(login("198.51.100.99, 203.0.113.20".into(), "password123"))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
    // A different real client behind the same proxy is unaffected.
    let response = behind_proxy.oneshot(login("203.0.113.21".into(), "password123")).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
}

#[tokio::test]
async fn ordinary_login_only_reveals_disabled_status_after_password_verification() {
    let (app, state, _tmp) = spawn_test_server().await;
    let user = register_user(&app, "fixture").await;
    state.db.set_user_disabled(&user.user.id, true).unwrap();
    for (password, expected) in [("incorrect", StatusCode::UNAUTHORIZED), ("password123", StatusCode::FORBIDDEN)] {
        let (status, _) = send_raw(&app, "POST", "/api/auth/login", None,
            Some(json!({"username": "fixture", "password": password}))).await;
        assert_eq!(status, expected);
    }
    for _ in 0..40 { state.failed_account_logins.record_failure("fixture"); }
    let (status, _) = send_raw(&app, "POST", "/api/auth/login", None,
        Some(json!({"username": "fixture", "password": "password123"}))).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn test_login_and_passcode_guessing_is_throttled() {
    let (app, _state, _tmp) = spawn_test_server().await;
    let (_, alice): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "alice", "password": "password123"})),
    )
    .await;

    let peer = "192.168.50.10:12000".parse::<std::net::SocketAddr>().unwrap();
    let app_at_peer = app.clone().layer(Extension(ConnectInfo(peer)));
    for _ in 0..10 {
        let (status, _) = send_raw(
            &app_at_peer,
            "POST",
            "/api/auth/login",
            None,
            Some(json!({"username": "alice", "password": "wrong-password"})),
        )
        .await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }
    // Forwarded IPs are ignored on a directly exposed server, including Docker.
    let request = || Request::post("/api/auth/login")
        .header(header::CONTENT_TYPE, "application/json")
        .header("x-forwarded-for", "203.0.113.20")
        .body(Body::from(json!({"username": "alice", "password": "password123"}).to_string()))
        .unwrap();
    let response = app_at_peer.clone().oneshot(request()).await.unwrap();
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);

    let response = app_at_peer.layer(Extension(TrustProxy(true)))
        .oneshot(request()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);

    let peer = "192.168.50.11:12000".parse::<std::net::SocketAddr>().unwrap();
    let response = app.clone().layer(Extension(ConnectInfo(peer)))
        .oneshot(request()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);

    let (_, device): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&alice.token),
        Some(json!({"device_id": "d1", "name": "D", "platform": "linux"})),
    )
    .await;
    let (_, item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&alice.token),
        Some(json!({
            "device_id": device.id,
            "kind": "text",
            "name": "note",
            "size": 5,
            "text_content": "hello",
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (status, share): (_, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item.id),
        Some(&alice.token),
        Some(json!({"passcode": "4321", "max_downloads": 1})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    // Text shares honour the download limit.
    let download = |passcode: &str| {
        format!("/api/s/{}/download?passcode={passcode}", share.code)
    };
    let (status, body) = send_raw(&app, "GET", &download("4321"), None, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, b"hello");
    let (status, _) = send_raw(&app, "GET", &download("4321"), None, None).await;
    assert_eq!(status, StatusCode::GONE);

    // A second share to exercise passcode throttling on the meta endpoint.
    let (_, share): (_, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item.id),
        Some(&alice.token),
        Some(json!({"passcode": "4321"})),
    )
    .await;
    for guess in 0..10 {
        let (status, meta): (_, serde_json::Value) = send_json(
            &app,
            "GET",
            &format!("/api/s/{}/meta?passcode={guess:04}", share.code),
            None,
            None,
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(meta["locked"], true);
    }
    let (status, _) = send_raw(
        &app,
        "GET",
        &format!("/api/s/{}/meta?passcode=4321", share.code),
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
    // Viewing the locked page without a passcode still works.
    let (status, _) = send_raw(&app, "GET", &format!("/api/s/{}/meta", share.code), None, None).await;
    assert_eq!(status, StatusCode::OK);
}

#[tokio::test]
async fn test_self_service_account_password_email_bind_and_delete() {
    use dropdrawer_server::mailer::MemoryEmailSender;
    use protocol::AccountInfo;

    let (app, state, _tmp) = spawn_test_server().await;
    let sink = MemoryEmailSender::new();
    state.set_email_sender(Arc::new(sink.clone()));

    let (st, reg): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "self_user", "password": "oldpassword"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // 1. Inspect account info via GET /api/auth/me.
    let (st, info): (StatusCode, AccountInfo) =
        send_json(&app, "GET", "/api/auth/me", Some(&reg.token), None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(info.username, "self_user");
    assert!(info.has_password);
    assert!(!info.email_verified);
    assert!(info.email_binding_available);

    // 2. Bind verified email via code.
    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/auth/me/email/send-code",
        Some(&reg.token),
        Some(json!({"email": "self@example.com"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let emails = sink.take_sent();
    assert_eq!(emails.len(), 1);
    let code = emails[0].subject.rsplit('：').next().unwrap().trim().to_string();

    // A session alone can't change the recovery email: the password is required.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/email/confirm",
        Some(&reg.token),
        Some(json!({"email": "self@example.com", "code": code})),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    let (st, bound): (StatusCode, AccountInfo) = send_json(
        &app,
        "POST",
        "/api/auth/me/email/confirm",
        Some(&reg.token),
        Some(json!({"email": "self@example.com", "code": code, "current_password": "oldpassword"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(bound.email.as_deref(), Some("self@example.com"));
    assert!(bound.email_verified);

    // 3. Change password -> old token revoked, new token works.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/password",
        Some(&reg.token),
        Some(json!({"current_password": "wrong", "new_password": "newpassword123"})),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // Two live devices: the one changing the password keeps its connection,
    // the other is disconnected along with its now-revoked token.
    for device in ["this-device", "other-device"] {
        let (tx, _rx) = tokio::sync::mpsc::channel(8);
        state.connections.insert((reg.user.id.clone(), device.into()), tx.into());
    }
    let (st, updated): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/me/password",
        Some(&reg.token),
        Some(json!({
            "current_password": "oldpassword",
            "new_password": "newpassword123",
            "device_id": "this-device",
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(state.connections.contains_key(&(reg.user.id.clone(), "this-device".into())));
    assert!(!state.connections.contains_key(&(reg.user.id.clone(), "other-device".into())));

    // Old token must be rejected now.
    let (st, _) = send_raw(&app, "GET", "/api/auth/me", Some(&reg.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    // New token works.
    let (st, _): (StatusCode, AccountInfo) =
        send_json(&app, "GET", "/api/auth/me", Some(&updated.token), None).await;
    assert_eq!(st, StatusCode::OK);

    // 4. Delete own account (wrong password fails, right password deletes user & invalidates token).
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/delete",
        Some(&updated.token),
        Some(json!({"password": "wrong"})),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/delete",
        Some(&updated.token),
        Some(json!({"password": "newpassword123"})),
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);

    let (st, _) = send_raw(&app, "GET", "/api/auth/me", Some(&updated.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn passwordless_accounts_must_sign_in_again_for_security_changes() {
    use dropdrawer_server::auth::Claims;
    use dropdrawer_server::mailer::MemoryEmailSender;
    use jsonwebtoken::{EncodingKey, Header, encode};

    let (app, state, _tmp) = spawn_test_server().await;
    state.set_email_sender(Arc::new(MemoryEmailSender::new()));
    // A Google-only account: no password to ask for.
    let user = state.db.create_user("g-user", "gina", "").unwrap();
    let token_signed_in = |minutes_ago: i64| {
        let now = Utc::now();
        let claims = Claims {
            sub: user.id.clone(),
            username: user.username.clone(),
            exp: (now + Duration::days(1)).timestamp() as usize,
            role: None,
            ver: 0,
            iat: (now - Duration::minutes(minutes_ago)).timestamp() as usize,
        };
        encode(&Header::default(), &claims, &EncodingKey::from_secret(state.jwt_secret.as_bytes())).unwrap()
    };
    let stale = token_signed_in(60);
    let fresh = token_signed_in(1);

    // An old session can't set a password, change the email or delete the account.
    for (path, body) in [
        ("/api/auth/me/password", json!({"new_password": "brand-new-password"})),
        ("/api/auth/me/email/send-code", json!({"email": "gina@example.com"})),
        ("/api/auth/me/email/confirm", json!({"email": "gina@example.com", "code": "123456"})),
        ("/api/auth/me/delete", json!({"confirm_username": "gina"})),
    ] {
        let (st, body) = send_raw(&app, "POST", path, Some(&stale), Some(body)).await;
        assert_eq!(st, StatusCode::FORBIDDEN, "{path}");
        assert!(String::from_utf8_lossy(&body).contains("重新用 Google 登录"), "{path}");
    }
    // After signing in again it works.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/password",
        Some(&fresh),
        Some(json!({"new_password": "brand-new-password"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
}

/// A drawer file whose storage delete fails: a directory sits where the file should be.
fn stuck_cloud_file(state: &AppState, user_id: &str) -> std::path::PathBuf {
    let backend = state.resolve_backend(user_id, None).unwrap();
    let storage_key = format!("{user_id}/stuck.txt");
    let path = state.user_local_storage_dir(user_id).join(&storage_key);
    std::fs::create_dir_all(&path).unwrap();
    std::fs::write(path.join("keep"), b"x").unwrap();
    state
        .db
        .create_drawer_item(&DrawerItemRow {
            id: "stuck".into(),
            user_id: user_id.to_owned(),
            owner_device_id: "device".into(),
            kind: DrawerItemKind::File,
            name: "stuck.txt".into(),
            size: 1,
            mime_type: None,
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: Some(backend.id),
            storage_path: Some(storage_key),
            cloud_ready: true,
            expires_at: None,
            created_at: Utc::now(),
            target_device_ids: Vec::new(),
        })
        .unwrap();
    path
}

#[tokio::test]
async fn admin_delete_keeps_users_with_stuck_files_unless_forced() {
    let (app, state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let user = state.db.create_user("stuck-user", "stuck", "").unwrap();
    stuck_cloud_file(&state, &user.id);
    let uri = format!("/api/admin/users/{}", user.id);

    let (st, _) = send_raw(&app, "DELETE", &uri, Some(&admin), None).await;
    assert_eq!(st, StatusCode::CONFLICT);
    assert!(state.db.find_user_by_id(&user.id).unwrap().is_some());

    let (st, _) = send_raw(&app, "DELETE", &format!("{uri}?force=true"), Some(&admin), None).await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    assert!(state.db.find_user_by_id(&user.id).unwrap().is_none());
}

#[tokio::test]
async fn account_is_kept_when_its_cloud_files_cannot_be_deleted() {
    let (app, state, _tmp) = spawn_test_server().await;
    let (_, reg): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "leaver", "password": "password123"})),
    )
    .await;
    let user_id = reg.user.id.clone();
    let path = stuck_cloud_file(&state, &user_id);

    let delete = || {
        send_raw(
            &app,
            "POST",
            "/api/auth/me/delete",
            Some(&reg.token),
            Some(json!({"password": "password123"})),
        )
    };
    let (st, _) = delete().await;
    assert_eq!(st, StatusCode::BAD_GATEWAY);
    // The account, its storage settings and the retry record all remain.
    assert!(state.db.find_user_by_id(&user_id).unwrap().is_some());
    assert!(state.db.get_drawer_item("stuck", &user_id).unwrap().is_some());

    // Once the file can be removed, deletion goes through.
    std::fs::remove_dir_all(&path).unwrap();
    std::fs::write(&path, b"x").unwrap();
    let (st, _) = delete().await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    assert!(state.db.find_user_by_id(&user_id).unwrap().is_none());
    assert!(!path.exists());
}

#[tokio::test]
async fn account_deletion_keeps_files_on_a_blocked_storage_endpoint() {
    let (app, state, _tmp) = spawn_test_server().await;
    let (_, reg): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "nas_owner", "password": "password123"})),
    )
    .await;
    let user_id = &reg.user.id;
    let backend = state
        .db
        .create_storage_backend(
            "office-nas",
            user_id,
            "Office NAS",
            &StorageBackendConfig::WebDav {
                base_url: "http://127.0.0.1:9/dav".into(),
                username: "test-user".into(),
                password: "test-password".into(),
            },
            false,
        )
        .unwrap();
    let mut settings = state.runtime_settings();
    settings.storage_policy.block_private_endpoints = true;
    state.apply_and_persist_settings(settings).unwrap();

    state
        .db
        .create_drawer_item(&DrawerItemRow {
            id: "stuck".into(),
            user_id: user_id.clone(),
            owner_device_id: "device".into(),
            kind: DrawerItemKind::File,
            name: "stuck.txt".into(),
            size: 1,
            mime_type: None,
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached,
            storage_backend_id: Some(backend.id.clone()),
            storage_path: Some("stuck.txt".into()),
            cloud_ready: true,
            expires_at: None,
            created_at: Utc::now(),
            target_device_ids: Vec::new(),
        })
        .unwrap();
    let (status, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/delete",
        Some(&reg.token),
        Some(json!({"password": "password123"})),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_GATEWAY);
    assert!(state.db.find_user_by_id(user_id).unwrap().is_some());
    let item = state.db.get_drawer_item("stuck", user_id).unwrap().unwrap();
    assert_eq!(item.storage_backend_id.as_deref(), Some(backend.id.as_str()));
    assert_eq!(item.storage_path.as_deref(), Some("stuck.txt"));
}

#[tokio::test]
async fn test_cloud_upload_deduplication_and_refcounted_deletion() {
    use sha2::{Digest, Sha256};

    let (app, state, _tmp) = spawn_test_server().await;
    let (_, alice): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "dedup_alice", "password": "password123"})),
    )
    .await;
    let (_, bob): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "dedup_bob", "password": "password123"})),
    )
    .await;

    let (_, alice_dev): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&alice.token),
        Some(json!({"device_id": "a-dev", "name": "Mac", "platform": "macos"})),
    )
    .await;
    let (_, bob_dev): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&bob.token),
        Some(json!({"device_id": "b-dev", "name": "Win", "platform": "windows"})),
    )
    .await;

    let payload = b"telegram-style-dedup-content-payload-0123456789";
    let digest = hex::encode(Sha256::digest(payload));

    // 1. Alice uploads item 1 normally.
    let (_, item1): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&alice.token),
        Some(json!({
            "device_id": alice_dev.id,
            "kind": "file",
            "name": "report-v1.bin",
            "size": payload.len(),
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (status, plan1): (_, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item1.id),
        Some(&alice.token),
        Some(json!({"content_sha256": digest, "size": payload.len()})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let upload_url = match plan1 {
        UploadPlan::ServerStreamPut { url, .. } => url,
        other => panic!("expected ServerStreamPut for first upload, got {other:?}"),
    };
    let put_req = Request::builder()
        .method("PUT")
        .uri(&upload_url)
        .header(header::AUTHORIZATION, format!("Bearer {}", alice.token))
        .body(Body::from(payload.to_vec()))
        .unwrap();
    let put_resp = app.clone().oneshot(put_req).await.unwrap();
    assert_eq!(put_resp.status(), StatusCode::OK);

    let (status, download): (_, DownloadPlan) = send_json(&app, "GET",
        &format!("/api/drawer/items/{}/download-plan", item1.id), Some(&alice.token), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(download.cloud.unwrap().content_sha256.as_deref(), Some(digest.as_str()));

    let alice_blob_root = state.user_local_storage_dir(&alice.user.id);
    let alice_blob_dir = alice_blob_root.join(&alice.user.id);
    let count_blobs = |dir: &std::path::Path| -> usize {
        std::fs::read_dir(dir)
            .map(|rd| rd.filter_map(|e| e.ok()).filter(|e| e.path().is_file()).count())
            .unwrap_or(0)
    };
    assert_eq!(count_blobs(&alice_blob_dir), 1);

    // 2. Alice uploads item 2 with identical content under a different filename -> instant dedup.
    let (_, item2): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&alice.token),
        Some(json!({
            "device_id": alice_dev.id,
            "kind": "file",
            "name": "report-v2.bin",
            "size": payload.len(),
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (status, plan2): (_, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item2.id),
        Some(&alice.token),
        Some(json!({"content_sha256": digest.to_uppercase(), "size": payload.len()})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    match plan2 {
        UploadPlan::AlreadyCached { item } => {
            assert_eq!(item.id, item2.id);
            assert!(item.cloud_ready);
            assert_eq!(item.name, "report-v2.bin");
        }
        other => panic!("expected AlreadyCached for duplicate upload, got {other:?}"),
    }
    assert_eq!(count_blobs(&alice_blob_dir), 1);

    // 3. Cross-user isolation: Bob uploading the exact same content must NOT dedup against Alice.
    let (_, bob_item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&bob.token),
        Some(json!({
            "device_id": bob_dev.id,
            "kind": "file",
            "name": "bob-copy.bin",
            "size": payload.len(),
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (status, bob_plan): (_, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", bob_item.id),
        Some(&bob.token),
        Some(json!({"content_sha256": digest, "size": payload.len()})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        matches!(bob_plan, UploadPlan::ServerStreamPut { .. }),
        "cross-user upload must never dedup: {bob_plan:?}"
    );

    // Re-uploading the original item must not overwrite the deduplicated copy.
    let replacement = Request::put(&upload_url)
        .header(header::AUTHORIZATION, format!("Bearer {}", alice.token))
        .body(Body::from(vec![b'Z'; payload.len()]))
        .unwrap();
    assert_eq!(
        app.clone().oneshot(replacement).await.unwrap().status(),
        StatusCode::OK
    );
    assert_eq!(count_blobs(&alice_blob_dir), 2);

    let read = Request::get(format!("/api/drawer/items/{}/download", item1.id))
        .header(header::AUTHORIZATION, format!("Bearer {}", alice.token))
        .body(Body::empty()).unwrap();
    let response = app.clone().oneshot(read).await.unwrap();
    assert_eq!(axum::body::to_bytes(response.into_body(), 1024).await.unwrap().as_ref(), vec![b'Z'; payload.len()]);

    // Switch item 1 back to the shared original. Its private replacement is now unreferenced.
    let (_, revert): (_, UploadPlan) = send_json(
        &app, "POST", &format!("/api/drawer/items/{}/upload-plan", item1.id),
        Some(&alice.token), Some(json!({"content_sha256": digest, "size": payload.len()})),
    ).await;
    assert!(matches!(revert, UploadPlan::AlreadyCached { .. }));
    assert_eq!(count_blobs(&alice_blob_dir), 1);

    // 4. Deleting item 1 must preserve the shared blob so item 2 still downloads intact.
    let (status, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/drawer/items/{}", item1.id),
        Some(&alice.token),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert_eq!(count_blobs(&alice_blob_dir), 1);

    let dl_req = Request::builder()
        .method("GET")
        .uri(format!("/api/drawer/items/{}/download", item2.id))
        .header(header::AUTHORIZATION, format!("Bearer {}", alice.token))
        .body(Body::empty())
        .unwrap();
    let dl_resp = app.clone().oneshot(dl_req).await.unwrap();
    assert_eq!(dl_resp.status(), StatusCode::OK);
    let disp = dl_resp
        .headers()
        .get(header::CONTENT_DISPOSITION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    assert!(disp.contains("report-v2.bin"), "unexpected Content-Disposition: {disp}");
    let dl_bytes = axum::body::to_bytes(dl_resp.into_body(), 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(dl_bytes.as_ref(), payload);

    // 5. Ghost-reuse protection: if the underlying blob is missing on disk,
    //    a new upload falls back to normal upload instead of returning AlreadyCached.
    let row2 = state
        .db
        .get_drawer_item(&item2.id, &alice.user.id)
        .unwrap()
        .unwrap();
    let blob_rel = row2.storage_path.unwrap();
    std::fs::remove_file(alice_blob_root.join(&blob_rel)).unwrap();
    assert_eq!(count_blobs(&alice_blob_dir), 0);

    let (_, item3): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&alice.token),
        Some(json!({
            "device_id": alice_dev.id,
            "kind": "file",
            "name": "report-v3.bin",
            "size": payload.len(),
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (status, plan3): (_, UploadPlan) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", item3.id),
        Some(&alice.token),
        Some(json!({"content_sha256": digest, "size": payload.len()})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        matches!(plan3, UploadPlan::ServerStreamPut { .. }),
        "missing physical blob must fall back to normal upload: {plan3:?}"
    );

    // 6. Re-upload item3 and verify deleting the final reference removes the physical blob.
    let upload_url3 = match plan3 {
        UploadPlan::ServerStreamPut { url, .. } => url,
        _ => unreachable!(),
    };
    let put_resp3 = app
        .clone()
        .oneshot(
            Request::builder()
                .method("PUT")
                .uri(&upload_url3)
                .header(header::AUTHORIZATION, format!("Bearer {}", alice.token))
                .body(Body::from(payload.to_vec()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(put_resp3.status(), StatusCode::OK);
    assert_eq!(count_blobs(&alice_blob_dir), 1);

    let (status, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/drawer/items/{}", item3.id),
        Some(&alice.token),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert_eq!(count_blobs(&alice_blob_dir), 0);
}

#[tokio::test]
async fn test_admin_console_auth_hot_settings_invites_and_user_governance() {
    use dropdrawer_server::{
        settings::RuntimeSettings,
    };
    use protocol::AuthPublicConfig;

    // 1. The console is disabled by default.
    let (disabled_app, _, _tmp0) = spawn_test_server().await;
    let (st, _) = send_raw(&disabled_app, "GET", "/admin", None, None).await;
    assert_eq!(st, StatusCode::NOT_FOUND);
    let (st, _) = send_raw(
        &disabled_app,
        "POST",
        "/api/admin/login",
        None,
        Some(json!({"token": "anything"})),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);

    // 2. The explicitly enabled console accepts a provisioned account.
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("admin.db")).unwrap();
    create_test_admin(&db);
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("blobs"),
        RuntimeSettings::default(),
        true,
    );
    let app = build_router(state.clone());

    let (st, page) = send_raw(&app, "GET", "/admin", None, None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(String::from_utf8_lossy(&page).contains("DropDrawer Admin"));

    // Removed key login and old key-based sessions both fail.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(json!({"token": "wrong-token"})),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    let legacy = dropdrawer_server::auth::create_admin_jwt(&state.jwt_secret, None, 0).unwrap();
    let (st, _) = send_raw(&app, "GET", "/api/admin/session", Some(&legacy), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    let (st, login_json): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(test_admin_credentials()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let admin_jwt = login_json["token"].as_str().unwrap().to_string();

    // Admin JWT cannot access regular user endpoints.
    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&admin_jwt), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // 3. Hot-configure invite_only + Google OAuth via /api/admin/settings.
    let (st, saved): (StatusCode, serde_json::Value) = send_json(
        &app,
        "PUT",
        "/api/admin/settings",
        Some(&admin_jwt),
        Some(json!({
            "registration_mode": "invite_only",
            "password_login_enabled": true,
            "email_verification_required": false,
            "email_allowed_domains": [],
            "email_blocked_domains": [],
            "local_max_file_bytes": 10485760,
            "default_user_local_quota_bytes": 104857600,
            "google": {
                "enabled": true,
                "client_id": "hot-client-id",
                "client_secret": "hot-secret-value",
                "redirect_uri": "https://drop.example.com/api/auth/google/callback"
            },
            "smtp": {
                "enabled": false,
                "host": "",
                "port": 587,
                "security": "start_tls",
                "username": "",
                "password": null,
                "from_address": "",
                "from_name": "DropDrawer"
            }
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(saved["google"]["has_client_secret"], true);
    assert!(saved["google"].get("client_secret").is_none());

    // Public auth config reflects hot changes immediately without restart.
    let (st, pub_cfg): (StatusCode, AuthPublicConfig) =
        send_json(&app, "GET", "/api/auth/config", None, None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(pub_cfg.registration_mode, "invite_only");
    assert!(pub_cfg.providers.iter().any(|p| p.id == "google" && p.enabled));

    // Google /start works live after hot configuration!
    let (st, google_start): (StatusCode, serde_json::Value) =
        send_json(&app, "POST", "/api/auth/google/start", None, None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(
        google_start["authorization_url"]
            .as_str()
            .unwrap()
            .contains("hot-client-id")
    );

    // 4. Invite-only registration enforcement.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "noinvite", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (st, invite): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/admin/invites",
        Some(&admin_jwt),
        Some(json!({"note": "vip", "max_uses": 1, "expires_hours": 24})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let invite_code = invite["code"].as_str().unwrap().to_string();

    let (st, alice): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({
            "username": "alice_vip",
            "password": "password123",
            "invite_code": invite_code,
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // Regular user JWT cannot access /api/admin/*.
    let (st, _) = send_raw(&app, "GET", "/api/admin/overview", Some(&alice.token), None).await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Reusing single-use invite fails.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({
            "username": "alice_vip_2",
            "password": "password123",
            "invite_code": invite_code,
        })),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // 5. Disable user -> existing JWT immediately rejected & login blocked.
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/admin/users/{}/disable", alice.user.id),
        Some(&admin_jwt),
        Some(json!({"disabled": true})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&alice.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "alice_vip", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Re-enable, admin reset password, create share, then admin revokes share & deletes user.
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/admin/users/{}/disable", alice.user.id),
        Some(&admin_jwt),
        Some(json!({"disabled": false})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/admin/users/{}/reset-password", alice.user.id),
        Some(&admin_jwt),
        Some(json!({"new_password": "newpassword999"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, relogin): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "alice_vip", "password": "newpassword999"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (_, dev): (_, DeviceInfo) = send_json(
        &app,
        "POST",
        "/api/devices",
        Some(&relogin.token),
        Some(json!({"device_id": "d1", "name": "Mac", "platform": "macos"})),
    )
    .await;
    let (_, item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        Some(&relogin.token),
        Some(json!({
            "device_id": dev.id,
            "kind": "text",
            "name": "note",
            "size": 4,
            "text_content": "test",
            "transfer_mode": "cloud_cached",
        })),
    )
    .await;
    let (_, share): (_, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", item.id),
        Some(&relogin.token),
        Some(json!({})),
    )
    .await;

    let (st, shares): (StatusCode, Vec<serde_json::Value>) =
        send_json(&app, "GET", "/api/admin/shares", Some(&admin_jwt), None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(shares.iter().any(|s| s["code"] == share.code));

    let (st, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/admin/shares/{}", share.code),
        Some(&admin_jwt),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);

    let (st, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/admin/users/{}", alice.user.id),
        Some(&admin_jwt),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
}

#[tokio::test]
async fn test_email_verification_registration_domain_rules_and_password_reset() {
    use dropdrawer_server::{
        mailer::MemoryEmailSender,
        settings::RuntimeSettings,
    };
    use protocol::AuthPublicConfig;

    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("email.db")).unwrap();
    create_test_admin(&db);
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("blobs"),
        RuntimeSettings::default(),
        true,
    );
    let sink = MemoryEmailSender::new();
    state.set_email_sender(Arc::new(sink.clone()));
    let app = build_router(state.clone());

    let (_, admin_login): (_, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(test_admin_credentials()),
    )
    .await;
    let admin_jwt = admin_login["token"].as_str().unwrap().to_string();

    // Enable SMTP + required email verification + domain whitelist.
    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "PUT",
        "/api/admin/settings",
        Some(&admin_jwt),
        Some(json!({
            "registration_mode": "open",
            "password_login_enabled": true,
            "email_verification_required": true,
            "email_allowed_domains": ["company.com"],
            "email_blocked_domains": [],
            "local_max_file_bytes": null,
            "default_user_local_quota_bytes": null,
            "google": {"enabled": false, "client_id": "", "client_secret": null, "redirect_uri": ""},
            "smtp": {
                "enabled": true,
                "host": "smtp.company.com",
                "port": 587,
                "security": "start_tls",
                "username": "noreply@company.com",
                "password": "app-password",
                "from_address": "noreply@company.com",
                "from_name": "DropDrawer"
            }
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // Public auth config advertises email verification and password reset.
    let (_, pub_cfg): (_, AuthPublicConfig) =
        send_json(&app, "GET", "/api/auth/config", None, None).await;
    assert!(pub_cfg.email_verification_required);
    assert!(pub_cfg.email_password_reset_enabled);

    // Admin SMTP test button works.
    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/admin/smtp/test",
        Some(&admin_jwt),
        Some(json!({"to": "ops@company.com"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let sent = sink.take_sent();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].to, "ops@company.com");

    // Non-whitelisted domain blocked.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/email/send-code",
        None,
        Some(json!({"email": "stranger@other.org", "purpose": "register"})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Send register verification code to whitelisted email.
    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/auth/email/send-code",
        None,
        Some(json!({"email": "bob@company.com", "purpose": "register"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let reg_emails = sink.take_sent();
    assert_eq!(reg_emails.len(), 1);
    let code = reg_emails[0]
        .subject
        .rsplit('：')
        .next()
        .unwrap()
        .trim()
        .to_string();
    assert_eq!(code.len(), 6);

    // Wrong code rejected; valid code registers user with verified email.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({
            "username": "bob",
            "password": "password123",
            "email": "bob@company.com",
            "email_code": "000000"
        })),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let (st, reg): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({
            "username": "bob",
            "password": "password123",
            "email": "bob@company.com",
            "email_code": code
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(reg.user.email.as_deref(), Some("bob@company.com"));

    // User can log in with verified email address directly.
    let (st, _): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "BOB@company.com", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    // Self-service password reset via email verification code.
    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/auth/email/send-code",
        None,
        Some(json!({"email": "bob@company.com", "purpose": "reset_password"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let reset_emails = sink.take_sent();
    assert_eq!(reset_emails.len(), 1);
    let reset_code = reset_emails[0]
        .subject
        .rsplit('：')
        .next()
        .unwrap()
        .trim()
        .to_string();

    let (st, _): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/auth/password/reset",
        None,
        Some(json!({
            "email": "bob@company.com",
            "code": reset_code,
            "new_password": "brandnewpassword"
        })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "bob", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    let (st, _): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "bob", "password": "brandnewpassword"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
}

/// Baseline settings payload (what the admin page sends); tests patch individual fields.
fn admin_settings_payload() -> serde_json::Value {
    json!({
        "registration_mode": "open",
        "password_login_enabled": true,
        "email_verification_required": false,
        "email_allowed_domains": [],
        "email_blocked_domains": [],
        "local_max_file_bytes": null,
        "default_user_local_quota_bytes": null,
        "google": { "enabled": false, "client_id": "", "client_secret": null, "redirect_uri": "" },
        "smtp": {
            "enabled": false, "host": "", "port": 587, "security": "start_tls",
            "username": "", "password": null, "from_address": "", "from_name": "DropDrawer"
        }
    })
}

fn create_test_admin(db: &Database) {
    use dropdrawer_server::{auth::hash_password, db::AdminRole};
    db.create_admin_account(
        "test-super-id",
        "test.super@gmail.com",
        &hash_password("test-super-password").unwrap(),
        AdminRole::Super,
    ).unwrap();
}

fn test_admin_credentials() -> serde_json::Value {
    json!({"username": "test.super@gmail.com", "password": "test-super-password"})
}

fn admin_test_server() -> (Router, Arc<AppState>, TempDir) {
    use dropdrawer_server::settings::RuntimeSettings;
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("admin-policy.db")).unwrap();
    create_test_admin(&db);
    let state = AppState::with_full_config(
        db,
        "test-jwt-secret".to_string(),
        tmp.path().join("blobs"),
        RuntimeSettings::default(),
        true,
    );
    (build_router(state.clone()), state, tmp)
}

async fn admin_login(app: &Router) -> String {
    let (st, body): (StatusCode, serde_json::Value) = send_json(
        app,
        "POST",
        "/api/admin/login",
        None,
        Some(test_admin_credentials()),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    body["token"].as_str().unwrap().to_string()
}

#[tokio::test]
async fn admin_google_flow_is_browser_bound_and_separate_from_client_login() {
    let (app, state, _tmp) = admin_test_server();
    let mut config = state.runtime_settings();
    config.google.admin_enabled = true;
    config.google.client_id = "test-client".into();
    config.google.client_secret = "test-secret".into();
    config.google.redirect_uri = "https://drop.example.test/api/auth/google/callback".into();
    state.apply_and_persist_settings(config).unwrap();

    let browser_request = Request::post("/api/admin/google/start")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from("{}")).unwrap();
    let response = app.clone().oneshot(browser_request).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let cookie = response.headers()[header::SET_COOKIE].to_str().unwrap();
    assert!(cookie.starts_with("__Host-dd_admin_google_flow=") && cookie.contains("Path=/;"));
    assert!(cookie.contains("SameSite=Lax") && cookie.contains("HttpOnly") && cookie.contains("Secure"));
    let cookie = cookie.split(';').next().unwrap().to_owned();
    let bytes = axum::body::to_bytes(response.into_body(), 8192).await.unwrap();
    let response: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let url = url::Url::parse(response["authorization_url"].as_str().unwrap()).unwrap();
    assert_eq!(url.host_str(), Some("accounts.google.com"));
    let params: HashMap<_, _> = url.query_pairs().collect();
    assert_eq!(params["code_challenge_method"], "S256");
    assert_eq!(params["redirect_uri"], "https://drop.example.test/api/auth/google/callback");
    let flow_id = &params["state"];
    let callback = format!("/api/auth/google/callback?state={flow_id}&error=access_denied");

    let response = app.clone().oneshot(Request::get(&callback).body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.headers()[header::LOCATION], "/admin?google=failed");
    assert!(!response.headers().contains_key(header::SET_COOKIE));
    let response = app.clone().oneshot(Request::get(&callback).header(header::COOKIE, cookie)
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::SEE_OTHER);
    assert!(!response.headers().contains_key(header::SET_COOKIE));

    let (status, _) = send_raw(&app, "POST", "/api/auth/google/start", None, None).await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    let (status, _) = send_raw(&app, "POST", "/api/admin/login", None, Some(test_admin_credentials())).await;
    assert_eq!(status, StatusCode::OK);
}

#[tokio::test]
async fn enabled_turnstile_requires_a_challenge_for_all_admin_login_options() {
    let (app, state, _tmp) = admin_test_server();
    let mut config = state.runtime_settings();
    config.google.admin_enabled = true;
    config.google.client_id = "test-client".into();
    config.google.client_secret = "test-secret".into();
    config.google.redirect_uri = "https://drop.example.test/api/auth/google/callback".into();
    config.admin_turnstile = dropdrawer_server::settings::AdminTurnstileSettings {
        enabled: true,
        hostname: "drop.example.test".into(),
        site_key: "public-test-key".into(),
        secret_key: "private-test-key".into(),
    };
    state.apply_and_persist_settings(config).unwrap();

    let (status, config): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/auth/config", None, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(config, json!({"google_enabled": true, "turnstile_site_key": "public-test-key"}));
    for (uri, payload) in [("/api/admin/login", test_admin_credentials()), ("/api/admin/google/start", json!({}))] {
        let (status, body) = send_raw(&app, "POST", uri, None, Some(payload)).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert!(String::from_utf8_lossy(&body).contains("人机验证"));
    }
    let request = Request::post("/api/admin/passkeys/start")
        .header(header::HOST, "drop.example.test")
        .header(header::ORIGIN, "https://drop.example.test")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from("{}")).unwrap();
    let blocked = app.clone().oneshot(request).await.unwrap();
    assert_eq!(blocked.status(), StatusCode::BAD_REQUEST);
    let body = axum::body::to_bytes(blocked.into_body(), 4096).await.unwrap();
    assert!(String::from_utf8_lossy(&body).contains("人机验证"));
    let response = app.oneshot(Request::get("/admin").body(Body::empty()).unwrap()).await.unwrap();
    let csp = response.headers()[header::CONTENT_SECURITY_POLICY].to_str().unwrap();
    assert!(csp.contains("frame-src https://challenges.cloudflare.com"));
    assert!(csp.contains("script-src 'self' https://challenges.cloudflare.com"));
}

async fn put_settings(app: &Router, admin: &str, patch: serde_json::Value) -> StatusCode {
    let mut payload = admin_settings_payload();
    for (k, v) in patch.as_object().unwrap() {
        payload[k] = v.clone();
    }
    send_raw(app, "PUT", "/api/admin/settings", Some(admin), Some(payload))
        .await
        .0
}

async fn register_user(app: &Router, name: &str) -> AuthResponse {
    let (st, auth): (StatusCode, AuthResponse) = send_json(
        app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": name, "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    auth
}

async fn create_text_item(app: &Router, token: &str, device: &str) -> (StatusCode, Vec<u8>) {
    send_raw(
        app,
        "POST",
        "/api/drawer/items",
        Some(token),
        Some(json!({
            "device_id": device, "kind": "text", "name": "note", "size": 5,
            "text_content": "hello", "transfer_mode": "p2p_only"
        })),
    )
    .await
}

#[tokio::test]
async fn test_admin_feature_switches_and_per_user_policies_are_enforced() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;

    // Usernames containing markup characters are refused.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "x');alert(1)//", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    let alice = register_user(&app, "alice").await;
    let bob = register_user(&app, "bob").await;
    for (tok, dev) in [(&alice.token, "a1"), (&bob.token, "b1")] {
        let (st, _) = send_raw(
            &app,
            "POST",
            "/api/devices",
            Some(tok),
            Some(json!({"device_id": dev, "name": "Mac", "platform": "macos"})),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
    }
    let (st, body) = create_text_item(&app, &alice.token, "a1").await;
    assert_eq!(st, StatusCode::OK);
    let alice_item: DrawerItem = serde_json::from_slice(&body).unwrap();
    let (st, body) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", alice_item.id),
        Some(&alice.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let share: ShareLinkInfo = serde_json::from_slice(&body).unwrap();

    // Limits: one device and two items per user; shares capped at 24h.
    assert_eq!(
        put_settings(
            &app,
            &admin,
            json!({
                "limits": {"max_devices_per_user": 1, "max_items_per_user": 2, "max_item_ttl_hours": 48},
                "share_policy": {"require_passcode": false, "max_expires_hours": 24, "max_downloads_cap": null}
            }),
        )
        .await,
        StatusCode::OK
    );
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/devices",
        Some(&alice.token),
        Some(json!({"device_id": "a2", "name": "Phone", "platform": "ios"})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN, "second device exceeds the limit");
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/devices",
        Some(&alice.token),
        Some(json!({"device_id": "a1", "name": "Mac renamed", "platform": "macos"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "re-registering an existing device is allowed");

    let (st, body) = create_text_item(&app, &alice.token, "a1").await;
    assert_eq!(st, StatusCode::OK);
    let second: DrawerItem = serde_json::from_slice(&body).unwrap();
    let ttl = second.expires_at.unwrap() - second.created_at;
    assert!(ttl <= Duration::hours(48), "default 7 day TTL is capped by max_item_ttl_hours");
    let (st, _) = create_text_item(&app, &alice.token, "a1").await;
    assert_eq!(st, StatusCode::FORBIDDEN, "third item exceeds the limit");

    let (st, body) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", second.id),
        Some(&alice.token),
        Some(json!({"expires_hours": 1000})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let capped: ShareLinkInfo = serde_json::from_slice(&body).unwrap();
    assert!(capped.expires_at.unwrap() - capped.created_at <= Duration::hours(24));

    // A payload without the new sections (older admin page) keeps them unchanged.
    assert_eq!(put_settings(&app, &admin, json!({})).await, StatusCode::OK);
    let (_, saved): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    assert_eq!(saved["limits"]["max_items_per_user"], 2);

    // Global switches: sharing and cloud uploads off, public access paused.
    assert_eq!(
        put_settings(
            &app,
            &admin,
            json!({
                "features": {
                    "google_signup_enabled": true, "password_reset_enabled": true,
                    "cloud_upload_enabled": false, "share_create_enabled": false,
                    "share_access_enabled": false
                },
                "limits": {}
            }),
        )
        .await,
        StatusCode::OK
    );
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", alice_item.id),
        Some(&alice.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let (st, _) = send_raw(&app, "GET", &format!("/api/s/{}/meta", share.code), None, None).await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let (st, body) = create_text_item(&app, &bob.token, "b1").await;
    assert_eq!(st, StatusCode::OK);
    let bob_item: DrawerItem = serde_json::from_slice(&body).unwrap();
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", bob_item.id),
        Some(&bob.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN, "cloud uploads are switched off");

    // Switch everything back on; restrict only alice via her personal policy.
    assert_eq!(put_settings(&app, &admin, json!({"features": {}})).await, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", &format!("/api/s/{}/meta", share.code), None, None).await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(
        &app,
        "PUT",
        &format!("/api/admin/users/{}/policy", alice.user.id),
        Some(&admin),
        Some(json!({"share_blocked": true, "upload_blocked": true, "note": "abuse report"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", alice_item.id),
        Some(&alice.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN, "alice may no longer share");
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", bob_item.id),
        Some(&bob.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "bob is unaffected");
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/upload-plan", alice_item.id),
        Some(&alice.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    // Storage policy: disabled kinds and private endpoints are refused.
    assert_eq!(
        put_settings(
            &app,
            &admin,
            json!({"storage_policy": {"disabled_backend_kinds": ["web_dav"], "block_private_endpoints": true}}),
        )
        .await,
        StatusCode::OK
    );
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/storage",
        Some(&bob.token),
        Some(json!({"name": "NAS", "config": {"kind": "web_dav", "base_url": "https://dav.example.com", "username": "u", "password": "p"}})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let (_, cfg): (_, protocol::ClientConfig) =
        send_json(&app, "GET", "/api/client/config", Some(&bob.token), None).await;
    assert_eq!(
        cfg.features.disabled_storage_kinds,
        vec![protocol::StorageBackendKind::WebDav],
        "clients learn which storage kinds to hide"
    );
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/storage",
        Some(&bob.token),
        Some(json!({"name": "Minio", "config": {
            "kind": "s3", "endpoint": "http://127.0.0.1:9000", "region": "us-east-1",
            "bucket": "b", "access_key_id": "k", "secret_access_key": "s"
        }})),
    )
    .await;
    assert_eq!(st, StatusCode::FORBIDDEN, "loopback endpoint is blocked");

    // The user detail view exposes devices and policy; devices can be removed.
    let (st, detail): (StatusCode, serde_json::Value) = send_json(
        &app,
        "GET",
        &format!("/api/admin/users/{}", alice.user.id),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(detail["policy"]["share_blocked"], true);
    assert_eq!(detail["devices"].as_array().unwrap().len(), 1);
    assert!(detail["items"][0].get("text_content").is_none(), "content is not exposed");
    let (st, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/admin/users/{}/devices/a1", alice.user.id),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);

    let (_, audit): (_, Vec<serde_json::Value>) =
        send_json(&app, "GET", "/api/admin/audit", Some(&admin), None).await;
    let actions: Vec<&str> = audit.iter().filter_map(|e| e["action"].as_str()).collect();
    for expected in ["admin.login", "settings.update", "user.policy", "device.remove"] {
        assert!(actions.contains(&expected), "missing audit action {expected}: {actions:?}");
    }
}

#[tokio::test]
async fn test_admin_can_revoke_user_and_admin_sessions() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let carol = register_user(&app, "carol").await;
    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&carol.token), None).await;
    assert_eq!(st, StatusCode::OK);

    // Forced sign-out revokes every token issued so far.
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/admin/users/{}/sign-out", carol.user.id),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&carol.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // Logging in again yields a token for the new generation.
    let (st, relogin): (StatusCode, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "carol", "password": "password123"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&relogin.token), None).await;
    assert_eq!(st, StatusCode::OK);

    // An admin password reset also ends existing sessions.
    let (st, _) = send_raw(
        &app,
        "POST",
        &format!("/api/admin/users/{}/reset-password", carol.user.id),
        Some(&admin),
        Some(json!({"new_password": "another-password"})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/devices", Some(&relogin.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // Admin logout invalidates the admin token itself, not just the cookie.
    let (st, _) = send_raw(&app, "GET", "/api/admin/session", Some(&admin), None).await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "POST", "/api/admin/logout", Some(&admin), None).await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/admin/overview", Some(&admin), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // The console page and its assets carry a strict CSP.
    let resp = app
        .clone()
        .oneshot(Request::builder().uri("/admin").body(Body::empty()).unwrap())
        .await
        .unwrap();
    let csp = resp
        .headers()
        .get(header::CONTENT_SECURITY_POLICY)
        .unwrap()
        .to_str()
        .unwrap();
    assert!(csp.contains("script-src 'self'") && !csp.contains("unsafe-inline"));
    let (st, _) = send_raw(&app, "GET", "/admin/assets/admin.js", None, None).await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/admin/assets/../Cargo.toml", None, None).await;
    assert_ne!(st, StatusCode::OK);
}

#[tokio::test]
async fn relay_preference_is_account_scoped_and_can_be_cleared() {
    let (app, state, _tmp) = admin_test_server();
    let a = register_user(&app, "relay-a").await;
    let b = register_user(&app, "relay-b").await;
    state.set_p2p_relay_url("https://default.example").unwrap();
    let route = "/api/client/relay";
    let (status, _) = send_raw(&app, "PUT", route, None, Some(json!({"relay_url": ""}))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    for (input, expected) in [
        ("https://account.example", "https://account.example/"),
        ("", "https://default.example/"),
    ] {
        let (status, config): (_, protocol::ClientConfig) = send_json(&app, "PUT", route,
            Some(&a.token), Some(json!({"relay_url": input}))).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(config.p2p_relay_url.as_deref(), Some(expected));
        let (status, _) = send_raw(&app, "PUT", route, Some(&a.token),
            Some(json!({"relay_url": "http://invalid.example"}))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        let (_, synced): (_, protocol::ClientConfig) = send_json(&app, "GET", "/api/client/config",
            Some(&a.token), None).await;
        assert_eq!(synced.account_p2p_relay_url, config.account_p2p_relay_url);
        assert_eq!(synced.p2p_relay_url, config.p2p_relay_url);
        let (_, other): (_, protocol::ClientConfig) = send_json(&app, "GET", "/api/client/config",
            Some(&b.token), None).await;
        assert!(other.account_p2p_relay_url.is_none());
        assert_eq!(other.p2p_relay_url.as_deref(), Some("https://default.example/"));
    }
}

#[tokio::test]
async fn test_client_config_announcement_min_version_and_device_removal() {
    let (app, state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let dana = register_user(&app, "dana").await;

    // Defaults: everything enabled, no announcement, no minimum version.
    let (st, cfg): (StatusCode, protocol::ClientConfig) =
        send_json(&app, "GET", "/api/client/config", Some(&dana.token), None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(cfg.features.share_create_enabled && cfg.features.cloud_upload_enabled);
    assert!(cfg.announcement.is_none() && cfg.min_client_version.is_none());
    assert!(cfg.p2p_relay_url.is_none());

    assert!(state.set_p2p_relay_url("http://relay.example.com").is_err());
    state.set_p2p_relay_url("https://relay.example.com").unwrap();
    let (st, cfg): (StatusCode, protocol::ClientConfig) =
        send_json(&app, "GET", "/api/client/config", Some(&dana.token), None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(cfg.p2p_relay_url.as_deref(), Some("https://relay.example.com/"));

    assert_eq!(
        put_settings(
            &app,
            &admin,
            json!({
                "announcement": {"enabled": true, "level": "warning", "title": "维护通知", "message": "今晚 23:00 升级"},
                "client_policy": {"min_version": "v0.2.0"},
                "share_policy": {"require_passcode": true, "max_expires_hours": 72, "max_downloads_cap": null}
            }),
        )
        .await,
        StatusCode::OK
    );
    let (_, policy_resp) = send_raw(
        &app,
        "PUT",
        &format!("/api/admin/users/{}/policy", dana.user.id),
        Some(&admin),
        Some(json!({"upload_blocked": true})),
    )
    .await;
    let _ = policy_resp;
    let (_, cfg): (_, protocol::ClientConfig) =
        send_json(&app, "GET", "/api/client/config", Some(&dana.token), None).await;
    let ann = cfg.announcement.expect("announcement is published");
    assert_eq!((ann.level.as_str(), ann.title.as_str()), ("warning", "维护通知"));
    assert_eq!(cfg.min_client_version.as_deref(), Some("0.2.0"));
    assert!(!cfg.features.cloud_upload_enabled, "per-user restriction is reflected");
    assert!(cfg.features.share_create_enabled && cfg.features.share_requires_passcode);
    assert_eq!(cfg.features.max_share_expires_hours, Some(72));
    assert!(cfg.features.disabled_storage_kinds.is_empty());

    // Re-saving identical announcement keeps its id; editing it changes the id.
    assert_eq!(put_settings(&app, &admin, json!({})).await, StatusCode::OK);
    let (_, same): (_, protocol::ClientConfig) =
        send_json(&app, "GET", "/api/client/config", Some(&dana.token), None).await;
    assert_eq!(same.announcement.unwrap().id, ann.id);

    // Minimum version: old and unversioned clients get 426, current ones register.
    let register = |version: Option<&str>| {
        let mut body = json!({"device_id": "dana-mac", "name": "Mac", "platform": "macos", "iroh_node_id": "node-dana"});
        if let Some(v) = version {
            body["app_version"] = json!(v);
        }
        body
    };
    let (st, _) = send_raw(&app, "POST", "/api/devices", Some(&dana.token), Some(register(None))).await;
    assert_eq!(st, StatusCode::UPGRADE_REQUIRED);
    let (st, _) = send_raw(&app, "POST", "/api/devices", Some(&dana.token), Some(register(Some("0.1.9")))).await;
    assert_eq!(st, StatusCode::UPGRADE_REQUIRED);
    let (st, dev): (StatusCode, DeviceInfo) =
        send_json(&app, "POST", "/api/devices", Some(&dana.token), Some(register(Some("0.2.0+7")))).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(dev.app_version.as_deref(), Some("0.2.0+7"));
    let (_, versions): (_, Vec<serde_json::Value>) =
        send_json(&app, "GET", "/api/admin/clients", Some(&admin), None).await;
    assert!(versions.iter().any(|v| v["version"] == "0.2.0+7" && v["platform"] == "macos"));

    // Removing the device bars the old session from re-registering it (by id or node).
    // (Removal times are compared at second precision, so step past the token's second.)
    tokio::time::sleep(std::time::Duration::from_millis(1100)).await;
    let (st, _) = send_raw(
        &app,
        "DELETE",
        &format!("/api/admin/users/{}/devices/dana-mac", dana.user.id),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    let (st, _) = send_raw(&app, "POST", "/api/devices", Some(&dana.token), Some(register(Some("0.2.0")))).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    // A running client polling its config learns about the removal too.
    let (st, _) = send_raw(&app, "GET", "/api/client/config?device_id=dana-mac", Some(&dana.token), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    let (st, _) = send_raw(&app, "GET", "/api/client/config", Some(&dana.token), None).await;
    assert_eq!(st, StatusCode::OK, "other devices of the account are unaffected");
    let mut by_node = register(Some("0.2.0"));
    by_node["device_id"] = json!(null);
    let (st, _) = send_raw(&app, "POST", "/api/devices", Some(&dana.token), Some(by_node)).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED, "same iroh node under a new id is also refused");

    // Signing in again (a session issued after the removal) may register it.
    let (_, relogin): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/login",
        None,
        Some(json!({"username": "dana", "password": "password123"})),
    )
    .await;
    let (st, _) = send_raw(&app, "POST", "/api/devices", Some(&relogin.token), Some(register(Some("0.2.0")))).await;
    assert_eq!(st, StatusCode::OK);
}

#[tokio::test]
async fn test_admin_accounts_roles_totp_and_backup() {
    use dropdrawer_server::admin::totp;

    let (app, state, _tmp) = admin_test_server();
    let owner = admin_login(&app).await;

    // Owner creates a super admin and a read-only admin.
    for (name, role) in [("ops-lead", "super"), ("auditor", "viewer"), ("operator", "admin")] {
        let (st, _) = send_raw(
            &app,
            "POST",
            "/api/admin/admins",
            Some(&owner),
            Some(json!({"username": name, "password": "correct horse battery", "role": role})),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
    }
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/admin/admins",
        Some(&owner),
        Some(json!({"username": "weak", "password": "short", "role": "admin"})),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST, "admin passwords need 10+ characters");

    let account_login = |name: &str, code: Option<String>| {
        let mut body = json!({"username": name, "password": "correct horse battery"});
        if let Some(c) = code {
            body["totp_code"] = json!(c);
        }
        body
    };
    let (st, body): (StatusCode, serde_json::Value) =
        send_json(&app, "POST", "/api/admin/login", None, Some(account_login("auditor", None))).await;
    assert_eq!(st, StatusCode::OK);
    let auditor = body["token"].as_str().unwrap().to_string();

    // Viewer: can read, cannot write, cannot manage admins.
    let (st, _) = send_raw(&app, "GET", "/api/admin/users", Some(&auditor), None).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(put_settings(&app, &auditor, json!({})).await, StatusCode::FORBIDDEN);
    let (st, _) = send_raw(&app, "GET", "/api/admin/admins", Some(&auditor), None).await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    let (st, _) = send_raw(&app, "GET", "/api/admin/maintenance/backup", Some(&auditor), None).await;
    assert_eq!(st, StatusCode::FORBIDDEN);

    let (_, operator): (_, serde_json::Value) =
        send_json(&app, "POST", "/api/admin/login", None, Some(account_login("operator", None))).await;
    let operator = operator["token"].as_str().unwrap();
    let mut smtp = admin_settings_payload()["smtp"].clone();
    smtp["host"] = json!("mail.example.invalid");
    assert_eq!(put_settings(&app, operator, json!({"smtp": &smtp})).await, StatusCode::FORBIDDEN);
    let (status, _) = send_raw(&app, "POST", "/api/admin/smtp/test", Some(operator),
        Some(json!({"smtp": smtp, "to": "recipient@example.invalid"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    // Super admin enrolls TOTP; afterwards logins need a fresh code.
    let (_, body): (_, serde_json::Value) =
        send_json(&app, "POST", "/api/admin/login", None, Some(account_login("ops-lead", None))).await;
    let lead = body["token"].as_str().unwrap().to_string();
    let (st, setup): (StatusCode, serde_json::Value) =
        send_json(&app, "POST", "/api/admin/me/totp/setup", Some(&lead), None).await;
    assert_eq!(st, StatusCode::OK);
    let secret = setup["secret"].as_str().unwrap().to_string();
    assert!(setup["qr_data_uri"].as_str().unwrap().starts_with("data:image/svg+xml"));
    let now = Utc::now().timestamp();
    let enroll_code = totp::code_at(&secret, totp::current_step(now) - 1).unwrap();
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/admin/me/totp/enable",
        Some(&lead),
        Some(json!({"code": enroll_code})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);

    let (st, body) =
        send_raw(&app, "POST", "/api/admin/login", None, Some(account_login("ops-lead", None))).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    assert_eq!(String::from_utf8_lossy(&body), "TOTP_REQUIRED");
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(account_login("ops-lead", Some("000000".into()))),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    // A code from a step already consumed cannot be replayed.
    let (st, _) = send_raw(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(account_login("ops-lead", Some(enroll_code.clone()))),
    )
    .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED, "TOTP codes are single use");
    let fresh = totp::code_at(&secret, totp::current_step(now)).unwrap();
    let (st, body): (StatusCode, serde_json::Value) = send_json(
        &app,
        "POST",
        "/api/admin/login",
        None,
        Some(account_login("ops-lead", Some(fresh))),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let lead2 = body["token"].as_str().unwrap().to_string();

    // Super admin can download a backup that is a valid SQLite database.
    let (st, bytes) = send_raw(&app, "GET", "/api/admin/maintenance/backup", Some(&lead2), None).await;
    assert_eq!(st, StatusCode::OK);
    assert!(bytes.starts_with(b"SQLite format 3\0"));

    // Disabling an account ends its sessions immediately.
    let accounts = state.db.list_admin_accounts().unwrap();
    let auditor_id = &accounts.iter().find(|a| a.username == "auditor").unwrap().id;
    let (st, _) = send_raw(
        &app,
        "PUT",
        &format!("/api/admin/admins/{auditor_id}"),
        Some(&lead2),
        Some(json!({"role": "viewer", "disabled": true})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/admin/users", Some(&auditor), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // Account logout only ends sessions for that administrator.
    let (st, _) = send_raw(&app, "POST", "/api/admin/logout", Some(&lead2), None).await;
    assert_eq!(st, StatusCode::OK);
    let (st, _) = send_raw(&app, "GET", "/api/admin/session", Some(&lead2), None).await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);
    let (st, _) = send_raw(&app, "GET", "/api/admin/session", Some(&owner), None).await;
    assert_eq!(st, StatusCode::OK);

    let (_, audit): (_, Vec<serde_json::Value>) =
        send_json(&app, "GET", "/api/admin/audit", Some(&owner), None).await;
    assert!(audit.iter().any(|e| e["actor"] == "ops-lead" && e["action"] == "maintenance.backup"));
    assert!(audit.iter().any(|e| e["action"] == "admin.login_failed" && e["target"] == "ops-lead"));
}

#[tokio::test]
async fn error_messages_follow_accept_language() {
    let (app, _state, _tmp) = spawn_test_server().await;
    let login = |lang: Option<&'static str>| {
        let app = app.clone();
        async move {
            let mut builder = Request::builder()
                .method("POST")
                .uri("/api/auth/login")
                .header(header::CONTENT_TYPE, "application/json");
            if let Some(lang) = lang {
                builder = builder.header(header::ACCEPT_LANGUAGE, lang);
            }
            let body = serde_json::json!({ "username": "nobody", "password": "wrong-password" });
            let resp = app
                .oneshot(builder.body(Body::from(serde_json::to_vec(&body).unwrap())).unwrap())
                .await
                .unwrap();
            let status = resp.status();
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
            (status, String::from_utf8(bytes.to_vec()).unwrap())
        }
    };
    // Older clients send no header and keep the Chinese messages they always showed.
    assert_eq!(login(None).await, (StatusCode::UNAUTHORIZED, "用户名或密码错误".to_string()));
    assert_eq!(
        login(Some("en-US,en;q=0.9")).await,
        (StatusCode::UNAUTHORIZED, "Incorrect username or password".to_string())
    );
    assert_eq!(login(Some("zh-CN")).await.1, "用户名或密码错误");
    // Unsupported languages fall back to English.
    assert_eq!(login(Some("fr-FR")).await.1, "Incorrect username or password");

    let page = |lang: &'static str| {
        let app = app.clone();
        async move {
            let req = Request::builder()
                .uri("/api/oauth/google/callback?error=access_denied")
                .header(header::ACCEPT_LANGUAGE, lang)
                .body(Body::empty())
                .unwrap();
            let resp = app.oneshot(req).await.unwrap();
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
            String::from_utf8(bytes.to_vec()).unwrap()
        }
    };
    let en = page("en").await;
    assert!(en.contains(r#"<html lang="en">"#) && en.contains("Authorization was canceled or failed"));
    let zh = page("zh-CN").await;
    assert!(zh.contains(r#"<html lang="zh-CN">"#) && zh.contains("授权已取消或失败"));
}

#[test]
fn stored_credentials_are_encrypted_at_rest() {
    use dropdrawer_server::{db::AdminRole, secret_box};
    use protocol::StorageBackendConfig;

    let tmp = TempDir::new().unwrap();
    let path = tmp.path().join("secrets.db");
    let key_path = tmp.path().join(secret_box::KEY_FILE_NAME);
    let legacy_config = serde_json::to_string(&StorageBackendConfig::WebDav {
        base_url: "https://dav.example.test/files".into(),
        username: "alice".into(),
        password: "legacy-webdav-pass".into(),
    })
    .unwrap();

    // A database written before encryption at rest existed: plaintext rows, no key file.
    {
        let db = Database::open(&path).unwrap();
        db.create_user("u1", "alice", "hash").unwrap();
        db.create_user("u2", "bob", "hash").unwrap();
        db.create_admin_account("a1", "root", "hash", AdminRole::Super).unwrap();
    }
    std::fs::remove_file(&key_path).unwrap();
    {
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute(
            "INSERT INTO storage_backends (id, user_id, name, config_json, is_default, created_at)
             VALUES ('legacy', 'u1', 'Old', ?1, 1, '2026-01-01T00:00:00Z')",
            [&legacy_config],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO system_settings (key, value_json, updated_at)
             VALUES ('runtime', '{\"smtp\":{\"password\":\"legacy-smtp-pass\"}}', 'x')",
            [],
        )
        .unwrap();
        conn.execute("UPDATE admin_accounts SET totp_secret = 'JBSWY3DPEHPK3PXP' WHERE id = 'a1'", [])
            .unwrap();
    }

    let raw = |sql: &str| -> String {
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.query_row(sql, [], |row| row.get(0)).unwrap()
    };

    {
        // Opening generates a key and seals every plaintext credential.
        let db = Database::open(&path).unwrap();
        assert!(key_path.exists());
        for sql in [
            "SELECT config_json FROM storage_backends WHERE id = 'legacy'",
            "SELECT value_json FROM system_settings WHERE key = 'runtime'",
            "SELECT totp_secret FROM admin_accounts WHERE id = 'a1'",
        ] {
            assert!(raw(sql).starts_with("enc:v1:"), "{sql} was not sealed");
        }
        // ...and everything still reads back as before.
        let backend = db.get_storage_backend("legacy", "u1").unwrap().unwrap();
        assert!(matches!(&backend.config, StorageBackendConfig::WebDav { password, .. } if password == "legacy-webdav-pass"));
        assert_eq!(
            db.get_setting("runtime").unwrap().as_deref(),
            Some("{\"smtp\":{\"password\":\"legacy-smtp-pass\"}}")
        );
        assert_eq!(
            db.get_admin_account("a1").unwrap().unwrap().totp_secret.as_deref(),
            Some("JBSWY3DPEHPK3PXP")
        );
        let kinds = db.backend_kind_counts().unwrap();
        assert_eq!(kinds.len(), 1, "the kind column is backfilled from the old plaintext");
        assert_eq!(kinds[0].count, 1);

        // New rows are sealed when written; patches merge into the decrypted config.
        db.create_storage_backend(
            "s3",
            "u1",
            "Bucket",
            &StorageBackendConfig::S3 {
                endpoint: "https://s3.example.test".into(),
                region: "auto".into(),
                bucket: "drops".into(),
                access_key_id: "AKIDEXAMPLE".into(),
                secret_access_key: "new-s3-secret".into(),
                prefix: String::new(),
                force_path_style: true,
            },
            false,
        )
        .unwrap();
        assert!(raw("SELECT config_json FROM storage_backends WHERE id = 's3'").starts_with("enc:v1:"));
        let mut patch = serde_json::Map::new();
        patch.insert("password".into(), json!("rotated-webdav-pass"));
        assert!(db.update_storage_backend("legacy", "u1", "Renamed", &patch).unwrap());
        assert!(!db.update_storage_backend("legacy", "u2", "Hijack", &patch).unwrap());
        let backend = db.get_storage_backend("legacy", "u1").unwrap().unwrap();
        assert_eq!(backend.name, "Renamed");
        assert!(matches!(&backend.config, StorageBackendConfig::WebDav { username, password, .. }
            if username == "alice" && password == "rotated-webdav-pass"));
        db.set_setting("runtime", "{\"smtp\":{\"password\":\"new-smtp-pass\"}}").unwrap();
        assert!(raw("SELECT value_json FROM system_settings WHERE key = 'runtime'").starts_with("enc:v1:"));
        db.set_admin_totp_pending("a1", "NEWTOTPSECRETXYZ").unwrap();
        assert_eq!(
            db.get_admin_account("a1").unwrap().unwrap().totp_secret.as_deref(),
            Some("NEWTOTPSECRETXYZ")
        );

        let downgrade = tmp.path().join("downgrade.db");
        db.export_legacy_database(&downgrade).unwrap();
        assert!(db.export_legacy_database(&downgrade).is_err());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&downgrade).unwrap().permissions().mode() & 0o777, 0o600);
        }
        let legacy = rusqlite::Connection::open(&downgrade).unwrap();
        let config: String = legacy.query_row(
            "SELECT config_json FROM storage_backends WHERE id = 'legacy'",
            [], |row| row.get(0),
        ).unwrap();
        assert!(matches!(
            serde_json::from_str::<StorageBackendConfig>(&config).unwrap(),
            StorageBackendConfig::WebDav { password, .. } if password == "rotated-webdav-pass"
        ));
        let settings: String = legacy.query_row(
            "SELECT value_json FROM system_settings WHERE key = 'runtime'",
            [], |row| row.get(0),
        ).unwrap();
        assert_eq!(serde_json::from_str::<serde_json::Value>(&settings).unwrap()["smtp"]["password"], "new-smtp-pass");
        let totp: String = legacy.query_row(
            "SELECT totp_secret FROM admin_accounts WHERE id = 'a1'",
            [], |row| row.get(0),
        ).unwrap();
        assert_eq!(totp, "NEWTOTPSECRETXYZ");
        assert!(raw("SELECT config_json FROM storage_backends WHERE id = 'legacy'").starts_with("enc:v1:"));
    }

    // No credential is left readable anywhere in the database file.
    let bytes = std::fs::read(&path).unwrap();
    let haystack = String::from_utf8_lossy(&bytes);
    for secret in [
        "legacy-webdav-pass",
        "rotated-webdav-pass",
        "new-s3-secret",
        "legacy-smtp-pass",
        "new-smtp-pass",
        "JBSWY3DPEHPK3PXP",
        "NEWTOTPSECRETXYZ",
    ] {
        assert!(!haystack.contains(secret), "{secret} is stored in plaintext");
    }

    // A ciphertext moved into another user's row does not decrypt there.
    let db = Database::open(&path).unwrap();
    {
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute(
            "INSERT INTO storage_backends (id, user_id, name, config_json, kind, is_default, created_at)
             SELECT 'stolen', 'u2', name, config_json, kind, 1, created_at FROM storage_backends WHERE id = 'legacy'",
            [],
        )
        .unwrap();
    }
    assert!(db.list_storage_backends("u2").is_err());
    assert!(Database::open(&path).is_err());
    drop(db);
    rusqlite::Connection::open(&path).unwrap()
        .execute("DELETE FROM storage_backends WHERE id = 'stolen'", []).unwrap();

    // The same key from DROPDRAWER_SECRET_KEY works; a different key or a lost key file is refused.
    let key = secret_box::parse_key(&std::fs::read_to_string(&key_path).unwrap()).unwrap();
    assert!(Database::open_with_secret_key(&path, Some(key)).is_ok());
    let wrong = Database::open_with_secret_key(&path, Some([9u8; 32])).err().unwrap();
    assert!(wrong.to_string().contains("does not match"), "{wrong}");
    std::fs::remove_file(&key_path).unwrap();
    let missing = Database::open(&path).err().unwrap();
    assert!(missing.to_string().contains("secret_key"), "{missing}");
    assert!(!key_path.exists(), "a lost key must not be silently replaced");
}

#[derive(Clone, Default)]
struct PushMock {
    requests: Arc<Mutex<Vec<(String, HashMap<String, String>, serde_json::Value)>>>,
}

async fn spawn_push_mock() -> (String, PushMock) {
    use axum::{extract::State as MockState, http::HeaderMap, routing::post};
    async fn record(
        MockState(mock): MockState<PushMock>,
        uri: axum::http::Uri,
        headers: HeaderMap,
        body: axum::body::Bytes,
    ) -> axum::response::Response {
        use axum::response::IntoResponse;
        let path = uri.path().to_string();
        let headers = headers
            .iter()
            .map(|(k, v)| (k.as_str().to_string(), v.to_str().unwrap_or_default().to_string()))
            .collect();
        let body = serde_json::from_slice(&body)
            .unwrap_or_else(|_| json!(String::from_utf8_lossy(&body).to_string()));
        mock.requests.lock().unwrap().push((path.clone(), headers, body));
        if path == "/token" {
            return Json(json!({"access_token": "fcm-access-token", "expires_in": 3600})).into_response();
        }
        if path.ends_with("/expired-apns-token") {
            return (StatusCode::GONE, Json(json!({"reason": "Unregistered"}))).into_response();
        }
        Json(json!({"name": "projects/p/messages/1"})).into_response()
    }
    let mock = PushMock::default();
    let router = Router::new()
        .route("/token", post(record))
        .route("/3/device/{token}", post(record))
        .route("/v1/projects/{project}/messages:send", post(record))
        .with_state(mock.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    (format!("http://{addr}"), mock)
}

#[tokio::test]
async fn pushes_reach_background_and_offline_devices() {
    use dropdrawer_server::push::{ApnsConfig, FcmConfig, PushService};
    use futures_util::SinkExt;
    use std::time::Duration;
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let (base, mock) = spawn_push_mock().await;
    let mut apns = ApnsConfig::new(
        include_str!("fixtures/push_test_apns.p8"),
        "KEYID12345",
        "TEAMID1234",
        "com.dropdrawer.ios",
    )
    .unwrap();
    apns.base_url = Some(base.clone());
    let service_account = json!({
        "project_id": "dropdrawer-test",
        "client_email": "push@dropdrawer-test.iam.gserviceaccount.com",
        "private_key": include_str!("fixtures/push_test_fcm.pem"),
        "token_uri": format!("{base}/token"),
    });
    let mut fcm = FcmConfig::new(&service_account.to_string(), "1:123:android:abc", "test-api-key", "123").unwrap();
    fcm.api_base_url = Some(base.clone());

    let (app, state, _tmp) = spawn_test_server().await;
    let (_, auth): (_, AuthResponse) = send_json(
        &app,
        "POST",
        "/api/auth/register",
        None,
        Some(json!({"username": "pusher", "password": "test-password"})),
    )
    .await;
    let token = Some(auth.token.as_str());
    let mut devices = HashMap::new();
    for (id, platform) in [("mac", "macos"), ("iphone", "ios"), ("pixel", "android"), ("ipad", "ios")] {
        let (status, device): (_, DeviceInfo) = send_json(
            &app,
            "POST",
            "/api/devices",
            token,
            Some(json!({"device_id": id, "name": format!("My {id}"), "platform": platform})),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        devices.insert(id, device.id);
    }
    let register = |device: &str, provider: &str, push_token: &str| {
        let uri = format!("/api/devices/{}/push-token", devices[device]);
        let body = json!({"provider": provider, "token": push_token});
        let app = app.clone();
        async move { send_raw(&app, "PUT", &uri, token, Some(body)).await.0 }
    };

    // Without a configured service the server refuses tokens instead of dropping them.
    assert_eq!(register("iphone", "apns", "aabbcc").await, StatusCode::CONFLICT);
    state.set_push_service(PushService::new(Some(apns), Some(fcm)).unwrap());
    let (_, config): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/client/config", token, None).await;
    assert_eq!(config["push"]["apns"], true);
    assert_eq!(config["push"]["fcm"]["project_id"], "dropdrawer-test");
    assert_eq!(config["push"]["fcm"]["sender_id"], "123");

    assert_eq!(register("iphone", "apns", "aabbcc").await, StatusCode::NO_CONTENT);
    assert_eq!(register("pixel", "fcm", "fcm-token-1").await, StatusCode::NO_CONTENT);
    assert_eq!(register("ipad", "apns", "expired-apns-token").await, StatusCode::NO_CONTENT);
    assert_eq!(register("mac", "apns", "bad token!").await, StatusCode::BAD_REQUEST);
    let (status, _) = send_raw(
        &app,
        "PUT",
        "/api/devices/someone-elses/push-token",
        token,
        Some(json!({"provider": "fcm", "token": "fcm-token-2"})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // A foreground Pixel gets the WebSocket event and no push.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let router = app.clone();
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let (mut pixel, _) = connect_async(format!(
        "ws://{addr}/ws?token={}&device_id={}", auth.token, devices["pixel"],
    )).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), pixel.next()).await.unwrap().unwrap().unwrap();

    let (status, _item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        token,
        Some(json!({
            "device_id": devices["mac"],
            "kind": "file",
            "name": "report.pdf",
            "size": 10,
            "transfer_mode": "p2p_only",
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    tokio::time::timeout(Duration::from_secs(5), async {
        while mock.requests.lock().unwrap().len() < 2 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    {
        let requests = mock.requests.lock().unwrap();
        let paths: Vec<_> = requests.iter().map(|(p, _, _)| p.as_str()).collect();
        assert!(paths.contains(&"/3/device/aabbcc"), "{paths:?}");
        assert!(paths.contains(&"/3/device/expired-apns-token"), "{paths:?}");
        assert!(!paths.iter().any(|p| p.contains("messages:send")), "connected devices get no push");
        let (_, headers, body) = requests.iter().find(|(p, _, _)| p == "/3/device/aabbcc").unwrap();
        assert_eq!(headers["apns-topic"], "com.dropdrawer.ios");
        assert_eq!(headers["apns-push-type"], "alert");
        assert!(headers["authorization"].starts_with("bearer ") || headers["authorization"].starts_with("Bearer "));
        assert_eq!(body["aps"]["alert"]["title"], "来自 My mac");
        assert_eq!(body["aps"]["alert"]["body"], "report.pdf");
    }
    // The token APNs reported as gone is removed; the others stay.
    let remaining: Vec<_> = state
        .db
        .list_push_tokens(&auth.user.id)
        .unwrap()
        .into_iter()
        .map(|t| t.token)
        .collect();
    assert!(remaining.contains(&"aabbcc".to_string()));
    assert!(!remaining.contains(&"expired-apns-token".to_string()));

    // Moving to the background keeps the socket available for transfers.
    pixel.send(Message::text(r#"{"type":"push_visibility","payload":{"foreground":false}}"#)).await.unwrap();
    pixel.send(Message::text(r#"{"type":"ping"}"#)).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        while let Some(Ok(Message::Text(text))) = pixel.next().await {
            if serde_json::from_str::<serde_json::Value>(&text).unwrap()["type"] == "pong" {
                return;
            }
        }
        panic!("Pixel disconnected");
    }).await.unwrap();
    assert!(state.is_device_online(&auth.user.id, &devices["pixel"]));
    mock.requests.lock().unwrap().clear();
    let uri = format!("/api/devices/{}/push-token", devices["pixel"]);
    let request = Request::builder()
        .method("PUT")
        .uri(&uri)
        .header(header::AUTHORIZATION, format!("Bearer {}", auth.token))
        .header(header::ACCEPT_LANGUAGE, "en-US")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(json!({"provider": "fcm", "token": "fcm-token-1"}).to_string()))
        .unwrap();
    assert_eq!(app.clone().oneshot(request).await.unwrap().status(), StatusCode::NO_CONTENT);
    let (status, _item): (_, DrawerItem) = send_json(
        &app,
        "POST",
        "/api/drawer/items",
        token,
        Some(json!({
            "device_id": devices["iphone"],
            "kind": "text",
            "name": "secret note",
            "size": 11,
            "text_content": "secret note",
            "transfer_mode": "p2p_only",
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    tokio::time::timeout(Duration::from_secs(5), async {
        while !mock
            .requests
            .lock()
            .unwrap()
            .iter()
            .any(|(p, _, _)| p.contains("messages:send"))
        {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    {
        let requests = mock.requests.lock().unwrap();
        let (_, headers, body) = requests.iter().find(|(p, _, _)| p.contains("messages:send")).unwrap();
        assert_eq!(headers["authorization"], "Bearer fcm-access-token");
        let message = &body["message"];
        assert_eq!(message["token"], "fcm-token-1");
        assert_eq!(message["notification"]["title"], "From My iphone");
        assert_eq!(message["notification"]["body"], "A text snippet");
        assert_eq!(message["android"]["notification"]["channel_id"], "drawer_items");
        assert!(!body.to_string().contains("secret note"), "text content never leaves the server");
        assert!(requests.iter().any(|(p, _, _)| p == "/token"), "the service account token is exchanged");
        // The sending iPhone is not notified about its own item.
        assert!(!requests.iter().any(|(p, _, _)| p == "/3/device/aabbcc"));
    }

    // Signing out everywhere else (password change) drops the other devices' tokens.
    let (status, _) = send_raw(
        &app,
        "POST",
        "/api/auth/me/password",
        token,
        Some(json!({
            "current_password": "test-password",
            "new_password": "another-password",
            "device_id": devices["mac"],
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(state.db.list_push_tokens(&auth.user.id).unwrap().is_empty());
    server.abort();
    let _ = server.await;
}

#[tokio::test]
async fn website_statistics_count_only_supported_events_and_persist() {
    let (app, _, tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let (status, _) = send_raw(&app, "GET", "/api/admin/github-downloads", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (_, before): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/overview", Some(&admin), None).await;
    assert_eq!(before["website_page_views"], 0);
    assert_eq!(before["website_download_clicks"], 0);
    for event in ["page_view", "page_view", "download_click"] {
        let (status, _) = send_raw(&app, "POST", "/api/website/event", None, Some(json!(event))).await;
        assert_eq!(status, StatusCode::NO_CONTENT);
    }
    let (status, _) = send_raw(&app, "POST", "/api/website/event", None, Some(json!("other"))).await;
    assert!(status.is_client_error());
    let cross_site = Request::post("/api/website/event")
        .header(header::CONTENT_TYPE, "application/json")
        .header("sec-fetch-site", "cross-site")
        .body(Body::from("\"download_click\"")).unwrap();
    assert_eq!(app.clone().oneshot(cross_site).await.unwrap().status(), StatusCode::FORBIDDEN);
    let (_, after): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/overview", Some(&admin), None).await;
    assert_eq!(after["website_page_views"], 2);
    assert_eq!(after["website_download_clicks"], 1);
    assert_eq!(after["total_share_downloads"], 0);
    drop(app);
    let db = Database::open(tmp.path().join("admin-policy.db")).unwrap();
    assert_eq!(db.admin_overview_stats().unwrap().website_page_views, 2);
}

#[tokio::test]
async fn drive_reconnect_is_owner_scoped_and_cancel_keeps_the_binding() {
    let (app, state, _tmp) = spawn_test_server().await;
    let alice = register_user(&app, "reconnect-alice").await;
    let bob = register_user(&app, "reconnect-bob").await;
    let config = StorageBackendConfig::GoogleDrive {
        client_id: "fixture-client".into(), client_secret: "fixture-private".into(),
        refresh_token: "fixture-old".into(), folder_id: "root".into(),
        api_base_url: None, token_url: None,
    };
    state.db.create_storage_backend("drive", &alice.user.id, "Original", &config, true).unwrap();
    let url = "/api/storage/drive/google/reauthorize";
    let body = json!({"redirect_uri":"https://example.invalid/api/oauth/google/callback"});
    assert_eq!(send_raw(&app, "POST", url, Some(&bob.token), Some(body.clone())).await.0, StatusCode::NOT_FOUND);
    assert_eq!(send_raw(&app, "POST", url, Some(&alice.token), Some(body.clone())).await.0, StatusCode::CONFLICT);
    state.db.create_drawer_item(&DrawerItemRow {
        id: "item".into(), user_id: alice.user.id.clone(), owner_device_id: "desktop".into(),
        kind: DrawerItemKind::File, name: "file".into(), size: 1, mime_type: None,
        blake3_hash: None, text_content: None, thumbnail_base64: None,
        transfer_mode: TransferMode::CloudCached, storage_backend_id: Some("drive".into()),
        storage_path: Some("object".into()), cloud_ready: true, expires_at: None, created_at: Utc::now(),
        target_device_ids: Vec::new(),
    }).unwrap();
    let (status, bytes) = send_raw(&app, "POST", url, Some(&alice.token), Some(body)).await;
    assert_eq!(status, StatusCode::OK);
    let response: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert!(!response.to_string().contains("fixture-private"));
    assert!(!response.to_string().contains("fixture-old"));
    let nonce = response["state"].as_str().unwrap();
    let callback = format!("/api/oauth/google/callback?error=access_denied&state={nonce}");
    assert_eq!(send_raw(&app, "GET", &callback, None, None).await.0, StatusCode::BAD_REQUEST);
    assert!(!state.pending_google_oauth.lock().await.contains_key(nonce));
    let stored = state.db.get_storage_backend("drive", &alice.user.id).unwrap().unwrap();
    assert_eq!(serde_json::to_value(stored.config).unwrap(), serde_json::to_value(config).unwrap());
}

#[tokio::test]
async fn admin_preview_settings_shape_the_share_page() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let share_page_config = |app: Router| async move {
        let response = app.oneshot(Request::get("/s/abcdefgh").body(Body::empty()).unwrap()).await.unwrap();
        let html = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
        let html = String::from_utf8(html.to_vec()).unwrap();
        let block = html.split(r#"<script type="application/json" id="preview-config">"#).nth(1).unwrap();
        serde_json::from_str::<serde_json::Value>(block.split("</script>").next().unwrap()).unwrap()
    };

    let defaults = share_page_config(app.clone()).await;
    assert_eq!(defaults["enabled"], true);
    assert_eq!(defaults["interactive_html"], false, "page scripts are opt-in");
    let (_, saved): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    assert_eq!(saved["preview"]["builtin"].as_array().unwrap().len(), 11);
    assert_eq!(saved["preview_defaults"][1]["category"], "pdf");

    // Extensions are cleaned up, and a disabled category disappears from the page.
    let mut preview = saved["preview"].clone();
    preview["builtin"][0]["enabled"] = json!(false);
    preview["builtin"][3]["extensions"] = json!([".CONF", "txt", "conf"]);
    preview["interactive_html"]["enabled"] = json!(true);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    assert_eq!(share_page_config(app.clone()).await["interactive_html"], false, "scripts need a preview origin");
    preview["interactive_html"]["preview_origin"] = json!("https://preview.example.net/");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    let config = share_page_config(app.clone()).await;
    let categories: Vec<&str> = config["formats"].as_array().unwrap().iter()
        .map(|f| f["category"].as_str().unwrap()).collect();
    assert!(!categories.contains(&"image"));
    let text = config["formats"].as_array().unwrap().iter().find(|f| f["category"] == "text").unwrap();
    assert_eq!(text["extensions"], json!(["conf", "txt"]));
    assert_eq!(config["interactive_html"], true);
    assert_eq!(config["preview_origin"], "https://preview.example.net");

    // Invalid settings are refused with a readable message and nothing changes.
    let mut bad = preview.clone();
    bad["builtin"][1]["extensions"] = json!(["pdf", "../x"]);
    let mut payload = admin_settings_payload();
    payload["preview"] = bad;
    let (status, body) = send_raw(&app, "PUT", "/api/admin/settings", Some(&admin), Some(payload)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("扩展名"));
    let mut clash = preview.clone();
    clash["builtin"][2]["extensions"] = json!(["pdf"]);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": clash })).await, StatusCode::BAD_REQUEST);

    // The master switch removes every preview action.
    preview["enabled"] = json!(false);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    let config = share_page_config(app.clone()).await;
    assert_eq!(
        config,
        json!({"enabled": false, "formats": [], "providers": [], "public_origin": "", "interactive_html": false, "preview_origin": ""})
    );

    let response = app.oneshot(Request::get("/admin/assets/admin-preview.js").body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
}

#[tokio::test]
async fn interactive_previews_run_only_on_the_separate_preview_origin() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let get = |app: Router, host: &'static str, method: &'static str, uri: &'static str| async move {
        app.oneshot(Request::builder().method(method).uri(uri).header(header::HOST, host)
            .body(Body::empty()).unwrap()).await.unwrap()
    };
    let (_, saved): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    let mut preview = saved["preview"].clone();
    preview["interactive_html"]["enabled"] = json!(true);

    // The console's own host, or the public address, can never be the preview origin.
    let mut payload = admin_settings_payload();
    preview["interactive_html"]["preview_origin"] = json!("http://drawer.example");
    payload["preview"] = preview.clone();
    let response = app.clone().oneshot(Request::put("/api/admin/settings")
        .header(header::HOST, "drawer.example")
        .header(header::AUTHORIZATION, format!("Bearer {admin}"))
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(serde_json::to_vec(&payload).unwrap())).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    let mut same = preview.clone();
    same["public_origin"] = json!("https://drop.example.com");
    same["interactive_html"]["preview_origin"] = json!("https://drop.example.com");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": same })).await, StatusCode::BAD_REQUEST);
    preview["interactive_html"]["preview_origin"] = json!("https://preview.example.net");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);

    // The share page may keep its link to the preview tab it opens.
    let page = get(app.clone(), "drawer.example", "GET", "/s/abcdefgh").await;
    assert_eq!(page.headers()["cross-origin-opener-policy"], "same-origin-allow-popups");

    let dedicated = dropdrawer_server::routes::preview_router(_state.clone());
    assert_eq!(get(dedicated.clone(), "preview.example.net", "GET", "/").await.status(), StatusCode::OK);
    assert_eq!(get(dedicated.clone(), "drawer.example", "GET", "/health").await.status(), StatusCode::NOT_FOUND);
    let module = get(dedicated, "preview.example.net", "GET", "/api/preview/three-0.160.0.js").await;
    assert_eq!(module.headers()[header::ACCESS_CONTROL_ALLOW_ORIGIN], "*");

    // On the preview origin only the preview page and Three.js exist.
    for host in ["preview.example.net", "PREVIEW.example.net:443"] {
        let shell = get(app.clone(), host, "GET", "/").await;
        assert_eq!(shell.status(), StatusCode::OK, "{host}");
        let headers = shell.headers().clone();
        let csp = headers["content-security-policy"].to_str().unwrap();
        for directive in ["webrtc 'block'", "connect-src 'none'", "frame-ancestors 'none'", "form-action 'none'", "worker-src 'none'"] {
            assert!(csp.contains(directive), "{directive}");
        }
        assert_eq!(headers["clear-site-data"], "\"storage\"");
        assert_eq!(headers["cache-control"], "no-store");
        assert!(headers.get("cross-origin-opener-policy").is_none());
        let body = axum::body::to_bytes(shell.into_body(), 1024 * 1024).await.unwrap();
        let body = String::from_utf8(body.to_vec()).unwrap();
        assert!(body.contains("dropdrawer-preview-content"));
        assert!(!body.contains("__"), "every placeholder is filled");
    }
    let module = get(app.clone(), "preview.example.net", "GET", "/api/preview/three-0.160.0.js").await;
    assert_eq!(module.status(), StatusCode::OK);
    for (method, uri) in [("GET", "/s/abcdefgh"), ("GET", "/api/auth/config"), ("GET", "/admin"),
        ("GET", "/health"), ("POST", "/"), ("GET", "/api/s/abcdefgh/meta"), ("GET", "/index.html")] {
        let response = get(app.clone(), "preview.example.net", method, uri).await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "{method} {uri}");
    }
    // The main origin never serves the preview page.
    let main = get(app.clone(), "drawer.example", "GET", "/").await;
    let body = axum::body::to_bytes(main.into_body(), 1024 * 1024).await.unwrap();
    assert!(!String::from_utf8_lossy(&body).contains("dropdrawer-preview-content"));

    // Embedded viewers require an explicit, matching share origin on both sides.
    preview["public_origin"] = json!("https://drawer.example");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    for (host, path, directive) in [
        ("drawer.example", "/s/abcdefgh", "frame-src https://preview.example.net"),
        ("preview.example.net", "/", "frame-ancestors https://drawer.example"),
    ] {
        let response = get(app.clone(), host, "GET", path).await;
        let policy = response.headers()["content-security-policy"].to_str().unwrap();
        assert!(policy.split("; ").any(|part| part == directive), "{policy}");
    }

    // Turning page scripts off closes the preview origin too.
    preview["interactive_html"]["enabled"] = json!(false);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    assert_eq!(get(app.clone(), "preview.example.net", "GET", "/").await.status(), StatusCode::NOT_FOUND);
    let page = get(app.clone(), "drawer.example", "GET", "/s/abcdefgh").await;
    assert_eq!(page.headers()["cross-origin-opener-policy"], "same-origin");
}

#[tokio::test]
async fn admin_preview_services_keep_secrets_and_shape_the_share_page_policy() {
    let (app, state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let (_, saved): (_, serde_json::Value) = send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    let mut preview = saved["preview"].clone();
    preview["providers"] = json!([{
        "kind": "onlyoffice", "name": "Docs", "url": "https://office.example/", "secret": "oo-secret",
        "extensions": ["DOCX"], "max_bytes": 1048576,
    }]);
    // Services download from this server, so they need its public address.
    let mut payload = admin_settings_payload();
    payload["preview"] = preview.clone();
    let (status, body) = send_raw(&app, "PUT", "/api/admin/settings", Some(&admin), Some(payload)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("公网地址"));
    preview["public_origin"] = json!("https://Drop.example/");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);

    // The console reads back a flag, never the secret.
    let (status, raw) = send_raw(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(!String::from_utf8_lossy(&raw).contains("oo-secret"));
    let saved: serde_json::Value = serde_json::from_slice(&raw).unwrap();
    let provider = &saved["preview"]["providers"][0];
    assert_eq!(provider["has_secret"], true);
    assert_eq!(provider["url"], "https://office.example");
    assert_eq!(provider["extensions"], json!(["docx"]));
    assert_eq!(saved["preview"]["public_origin"], "https://drop.example");

    // Saving again with the secret left blank keeps it.
    let mut again = saved["preview"].clone();
    again["providers"][0]["name"] = json!("Docs 2");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": again })).await, StatusCode::OK);
    let stored = state.runtime_settings().preview;
    assert_eq!((stored.providers[0].name.as_str(), stored.providers[0].secret.as_str()), ("Docs 2", "oo-secret"));

    // The share page allows the service's origin and never sees the secret.
    let response = app.clone().oneshot(Request::get("/s/abcdefgh").body(Body::empty()).unwrap()).await.unwrap();
    let csp = response.headers()["content-security-policy"].to_str().unwrap().to_owned();
    assert!(csp.contains("script-src 'self' 'unsafe-inline' https://office.example;"), "{csp}");
    assert!(csp.contains("frame-src https://office.example;"), "{csp}");
    assert!(csp.contains("form-action 'none'"), "{csp}");
    let html = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let html = String::from_utf8_lossy(&html);
    assert!(!html.contains("oo-secret"));
    assert!(html.contains(r#""public_origin":"https://drop.example""#));

    // A template that could choose the host is refused.
    let mut bad = again.clone();
    bad["providers"] = json!([{ "kind": "url_template", "url": "https://{name}.example/?u={url}", "extensions": ["pdf"] }]);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": bad })).await, StatusCode::BAD_REQUEST);

    // Only super admins decide where shared files are sent.
    let (status, _) = send_raw(&app, "POST", "/api/admin/admins", Some(&admin),
        Some(json!({"username": "operator", "password": "correct horse battery", "role": "admin"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, login): (_, serde_json::Value) = send_json(&app, "POST", "/api/admin/login", None,
        Some(json!({"username": "operator", "password": "correct horse battery"}))).await;
    let operator = login["token"].as_str().unwrap().to_string();
    let mut renamed = again.clone();
    renamed["providers"][0]["name"] = json!("Elsewhere");
    assert_eq!(put_settings(&app, &operator, json!({ "preview": renamed })).await, StatusCode::FORBIDDEN);
    assert_eq!(put_settings(&app, &operator, json!({ "preview": again })).await, StatusCode::OK, "unchanged services");
    let (status, _) = send_raw(&app, "POST", "/api/admin/preview/test", Some(&operator),
        Some(json!({"kind": "url_template", "url": "https://v.example/?u={url}"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, result): (_, serde_json::Value) = send_json(&app, "POST", "/api/admin/preview/test", Some(&admin),
        Some(json!({"kind": "url_template", "url": "https://v.example/?u={url}"}))).await;
    assert_eq!((status, result["ok"].clone()), (StatusCode::OK, json!(true)));
}

#[tokio::test]
#[ignore = "requires Playwright Chromium (see ci.yml)"]
async fn admin_passkey_browser_smoke() {
    use dropdrawer_server::{admin::totp, auth::hash_password, db::AdminRole};
    let (app, state, _tmp) = admin_test_server();
    let id = uuid::Uuid::new_v4().to_string();
    state.db.create_admin_account(&id, "passkey-test", &hash_password("test-passkey-password").unwrap(), AdminRole::Viewer).unwrap();
    state.db.set_admin_totp_pending(&id, &totp::base32_encode(b"test-only-totp")).unwrap();
    state.db.set_admin_totp_enabled(&id, true).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://localhost:{}", listener.local_addr().unwrap().port());
    let server = tokio::spawn(async move {
        axum::serve(listener, app.into_make_service_with_connect_info::<std::net::SocketAddr>()).await.unwrap();
    });
    let status = tokio::process::Command::new("node")
        .arg("../../scripts/preview-assets/admin-passkey.mjs")
        .arg(origin).status().await.unwrap();
    server.abort();
    let _ = server.await;
    assert!(status.success());
}
