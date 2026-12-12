use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    Json,
    extract::{Query, State},
    http::StatusCode,
    response::Response,
};
use serde::Deserialize;
use uuid::Uuid;

use crate::{
    auth::AuthUser,
    policy,
    state::{AppState, PendingGoogleOAuth},
};

#[derive(Debug, Deserialize)]
pub(super) struct GoogleOAuthStartRequest {
    name: String,
    client_id: String,
    client_secret: String,
    #[serde(default)]
    folder_id: String,
    #[serde(default)]
    is_default: bool,
    redirect_uri: String,
}

pub(super) async fn start_google_oauth(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(req): Json<GoogleOAuthStartRequest>,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    begin(auth, state, req, None).await
}

#[derive(Deserialize)]
pub(super) struct Reauthorize {
    redirect_uri: String,
}

pub(super) async fn reauthorize(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    axum::extract::Path(id): axum::extract::Path<String>,
    Json(req): Json<Reauthorize>,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    let backend = state.db.get_storage_backend(&id, &auth.user_id)
        .map_err(super::internal_err)?.ok_or_else(super::storage_backend_not_found)?;
    let protocol::StorageBackendConfig::GoogleDrive {
        client_id, client_secret, refresh_token, folder_id, api_base_url: None, token_url: None,
    } = backend.config else {
        return Err((StatusCode::BAD_REQUEST, t!("此存储不支持 Google 重新授权", "This storage cannot reconnect through Google").into()));
    };
    if state.db.drive_owner_samples(&id, &auth.user_id).map_err(super::internal_err)?.is_empty() {
        return Err((StatusCode::CONFLICT, t!("没有可用于核对原账号的云端文件，请在编辑页手动更新授权", "No existing files can verify this account. Update the credentials manually in Edit storage.").into()));
    }
    begin(auth, state, GoogleOAuthStartRequest {
        name: backend.name, client_id, client_secret, folder_id,
        is_default: backend.is_default, redirect_uri: req.redirect_uri,
    }, Some((id, refresh_token))).await
}

async fn begin(
    auth: AuthUser,
    state: Arc<AppState>,
    req: GoogleOAuthStartRequest,
    reconnect: Option<(String, String)>,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    policy::ensure_backend_kind_allowed(
        &state.runtime_settings().storage_policy,
        protocol::StorageBackendKind::GoogleDrive,
    )?;
    let nonce = Uuid::new_v4().to_string();
    let folder_id = if req.folder_id.trim().is_empty() {
        "root".to_string()
    } else {
        req.folder_id.trim().to_string()
    };
    let confirmation_code = crate::google_login::confirmation_code();
    let mut attempts = state.pending_google_oauth.lock().await;
    attempts.retain(|_, a| a.expires_at > Instant::now());
    if attempts.len() >= 1024 || attempts.values().filter(|a| a.user_id == auth.user_id).count() >= 4 {
        return Err((StatusCode::TOO_MANY_REQUESTS, t!("授权请求过多，请稍后重试", "Too many authorization requests. Try again later").into()));
    }
    attempts.insert(
        nonce.clone(),
        PendingGoogleOAuth {
            reconnect,
            confirmation: confirmation_code.clone(),
            user_id: auth.user_id,
            name: req.name.trim().to_string(),
            client_id: req.client_id.trim().to_string(),
            client_secret: req.client_secret.trim().to_string(),
            folder_id,
            is_default: req.is_default,
            redirect_uri: req.redirect_uri.trim().to_string(),
            expires_at: Instant::now() + Duration::from_secs(10 * 60),
        },
    );

    let auth_url = format!(
        "https://accounts.google.com/o/oauth2/v2/auth?client_id={}&redirect_uri={}&response_type=code&scope={}&access_type=offline&prompt=consent&state={}",
        urlencoding::encode(req.client_id.trim()),
        urlencoding::encode(req.redirect_uri.trim()),
        urlencoding::encode("https://www.googleapis.com/auth/drive.file"),
        urlencoding::encode(&nonce)
    );

    Ok(Json(serde_json::json!({
        "auth_url": auth_url,
        "state": nonce,
        "confirmation_code": confirmation_code,
    })))
}

