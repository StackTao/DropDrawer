//! Payment provider callbacks and the two pages a payer's browser sees.
//!
//! Callbacks are trusted only after their signature checks out; the
//! database then applies each `(provider, event)` once (`complete_billing_order`).
//! A callback we can't apply yet answers with an error so the provider retries.

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::{
    body::Bytes,
    extract::{Path, Query, State},
    http::{header, HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
    Json,
};
use chrono::Utc;
use serde::Deserialize;
use sha2::{Digest, Sha256};

use crate::billing::{alipay, stripe, wechat};
use crate::db::PaymentOutcome;
use crate::state::AppState;

fn period_days(state: &AppState, order_id: &str) -> Option<u32> {
    let order = state.db.billing_order(order_id).ok()??;
    Some(state.runtime_settings().billing.plan(&order.plan_id).map_or(30, |p| p.period_days))
}

/// The order's account sees its new plan right away.
fn applied(state: &AppState, order_id: &str, outcome: anyhow::Result<PaymentOutcome>) -> StatusCode {
    if matches!(outcome, Ok(PaymentOutcome::Applied))
        && let Ok(Some(order)) = state.db.billing_order(order_id)
    {
        state.broadcast_user(&order.user_id, protocol::WsEvent::ConfigChanged);
    }
    outcome_status(outcome)
}

fn outcome_status(outcome: anyhow::Result<PaymentOutcome>) -> StatusCode {
    match outcome {
        Ok(PaymentOutcome::Applied | PaymentOutcome::Duplicate) => StatusCode::OK,
        Ok(PaymentOutcome::Rejected) => StatusCode::CONFLICT,
        Err(err) => {
            tracing::error!(error = %err, "applying a payment failed");
            StatusCode::INTERNAL_SERVER_ERROR
        }
    }
}

fn header<'a>(headers: &'a HeaderMap, name: &str) -> &'a str {
    headers.get(name).and_then(|v| v.to_str().ok()).unwrap_or_default()
}

pub(super) async fn stripe_webhook(State(state): State<Arc<AppState>>, headers: HeaderMap, body: Bytes) -> StatusCode {
    let settings = state.runtime_settings().billing.stripe;
    if !settings.ready() || !stripe::verify_signature(&settings.webhook_secret, header(&headers, "stripe-signature"), &body, Utc::now()) {
        return StatusCode::BAD_REQUEST;
    }
    let Ok(event) = stripe::parse_event(&body) else {
        return StatusCode::BAD_REQUEST;
    };
    match event {
        stripe::StripeEvent::CheckoutCompleted { event_id, order_id, subscription, session, amount, currency } => {
            let Some(days) = period_days(&state, &order_id) else {
                return StatusCode::OK; // Not one of ours (e.g. another integration on the account).
            };
            let outcome = state.db.complete_billing_order("stripe", &event_id, &order_id, amount, Some(&subscription), days, Some((&session, &currency)));
            applied(&state, &order_id, outcome)
        }
        stripe::StripeEvent::Renewal { event_id, subscription, period_end, amount, currency } => {
            outcome_status(state.db.renew_stripe(&event_id, &subscription, period_end, amount, &currency))
        }
        stripe::StripeEvent::Subscription { event_id, subscription, created, cancel_at_period_end, ended } => {
            match state.db.update_provider_subscription("stripe", &event_id, &subscription, created, cancel_at_period_end, ended) {
                // Arrived before checkout completed: Stripe retries later.
                Ok(PaymentOutcome::Rejected) => StatusCode::CONFLICT,
                other => outcome_status(other),
            }
        }
        _ => StatusCode::OK,
    }
}

pub(super) async fn alipay_webhook(State(state): State<Arc<AppState>>, body: Bytes) -> Response {
    let settings = state.runtime_settings().billing.alipay;
    let params: BTreeMap<String, String> = url::form_urlencoded::parse(&body).into_owned().collect();
    if !settings.ready() {
        return (StatusCode::NOT_FOUND, "fail").into_response();
    }
    let status = match alipay::read_notification(&settings, &params) {
        alipay::Notification::Paid(p) => match period_days(&state, &p.order_id) {
            Some(days) => {
                let outcome = state.db.complete_billing_order("alipay", &p.trade_no, &p.order_id, p.amount_cents, Some(&p.trade_no), days, None);
                applied(&state, &p.order_id, outcome)
            }
            None => StatusCode::CONFLICT,
        },
        alipay::Notification::Other => StatusCode::OK,
        alipay::Notification::Invalid => StatusCode::BAD_REQUEST,
    };
    // Alipay stops retrying only on the literal body "success".
    let body = if status == StatusCode::OK { "success" } else { "fail" };
    (status, [(header::CONTENT_TYPE, "text/plain")], body).into_response()
}

