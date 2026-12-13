//! WeChat Pay APIv3 Native payment (a QR code the payer scans) and its
//! notification: requests are signed with the merchant key, notifications
//! are verified with the WeChat Pay public key and decrypted with the APIv3 key.

use anyhow::{anyhow, bail, Context};
use chrono::{DateTime, Utc};
use rand::{distributions::Alphanumeric, Rng};
use serde_json::{json, Value};

use super::config::{Plan, WechatPaySettings};
use super::crypto::{aes_gcm_open, rsa_sign, rsa_verify};

const API: &str = "https://api.mch.weixin.qq.com";
const NATIVE_PATH: &str = "/v3/pay/transactions/native";
const TOLERANCE_SECS: i64 = 300;

/// The `Authorization` header for a request to `path` (with its query).
pub fn authorization(
    settings: &WechatPaySettings,
    method: &str,
    path: &str,
    body: &str,
    timestamp: i64,
    nonce: &str,
) -> anyhow::Result<String> {
    let message = format!("{method}\n{path}\n{timestamp}\n{nonce}\n{body}\n");
    let signature = rsa_sign(&settings.private_key, message.as_bytes())?;
    Ok(format!(
        "WECHATPAY2-SHA256-RSA2048 mchid=\"{}\",nonce_str=\"{nonce}\",signature=\"{signature}\",timestamp=\"{timestamp}\",serial_no=\"{}\"",
        settings.mch_id.trim(),
        settings.merchant_serial_no.trim()
    ))
}

pub fn native_order_body(settings: &WechatPaySettings, plan: &Plan, order_id: &str, amount_cents: u64, origin: &str) -> String {
    json!({
        "appid": settings.app_id.trim(),
        "mchid": settings.mch_id.trim(),
        "description": format!("DropDrawer {}", plan.name),
        "out_trade_no": order_id,
        "notify_url": format!("{origin}/api/billing/webhooks/wechat"),
        "amount": { "total": amount_cents, "currency": "CNY" },
    })
    .to_string()
}

fn nonce() -> String {
    rand::thread_rng().sample_iter(&Alphanumeric).take(32).map(char::from).collect()
}

/// Places a Native order; returns the `weixin://` code the payer scans.
pub async fn create_native_order(
    http: &reqwest::Client,
    settings: &WechatPaySettings,
    plan: &Plan,
    order_id: &str,
    amount_cents: u64,
    origin: &str,
) -> anyhow::Result<String> {
    let body = native_order_body(settings, plan, order_id, amount_cents, origin);
    let auth = authorization(settings, "POST", NATIVE_PATH, &body, Utc::now().timestamp(), &nonce())?;
    let response = http
        .post(format!("{API}{NATIVE_PATH}"))
        .header("Authorization", auth)
        .header("Accept", "application/json")
        .header("Content-Type", "application/json")
        .body(body)
        .send()
        .await?;
    let status = response.status();
    let answer: Value = response.json().await.context("WeChat Pay answered with something else than JSON")?;
    if !status.is_success() {
        bail!("WeChat Pay error {status}: {}", answer["code"].as_str().unwrap_or("unknown"));
    }
    answer["code_url"].as_str().map(str::to_owned).ok_or_else(|| anyhow!("WeChat Pay returned no code_url"))
}

/// Headers that come with a notification.
pub struct NotificationHeaders<'a> {
    pub timestamp: &'a str,
    pub nonce: &'a str,
    pub signature: &'a str,
    pub serial: &'a str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WechatPayment {
    pub event_id: String,
    pub order_id: String,
    pub transaction_id: String,
    pub amount_cents: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Notification {
    Paid(WechatPayment),
    Other,
    Invalid,
}

