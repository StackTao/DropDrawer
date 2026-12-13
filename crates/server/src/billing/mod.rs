//! Hosted-service plans (docs/BILLING.md).
//!
//! With billing off, or with no plan that applies, every account gets the
//! server-wide limits and every feature: that is self-hosting. With billing
//! on, an account's plan is its unexpired subscription, else the default
//! plan; a plan limit left empty falls back to the server-wide one. A
//! per-user override set by an administrator still wins over both.

pub mod alipay;
pub mod config;
pub mod crypto;
pub mod stripe;
pub mod wechat;

use chrono::{DateTime, Utc};
use serde::Serialize;

pub use config::{BillingSettings, Plan, PlanFeatures, PlanLimits};

use crate::settings::RuntimeSettings;
use crate::state::AppState;

/// Limits and features in force for one account.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Entitlements {
    /// None: no plan applies (self-hosting rules).
    pub plan_id: Option<String>,
    pub plan_name: Option<String>,
    /// End of the paid period; None for the default plan.
    pub until: Option<DateTime<Utc>>,
    pub canceled: bool,
    pub max_devices: Option<u64>,
    pub max_items: Option<u64>,
    pub max_share_expires_hours: Option<u64>,
    pub local_quota_bytes: Option<u64>,
    pub max_teams: Option<u64>,
    pub max_items_per_team: Option<u64>,
    pub team_local_quota_bytes: Option<u64>,
    pub teams: bool,
    pub brand_page: bool,
}

/// A plan the account is on, with the subscription that put it there.
pub struct ActivePlan<'a> {
    pub plan: &'a Plan,
    pub until: Option<DateTime<Utc>>,
    pub canceled: bool,
}

/// The plan in force given the account's subscription, if billing is on.
pub fn active_plan<'a>(
    billing: &'a BillingSettings,
    subscription: Option<&crate::db::SubscriptionRow>,
    now: DateTime<Utc>,
) -> Option<ActivePlan<'a>> {
    if !billing.enabled {
        return None;
    }
    let paid = subscription
        .filter(|s| s.current_period_end > now)
        .and_then(|s| billing.plan(&s.plan_id).map(|plan| (plan, s)));
    match paid {
        Some((plan, s)) => Some(ActivePlan { plan, until: Some(s.current_period_end), canceled: s.canceled }),
        None => billing.default_plan().map(|plan| ActivePlan { plan, until: None, canceled: false }),
    }
}

/// Combines the plan with the server-wide limits.
pub fn entitlements(settings: &RuntimeSettings, active: Option<ActivePlan<'_>>) -> Entitlements {
    let limits = &settings.limits;
    let server = Entitlements {
        plan_id: None,
        plan_name: None,
        until: None,
        canceled: false,
        max_devices: limits.max_devices_per_user,
        max_items: limits.max_items_per_user,
        max_share_expires_hours: settings.share_policy.max_expires_hours,
        local_quota_bytes: settings.default_user_local_quota_bytes,
        max_teams: None,
        max_items_per_team: limits.max_items_per_team,
        team_local_quota_bytes: limits.team_local_quota_bytes,
        teams: true,
        brand_page: true,
    };
    let Some(active) = active else {
        return server;
    };
    let (p, f) = (&active.plan.limits, &active.plan.features);
    // A plan can't lift the server-wide share ceiling: that one is abuse policy.
    let share_hours = match (p.max_share_expires_hours, server.max_share_expires_hours) {
        (Some(plan), Some(cap)) => Some(plan.min(cap)),
        (plan, cap) => plan.or(cap),
    };
    Entitlements {
        plan_id: Some(active.plan.id.clone()),
        plan_name: Some(active.plan.name.clone()),
        until: active.until,
        canceled: active.canceled,
        max_devices: p.max_devices.or(server.max_devices),
        max_items: p.max_items.or(server.max_items),
        max_share_expires_hours: share_hours,
        local_quota_bytes: p.local_quota_bytes.or(server.local_quota_bytes),
        max_teams: p.max_teams,
        max_items_per_team: p.max_items_per_team.or(server.max_items_per_team),
        team_local_quota_bytes: p.team_local_quota_bytes.or(server.team_local_quota_bytes),
        teams: f.teams,
        brand_page: f.brand_page,
    }
}

