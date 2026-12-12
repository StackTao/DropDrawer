//! Admin policies as clients see them: feature switches, revoked sessions, announcements.

use super::*;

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
