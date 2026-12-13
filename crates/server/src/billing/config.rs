//! Billing settings: plans and payment-provider credentials (docs/BILLING.md).
//!
//! They live in `RuntimeSettings.billing`, which `Database` stores encrypted
//! like every other runtime setting (AGENTS.md 4a). Secrets never leave the
//! server: [`BillingSettings::sanitized`] reports only whether each is set.

use serde::{Deserialize, Serialize};

/// Plans can carry the free tier plus a few paid ones; more is a mistake.
pub const MAX_PLANS: usize = 12;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct BillingSettings {
    /// Off: every account gets the server-wide limits and nothing is sold
    /// (self-hosting). On: plans decide limits and features.
    #[serde(default)]
    pub enabled: bool,
    /// Origin the payment providers call back and return to, e.g.
    /// `https://drop.example.com`. Never taken from the request's `Host`.
    #[serde(default)]
    pub public_origin: String,
    /// ISO 4217 code for Alipay and WeChat Pay prices (Stripe prices carry their own).
    #[serde(default = "default_currency")]
    pub currency: String,
    #[serde(default)]
    pub plans: Vec<Plan>,
    #[serde(default)]
    pub stripe: StripeSettings,
    #[serde(default)]
    pub alipay: AlipaySettings,
    #[serde(default)]
    pub wechat: WechatPaySettings,
}

