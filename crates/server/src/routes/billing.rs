//! Plans, checkout and usage for signed-in accounts (docs/BILLING.md).
//! Provider callbacks are in `billing_webhooks.rs`.

use std::sync::Arc;

use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use chrono::Utc;
use rand::{distributions::Alphanumeric, Rng};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::internal_err;
use crate::auth::AuthUser;
use crate::billing::{self, alipay, stripe, wechat, Entitlements, Plan, PlanFeatures, PlanLimits};
use crate::db::BillingOrder;
use crate::state::AppState;

type ApiResult<T> = Result<T, (StatusCode, String)>;

/// Orders one account may start per hour.
const MAX_ORDERS_PER_HOUR: u64 = 10;

#[derive(Debug, Serialize)]
pub(super) struct PublicPlan {
    id: String,
    name: String,
    price_cents: u64,
    period_days: u32,
    is_default: bool,
    limits: PlanLimits,
    features: PlanFeatures,
    /// Providers that can sell this plan.
    providers: Vec<&'static str>,
}

#[derive(Debug, Serialize)]
pub(super) struct Usage {
    devices: u64,
    items: u64,
    cloud_bytes: u64,
    owned_teams: u64,
    /// Bytes this month that went through a relay, as clients reported them.
    relay_bytes_this_month: u64,
}

#[derive(Debug, Serialize)]
pub(super) struct BillingOverview {
    enabled: bool,
    currency: String,
    plans: Vec<PublicPlan>,
    current: Entitlements,
    usage: Usage,
    /// The current plan is a Stripe subscription the account can manage.
    can_manage: bool,
}

fn not_found() -> (StatusCode, String) {
    (StatusCode::NOT_FOUND, t!("未开通付费套餐", "Plans aren't available on this server").to_string())
}

fn providers_for(settings: &billing::BillingSettings, plan: &Plan) -> Vec<&'static str> {
    if !plan.sellable() {
        return Vec::new();
    }
    settings
        .providers()
        .into_iter()
        .filter(|p| match *p {
            "stripe" => !plan.stripe_price_id.is_empty(),
            _ => plan.price_cents > 0,
        })
        .collect()
}

pub(super) async fn overview(auth: AuthUser, State(state): State<Arc<AppState>>) -> ApiResult<Json<BillingOverview>> {
    let settings = state.runtime_settings();
    let b = &settings.billing;
    let current = billing::for_user(&state, &auth.user_id).map_err(internal_err)?;
    let db = &state.db;
    let subscription = db.subscription(&auth.user_id).map_err(internal_err)?;
    let usage = Usage {
        devices: db.count_devices(&auth.user_id).map_err(internal_err)?,
        items: db.count_drawer_items(&auth.user_id).map_err(internal_err)?,
        cloud_bytes: db.cloud_bytes(&auth.user_id).map_err(internal_err)?,
        owned_teams: db.count_owned_teams(&auth.user_id).map_err(internal_err)?,
        relay_bytes_this_month: db.relay_usage_this_month(&auth.user_id).map_err(internal_err)?,
    };
    let plans = if b.enabled {
        b.plans
            .iter()
            .map(|p| PublicPlan {
                id: p.id.clone(),
                name: p.name.clone(),
                price_cents: p.price_cents,
                period_days: p.period_days,
                is_default: p.is_default,
                limits: p.limits.clone(),
                features: p.features.clone(),
                providers: providers_for(b, p),
            })
            .collect()
    } else {
        Vec::new()
    };
    let can_manage = b.stripe.ready()
        && subscription.as_ref().is_some_and(|s| s.provider == "stripe" && s.current_period_end > Utc::now());
    Ok(Json(BillingOverview { enabled: b.enabled, currency: b.currency.clone(), plans, current, usage, can_manage }))
}

#[derive(Debug, Deserialize)]
pub(super) struct CheckoutRequest {
    plan_id: String,
    provider: String,
}

#[derive(Debug, Serialize)]
pub(super) struct CheckoutResponse {
    order_id: String,
    /// Page to open in a browser: the provider's, or our WeChat QR page.
    url: String,
}

fn random_key() -> String {
    rand::thread_rng().sample_iter(&Alphanumeric).take(32).map(char::from).collect()
}

fn bad_gateway(err: anyhow::Error) -> (StatusCode, String) {
    tracing::warn!(error = %err, "payment provider request failed");
    (StatusCode::BAD_GATEWAY, t!("支付服务暂时不可用，请稍后再试", "The payment service is unavailable. Try again later").to_string())
}

