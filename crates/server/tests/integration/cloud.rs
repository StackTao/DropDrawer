//! Cloud drives: Google Drive and S3 round trips and stored credentials.

use super::*;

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
            encryption: None,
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
            encryption: None,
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
        team_id: None,
        encryption: None,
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
async fn drive_rejects_missing_and_invalid_credentials_without_changing_default() {
    let (app, state, _tmp) = test_server_with_local_file_limit(None);
    let user = register_user(&app, "drive-validation").await;
    let auth = Some(user.token.as_str());
    let (_, original): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "GET", "/api/storage", auth, None).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let token_url = format!("http://{}/token", listener.local_addr().unwrap());
    let router = Router::new().route("/token", post(
        |axum::Form(fields): axum::Form<HashMap<String, String>>| async move {
            let error = match fields["client_id"].as_str() {
                "unknown" => "invalid_client",
                "revoked" => "invalid_grant",
                "valid" if fields["client_secret"] == "secret"
                    && fields["refresh_token"] == "refresh"
                    && fields["grant_type"] == "refresh_token" => {
                    return Json(json!({"access_token":"access"})).into_response();
                }
                _ => "unrecognized-provider-code",
            };
            (StatusCode::UNAUTHORIZED, Json(json!({
                "error": error, "error_description": "private-upstream-payload"
            }))).into_response()
        },
    ));
    let mock = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let mut cfg = json!({
        "kind":"google_drive", "client_id":"valid", "client_secret":"secret",
        "refresh_token":"refresh", "token_url":token_url
    });
    for key in ["client_id", "client_secret", "refresh_token"] {
        let mut missing = cfg.clone();
        missing[key] = "  ".into();
        let body = json!({"name":"Drive", "config":missing, "is_default":true});
        assert_eq!(send_raw(&app, "POST", "/api/storage", auth, Some(body)).await.0, StatusCode::BAD_REQUEST);
        if key != "refresh_token" {
            missing["name"] = "Drive".into();
            missing["redirect_uri"] = "https://example.invalid/callback".into();
            assert_eq!(send_raw(&app, "POST", "/api/oauth/google/start", auth, Some(missing)).await.0, StatusCode::BAD_REQUEST);
        }
    }
    assert!(state.pending_google_oauth.lock().await.is_empty());
    for (id, code) in [("unknown","invalid_client"), ("revoked","invalid_grant"), ("bad","Google")] {
        cfg["client_id"] = id.into();
        let body = json!({"name":"Drive", "config":cfg, "is_default":true});
        let (status, bytes) = send_raw(&app, "POST", "/api/storage", auth, Some(body)).await;
        let message = String::from_utf8(bytes).unwrap();
        assert!(!status.is_success() && message.contains(code));
        assert!(!message.contains("private-upstream") && !message.contains("unrecognized-provider"));
    }
    let (_, current): (_, Vec<StorageBackendSummary>) =
        send_json(&app, "GET", "/api/storage", auth, None).await;
    assert_eq!(current.len(), original.len());
    assert_eq!(current[0].id, original[0].id);
    assert!(current[0].is_default);
    // A previously stored client can be deleted in Google Cloud after setup.
    cfg["client_id"] = "unknown".into();
    let legacy: StorageBackendConfig = serde_json::from_value(cfg.clone()).unwrap();
    state.db.create_storage_backend("old-drive", &user.user.id, "Old", &legacy, false).unwrap();
    let (_, health): (_, StorageHealthResponse) =
        send_json(&app, "POST", "/api/storage/old-drive/health", auth, None).await;
    assert!(!health.ok && health.message.contains("invalid_client"));
    assert!(!health.message.contains("private-upstream"));

    cfg["client_id"] = " valid\n".into();
    let body = json!({"name":"Drive", "config":cfg, "is_default":true});
    let (_, saved): (_, StorageBackendSummary) =
        send_json(&app, "POST", "/api/storage", auth, Some(body)).await;
    let patch = json!({"name":"Drive", "config":{"client_secret":"wrong"}});
    let path = format!("/api/storage/{}", saved.id);
    assert!(!send_raw(&app, "PATCH", &path, auth, Some(patch)).await.0.is_success());
    let rec = state.db.get_storage_backend(&saved.id, &user.user.id).unwrap().unwrap();
    let StorageBackendConfig::GoogleDrive { client_id, client_secret, .. } = rec.config else { panic!() };
    assert_eq!((client_id.as_str(),client_secret.as_str()), ("valid","secret"));
    mock.abort();
}
