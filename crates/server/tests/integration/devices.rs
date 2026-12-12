//! Device registration, WebSockets, replicas, relay preference and push.

use super::*;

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
        include_str!("../fixtures/push_test_apns.p8"),
        "KEYID12345",
        "TEAMID1234",
        "com.dropdrawer.ios",
    )
    .unwrap();
    apns.base_url = Some(base.clone());
    let service_account = json!({
        "project_id": "dropdrawer-test",
        "client_email": "push@dropdrawer-test.iam.gserviceaccount.com",
        "private_key": include_str!("../fixtures/push_test_fcm.pem"),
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
