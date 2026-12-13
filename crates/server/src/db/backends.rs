//! Storage backends and the bookkeeping of uploads to them.
//!
//! A backend belongs to an *owner*: a user ID for the account's own storage,
//! or `team:<id>` (see [`team_owner`]) for a team's. Every function taking an
//! `owner` matches exactly one of the two, so a user's list never shows the
//! team backends they happen to own and the other way round.

use super::*;

const TEAM_OWNER_PREFIX: &str = "team:";

/// The owner key of `team_id`'s storage backends.
pub fn team_owner(team_id: &str) -> String {
    format!("{TEAM_OWNER_PREFIX}{team_id}")
}

/// The team of a `team:<id>` owner key; `None` for a user.
pub fn owner_team(owner: &str) -> Option<&str> {
    owner.strip_prefix(TEAM_OWNER_PREFIX)
}

/// The directory name and object-key prefix of an owner's server-local files.
pub fn storage_namespace(owner: &str) -> String {
    match owner_team(owner) {
        Some(team) => format!("team-{team}"),
        None => owner.to_owned(),
    }
}

/// SQL matching backends of the owner bound to `?n`.
fn owner_sql(n: usize) -> String {
    format!(
        "(CASE WHEN substr(?{n}, 1, 5) = '{TEAM_OWNER_PREFIX}' THEN team_id = substr(?{n}, 6) \
         ELSE (user_id = ?{n} AND team_id IS NULL) END)"
    )
}

const BACKEND_COLUMNS: &str = "id, user_id, name, config_json, is_default, created_at, team_id";

impl Database {
    pub fn create_storage_backend(
        &self,
        id: &str,
        owner: &str,
        name: &str,
        config: &StorageBackendConfig,
        is_default: bool,
    ) -> anyhow::Result<StorageBackendRecord> {
        let now = Utc::now();
        let config_value = serde_json::to_value(config)?;
        let kind = config_value.get("kind").and_then(|k| k.as_str()).map(str::to_owned);
        let sealed = self
            .secrets
            .seal(&backend_context(id), &serde_json::to_string(&config_value)?);
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let team_id = owner_team(owner).map(str::to_owned);
        // A team backend's row names the team owner so the users foreign key
        // holds; ownership transfers move it along (`set_team_member_role`).
        let user_id: String = match &team_id {
            Some(team) => tx
                .query_row(
                    "SELECT user_id FROM team_members WHERE team_id = ?1 AND role = 'owner'",
                    params![team],
                    |r| r.get(0),
                )
                .optional()?
                .ok_or_else(|| anyhow::anyhow!("team has no owner"))?,
            None => owner.to_owned(),
        };
        if is_default {
            tx.execute(
                &format!("UPDATE storage_backends SET is_default = 0 WHERE {}", owner_sql(1)),
                params![owner],
            )?;
        }
        tx.execute(
            "INSERT INTO storage_backends (id, user_id, name, config_json, kind, is_default, created_at, team_id)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![id, user_id, name, sealed, kind, is_default as i32, now.to_rfc3339(), team_id],
        )?;
        tx.commit()?;
        Ok(StorageBackendRecord {
            id: id.to_string(),
            team_id,
            user_id,
            name: name.to_string(),
            config: config.clone(),
            is_default,
            created_at: now,
        })
    }