#[derive(Deserialize)]
pub(super) struct GoogleOAuthCallbackQuery {
    code: Option<String>,
    state: Option<String>,
    error: Option<String>,
}

#[derive(Deserialize)]
struct GoogleTokenResponse {
    access_token: Option<String>,
    refresh_token: Option<String>,
}

pub(super) async fn google_oauth_callback(
    State(state): State<Arc<AppState>>,
    Query(query): Query<GoogleOAuthCallbackQuery>,
) -> Response {
    let nonce = query.state.unwrap_or_default();
    let mut attempts = state.pending_google_oauth.lock().await;
    if query.error.is_some() {
        attempts.remove(&nonce);
        return callback_page(StatusCode::BAD_REQUEST, t!("授权已取消或失败", "Authorization was canceled or failed"));
    }
    let Some(code) = query.code else {
        return callback_page(StatusCode::BAD_REQUEST, t!("缺少授权参数", "Missing authorization parameters"));
    };
    if attempts.get(&nonce).is_some_and(|a| a.expires_at > Instant::now()) {
        return crate::google_login::confirmation_form(&nonce, &code);
    }
    attempts.remove(&nonce);
    callback_page(StatusCode::BAD_REQUEST, t!("授权会话已过期，请回到 DropDrawer 重新发起", "The authorization session has expired. Return to DropDrawer and start again"))
}

pub(super) async fn confirm(
    State(state): State<Arc<AppState>>,
    axum::Form(form): axum::Form<crate::google_login::Confirmation>,
) -> Response {
    let pending = state.pending_google_oauth.lock().await.remove(&form.state.to_string());
    let code = form.code;
    let Some(pending) = pending.filter(|p| p.expires_at > Instant::now() && p.confirmation == form.confirmation) else {
        return callback_page(
            StatusCode::BAD_REQUEST,
            t!("授权会话已过期，请回到 DropDrawer 重新发起", "The authorization session has expired. Return to DropDrawer and start again"),
        );
    };

    if policy::ensure_backend_kind_allowed(&state.runtime_settings().storage_policy, protocol::StorageBackendKind::GoogleDrive).is_err()
        || state.db.is_user_disabled_or_missing(&pending.user_id).unwrap_or(true) {
        return callback_page(StatusCode::FORBIDDEN, t!("授权已取消或失败", "Authorization was canceled or failed"));
    }
    let response = state
        .http
        .post("https://oauth2.googleapis.com/token")
        .form(&[
            ("code", code.as_str()),
            ("client_id", pending.client_id.as_str()),
            ("client_secret", pending.client_secret.as_str()),
            ("redirect_uri", pending.redirect_uri.as_str()),
            ("grant_type", "authorization_code"),
        ])
        .send()
        .await;
    let Ok(response) = response else {
        return callback_page(StatusCode::BAD_GATEWAY, t!("无法连接 Google OAuth 服务器", "Can't reach the Google OAuth server"));
    };
    if !response.status().is_success() {
        return callback_page(StatusCode::BAD_GATEWAY, t!("换取 Google 授权令牌失败", "Couldn't exchange the Google authorization code"));
    }

    let Ok(tokens) = response.json::<GoogleTokenResponse>().await else {
        return callback_page(StatusCode::BAD_GATEWAY, t!("Google 授权响应格式无效", "Invalid Google authorization response"));
    };
    let Some(refresh_token) = tokens.refresh_token.filter(|token| !token.is_empty()) else {
        return callback_page(
            StatusCode::BAD_GATEWAY,
            t!("Google 未返回刷新令牌，请重新授权并确认已同意权限", "Google didn't return a refresh token. Authorize again and make sure you accept the permissions"),
        );
    };
    if let Some(target) = &pending.reconnect {
        return finish_reconnect(&state, &pending, target, tokens.access_token, refresh_token, "https://www.googleapis.com").await;
    }
    let config = protocol::StorageBackendConfig::GoogleDrive {
        client_id: pending.client_id,
        client_secret: pending.client_secret,
        refresh_token,
        folder_id: pending.folder_id,
        api_base_url: None,
        token_url: None,
    };
    if state
        .db
        .create_storage_backend(
            &Uuid::new_v4().to_string(),
            &pending.user_id,
            &pending.name,
            &config,
            pending.is_default,
        )
        .is_err()
    {
        tracing::warn!("failed to save Google Drive authorization");
        return callback_page(StatusCode::INTERNAL_SERVER_ERROR, t!("保存存储配置失败", "Couldn't save the storage settings"));
    }

    callback_page(
        StatusCode::OK,
        t!("Google Drive 已成功绑定。可以关闭此页面，回到 DropDrawer 点击刷新。", "Google Drive is connected. You can close this page and click Refresh in DropDrawer."),
    )
}

