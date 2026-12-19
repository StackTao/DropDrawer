//! Only device envelopes and encrypted backups are persisted, never team keys.
use super::{Database, WrappedItemKey};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS team_keys (
            team_id TEXT PRIMARY KEY REFERENCES teams(id) ON DELETE CASCADE,
            epoch INTEGER NOT NULL, pending INTEGER NOT NULL DEFAULT 0,
            proof TEXT, issuer TEXT, backup_id TEXT, backup TEXT
         );
         CREATE TABLE IF NOT EXISTS team_key_grants (
            team_id TEXT NOT NULL REFERENCES team_keys(team_id) ON DELETE CASCADE,
            user_id TEXT NOT NULL, device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
            public_key TEXT NOT NULL, sealed TEXT NOT NULL,
            PRIMARY KEY(team_id,device_id),
            FOREIGN KEY(team_id,user_id) REFERENCES team_members(team_id,user_id) ON DELETE CASCADE
         );
         CREATE TRIGGER IF NOT EXISTS team_keys_member_removed AFTER DELETE ON team_members
         BEGIN
            UPDATE team_keys SET pending=1 WHERE team_id=OLD.team_id;
            UPDATE team_keys SET issuer=NULL, backup=NULL, backup_id=NULL
                WHERE team_id=OLD.team_id AND issuer=OLD.user_id;
         END;",
    )
}

#[derive(Serialize)]
pub(crate) struct Device {
    device_id: String,
    username: String,
    name: String,
    public_key: String,
    approved: bool,
    sealed: Option<String>,
    #[serde(skip)]
    user: String,
}

#[derive(Serialize, Default)]
pub(crate) struct State {
    pub epoch: i64,
    pending: bool,
    proof: Option<String>,
    backup_id: Option<String>,
    backup: Option<String>,
    devices: Vec<Device>,
    items: Vec<WrappedItemKey>,
}

#[derive(Deserialize)]
pub(crate) struct Grant {
    pub public_key: String,
    pub sealed: String,
}

#[derive(Deserialize)]
pub(crate) struct Change {
    pub expected_epoch: i64,
    pub proof: Option<String>,
    pub backup_id: Option<String>,
    pub backup: Option<String>,
    pub devices: BTreeMap<String, Grant>,
    #[serde(default)]
    pub items: BTreeMap<String, String>,
}

