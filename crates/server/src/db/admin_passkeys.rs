use super::Database;
use chrono::Utc;
use rusqlite::{OptionalExtension, params};
use serde::Serialize;
use uuid::Uuid;
use webauthn_rs::prelude::Passkey;

#[derive(Debug, Serialize)]
pub(crate) struct Summary {
    id: String,
    label: String,
    pub origin: String,
    created_at: String,
    last_used_at: Option<String>,
    #[serde(skip)]
    pub credential_id: Vec<u8>,
}

impl Database {
    pub(crate) fn admin_passkeys(&self, owner: &str) -> anyhow::Result<Vec<Summary>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare("SELECT id,label,origin,created_at,last_used_at,credential_id FROM admin_passkeys WHERE account_id=?1 ORDER BY created_at")?;
        let rows = stmt.query_map([owner], |r| {
            Ok(Summary {
                id: r.get(0)?,
                label: r.get(1)?,
                origin: r.get(2)?,
                created_at: r.get(3)?,
                last_used_at: r.get(4)?,
                credential_id: r.get(5)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn add_admin_passkey(
        &self,
        owner: &str,
        version: u64,
        totp: bool,
        origin: &str,
        label: &str,
        key: &Passkey,
    ) -> anyhow::Result<bool> {
        let id: &[u8] = key.cred_id().as_ref();
        Ok(self.lock_conn().execute(
            "INSERT OR IGNORE INTO admin_passkeys(credential_id,id,account_id,origin,label,credential,created_at)
             SELECT ?1,?2,id,?3,?4,?5,?6 FROM admin_accounts
             WHERE id=?7 AND token_version=?8 AND totp_enabled=?9 AND disabled=0
             AND (SELECT count(*) FROM admin_passkeys WHERE account_id=?7)<16",
            params![id,Uuid::new_v4().to_string(),origin,label,serde_json::to_string(key)?,Utc::now().to_rfc3339(),owner,version,totp],
        )? == 1)
    }

    pub(crate) fn admin_passkey(
        &self,
        owner: &str,
        origin: &str,
        id: &[u8],
    ) -> anyhow::Result<Option<String>> {
        Ok(self.lock_conn().query_row("SELECT credential FROM admin_passkeys WHERE account_id=?1 AND origin=?2 AND credential_id=?3",
            params![owner,origin,id], |r| r.get(0)).optional()?)
    }

    // Compare the original serialized key so a concurrent revocation or counter
    // advance cannot be overwritten by a slower verification.
    pub(crate) fn use_admin_passkey(
        &self,
        owner: &str,
        origin: &str,
        previous: &str,
        key: &Passkey,
    ) -> anyhow::Result<bool> {
        let id: &[u8] = key.cred_id().as_ref();
        Ok(self.lock_conn().execute(
            "UPDATE admin_passkeys SET credential=?1,last_used_at=?2
            WHERE account_id=?3 AND origin=?4 AND credential_id=?5 AND credential=?6",
            params![
                serde_json::to_string(key)?,
                Utc::now().to_rfc3339(),
                owner,
                origin,
                id,
                previous
            ],
        )? == 1)
    }

    pub(crate) fn remove_admin_passkey(
        &self,
        owner: &str,
        version: u64,
        totp: bool,
        id: &str,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if tx.execute("DELETE FROM admin_passkeys WHERE account_id=?1 AND id=?2",params![owner,id])? != 1 ||
           tx.execute("UPDATE admin_accounts SET token_version=token_version+1 WHERE id=?1 AND token_version=?2 AND totp_enabled=?3 AND disabled=0",params![owner,version,totp])? != 1 {
            return Ok(false);
        }
        tx.commit()?;
        Ok(true)
    }

    // Recovery by another administrator or the local CLI must also revoke
    // independent login credentials. A routine self-service change keeps them.
    pub(crate) fn reset_admin_password(&self, owner: &str, hash: &str) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE admin_accounts SET password_hash=?1,token_version=token_version+1 WHERE id=?2",
            params![hash, owner],
        )?;
        tx.execute("DELETE FROM admin_passkeys WHERE account_id=?1", [owner])?;
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::AdminRole;

    #[test]
    fn recovery_revokes_only_the_target_keys_and_sessions() {
        let tmp = tempfile::tempdir().unwrap();
        let db = Database::open(tmp.path().join("admin.db")).unwrap();
        for owner in ["first", "second"] {
            db.create_admin_account(owner, owner, "old", AdminRole::Viewer)
                .unwrap();
            db.lock_conn().execute("INSERT INTO admin_passkeys VALUES (?1,?2,?2,'https://example.test','test','{}','now',NULL)",
                params![owner.as_bytes(),owner]).unwrap();
        }
        assert!(
            !db.remove_admin_passkey("first", 0, false, "second")
                .unwrap()
        );
        assert!(!db.remove_admin_passkey("first", 1, false, "first").unwrap());
        db.set_admin_password("first", 0, false, "changed").unwrap();
        assert_eq!(db.admin_passkeys("first").unwrap().len(), 1);
        db.reset_admin_password("first", "recovered").unwrap();
        assert!(db.admin_passkeys("first").unwrap().is_empty());
        assert_eq!(
            db.get_admin_account("first")
                .unwrap()
                .unwrap()
                .token_version,
            2
        );
        assert_eq!(db.admin_passkeys("second").unwrap().len(), 1);
        db.delete_admin_account("second").unwrap();
        assert!(db.admin_passkeys("second").unwrap().is_empty());
    }
}
