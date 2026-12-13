//! Sign-in limits, self-service account changes, verification and deletion.

use super::*;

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
            team_id: None,
            encryption: None,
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