    pub fn list_storage_backends(&self, owner: &str) -> anyhow::Result<Vec<StorageBackendRecord>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(&format!(
            "SELECT {BACKEND_COLUMNS}
             FROM storage_backends WHERE {} ORDER BY is_default DESC, created_at DESC",
            owner_sql(1)
        ))?;
        let rows = stmt.query_map(params![owner], |row| self.map_backend_row(row))?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_storage_backend(
        &self,
        backend_id: &str,
        owner: &str,
    ) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            &format!("SELECT {BACKEND_COLUMNS} FROM storage_backends WHERE id = ?1 AND {}", owner_sql(2)),
            params![backend_id, owner],
            |row| self.map_backend_row(row),
        )
        .optional()
        .map_err(Into::into)
    }

    /// Any backend by ID, for the server's own cleanup of objects it recorded.
    pub(crate) fn get_storage_backend_by_id(&self, backend_id: &str) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            &format!("SELECT {BACKEND_COLUMNS} FROM storage_backends WHERE id = ?1"),
            params![backend_id],
            |row| self.map_backend_row(row),
        )
        .optional()
        .map_err(Into::into)
    }

    /// The backend an item's file is stored in. Personal items use the putter's
    /// own backends; team items the team's, or (items from before team storage)
    /// the putter's own.
    pub fn get_item_backend(
        &self,
        backend_id: &str,
        item: &DrawerItemRow,
    ) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            &format!(
                "SELECT {BACKEND_COLUMNS} FROM storage_backends WHERE id = ?1
                 AND ((team_id IS NULL AND user_id = ?2) OR (?3 IS NOT NULL AND team_id = ?3))"
            ),
            params![backend_id, item.user_id, item.team_id],
            |row| self.map_backend_row(row),
        )
        .optional()
        .map_err(Into::into)
    }

    /// Only metadata for previously uploaded objects is needed to verify Drive ownership.
    pub(crate) fn drive_owner_samples(&self, backend: &str) -> anyhow::Result<Vec<String>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT storage_path FROM drawer_items WHERE storage_backend_id = ?1
             AND cloud_ready = 1 AND storage_path <> '' ORDER BY created_at DESC LIMIT 3",
        )?;
        Ok(stmt.query_map(params![backend], |row| row.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    pub fn get_default_storage_backend(
        &self,
        owner: &str,
    ) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            &format!(
                "SELECT {BACKEND_COLUMNS} FROM storage_backends WHERE {}
                 ORDER BY is_default DESC, created_at ASC LIMIT 1",
                owner_sql(1)
            ),
            params![owner],
            |row| self.map_backend_row(row),
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn update_storage_backend(
        &self,
        backend_id: &str,
        user_id: &str,
        name: &str,
        patch: &serde_json::Map<String, serde_json::Value>,
    ) -> anyhow::Result<bool> {
        self.patch_storage_backend(backend_id, user_id, Some(name), patch, None)
    }

    /// Stores rotated provider credentials only if the credentials used for
    /// the refresh still match the stored configuration.
    pub(crate) fn patch_storage_backend_config_if_current(
        &self,
        backend_id: &str,
        user_id: &str,
        expected: &[(&str, &str)],
        patch: &serde_json::Map<String, serde_json::Value>,
    ) -> anyhow::Result<bool> {
        self.patch_storage_backend(backend_id, user_id, None, patch, Some(expected))
    }

    pub(super) fn patch_storage_backend(
        &self,
        backend_id: &str,
        user_id: &str,
        name: Option<&str>,
        patch: &serde_json::Map<String, serde_json::Value>,
        expected: Option<&[(&str, &str)]>,
    ) -> anyhow::Result<bool> {
        let context = backend_context(backend_id);
        let mut conn = self.lock_conn();
        // Read, patch and write under one transaction (and the connection lock),
        // so concurrent edits cannot interleave with the decrypt / re-encrypt.
        let tx = conn.transaction()?;
        let stored: Option<(String, String)> = tx
            .query_row(
                &format!("SELECT config_json, name FROM storage_backends WHERE id = ?1 AND {}", owner_sql(2)),
                params![backend_id, user_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        let Some((stored, current_name)) = stored else {
            return Ok(false);
        };
        let mut config: serde_json::Value = serde_json::from_str(&self.secrets.open(&context, &stored)?)?;
        if expected.is_some_and(|fields| {
            fields.iter().any(|(field, value)| {
                config.get(*field).and_then(|v| v.as_str()).unwrap_or("").trim() != *value
            })
        }) {
            return Ok(false);
        }
        merge_patch(&mut config, &serde_json::Value::Object(patch.clone()));
        let kind = config.get("kind").and_then(|k| k.as_str()).map(str::to_owned);
        let sealed = self.secrets.seal(&context, &serde_json::to_string(&config)?);
        let affected = tx.execute(
            &format!(
                "UPDATE storage_backends SET name = ?3, config_json = ?4, kind = ?5 WHERE id = ?1 AND {}",
                owner_sql(2)
            ),
            params![backend_id, user_id, name.unwrap_or(&current_name), sealed, kind],
        )?;
        tx.commit()?;
        Ok(affected > 0)
    }

    pub fn set_default_storage_backend(&self, backend_id: &str, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        // The same statement checks ownership and changes the default. A missing
        // or foreign ID cannot clear any of this account's existing settings.
        let owner_match = owner_sql(2);
        let affected = conn.execute(
            &format!(
                "UPDATE storage_backends SET is_default = (id = ?1)
                 WHERE {owner_match} AND EXISTS (
                     SELECT 1 FROM storage_backends WHERE id = ?1 AND {owner_match}
                 )"
            ),
            params![backend_id, user_id],
        )?;
        Ok(affected > 0)
    }

    pub(crate) fn begin_storage_upload(&self, item: &str, user: &str, backend: &str) -> anyhow::Result<Option<ActiveStorageUpload>> {
        let pinned = self.lock_conn().execute(
            &format!(
                "INSERT INTO active_storage_uploads (item_id, backend_id)
                 SELECT ?1, id FROM storage_backends WHERE {} AND id = ?3",
                owner_sql(2)
            ),
            params![item, user, backend],
        )?;
        Ok((pinned > 0).then(|| ActiveStorageUpload { db: self.clone(), item_id: item.to_owned() }))
    }

    /// A client can still be uploading directly after the plan request ends or the server restarts.
    pub(crate) fn record_direct_upload_plan(
        &self,
        item: &str,
        backend: &str,
        remote_key: &str,
        expires_at: i64,
    ) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE storage_upload_plans SET remote_key = '' WHERE item_id = ?1 AND backend_id != ?2",
            params![item, backend],
        )?;
        tx.execute(
            "INSERT INTO storage_upload_plans (item_id, backend_id, remote_key, expires_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(item_id, backend_id) DO UPDATE SET remote_key = excluded.remote_key, expires_at = excluded.expires_at",
            params![item, backend, remote_key, expires_at],
        )?;
        tx.execute(
            "INSERT INTO direct_upload_objects (backend_id, remote_key, expires_at) VALUES (?1, ?2, ?3)",
            params![backend, remote_key, expires_at],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn direct_upload_key_matches(
        &self,
        item: &str,
        backend: &str,
        key: &str,
        legacy: &str,
    ) -> anyhow::Result<bool> {
        Ok(self.lock_conn().query_row(
            "SELECT EXISTS(SELECT 1 FROM storage_upload_plans WHERE item_id = ?1
             AND backend_id = ?2 AND ?3 != '' AND COALESCE(remote_key, ?4) = ?3)",
            params![item, backend, key, legacy],
            |r| r.get(0),
        )?)
    }

    /// Superseded PUT URLs can still write until expiry. Keep their keys across restarts.
    pub(crate) fn expired_superseded_uploads(
        &self,
        now: i64,
    ) -> anyhow::Result<Vec<(String, String, String)>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT CASE WHEN b.team_id IS NULL THEN b.user_id ELSE 'team:' || b.team_id END,
                    o.backend_id, o.remote_key FROM direct_upload_objects o
             JOIN storage_backends b ON b.id = o.backend_id
             WHERE o.expires_at <= ?1 AND NOT EXISTS (
                 SELECT 1 FROM storage_upload_plans p WHERE p.backend_id = o.backend_id AND p.remote_key = o.remote_key
             )",
        )?;
        Ok(stmt
            .query_map([now], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
            .collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn forget_direct_upload_object(
        &self,
        backend: &str,
        key: &str,
    ) -> anyhow::Result<()> {
        self.lock_conn().execute(
            "DELETE FROM direct_upload_objects WHERE backend_id = ?1 AND remote_key = ?2",
            params![backend, key],
        )?;
        Ok(())
    }

    pub fn delete_storage_backend(&self, backend_id: &str, owner: &str) -> anyhow::Result<BackendDeletion> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let owned: bool = tx.query_row(
            &format!("SELECT EXISTS(SELECT 1 FROM storage_backends WHERE id = ?1 AND {})", owner_sql(2)),
            params![backend_id, owner],
            |row| row.get(0),
        )?;
        if !owned {
            return Ok(BackendDeletion::Missing);
        }
        // Any item stored there counts, whoever put it (team backends hold
        // several members' files).
        let refs = tx.query_row(
            "SELECT COUNT(*) FROM drawer_items
             WHERE storage_backend_id = ?1
                OR id IN (SELECT item_id FROM active_storage_uploads WHERE backend_id = ?1)
                OR id IN (SELECT item_id FROM storage_upload_plans WHERE backend_id = ?1 AND expires_at > ?2)",
            params![backend_id, Utc::now().timestamp()], |row| row.get(0),
        )?;
        if refs > 0 {
            return Ok(BackendDeletion::InUse(refs));
        }
        tx.execute("DELETE FROM storage_backends WHERE id = ?1", params![backend_id])?;
        tx.commit()?;
        Ok(BackendDeletion::Deleted)
    }

    pub(super) fn map_backend_row(&self, row: &rusqlite::Row<'_>) -> rusqlite::Result<StorageBackendRecord> {
        let id: String = row.get(0)?;
        let stored: String = row.get(3)?;
        let is_default: i32 = row.get(4)?;
        let created: String = row.get(5)?;
        let conversion = |e: Box<dyn std::error::Error + Send + Sync>| {
            rusqlite::Error::FromSqlConversionFailure(3, rusqlite::types::Type::Text, e)
        };
        let cfg_json = self
            .secrets
            .open(&backend_context(&id), &stored)
            .map_err(|e| conversion(e.into()))?;
        let config: StorageBackendConfig =
            serde_json::from_str(&cfg_json).map_err(|e| conversion(Box::new(e)))?;
        Ok(StorageBackendRecord {
            id,
            team_id: row.get(6)?,
            user_id: row.get(1)?,
            name: row.get(2)?,
            config,
            is_default: is_default != 0,
            created_at: DateTime::parse_from_rfc3339(&created)
                .map(|d| d.with_timezone(&Utc))
                .unwrap_or_else(|_| Utc::now()),
        })
    }

    // ---- Drawer Items ----
}
