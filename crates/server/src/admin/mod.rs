//! Built-in `/admin` console.
//!
//! Layout:
//! - [`auth`]      password verification, session cookie, login rate limiting
//! - [`assets`]    the single-page console (`ui/`) with a strict CSP
//! - [`dashboard`] overview statistics, system info, audit log, maintenance
//! - [`settings`]  runtime settings & feature switches, SMTP test
//! - [`users`]     accounts, per-user policy, devices, storage backends, items
//! - [`invites`] / [`shares`] invite codes and public share moderation
//! - [`accounts`]  named administrator accounts, own password / TOTP, backups
//! - [`google`]    Google identity verification and administrator binding
//! - [`turnstile`] login challenge verification
//! - [`totp`]      RFC 6238 two-step verification codes
//!
//! The console is disabled (404) unless explicitly enabled.

use std::convert::Infallible;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;

use axum::{
    extract::{ConnectInfo, FromRequestParts},
    http::{request::Parts, StatusCode},
    routing::{delete, get, post, put},
    Router,
};

use crate::state::AppState;

mod accounts;
mod assets;
pub(crate) mod google;
mod turnstile;
mod auth;
mod billing;
mod dashboard;
mod invites;
pub(crate) mod passkeys;
mod preview;
mod reports;
mod settings;
mod shares;
pub mod totp;
mod users;
mod website;

pub use auth::AdminSession;
pub use accounts::local_account_command;

pub(crate) type ApiError = (StatusCode, String);
pub(crate) type ApiResult<T> = Result<T, ApiError>;

/// Routes for the admin page and `/api/admin/*`. Merged outside the CORS layer:
/// the console is only ever used same-origin.
pub fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/api/website/event", post(website::record_event)
            .layer(axum::extract::DefaultBodyLimit::max(64)))
        .route("/api/admin/github-downloads", get(website::github_downloads))
        .route("/admin", get(assets::page))
        .route("/admin/assets/{file}", get(assets::asset))
        .route("/api/admin/auth/config", get(turnstile::public_config))
        .route("/api/admin/login", post(auth::login))
        .route("/api/admin/passkeys/start", post(passkeys::login_start))
        .route("/api/admin/passkeys/login", post(passkeys::login_finish))
        .route("/api/admin/me/passkeys/start", post(passkeys::register_start))
        .route("/api/admin/me/passkeys/finish", post(passkeys::register_finish))
        .route("/api/admin/me/passkeys/remove", post(passkeys::remove))
        .route("/api/admin/google/start", post(google::start))
        .route("/api/admin/google/totp", post(google::finish_totp))
        .route("/api/admin/logout", post(auth::logout))
        .route("/api/admin/session", get(auth::session))
        .route("/api/admin/overview", get(dashboard::overview))
        .route("/api/admin/server-link", get(dashboard::server_link))
        .route("/api/admin/system", get(dashboard::system))
        .route("/api/admin/audit", get(dashboard::audit_log))
        .route("/api/admin/maintenance/cleanup", post(dashboard::cleanup_expired))
        .route("/api/admin/maintenance/backup", get(accounts::backup))
        .route("/api/admin/clients", get(dashboard::client_versions))
        .route("/api/admin/admins", get(accounts::list).post(accounts::create))
        .route(
            "/api/admin/admins/{id}",
            put(accounts::update).delete(accounts::delete),
        )
        .route("/api/admin/admins/{id}/reset-password", post(accounts::reset_password))
        .route("/api/admin/admins/{id}/reset-totp", post(accounts::reset_totp))
        .route("/api/admin/me/password", post(accounts::change_own_password))
        .route("/api/admin/me/totp/setup", post(accounts::totp_setup))
        .route("/api/admin/me/totp/enable", post(accounts::totp_enable))
        .route("/api/admin/me/totp/disable", post(accounts::totp_disable))
        .route(
            "/api/admin/settings",
            get(settings::get_settings).put(settings::update_settings),
        )
        .route("/api/admin/smtp/test", post(settings::test_smtp))
        .route("/api/admin/preview/test", post(preview::test_provider))
        .route("/api/admin/billing", get(billing::get).put(billing::update))
        .route("/api/admin/users/{id}/subscription", put(billing::grant))
        .route("/api/admin/users", get(users::list))
        .route("/api/admin/users/{id}", get(users::detail).delete(users::delete_user))
        .route("/api/admin/users/{id}/disable", post(users::set_disabled))
        .route("/api/admin/users/{id}/reset-password", post(users::reset_password))
        .route("/api/admin/users/{id}/sign-out", post(users::sign_out))
        .route("/api/admin/users/{id}/policy", put(users::update_policy))
        .route("/api/admin/users/{id}/shares", delete(users::revoke_shares))
        .route(
            "/api/admin/users/{id}/devices/{device_id}",
            delete(users::remove_device),
        )
        .route(
            "/api/admin/users/{id}/backends/{backend_id}",
            delete(users::remove_backend),
        )
        .route(
            "/api/admin/users/{id}/items/{item_id}",
            delete(users::remove_item),
        )
        .route(
            "/api/admin/invites",
            get(invites::list).post(invites::create),
        )
        .route("/api/admin/invites/{code}", delete(invites::delete))
        .route("/api/admin/shares", get(shares::list))
        .route("/api/admin/shares/{code}", delete(shares::delete))
        .route("/api/admin/shares/{code}/restore", post(reports::restore_share))
        .route("/api/admin/reports", get(reports::list))
        .route("/api/admin/transfers", get(dashboard::transfers))
        .route("/api/admin/reports/{id}/resolve", post(reports::resolve))
        .route("/api/admin/blocked-content", get(reports::blocked))
        .route("/api/admin/blocked-content/{hash}", delete(reports::unblock))
}

