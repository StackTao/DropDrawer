//! Discoverable admin credentials. Ceremony state stays server-side and is
//! consumed once. Each credential is pinned to its exact enrollment origin.
use super::{
    AdminSession, ApiError, ApiResult, ClientIp, accounts, audit, auth, internal_err, turnstile,
};
use crate::{db::AdminAccount, state::AppState};
use axum::{
    Json,
    extract::State,
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use webauthn_rs::prelude::*;

const TTL: Duration = Duration::from_secs(180);
enum Ceremony {
    Login(DiscoverableAuthentication),
    Register {
        owner: String,
        version: u64,
        totp: bool,
        label: String,
        state: PasskeyRegistration,
    },
}

#[derive(Default)]
pub(crate) struct Challenges(Mutex<HashMap<Uuid, (Instant, String, Ceremony)>>);

fn invalid() -> ApiError {
    (
        StatusCode::BAD_REQUEST,
        t!(
            "通行密钥验证失败或已过期，请重试",
            "Passkey verification failed or expired. Try again."
        )
        .into(),
    )
}

impl Challenges {
    fn start(&self, origin: String, ceremony: Ceremony, options: Value) -> ApiResult<Response> {
        let mut pending = self.0.lock().map_err(internal_err)?;
        pending.retain(|_, (created, _, _)| created.elapsed() < TTL);
        if pending.len() >= 1024 {
            return Err((
                StatusCode::TOO_MANY_REQUESTS,
                t!(
                    "验证请求过多，请稍后再试",
                    "Too many verification requests. Try again later."
                )
                .into(),
            ));
        }
        let id = Uuid::new_v4();
        pending.insert(id, (Instant::now(), origin, ceremony));
        Ok((
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({"id":id,"publicKey":options})),
        )
            .into_response())
    }

    fn take(&self, id: Uuid, origin: &str) -> ApiResult<Ceremony> {
        let (created, site, ceremony) = self
            .0
            .lock()
            .map_err(internal_err)?
            .remove(&id)
            .ok_or_else(invalid)?;
        if site != origin || created.elapsed() >= TTL {
            return Err(invalid());
        }
        Ok(ceremony)
    }
}

// Require a canonical same-origin browser POST. Do not use the public share
// domain, parent domain or an untrusted forwarded host as the relying party.
fn site(state: &AppState, headers: &HeaderMap) -> ApiResult<(String, Webauthn)> {
    if !state.admin_enabled {
        return Err((StatusCode::NOT_FOUND, String::new()));
    }
    let raw = headers
        .get(header::ORIGIN)
        .and_then(|v| v.to_str().ok())
        .ok_or_else(invalid)?;
    let url = Url::parse(raw).map_err(|_| invalid())?;
    let rp = url.host_str().ok_or_else(invalid)?;
    let host = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .ok_or_else(invalid)?;
    if raw != url.origin().ascii_serialization()
        || !raw.eq_ignore_ascii_case(&format!("{}://{}", url.scheme(), host))
        || !(url.scheme() == "https" || (url.scheme() == "http" && rp == "localhost"))
    {
        return Err(invalid());
    }
    let web = WebauthnBuilder::new(rp, &url)
        .map_err(|_| invalid())?
        .rp_name("DropDrawer Admin")
        .timeout(TTL)
        .build()
        .map_err(|_| invalid())?;
    Ok((raw.to_owned(), web))
}

fn current(state: &AppState, admin: &AdminSession) -> ApiResult<AdminAccount> {
    state
        .db
        .get_admin_account(&admin.account_id)
        .map_err(internal_err)?
        .filter(|a| !a.disabled && a.token_version == admin.version)
        .ok_or_else(invalid)
}

#[derive(Deserialize)]
pub(super) struct Proof {
    #[serde(default)]
    use_recovery: bool,
    #[serde(default)]
    password: String,
    #[serde(default)]
    code: String,
}

impl Proof {
    async fn verify(
        self,
        state: &AppState,
        headers: &HeaderMap,
        admin: &AdminSession,
        account: &AdminAccount,
    ) -> ApiResult<()> {
        if self.use_recovery {
            super::google::consume_recovery(state, headers, admin, account).await
        } else {
            accounts::recheck(state, account, self.password, &self.code).await
        }
    }
}

#[derive(Deserialize)]
pub(super) struct Register {
    label: String,
    #[serde(flatten)]
    proof: Proof,
}
#[derive(Deserialize)]
pub(super) struct Finish<T> {
    id: Uuid,
    credential: T,
}

pub(super) async fn register_start(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<Register>,
) -> ApiResult<Response> {
    let (origin, web) = site(&state, &headers)?;
    let account = current(&state, &admin)?;
    let label = req.label.trim();
    if label.is_empty() || label.chars().count() > 64 || label.chars().any(char::is_control) {
        return Err((
            StatusCode::BAD_REQUEST,
            t!(
                "请输入 1 到 64 个字符的密钥名称",
                "Enter a passkey name of 1 to 64 characters"
            )
            .into(),
        ));
    }
    let keys = state.db.admin_passkeys(&account.id).map_err(internal_err)?;
    if keys.len() >= 16 {
        return Err((
            StatusCode::CONFLICT,
            t!(
                "最多可绑定 16 个通行密钥，请先移除旧密钥",
                "Remove an old passkey before adding more. The limit is 16."
            )
            .into(),
        ));
    }
    req.proof.verify(&state, &headers, &admin, &account).await?;
    let exclude = keys
        .into_iter()
        .filter(|k| k.origin == origin)
        .map(|k| k.credential_id.into())
        .collect();
    let (options, registration) = web
        .start_passkey_registration(
            Uuid::parse_str(&account.id).map_err(internal_err)?,
            &account.username,
            &account.username,
            Some(exclude),
        )
        .map_err(|_| invalid())?;
    let mut options = json!(options.public_key);
    // Username-free authentication requires a discoverable credential.
    options["authenticatorSelection"]["residentKey"] = json!("required");
    options["authenticatorSelection"]["requireResidentKey"] = json!(true);
    state.admin_passkeys.start(
        origin,
        Ceremony::Register {
            owner: account.id,
            version: admin.version,
            totp: account.totp_enabled,
            label: label.into(),
            state: registration,
        },
        options,
    )
}

