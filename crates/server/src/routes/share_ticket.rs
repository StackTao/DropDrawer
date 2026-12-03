//! Short-lived download tickets for passcode-protected public shares.
//!
//! A download starts as a browser navigation, which cannot carry a header, so
//! the page trades the passcode (sent in a request body) for a ticket and puts
//! only the ticket in the download URL. Older clients may still supply a
//! passcode in the initial share-page URL or via the legacy API query.

use super::*;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, Mac};
use sha2::Sha256;

type HmacSha256 = Hmac<Sha256>;

/// How long a ticket opens its share.
const TICKET_TTL_SECS: i64 = 10 * 60;
/// Domain separation from every other use of the signing secret.
const TICKET_CONTEXT: &[u8] = b"dropdrawer-share-ticket\0";

/// Header the share page uses to send a passcode with a metadata request.
pub(super) const PASSCODE_HEADER: &str = "x-share-passcode";

fn ticket_mac(secret: &str, code: &str, expires: i64) -> HmacSha256 {
    let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).expect("HMAC accepts any key length");
    mac.update(TICKET_CONTEXT);
    mac.update(code.as_bytes());
    mac.update(b"\0");
    mac.update(expires.to_string().as_bytes());
    mac
}

/// Signs a ticket for share `code` that expires `TICKET_TTL_SECS` after `now`.
pub(super) fn sign_ticket(secret: &str, code: &str, now: i64) -> String {
    let expires = now + TICKET_TTL_SECS;
    let tag = ticket_mac(secret, code, expires).finalize().into_bytes();
    format!("{expires}.{}", URL_SAFE_NO_PAD.encode(tag))
}

/// Whether `ticket` was signed for share `code` and has not expired at `now`.
pub(super) fn verify_ticket(secret: &str, code: &str, ticket: &str, now: i64) -> bool {
    let Some((expires, tag)) = ticket.split_once('.') else {
        return false;
    };
    let (Ok(expires), Ok(tag)) = (expires.parse::<i64>(), URL_SAFE_NO_PAD.decode(tag)) else {
        return false;
    };
    expires > now && ticket_mac(secret, code, expires).verify_slice(&tag).is_ok()
}

/// The passcode a metadata request carries: the percent-encoded header (so
/// any passcode fits in a header value), or the query string that older share
/// pages used.
pub(super) fn request_passcode<'a>(
    headers: &'a axum::http::HeaderMap,
    query: Option<&'a str>,
) -> Option<std::borrow::Cow<'a, str>> {
    match headers.get(PASSCODE_HEADER) {
        Some(value) => value
            .to_str()
            .ok()
            .and_then(|encoded| urlencoding::decode(encoded).ok()),
        None => query.map(std::borrow::Cow::Borrowed),
    }
}

#[derive(Debug, Deserialize)]
pub(super) struct TicketRequest {
    #[serde(default)]
    passcode: Option<String>,
}

/// Trades a share's passcode for a download ticket. Wrong passcodes count
/// against the same per-share limit as every other passcode check.
pub(super) async fn create_share_ticket(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(request): Json<TicketRequest>,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;
    validate_share_access(&state, &share, request.passcode.as_deref(), false).await?;
    let ticket = sign_ticket(&state.jwt_secret, &share.code, Utc::now().timestamp());
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(serde_json::json!({ "ticket": ticket }))))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SECRET: &str = "test-secret";

    #[test]
    fn tickets_open_only_their_share_until_they_expire() {
        let ticket = sign_ticket(SECRET, "abcdefghijkl", 1_000);
        assert!(verify_ticket(SECRET, "abcdefghijkl", &ticket, 1_000));
        assert!(verify_ticket(SECRET, "abcdefghijkl", &ticket, 1_000 + TICKET_TTL_SECS - 1));
        assert!(!verify_ticket(SECRET, "abcdefghijkl", &ticket, 1_000 + TICKET_TTL_SECS));
        assert!(!verify_ticket(SECRET, "otheroneabcd", &ticket, 1_000));
        assert!(!verify_ticket("other-secret", "abcdefghijkl", &ticket, 1_000));
    }

    #[test]
    fn tampered_or_malformed_tickets_are_rejected() {
        let ticket = sign_ticket(SECRET, "abcdefghijkl", 1_000);
        let (_, tag) = ticket.split_once('.').unwrap();
        let extended = format!("{}.{tag}", 1_000 + TICKET_TTL_SECS * 100);
        assert!(!verify_ticket(SECRET, "abcdefghijkl", &extended, 1_000));
        for bad in ["", ".", "123", "abc.def", "99999999999.!!!"] {
            assert!(!verify_ticket(SECRET, "abcdefghijkl", bad, 1_000), "{bad}");
        }
    }

    #[test]
    fn header_passcodes_are_percent_decoded_and_win_over_the_query() {
        let mut headers = axum::http::HeaderMap::new();
        assert_eq!(request_passcode(&headers, Some("q")).as_deref(), Some("q"));
        assert_eq!(request_passcode(&headers, None), None);
        headers.insert(PASSCODE_HEADER, "%E6%8F%90%E5%8F%96 1".parse().unwrap());
        assert_eq!(request_passcode(&headers, Some("q")).as_deref(), Some("提取 1"));
    }
}