pub(crate) fn internal_err(err: impl std::fmt::Display) -> ApiError {
    tracing::error!("admin internal error: {err}");
    (StatusCode::INTERNAL_SERVER_ERROR, err.to_string())
}

pub(crate) fn not_found(what: &str) -> ApiError {
    (StatusCode::NOT_FOUND, format!("{what} not found"))
}

/// Enables forwarding headers from a private socket peer that is a trusted proxy.
#[derive(Clone, Copy)]
pub struct TrustProxy(pub bool);

fn trusted_proxy(parts: &Parts) -> bool {
    parts.extensions.get::<TrustProxy>().is_some_and(|trust| trust.0)
        && parts.extensions.get::<ConnectInfo<SocketAddr>>()
            .is_some_and(|peer| crate::policy::is_restricted_ip(peer.0.ip().to_canonical()))
}

pub(super) struct ProxyHttps(pub bool);

impl<S: Send + Sync> FromRequestParts<S> for ProxyHttps {
    type Rejection = Infallible;

    async fn from_request_parts(parts: &mut Parts, _state: &S) -> Result<Self, Self::Rejection> {
        Ok(Self(trusted_proxy(parts) && parts.headers.get("x-forwarded-proto")
            .and_then(|v| v.to_str().ok()).is_some_and(|value| value.eq_ignore_ascii_case("https"))))
    }
}

/// Client address for rate limiting and the audit log.
#[derive(Debug, Clone)]
pub struct ClientIp(pub String);

impl<S: Send + Sync> FromRequestParts<S> for ClientIp {
    type Rejection = Infallible;

    async fn from_request_parts(parts: &mut Parts, _state: &S) -> Result<Self, Self::Rejection> {
        let Some(peer) = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|ConnectInfo(addr)| addr.ip().to_canonical())
        else {
            return Ok(Self("unknown".to_string()));
        };
        if trusted_proxy(parts)
            && let Some(ip) = forwarded_client_ip(&parts.headers)
        {
            return Ok(Self(ip.to_canonical().to_string()));
        }
        Ok(Self(peer.to_string()))
    }
}

