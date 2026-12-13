//! Plans, payment providers and subscriptions in the admin console.
//! Changing any of them needs a super administrator: they decide what
//! people pay and hold the providers' keys.

use std::sync::Arc;

use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use super::{audit, internal_err, ApiResult, AdminSession};
use crate::billing::{config::SanitizedBilling, BillingSettings};
use crate::db::{BillingOrder, SubscriptionRow};
use crate::state::AppState;

#[derive(Debug, Serialize)]
pub(super) struct BillingAdminView {
    settings: SanitizedBilling,
    subscriptions: Vec<SubscriptionRow>,
    orders: Vec<BillingOrder>,
    /// Callback addresses to register with each provider.
    webhooks: Vec<(&'static str, String)>,
}

fn view(state: &AppState) -> ApiResult<BillingAdminView> {
    let billing = state.runtime_settings().billing;
    let origin = &billing.public_origin;
    let webhooks = if origin.is_empty() {
        Vec::new()
    } else {
        ["stripe", "alipay", "wechat"].map(|p| (p, format!("{origin}/api/billing/webhooks/{p}"))).into()
    };
    Ok(BillingAdminView {
        settings: billing.sanitized(),
        subscriptions: state.db.list_subscriptions().map_err(internal_err)?,
        orders: state.db.recent_billing_orders(100).map_err(internal_err)?,
        webhooks,
    })
}

pub(super) async fn get(_admin: AdminSession, State(state): State<Arc<AppState>>) -> ApiResult<Json<BillingAdminView>> {
    Ok(Json(view(&state)?))
}

pub(super) async fn update(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Json(input): Json<BillingSettings>,
) -> ApiResult<Json<BillingAdminView>> {
    admin.require_super()?;
    let _guard = state.settings_update.lock().await;
    let mut next = state.runtime_settings();
    next.billing = next.billing.merged(input).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    state.apply_and_persist_settings(next).map_err(internal_err)?;
    audit(&state, &admin, "billing.update", None, None);
    state.broadcast_all(protocol::WsEvent::ConfigChanged);
    Ok(Json(view(&state)?))
}

#[derive(Debug, Deserialize)]
pub(super) struct GrantRequest {
    /// None removes the subscription (back to the default plan).
    plan_id: Option<String>,
    until: Option<DateTime<Utc>>,
}

/// Puts a user on a plan by hand (a refund, a trial, an invoice paid offline).
pub(super) async fn grant(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Path(user_id): Path<String>,
    Json(req): Json<GrantRequest>,
) -> ApiResult<StatusCode> {
    admin.require_super()?;
    if state.db.find_user_by_id(&user_id).map_err(internal_err)?.is_none() {
        return Err((StatusCode::NOT_FOUND, t!("用户不存在", "User not found").to_string()));
    }
    let billing = state.runtime_settings().billing;
    let grant = match (req.plan_id.as_deref(), req.until) {
        (None, _) => None,
        (Some(plan), Some(until)) if billing.plan(plan).is_some() && until > Utc::now() => Some((plan, until)),
        _ => return Err((StatusCode::BAD_REQUEST, t!("请选择现有套餐和未来的到期时间", "Pick an existing plan and an end date in the future").to_string())),
    };
    state.db.set_subscription(&user_id, grant).map_err(internal_err)?;
    let detail = grant.map(|(plan, until)| format!("{plan} until {}", until.to_rfc3339()));
    audit(&state, &admin, "billing.grant", Some(&user_id), detail.as_deref());
    state.broadcast_user(&user_id, protocol::WsEvent::ConfigChanged);
    Ok(StatusCode::NO_CONTENT)
}
