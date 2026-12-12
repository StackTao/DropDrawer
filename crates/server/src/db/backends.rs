//! Storage backends and the bookkeeping of uploads to them.

use super::*;

impl Database {
    pub fn create_storage_backend(
        &self,
        id: &str,
        user_id: &str,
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
        let conn = self.lock_conn();
        if is_default {
            conn.execute(
                "UPDATE storage_backends SET is_default = 0 WHERE user_id = ?1",
                params![user_id],
            )?;
        }
        conn.execute(
            "INSERT INTO storage_backends (id, user_id, name, config_json, kind, is_default, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![id, user_id, name, sealed, kind, is_default as i32, now.to_rfc3339()],
        )?;
        Ok(StorageBackendRecord {
            id: id.to_string(),
            user_id: user_id.to_string(),
            name: name.to_string(),
            config: config.clone(),
            is_default,
            created_at: now,
        })
    }

    pub fn list_storage_backends(&self, user_id: &str) -> anyhow::Result<Vec<StorageBackendRecord>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT id, user_id, name, config_json, is_default, created_at
             FROM storage_backends WHERE user_id = ?1 ORDER BY is_default DESC, created_at DESC",
        )?;
        let rows = stmt.query_map(params![user_id], |row| self.map_backend_row(row))?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_storage_backend(
        &self,
        backend_id: &str,
        user_id: &str,
    ) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, user_id, name, config_json, is_default, created_at
             FROM storage_backends WHERE id = ?1 AND user_id = ?2",
            params![backend_id, user_id],
            |row| self.map_backend_row(row),
        )
        .optional()
        .map_err(Into::into)
    }

    /// Only metadata for previously uploaded objects is needed to verify Drive ownership.
    pub(crate) fn drive_owner_samples(&self, backend: &str, user: &str) -> anyhow::Result<Vec<String>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT storage_path FROM drawer_items WHERE storage_backend_id = ?1 AND user_id = ?2
             AND cloud_ready = 1 AND storage_path <> '' ORDER BY created_at DESC LIMIT 3",
        )?;
        Ok(stmt.query_map(params![backend, user], |row| row.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    pub fn get_default_storage_backend(
        &self,
        user_id: &str,
    ) -> anyhow::Result<Option<StorageBackendRecord>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, user_id, name, config_json, is_default, created_at
             FROM storage_backends WHERE user_id = ?1 ORDER BY is_default DESC, created_at ASC LIMIT 1",
            params![user_id],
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
                "SELECT config_json, name FROM storage_backends WHERE id = ?1 AND user_id = ?2",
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
            "UPDATE storage_backends SET name = ?3, config_json = ?4, kind = ?5
             WHERE id = ?1 AND user_id = ?2",
            params![backend_id, user_id, name.unwrap_or(&current_name), sealed, kind],
        )?;
        tx.commit()?;
        Ok(affected > 0)
    }

    pub fn set_default_storage_backend(&self, backend_id: &str, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        // The same statement checks ownership and changes the default. A missing
        // or foreign ID cannot clear any of this account's existing settings.
        let affected = conn.execute(
            "UPDATE storage_backends SET is_default = (id = ?1)
             WHERE user_id = ?2 AND EXISTS (
                 SELECT 1 FROM storage_backends WHERE id = ?1 AND user_id = ?2
             )",
            params![backend_id, user_id],
        )?;
        Ok(affected > 0)
    }

    pub(crate) fn begin_storage_upload(&self, item: &str, user: &str, backend: &str) -> anyhow::Result<Option<ActiveStorageUpload>> {
        let pinned = self.lock_conn().execute(
            "INSERT INTO active_storage_uploads (item_id, backend_id)
             SELECT ?1, id FROM storage_backends WHERE user_id = ?2 AND id = ?3",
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
            "SELECT b.user_id, o.backend_id, o.remote_key FROM direct_upload_objects o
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

    pub fn delete_storage_backend(&self, backend_id: &str, user_id: &str) -> anyhow::Result<BackendDeletion> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let refs = tx.query_row(
            "SELECT COUNT(*) FROM drawer_items WHERE user_id = ?2
             AND (storage_backend_id = ?1
                  OR id IN (SELECT item_id FROM active_storage_uploads WHERE backend_id = ?1)
                  OR id IN (SELECT item_id FROM storage_upload_plans WHERE backend_id = ?1 AND expires_at > ?3))",
            params![backend_id, user_id, Utc::now().timestamp()], |row| row.get(0),
        )?;
        if refs > 0 {
            return Ok(BackendDeletion::InUse(refs));
        }
        let affected = tx.execute(
            "DELETE FROM storage_backends WHERE id = ?1 AND user_id = ?2",
            params![backend_id, user_id],
        )?;
        tx.commit()?;
        Ok(if affected > 0 { BackendDeletion::Deleted } else { BackendDeletion::Missing })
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
