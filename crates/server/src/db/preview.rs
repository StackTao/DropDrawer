use super::*;
use sha2::{Digest, Sha256};

fn digest(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}

impl Database {
    // The browser keeps the capability in page memory. Persist only its digest
    // so an ordinary server restart does not strand a paid single-use preview.
    pub(crate) fn issue_preview(
        &self,
        token: &str,
        code: &str,
        item: &str,
        ip: &str,
        expires: i64,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute(
            "DELETE FROM preview_grants WHERE expires <= unixepoch()",
            [],
        )?;
        let inserted = tx.execute(
            "INSERT INTO preview_grants(digest,code,item_id,client,expires,issued)
             SELECT ?1,?2,?3,?4,?5,unixepoch() WHERE (SELECT count(*) FROM preview_grants) < 8192
             AND (SELECT count(*) FROM preview_grants WHERE client=?4 AND issued>unixepoch()-60) < 64",
            params![digest(token), code, item, digest(ip), expires],
        )?;
        tx.commit()?;
        Ok(inserted == 1)
    }

    pub(crate) fn preview_ranges(&self, token: &str) -> anyhow::Result<Option<bool>> {
        Ok(self.lock_conn().query_row(
            "SELECT ranges FROM preview_grants WHERE digest=?1", [digest(token)], |r| r.get(0),
        ).optional()?.flatten())
    }

    pub(crate) fn set_preview_ranges(&self, token: &str, ranges: bool) -> anyhow::Result<()> {
        self.lock_conn().execute(
            "UPDATE preview_grants SET ranges=?2 WHERE digest=?1", params![digest(token), ranges],
        )?;
        Ok(())
    }

    pub(crate) fn preview_status(
        &self,
        token: &str,
        code: &str,
        item: &str,
    ) -> anyhow::Result<Option<(u64, bool)>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT expires-unixepoch(), charged FROM preview_grants
             WHERE digest=?1 AND code=?2 AND item_id=?3 AND expires>unixepoch()",
                params![digest(token), code, item],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?)
    }

    // Serialize competing first ranges and the final available download in
    // one transaction. A charged grant remains readable after the limit.
    pub(crate) fn charge_preview(
        &self,
        token: &str,
        code: &str,
        item: &str,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let paid: Option<bool> = tx.query_row(
            "SELECT charged FROM preview_grants WHERE digest=?1 AND code=?2 AND item_id=?3 AND expires>unixepoch()",
            params![digest(token),code,item], |row| row.get(0),
        ).optional()?;
        match paid {
            None => return Ok(false),
            Some(true) => return Ok(true),
            Some(false) => {}
        }
        if tx.execute(
            "UPDATE share_links SET download_count=download_count+1
            WHERE code=?1 AND (max_downloads IS NULL OR download_count<max_downloads)",
            [code],
        )? == 0
        {
            return Ok(false);
        }
        tx.execute(
            "UPDATE preview_grants SET charged=1 WHERE digest=?1",
            [digest(token)],
        )?;
        tx.commit()?;
        Ok(true)
    }

    pub(crate) fn range_backends(
        &self,
        user: &str,
    ) -> anyhow::Result<std::collections::HashSet<String>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare("SELECT id FROM storage_backends WHERE user_id=?1 AND kind IN ('local','google_drive','s3','web_dav')")?;
        let ids = stmt.query_map([user], |row| row.get(0))?;
        Ok(ids.collect::<rusqlite::Result<_>>()?)
    }
}
