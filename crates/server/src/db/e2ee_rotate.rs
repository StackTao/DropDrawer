//! Replacing the account key (docs/E2EE.md §3, §4.2): the new key for each
//! device that keeps it, every item's content key wrapped again, and the new
//! recovery copy, all in one transaction.

use std::collections::{BTreeMap, BTreeSet};

use chrono::Utc;
use rusqlite::params;
use serde::Serialize;

use super::Database;

/// An encrypted item's wrapped content key, for re-wrapping it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct WrappedItemKey {
    pub id: String,
    pub key_id: String,
    pub wrapped_key: String,
}

/// What a rotation needs, already checked for shape.
pub struct Rotation<'a> {
    pub expected_epoch: i64,
    pub recovery_wrapped_key: &'a str,
    /// `rotation_proof` in p2p-core: made with the previous account key.
    pub proof: &'a str,
    /// Device id → the new account key sealed to that device's public key.
    pub devices: &'a BTreeMap<String, String>,
    /// Item id → its content key wrapped by the new account key.
    pub items: &'a BTreeMap<String, String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Rotated {
    /// The new key epoch.
    Done(i64),
    NotEnabled,
    /// Another device rotated first.
    StaleEpoch,
    /// The items aren't exactly the account's encrypted items (one was
    /// added or removed meanwhile): fetch them again.
    ItemsChanged,
    /// A device isn't the account's or never registered a key.
    UnknownDevice,
}

const ITEMS: &str = "SELECT id, encryption FROM drawer_items
     WHERE user_id = ?1 AND team_id IS NULL AND encryption IS NOT NULL";

impl Database {
    /// The account's encrypted items with their wrapped content keys.
    pub fn e2ee_item_keys(&self, user: &str) -> anyhow::Result<Vec<WrappedItemKey>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(ITEMS)?;
        let rows = stmt.query_map(params![user], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        let mut out = Vec::new();
        for row in rows {
            let (id, json) = row?;
            let enc: protocol::ItemEncryption = serde_json::from_str(&json)?;
            out.push(WrappedItemKey { id, key_id: enc.key_id, wrapped_key: enc.wrapped_key });
        }
        Ok(out)
    }

    pub fn rotate_e2ee(&self, user: &str, rotation: &Rotation) -> anyhow::Result<Rotated> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let Some(account) = super::e2ee::account(&tx, user)? else {
            return Ok(Rotated::NotEnabled);
        };
        if account.key_epoch != rotation.expected_epoch {
            return Ok(Rotated::StaleEpoch);
        }
        let epoch = account.key_epoch + 1;
        let now = Utc::now().to_rfc3339();

        let items: Vec<(String, String)> = {
            let mut stmt = tx.prepare(ITEMS)?;
            let rows = stmt.query_map(params![user], |r| Ok((r.get(0)?, r.get(1)?)))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        let ids: BTreeSet<&String> = items.iter().map(|(id, _)| id).collect();
        if !ids.iter().copied().eq(rotation.items.keys()) {
            return Ok(Rotated::ItemsChanged);
        }
        for (id, json) in &items {
            let mut enc: protocol::ItemEncryption = serde_json::from_str(json)?;
            enc.wrapped_key = rotation.items[id].clone();
            enc.key_epoch = epoch;
            tx.execute("UPDATE drawer_items SET encryption = ?1 WHERE id = ?2", params![serde_json::to_string(&enc)?, id])?;
        }

        let registered: BTreeMap<String, String> = {
            let mut stmt = tx.prepare("SELECT device_id, public_key FROM e2ee_device_keys WHERE user_id = ?1")?;
            let rows = stmt.query_map(params![user], |r| Ok((r.get(0)?, r.get(1)?)))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        if !rotation.devices.keys().all(|d| registered.contains_key(d)) {
            return Ok(Rotated::UnknownDevice);
        }
        // Devices left out lose the key. One still waiting for approval keeps
        // waiting, now for the new key.
        tx.execute(
            "DELETE FROM e2ee_device_keys WHERE user_id = ?1 AND wrapped_account_key IS NOT NULL",
            params![user],
        )?;
        for (device, sealed) in rotation.devices {
            tx.execute(
                "INSERT INTO e2ee_device_keys (device_id, user_id, public_key, wrapped_account_key, key_epoch, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                 ON CONFLICT(device_id) DO UPDATE SET wrapped_account_key = excluded.wrapped_account_key,
                     key_epoch = excluded.key_epoch, updated_at = excluded.updated_at",
                params![device, user, registered[device], sealed, epoch, now],
            )?;
        }
        tx.execute(
            "UPDATE e2ee_device_keys SET key_epoch = ?1 WHERE user_id = ?2 AND wrapped_account_key IS NULL",
            params![epoch, user],
        )?;
        tx.execute(
            "UPDATE e2ee_accounts SET key_epoch = ?1, recovery_wrapped_key = ?2, rotation_proof = ?3 WHERE user_id = ?4",
            params![epoch, rotation.recovery_wrapped_key, rotation.proof, user],
        )?;
        tx.commit()?;
        Ok(Rotated::Done(epoch))
    }
}
