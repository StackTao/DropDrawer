//! Branded share pages for teams (#25, docs/TEAMS.md §12).
//!
//! A team whose owner's plan includes `brand_page` (every team when billing
//! is off) can give its share pages a name, two colors, a logo and a custom
//! domain. Every value is checked here so the share page can inline it:
//! colors are `#rrggbb`, the name is HTML-escaped, logos are PNG, JPEG or
//! WebP (never SVG, which could carry script).
//!
//! On a custom domain the server answers only for that team's shares and
//! the few routes their page uses; everything else is 404, so the domain
//! can't be used to reach the app, the admin console or other shares.

use std::collections::HashMap;

use axum::{
    extract::{Request, State},
    http::{header, StatusCode},
    middleware::Next,
    response::{IntoResponse, Response},
};
use std::sync::Arc;

use crate::db::TeamBranding;
use crate::preview_providers::host_matches;
use crate::state::AppState;

pub const MAX_LOGO_BYTES: usize = 256 * 1024;
pub const MAX_NAME_CHARS: usize = 40;

/// A color or domain that doesn't have the accepted shape.
#[derive(Debug, PartialEq, Eq)]
pub struct Invalid;

/// `#rrggbb` in lower case, or None for an empty input.
pub fn color(raw: Option<&str>) -> Result<Option<String>, Invalid> {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let hex = raw.strip_prefix('#').ok_or(Invalid)?;
    if hex.len() == 6 && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        Ok(Some(format!("#{}", hex.to_ascii_lowercase())))
    } else {
        Err(Invalid)
    }
}

/// A bare host name such as `files.example.com`, or None for an empty input.
pub fn domain(raw: Option<&str>) -> Result<Option<String>, Invalid> {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let host = raw.trim_end_matches('.').to_ascii_lowercase();
    let labels_ok = host.split('.').all(|label| {
        (1..=63).contains(&label.len())
            && label.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            && !label.starts_with('-')
            && !label.ends_with('-')
    });
    let has_letter_tld = host.rsplit('.').next().is_some_and(|tld| tld.bytes().any(|b| b.is_ascii_lowercase()));
    if host.len() <= 253 && host.contains('.') && labels_ok && has_letter_tld {
        Ok(Some(host))
    } else {
        Err(Invalid)
    }
}

/// The image type of a logo, from its first bytes.
pub fn logo_type(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        Some("image/jpeg")
    } else if bytes.len() > 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// Whether the team's owner may brand its pages now.
pub fn allowed(state: &AppState, team: &str) -> bool {
    crate::billing::for_team(state, team).map(|e| e.brand_page).unwrap_or(false)
}

/// The branding a share page shows, if its item is in a branded team.
pub fn for_share(state: &AppState, code: &str) -> Option<TeamBranding> {
    let team = state.db.share_team(code).ok()??;
    let brand = state.db.team_branding(&team).ok()??;
    (allowed(state, &team) && is_set(&brand)).then_some(brand)
}

fn is_set(b: &TeamBranding) -> bool {
    !b.display_name.is_empty() || b.has_logo || b.accent_color.is_some() || b.background_color.is_some()
}

fn escape(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&#39;")
}

/// Values substituted into the share page: brand text, logo URL, extra CSS.
pub struct PageBrand {
    pub name: Option<String>,
    pub logo_url: Option<String>,
    pub css: String,
}

pub fn page_brand(brand: Option<&TeamBranding>) -> PageBrand {
    let Some(b) = brand else {
        return PageBrand { name: None, logo_url: None, css: String::new() };
    };
    let mut css = String::new();
    // Both colors passed `color()` when saved: `#` and six hex digits.
    if let Some(accent) = b.accent_color.as_deref().filter(|c| color(Some(c)).is_ok()) {
        css.push_str(&format!(
            ":root{{--launch:{accent};--focus:{accent}}} button,a.btn{{background:{accent};color:#fff}} "
        ));
    }
    if let Some(bg) = b.background_color.as_deref().filter(|c| color(Some(c)).is_ok()) {
        css.push_str(&format!(":root{{--top:{bg}}} "));
    }
    PageBrand {
        name: (!b.display_name.is_empty()).then(|| escape(&b.display_name)),
        logo_url: b.has_logo.then(|| {
            format!("/api/branding/{}/logo?v={}", urlencoding::encode(&b.team_id), urlencoding::encode(&b.version))
        }),
        css,
    }
}

// ---- Custom domains ----------------------------------------------------------

pub fn forget_domains(state: &AppState) {
    *state.brand_domains.write().unwrap_or_else(|p| p.into_inner()) = None;
}

