//! Alipay computer-website payment (`alipay.trade.page.pay`) and its
//! asynchronous notification, both signed RSA2 (SHA256withRSA).

use std::collections::BTreeMap;

use chrono::{DateTime, FixedOffset, Utc};
use serde_json::json;

use super::config::{AlipaySettings, Plan};
use super::crypto::{rsa_sign, rsa_verify};

/// `k=v&…` over non-empty parameters sorted by key, without `sign` (and,
/// for notifications, `sign_type`): the string both sides sign.
pub fn signing_string(params: &BTreeMap<String, String>, skip_sign_type: bool) -> String {
    params
        .iter()
        .filter(|(k, v)| !v.is_empty() && k.as_str() != "sign" && !(skip_sign_type && k.as_str() == "sign_type"))
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&")
}

/// "12.00" for 1200 fen.
pub fn yuan(cents: u64) -> String {
    format!("{}.{:02}", cents / 100, cents % 100)
}

/// Fen from an Alipay amount such as "12.00" or "12.5".
pub fn parse_cents(amount: &str) -> Option<u64> {
    let (whole, frac) = amount.trim().split_once('.').unwrap_or((amount.trim(), ""));
    if whole.is_empty() || frac.len() > 2 || !whole.bytes().chain(frac.bytes()).all(|b| b.is_ascii_digit()) {
        return None;
    }
    let frac = format!("{frac:0<2}");
    whole.parse::<u64>().ok()?.checked_mul(100)?.checked_add(frac.parse().ok()?)
}

/// The signed payment page URL for `order_id`.
pub fn page_pay_url(
    settings: &AlipaySettings,
    plan: &Plan,
    order_id: &str,
    amount_cents: u64,
    origin: &str,
    now: DateTime<Utc>,
) -> anyhow::Result<String> {
    let beijing = FixedOffset::east_opt(8 * 3600).expect("valid offset");
    let biz = json!({
        "out_trade_no": order_id,
        "total_amount": yuan(amount_cents),
        "subject": format!("DropDrawer {}", plan.name),
        "product_code": "FAST_INSTANT_TRADE_PAY",
        "timeout_express": "30m",
    });
    let mut params: BTreeMap<String, String> = [
        ("app_id", settings.app_id.trim().to_owned()),
        ("method", "alipay.trade.page.pay".into()),
        ("format", "JSON".into()),
        ("charset", "utf-8".into()),
        ("sign_type", "RSA2".into()),
        ("timestamp", now.with_timezone(&beijing).format("%Y-%m-%d %H:%M:%S").to_string()),
        ("version", "1.0".into()),
        ("notify_url", format!("{origin}/api/billing/webhooks/alipay")),
        ("return_url", format!("{origin}/billing/return?order={order_id}")),
        ("biz_content", biz.to_string()),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_owned(), v))
    .collect();
    let sign = rsa_sign(&settings.private_key, signing_string(&params, false).as_bytes())?;
    params.insert("sign".into(), sign);
    let mut url = url::Url::parse(settings.gateway())?;
    url.query_pairs_mut().extend_pairs(params.iter());
    Ok(url.into())
}

/// A verified, successful payment notification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlipayPayment {
    pub order_id: String,
    pub trade_no: String,
    pub amount_cents: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Notification {
    Paid(AlipayPayment),
    /// Signed and ours, but not a completed payment (e.g. WAIT_BUYER_PAY).
    Other,
    Invalid,
}

/// Checks an asynchronous notification's signature and app, then reads it.
pub fn read_notification(settings: &AlipaySettings, params: &BTreeMap<String, String>) -> Notification {
    let Some(sign) = params.get("sign") else {
        return Notification::Invalid;
    };
    if !rsa_verify(&settings.alipay_public_key, signing_string(params, true).as_bytes(), sign)
        || params.get("app_id").map(String::as_str) != Some(settings.app_id.trim())
    {
        return Notification::Invalid;
    }
    if !matches!(params.get("trade_status").map(String::as_str), Some("TRADE_SUCCESS" | "TRADE_FINISHED")) {
        return Notification::Other;
    }
    let field = |k: &str| params.get(k).filter(|v| !v.is_empty()).cloned();
    match (field("out_trade_no"), field("trade_no"), field("total_amount").as_deref().and_then(parse_cents)) {
        (Some(order_id), Some(trade_no), Some(amount_cents)) => Notification::Paid(AlipayPayment { order_id, trade_no, amount_cents }),
        _ => Notification::Invalid,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::billing::crypto::tests::{TEST_PRIVATE_KEY, TEST_PUBLIC_KEY};

    fn settings() -> AlipaySettings {
        AlipaySettings {
            enabled: true,
            app_id: "2021000000000000".into(),
            private_key: TEST_PRIVATE_KEY.into(),
            alipay_public_key: TEST_PUBLIC_KEY.into(),
            gateway: "https://openapi-sandbox.dl.alipaydev.com/gateway.do".into(),
        }
    }

    #[test]
    fn amounts_convert_exactly() {
        assert_eq!(yuan(1200), "12.00");
        assert_eq!(yuan(5), "0.05");
        assert_eq!(parse_cents("12.00"), Some(1200));
        assert_eq!(parse_cents("12.5"), Some(1250));
        assert_eq!(parse_cents("12"), Some(1200));
        assert_eq!(parse_cents("12.005"), None);
        assert_eq!(parse_cents("-1.00"), None);
        assert_eq!(parse_cents(".5"), None);
    }

    #[test]
    fn payment_urls_carry_a_signature_alipay_can_check() {
        let plan = Plan { id: "pro".into(), name: "Pro".into(), ..Default::default() };
        let url = page_pay_url(&settings(), &plan, "ord_1", 1200, "https://drop.example.com", Utc::now()).unwrap();
        let parsed = url::Url::parse(&url).unwrap();
        let params: BTreeMap<String, String> = parsed.query_pairs().into_owned().collect();
        assert!(params["biz_content"].contains("\"total_amount\":\"12.00\""));
        assert_eq!(params["notify_url"], "https://drop.example.com/api/billing/webhooks/alipay");
        assert!(rsa_verify(TEST_PUBLIC_KEY, signing_string(&params, false).as_bytes(), &params["sign"]));
    }

    #[test]
    fn notifications_need_a_valid_signature_and_our_app() {
        let s = settings();
        let mut params: BTreeMap<String, String> = [
            ("app_id", s.app_id.as_str()),
            ("out_trade_no", "ord_1"),
            ("trade_no", "2026121322001"),
            ("total_amount", "12.00"),
            ("trade_status", "TRADE_SUCCESS"),
            ("sign_type", "RSA2"),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v.to_owned()))
        .collect();
        let sign = rsa_sign(TEST_PRIVATE_KEY, signing_string(&params, true).as_bytes()).unwrap();
        params.insert("sign".into(), sign);
        assert_eq!(
            read_notification(&s, &params),
            Notification::Paid(AlipayPayment { order_id: "ord_1".into(), trade_no: "2026121322001".into(), amount_cents: 1200 })
        );

        let mut forged = params.clone();
        forged.insert("total_amount".into(), "0.01".into());
        assert_eq!(read_notification(&s, &forged), Notification::Invalid);
        let mut other_app = s.clone();
        other_app.app_id = "2021999999999999".into();
        assert_eq!(read_notification(&other_app, &params), Notification::Invalid);
    }
}