fn default_currency() -> String {
    "CNY".into()
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Plan {
    /// `[a-z0-9_-]{1,32}`; subscriptions refer to it, so keep it stable.
    pub id: String,
    pub name: String,
    /// Price per period in the smallest unit of `currency` (fen, cents).
    #[serde(default)]
    pub price_cents: u64,
    #[serde(default = "default_period_days")]
    pub period_days: u32,
    /// Stripe recurring price (`price_…`); empty: not sold through Stripe.
    #[serde(default)]
    pub stripe_price_id: String,
    /// The plan of accounts without a subscription. At most one.
    #[serde(default)]
    pub is_default: bool,
    #[serde(default)]
    pub limits: PlanLimits,
    #[serde(default)]
    pub features: PlanFeatures,
}

fn default_period_days() -> u32 {
    30
}

/// `None` falls back to the server-wide setting of the same name.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct PlanLimits {
    #[serde(default)]
    pub local_quota_bytes: Option<u64>,
    #[serde(default)]
    pub max_devices: Option<u64>,
    #[serde(default)]
    pub max_items: Option<u64>,
    #[serde(default)]
    pub max_share_expires_hours: Option<u64>,
    /// Teams this account may own.
    #[serde(default)]
    pub max_teams: Option<u64>,
    #[serde(default)]
    pub max_items_per_team: Option<u64>,
    #[serde(default)]
    pub team_local_quota_bytes: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct PlanFeatures {
    /// May create teams (joining one is always allowed).
    #[serde(default)]
    pub teams: bool,
    /// Owned teams may brand their share pages (#25).
    #[serde(default)]
    pub brand_page: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct StripeSettings {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub secret_key: String,
    #[serde(default)]
    pub webhook_secret: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AlipaySettings {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub app_id: String,
    /// The app's RSA private key, PKCS#8 (PEM or bare base64).
    #[serde(default)]
    pub private_key: String,
    /// Alipay's RSA public key (PEM or bare base64), for notifications.
    #[serde(default)]
    pub alipay_public_key: String,
    /// Empty: the production gateway.
    #[serde(default)]
    pub gateway: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct WechatPaySettings {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub mch_id: String,
    #[serde(default)]
    pub app_id: String,
    /// Serial number of the merchant API certificate.
    #[serde(default)]
    pub merchant_serial_no: String,
    /// Merchant API private key, PKCS#8 (PEM or bare base64).
    #[serde(default)]
    pub private_key: String,
    /// The 32-character APIv3 key that encrypts notifications.
    #[serde(default)]
    pub api_v3_key: String,
    /// WeChat Pay public key (PEM or bare base64) and its ID (`PUB_KEY_ID_…`).
    #[serde(default)]
    pub platform_public_key: String,
    #[serde(default)]
    pub platform_public_key_id: String,
}

impl StripeSettings {
    pub fn ready(&self) -> bool {
        self.enabled && !self.secret_key.trim().is_empty() && !self.webhook_secret.trim().is_empty()
    }
}

impl AlipaySettings {
    pub fn ready(&self) -> bool {
        self.enabled
            && !self.app_id.trim().is_empty()
            && !self.private_key.trim().is_empty()
            && !self.alipay_public_key.trim().is_empty()
    }

    pub fn gateway(&self) -> &str {
        match self.gateway.trim() {
            "" => "https://openapi.alipay.com/gateway.do",
            other => other,
        }
    }
}

impl WechatPaySettings {
    pub fn ready(&self) -> bool {
        self.enabled
            && [&self.mch_id, &self.app_id, &self.merchant_serial_no, &self.private_key, &self.platform_public_key]
                .iter()
                .all(|v| !v.trim().is_empty())
            && self.api_v3_key.trim().len() == 32
    }
}

/// What the admin console sees: secrets reduced to "is set".
#[derive(Debug, Clone, Serialize)]
pub struct SanitizedBilling {
    pub enabled: bool,
    pub public_origin: String,
    pub currency: String,
    pub plans: Vec<Plan>,
    pub stripe: SanitizedStripe,
    pub alipay: SanitizedAlipay,
    pub wechat: SanitizedWechat,
}

#[derive(Debug, Clone, Serialize)]
pub struct SanitizedStripe {
    pub enabled: bool,
    pub has_secret_key: bool,
    pub has_webhook_secret: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct SanitizedAlipay {
    pub enabled: bool,
    pub app_id: String,
    pub has_private_key: bool,
    pub alipay_public_key: String,
    pub gateway: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct SanitizedWechat {
    pub enabled: bool,
    pub mch_id: String,
    pub app_id: String,
    pub merchant_serial_no: String,
    pub has_private_key: bool,
    pub has_api_v3_key: bool,
    pub platform_public_key: String,
    pub platform_public_key_id: String,
}

fn has(secret: &str) -> bool {
    !secret.trim().is_empty()
}

/// Blank input keeps the stored secret.
fn keep(input: &str, current: &str) -> String {
    match input.trim() {
        "" => current.to_owned(),
        value => value.to_owned(),
    }
}

impl BillingSettings {
    pub fn sanitized(&self) -> SanitizedBilling {
        SanitizedBilling {
            enabled: self.enabled,
            public_origin: self.public_origin.clone(),
            currency: self.currency.clone(),
            plans: self.plans.clone(),
            stripe: SanitizedStripe {
                enabled: self.stripe.enabled,
                has_secret_key: has(&self.stripe.secret_key),
                has_webhook_secret: has(&self.stripe.webhook_secret),
            },
            alipay: SanitizedAlipay {
                enabled: self.alipay.enabled,
                app_id: self.alipay.app_id.clone(),
                has_private_key: has(&self.alipay.private_key),
                alipay_public_key: self.alipay.alipay_public_key.clone(),
                gateway: self.alipay.gateway.clone(),
            },
            wechat: SanitizedWechat {
                enabled: self.wechat.enabled,
                mch_id: self.wechat.mch_id.clone(),
                app_id: self.wechat.app_id.clone(),
                merchant_serial_no: self.wechat.merchant_serial_no.clone(),
                has_private_key: has(&self.wechat.private_key),
                has_api_v3_key: has(&self.wechat.api_v3_key),
                platform_public_key: self.wechat.platform_public_key.clone(),
                platform_public_key_id: self.wechat.platform_public_key_id.clone(),
            },
        }
    }

    /// `input` with blank secrets taken from `self`, checked.
    pub fn merged(&self, mut input: BillingSettings) -> Result<BillingSettings, String> {
        input.stripe.secret_key = keep(&input.stripe.secret_key, &self.stripe.secret_key);
        input.stripe.webhook_secret = keep(&input.stripe.webhook_secret, &self.stripe.webhook_secret);
        input.alipay.private_key = keep(&input.alipay.private_key, &self.alipay.private_key);
        input.wechat.private_key = keep(&input.wechat.private_key, &self.wechat.private_key);
        input.wechat.api_v3_key = keep(&input.wechat.api_v3_key, &self.wechat.api_v3_key);
        input.validate()?;
        Ok(input)
    }

    pub fn validate(&mut self) -> Result<(), String> {
        self.public_origin = crate::preview_providers::normalize_public_origin(&self.public_origin)
            .map_err(|e| e.message().to_string())?;
        self.currency = self.currency.trim().to_ascii_uppercase();
        if self.currency.len() != 3 || !self.currency.chars().all(|c| c.is_ascii_uppercase()) {
            return Err(t!("币种必须是三个字母的代码，例如 CNY", "The currency must be a three-letter code such as CNY").into());
        }
        if self.plans.len() > MAX_PLANS {
            return Err(tf!("最多 {MAX_PLANS} 个套餐", "At most {MAX_PLANS} plans"));
        }
        let mut seen = std::collections::HashSet::new();
        for plan in &mut self.plans {
            plan.id = plan.id.trim().to_owned();
            plan.name = plan.name.trim().chars().take(40).collect();
            plan.stripe_price_id = plan.stripe_price_id.trim().to_owned();
            let id_ok = (1..=32).contains(&plan.id.len())
                && plan.id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_');
            if !id_ok || !seen.insert(plan.id.clone()) {
                return Err(tf!("套餐 ID「{}」无效或重复", "Plan ID “{}” is invalid or repeated", plan.id));
            }
            if plan.name.is_empty() {
                return Err(t!("套餐名称不能为空", "Plan names can't be empty").into());
            }
            if !(1..=3660).contains(&plan.period_days) {
                return Err(t!("套餐周期必须在 1 到 3660 天之间", "Plan periods must be 1 to 3660 days").into());
            }
        }
        if self.plans.iter().filter(|p| p.is_default).count() > 1 {
            return Err(t!("只能有一个默认套餐", "Only one plan can be the default").into());
        }
        if self.enabled && self.public_origin.is_empty() && self.plans.iter().any(|p| p.sellable()) {
            return Err(t!("出售套餐前请先填写公网地址", "Set the public address before selling plans").into());
        }
        if self.wechat.enabled && !self.wechat.api_v3_key.trim().is_empty() && self.wechat.api_v3_key.trim().len() != 32 {
            return Err(t!("APIv3 密钥必须是 32 个字符", "The APIv3 key must be 32 characters").into());
        }
        Ok(())
    }

    pub fn plan(&self, id: &str) -> Option<&Plan> {
        self.plans.iter().find(|p| p.id == id)
    }

    pub fn default_plan(&self) -> Option<&Plan> {
        self.plans.iter().find(|p| p.is_default)
    }

    /// Providers that can take payments now.
    pub fn providers(&self) -> Vec<&'static str> {
        let mut out = Vec::new();
        if self.stripe.ready() {
            out.push("stripe");
        }
        if self.alipay.ready() {
            out.push("alipay");
        }
        if self.wechat.ready() {
            out.push("wechat");
        }
        out
    }
}

impl Plan {
    /// Paid plans can be bought; the free default cannot.
    pub fn sellable(&self) -> bool {
        !self.is_default && (self.price_cents > 0 || !self.stripe_price_id.is_empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plan(id: &str) -> Plan {
        Plan { id: id.into(), name: id.into(), period_days: 30, ..Default::default() }
    }

    #[test]
    fn plans_are_checked_and_secrets_survive_blank_input() {
        let mut current = BillingSettings { currency: "CNY".into(), ..Default::default() };
        current.stripe.secret_key = "sk_test_kept".into();
        let mut input = current.clone();
        input.stripe.secret_key = String::new();
        input.plans = vec![plan("free"), plan("pro")];
        let merged = current.merged(input.clone()).unwrap();
        assert_eq!(merged.stripe.secret_key, "sk_test_kept");
        assert!(!format!("{:?}", merged.sanitized()).contains("sk_test_kept"));

        input.plans = vec![plan("pro"), plan("pro")];
        assert!(current.merged(input.clone()).is_err());
        input.plans = vec![plan("Bad ID")];
        assert!(current.merged(input.clone()).is_err());
        let mut defaults = vec![plan("a"), plan("b")];
        defaults.iter_mut().for_each(|p| p.is_default = true);
        input.plans = defaults;
        assert!(current.merged(input.clone()).is_err());

        // Selling needs a public address for the provider callbacks.
        let mut paid = plan("pro");
        paid.price_cents = 1200;
        input.plans = vec![paid];
        input.enabled = true;
        assert!(current.merged(input.clone()).is_err());
        input.public_origin = "https://drop.example.com/".into();
        assert_eq!(current.merged(input).unwrap().public_origin, "https://drop.example.com");
    }
}
