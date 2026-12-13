//! One-time pickup codes: the owner of a share gets a 6-digit code that a
//! recipient types (in the app or on `/p`) instead of the whole link.

use super::*;
use crate::admin::ClientIp;
use serde::Serialize;

const LIFETIME_MINUTES: i64 = 10;
/// Key of the limiter that counts misses from every address together.
const ALL_CLIENTS: &str = "*";

#[derive(Serialize)]
pub(super) struct PickupCode {
    pickup_code: String,
    expires_in: i64,
}

#[derive(Deserialize)]
pub(super) struct Redeem {
    code: String,
}

#[derive(Serialize)]
pub(super) struct Redeemed {
    share_path: String,
}

pub(super) async fn create_code(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(code): Path<String>,
) -> Result<Response, (StatusCode, String)> {
    let share = state
        .db
        .get_share_link(&code)
        .map_err(internal_err)?
        .filter(|s| s.user_id == auth.user_id)
        .ok_or_else(|| {
            (
                StatusCode::NOT_FOUND,
                t!(
                    "分享链接不存在或已被撤销",
                    "The share link doesn't exist or has been revoked"
                )
                .to_string(),
            )
        })?;
    // `/p` redirects to `/s/{code}` and would drop the link's `#k=` key; six
    // digits can't stand in for it (docs/E2EE.md §4.4).
    let encrypted = state
        .db
        .get_share_link_items(&share.code, &share.item_id)
        .map_err(internal_err)?
        .iter()
        .any(|it| it.encryption.is_some());
    if encrypted {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("加密条目的外链不能生成取件码", "Links to encrypted items can't have a pickup code").to_string(),
        ));
    }
    let pickup_code = state
        .db
        .create_pickup_code(&share.code, Duration::minutes(LIFETIME_MINUTES))
        .map_err(internal_err)?;
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(PickupCode {
            pickup_code,
            expires_in: LIFETIME_MINUTES * 60,
        }),
    )
        .into_response())
}

enum Miss {
    Limited,
    NotFound,
}

/// The share path for a typed code. Every miss counts against the address and
/// against all clients together, since a million codes can be walked through.
fn look_up(state: &AppState, ip: &str, code: &str) -> Result<String, Miss> {
    if state.pickup_misses.is_blocked(ip) || state.pickup_misses_total.is_blocked(ALL_CLIENTS) {
        return Err(Miss::Limited);
    }
    let digits: String = code.chars().filter(|c| !c.is_whitespace()).collect();
    let found = (digits.len() == 6 && digits.bytes().all(|b| b.is_ascii_digit()))
        .then(|| state.db.redeem_pickup_code(&digits))
        .transpose()
        .unwrap_or_else(|err| {
            tracing::warn!("pickup code lookup failed: {err}");
            None
        })
        .flatten();
    match found {
        Some(share) => Ok(format!("/s/{share}")),
        None => {
            state.pickup_misses.record_failure(ip);
            state.pickup_misses_total.record_failure(ALL_CLIENTS);
            Err(Miss::NotFound)
        }
    }
}

fn miss_message(miss: &Miss) -> (StatusCode, &'static str) {
    match miss {
        Miss::Limited => (
            StatusCode::TOO_MANY_REQUESTS,
            t!(
                "尝试次数过多，请稍后再试",
                "Too many attempts. Try again later."
            ),
        ),
        Miss::NotFound => (
            StatusCode::NOT_FOUND,
            t!(
                "取件码不存在、已过期或已被使用",
                "That pickup code doesn't exist, has expired or was already used"
            ),
        ),
    }
}

pub(super) async fn redeem(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Json(req): Json<Redeem>,
) -> Result<Response, (StatusCode, String)> {
    match look_up(&state, &ip, &req.code) {
        Ok(share_path) => Ok((
            [(header::CACHE_CONTROL, "no-store")],
            Json(Redeemed { share_path }),
        )
            .into_response()),
        Err(miss) => {
            let (status, text) = miss_message(&miss);
            Err((status, text.to_string()))
        }
    }
}

pub(super) async fn page() -> Response {
    render_page(StatusCode::OK, None)
}

pub(super) async fn submit_page(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    axum::Form(req): axum::Form<Redeem>,
) -> Response {
    match look_up(&state, &ip, &req.code) {
        Ok(share_path) => (
            StatusCode::SEE_OTHER,
            [
                (header::LOCATION, share_path.as_str()),
                (header::CACHE_CONTROL, "no-store"),
            ],
        )
            .into_response(),
        Err(miss) => {
            let (status, text) = miss_message(&miss);
            render_page(status, Some(text))
        }
    }
}

/// A form without scripts: posting it redirects to the share page.
fn render_page(status: StatusCode, error: Option<&str>) -> Response {
    let error = error
        .map(|e| format!("<p class=\"error\" role=\"alert\">{}</p>", html_escape(e)))
        .unwrap_or_default();
    let html = format!(
        r#"<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>{title}</title>
<style>
:root {{ color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }}
body {{ margin: 0; min-height: 100vh; display: grid; place-items: center; background: Canvas; color: CanvasText; }}
main {{ width: min(360px, 90vw); text-align: center; }}
h1 {{ font-size: 22px; margin: 0 0 8px; }}
p {{ margin: 0 0 20px; opacity: .75; font-size: 14px; line-height: 1.5; }}
input {{ width: 100%; box-sizing: border-box; font-size: 32px; letter-spacing: 8px; text-align: center; padding: 12px; border-radius: 12px; border: 1px solid #8886; background: transparent; color: inherit; }}
button {{ margin-top: 14px; width: 100%; padding: 12px; font-size: 16px; border: 0; border-radius: 12px; background: #0a84ff; color: #fff; cursor: pointer; }}
.error {{ color: #e5484d; opacity: 1; margin-top: 14px; }}
</style>
</head>
<body>
<main>
<h1>{title}</h1>
<p>{hint}</p>
<form method="post" action="/p">
<input name="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]{{6,7}}" maxlength="7" required autofocus aria-label="{title}">
<button type="submit">{open}</button>
</form>
{error}
</main>
</body>
</html>"#,
        lang = crate::i18n::current().html_tag(),
        title = t!("输入取件码", "Enter pickup code"),
        hint = t!(
            "输入对方给你的 6 位取件码。每个取件码 10 分钟内有效，只能用一次。",
            "Enter the 6-digit code you were given. Each code works once, within 10 minutes."
        ),
        open = t!("打开", "Open"),
    );
    (
        status,
        [
            (header::VARY, "Accept-Language"),
            (header::CACHE_CONTROL, "no-store"),
            (header::CONTENT_SECURITY_POLICY, "default-src 'none'; style-src 'unsafe-inline'; script-src 'none'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"),
            (header::REFERRER_POLICY, "no-referrer"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        ],
        Html(html),
    )
        .into_response()
}

fn html_escape(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}
