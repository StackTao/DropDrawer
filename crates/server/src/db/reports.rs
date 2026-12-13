//! Abuse reports on public shares, takedowns and the blocked-content list.
//!
//! A takedown keeps the share row (so the owner still sees it and the admin
//! can restore it) and marks it with `taken_down_at`. Blocked content is keyed
//! by `sha256:<hex>` / `blake3:<hex>`, so the same bytes stay offline when
//! someone else uploads and shares them.

use chrono::{DateTime, Utc};
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;
use uuid::Uuid;

use super::{parse_opt_ts, parse_ts, Database};

/// Open reports kept at once; past this, new reports are refused until an
/// admin works through the queue.
pub const MAX_OPEN_REPORTS: i64 = 10_000;
/// Resolved reports kept for reference; older ones are pruned on insert.
const MAX_RESOLVED_REPORTS: i64 = 5_000;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS share_reports (
             id TEXT PRIMARY KEY,
             share_code TEXT NOT NULL,
             reason TEXT NOT NULL,
             detail TEXT,
             contact TEXT,
             reporter TEXT NOT NULL,
             status TEXT NOT NULL DEFAULT 'open',
             created_at TEXT NOT NULL,
             resolved_at TEXT,
             resolved_by TEXT
         );
         CREATE INDEX IF NOT EXISTS idx_share_reports_status
             ON share_reports(status, created_at DESC);
         CREATE UNIQUE INDEX IF NOT EXISTS idx_share_reports_once
             ON share_reports(share_code, reporter) WHERE status = 'open';
         CREATE TABLE IF NOT EXISTS share_traffic (
             user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
             bytes INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS blocked_content (
             hash TEXT PRIMARY KEY,
             share_code TEXT,
             created_at TEXT NOT NULL,
             created_by TEXT NOT NULL
         );",
    )?;
    if !conn.prepare("SELECT 1 FROM pragma_table_info('blocked_content') WHERE name='reason'")?.exists([])? {
        conn.execute("ALTER TABLE blocked_content ADD COLUMN reason TEXT", [])?;
    }
    if !conn.prepare("SELECT 1 FROM pragma_table_info('share_reports') WHERE name='item_ids'")?.exists([])? {
        conn.execute("ALTER TABLE share_reports ADD COLUMN item_ids TEXT", [])?;
    }
    let has_column = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('share_links') WHERE name = 'taken_down_at')",
        [],
        |r| r.get::<_, bool>(0),
    )?;
    if !has_column {
        conn.execute("ALTER TABLE share_links ADD COLUMN taken_down_at TEXT", [])?;
    }
    Ok(())
}

/// A report as the admin console shows it. The reporter's address is only
/// kept as a hash for de-duplication and never returned.
#[derive(Debug, Clone, Serialize)]
pub struct ShareReportRow {
    pub id: String,
    pub share_code: String,
    pub item_ids: Vec<String>,
    pub reason: String,
    pub detail: Option<String>,
    pub contact: Option<String>,
    pub status: String,
    pub created_at: DateTime<Utc>,
    pub resolved_at: Option<DateTime<Utc>>,
    pub resolved_by: Option<String>,
    /// `None` once the share itself was deleted.
    pub owner_id: Option<String>,
    pub owner_username: Option<String>,
    pub share_title: Option<String>,
    pub file_names: Vec<String>,
    pub taken_down: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct BlockedContentRow {
    pub hash: String,
    pub reason: Option<String>,
    pub share_code: Option<String>,
    pub created_at: DateTime<Utc>,
    pub created_by: String,
}

/// Outcome of filing a report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReportFiled {
    Stored,
    /// This reporter already has an open report on the share.
    Duplicate,
    /// The moderation queue is full.
    QueueFull,
}

/// Matches drawer items whose content is on the blocked list.
const ITEM_BLOCKED: &str = "EXISTS(SELECT 1 FROM blocked_content b
     WHERE b.hash COLLATE NOCASE IN ('sha256:' || d.content_sha256, 'blake3:' || d.blake3_hash))";

impl Database {
    pub fn record_share_bytes(&self, code: &str, bytes: u64) -> anyhow::Result<()> {
        self.lock_conn().execute(
            "INSERT INTO share_traffic(user_id, bytes)
             SELECT user_id, ?2 FROM share_links WHERE code = ?1
             ON CONFLICT(user_id) DO UPDATE SET bytes = bytes + excluded.bytes",
            params![code, bytes],
        )?;
        Ok(())
    }

    pub fn share_download_bytes(&self, user_id: &str) -> anyhow::Result<u64> {
        Ok(self.lock_conn().query_row(
            "SELECT bytes FROM share_traffic WHERE user_id = ?1", [user_id], |r| r.get(0),
        ).optional()?.unwrap_or(0))
    }

