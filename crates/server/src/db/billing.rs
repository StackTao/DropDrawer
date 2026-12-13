//! Orders, subscriptions and the payment events already applied.
//!
//! Every provider callback is applied inside one transaction that first
//! records `(provider, event_id)`: a retried or replayed callback finds it
//! and changes nothing.

use chrono::{DateTime, Duration, Utc};
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;

use super::Database;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS billing_orders (
             id TEXT PRIMARY KEY,
             user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
             plan_id TEXT NOT NULL,
             provider TEXT NOT NULL,
             amount_cents INTEGER NOT NULL,
             currency TEXT NOT NULL,
             status TEXT NOT NULL,
             provider_ref TEXT,
             view_key TEXT NOT NULL,
             created_at TEXT NOT NULL,
             paid_at TEXT
         );
         CREATE INDEX IF NOT EXISTS idx_billing_orders_user ON billing_orders(user_id, created_at DESC);
         CREATE TABLE IF NOT EXISTS subscriptions (
             user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
             plan_id TEXT NOT NULL,
             provider TEXT NOT NULL,
             provider_ref TEXT,
             current_period_end TEXT NOT NULL,
             canceled INTEGER NOT NULL DEFAULT 0,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_subscriptions_ref ON subscriptions(provider, provider_ref);
         CREATE TABLE IF NOT EXISTS payment_events (
             provider TEXT NOT NULL,
             event_id TEXT NOT NULL,
             received_at TEXT NOT NULL,
             PRIMARY KEY (provider, event_id)
         );
         CREATE TABLE IF NOT EXISTS relay_node_totals (
             month TEXT NOT NULL,
             node TEXT NOT NULL,
             bytes INTEGER NOT NULL,
             PRIMARY KEY(month, node)
         );
         CREATE INDEX IF NOT EXISTS relay_device_node ON devices(iroh_node_id);
         CREATE TABLE IF NOT EXISTS relay_usage_monthly (
             user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
             month TEXT NOT NULL,
             bytes INTEGER NOT NULL DEFAULT 0,
             PRIMARY KEY (user_id, month)
         );",
    )?;
    for column in ["stripe_event_time", "stripe_ended"] {
        if !conn.prepare("SELECT name FROM pragma_table_info('subscriptions') WHERE name = ?1")?.exists([column])? {
            conn.execute(&format!("ALTER TABLE subscriptions ADD COLUMN {column} INTEGER NOT NULL DEFAULT 0"), [])?;
        }
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize)]
pub struct BillingOrder {
    pub id: String,
    pub user_id: String,
    pub plan_id: String,
    pub provider: String,
    pub amount_cents: u64,
    pub currency: String,
    pub status: String,
    #[serde(skip)]
    pub provider_ref: Option<String>,
    #[serde(skip)]
    pub view_key: String,
    pub created_at: DateTime<Utc>,
    pub paid_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SubscriptionRow {
    pub user_id: String,
    pub plan_id: String,
    pub provider: String,
    #[serde(skip)]
    pub provider_ref: Option<String>,
    pub current_period_end: DateTime<Utc>,
    pub canceled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
}

/// What a provider callback did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaymentOutcome {
    Applied,
    /// Already applied (same event, or the order was already paid).
    Duplicate,
    /// No such order, or the paid amount differs from it.
    Rejected,
}

fn parse_time(raw: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(raw).map(|d| d.with_timezone(&Utc)).unwrap_or_else(|_| Utc::now())
}

fn map_order(row: &rusqlite::Row<'_>) -> rusqlite::Result<BillingOrder> {
    let created: String = row.get(9)?;
    let paid: Option<String> = row.get(10)?;
    Ok(BillingOrder {
        id: row.get(0)?,
        user_id: row.get(1)?,
        plan_id: row.get(2)?,
        provider: row.get(3)?,
        amount_cents: row.get::<_, i64>(4)?.max(0) as u64,
        currency: row.get(5)?,
        status: row.get(6)?,
        provider_ref: row.get(7)?,
        view_key: row.get(8)?,
        created_at: parse_time(&created),
        paid_at: paid.as_deref().map(parse_time),
    })
}

