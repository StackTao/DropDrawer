//! Stripe Checkout (subscription mode) and its webhook.

use anyhow::{anyhow, bail, Context};
use chrono::{DateTime, TimeZone, Utc};
use hmac::{Hmac, Mac};
use serde_json::Value;
use sha2::Sha256;

use super::config::{Plan, StripeSettings};

const API: &str = "https://api.stripe.com/v1";
/// Signatures older than this are refused (replay window).
const TOLERANCE_SECS: i64 = 300;

/// Checks a `Stripe-Signature` header (`t=…,v1=…[,v1=…]`) over `payload`.
pub fn verify_signature(secret: &str, header: &str, payload: &[u8], now: DateTime<Utc>) -> bool {
    let mut timestamp = None;
    let mut signatures = Vec::new();
    for part in header.split(',') {
        match part.trim().split_once('=') {
            Some(("t", v)) => timestamp = v.parse::<i64>().ok(),
            Some(("v1", v)) => signatures.extend(hex::decode(v).ok()),
            _ => {}
        }
    }
    let Some(t) = timestamp else {
        return false;
    };
    if (now.timestamp() - t).abs() > TOLERANCE_SECS {
        return false;
    }
    signatures.iter().any(|sig| {
        let Ok(mut mac) = Hmac::<Sha256>::new_from_slice(secret.trim().as_bytes()) else {
            return false;
        };
        mac.update(t.to_string().as_bytes());
        mac.update(b".");
        mac.update(payload);
        mac.verify_slice(sig).is_ok()
    })
}

/// What a webhook event asks of us.
#[derive(Debug, Clone, PartialEq)]
pub enum StripeEvent {
    /// Checkout finished: `order_id` started `subscription`.
    CheckoutCompleted {
        event_id: String, order_id: String, subscription: String, session: String,
        amount: u64, currency: String,
    },
    Renewal {
        event_id: String, subscription: String, period_end: DateTime<Utc>,
        amount: u64, currency: String,
    },
    /// A subscription changed cancellation state or ended.
    Subscription { event_id: String, subscription: String, created: i64, cancel_at_period_end: bool, ended: bool },
    Ignored,
}

fn ts(v: &Value) -> Option<DateTime<Utc>> {
    v.as_i64().and_then(|s| Utc.timestamp_opt(s, 0).single())
}

pub fn parse_event(payload: &[u8]) -> anyhow::Result<StripeEvent> {
    let event: Value = serde_json::from_slice(payload).context("event is not JSON")?;
    let event_id = event["id"].as_str().ok_or_else(|| anyhow!("event without id"))?.to_owned();
    let object = &event["data"]["object"];
    let text = |v: &Value| v.as_str().map(str::to_owned);
    let required = |v: &Value| text(v).filter(|v| !v.is_empty()).context("missing payment reference");
    Ok(match event["type"].as_str().unwrap_or_default() {
        "checkout.session.completed" | "checkout.session.async_payment_succeeded" => {
            let Some(order_id) = text(&object["client_reference_id"]).or_else(|| text(&object["metadata"]["order_id"])) else {
                return Ok(StripeEvent::Ignored);
            };
            if object["payment_status"] != "paid" {
                return Ok(StripeEvent::Ignored);
            }
            StripeEvent::CheckoutCompleted {
                event_id,
                order_id,
                subscription: required(&object["subscription"])?,
                session: required(&object["id"])?,
                amount: object["amount_total"].as_u64().context("missing checkout total")?,
                currency: required(&object["currency"])?,
            }
        }
        "invoice.paid" if object["billing_reason"] == "subscription_cycle" && object["status"] == "paid" => {
            let subscription = text(&object["subscription"])
                .or_else(|| text(&object["parent"]["subscription_details"]["subscription"]))
                .context("missing subscription")?;
            let lines = object["lines"]["data"].as_array().context("missing invoice lines")?;
            let period_end = lines.iter()
                .filter(|line| line["type"] == "subscription" || line["parent"]["type"] == "subscription_item_details")
                .filter_map(|line| ts(&line["period"]["end"]))
                .max().context("missing subscription period")?;
            StripeEvent::Renewal {
                event_id, subscription, period_end,
                amount: object["amount_paid"].as_u64().context("missing invoice amount")?,
                currency: required(&object["currency"])?,
            }
        }
        "customer.subscription.updated" | "customer.subscription.deleted" | "customer.subscription.created" => {
            let Some(subscription) = text(&object["id"]) else {
                return Ok(StripeEvent::Ignored);
            };
            let status = object["status"].as_str().unwrap_or_default();
            StripeEvent::Subscription {
                event_id,
                subscription,
                created: event["created"].as_i64().context("missing event time")?,
                cancel_at_period_end: object["cancel_at_period_end"].as_bool().unwrap_or(false),
                ended: event["type"] == "customer.subscription.deleted"
                    || matches!(status, "canceled" | "unpaid" | "incomplete_expired"),
            }
        }
        _ => StripeEvent::Ignored,
    })
}

/// Form fields of the Checkout Session for `order_id`.
pub fn checkout_form(plan: &Plan, order_id: &str, origin: &str) -> Vec<(String, String)> {
    vec![
        ("mode".into(), "subscription".into()),
        ("line_items[0][price]".into(), plan.stripe_price_id.clone()),
        ("line_items[0][quantity]".into(), "1".into()),
        ("client_reference_id".into(), order_id.into()),
        ("metadata[order_id]".into(), order_id.into()),
        ("subscription_data[metadata][order_id]".into(), order_id.into()),
        ("success_url".into(), format!("{origin}/billing/return?order={order_id}")),
        ("cancel_url".into(), format!("{origin}/billing/return?order={order_id}&canceled=1")),
    ]
}

