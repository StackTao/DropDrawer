//! Daily transfer totals for the admin console, kept for 90 days.

use chrono::{Duration, Utc};
use protocol::TransferReport;
use rusqlite::{params, Connection};
use serde::Serialize;

use super::Database;

const KEEP_DAYS: i64 = 90;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS transfer_daily (
             day TEXT NOT NULL,
             direction TEXT NOT NULL,
             path TEXT NOT NULL,
             outcome TEXT NOT NULL,
             count INTEGER NOT NULL DEFAULT 0,
             bytes INTEGER NOT NULL DEFAULT 0,
             duration_ms INTEGER NOT NULL DEFAULT 0,
             PRIMARY KEY (day, direction, path, outcome)
         );",
    )
}

/// Totals per transfer path over the requested days.
#[derive(Debug, Clone, Serialize)]
pub struct TransferSummaryRow {
    pub path: String,
    pub ok: u64,
    pub failed: u64,
    pub cancelled: u64,
    /// Bytes and time of successful transfers.
    pub bytes: u64,
    pub duration_ms: u64,
}

impl Database {
    pub fn record_transfers(&self, reports: &[TransferReport]) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let today = Utc::now().format("%Y-%m-%d").to_string();
        for r in reports {
            let ok = r.outcome == "ok";
            tx.execute(
                "INSERT INTO transfer_daily (day, direction, path, outcome, count, bytes, duration_ms)
                 VALUES (?1, ?2, ?3, ?4, 1, ?5, ?6)
                 ON CONFLICT(day, direction, path, outcome) DO UPDATE SET
                     count = count + 1, bytes = bytes + excluded.bytes, duration_ms = duration_ms + excluded.duration_ms",
                params![
                    today,
                    r.direction,
                    r.path,
                    r.outcome,
                    if ok && r.direct_bytes.is_none() { r.bytes.min(i64::MAX as u64) as i64 } else { 0 },
                    if ok { r.duration_ms.min(i64::MAX as u64) as i64 } else { 0 }
                ],
            )?;
            if ok && r.direct_bytes.is_some() {
                for (path, bytes) in crate::telemetry::path_bytes(r) {
                    if bytes == 0 { continue; }
                    tx.execute(
                        "INSERT INTO transfer_daily (day, direction, path, outcome, bytes)
                         VALUES (?1, ?2, ?3, 'ok', ?4)
                         ON CONFLICT(day, direction, path, outcome) DO UPDATE SET bytes = bytes + excluded.bytes",
                        params![today, r.direction, path, bytes.min(i64::MAX as u64) as i64],
                    )?;
                }
            }
        }
        let oldest = (Utc::now() - Duration::days(KEEP_DAYS)).format("%Y-%m-%d").to_string();
        tx.execute("DELETE FROM transfer_daily WHERE day < ?1", params![oldest])?;
        tx.commit()?;
        Ok(())
    }

    pub fn transfer_summary(&self, days: u32) -> anyhow::Result<Vec<TransferSummaryRow>> {
        let conn = self.lock_conn();
        let since = (Utc::now() - Duration::days(i64::from(days.saturating_sub(1)))).format("%Y-%m-%d").to_string();
        let mut stmt = conn.prepare(
            "SELECT path,
                    SUM(CASE WHEN outcome = 'ok' THEN count ELSE 0 END),
                    SUM(CASE WHEN outcome = 'failed' THEN count ELSE 0 END),
                    SUM(CASE WHEN outcome = 'cancelled' THEN count ELSE 0 END),
                    SUM(bytes), SUM(duration_ms)
             FROM transfer_daily WHERE day >= ?1
             GROUP BY path ORDER BY path",
        )?;
        let rows = stmt.query_map(params![since], |r| {
            Ok(TransferSummaryRow {
                path: r.get(0)?,
                ok: r.get::<_, i64>(1)? as u64,
                failed: r.get::<_, i64>(2)? as u64,
                cancelled: r.get::<_, i64>(3)? as u64,
                bytes: r.get::<_, i64>(4)? as u64,
                duration_ms: r.get::<_, i64>(5)? as u64,
            })
        })?;
        rows.collect::<Result<_, _>>().map_err(Into::into)
    }
}