fn snapshot(conn: &Connection, team: &str, user: &str, manage: bool) -> anyhow::Result<State> {
    let mut out = conn
        .query_row(
            "SELECT epoch,pending,proof,CASE WHEN issuer=?2 THEN backup_id END,
                CASE WHEN issuer=?2 THEN backup END FROM team_keys WHERE team_id=?1",
            params![team, user],
            |r| {
                Ok(State {
                    epoch: r.get(0)?,
                    pending: r.get(1)?,
                    proof: r.get(2)?,
                    backup_id: r.get(3)?,
                    backup: r.get(4)?,
                    ..State::default()
                })
            },
        )
        .optional()?
        .unwrap_or_default();
    let mut stmt = conn.prepare(
        "SELECT d.id,u.username,d.name,k.public_key,g.sealed IS NOT NULL,
                CASE WHEN m.user_id=?2 THEN g.sealed END,m.user_id
         FROM team_members m JOIN users u ON m.user_id=u.id
         JOIN devices d ON d.user_id=m.user_id
         JOIN e2ee_device_keys k ON k.device_id=d.id AND k.user_id=d.user_id
         LEFT JOIN team_key_grants g ON g.team_id=m.team_id AND g.device_id=d.id
              AND g.user_id=m.user_id AND g.public_key=k.public_key
         WHERE m.team_id=?1 AND (?3 OR m.user_id=?2) AND k.wrapped_account_key IS NOT NULL
         ORDER BY u.username,d.name,d.id",
    )?;
    out.devices = stmt
        .query_map(params![team, user, manage], |r| {
            Ok(Device {
                device_id: r.get(0)?,
                username: r.get(1)?,
                name: r.get(2)?,
                public_key: r.get(3)?,
                approved: r.get(4)?,
                sealed: r.get(5)?,
                user: r.get(6)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?;
    if manage && out.pending {
        let mut stmt = conn.prepare(
            "SELECT id,json_extract(encryption,'$.key_id'),json_extract(encryption,'$.wrapped_key')
            FROM drawer_items WHERE team_id=?1 AND encryption IS NOT NULL",
        )?;
        out.items = stmt
            .query_map([team], |r| {
                Ok(WrappedItemKey {
                    id: r.get(0)?,
                    key_id: r.get(1)?,
                    wrapped_key: r.get(2)?,
                })
            })?
            .collect::<rusqlite::Result<_>>()?;
    }
    Ok(out)
}

impl Database {
    pub(crate) fn team_key_state(&self, team: &str, user: &str) -> anyhow::Result<Option<State>> {
        let conn = self.lock_conn();
        let Some(role) = role(&conn, team, user)? else {
            return Ok(None);
        };
        Ok(Some(snapshot(
            &conn,
            team,
            user,
            crate::access::manages_keys(&role, false),
        )?))
    }

    /// A stale device list, changed role or changed item set aborts the entire update.
    pub(crate) fn publish_team_keys(
        &self,
        team: &str,
        user: &str,
        change: &Change,
    ) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if !role(&tx, team, user)?.is_some_and(|r| crate::access::manages_keys(&r, change.expected_epoch == 0)) {
            return Ok(false);
        }
        let old = snapshot(&tx, team, user, true)?;
        if old.epoch != change.expected_epoch
            || (old.epoch > 0
                && old.backup.is_none()
                && !old.devices.iter().any(|d| d.user == user && d.approved))
        {
            return Ok(false);
        }
        let replace = old.epoch == 0 || old.pending;
        let devices: BTreeMap<_, _> = old.devices.iter().map(|d| (&d.device_id, d)).collect();
        if change
            .devices
            .iter()
            .any(|(id, g)| devices.get(id).is_none_or(|d| d.public_key != g.public_key))
        {
            return Ok(false);
        }
        if replace {
            if change.backup.is_none()
                || change.backup_id.is_none()
                || old.pending != change.proof.is_some()
                || !old
                    .devices
                    .iter()
                    .any(|d| d.user == user && change.devices.contains_key(&d.device_id))
                || old
                    .devices
                    .iter()
                    .any(|d| d.approved && !change.devices.contains_key(&d.device_id))
                || old.items.len() != change.items.len()
                || old.items.iter().any(|i| !change.items.contains_key(&i.id))
            {
                return Ok(false);
            }
            let next = old.epoch + 1;
            tx.execute(
                "INSERT INTO team_keys(team_id,epoch,proof,issuer,backup_id,backup)
                VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(team_id) DO UPDATE SET
                epoch=excluded.epoch,pending=0,proof=excluded.proof,issuer=excluded.issuer,
                backup_id=excluded.backup_id,backup=excluded.backup",
                params![
                    team,
                    next,
                    change.proof,
                    user,
                    change.backup_id,
                    change.backup
                ],
            )?;
            tx.execute("DELETE FROM team_key_grants WHERE team_id=?1", [team])?;
            for item in &old.items {
                tx.execute("UPDATE drawer_items SET encryption=json_set(encryption,'$.key_epoch',?1,'$.wrapped_key',?2)
                    WHERE id=?3 AND team_id=?4",params![next,change.items[&item.id],item.id,team])?;
            }
        } else if !change.items.is_empty()
            || change.proof.is_some()
            || change.backup.is_some()
            || change.backup_id.is_some()
            || change.devices.keys().any(|id| devices[id].approved)
        {
            return Ok(false);
        }
        for (id, g) in &change.devices {
            tx.execute("INSERT OR REPLACE INTO team_key_grants(team_id,user_id,device_id,public_key,sealed)
                VALUES(?1,?2,?3,?4,?5)",params![team,devices[id].user,id,g.public_key,g.sealed])?;
        }
        let action = if old.pending {
            "key.rotate"
        } else if replace {
            "key.enable"
        } else {
            "key.approve"
        };
        super::teams::audit(&tx, team, user, action, None, None)?;
        tx.commit()?;
        Ok(true)
    }
}

fn role(conn: &Connection, team: &str, user: &str) -> rusqlite::Result<Option<String>> {
    conn.query_row(
        "SELECT role FROM team_members WHERE team_id=?1 AND user_id=?2",
        params![team, user],
        |r| r.get(0),
    )
    .optional()
}