    pub(crate) fn content_blocked(&self, blake3: Option<&str>, sha256: Option<&str>) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT 1 FROM blocked_content WHERE hash COLLATE NOCASE IN ('blake3:' || ?1, 'sha256:' || ?2)"
        )?;
        Ok(stmt.exists(params![blake3, sha256])?)
    }

    pub fn file_share_report(
        &self,
        share_code: &str,
        reason: &str,
        detail: Option<&str>,
        contact: Option<&str>,
        reporter: &str,
    ) -> anyhow::Result<ReportFiled> {
        let conn = self.lock_conn();
        let open: i64 = conn.query_row(
            "SELECT COUNT(*) FROM share_reports WHERE status = 'open'",
            [],
            |r| r.get(0),
        )?;
        if open >= MAX_OPEN_REPORTS {
            return Ok(ReportFiled::QueueFull);
        }
        let inserted = conn.execute(
            "INSERT OR IGNORE INTO share_reports
                 (id, share_code, reason, detail, contact, reporter, status, created_at, item_ids)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'open', ?7,
                     (SELECT json_group_array(item_id) FROM (
                         SELECT item_id FROM share_links WHERE code = ?2
                         UNION SELECT item_id FROM share_link_items WHERE share_code = ?2
                     )))",
            params![
                Uuid::new_v4().to_string(),
                share_code,
                reason,
                detail,
                contact,
                reporter,
                Utc::now().to_rfc3339()
            ],
        )?;
        conn.execute(
            "DELETE FROM share_reports WHERE status != 'open' AND id NOT IN (
                 SELECT id FROM share_reports WHERE status != 'open'
                 ORDER BY created_at DESC LIMIT ?1)",
            params![MAX_RESOLVED_REPORTS],
        )?;
        Ok(if inserted > 0 { ReportFiled::Stored } else { ReportFiled::Duplicate })
    }

    pub fn list_share_reports(&self, status: Option<&str>) -> anyhow::Result<Vec<ShareReportRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT r.id, r.share_code, r.reason, r.detail, r.contact, r.status, r.created_at,
                    r.resolved_at, r.resolved_by, s.user_id, u.username, s.title,
                    (SELECT json_group_array(d.name) FROM drawer_items d
                      WHERE d.id = s.item_id
                         OR d.id IN (SELECT item_id FROM share_link_items WHERE share_code = s.code)),
                    s.taken_down_at IS NOT NULL, r.item_ids
             FROM share_reports r
             LEFT JOIN share_links s ON s.code = r.share_code
             LEFT JOIN users u ON u.id = s.user_id
             WHERE ?1 IS NULL OR r.status = ?1
             ORDER BY r.status = 'open' DESC, r.created_at DESC
             LIMIT 1000",
        )?;
        let rows = stmt.query_map(params![status], |row| {
            let names: Option<String> = row.get(12)?;
            Ok(ShareReportRow {
                id: row.get(0)?,
                share_code: row.get(1)?,
                reason: row.get(2)?,
                detail: row.get(3)?,
                contact: row.get(4)?,
                status: row.get(5)?,
                created_at: parse_ts(&row.get::<_, String>(6)?),
                resolved_at: parse_opt_ts(row.get(7)?),
                resolved_by: row.get(8)?,
                owner_id: row.get(9)?,
                owner_username: row.get(10)?,
                share_title: row.get(11)?,
                file_names: names
                    .and_then(|n| serde_json::from_str(&n).ok())
                    .unwrap_or_default(),
                taken_down: row.get::<_, Option<bool>>(13)?.unwrap_or(false),
                item_ids: row.get::<_, Option<String>>(14)?
                    .and_then(|ids| serde_json::from_str(&ids).ok()).unwrap_or_default(),
            })
        })?;
        rows.collect::<Result<_, _>>().map_err(Into::into)
    }

    /// Different reporters with an open report on the share.
    pub fn open_reporters(&self, share_code: &str) -> anyhow::Result<u64> {
        let conn = self.lock_conn();
        Ok(conn.query_row(
            "SELECT COUNT(DISTINCT reporter) FROM share_reports WHERE share_code = ?1 AND status = 'open'",
            params![share_code],
            |r| r.get(0),
        )?)
    }

    /// Whether an admin already took action on reports about this share.
    pub fn share_has_actioned_reports(&self, share_code: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        Ok(conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM share_reports WHERE share_code = ?1 AND status = 'actioned')",
            params![share_code],
            |r| r.get(0),
        )?)
    }

    /// Share links the user created since `since`, for the daily cap.
    pub fn count_shares_since(&self, user_id: &str, since: DateTime<Utc>) -> anyhow::Result<u64> {
        let conn = self.lock_conn();
        Ok(conn.query_row(
            "SELECT COUNT(*) FROM share_links WHERE user_id = ?1 AND created_at >= ?2",
            params![user_id, since.to_rfc3339()],
            |r| r.get(0),
        )?)
    }

    pub fn user_created_at(&self, user_id: &str) -> anyhow::Result<Option<DateTime<Utc>>> {
        let conn = self.lock_conn();
        let raw: Option<String> = conn
            .query_row("SELECT created_at FROM users WHERE id = ?1", params![user_id], |r| r.get(0))
            .optional()?;
        Ok(raw.map(|r| parse_ts(&r)))
    }

    /// Share code of a report, if it exists.
    pub fn share_report_code(&self, id: &str) -> anyhow::Result<Option<String>> {
        let conn = self.lock_conn();
        conn.query_row("SELECT share_code FROM share_reports WHERE id = ?1 AND status = 'open'", params![id], |r| r.get(0))
            .optional()
            .map_err(Into::into)
    }

    /// Closes every open report on the share with `status`.
    pub fn resolve_share_reports(&self, share_code: &str, status: &str, by: &str) -> anyhow::Result<usize> {
        let conn = self.lock_conn();
        Ok(conn.execute(
            "UPDATE share_reports SET status = ?2, resolved_at = ?3, resolved_by = ?4
             WHERE share_code = ?1 AND status = 'open'",
            params![share_code, status, Utc::now().to_rfc3339(), by],
        )?)
    }

    /// Takes the share offline (`down`) or restores it. False if no such share.
    pub fn set_share_taken_down(&self, code: &str, down: bool) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let at = down.then(|| Utc::now().to_rfc3339());
        Ok(conn.execute("UPDATE share_links SET taken_down_at = ?2 WHERE code = ?1", params![code, at])? > 0)
    }

    /// Adds the content hashes of every item in the share to the blocked list.
    /// Returns how many new hashes were blocked.
    pub fn block_share_content(&self, code: &str, by: &str, report_id: &str) -> anyhow::Result<usize> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT 'sha256:' || d.content_sha256, 'blake3:' || d.blake3_hash
             FROM drawer_items d, share_links s
             WHERE s.code = ?1
               AND (d.id = s.item_id OR d.id IN (SELECT item_id FROM share_link_items WHERE share_code = ?1))",
        )?;
        let hashes: Vec<String> = stmt
            .query_map(params![code], |r| Ok([r.get::<_, Option<String>>(0)?, r.get::<_, Option<String>>(1)?]))?
            .collect::<Result<Vec<_>, _>>()?
            .into_iter()
            .flatten()
            .flatten()
            .filter(|h| h.len() > "sha256:".len())
            .collect();
        let now = Utc::now().to_rfc3339();
        let mut added = 0;
        for hash in hashes {
            added += conn.execute(
                "INSERT OR IGNORE INTO blocked_content (hash, share_code, created_at, created_by, reason)
                 VALUES (lower(?1), ?2, ?3, ?4, (SELECT reason FROM share_reports WHERE id=?5))",
                params![hash, code, now, by, report_id],
            )?;
        }
        Ok(added)
    }

    pub fn list_blocked_content(&self) -> anyhow::Result<Vec<BlockedContentRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT hash, share_code, created_at, created_by, reason FROM blocked_content
             ORDER BY created_at DESC LIMIT 1000",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(BlockedContentRow {
                hash: r.get(0)?,
                reason: r.get(4)?,
                share_code: r.get(1)?,
                created_at: parse_ts(&r.get::<_, String>(2)?),
                created_by: r.get(3)?,
            })
        })?;
        rows.collect::<Result<_, _>>().map_err(Into::into)
    }

    pub fn unblock_content(&self, hash: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        Ok(conn.execute("DELETE FROM blocked_content WHERE hash = ?1", params![hash])? > 0)
    }

    /// Whether the share was taken down or holds blocked content.
    pub fn share_removed(&self, code: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let sql = format!(
            "SELECT EXISTS(SELECT 1 FROM share_links WHERE code = ?1 AND taken_down_at IS NOT NULL)
                 OR EXISTS(SELECT 1 FROM drawer_items d, share_links s
                    WHERE s.code = ?1
                      AND (d.id = s.item_id OR d.id IN (SELECT item_id FROM share_link_items WHERE share_code = ?1))
                      AND {ITEM_BLOCKED})"
        );
        Ok(conn.query_row(&sql, params![code], |r| r.get(0))?)
    }

    /// Whether any of the user's items holds blocked content.
    pub fn items_blocked(&self, user_id: &str, item_ids: &[String]) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let sql = format!(
            "SELECT EXISTS(SELECT 1 FROM drawer_items d, json_each(?2) ids
                 WHERE d.user_id = ?1 AND d.id = ids.value AND {ITEM_BLOCKED})"
        );
        Ok(conn.query_row(&sql, params![user_id, serde_json::to_string(item_ids)?], |r| r.get(0))?)
    }
}
