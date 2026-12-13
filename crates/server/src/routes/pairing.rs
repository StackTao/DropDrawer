//! `/api/auth/pair/*`: sign a new device in from one that is signed in.

use super::*;
use crate::admin::ClientIp;
use crate::pairing::{Poll, Target};
use serde::Serialize;
use serde_json::Value;

const MAX_NAME_CHARS: usize = 64;
const PLATFORMS: [&str; 7] = ["macos", "windows", "linux", "android", "ios", "web", "cli"];

#[derive(Deserialize)]
pub(super) struct StartPair {
    device_name: String,
    platform: String,
    /// The new device's X25519 public key, so the approving device can hand
    /// it the end-to-end encryption account key (docs/E2EE.md §3).
    #[serde(default)]
    e2ee_public_key: Option<String>,
}

#[derive(Serialize)]
pub(super) struct StartedPair {
    id: Uuid,
    poll_key: String,
    approve_key: String,
    code: String,
    expires_in: u64,
}

/// Either the QR link's `id` + `approve_key`, or the 6-digit `code`.
#[derive(Deserialize)]
pub(super) struct PairTarget {
    #[serde(default)]
    id: Option<Uuid>,
    #[serde(default)]
    approve_key: Option<String>,
    #[serde(default)]
    code: Option<String>,
    /// On approval: the account key sealed to the new device's public key.
    #[serde(default)]
    e2ee_sealed_key: Option<String>,
    #[serde(default)]
    e2ee_key_epoch: Option<i64>,
}

#[derive(Serialize)]
pub(super) struct PairInfoResponse {
    device_name: String,
    platform: String,
    expires_in: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    e2ee_public_key: Option<String>,
}

/// The session, plus the sealed account key when the approver sent one.
#[derive(Serialize)]
struct PairedSession {
    #[serde(flatten)]
    auth: AuthResponse,
    #[serde(skip_serializing_if = "Option::is_none")]
    e2ee_sealed_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    e2ee_key_epoch: Option<i64>,
}

#[derive(Deserialize)]
pub(super) struct PollPair {
    id: Uuid,
    poll_key: String,
}

fn not_found() -> (StatusCode, String) {
    (
        StatusCode::NOT_FOUND,
        t!(
            "配对请求不存在或已过期",
            "This pairing request does not exist or has expired"
        )
        .to_string(),
    )
}

fn too_many() -> (StatusCode, String) {
    (
        StatusCode::TOO_MANY_REQUESTS,
        t!(
            "尝试次数过多，请稍后再试",
            "Too many attempts. Try again later."
        )
        .to_string(),
    )
}

pub(super) async fn start(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Json(req): Json<StartPair>,
) -> Result<Response, (StatusCode, String)> {
    let name = req.device_name.trim();
    if name.is_empty()
        || name.chars().count() > MAX_NAME_CHARS
        || name.chars().any(char::is_control)
    {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("设备名称无效", "Invalid device name").to_string(),
        ));
    }
    let e2ee_key = req.e2ee_public_key.as_deref();
    if e2ee_key.is_some_and(|k| !crate::e2ee::is_key(k, crate::e2ee::PUBLIC_KEY_LEN)) {
        return Err((StatusCode::BAD_REQUEST, t!("密钥格式不正确", "The key has the wrong format").to_string()));
    }
    if !PLATFORMS.contains(&req.platform.as_str()) {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("不支持的平台", "Unsupported platform").to_string(),
        ));
    }
    if state.pair_starts.is_blocked(&ip) {
        return Err(too_many());
    }
    state.pair_starts.record_failure(&ip);
    let started = state
        .pairing
        .start(name, &req.platform, e2ee_key)
        .ok_or_else(too_many)?;
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(StartedPair {
            id: started.id,
            poll_key: started.poll_key,
            approve_key: started.approve_key,
            code: started.code,
            expires_in: started.expires_in.as_secs(),
        }),
    )
        .into_response())
}

/// The request to act on, plus the limiter keys a code lookup counts against.
type Resolved<'a> = (Target<'a>, Option<[String; 2]>);