pub(super) async fn register_finish(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<Finish<RegisterPublicKeyCredential>>,
) -> ApiResult<Json<Value>> {
    let (origin, web) = site(&state, &headers)?;
    let Ceremony::Register {
        owner,
        version,
        totp,
        label,
        state: registration,
    } = state.admin_passkeys.take(req.id, &origin)?
    else {
        return Err(invalid());
    };
    if owner != admin.account_id || version != admin.version {
        return Err(invalid());
    }
    let key = web
        .finish_passkey_registration(&req.credential, &registration)
        .map_err(|_| invalid())?;
    if !state
        .db
        .add_admin_passkey(&owner, version, totp, &origin, &label, &key)
        .map_err(internal_err)?
    {
        return Err(invalid());
    }
    audit(&state, &admin, "admin.passkey_add", None, Some(&label));
    Ok(Json(json!({"ok":true})))
}

#[derive(Deserialize)]
pub(super) struct Remove {
    id: String,
    #[serde(flatten)]
    proof: Proof,
}
pub(super) async fn remove(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<Remove>,
) -> ApiResult<Response> {
    let (origin, _) = site(&state, &headers)?;
    let mut account = current(&state, &admin)?;
    req.proof.verify(&state, &headers, &admin, &account).await?;
    if !state
        .db
        .remove_admin_passkey(&account.id, admin.version, account.totp_enabled, &req.id)
        .map_err(internal_err)?
    {
        return Err(invalid());
    }
    audit(&state, &admin, "admin.passkey_remove", Some(&req.id), None);
    account.token_version += 1;
    Ok(auth::session_response(
        origin.starts_with("https:"),
        auth::account_token(&state, &account)?,
    ))
}

#[derive(Deserialize)]
pub(super) struct Login {
    turnstile_token: Option<String>,
}
pub(super) async fn login_start(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    headers: HeaderMap,
    Json(req): Json<Login>,
) -> ApiResult<Response> {
    let (origin, web) = site(&state, &headers)?;
    auth::check_login_limit(&state, &ip)?;
    let bucket = format!("passkey:{ip}");
    if state.admin_challenges.is_blocked(&bucket) {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            t!(
                "验证请求过多，请稍后再试",
                "Too many verification requests. Try again later."
            )
            .into(),
        ));
    }
    state.admin_challenges.record_failure(&bucket);
    turnstile::verify(&state, &ip, req.turnstile_token.as_deref()).await?;
    let (options, login) = web
        .start_discoverable_authentication()
        .map_err(|_| invalid())?;
    state
        .admin_passkeys
        .start(origin, Ceremony::Login(login), json!(options.public_key))
}

pub(super) async fn login_finish(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    headers: HeaderMap,
    Json(req): Json<Finish<PublicKeyCredential>>,
) -> ApiResult<Response> {
    let (origin, web) = site(&state, &headers)?;
    auth::check_login_limit(&state, &ip)?;
    let Ceremony::Login(login) = state.admin_passkeys.take(req.id, &origin)? else {
        return Err(invalid());
    };
    let denied = || auth::fail_login(&state, &ip, None, &invalid().1);
    let (owner, id) = web
        .identify_discoverable_authentication(&req.credential)
        .map_err(|_| denied())?;
    let owner = owner.to_string();
    let account = state
        .db
        .get_admin_account(&owner)
        .map_err(internal_err)?
        .filter(|a| !a.disabled)
        .ok_or_else(denied)?;
    let stored = state
        .db
        .admin_passkey(&owner, &origin, id)
        .map_err(internal_err)?
        .ok_or_else(denied)?;
    let mut key: Passkey = serde_json::from_str(&stored).map_err(|_| invalid())?;
    let result = web
        .finish_discoverable_authentication_v2(&req.credential, login, &key)
        .map_err(|_| denied())?;
    if !result.user_verified() || key.update_credential(&result).is_none() {
        return Err(denied());
    }
    if !state
        .db
        .use_admin_passkey(&owner, &origin, &stored, &key)
        .map_err(internal_err)?
    {
        return Err(denied());
    }
    let token = auth::complete_login(&state, &account, &ip, Some("passkey"))?;
    Ok(auth::session_response(origin.starts_with("https:"), token))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn challenges_expire_and_cannot_move_between_sites() {
        let url = Url::parse("https://admin.example").unwrap();
        let web = WebauthnBuilder::new("admin.example", &url)
            .unwrap()
            .build()
            .unwrap();
        let pending = Challenges::default();
        for (age, site) in [
            (TTL, "https://admin.example"),
            (Duration::ZERO, "https://other.example"),
        ] {
            let id = Uuid::new_v4();
            let (_, login) = web.start_discoverable_authentication().unwrap();
            pending.0.lock().unwrap().insert(
                id,
                (
                    Instant::now() - age,
                    "https://admin.example".into(),
                    Ceremony::Login(login),
                ),
            );
            assert!(pending.take(id, site).is_err());
            assert!(pending.take(id, "https://admin.example").is_err());
        }
    }
}
