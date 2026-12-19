//! Drawer items and their cloud copies.

use super::*;

impl Database {
    pub fn create_drawer_item(&self, item: &DrawerItemRow) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let inserted = conn.execute(
            "INSERT INTO drawer_items (
                 id, user_id, owner_device_id, kind, name, size, mime_type,
                 blake3_hash, text_content, thumbnail_base64, transfer_mode,
                 storage_backend_id, storage_path, cloud_ready, expires_at, created_at,
                 target_device_ids, team_id, encryption
             ) SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19
               WHERE ((?18 IS NULL AND
                      (SELECT key_epoch FROM e2ee_accounts WHERE user_id = ?2) IS json_extract(?19, '$.key_epoch'))
                   OR (?18 IS NOT NULL AND EXISTS (SELECT 1 FROM team_members WHERE team_id=?18 AND user_id=?2)
                     AND ((?19 IS NULL AND NOT EXISTS (SELECT 1 FROM team_keys WHERE team_id=?18))
                       OR EXISTS (SELECT 1 FROM team_keys t JOIN team_key_grants g ON g.team_id=t.team_id
                         JOIN e2ee_device_keys k ON k.device_id=g.device_id AND k.user_id=g.user_id
                         WHERE t.team_id=?18 AND t.pending=0 AND t.epoch=json_extract(?19,'$.key_epoch')
                         AND g.user_id=?2 AND g.device_id=?3 AND g.public_key=k.public_key
                         AND k.wrapped_account_key IS NOT NULL))))
                 AND (?12 IS NULL OR EXISTS (SELECT 1 FROM storage_backends WHERE id = ?12
                   AND ((team_id IS NULL AND user_id = ?2) OR team_id = ?18)))",
            params![
                item.id,
                item.user_id,
                item.owner_device_id,
                serde_json::to_string(&item.kind)?,
                item.name,
                item.size as i64,
                item.mime_type,
                item.blake3_hash,
                item.text_content,
                item.thumbnail_base64,
                serde_json::to_string(&item.transfer_mode)?,
                item.storage_backend_id,
                item.storage_path,
                item.cloud_ready as i32,
                item.expires_at.map(|d| d.to_rfc3339()),
                item.created_at.to_rfc3339(),
                (!item.target_device_ids.is_empty())
                    .then(|| serde_json::to_string(&item.target_device_ids))
                    .transpose()?,
                item.team_id,
                item.encryption,
            ],
        )?;
        Ok(inserted > 0)
    }

    pub fn mark_item_cloud_ready(
        &self,
        item_id: &str,
        user_id: &str,
        storage_backend_id: &str,
        storage_path: &str,
        size: Option<u64>,
        blake3_hash: Option<&str>,
    ) -> anyhow::Result<bool> {
        self.mark_item_cloud_ready_with_sha256(
            item_id,
            user_id,
            storage_backend_id,
            storage_path,
            size,
            blake3_hash,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn mark_item_cloud_ready_with_sha256(
        &self,
        item_id: &str,
        user_id: &str,
        storage_backend_id: &str,
        storage_path: &str,
        size: Option<u64>,
        blake3_hash: Option<&str>,
        content_sha256: Option<&str>,
    ) -> anyhow::Result<bool> {
        self.publish_cloud_object(
            item_id,
            user_id,
            storage_backend_id,
            storage_path,
            size,
            blake3_hash,
            content_sha256,
            false,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn publish_cloud_object(
        &self,
        item_id: &str,
        user_id: &str,
        storage_backend_id: &str,
        storage_path: &str,
        size: Option<u64>,
        blake3_hash: Option<&str>,
        content_sha256: Option<&str>,
        direct_confirmation: bool,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let affected = tx.execute(
            "UPDATE drawer_items
             SET storage_backend_id = ?1,
                 storage_path = ?2,
                 cloud_ready = 1,
                 transfer_mode = CASE WHEN transfer_mode = '\"p2p_only\"' THEN '\"hybrid\"' ELSE transfer_mode END,
                 size = COALESCE(?3, size),
                 blake3_hash = COALESCE(?4, blake3_hash),
                 content_sha256 = COALESCE(?5, CASE WHEN storage_backend_id = ?1 AND storage_path = ?2 THEN content_sha256 END)
             WHERE id = ?6 AND user_id = ?7",
            params![
                storage_backend_id,
                storage_path,
                size.map(|s| s as i64),
                blake3_hash,
                content_sha256,
                item_id,
                user_id
            ],
        )?;
        if affected > 0 {
            // Keep expiry for the backend pin, but only the published direct plan
            // may be confirmed again. NULL keys are plans issued before migration.
            tx.execute(
                "UPDATE storage_upload_plans SET remote_key = ''
                 WHERE item_id = ?1 AND (NOT ?2 OR backend_id != ?3 OR COALESCE(remote_key, ?4) != ?4)",
                params![item_id, direct_confirmation, storage_backend_id, storage_path],
            )?;
        }
        tx.commit()?;
        Ok(affected > 0)
    }

    pub(crate) fn cloud_sha256(&self, item_id: &str, backend: &str, path: &str) -> anyhow::Result<Option<String>> {
        Ok(self.lock_conn().query_row(
            "SELECT content_sha256 FROM drawer_items WHERE id = ?1 AND storage_backend_id = ?2 AND storage_path = ?3",
            params![item_id, backend, path], |row| row.get(0),
        ).optional()?.flatten())
    }

    /// Find an existing cloud-ready storage path for the exact same user,
    /// storage backend, SHA-256 digest, and byte size.
    pub fn find_reusable_cloud_object(
        &self,
        user_id: &str,
        storage_backend_id: &str,
        content_sha256: &str,
        size: u64,
        exclude_item_id: &str,
    ) -> anyhow::Result<Option<String>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT storage_path FROM drawer_items
             WHERE user_id = ?1
               AND storage_backend_id = ?2
               AND content_sha256 = ?3
               AND size = ?4
               AND cloud_ready = 1
               AND storage_path IS NOT NULL
               AND storage_path != ''
               AND id != ?5
               AND NOT EXISTS (SELECT 1 FROM direct_upload_objects o
                   WHERE o.backend_id = ?2 AND o.remote_key = drawer_items.storage_path AND o.expires_at > ?6)
               AND NOT EXISTS (SELECT 1 FROM storage_upload_plans p
                   WHERE p.remote_key IS NULL AND p.item_id = drawer_items.id AND p.backend_id = ?2 AND p.expires_at > ?6)
             ORDER BY created_at DESC
             LIMIT 1",
            params![
                user_id,
                storage_backend_id,
                content_sha256,
                size as i64,
                exclude_item_id,
                Utc::now().timestamp(),
            ],
            |row| row.get::<_, String>(0),
        )
        .optional()
        .map_err(Into::into)
    }

    /// Count other drawer items belonging to the same user that still point at
    /// the same `(storage_backend_id, storage_path)` blob.
    /// Items other than `exclude_item_id` that point at the object, whoever
    /// put them (a team backend holds several members' files).
    pub fn count_other_storage_refs(
        &self,
        storage_backend_id: &str,
        storage_path: &str,
        exclude_item_id: &str,
    ) -> anyhow::Result<i64> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT COUNT(*) FROM drawer_items
             WHERE storage_backend_id = ?1
               AND storage_path = ?2
               AND id != ?3",
            params![storage_backend_id, storage_path, exclude_item_id],
            |row| row.get::<_, i64>(0),
        )
        .map_err(Into::into)
    }

    /// Scope a session's complete files to this account. Only the original
    /// device can establish an item's canonical digest for replica downloads.
    pub fn ready_replicas(
        &self,
        user: &str,
        device: &str,
        files: &std::collections::BTreeMap<String, String>,
    ) -> anyhow::Result<std::collections::BTreeMap<String, String>> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let mut replicas = std::collections::BTreeMap::new();
        {
            let mut catalog = tx.prepare("SELECT id, owner_device_id FROM drawer_items WHERE user_id = ?1")?;
            let mut rows = catalog.query([user])?;
            let mut set_hash = tx.prepare(
                "UPDATE drawer_items SET blake3_hash = ?1 WHERE id = ?2 AND user_id = ?3
                 AND blake3_hash IS NOT ?1",
            )?;
            while let Some(row) = rows.next()? {
                let id: String = row.get(0)?;
                let Some(hash) = files.get(&id) else { continue };
                if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) { continue; }
                let source: String = row.get(1)?;
                if source == device {
                    set_hash.execute(params![hash, id, user])?;
                } else {
                    replicas.insert(id, hash.clone());
                }
            }
        }
        tx.commit()?;
        Ok(replicas)
    }

    pub fn get_drawer_item(
        &self,
        item_id: &str,
        user_id: &str,
    ) -> anyhow::Result<Option<DrawerItemRow>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, user_id, owner_device_id, kind, name, size, mime_type,
                    blake3_hash, text_content, thumbnail_base64, transfer_mode,
                    storage_backend_id, storage_path, cloud_ready, expires_at, created_at, target_device_ids, team_id, encryption
             FROM drawer_items WHERE id = ?1 AND user_id = ?2",
            params![item_id, user_id],
            Self::map_item_row,
        )
        .optional()
        .map_err(Into::into)
    }

    /// The newest 200 items of a personal drawer, as the drawer list shows them.
    pub fn list_drawer_items(&self, user_id: &str) -> anyhow::Result<Vec<DrawerItemRow>> {
        self.query_drawer_items(ItemScope::Personal(user_id), 200)
    }

    /// Every item of a personal drawer. Bulk deletion must use this so items beyond the
    /// list page never lose their records while their storage objects remain.
    pub fn list_all_drawer_items(&self, user_id: &str) -> anyhow::Result<Vec<DrawerItemRow>> {
        self.query_drawer_items(ItemScope::Personal(user_id), -1)
    }

    /// Every item `user_id` put anywhere, team drawers included: their
    /// storage goes when the account does.
    pub fn list_all_items_put_by(&self, user_id: &str) -> anyhow::Result<Vec<DrawerItemRow>> {
        self.query_drawer_items(ItemScope::PutBy(user_id), -1)
    }

    /// The newest 200 items of a team drawer.
    pub fn list_team_items(&self, team_id: &str) -> anyhow::Result<Vec<DrawerItemRow>> {
        self.query_drawer_items(ItemScope::Team(team_id), 200)
    }

    pub fn list_all_team_items(&self, team_id: &str) -> anyhow::Result<Vec<DrawerItemRow>> {
        self.query_drawer_items(ItemScope::Team(team_id), -1)
    }

    pub(super) fn query_drawer_items(&self, scope: ItemScope<'_>, limit: i64) -> anyhow::Result<Vec<DrawerItemRow>> {
        let (filter, key) = match scope {
            ItemScope::Personal(user_id) => ("user_id = ?1 AND team_id IS NULL", user_id),
            ItemScope::PutBy(user_id) => ("user_id = ?1", user_id),
            ItemScope::Team(team_id) => ("team_id = ?1", team_id),
        };
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(&format!(
            "SELECT id, user_id, owner_device_id, kind, name, size, mime_type,
                    blake3_hash, text_content, thumbnail_base64, transfer_mode,
                    storage_backend_id, storage_path, cloud_ready, expires_at, created_at, target_device_ids, team_id, encryption
             FROM drawer_items WHERE {filter}
               AND (?2 < 0 OR expires_at IS NULL OR julianday(expires_at) > julianday('now'))
             ORDER BY created_at DESC LIMIT ?2"
        ))?;
        let rows = stmt.query_map(params![key, limit], Self::map_item_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn delete_drawer_item(&self, item_id: &str, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute(
            "DELETE FROM drawer_items WHERE id = ?1 AND user_id = ?2",
            params![item_id, user_id],
        )?;
        Ok(affected > 0)
    }

    pub fn list_expired_items(&self, now: DateTime<Utc>) -> anyhow::Result<Vec<DrawerItemRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT id, user_id, owner_device_id, kind, name, size, mime_type,
                    blake3_hash, text_content, thumbnail_base64, transfer_mode,
                    storage_backend_id, storage_path, cloud_ready, expires_at, created_at, target_device_ids, team_id, encryption
             FROM drawer_items WHERE expires_at IS NOT NULL AND expires_at <= ?1",
        )?;
        let rows = stmt.query_map(params![now.to_rfc3339()], Self::map_item_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub(super) fn map_item_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<DrawerItemRow> {
        let kind_str: String = row.get(3)?;
        let mode_str: String = row.get(10)?;
        let cloud_ready: i32 = row.get(13)?;
        let expires: Option<String> = row.get(14)?;
        let created: String = row.get(15)?;
        let targets: Option<String> = row.get(16)?;
        Ok(DrawerItemRow {
            team_id: row.get(17)?,
            encryption: row.get(18)?,
            target_device_ids: targets
                .and_then(|t| serde_json::from_str(&t).ok())
                .unwrap_or_default(),
            id: row.get(0)?,
            user_id: row.get(1)?,
            owner_device_id: row.get(2)?,
            kind: serde_json::from_str(&kind_str).unwrap_or(DrawerItemKind::File),
            name: row.get(4)?,
            size: row.get::<_, i64>(5)?.max(0) as u64,
            mime_type: row.get(6)?,
            blake3_hash: row.get(7)?,
            text_content: row.get(8)?,
            thumbnail_base64: row.get(9)?,
            transfer_mode: serde_json::from_str(&mode_str).unwrap_or(TransferMode::P2pOnly),
            storage_backend_id: row.get(11)?,
            storage_path: row.get(12)?,
            cloud_ready: cloud_ready != 0,
            expires_at: expires.and_then(|s| {
                DateTime::parse_from_rfc3339(&s)
                    .ok()
                    .map(|d| d.with_timezone(&Utc))
            }),
            created_at: DateTime::parse_from_rfc3339(&created)
                .map(|d| d.with_timezone(&Utc))
                .unwrap_or_else(|_| Utc::now()),
        })
    }

    // ---- Share Links ----
}

/// Which items a listing covers.
#[derive(Clone, Copy)]
pub(super) enum ItemScope<'a> {
    Personal(&'a str),
    PutBy(&'a str),
    Team(&'a str),
}
