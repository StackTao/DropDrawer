//! `POST /api/telemetry/transfers` and the token-protected `GET /metrics`.

use std::sync::Arc;

use axum::{
    extract::State,
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use protocol::TransferReportBatch;
use sha2::{Digest, Sha256};

use super::internal_err;
use crate::auth::AuthUser;
use crate::state::AppState;
use crate::telemetry::{validate, MAX_BATCH};

pub(super) async fn report_transfers(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(batch): Json<TransferReportBatch>,
) -> Result<StatusCode, (StatusCode, String)> {
    if batch.reports.len() > MAX_BATCH {
        return Err((StatusCode::PAYLOAD_TOO_LARGE, format!("at most {MAX_BATCH} reports per request")));
    }
    if batch.reports.is_empty() {
        return Ok(StatusCode::NO_CONTENT);
    }
    if state.telemetry_reports.is_blocked(&auth.user_id) {
        return Err((StatusCode::TOO_MANY_REQUESTS, "too many transfer reports".to_string()));
    }
    if let Some((index, reason)) = batch
        .reports
        .iter()
        .enumerate()
        .find_map(|(i, r)| validate(r).err().map(|e| (i, e)))
    {
        return Err((StatusCode::BAD_REQUEST, format!("report {index}: invalid {reason:?}")));
    }
    state.telemetry_reports.record_failure(&auth.user_id);
    for report in &batch.reports {
        state.transfer_metrics.record(report);
    }
    state.db.record_transfers(&batch.reports).map_err(internal_err)?;
    if state.metered_relay.get().is_some() {
        // The relay's authenticated packet counters are authoritative.
        return Ok(StatusCode::NO_CONTENT);
    }
    // Relay traffic per account, counted once (by the sender) for plan usage.
    let relayed: u64 = batch
        .reports
        .iter()
        .filter(|r| r.direction == "send" && r.outcome == "ok")
        .map(|r| r.relay_bytes.unwrap_or(if r.path == "p2p_relay" { r.bytes } else { 0 }))
        .fold(0, u64::saturating_add);
    state.db.add_relay_usage(&auth.user_id, relayed).map_err(internal_err)?;
    Ok(StatusCode::NO_CONTENT)
}

/// Prometheus scrape endpoint. Exists only when `DROPDRAWER_METRICS_TOKEN`
/// is set, and requires it as a bearer token.
pub(super) async fn metrics(State(state): State<Arc<AppState>>, headers: HeaderMap) -> Response {
    let Some(expected) = state.metrics_token() else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let provided = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    // Compare digests so the comparison time doesn't depend on the token.
    if Sha256::digest(provided.as_bytes()) != Sha256::digest(expected.as_bytes()) {
        return (StatusCode::UNAUTHORIZED, [(header::WWW_AUTHENTICATE, "Bearer")]).into_response();
    }
    let open = state.connections.iter().filter(|e| !e.value().is_closed()).count();
    (
        [
            (header::CONTENT_TYPE, "text/plain; version=0.0.4; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        state.transfer_metrics.render(open),
    )
        .into_response()
}
