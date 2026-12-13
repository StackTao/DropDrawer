//! `/api/teams/{id}/branding` and the public logo (#25, docs/TEAMS.md §12).
//! Members read the branding; admins change it, when the owner's plan
//! includes branded pages.

use super::*;
use crate::access::require_team_role;
use crate::branding;
use crate::db::{BrandingSaved, BrandingUpdate, TeamBranding, TeamRole};
use axum::{body::Bytes, http::HeaderMap};
use serde::Serialize;

#[derive(Serialize)]
pub(super) struct BrandingInfo {
    #[serde(flatten)]
    branding: TeamBranding,
    /// The owner's plan includes branded pages.
    allowed: bool,
    /// Where the logo is served, when there is one.
    logo_url: Option<String>,
}

fn info(state: &AppState, team: &str) -> Result<BrandingInfo, (StatusCode, String)> {
    let branding = state
        .db
        .team_branding(team)
        .map_err(internal_err)?
        .unwrap_or_else(|| TeamBranding { team_id: team.to_owned(), ..Default::default() });
    let logo_url = branding::page_brand(Some(&branding)).logo_url;
    Ok(BrandingInfo { allowed: branding::allowed(state, team), logo_url, branding })
}

fn bad_request(msg: &str) -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, msg.to_owned())
}

fn require_allowed(state: &AppState, team: &str) -> Result<(), (StatusCode, String)> {
    if branding::allowed(state, team) {
        Ok(())
    } else {
        Err((StatusCode::FORBIDDEN, t!("团队所有者的套餐不含品牌页", "The team owner's plan doesn't include branded pages").to_owned()))
    }
}

pub(super) async fn get_branding(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
) -> Result<Json<BrandingInfo>, (StatusCode, String)> {
    require_team_role(&state.db, &team, &auth.user_id, TeamRole::Member)?;
    Ok(Json(info(&state, &team)?))
}

#[derive(Deserialize)]
pub(super) struct BrandingRequest {
    #[serde(default)]
    display_name: String,
    #[serde(default)]
    accent_color: Option<String>,
    #[serde(default)]
    background_color: Option<String>,
    #[serde(default)]
    custom_domain: Option<String>,
}

/// The addresses this server answers on can't become a team's domain.
fn own_host(state: &AppState, headers: &HeaderMap, domain: &str) -> bool {
    let settings = state.runtime_settings();
    let request_host = headers.get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or_default();
    let host_only = |h: &str| h.rsplit_once(':').map_or(h, |(h, _)| h).trim_end_matches('.').to_ascii_lowercase();
    host_only(request_host) == domain
        || [
            settings.preview.public_origin.as_str(),
            settings.billing.public_origin.as_str(),
            settings.preview.interactive_html.preview_origin.as_str(),
        ]
        .iter()
        .any(|origin| !origin.is_empty() && crate::preview_providers::host_matches(origin, domain))
}

pub(super) async fn put_branding(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
    headers: HeaderMap,
    Json(req): Json<BrandingRequest>,
) -> Result<Json<BrandingInfo>, (StatusCode, String)> {
    require_team_role(&state.db, &team, &auth.user_id, TeamRole::Admin)?;
    require_allowed(&state, &team)?;
    let name: String = req.display_name.trim().chars().take(branding::MAX_NAME_CHARS).collect();
    let invalid_color = || bad_request(t!("颜色格式应为 #RRGGBB", "Colors must look like #RRGGBB"));
    let accent = branding::color(req.accent_color.as_deref()).map_err(|_| invalid_color())?;
    let background = branding::color(req.background_color.as_deref()).map_err(|_| invalid_color())?;
    let domain = branding::domain(req.custom_domain.as_deref())
        .map_err(|_| bad_request(t!("自定义域名格式不正确，例如 files.example.com", "Enter a domain such as files.example.com")))?;
    if domain.as_deref().is_some_and(|d| own_host(&state, &headers, d)) {
        return Err(bad_request(t!("不能使用本服务器自己的地址", "You can't use this server's own address")));
    }
    let update = BrandingUpdate {
        display_name: &name,
        accent_color: accent.as_deref(),
        background_color: background.as_deref(),
        custom_domain: domain.as_deref(),
    };
    match state.db.set_team_branding(&team, &auth.user_id, &update).map_err(internal_err)? {
        BrandingSaved::Saved => {}
        BrandingSaved::DomainTaken => {
            return Err((StatusCode::CONFLICT, t!("这个域名已被其他团队使用", "Another team already uses this domain").to_owned()))
        }
    }
    branding::forget_domains(&state);
    Ok(Json(info(&state, &team)?))
}

pub(super) async fn put_logo(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
    body: Bytes,
) -> Result<Json<BrandingInfo>, (StatusCode, String)> {
    require_team_role(&state.db, &team, &auth.user_id, TeamRole::Admin)?;
    require_allowed(&state, &team)?;
    if body.len() > branding::MAX_LOGO_BYTES {
        return Err((StatusCode::PAYLOAD_TOO_LARGE, t!("Logo 不能超过 256 KB", "The logo can't be larger than 256 KB").to_owned()));
    }
    let Some(kind) = branding::logo_type(&body) else {
        return Err(bad_request(t!("Logo 只支持 PNG、JPEG 和 WebP", "Logos must be PNG, JPEG or WebP")));
    };
    state.db.set_team_logo(&team, &auth.user_id, Some((&body, kind))).map_err(internal_err)?;
    Ok(Json(info(&state, &team)?))
}

pub(super) async fn delete_logo(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
) -> Result<Json<BrandingInfo>, (StatusCode, String)> {
    require_team_role(&state.db, &team, &auth.user_id, TeamRole::Admin)?;
    state.db.set_team_logo(&team, &auth.user_id, None).map_err(internal_err)?;
    Ok(Json(info(&state, &team)?))
}

/// Public: the share page shows it. Only while branding is allowed.
pub(super) async fn public_logo(State(state): State<Arc<AppState>>, Path(team): Path<String>) -> Response {
    if !branding::allowed(&state, &team) {
        return StatusCode::NOT_FOUND.into_response();
    }
    match state.db.team_logo(&team) {
        Ok(Some((bytes, kind))) => (
            [
                (header::CONTENT_TYPE, kind),
                (header::CACHE_CONTROL, "public, max-age=86400".to_owned()),
                (header::X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
                (header::CONTENT_SECURITY_POLICY, "default-src 'none'; sandbox".to_owned()),
            ],
            bytes,
        )
            .into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }
}