/// Creates the Checkout Session; returns its id and payment page URL.
pub async fn create_checkout(
    http: &reqwest::Client,
    settings: &StripeSettings,
    plan: &Plan,
    order_id: &str,
    origin: &str,
) -> anyhow::Result<(String, String)> {
    if plan.stripe_price_id.is_empty() {
        bail!("plan has no Stripe price");
    }
    let response = http
        .post(format!("{API}/checkout/sessions"))
        .bearer_auth(settings.secret_key.trim())
        .header("Idempotency-Key", order_id)
        .form(&checkout_form(plan, order_id, origin))
        .send()
        .await?;
    let status = response.status();
    let body: Value = response.json().await.context("Stripe answered with something else than JSON")?;
    if !status.is_success() {
        // Stripe's error type only: its message can echo request data.
        bail!("Stripe error {status}: {}", body["error"]["type"].as_str().unwrap_or("unknown"));
    }
    match (body["id"].as_str(), body["url"].as_str()) {
        (Some(id), Some(url)) => Ok((id.to_owned(), url.to_owned())),
        _ => bail!("Stripe returned no checkout URL"),
    }
}

/// A Customer Portal session for the customer behind `subscription`,
/// where they cancel or change payment details.
pub async fn portal_url(
    http: &reqwest::Client,
    settings: &StripeSettings,
    subscription: &str,
    return_url: &str,
) -> anyhow::Result<String> {
    if !subscription.starts_with("sub_") || !subscription[4..].bytes().all(|b| b.is_ascii_alphanumeric()) {
        bail!("not a Stripe subscription id");
    }
    let key = settings.secret_key.trim();
    let sub: Value = http
        .get(format!("{API}/subscriptions/{subscription}"))
        .bearer_auth(key)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let customer = sub["customer"].as_str().ok_or_else(|| anyhow!("subscription has no customer"))?;
    let session: Value = http
        .post(format!("{API}/billing_portal/sessions"))
        .bearer_auth(key)
        .form(&[("customer", customer), ("return_url", return_url)])
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    session["url"].as_str().map(str::to_owned).ok_or_else(|| anyhow!("Stripe returned no portal URL"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sign(secret: &str, t: i64, payload: &[u8]) -> String {
        let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).unwrap();
        mac.update(format!("{t}.").as_bytes());
        mac.update(payload);
        format!("t={t},v1={}", hex::encode(mac.finalize().into_bytes()))
    }

    #[test]
    fn signatures_are_checked_with_a_replay_window() {
        let now = Utc::now();
        let payload = br#"{"id":"evt_1"}"#;
        let header = sign("whsec_test", now.timestamp(), payload);
        assert!(verify_signature("whsec_test", &header, payload, now));
        assert!(!verify_signature("whsec_other", &header, payload, now));
        assert!(!verify_signature("whsec_test", &header, br#"{"id":"evt_2"}"#, now));
        assert!(!verify_signature("whsec_test", &header, payload, now + chrono::Duration::minutes(10)));
        assert!(!verify_signature("whsec_test", "v1=00", payload, now));
        // Several v1 entries during secret rotation: any may match.
        let rotated = format!("{},v1={}", sign("whsec_test", now.timestamp(), payload), "ab".repeat(32));
        assert!(verify_signature("whsec_test", &rotated, payload, now));
    }

    #[test]
    fn events_are_read_from_either_api_version() {
        let invoice = br#"{"id":"evt_invoice","type":"invoice.paid","data":{"object":{
            "billing_reason":"subscription_cycle","status":"paid","amount_paid":100,"currency":"usd",
            "parent":{"subscription_details":{"subscription":"sub_1"}},
            "lines":{"data":[{"parent":{"type":"subscription_item_details"},"period":{"end":1900000000}}]}
        }}}"#;
        let StripeEvent::Renewal { subscription, period_end, .. } = parse_event(invoice).unwrap() else {
            panic!("not a paid renewal");
        };
        assert_eq!(subscription, "sub_1");
        assert_eq!(period_end.timestamp(), 1_900_000_000);
        let checkout = br#"{"id":"evt_1","type":"checkout.session.completed","data":{"object":
            {"id":"cs_1","amount_total":100,"currency":"usd","client_reference_id":"ord_1","subscription":"sub_1","payment_status":"paid"}}}"#;
        assert_eq!(
            parse_event(checkout).unwrap(),
            StripeEvent::CheckoutCompleted { event_id: "evt_1".into(), order_id: "ord_1".into(), subscription: "sub_1".into(), session: "cs_1".into(), amount: 100, currency: "usd".into() }
        );
        let renewed = br#"{"id":"evt_2","created":123,"type":"customer.subscription.updated","data":{"object":
            {"id":"sub_1","status":"active","cancel_at_period_end":true,
             "items":{"data":[{"current_period_end":1900000000}]}}}}"#;
        let StripeEvent::Subscription { created, cancel_at_period_end, ended, .. } = parse_event(renewed).unwrap() else {
            panic!("not a subscription event");
        };
        assert_eq!(created, 123);
        assert!(cancel_at_period_end && !ended);
        let deleted = br#"{"id":"evt_3","created":124,"type":"customer.subscription.deleted","data":{"object":{"id":"sub_1","current_period_end":1}}}"#;
        assert!(matches!(parse_event(deleted).unwrap(), StripeEvent::Subscription { ended: true, .. }));
        assert_eq!(parse_event(br#"{"id":"evt_4","type":"invoice.created","data":{"object":{}}}"#).unwrap(), StripeEvent::Ignored);
    }
}
