//! Share links and the items they include.

use super::*;

impl Database {
    pub fn create_share_link(
        &self,
        row: &ShareLinkRow,
        item_ids: &[String],
    ) -> anyhow::Result<()> {
        self.create_share_link_with_keys(row, item_ids, None, &[])
    }

    /// Creates a link; `keys` holds the wrapped content keys of its encrypted
    /// items and `item_expiries` holds any items whose expiration is extended
    /// to cover the share link, all written in the same transaction.
    pub fn create_share_link_with_keys(
        &self,
        row: &ShareLinkRow,
        item_ids: &[String],
        keys: Option<&protocol::ShareKeys>,
        item_expiries: &[(&str, Option<DateTime<Utc>>)],
    ) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        // All or nothing: a failure part way must not leave a live share
        // exposing only some of the selected items.
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT INTO share_links (code, user_id, item_id, title, passcode_hash, max_downloads, download_count, expires_at, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                row.code,
                row.user_id,
                row.item_id,
                row.title,
                row.passcode_hash,
                row.max_downloads.map(|v| v as i64),
                row.download_count as i64,
                row.expires_at.map(|d| d.to_rfc3339()),
                row.created_at.to_rfc3339(),
            ],
        )?;
        for (idx, iid) in item_ids.iter().enumerate() {
            tx.execute(
                "INSERT OR IGNORE INTO share_link_items (share_code, item_id, position, wrapped_key)
                 VALUES (?1, ?2, ?3, ?4)",
                params![row.code, iid, idx as i64, keys.and_then(|k| k.items.get(iid))],
            )?;
        }
        if let Some(keys) = keys {
            tx.execute(
                "UPDATE share_links SET e2ee_key_id = ?1,
                     e2ee_key_epoch = (SELECT key_epoch FROM e2ee_accounts WHERE user_id = ?2)
                 WHERE code = ?3",
                params![keys.key_id, row.user_id, row.code],
            )?;
        }
        for &(iid, next_expiry) in item_expiries {
            tx.execute(
                "UPDATE drawer_items SET expires_at = ?1 WHERE id = ?2
                 AND expires_at IS NOT NULL AND (?1 IS NULL OR expires_at < ?1)",
                params![next_expiry.map(|d| d.to_rfc3339()), iid],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn get_share_link(&self, code: &str) -> anyhow::Result<Option<ShareLinkRow>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT code, user_id, item_id, title, passcode_hash, max_downloads, download_count, expires_at, created_at
             FROM share_links WHERE code = ?1",
            params![code],
            Self::map_share_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn get_share_link_items(
        &self,
        code: &str,
        fallback_item_id: &str,
    ) -> anyhow::Result<Vec<DrawerItemRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT d.id, d.user_id, d.owner_device_id, d.kind, d.name, d.size, d.mime_type,
                    d.blake3_hash, d.text_content, d.thumbnail_base64, d.transfer_mode,
                    d.storage_backend_id, d.storage_path, d.cloud_ready, d.expires_at, d.created_at, d.target_device_ids, d.team_id, d.encryption
             FROM share_link_items si
             JOIN drawer_items d ON d.id = si.item_id
             WHERE si.share_code = ?1
             ORDER BY si.position ASC",
        )?;
        let rows = stmt.query_map(params![code], Self::map_item_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        if out.is_empty()
            // Fallback for shares created prior to `share_link_items` table.
            && let Some(single) = conn
            .query_row(
                "SELECT id, user_id, owner_device_id, kind, name, size, mime_type,
                        blake3_hash, text_content, thumbnail_base64, transfer_mode,
                        storage_backend_id, storage_path, cloud_ready, expires_at, created_at, target_device_ids, team_id, encryption
                 FROM drawer_items WHERE id = ?1",
                params![fallback_item_id],
                Self::map_item_row,
            )
            .optional()?
        {
            out.push(single);
        }
        // Expired items wait for the cleanup task, but are no longer shared.
        let now = Utc::now();
        out.retain(|item| !item.is_expired(now));
        Ok(out)
    }

    pub fn get_drawer_item_by_id(&self, item_id: &str) -> anyhow::Result<Option<DrawerItemRow>> {
        let conn = self.lock_conn();
        conn.query_row(
            "SELECT id, user_id, owner_device_id, kind, name, size, mime_type,
                    blake3_hash, text_content, thumbnail_base64, transfer_mode,
                    storage_backend_id, storage_path, cloud_ready, expires_at, created_at, target_device_ids, team_id, encryption
             FROM drawer_items WHERE id = ?1",
            params![item_id],
            Self::map_item_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_share_links(&self, user_id: &str) -> anyhow::Result<Vec<ShareLinkRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT code, user_id, item_id, title, passcode_hash, max_downloads, download_count, expires_at, created_at
             FROM share_links WHERE user_id = ?1 ORDER BY created_at DESC LIMIT 100",
        )?;
        let rows = stmt.query_map(params![user_id], Self::map_share_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn increment_share_download(&self, code: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute(
            "UPDATE share_links
             SET download_count = download_count + 1
             WHERE code = ?1 AND (max_downloads IS NULL OR download_count < max_downloads)",
            params![code],
        )?;
        Ok(affected > 0)
    }

    pub fn delete_share_link(&self, code: &str, user_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        let affected = conn.execute(
            "DELETE FROM share_links WHERE code = ?1 AND user_id = ?2",
            params![code, user_id],
        )?;
        Ok(affected > 0)
    }

    pub(super) fn map_share_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ShareLinkRow> {
        let max_dl: Option<i64> = row.get(5)?;
        let dl_count: i64 = row.get(6)?;
        let expires: Option<String> = row.get(7)?;
        let created: String = row.get(8)?;
        Ok(ShareLinkRow {
            code: row.get(0)?,
            user_id: row.get(1)?,
            item_id: row.get(2)?,
            title: row.get(3)?,
            passcode_hash: row.get(4)?,
            max_downloads: max_dl.map(|v| v.max(0) as u64),
            download_count: dl_count.max(0) as u64,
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
}