pub(super) async fn wechat_webhook(State(state): State<Arc<AppState>>, headers: HeaderMap, body: Bytes) -> Response {
    let settings = state.runtime_settings().billing.wechat;
    if !settings.ready() {
        return fail(StatusCode::NOT_FOUND);
    }
    let h = wechat::NotificationHeaders {
        timestamp: header(&headers, "wechatpay-timestamp"),
        nonce: header(&headers, "wechatpay-nonce"),
        signature: header(&headers, "wechatpay-signature"),
        serial: header(&headers, "wechatpay-serial"),
    };
    let status = match wechat::read_notification(&settings, &h, &body, Utc::now()) {
        wechat::Notification::Paid(p) => match period_days(&state, &p.order_id) {
            Some(days) => {
                let outcome = state.db.complete_billing_order("wechat", &p.event_id, &p.order_id, p.amount_cents, Some(&p.transaction_id), days, None);
                applied(&state, &p.order_id, outcome)
            }
            None => StatusCode::CONFLICT,
        },
        wechat::Notification::Other => StatusCode::OK,
        wechat::Notification::Invalid => StatusCode::BAD_REQUEST,
    };
    if status == StatusCode::OK { StatusCode::NO_CONTENT.into_response() } else { fail(status) }
}

fn fail(status: StatusCode) -> Response {
    (status, Json(serde_json::json!({ "code": "FAIL", "message": "rejected" }))).into_response()
}

// ---- Pages -------------------------------------------------------------------

fn page(title: &str, body: &str, refresh: bool) -> Response {
    let refresh = if refresh { r#"<meta http-equiv="refresh" content="5">"# } else { "" };
    let html = format!(
        r#"<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
{refresh}
<title>{title}</title>
<style>
:root {{ color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }}
body {{ margin: 0; min-height: 100vh; display: grid; place-items: center; background: Canvas; color: CanvasText; }}
main {{ width: min(360px, 90vw); text-align: center; }}
h1 {{ font-size: 22px; margin: 0 0 8px; }}
p {{ margin: 0 0 16px; opacity: .75; font-size: 14px; line-height: 1.5; }}
img {{ width: 240px; height: 240px; border-radius: 12px; background: #fff; }}
</style>
</head>
<body><main><h1>{title}</h1>{body}</main></body>
</html>"#,
        lang = crate::i18n::current().html_tag(),
    );
    (
        [
            (header::VARY, "Accept-Language"),
            (header::CACHE_CONTROL, "no-store"),
            (header::CONTENT_SECURITY_POLICY, "default-src 'none'; style-src 'unsafe-inline'; img-src data:; script-src 'none'; base-uri 'none'; frame-ancestors 'none'"),
            (header::REFERRER_POLICY, "no-referrer"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        ],
        Html(html),
    )
        .into_response()
}

/// Where providers send the payer back. Says nothing about the order: the
/// app learns the result from the server.
pub(super) async fn return_page() -> Response {
    page(
        t!("支付流程已结束", "Payment finished"),
        &format!("<p>{}</p>", t!(
            "可以关闭此页面回到 DropDrawer。付款成功后，套餐会在几秒内生效。",
            "You can close this page and go back to DropDrawer. Once the payment goes through, your plan takes effect within seconds."
        )),
        false,
    )
}

#[derive(Debug, Deserialize)]
pub(super) struct ViewKey {
    #[serde(default)]
    k: String,
}

fn qr_data_url(text: &str) -> Option<String> {
    use base64::Engine as _;
    let svg = qrcode::QrCode::new(text.as_bytes())
        .ok()?
        .render::<qrcode::render::svg::Color>()
        .min_dimensions(240, 240)
        .quiet_zone(true)
        .build();
    Some(format!("data:image/svg+xml;base64,{}", base64::engine::general_purpose::STANDARD.encode(svg)))
}

/// The WeChat Pay QR code of an order, for whoever holds its view key.
pub(super) async fn wechat_pay_page(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(q): Query<ViewKey>,
) -> Response {
    let order = state.db.billing_order(&id).ok().flatten().filter(|o| {
        // Compared as digests so the time taken says nothing about the key.
        o.provider == "wechat" && Sha256::digest(o.view_key.as_bytes()) == Sha256::digest(q.k.as_bytes())
    });
    let Some(order) = order else {
        return (StatusCode::NOT_FOUND, page(t!("订单不存在", "No such order"), "", false)).into_response();
    };
    if order.status == "paid" {
        return page(t!("支付成功", "Payment received"), &format!("<p>{}</p>", t!("套餐已生效，可以关闭此页面。", "Your plan is active. You can close this page.")), false);
    }
    let qr = order.provider_ref.as_deref().filter(|c| c.starts_with("weixin://")).and_then(qr_data_url);
    let Some(qr) = qr else {
        return page(t!("订单已失效", "Order expired"), "", false);
    };
    let amount = crate::billing::alipay::yuan(order.amount_cents);
    page(
        t!("微信扫码支付", "Pay with WeChat"),
        &format!(
            "<p>{}</p><img src=\"{qr}\" alt=\"{}\"><p>¥{amount}</p>",
            t!("用微信扫描二维码付款，付款后此页会自动刷新。", "Scan the code with WeChat to pay. This page refreshes on its own."),
            t!("付款二维码", "Payment QR code"),
        ),
        true,
    )
}