/// Verifies, decrypts and reads a payment notification.
pub fn read_notification(
    settings: &WechatPaySettings,
    headers: &NotificationHeaders<'_>,
    body: &[u8],
    now: DateTime<Utc>,
) -> Notification {
    let Ok(timestamp) = headers.timestamp.parse::<i64>() else {
        return Notification::Invalid;
    };
    let key_id = settings.platform_public_key_id.trim();
    if (now.timestamp() - timestamp).abs() > TOLERANCE_SECS || (!key_id.is_empty() && headers.serial != key_id) {
        return Notification::Invalid;
    }
    let mut message = format!("{}\n{}\n", headers.timestamp, headers.nonce).into_bytes();
    message.extend_from_slice(body);
    message.push(b'\n');
    if !rsa_verify(&settings.platform_public_key, &message, headers.signature) {
        return Notification::Invalid;
    }
    let Ok(event) = serde_json::from_slice::<Value>(body) else {
        return Notification::Invalid;
    };
    let resource = &event["resource"];
    let plain = aes_gcm_open(
        settings.api_v3_key.trim().as_bytes(),
        resource["nonce"].as_str().unwrap_or_default().as_bytes(),
        resource["associated_data"].as_str().unwrap_or_default().as_bytes(),
        resource["ciphertext"].as_str().unwrap_or_default(),
    );
    let Ok(transaction) = plain.and_then(|p| Ok(serde_json::from_slice::<Value>(&p)?)) else {
        return Notification::Invalid;
    };
    if transaction["mchid"].as_str() != Some(settings.mch_id.trim()) || transaction["appid"].as_str() != Some(settings.app_id.trim()) {
        return Notification::Invalid;
    }
    if transaction["trade_state"].as_str() != Some("SUCCESS") {
        return Notification::Other;
    }
    let text = |v: &Value| v.as_str().filter(|s| !s.is_empty()).map(str::to_owned);
    match (
        text(&event["id"]),
        text(&transaction["out_trade_no"]),
        text(&transaction["transaction_id"]),
        transaction["amount"]["total"].as_u64(),
    ) {
        (Some(event_id), Some(order_id), Some(transaction_id), Some(amount_cents)) => {
            Notification::Paid(WechatPayment { event_id, order_id, transaction_id, amount_cents })
        }
        _ => Notification::Invalid,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::billing::crypto::tests::{TEST_PRIVATE_KEY, TEST_PUBLIC_KEY};
    use base64::{engine::general_purpose::STANDARD, Engine as _};
    use ring::aead;

    const V3_KEY: &str = "0123456789abcdef0123456789abcdef";

    fn settings() -> WechatPaySettings {
        WechatPaySettings {
            enabled: true,
            mch_id: "1900000001".into(),
            app_id: "wx0000000000000001".into(),
            merchant_serial_no: "TESTSERIAL".into(),
            private_key: TEST_PRIVATE_KEY.into(),
            api_v3_key: V3_KEY.into(),
            // The same test key pair stands in for WeChat Pay's.
            platform_public_key: TEST_PUBLIC_KEY.into(),
            platform_public_key_id: "PUB_KEY_ID_TEST".into(),
        }
    }

    fn seal(plain: &str, nonce: &[u8; 12], aad: &str) -> String {
        let key = aead::LessSafeKey::new(aead::UnboundKey::new(&aead::AES_256_GCM, V3_KEY.as_bytes()).unwrap());
        let mut data = plain.as_bytes().to_vec();
        key.seal_in_place_append_tag(aead::Nonce::assume_unique_for_key(*nonce), aead::Aad::from(aad.as_bytes()), &mut data)
            .unwrap();
        STANDARD.encode(data)
    }

    fn notification(state: &str, total: u64) -> (String, String, i64) {
        let transaction = json!({
            "mchid": "1900000001", "appid": "wx0000000000000001", "out_trade_no": "ord_1",
            "transaction_id": "4200000001", "trade_state": state, "amount": { "total": total, "currency": "CNY" },
        });
        let body = json!({
            "id": "evt-1", "event_type": "TRANSACTION.SUCCESS",
            "resource": { "algorithm": "AEAD_AES_256_GCM", "nonce": "abcdefghijkl", "associated_data": "transaction",
                          "ciphertext": seal(&transaction.to_string(), b"abcdefghijkl", "transaction") },
        })
        .to_string();
        let ts = Utc::now().timestamp();
        let sig = rsa_sign(TEST_PRIVATE_KEY, format!("{ts}\nn0nce\n{body}\n").as_bytes()).unwrap();
        (body, sig, ts)
    }

    #[test]
    fn signed_notifications_are_decrypted_and_read() {
        let s = settings();
        let (body, sig, ts) = notification("SUCCESS", 1200);
        let ts = ts.to_string();
        let headers = NotificationHeaders { timestamp: &ts, nonce: "n0nce", signature: &sig, serial: "PUB_KEY_ID_TEST" };
        assert_eq!(
            read_notification(&s, &headers, body.as_bytes(), Utc::now()),
            Notification::Paid(WechatPayment { event_id: "evt-1".into(), order_id: "ord_1".into(), transaction_id: "4200000001".into(), amount_cents: 1200 })
        );
        // Tampered body, wrong key ID, stale timestamp.
        let tampered = body.replace("evt-1", "evt-2");
        assert_eq!(read_notification(&s, &headers, tampered.as_bytes(), Utc::now()), Notification::Invalid);
        let wrong_serial = NotificationHeaders { serial: "PUB_KEY_ID_OTHER", ..headers };
        assert_eq!(read_notification(&s, &wrong_serial, body.as_bytes(), Utc::now()), Notification::Invalid);
        let headers = NotificationHeaders { timestamp: &ts, nonce: "n0nce", signature: &sig, serial: "PUB_KEY_ID_TEST" };
        assert_eq!(read_notification(&s, &headers, body.as_bytes(), Utc::now() + chrono::Duration::minutes(10)), Notification::Invalid);

        let (body, sig, ts) = notification("NOTPAY", 1200);
        let ts = ts.to_string();
        let headers = NotificationHeaders { timestamp: &ts, nonce: "n0nce", signature: &sig, serial: "PUB_KEY_ID_TEST" };
        assert_eq!(read_notification(&s, &headers, body.as_bytes(), Utc::now()), Notification::Other);
    }

    #[test]
    fn requests_are_signed_over_method_path_time_nonce_and_body() {
        let s = settings();
        let auth = authorization(&s, "POST", NATIVE_PATH, "{}", 1_700_000_000, "abc").unwrap();
        assert!(auth.starts_with("WECHATPAY2-SHA256-RSA2048 mchid=\"1900000001\""));
        let signature = auth.split("signature=\"").nth(1).unwrap().split('"').next().unwrap();
        let message = format!("POST\n{NATIVE_PATH}\n1700000000\nabc\n{{}}\n");
        assert!(rsa_verify(TEST_PUBLIC_KEY, message.as_bytes(), signature));
    }
}