const ORDER_COLUMNS: &str =
    "id, user_id, plan_id, provider, amount_cents, currency, status, provider_ref, view_key, created_at, paid_at";

/// Records the event; false when it was already there.
fn first_delivery(tx: &rusqlite::Transaction<'_>, provider: &str, event_id: &str) -> rusqlite::Result<bool> {
    Ok(tx.execute(
        "INSERT OR IGNORE INTO payment_events (provider, event_id, received_at) VALUES (?1, ?2, ?3)",
        params![provider, event_id, Utc::now().to_rfc3339()],
    )? > 0)
}

/// Starts or extends the user's subscription by `days` of `plan`. Renewing
/// the same plan adds to what is left; switching plans starts now.
fn extend(
    tx: &rusqlite::Transaction<'_>,
    user: &str,
    plan: &str,
    provider: &str,
    provider_ref: Option<&str>,
    days: u32,
) -> rusqlite::Result<()> {
    let now = Utc::now();
    let current: Option<(String, String)> = tx
        .query_row(
            "SELECT plan_id, current_period_end FROM subscriptions WHERE user_id = ?1",
            params![user],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let start = match current {
        Some((current_plan, end)) if current_plan == plan => parse_time(&end).max(now),
        _ => now,
    };
    let end = start + Duration::days(days as i64);
    tx.execute(
        "INSERT INTO subscriptions (user_id, plan_id, provider, provider_ref, current_period_end, canceled, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6)
         ON CONFLICT(user_id) DO UPDATE SET plan_id = excluded.plan_id, provider = excluded.provider,
             provider_ref = excluded.provider_ref, stripe_event_time = 0, stripe_ended = 0,
             current_period_end = excluded.current_period_end, canceled = 0, updated_at = excluded.updated_at",
        params![user, plan, provider, provider_ref, end.to_rfc3339(), now.to_rfc3339()],
    )?;
    Ok(())
}

impl Database {
    pub fn create_billing_order(&self, order: &BillingOrder) -> anyhow::Result<()> {
        self.lock_conn().execute(
            &format!("INSERT INTO billing_orders ({ORDER_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)"),
            params![
                order.id, order.user_id, order.plan_id, order.provider, order.amount_cents as i64, order.currency,
                order.status, order.provider_ref, order.view_key, order.created_at.to_rfc3339(),
                order.paid_at.map(|t| t.to_rfc3339())
            ],
        )?;
        Ok(())
    }

    pub fn billing_order(&self, id: &str) -> anyhow::Result<Option<BillingOrder>> {
        Ok(self
            .lock_conn()
            .query_row(&format!("SELECT {ORDER_COLUMNS} FROM billing_orders WHERE id = ?1"), params![id], map_order)
            .optional()?)
    }

    pub fn set_order_provider_ref(&self, id: &str, provider_ref: &str) -> anyhow::Result<()> {
        self.lock_conn()
            .execute("UPDATE billing_orders SET provider_ref = ?2 WHERE id = ?1", params![id, provider_ref])?;
        Ok(())
    }

    /// Orders a user started in the last hour (abuse limit).
    pub fn recent_order_count(&self, user: &str) -> anyhow::Result<u64> {
        let since = (Utc::now() - Duration::hours(1)).to_rfc3339();
        let n: i64 = self.lock_conn().query_row(
            "SELECT COUNT(*) FROM billing_orders WHERE user_id = ?1 AND created_at > ?2",
            params![user, since],
            |r| r.get(0),
        )?;
        Ok(n.max(0) as u64)
    }

    /// Check the payment against the pending order before applying it.
    pub fn complete_billing_order(
        &self,
        provider: &str,
        event_id: &str,
        order_id: &str,
        amount_cents: u64,
        provider_ref: Option<&str>,
        period_days: u32,
        stripe_checkout: Option<(&str, &str)>,
    ) -> anyhow::Result<PaymentOutcome> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let Some(order) = tx
            .query_row(&format!("SELECT {ORDER_COLUMNS} FROM billing_orders WHERE id = ?1"), params![order_id], map_order)
            .optional()?
        else {
            return Ok(PaymentOutcome::Rejected);
        };
        if order.provider != provider || amount_cents != order.amount_cents {
            return Ok(PaymentOutcome::Rejected);
        }
        if !first_delivery(&tx, provider, event_id)? || order.status == "paid" {
            return Ok(PaymentOutcome::Duplicate);
        }
        if provider == "stripe" {
            let Some((session, currency)) = stripe_checkout else { return Ok(PaymentOutcome::Rejected) };
            if order.provider_ref.as_deref() != Some(session) || !order.currency.eq_ignore_ascii_case(currency)
                || provider_ref.is_none()
            {
                return Ok(PaymentOutcome::Rejected);
            }
        }
        // Another pending checkout may have completed since this one started.
        if tx.prepare("SELECT 1 FROM subscriptions WHERE user_id = ?1 AND provider = 'stripe'
                       AND canceled = 0 AND julianday(current_period_end) > julianday('now')")?
            .exists([&order.user_id])?
        {
            return Ok(PaymentOutcome::Rejected);
        }
        tx.execute(
            "UPDATE billing_orders SET status = 'paid', paid_at = ?2, provider_ref = COALESCE(?3, provider_ref) WHERE id = ?1",
            params![order_id, Utc::now().to_rfc3339(), provider_ref],
        )?;
        extend(&tx, &order.user_id, &order.plan_id, provider, provider_ref, period_days)?;
        tx.commit()?;
        Ok(PaymentOutcome::Applied)
    }

    /// Only a paid renewal invoice for this subscription may extend access.
    pub fn renew_stripe(
        &self, event_id: &str, reference: &str, end: DateTime<Utc>, amount: u64, currency: &str,
    ) -> anyhow::Result<PaymentOutcome> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if !first_delivery(&tx, "stripe", event_id)? {
            return Ok(PaymentOutcome::Duplicate);
        }
        let affected = tx.execute(
            "UPDATE subscriptions AS s SET current_period_end = CASE WHEN stripe_ended = 1
                 THEN current_period_end ELSE MAX(current_period_end, ?2) END, updated_at = ?3
             WHERE provider = 'stripe' AND provider_ref = ?1 AND EXISTS (
                 SELECT 1 FROM billing_orders o WHERE o.user_id = s.user_id AND o.plan_id = s.plan_id
                 AND o.provider = 'stripe' AND o.provider_ref = ?1 AND o.status = 'paid'
                 AND o.amount_cents = ?4 AND o.currency = ?5 COLLATE NOCASE)",
            params![reference, end.to_rfc3339(), Utc::now().to_rfc3339(), amount, currency],
        )?;
        if affected == 0 {
            return Ok(PaymentOutcome::Rejected);
        }
        tx.commit()?;
        Ok(PaymentOutcome::Applied)
    }

    pub fn update_provider_subscription(
        &self, provider: &str, event_id: &str, provider_ref: &str, created: i64, canceled: bool, ended: bool,
    ) -> anyhow::Result<PaymentOutcome> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if !first_delivery(&tx, provider, event_id)? {
            return Ok(PaymentOutcome::Duplicate);
        }
        let previous = tx.query_row(
            "SELECT stripe_event_time, stripe_ended FROM subscriptions WHERE provider = ?1 AND provider_ref = ?2",
            params![provider, provider_ref], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, bool>(1)?)),
        ).optional()?;
        let Some((last, terminal)) = previous else {
            // Checkout may not have arrived yet. Roll back the event for retry.
            return Ok(PaymentOutcome::Rejected);
        };
        if !terminal && (ended || created >= last) {
            tx.execute(
                "UPDATE subscriptions SET stripe_event_time = ?3, stripe_ended = ?4, canceled = ?5,
                     current_period_end = CASE WHEN ?4 THEN MIN(current_period_end, ?6) ELSE current_period_end END,
                     updated_at = ?6 WHERE provider = ?1 AND provider_ref = ?2",
                params![provider, provider_ref, created, ended, canceled || ended, Utc::now().to_rfc3339()],
            )?;
        }
        tx.commit()?;
        Ok(PaymentOutcome::Applied)
    }

    pub fn subscription(&self, user: &str) -> anyhow::Result<Option<SubscriptionRow>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT user_id, plan_id, provider, current_period_end, canceled, provider_ref FROM subscriptions WHERE user_id = ?1",
                params![user],
                |r| {
                    let end: String = r.get(3)?;
                    Ok(SubscriptionRow {
                        user_id: r.get(0)?,
                        plan_id: r.get(1)?,
                        provider: r.get(2)?,
                        current_period_end: parse_time(&end),
                        canceled: r.get::<_, i64>(4)? != 0,
                        provider_ref: r.get(5)?,
                        username: None,
                    })
                },
            )
            .optional()?)
    }

    /// Administrator grant: `plan` until `until`, or remove with `None`.
    pub fn set_subscription(&self, user: &str, grant: Option<(&str, DateTime<Utc>)>) -> anyhow::Result<()> {
        let conn = self.lock_conn();
        match grant {
            Some((plan, until)) => conn.execute(
                "INSERT INTO subscriptions (user_id, plan_id, provider, provider_ref, current_period_end, canceled, updated_at)
                 VALUES (?1, ?2, 'admin', NULL, ?3, 0, ?4)
                 ON CONFLICT(user_id) DO UPDATE SET plan_id = excluded.plan_id, provider = 'admin', provider_ref = NULL,
                     current_period_end = excluded.current_period_end, canceled = 0, updated_at = excluded.updated_at",
                params![user, plan, until.to_rfc3339(), Utc::now().to_rfc3339()],
            )?,
            None => conn.execute("DELETE FROM subscriptions WHERE user_id = ?1", params![user])?,
        };
        Ok(())
    }

    pub fn list_subscriptions(&self) -> anyhow::Result<Vec<SubscriptionRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT s.user_id, s.plan_id, s.provider, s.current_period_end, s.canceled, u.username, s.provider_ref
             FROM subscriptions s LEFT JOIN users u ON u.id = s.user_id
             ORDER BY s.current_period_end DESC LIMIT 500",
        )?;
        let rows = stmt.query_map([], |r| {
            let end: String = r.get(3)?;
            Ok(SubscriptionRow {
                user_id: r.get(0)?,
                plan_id: r.get(1)?,
                provider: r.get(2)?,
                current_period_end: parse_time(&end),
                canceled: r.get::<_, i64>(4)? != 0,
                provider_ref: r.get(6)?,
                username: r.get(5)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn recent_billing_orders(&self, limit: u32) -> anyhow::Result<Vec<BillingOrder>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(&format!(
            "SELECT {ORDER_COLUMNS} FROM billing_orders ORDER BY created_at DESC LIMIT ?1"
        ))?;
        let rows = stmt.query_map(params![limit], map_order)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Relay bytes the user's clients reported this calendar month (UTC).
    pub fn add_relay_usage(&self, user: &str, bytes: u64) -> anyhow::Result<()> {
        if bytes == 0 {
            return Ok(());
        }
        self.lock_conn().execute(
            "INSERT INTO relay_usage_monthly (user_id, month, bytes) VALUES (?1, ?2, ?3)
             ON CONFLICT(user_id, month) DO UPDATE SET bytes = bytes + excluded.bytes",
            params![user, Utc::now().format("%Y-%m").to_string(), bytes.min(i64::MAX as u64) as i64],
        )?;
        Ok(())
    }

    pub fn relay_usage_this_month(&self, user: &str) -> anyhow::Result<u64> {
        let n: Option<i64> = self
            .lock_conn()
            .query_row(
                "SELECT bytes FROM relay_usage_monthly WHERE user_id = ?1 AND month = ?2",
                params![user, Utc::now().format("%Y-%m").to_string()],
                |r| r.get(0),
            )
            .optional()?;
        Ok(n.unwrap_or(0).max(0) as u64)
    }

    /// Bytes of the user's own items stored in the cloud (personal drawer).
    pub fn cloud_bytes(&self, user: &str) -> anyhow::Result<u64> {
        let n: i64 = self.lock_conn().query_row(
            "SELECT COALESCE(SUM(size), 0) FROM drawer_items WHERE user_id = ?1 AND team_id IS NULL AND cloud_ready = 1",
            params![user],
            |r| r.get(0),
        )?;
        Ok(n.max(0) as u64)
    }

    /// Teams the user owns.
    pub fn count_owned_teams(&self, user: &str) -> anyhow::Result<u64> {
        let n: i64 = self.lock_conn().query_row(
            "SELECT COUNT(*) FROM team_members WHERE user_id = ?1 AND role = 'owner'",
            params![user],
            |r| r.get(0),
        )?;
        Ok(n.max(0) as u64)
    }

    pub fn team_owner_id(&self, team: &str) -> anyhow::Result<Option<String>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT user_id FROM team_members WHERE team_id = ?1 AND role = 'owner'",
                params![team],
                |r| r.get(0),
            )
            .optional()?)
    }
}

