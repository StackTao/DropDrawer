//! End-to-end encryption key records (docs/E2EE.md §3, §4.1). Everything here
//! is already ciphertext or a public key: the server can't open any of it.

use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;

use super::Database;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS e2ee_accounts (
             user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
             key_epoch INTEGER NOT NULL,
             recovery_wrapped_key TEXT,
             created_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS e2ee_device_keys (
             device_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
             user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
             public_key TEXT NOT NULL,
             wrapped_account_key TEXT,
             key_epoch INTEGER NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_e2ee_device_keys_user ON e2ee_device_keys(user_id);",
    )?;
    let has_column: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('drawer_items') WHERE name = 'encryption')",
        [],
        |r| r.get(0),
    )?;
    if !has_column {
        conn.execute("ALTER TABLE drawer_items ADD COLUMN encryption TEXT", [])?;
    }
    // Share links to encrypted items (§4.4): the id the link's key is derived
    // from, and each item's content key wrapped by that key.
    // The epoch is that of the account key the link's key came from.
    let columns = [
        ("share_links", "e2ee_key_id", "TEXT"),
        ("share_links", "e2ee_key_epoch", "INTEGER"),
        ("share_link_items", "wrapped_key", "TEXT"),
        // Proof from the last rotation that it was made with the previous key.
        ("e2ee_accounts", "rotation_proof", "TEXT"),
    ];
    for (table, column, kind) in columns {
        let exists: bool = conn.query_row(
            &format!("SELECT EXISTS(SELECT 1 FROM pragma_table_info('{table}') WHERE name = '{column}')"),
            [],
            |r| r.get(0),
        )?;
        if !exists {
            conn.execute(&format!("ALTER TABLE {table} ADD COLUMN {column} {kind}"), [])?;
        }
    }
    Ok(())
}

/// A share link's key id and its items' wrapped content keys.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ShareItemKeys {
    pub key_id: Option<String>,
    pub items: std::collections::HashMap<String, String>,
}