/// Resolves the request body to a target; code lookups count against the
/// account and the address, because six digits can be guessed.
fn target<'a>(
    state: &AppState,
    req: &'a PairTarget,
    user_id: &str,
    ip: &str,
) -> Result<Resolved<'a>, (StatusCode, String)> {
    if let (Some(id), Some(key)) = (req.id, req.approve_key.as_deref()) {
        return Ok((
            Target::Link {
                id,
                approve_key: key,
            },
            None,
        ));
    }
    let code = req
        .code
        .as_deref()
        .map(str::trim)
        .filter(|c| c.len() == 6 && c.bytes().all(|b| b.is_ascii_digit()));
    let Some(code) = code else {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("请输入 6 位配对码", "Enter the 6-digit pairing code").to_string(),
        ));
    };
    let keys = [format!("user:{user_id}"), format!("ip:{ip}")];
    if keys.iter().any(|k| state.pair_codes.is_blocked(k)) {
        return Err(too_many());
    }
    Ok((Target::Code(code), Some(keys)))
}

fn record_miss(state: &AppState, keys: Option<[String; 2]>) {
    for key in keys.into_iter().flatten() {
        state.pair_codes.record_failure(&key);
    }
}

pub(super) async fn inspect(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Json(req): Json<PairTarget>,
) -> Result<Json<PairInfoResponse>, (StatusCode, String)> {
    let (target, keys) = target(&state, &req, &auth.user_id, &ip)?;
    match state.pairing.inspect(&target) {
        Some(info) => Ok(Json(PairInfoResponse {
            device_name: info.device_name,
            platform: info.platform,
            expires_in: info.expires_in.as_secs(),
            e2ee_public_key: info.e2ee_public_key,
        })),
        None => {
            record_miss(&state, keys);
            Err(not_found())
        }
    }
}

pub(super) async fn approve(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Json(req): Json<PairTarget>,
) -> Result<StatusCode, (StatusCode, String)> {
    let sealed = req.e2ee_sealed_key.as_deref();
    if sealed.is_some_and(|k| !crate::e2ee::is_key(k, crate::e2ee::SEALED_KEY_LEN)) {
        return Err((StatusCode::BAD_REQUEST, t!("密钥格式不正确", "The key has the wrong format").to_string()));
    }
    let (target, keys) = target(&state, &req, &auth.user_id, &ip)?;
    let sealed = sealed.map(|key| (key, req.e2ee_key_epoch.unwrap_or(1)));
    if state.pairing.approve(&target, &auth.user_id, sealed) {
        tracing::info!(user = %auth.user_id, "approved a device sign-in by pairing");
        Ok(StatusCode::NO_CONTENT)
    } else {
        record_miss(&state, keys);
        Err(not_found())
    }
}

pub(super) async fn poll(
    State(state): State<Arc<AppState>>,
    Json(req): Json<PollPair>,
) -> Result<Response, (StatusCode, String)> {
    let (user_id, sealed) = match state.pairing.poll(req.id, &req.poll_key) {
        Poll::Pending => {
            return Ok(([(header::CACHE_CONTROL, "no-store")], Json(Value::Null)).into_response());
        }
        Poll::Gone => {
            return Err((
                StatusCode::GONE,
                t!(
                    "配对请求不存在或已过期",
                    "This pairing request does not exist or has expired"
                )
                .to_string(),
            ));
        }
        Poll::Approved(user_id, sealed) => (user_id, sealed),
    };
    let user = state
        .db
        .find_user_by_id(&user_id)
        .map_err(internal_err)?
        .filter(|u| !u.disabled)
        .ok_or_else(|| {
            (
                StatusCode::FORBIDDEN,
                t!("账号已被停用", "This account has been disabled").to_string(),
            )
        })?;
    let sealed = if let Some((key, epoch)) = sealed {
        let current = state.db.e2ee_account(&user_id).map_err(internal_err)?.map_or(1, |a| a.key_epoch);
        (epoch == current).then_some((key, epoch))
    } else {
        None
    };
    let (e2ee_sealed_key, e2ee_key_epoch) = sealed.unzip();
    let token =
        crate::auth::issue_user_token(&state, &user.id, &user.username).map_err(internal_err)?;
    let _ = state.db.touch_last_login(&user.id);
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(PairedSession {
            auth: AuthResponse {
                token,
                user: protocol::UserProfile {
                    id: user.id,
                    username: user.username,
                    email: user.email,
                    created_at: user.created_at,
                },
            },
            e2ee_sealed_key,
            e2ee_key_epoch,
        }),
    )
        .into_response())
}
