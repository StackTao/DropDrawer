//! Which version of the server's terms each user agreed to.

use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension};

use super::Database;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    for column in ["accepted_terms_version", "accepted_terms_at"] {
        let exists = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('users') WHERE name = ?1)",
            [column],
            |r| r.get::<_, bool>(0),
        )?;
        if !exists {
            conn.execute(&format!("ALTER TABLE users ADD COLUMN {column} TEXT"), [])?;
        }
    }
    Ok(())
}

impl Database {
    pub fn accept_terms(&self, user_id: &str, version: &str) -> anyhow::Result<()> {
        let conn = self.lock_conn();
        conn.execute(
            "UPDATE users SET accepted_terms_version = ?2, accepted_terms_at = ?3 WHERE id = ?1",
            params![user_id, version, Utc::now().to_rfc3339()],
        )?;
        Ok(())
    }

    pub fn accepted_terms_version(&self, user_id: &str) -> anyhow::Result<Option<String>> {
        let conn = self.lock_conn();
        Ok(conn
            .query_row("SELECT accepted_terms_version FROM users WHERE id = ?1", params![user_id], |r| r.get(0))
            .optional()?
            .flatten())
    }
}