async fn finish_reconnect(
    state: &AppState,
    pending: &PendingGoogleOAuth,
    (id, old_token): &(String, String),
    access_token: Option<String>,
    refresh_token: String,
    base: &str,
) -> Response {
    let Some(access) = access_token.filter(|s| !s.is_empty()) else {
        return callback_page(StatusCode::BAD_GATEWAY, t!("Google 授权响应格式无效", "Invalid Google authorization response"));
    };
    let Ok(samples) = state.db.drive_owner_samples(id, &pending.user_id) else {
        return callback_page(StatusCode::INTERNAL_SERVER_ERROR, t!("无法核对原网盘", "Could not check the original Drive"));
    };
    if !owns_existing_file(&state.http, base, &access, &samples).await {
        return callback_page(StatusCode::CONFLICT, t!("无法确认原网盘账号，未修改配置。请用原 Google 账号重试，并确认原文件仍可访问。", "Could not verify the original Drive. Nothing changed. Retry with the original Google account and check access to existing files."));
    }
    let patch = serde_json::Map::from_iter([("refresh_token".into(), refresh_token.into())]);
    let expected = [
        ("client_id", pending.client_id.trim()),
        ("client_secret", pending.client_secret.trim()),
        ("refresh_token", old_token.trim()),
    ];
    match state.db.patch_storage_backend_config_if_current(id, &pending.user_id, &expected, &patch) {
        Ok(true) => callback_page(StatusCode::OK, t!("Google Drive 已重新授权，原文件关联已保留。请回到抽屉重试上传。", "Google Drive reconnected. Existing file links are preserved. Return to your drawer and retry the upload.")),
        Ok(false) => callback_page(StatusCode::CONFLICT, t!("网盘配置已变更，请重新发起授权", "Storage settings changed. Start authorization again.")),
        Err(_) => callback_page(StatusCode::INTERNAL_SERVER_ERROR, t!("保存存储配置失败", "Couldn't save the storage settings")),
    }
}

// Legacy bindings have no Google account identifier. Shared read access alone
// is insufficient, so require ownership of an object previously stored here.
async fn owns_existing_file(http: &reqwest::Client, base: &str, access: &str, samples: &[String]) -> bool {
    for id in samples {
        let url = format!("{base}/drive/v3/files/{}", urlencoding::encode(id));
        let Ok(response) = http.get(url).query(&[("fields", "id,ownedByMe")])
            .bearer_auth(access).timeout(Duration::from_secs(8)).send().await else { continue };
        if !response.status().is_success() { continue; }
        if let Ok(file) = response.json::<serde_json::Value>().await
            && file["id"].as_str() == Some(id.as_str()) && file["ownedByMe"] == true {
            return true;
        }
    }
    false
}