/// The client address reported by the trusted proxy in front of the server.
///
/// Proxies append the address they saw to `X-Forwarded-For` (nginx
/// `$proxy_add_x_forwarded_for`, Caddy, Traefik), so only the last entry comes
/// from the proxy; everything before it is whatever the client sent and can be
/// forged. `X-Real-IP` is used only when no `X-Forwarded-For` is present,
/// because proxies that don't set it (Caddy) pass the client's value through.
fn forwarded_client_ip(headers: &axum::http::HeaderMap) -> Option<IpAddr> {
    let parse = |value: &str| {
        let value = value.trim();
        value
            .parse::<IpAddr>()
            .ok()
            .or_else(|| value.parse::<SocketAddr>().ok().map(|addr| addr.ip()))
    };
    let last_forwarded = headers
        .get_all("x-forwarded-for")
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(str::trim)
        .rfind(|v| !v.is_empty());
    match last_forwarded {
        Some(value) => parse(value),
        None => headers
            .get("x-real-ip")
            .and_then(|v| v.to_str().ok())
            .and_then(parse),
    }
}

/// Append an admin action to the audit log; failures are logged, never surfaced.
pub(crate) fn audit(
    state: &AppState,
    session: &AdminSession,
    action: &str,
    target: Option<&str>,
    detail: Option<&str>,
) {
    if let Err(err) = state
        .db
        .record_audit(&session.actor, action, target, detail, Some(&session.ip))
    {
        tracing::warn!("failed to write admin audit entry: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::forwarded_client_ip;
    use axum::http::{HeaderMap, HeaderValue};

    fn headers(pairs: &[(&'static str, &'static str)]) -> HeaderMap {
        let mut map = HeaderMap::new();
        for (name, value) in pairs {
            map.append(*name, HeaderValue::from_static(value));
        }
        map
    }

    fn ip(pairs: &[(&'static str, &'static str)]) -> Option<String> {
        forwarded_client_ip(&headers(pairs)).map(|ip| ip.to_string())
    }

    #[tokio::test]
    async fn secure_cookie_scheme_requires_a_trusted_socket_peer() {
        use super::{ConnectInfo, FromRequestParts, ProxyHttps, TrustProxy};
        for (trust, peer, expected) in [(false, "127.0.0.1:443", false), (true, "8.8.8.8:443", false), (true, "127.0.0.1:443", true)] {
            let (mut parts, _) = axum::http::Request::builder().header("x-forwarded-proto", "https")
                .body(()).unwrap().into_parts();
            parts.extensions.insert(TrustProxy(trust));
            parts.extensions.insert(ConnectInfo(peer.parse::<std::net::SocketAddr>().unwrap()));
            assert_eq!(ProxyHttps::from_request_parts(&mut parts, &()).await.unwrap().0, expected);
        }
    }

    #[test]
    fn uses_the_entry_the_proxy_appended() {
        // nginx `$proxy_add_x_forwarded_for` keeps whatever the client sent in front.
        assert_eq!(ip(&[("x-forwarded-for", "1.1.1.1, 203.0.113.7")]).as_deref(), Some("203.0.113.7"));
        assert_eq!(ip(&[("x-forwarded-for", "203.0.113.7")]).as_deref(), Some("203.0.113.7"));
        // Repeated headers count as one list.
        assert_eq!(
            ip(&[("x-forwarded-for", "1.1.1.1"), ("x-forwarded-for", "203.0.113.7")]).as_deref(),
            Some("203.0.113.7")
        );
    }

    #[test]
    fn a_forged_real_ip_does_not_override_the_forwarded_chain() {
        assert_eq!(
            ip(&[("x-real-ip", "1.1.1.1"), ("x-forwarded-for", "203.0.113.7")]).as_deref(),
            Some("203.0.113.7")
        );
        assert_eq!(ip(&[("x-real-ip", "203.0.113.7")]).as_deref(), Some("203.0.113.7"));
    }

    #[test]
    fn accepts_ports_and_rejects_garbage() {
        assert_eq!(ip(&[("x-forwarded-for", "203.0.113.7:4431")]).as_deref(), Some("203.0.113.7"));
        assert_eq!(ip(&[("x-forwarded-for", "[2001:db8::1]:443")]).as_deref(), Some("2001:db8::1"));
        // A forged trailing entry can't be told apart from the proxy's, so an
        // unparsable last entry falls back to the socket peer instead of an earlier one.
        assert_eq!(ip(&[("x-forwarded-for", "203.0.113.7, not-an-ip")]), None);
        assert_eq!(ip(&[]), None);
    }
}