impl Database {
    /// The key id and key epoch of each of `user_id`'s links to encrypted
    /// items. Links from before rotation existed have epoch 1.
    pub fn share_key_ids(&self, user_id: &str) -> anyhow::Result<std::collections::HashMap<String, (String, i64)>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT code, e2ee_key_id, COALESCE(e2ee_key_epoch, 1) FROM share_links
             WHERE user_id = ?1 AND e2ee_key_id IS NOT NULL",
        )?;
        let rows = stmt.query_map(params![user_id], |r| Ok((r.get::<_, String>(0)?, (r.get(1)?, r.get(2)?))))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn share_item_keys(&self, code: &str) -> anyhow::Result<ShareItemKeys> {
        let conn = self.lock_conn();
        let key_id = conn
            .query_row("SELECT e2ee_key_id FROM share_links WHERE code = ?1", params![code], |r| r.get::<_, Option<String>>(0))
            .optional()?
            .flatten();
        let mut stmt = conn.prepare("SELECT item_id, wrapped_key FROM share_link_items WHERE share_code = ?1 AND wrapped_key IS NOT NULL")?;
        let rows = stmt.query_map(params![code], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        Ok(ShareItemKeys { key_id, items: rows.collect::<rusqlite::Result<_>>()? })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct E2eeAccount {
    pub key_epoch: i64,
    pub recovery_wrapped_key: Option<String>,
    pub rotation_proof: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct E2eeDeviceKey {
    pub device_id: String,
    pub device_name: String,
    pub public_key: String,
    /// `None` until another device (or the recovery code) hands it the key.
    pub wrapped_account_key: Option<String>,
    pub key_epoch: i64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum DeviceKeySaved {
    Saved,
    /// No such device in this account.
    NoDevice,
    /// A wrapped key was sent but the account hasn't turned encryption on.
    NotEnabled,
    /// The device registered a different public key since the caller looked.
    KeyChanged,
    /// The caller's account key is from before a rotation.
    StaleEpoch,
}

fn owns_device(conn: &Connection, user: &str, device: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM devices WHERE id = ?1 AND user_id = ?2)",
        params![device, user],
        |r| r.get(0),
    )
}

pub(super) fn account(conn: &Connection, user: &str) -> rusqlite::Result<Option<E2eeAccount>> {
    conn.query_row(
        "SELECT key_epoch, recovery_wrapped_key, rotation_proof FROM e2ee_accounts WHERE user_id = ?1",
        params![user],
        |r| Ok(E2eeAccount { key_epoch: r.get(0)?, recovery_wrapped_key: r.get(1)?, rotation_proof: r.get(2)? }),
    )
    .optional()
}

impl Database {
    pub fn e2ee_account(&self, user: &str) -> anyhow::Result<Option<E2eeAccount>> {
        Ok(account(&self.lock_conn(), user)?)
    }

    /// Turns encryption on for the account, with the first device's copy of
    /// the account key. `Ok(None)` if the device isn't the user's, `Ok(Some(false))`
    /// if encryption was already on.
    pub fn enable_e2ee(
        &self,
        user: &str,
        device: &str,
        public_key: &str,
        wrapped_account_key: &str,
        recovery_wrapped_key: &str,
    ) -> anyhow::Result<Option<bool>> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if !owns_device(&tx, user, device)? {
            return Ok(None);
        }
        let now = Utc::now().to_rfc3339();
        let inserted = tx.execute(
            "INSERT OR IGNORE INTO e2ee_accounts (user_id, key_epoch, recovery_wrapped_key, created_at) VALUES (?1, 1, ?2, ?3)",
            params![user, recovery_wrapped_key, now],
        )?;
        if inserted == 0 {
            return Ok(Some(false));
        }
        tx.execute(
            "INSERT INTO e2ee_device_keys (device_id, user_id, public_key, wrapped_account_key, key_epoch, updated_at)
             VALUES (?1, ?2, ?3, ?4, 1, ?5)
             ON CONFLICT(device_id) DO UPDATE SET public_key = excluded.public_key,
                 wrapped_account_key = excluded.wrapped_account_key, key_epoch = 1, updated_at = excluded.updated_at",
            params![device, user, public_key, wrapped_account_key, now],
        )?;
        tx.commit()?;
        Ok(Some(true))
    }

    /// Every device key record of the account, with the device's name.
    pub fn e2ee_device_keys(&self, user: &str) -> anyhow::Result<Vec<E2eeDeviceKey>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT k.device_id, d.name, k.public_key, k.wrapped_account_key, k.key_epoch
             FROM e2ee_device_keys k JOIN devices d ON d.id = k.device_id
             WHERE k.user_id = ?1 AND d.user_id = ?1 ORDER BY d.name",
        )?;
        let rows = stmt.query_map(params![user], |r| {
            Ok(E2eeDeviceKey {
                device_id: r.get(0)?,
                device_name: r.get(1)?,
                public_key: r.get(2)?,
                wrapped_account_key: r.get(3)?,
                key_epoch: r.get(4)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Records a device's public key, and with `wrapped` its copy of the
    /// account key. A new public key without a wrapped key resets the device
    /// to "waiting for approval"; a wrapped key must be for the key on record
    /// (or the device's first record).
    pub fn set_e2ee_device_key(
        &self,
        user: &str,
        device: &str,
        public_key: &str,
        wrapped: Option<&str>,
        wrapped_epoch: Option<i64>,
    ) -> anyhow::Result<DeviceKeySaved> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if !owns_device(&tx, user, device)? {
            return Ok(DeviceKeySaved::NoDevice);
        }
        let current: Option<(String, Option<String>)> = tx
            .query_row(
                "SELECT public_key, wrapped_account_key FROM e2ee_device_keys WHERE device_id = ?1",
                params![device],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let epoch = account(&tx, user)?.map(|a| a.key_epoch);
        let now = Utc::now().to_rfc3339();
        let (wrapped, epoch) = match (wrapped, epoch) {
            (Some(_), None) => return Ok(DeviceKeySaved::NotEnabled),
            (Some(w), Some(epoch)) => {
                if current.as_ref().is_some_and(|(key, _)| key != public_key) {
                    return Ok(DeviceKeySaved::KeyChanged);
                }
                if wrapped_epoch.is_some_and(|e| e != epoch) {
                    return Ok(DeviceKeySaved::StaleEpoch);
                }
                (Some(w.to_owned()), epoch)
            }
            // Re-registering the same key keeps the copy it already has.
            (None, epoch) => match current {
                Some((key, kept)) if key == public_key => (kept, epoch.unwrap_or(0)),
                _ => (None, epoch.unwrap_or(0)),
            },
        };
        tx.execute(
            "INSERT INTO e2ee_device_keys (device_id, user_id, public_key, wrapped_account_key, key_epoch, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(device_id) DO UPDATE SET public_key = excluded.public_key,
                 wrapped_account_key = excluded.wrapped_account_key, key_epoch = excluded.key_epoch,
                 updated_at = excluded.updated_at",
            params![device, user, public_key, wrapped, epoch, now],
        )?;
        tx.commit()?;
        Ok(DeviceKeySaved::Saved)
    }
}
