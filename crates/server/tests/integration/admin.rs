//! The admin console: auth, settings, policies, sessions and statistics.

use super::*;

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