fn team_for_host(state: &AppState, host: &str) -> Option<String> {
    let host = host.rsplit_once(':').map_or(host, |(h, port)| if port.bytes().all(|b| b.is_ascii_digit()) { h } else { host });
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if let Some(map) = state.brand_domains.read().unwrap_or_else(|p| p.into_inner()).as_ref() {
        return map.get(&host).cloned();
    }
    let map: HashMap<String, String> = state.db.branding_domains().unwrap_or_default().into_iter().collect();
    let team = map.get(&host).cloned();
    *state.brand_domains.write().unwrap_or_else(|p| p.into_inner()) = Some(map);
    team
}

/// The share code a share-page route is about: `/s/{code}` and `/api/s/{code}/…`.
fn share_code(path: &str) -> Option<&str> {
    let rest = path.strip_prefix("/s/").or_else(|| path.strip_prefix("/api/s/"))?;
    Some(rest.split('/').next().unwrap_or(rest))
}

/// Routes a branded share page needs besides its own share's.
fn shared_asset(path: &str) -> bool {
    path.starts_with("/api/preview/")
        || path.starts_with("/api/branding/")
        || path.starts_with("/api/share-peer")
        || path == "/admin/assets/logo.svg"
}

pub async fn domain_guard(State(state): State<Arc<AppState>>, request: Request, next: Next) -> Response {
    let host = request.headers().get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or_default().to_owned();
    // The server's own addresses are never team domains.
    let settings = state.runtime_settings();
    let own = [settings.preview.public_origin.as_str(), settings.billing.public_origin.as_str()];
    if host.is_empty() || own.iter().any(|o| !o.is_empty() && host_matches(o, &host)) {
        return next.run(request).await;
    }
    let Some(team) = team_for_host(&state, &host) else {
        return next.run(request).await;
    };
    let path = request.uri().path();
    let ok = match share_code(path) {
        Some(code) => allowed(&state, &team) && state.db.share_team(code).ok().flatten().as_deref() == Some(team.as_str()),
        None => shared_asset(path),
    };
    if ok { next.run(request).await } else { StatusCode::NOT_FOUND.into_response() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colors_domains_and_logos_are_checked() {
        assert_eq!(color(Some(" #1A2b3C ")), Ok(Some("#1a2b3c".into())));
        assert_eq!(color(Some("")), Ok(None));
        for bad in ["1a2b3c", "#1a2b3", "#1a2b3cz", "red", "#fff;}body{", "#12345g"] {
            assert!(color(Some(bad)).is_err(), "{bad}");
        }
        assert_eq!(domain(Some("Files.Example.COM.")), Ok(Some("files.example.com".into())));
        for bad in ["localhost", "example.com/s", "exa mple.com", "-a.example.com", "1.2.3.4", "a..com", "https://x.com"] {
            assert!(domain(Some(bad)).is_err(), "{bad}");
        }
        assert_eq!(logo_type(b"\x89PNG\r\n\x1a\n...."), Some("image/png"));
        assert_eq!(logo_type(&[0xff, 0xd8, 0xff, 0xe0]), Some("image/jpeg"));
        assert_eq!(logo_type(b"RIFF\0\0\0\0WEBPVP8 "), Some("image/webp"));
        assert_eq!(logo_type(b"<svg onload=alert(1)>"), None);
    }

    #[test]
    fn page_values_are_escaped_and_only_valid_colors_are_inlined() {
        let brand = TeamBranding {
            team_id: "t1".into(),
            display_name: "<b>Studio</b> & \"Co\"".into(),
            accent_color: Some("#ff0000".into()),
            background_color: Some("red;} body{display:none".into()),
            has_logo: true,
            version: "2026-12-13T00:00:00+00:00".into(),
            custom_domain: None,
        };
        let page = page_brand(Some(&brand));
        assert_eq!(page.name.as_deref(), Some("&lt;b&gt;Studio&lt;/b&gt; &amp; &quot;Co&quot;"));
        assert!(page.css.contains("--launch:#ff0000"));
        assert!(!page.css.contains("display:none"));
        assert_eq!(page.logo_url.as_deref(), Some("/api/branding/t1/logo?v=2026-12-13T00%3A00%3A00%2B00%3A00"));
        assert!(page_brand(None).css.is_empty());
    }

    #[test]
    fn only_share_routes_carry_a_code() {
        assert_eq!(share_code("/s/abcdefghijkl"), Some("abcdefghijkl"));
        assert_eq!(share_code("/api/s/abcdefghijkl/visit"), Some("abcdefghijkl"));
        assert_eq!(share_code("/api/drawer/items"), None);
        assert!(shared_asset("/api/preview/viewer.mjs"));
        assert!(!shared_asset("/admin/"));
        assert!(!shared_asset("/api/auth/login"));
    }
}