// All messages are server-authored literals. Callback inputs and token responses
// never become part of the HTML.
fn callback_page(status: StatusCode, message: &'static str) -> Response {
    let ok = status.is_success();
    let title = if ok {
        t!("Google Drive 绑定成功", "Google Drive connected")
    } else {
        t!("Google Drive 绑定未完成", "Google Drive wasn't connected")
    };
    let hint = if ok {
        t!("此标签页可安全关闭，回到 DropDrawer 点击刷新即可使用", "You can close this tab. Click Refresh in DropDrawer to start using it")
    } else {
        t!("你可以关闭此页面，回到 DropDrawer 重新发起授权", "You can close this page and return to DropDrawer to authorize again")
    };
    crate::google_login::render_oauth_result_page(status, ok, title, message, hint)
}

#[cfg(test)]
mod reconnect_tests {
    use super::*;
    use crate::db::{Database, DrawerItemRow};
    use axum::{Router, routing::get};
    use protocol::{DrawerItemKind, StorageBackendConfig, TransferMode};

    #[tokio::test]
    async fn reconnect_requires_ownership_and_preserves_existing_links() {
        let tmp = tempfile::tempdir().unwrap();
        let db = Database::open(tmp.path().join("test.db")).unwrap();
        db.create_user("owner", "owner", "fixture").unwrap();
        let config = StorageBackendConfig::GoogleDrive {
            client_id: "client".into(), client_secret: "fixture".into(),
            refresh_token: "old".into(), folder_id: "folder".into(),
            api_base_url: None, token_url: None,
        };
        db.create_storage_backend("drive", "owner", "Original", &config, true).unwrap();
        db.create_drawer_item(&DrawerItemRow {
            team_id: None,
            id: "item".into(), user_id: "owner".into(), owner_device_id: "desktop".into(),
            kind: DrawerItemKind::File, name: "file".into(), size: 1, mime_type: None,
            blake3_hash: None, text_content: None, thumbnail_base64: None,
            transfer_mode: TransferMode::CloudCached, storage_backend_id: Some("drive".into()),
            storage_path: Some("object".into()), cloud_ready: true, expires_at: None,
            created_at: chrono::Utc::now(),
            target_device_ids: Vec::new(),
        }).unwrap();
        let state = AppState::with_google_login(db, "fixture".into(), tmp.path().into(), None, None);
        let pending = PendingGoogleOAuth {
            reconnect: Some(("drive".into(), "old".into())), confirmation: String::new(),
            user_id: "owner".into(), name: "Original".into(), client_id: "client".into(),
            client_secret: "fixture".into(), folder_id: "folder".into(), is_default: true,
            redirect_uri: String::new(), expires_at: Instant::now() + Duration::from_secs(60),
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new().route("/drive/v3/files/object", get(|headers: axum::http::HeaderMap| async move {
            Json(serde_json::json!({"id":"object", "ownedByMe": headers["authorization"] == "Bearer owner"}))
        }));
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        for (account, next, status, saved) in [
            ("viewer", "wrong", StatusCode::CONFLICT, "old"),
            ("owner", "new", StatusCode::OK, "new"),
            ("owner", "stale", StatusCode::CONFLICT, "new"),
        ] {
            let response = finish_reconnect(&state, &pending, pending.reconnect.as_ref().unwrap(),
                Some(account.into()), next.into(), &base).await;
            assert_eq!(response.status(), status);
            let records = state.db.list_storage_backends("owner").unwrap();
            assert_eq!(records.len(), 1);
            assert_eq!(records[0].id, "drive");
            assert_eq!(records[0].name, "Original");
            assert!(records[0].is_default);
            let StorageBackendConfig::GoogleDrive { refresh_token, folder_id, .. } = &records[0].config else { panic!() };
            assert_eq!(refresh_token, saved);
            assert_eq!(folder_id, "folder");
            assert_eq!(state.db.drive_owner_samples("drive", "owner").unwrap(), ["object"]);
            assert!(state.db.drive_owner_samples("drive", "other").unwrap().is_empty());
        }
        server.abort();
    }
}
