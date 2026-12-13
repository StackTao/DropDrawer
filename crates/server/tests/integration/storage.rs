//! Uploads, local storage backends, TTL cleanup and clearing the drawer.

use super::*;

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
            encryption: None,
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
            team_id: None,
            encryption: None,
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
                team_id: None,
                encryption: None,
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