impl Database {
    /// Read atomic UTC-month snapshots from a trusted, read-only volume.
    /// A watermark and its account charge always advance together. Never
    /// retroactively attribute traffic from an unknown or ambiguous device.
    pub fn import_relay_usage(&self, directory: &std::path::Path) -> anyhow::Result<()> {
        let month = Utc::now().format("%Y-%m").to_string();
        let raw = match std::fs::read(directory.join(format!("{month}.json"))) {
            Ok(data) => data,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        let totals: std::collections::BTreeMap<String, i64> = serde_json::from_slice(&raw)?;
        let mut db = self.lock_conn();
        let tx = db.transaction()?;
        for (node, bytes) in totals {
            anyhow::ensure!(node.len() == 64 && node.bytes().all(|b| b.is_ascii_hexdigit()) && bytes >= 0);
            let previous: i64 = tx.query_row(
                "SELECT bytes FROM relay_node_totals WHERE month = ?1 AND node = ?2",
                params![month, node], |row| row.get(0),
            ).optional()?.unwrap_or(0);
            if bytes <= previous { continue; }
            tx.execute(
                "INSERT OR REPLACE INTO relay_node_totals(month, node, bytes) VALUES (?1, ?2, ?3)",
                params![month, node, bytes],
            )?;
            tx.execute(
                "INSERT INTO relay_usage_monthly(user_id, month, bytes)
                 SELECT MIN(user_id), ?2, ?3 FROM devices WHERE iroh_node_id = ?1 HAVING COUNT(DISTINCT user_id) = 1
                 ON CONFLICT(user_id, month) DO UPDATE SET bytes = bytes + excluded.bytes",
                params![node, month, bytes - previous],
            )?;
        }
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod relay_meter_tests {
    use super::*;
    use protocol::{DevicePlatform, RegisterDeviceRequest};

    #[test]
    fn snapshots_are_idempotent_and_only_assigned_to_unique_accounts() -> anyhow::Result<()> {
        let db = Database::open(":memory:")?;
        let dir = tempfile::tempdir()?;
        let file = dir.path().join(format!("{}.json", Utc::now().format("%Y-%m")));
        let node = "a".repeat(64);
        let update = |n| -> anyhow::Result<()> {
            std::fs::write(&file, serde_json::json!({(node.clone()): n}).to_string())?;
            db.import_relay_usage(dir.path())
        };
        let register = |id: &str| -> anyhow::Result<()> {
            db.create_user(id, id, "not-used")?;
            db.upsert_device(id, &RegisterDeviceRequest {
                device_id: None, name: "test".into(), platform: DevicePlatform::Macos,
                iroh_node_id: Some(node.clone()), iroh_relay_url: None, direct_addrs: vec![], app_version: None,
            })?;
            Ok(())
        };
        update(10)?;
        register("first")?;
        update(30)?;
        update(30)?;
        update(25)?;
        update(40)?;
        register("second")?;
        update(80)?;
        assert_eq!(db.relay_usage_this_month("first")?, 30);
        assert_eq!(db.relay_usage_this_month("second")?, 0);
        Ok(())
    }
}