/// Entitlements of `user_id` right now.
pub fn for_user(state: &AppState, user_id: &str) -> anyhow::Result<Entitlements> {
    let settings = state.runtime_settings();
    let subscription = if settings.billing.enabled { state.db.subscription(user_id)? } else { None };
    Ok(entitlements(&settings, active_plan(&settings.billing, subscription.as_ref(), Utc::now())))
}

/// A team's limits are its owner's.
pub fn for_team(state: &AppState, team_id: &str) -> anyhow::Result<Entitlements> {
    match state.db.team_owner_id(team_id)? {
        Some(owner) => for_user(state, &owner),
        None => Ok(entitlements(&state.runtime_settings(), None)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::SubscriptionRow;
    use chrono::Duration;

    fn billing() -> BillingSettings {
        let free = Plan {
            id: "free".into(),
            name: "Free".into(),
            is_default: true,
            limits: PlanLimits { local_quota_bytes: Some(1 << 30), max_share_expires_hours: Some(168), ..Default::default() },
            ..Default::default()
        };
        let pro = Plan {
            id: "pro".into(),
            name: "Pro".into(),
            price_cents: 1200,
            limits: PlanLimits { local_quota_bytes: Some(100 << 30), max_share_expires_hours: Some(24 * 90), ..Default::default() },
            features: PlanFeatures { teams: true, brand_page: false },
            ..Default::default()
        };
        BillingSettings { enabled: true, plans: vec![free, pro], ..Default::default() }
    }

    fn sub(plan: &str, end: DateTime<Utc>) -> SubscriptionRow {
        SubscriptionRow {
            user_id: "u".into(),
            plan_id: plan.into(),
            provider: "admin".into(),
            current_period_end: end,
            canceled: false,
            provider_ref: None,
            username: None,
        }
    }

    #[test]
    fn paid_plans_apply_until_they_lapse_then_the_default_does() {
        let now = Utc::now();
        let mut settings = RuntimeSettings::default();
        settings.share_policy.max_expires_hours = Some(24 * 30);
        settings.billing = billing();

        let paid = sub("pro", now + Duration::days(3));
        let e = entitlements(&settings, active_plan(&settings.billing, Some(&paid), now));
        assert_eq!(e.plan_id.as_deref(), Some("pro"));
        assert_eq!(e.local_quota_bytes, Some(100 << 30));
        assert!(e.teams);
        // The server-wide share ceiling still holds.
        assert_eq!(e.max_share_expires_hours, Some(24 * 30));

        let lapsed = sub("pro", now - Duration::seconds(1));
        let e = entitlements(&settings, active_plan(&settings.billing, Some(&lapsed), now));
        assert_eq!(e.plan_id.as_deref(), Some("free"));
        assert_eq!(e.local_quota_bytes, Some(1 << 30));
        assert!(!e.teams);

        // A plan removed from the settings falls back to the default too.
        let gone = sub("old", now + Duration::days(3));
        assert_eq!(active_plan(&settings.billing, Some(&gone), now).unwrap().plan.id, "free");
    }

    #[test]
    fn without_billing_every_feature_is_on_and_server_limits_apply() {
        let mut settings = RuntimeSettings::default();
        settings.limits.max_items_per_user = Some(50);
        settings.billing = billing();
        settings.billing.enabled = false;
        let paid = sub("pro", Utc::now() + Duration::days(3));
        let e = entitlements(&settings, active_plan(&settings.billing, Some(&paid), Utc::now()));
        assert_eq!(e.plan_id, None);
        assert_eq!(e.max_items, Some(50));
        assert!(e.teams && e.brand_page);
    }
}
