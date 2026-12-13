//! Abuse report queue: dismiss reports, take shares down, block content.

use std::sync::Arc;

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};

use super::{audit, internal_err, not_found, AdminSession, ApiResult};
use crate::db::{BlockedContentRow, ShareReportRow};
use crate::state::AppState;

#[derive(Debug, Deserialize)]
pub(super) struct ReportQuery {
    #[serde(default)]
    status: Option<String>,
}

pub(super) async fn list(
    _admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Query(q): Query<ReportQuery>,
) -> ApiResult<Json<Vec<ShareReportRow>>> {
    let status = q.status.as_deref().filter(|s| !s.is_empty());
    Ok(Json(state.db.list_share_reports(status).map_err(internal_err)?))
}

#[derive(Debug, Deserialize)]
pub(super) struct ResolveRequest {
    action: String,
    /// With `takedown`, also block the shared bytes for every user.
    #[serde(default)]
    block_content: bool,
    #[serde(default)]
    delete_items: bool,
    #[serde(default)]
    disable_user: bool,
}

#[derive(Debug, Serialize)]
pub(super) struct ResolveResponse {
    resolved: usize,
    blocked_hashes: usize,
}

/// Resolves every open report on the reported share at once.
pub(super) async fn resolve(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<ResolveRequest>,
) -> ApiResult<Json<ResolveResponse>> {
    let takedown = match req.action.as_str() {
        "takedown" => true,
        "dismiss" => false,
        _ => {
            return Err((
                StatusCode::BAD_REQUEST,
                t!("未知的处理方式", "Unknown action").to_string(),
            ))
        }
    };
    let code = state
        .db
        .share_report_code(&id)
        .map_err(internal_err)?
        .ok_or_else(|| not_found("report"))?;
    let mut blocked_hashes = 0;
    // Dismissing undoes an automatic takedown, but never an admin's own.
    if !takedown && !state.db.share_has_actioned_reports(&code).map_err(internal_err)? {
        state.db.set_share_taken_down(&code, false).map_err(internal_err)?;
    }
    if takedown {
        // The share may already be deleted; its reports are still closed.
        state.db.set_share_taken_down(&code, true).map_err(internal_err)?;
        if req.block_content {
            blocked_hashes = state.db.block_share_content(&code, &admin.actor, &id).map_err(internal_err)?;
        }
        if req.delete_items || req.disable_user {
            if let Some(share) = state.db.get_share_link(&code).map_err(internal_err)? {
                if req.disable_user && state.db.set_user_disabled(&share.user_id, true).map_err(internal_err)? {
                    state.disconnect_user(&share.user_id);
                    audit(&state, &admin, "user.disable", Some(&share.user_id), Some(&code));
                }
                if req.delete_items {
                    let mut items = state.db.get_share_link_items(&code, &share.item_id).map_err(internal_err)?;
                    items.sort_by_key(|item| item.id == share.item_id);
                    for item in items {
                        if state.delete_drawer_item(&item.user_id, &item.id).await.map_err(internal_err)? {
                            audit(&state, &admin, "item.remove", Some(&item.id), Some(&code));
                        }
                    }
                }
            }
        }
    }
    let status = if takedown { "actioned" } else { "dismissed" };
    let resolved = state
        .db
        .resolve_share_reports(&code, status, &admin.actor)
        .map_err(internal_err)?;
    let detail = format!("reports={resolved} blocked_hashes={blocked_hashes}");
    let action = if takedown { "share.takedown" } else { "report.dismiss" };
    audit(&state, &admin, action, Some(&code), Some(&detail));
    Ok(Json(ResolveResponse { resolved, blocked_hashes }))
}

pub(super) async fn restore_share(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Path(code): Path<String>,
) -> ApiResult<StatusCode> {
    if !state.db.set_share_taken_down(&code, false).map_err(internal_err)? {
        return Err(not_found("share link"));
    }
    audit(&state, &admin, "share.restore", Some(&code), None);
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn blocked(
    _admin: AdminSession,
    State(state): State<Arc<AppState>>,
) -> ApiResult<Json<Vec<BlockedContentRow>>> {
    Ok(Json(state.db.list_blocked_content().map_err(internal_err)?))
}

pub(super) async fn unblock(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Path(hash): Path<String>,
) -> ApiResult<StatusCode> {
    if !state.db.unblock_content(&hash).map_err(internal_err)? {
        return Err(not_found("blocked content"));
    }
    audit(&state, &admin, "content.unblock", Some(&hash), None);
    Ok(StatusCode::NO_CONTENT)
}
