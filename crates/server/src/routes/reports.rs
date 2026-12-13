//! `POST /api/s/{code}/report`: anyone holding a share link can report it.

use std::sync::Arc;

use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use sha2::{Digest, Sha256};

use super::{find_public_share, internal_err};
use crate::admin::ClientIp;
use crate::db::ReportFiled;
use crate::settings::is_valid_email;
use crate::state::AppState;

/// Report categories, stored as strings so new ones never break old rows.
pub(crate) const REPORT_REASONS: [&str; 6] = ["copyright", "malware", "phishing", "illegal", "privacy", "other"];
const MAX_DETAIL_CHARS: usize = 2000;
const MAX_CONTACT_CHARS: usize = 254;

#[derive(Debug, Deserialize)]
pub(super) struct ReportRequest {
    reason: String,
    #[serde(default)]
    detail: Option<String>,
    #[serde(default)]
    contact: Option<String>,
}

fn bad_request(message: &str) -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, message.to_string())
}

fn trimmed(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|v| !v.is_empty())
}

/// Takes the share offline once enough different reporters have open
/// reports on it. The reports stay open for an admin to confirm or dismiss.
fn auto_takedown(state: &AppState, code: &str) -> Result<(), (StatusCode, String)> {
    let Some(threshold) = state.runtime_settings().share_policy.auto_takedown_reports else {
        return Ok(());
    };
    let reporters = state.db.open_reporters(code).map_err(internal_err)?;
    if reporters < threshold || state.db.share_removed(code).map_err(internal_err)? {
        return Ok(());
    }
    state.db.set_share_taken_down(code, true).map_err(internal_err)?;
    let detail = format!("reporters={reporters}");
    if let Err(err) = state.db.record_audit("system", "share.auto_takedown", Some(code), Some(&detail), None) {
        tracing::warn!("failed to write audit entry: {err}");
    }
    tracing::warn!(share = %code, reporters, "share taken down automatically after reports");
    Ok(())
}

pub(super) async fn report_share(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(req): Json<ReportRequest>,
) -> Result<StatusCode, (StatusCode, String)> {
    let network = crate::db::client_network(&ip);
    if state.share_reports.is_blocked(&network) {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            t!("举报过于频繁，请稍后再试", "Too many reports. Try again later").to_string(),
        ));
    }
    if !REPORT_REASONS.contains(&req.reason.as_str()) {
        return Err(bad_request(t!("请选择举报原因", "Choose a reason for the report")));
    }
    let detail = trimmed(req.detail.as_deref());
    if detail.is_some_and(|d| d.chars().count() > MAX_DETAIL_CHARS) {
        return Err(bad_request(t!("补充说明最多 2000 个字", "The details can be at most 2000 characters")));
    }
    let contact = trimmed(req.contact.as_deref());
    if contact.is_some_and(|c| c.len() > MAX_CONTACT_CHARS || !is_valid_email(c)) {
        return Err(bad_request(t!("联系邮箱格式不正确", "The contact email address isn't valid")));
    }
    // Taken-down shares can still be reported: the report is then a no-op.
    let share = find_public_share(&state, &ip, &code)?;
    // Only a hash of the address is kept, to stop one reporter stacking reports.
    let reporter = hex::encode(Sha256::digest(format!("dropdrawer-report:{network}").as_bytes()));
    match state
        .db
        .file_share_report(&share.code, &req.reason, detail, contact, &reporter)
        .map_err(internal_err)?
    {
        ReportFiled::Stored => {
            state.share_reports.record_failure(&network);
            tracing::info!(share = %share.code, reason = %req.reason, "share reported");
            auto_takedown(&state, &share.code)?;
        }
        ReportFiled::Duplicate => {}
        ReportFiled::QueueFull => {
            return Err((
                StatusCode::TOO_MANY_REQUESTS,
                t!("举报处理队列已满，请稍后再试", "The report queue is full. Try again later").to_string(),
            ));
        }
    }
    Ok(StatusCode::ACCEPTED)
}
