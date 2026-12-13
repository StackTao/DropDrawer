use super::*;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

fn digest(value: &str) -> String {
    hex::encode(Sha256::digest(value.as_bytes()))
}

// A visit secret stays in the sharing page. Delegates carry only its digest
// and a server MAC bound to one share, file and purpose. They cannot mint
// sibling grants, and even a large bundle occupies just one quota slot.
pub(crate) struct PreviewKey {
    digest: String,
    page: bool,
    pub download: bool,
}

impl PreviewKey {
    pub fn visit(secret: &str) -> Self {
        Self {
            digest: digest(secret),
            page: true,
            download: false,
        }
    }

    pub fn legacy(token: &str) -> Self {
        Self {
            digest: digest(token),
            page: false,
            download: false,
        }
    }

    fn mac(secret: &str, prefix: &str, code: &str, item: &str) -> Hmac<Sha256> {
        let mut mac = Hmac::new_from_slice(secret.as_bytes()).expect("HMAC accepts any key");
        mac.update(b"dropdrawer-share-file-v1\0");
        for part in [prefix, code, item] {
            mac.update(&(part.len() as u64).to_be_bytes());
            mac.update(part.as_bytes());
        }
        mac
    }

    pub fn delegate(&self, secret: &str, code: &str, item: &str, download: bool) -> String {
        let prefix = format!("{}.{}", if download { "d" } else { "p" }, self.digest);
        let tag = Self::mac(secret, &prefix, code, item)
            .finalize()
            .into_bytes();
        format!("{prefix}.{}", hex::encode(tag))
    }

    pub fn file(secret: &str, code: &str, item: &str, token: &str) -> Option<Self> {
        if !token.contains('.') {
            return Some(Self::legacy(token));
        }
        let (prefix, tag) = token.rsplit_once('.')?;
        let (mode, digest) = prefix.split_once('.')?;
        if !matches!(mode, "d" | "p") || digest.len() != 64 || tag.len() != 64 {
            return None;
        }
        Self::mac(secret, prefix, code, item)
            .verify_slice(&hex::decode(tag).ok()?)
            .ok()?;
        Some(Self {
            digest: digest.into(),
            page: true,
            download: mode == "d",
        })
    }
}

pub(crate) fn network(ip: &str) -> String {
    match ip
        .parse::<std::net::IpAddr>()
        .map(|addr| addr.to_canonical())
    {
        Ok(std::net::IpAddr::V6(addr)) => digest(&format!("{:x}", u128::from(addr) >> 64)),
        Ok(addr) => digest(&addr.to_string()),
        Err(_) => digest(ip),
    }
}

impl Database {
    pub(crate) fn issue_preview(
        &self,
        key: &PreviewKey,
        code: &str,
        item: &str,
        ip: &str,
        expires: i64,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM preview_grants WHERE expires <= unixepoch()",
            [],
        )?;
        // Allow busy shared networks more than one minute's burst. Never evict
        // paid visits. Delegating further files does not consume these limits.
        let inserted = tx.execute(
            "INSERT INTO preview_grants(digest,code,item_id,client,expires,issued,page_scope)
             SELECT ?1,?2,?3,?4,?5,unixepoch(),?6 WHERE (SELECT count(*) FROM preview_grants) < 8192
             AND (SELECT count(*) FROM preview_grants WHERE client=?4) < 256
             AND (SELECT count(*) FROM preview_grants WHERE code=?2) < 512
             AND (SELECT count(*) FROM preview_grants WHERE client=?4 AND issued>unixepoch()-60) < 64",
            params![key.digest, code, item, network(ip), expires, key.page],
        )?;
        tx.commit()?;
        Ok(inserted == 1)
    }

    pub(crate) fn preview_ranges(
        &self,
        key: &PreviewKey,
        item: &str,
    ) -> anyhow::Result<Option<bool>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT ranges FROM preview_file_ranges WHERE digest=?1 AND item_id=?2",
                params![key.digest, item],
                |row| row.get(0),
            )
            .optional()?)
    }

    pub(crate) fn set_preview_ranges(
        &self,
        key: &PreviewKey,
        item: &str,
        ranges: bool,
    ) -> anyhow::Result<()> {
        self.lock_conn().execute(
            "INSERT OR REPLACE INTO preview_file_ranges(digest,item_id,ranges)
             SELECT digest,?2,?3 FROM preview_grants WHERE digest=?1",
            params![key.digest, item, ranges],
        )?;
        Ok(())
    }

    pub(crate) fn preview_status(
        &self,
        key: &PreviewKey,
        code: &str,
        item: &str,
    ) -> anyhow::Result<Option<(u64, bool)>> {
        Ok(self.lock_conn().query_row(
            "SELECT expires-unixepoch(), charged FROM preview_grants
             WHERE digest=?1 AND code=?2 AND page_scope=?4 AND (page_scope=1 OR item_id=?3) AND expires>unixepoch()",
            params![key.digest, code, item, key.page], |row| Ok((row.get(0)?, row.get(1)?)),
        ).optional()?)
    }

    // Serialize all first reads, including different files of the same visit.
    pub(crate) fn charge_preview(
        &self,
        key: &PreviewKey,
        code: &str,
        item: &str,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let paid: Option<bool> = tx
            .query_row(
                "SELECT charged FROM preview_grants WHERE digest=?1 AND code=?2 AND page_scope=?4
             AND EXISTS (SELECT 1 FROM share_links WHERE code=?2
                         AND (expires_at IS NULL OR julianday(expires_at)>julianday('now')))
             AND (page_scope=1 OR item_id=?3) AND expires>unixepoch()",
                params![key.digest, code, item, key.page],
                |row| row.get(0),
            )
            .optional()?;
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
            [&key.digest],
        )?;
        tx.commit()?;
        Ok(true)
    }

    /// Which of `backend_ids` serve byte ranges.
    pub(crate) fn range_backends<'a>(
        &self,
        backend_ids: impl IntoIterator<Item = &'a str>,
    ) -> anyhow::Result<std::collections::HashSet<String>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT id FROM storage_backends WHERE id = ?1 AND kind IN ('local','google_drive','s3','web_dav')",
        )?;
        let mut out = std::collections::HashSet::new();
        for id in backend_ids {
            if let Some(found) = stmt.query_row([id], |row| row.get::<_, String>(0)).optional()? {
                out.insert(found);
            }
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::network;

    #[test]
    fn issuance_groups_ipv6_privacy_addresses_and_mapped_ipv4() {
        assert_eq!(network("2001:db8::1"), network("2001:db8::abcd"));
        assert_ne!(network("2001:db8::1"), network("2001:db8:0:1::1"));
        assert_eq!(network("::ffff:192.0.2.1"), network("192.0.2.1"));
    }
}