pub(super) async fn checkout(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(req): Json<CheckoutRequest>,
) -> ApiResult<Json<CheckoutResponse>> {
    let settings = state.runtime_settings();
    let b = &settings.billing;
    if !b.enabled {
        return Err(not_found());
    }
    let plan = b.plan(&req.plan_id).ok_or_else(|| (StatusCode::NOT_FOUND, t!("套餐不存在", "No such plan").to_string()))?;
    let Some(provider) = providers_for(b, plan).into_iter().find(|p| *p == req.provider) else {
        return Err((StatusCode::BAD_REQUEST, t!("该套餐不能用这种方式购买", "This plan can't be bought this way").to_string()));
    };
    if state.db.recent_order_count(&auth.user_id).map_err(internal_err)? >= MAX_ORDERS_PER_HOUR {
        return Err((StatusCode::TOO_MANY_REQUESTS, t!("下单太频繁，请稍后再试", "Too many orders. Try again later").to_string()));
    }
    if provider == "stripe"
        && let Some(sub) = state.db.subscription(&auth.user_id).map_err(internal_err)?
        && sub.provider == "stripe"
        && !sub.canceled
        && sub.current_period_end > Utc::now()
    {
        return Err((StatusCode::CONFLICT, t!("已有自动续费的订阅，请先在「管理订阅」里修改", "You already have a renewing subscription. Change it under Manage subscription").to_string()));
    }
    // 32 hex characters: within WeChat Pay's limit for out_trade_no.
    let order = BillingOrder {
        id: Uuid::new_v4().simple().to_string(),
        user_id: auth.user_id.clone(),
        plan_id: plan.id.clone(),
        provider: provider.to_owned(),
        amount_cents: plan.price_cents,
        currency: if provider == "wechat" { "CNY".into() } else { b.currency.clone() },
        status: "pending".into(),
        provider_ref: None,
        view_key: random_key(),
        created_at: Utc::now(),
        paid_at: None,
    };
    state.db.create_billing_order(&order).map_err(internal_err)?;
    let origin = &b.public_origin;
    let url = match provider {
        "stripe" => {
            let (session, url) = stripe::create_checkout(&state.http, &b.stripe, plan, &order.id, origin).await.map_err(bad_gateway)?;
            state.db.set_order_provider_ref(&order.id, &session).map_err(internal_err)?;
            url
        }
        "alipay" => alipay::page_pay_url(&b.alipay, plan, &order.id, order.amount_cents, origin, Utc::now()).map_err(bad_gateway)?,
        _ => {
            let code = wechat::create_native_order(&state.http, &b.wechat, plan, &order.id, order.amount_cents, origin)
                .await
                .map_err(bad_gateway)?;
            state.db.set_order_provider_ref(&order.id, &code).map_err(internal_err)?;
            format!("{origin}/billing/pay/{}?k={}", order.id, order.view_key)
        }
    };
    Ok(Json(CheckoutResponse { order_id: order.id, url }))
}

#[derive(Debug, Serialize)]
pub(super) struct OrderStatus {
    order_id: String,
    plan_id: String,
    status: String,
}

pub(super) async fn order_status(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<OrderStatus>> {
    match state.db.billing_order(&id).map_err(internal_err)? {
        Some(o) if o.user_id == auth.user_id => Ok(Json(OrderStatus { order_id: o.id, plan_id: o.plan_id, status: o.status })),
        _ => Err((StatusCode::NOT_FOUND, t!("订单不存在", "No such order").to_string())),
    }
}

#[derive(Debug, Serialize)]
pub(super) struct PortalResponse {
    url: String,
}

/// Stripe's Customer Portal for the account's subscription.
pub(super) async fn portal(auth: AuthUser, State(state): State<Arc<AppState>>) -> ApiResult<Json<PortalResponse>> {
    let settings = state.runtime_settings();
    let b = &settings.billing;
    let sub = state.db.subscription(&auth.user_id).map_err(internal_err)?;
    let Some(reference) = sub.filter(|s| s.provider == "stripe").and_then(|s| s.provider_ref) else {
        return Err((StatusCode::NOT_FOUND, t!("没有可管理的订阅", "There's no subscription to manage").to_string()));
    };
    if !b.enabled || !b.stripe.ready() {
        return Err(not_found());
    }
    let url = stripe::portal_url(&state.http, &b.stripe, &reference, &format!("{}/billing/return", b.public_origin))
        .await
        .map_err(bad_gateway)?;
    Ok(Json(PortalResponse { url }))
}
