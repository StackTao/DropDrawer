//! One-time 6-digit pickup codes that lead to a share link. A share has at
//! most one; it is deleted when used, when it expires and with its share.

use chrono::{Duration, Utc};
use rand::{Rng, rngs::OsRng};
use rusqlite::{Connection, OptionalExtension, params};

use super::Database;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS pickup_codes (
             code TEXT PRIMARY KEY,
             share_code TEXT NOT NULL UNIQUE REFERENCES share_links(code) ON DELETE CASCADE,
             expires_at TEXT NOT NULL
         );",
    )
}

impl Database {
    /// A fresh code for `share_code`, replacing any earlier one.
    pub fn create_pickup_code(
        &self,
        share_code: &str,
        lifetime: Duration,
    ) -> anyhow::Result<String> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute(
            "DELETE FROM pickup_codes WHERE share_code = ?1 OR julianday(expires_at) <= julianday('now')",
            params![share_code],
        )?;
        let expires_at = (Utc::now() + lifetime).to_rfc3339();
        for _ in 0..32 {
            let code = format!("{:06}", OsRng.gen_range(0..1_000_000u32));
            let inserted = tx.execute(
                "INSERT OR IGNORE INTO pickup_codes (code, share_code, expires_at) VALUES (?1, ?2, ?3)",
                params![code, share_code, expires_at],
            )?;
            if inserted == 1 {
                tx.commit()?;
                return Ok(code);
            }
        }
        anyhow::bail!("no free pickup code")
    }

    /// The share behind a live code; the code is used up.
    pub fn redeem_pickup_code(&self, code: &str) -> anyhow::Result<Option<String>> {
        let conn = self.lock_conn();
        conn.query_row(
            "DELETE FROM pickup_codes WHERE code = ?1 AND julianday(expires_at) > julianday('now')
             RETURNING share_code",
            params![code],
            |row| row.get(0),
        )
        .optional()
        .map_err(Into::into)
    }

    #[doc(hidden)]
    pub fn expire_pickup_codes_for_test(&self) -> anyhow::Result<()> {
        let conn = self.lock_conn();
        conn.execute(
            "UPDATE pickup_codes SET expires_at = '2000-01-01T00:00:00+00:00'",
            [],
        )?;
        Ok(())
    }
}
