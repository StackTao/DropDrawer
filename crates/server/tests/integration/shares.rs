//! Public share links, browser shares and their limits.

use super::*;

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
            encryption: None,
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
            e2ee: None,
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
            encryption: None,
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
            e2ee: None,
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
            encryption: None,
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
async fn creating_share_extends_item_expiry_within_admin_cap() {
    let (app, state, _tmp) = spawn_test_server().await;
    let auth = register_user(&app, "sharettl").await;

    let make_note = |name: &str, ttl_hours: Option<u64>| {
        let app = app.clone();
        let token = auth.token.clone();
        let name = name.to_string();
        async move {
            let (st, item): (StatusCode, DrawerItem) = send_json(
                &app,
                "POST",
                "/api/drawer/items",
                Some(&token),
                Some(
                    serde_json::to_value(CreateDrawerItemRequest {
                        device_id: "mac-sharettl".into(),
                        kind: DrawerItemKind::Text,
                        name,
                        size: 5,
                        mime_type: Some("text/plain".into()),
                        blake3_hash: None,
                        text_content: Some("hello".into()),
                        thumbnail_base64: None,
                        transfer_mode: TransferMode::CloudCached,
                        storage_backend_id: None,
                        ttl_hours,
                        target_device_ids: Vec::new(),
                        encryption: None,
                    })
                    .unwrap(),
                ),
            )
            .await;
            assert_eq!(st, StatusCode::OK);
            item
        }
    };

    // 1. Shorter share (1h) does not shorten a 7-day item.
    let short = make_note("short", Some(168)).await;
    let orig_short_exp = short.expires_at.expect("initial 7d expiry");
    let (st, _): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", short.id),
        Some(&auth.token),
        Some(json!({ "expires_hours": 1 })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let updated = state.db.get_drawer_item(&short.id, &auth.user.id).unwrap().unwrap();
    assert_eq!(updated.expires_at, Some(orig_short_exp));

    // 2. Longer share (30d) extends a 24h item to at least the share's expiry.
    let extended = make_note("extended", Some(24)).await;
    let (st, share): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", extended.id),
        Some(&auth.token),
        Some(json!({ "expires_hours": 720 })),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let updated = state.db.get_drawer_item(&extended.id, &auth.user.id).unwrap().unwrap();
    assert_eq!(updated.expires_at, share.expires_at);
    assert!(updated.expires_at.unwrap() > extended.expires_at.unwrap() + chrono::Duration::days(25));

    // 3. Never-expiring share clears item expiry when no admin cap is configured.
    let forever = make_note("forever", Some(24)).await;
    let (st, share): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", forever.id),
        Some(&auth.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(share.expires_at, None);
    let updated = state.db.get_drawer_item(&forever.id, &auth.user.id).unwrap().unwrap();
    assert_eq!(updated.expires_at, None);

    // 4. With an admin max_item_ttl_hours cap (48h), a never-expiring share caps the item at created_at + 48h.
    let mut settings = state.runtime_settings();
    settings.limits.max_item_ttl_hours = Some(48);
    state.apply_and_persist_settings(settings).unwrap();
    let capped = make_note("capped", Some(24)).await;
    let (st, link): (StatusCode, ShareLinkInfo) = send_json(
        &app,
        "POST",
        &format!("/api/drawer/items/{}/share", capped.id),
        Some(&auth.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let updated = state.db.get_drawer_item(&capped.id, &auth.user.id).unwrap().unwrap();
    assert_eq!(updated.expires_at, Some(updated.created_at + chrono::Duration::hours(48)));
    assert_eq!(link.expires_at, updated.expires_at);
    assert_eq!(state.db.get_share_link(&link.code).unwrap().unwrap().expires_at, updated.expires_at);

    let (st, _): (StatusCode, _) = send_raw(
        &app, "POST", &format!("/api/drawer/items/{}/share", capped.id),
        Some(&auth.token), Some(json!({ "expires_hours": u64::MAX })),
    ).await;
    assert_eq!(st, StatusCode::BAD_REQUEST);

    // A request that read the old TTL before the permanent share committed
    // must not overwrite that newer decision when its transaction runs last.
    let mut stale = state.db.get_share_link(&share.code).unwrap().unwrap();
    stale.code = "stale-ttl".into();
    stale.expires_at = Some(updated.created_at + chrono::Duration::hours(36));
    state.db.create_share_link_with_keys(
        &stale, &[forever.id.clone()], None, &[(&forever.id, stale.expires_at)],
    ).unwrap();
    assert_eq!(state.db.get_drawer_item(&forever.id, &auth.user.id).unwrap().unwrap().expires_at, None);
}
