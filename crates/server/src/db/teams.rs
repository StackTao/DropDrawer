//! Teams, their members, invites and audit log (docs/TEAMS.md). Who may do
//! what is decided in `crate::access`; these methods only read and write.

use chrono::{DateTime, Utc};
use rusqlite::{Connection, OptionalExtension, params};

use super::{Database, parse_ts};

pub enum RoleChange {
    Updated,
    NotFound,
    NeedsTeamKey,
}

/// Most members one team can have.
pub const MAX_TEAM_MEMBERS: i64 = 200;
/// Most teams one account can belong to.
pub const MAX_TEAMS_PER_USER: i64 = 20;
const AUDIT_PAGE: i64 = 200;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS teams (
             id TEXT PRIMARY KEY,
             name TEXT NOT NULL,
             owner_user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
             created_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS team_members (
             team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
             user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
             role TEXT NOT NULL,
             joined_at TEXT NOT NULL,
             PRIMARY KEY (team_id, user_id)
         );
         CREATE INDEX IF NOT EXISTS idx_team_members_user ON team_members(user_id);
         CREATE TABLE IF NOT EXISTS team_invites (
             digest TEXT PRIMARY KEY,
             team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
             role TEXT NOT NULL,
             max_uses INTEGER NOT NULL,
             used_count INTEGER NOT NULL DEFAULT 0,
             expires_at TEXT NOT NULL,
             created_by TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS team_audit_log (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
             at TEXT NOT NULL,
             actor_user_id TEXT NOT NULL,
             action TEXT NOT NULL,
             target TEXT,
             detail TEXT
         );
         CREATE INDEX IF NOT EXISTS idx_team_audit_team ON team_audit_log(team_id, id DESC);",
    )?;
    // The item's space: NULL is the putter's personal drawer.
    let _ = conn.execute(
        "ALTER TABLE drawer_items ADD COLUMN team_id TEXT REFERENCES teams(id) ON DELETE CASCADE",
        [],
    );
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_drawer_items_team_created ON drawer_items(team_id, created_at DESC)",
        [],
    )?;
    // A team's own storage backends (`db::backends::team_owner`).
    let _ = conn.execute(
        "ALTER TABLE storage_backends ADD COLUMN team_id TEXT REFERENCES teams(id) ON DELETE CASCADE",
        [],
    );
    conn.execute("CREATE INDEX IF NOT EXISTS idx_storage_backends_team ON storage_backends(team_id)", [])?;
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum TeamRole {
    Member,
    Admin,
    Owner,
}

impl TeamRole {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Member => "member",
            Self::Admin => "admin",
            Self::Owner => "owner",
        }
    }

    /// Stored roles a newer version wrote read as the least privileged one.
    pub fn from_stored(raw: &str) -> Self {
        Self::parse(raw).unwrap_or(Self::Member)
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "member" => Some(Self::Member),
            "admin" => Some(Self::Admin),
            "owner" => Some(Self::Owner),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct TeamRow {
    pub id: String,
    pub name: String,
    pub role: TeamRole,
    pub member_count: i64,
    pub key_epoch: i64,
    pub rotation_pending: bool,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone)]
pub struct TeamMemberRow {
    pub user_id: String,
    pub username: String,
    pub role: TeamRole,
    pub joined_at: DateTime<Utc>,
}

#[derive(Debug, Clone)]
pub struct TeamAuditRow {
    pub at: DateTime<Utc>,
    pub actor_user_id: String,
    pub actor_username: Option<String>,
    pub action: String,
    pub target: Option<String>,
    pub target_username: Option<String>,
    pub detail: Option<String>,
}

/// What redeeming an invite did.
#[derive(Debug, PartialEq, Eq)]
pub enum JoinOutcome {
    Joined { team_id: String, role: TeamRole },
    AlreadyMember { team_id: String },
    /// Unknown, expired or used up: indistinguishable to the caller.
    Invalid,
    TeamFull,
    TooManyTeams,
}

pub(super) fn audit(conn: &Connection, team_id: &str, actor: &str, action: &str, target: Option<&str>, detail: Option<&str>) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO team_audit_log (team_id, at, actor_user_id, action, target, detail)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![team_id, Utc::now().to_rfc3339(), actor, action, target, detail],
    )?;
    Ok(())
}

fn teams_of(conn: &Connection, user_id: &str) -> rusqlite::Result<i64> {
    conn.query_row("SELECT COUNT(*) FROM team_members WHERE user_id = ?1", params![user_id], |r| r.get(0))
}

impl Database {
    /// Creates a team owned by `owner_user_id`; `None` when they are in too many teams.
    pub fn create_team(&self, id: &str, name: &str, owner_user_id: &str) -> anyhow::Result<Option<TeamRow>> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if teams_of(&tx, owner_user_id)? >= MAX_TEAMS_PER_USER {
            return Ok(None);
        }
        let now = Utc::now();
        tx.execute(
            "INSERT INTO teams (id, name, owner_user_id, created_at) VALUES (?1, ?2, ?3, ?4)",
            params![id, name, owner_user_id, now.to_rfc3339()],
        )?;
        tx.execute(
            "INSERT INTO team_members (team_id, user_id, role, joined_at) VALUES (?1, ?2, 'owner', ?3)",
            params![id, owner_user_id, now.to_rfc3339()],
        )?;
        audit(&tx, id, owner_user_id, "team.create", None, None)?;
        tx.commit()?;
        Ok(Some(TeamRow { id: id.into(), name: name.into(), role: TeamRole::Owner, member_count: 1, key_epoch: 0, rotation_pending: false, created_at: now }))
    }

    pub fn list_teams_for_user(&self, user_id: &str) -> anyhow::Result<Vec<TeamRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT t.id, t.name, m.role, t.created_at,
                    (SELECT COUNT(*) FROM team_members c WHERE c.team_id = t.id),
                    COALESCE(k.epoch, 0), COALESCE(k.pending, 0)
             FROM team_members m JOIN teams t ON t.id = m.team_id
             LEFT JOIN team_keys k ON k.team_id = t.id
             WHERE m.user_id = ?1 ORDER BY t.created_at, t.id",
        )?;
        let rows = stmt.query_map(params![user_id], |row| {
            Ok(TeamRow {
                id: row.get(0)?,
                name: row.get(1)?,
                role: TeamRole::from_stored(&row.get::<_, String>(2)?),
                created_at: parse_ts(&row.get::<_, String>(3)?),
                member_count: row.get(4)?,
                key_epoch: row.get(5)?,
                rotation_pending: row.get(6)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn get_team_for_user(&self, team_id: &str, user_id: &str) -> anyhow::Result<Option<TeamRow>> {
        Ok(self.list_teams_for_user(user_id)?.into_iter().find(|t| t.id == team_id))
    }

    /// `user_id`'s role in `team_id`; `None` when they are not a member.
    pub fn team_role(&self, team_id: &str, user_id: &str) -> anyhow::Result<Option<TeamRole>> {
        let conn = self.lock_conn();
        let role: Option<String> = conn
            .query_row(
                "SELECT role FROM team_members WHERE team_id = ?1 AND user_id = ?2",
                params![team_id, user_id],
                |row| row.get(0),
            )
            .optional()?;
        Ok(role.map(|r| TeamRole::from_stored(&r)))
    }

    pub fn rename_team(&self, team_id: &str, name: &str, actor: &str) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute("UPDATE teams SET name = ?2 WHERE id = ?1", params![team_id, name])?;
        audit(&tx, team_id, actor, "team.rename", None, Some(name))?;
        tx.commit()?;
        Ok(())
    }

    /// Deletes the team row; items, invites and the log cascade. Callers clear
    /// the team's stored objects first.
    pub fn delete_team(&self, team_id: &str) -> anyhow::Result<bool> {
        let conn = self.lock_conn();
        Ok(conn.execute("DELETE FROM teams WHERE id = ?1", params![team_id])? > 0)
    }

    pub fn team_member_ids(&self, team_id: &str) -> anyhow::Result<Vec<String>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare("SELECT user_id FROM team_members WHERE team_id = ?1")?;
        let rows = stmt.query_map(params![team_id], |row| row.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn list_team_members(&self, team_id: &str) -> anyhow::Result<Vec<TeamMemberRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT m.user_id, u.username, m.role, m.joined_at
             FROM team_members m JOIN users u ON u.id = m.user_id
             WHERE m.team_id = ?1 ORDER BY m.joined_at, u.username",
        )?;
        let rows = stmt.query_map(params![team_id], |row| {
            Ok(TeamMemberRow {
                user_id: row.get(0)?,
                username: row.get(1)?,
                role: TeamRole::from_stored(&row.get::<_, String>(2)?),
                joined_at: parse_ts(&row.get::<_, String>(3)?),
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_team_invite(
        &self,
        digest: &str,
        team_id: &str,
        role: TeamRole,
        max_uses: i64,
        expires_at: DateTime<Utc>,
        created_by: &str,
    ) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        tx.execute(
            "DELETE FROM team_invites WHERE julianday(expires_at) <= julianday('now') OR used_count >= max_uses",
            [],
        )?;
        tx.execute(
            "INSERT INTO team_invites (digest, team_id, role, max_uses, expires_at, created_by)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![digest, team_id, role.as_str(), max_uses, expires_at.to_rfc3339(), created_by],
        )?;
        audit(&tx, team_id, created_by, "invite.create", None, Some(role.as_str()))?;
        tx.commit()?;
        Ok(())
    }

    /// Joins `user_id` to the invite's team in one transaction. A member who
    /// redeems another invite keeps their role and does not use it up.
    pub fn redeem_team_invite(&self, digest: &str, user_id: &str) -> anyhow::Result<JoinOutcome> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let invite: Option<(String, String)> = tx
            .query_row(
                "SELECT team_id, role FROM team_invites
                 WHERE digest = ?1 AND used_count < max_uses
                   AND julianday(expires_at) > julianday('now')",
                params![digest],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        let Some((team_id, role)) = invite else {
            return Ok(JoinOutcome::Invalid);
        };
        let existing: Option<String> = tx
            .query_row(
                "SELECT role FROM team_members WHERE team_id = ?1 AND user_id = ?2",
                params![team_id, user_id],
                |row| row.get(0),
            )
            .optional()?;
        if existing.is_some() {
            return Ok(JoinOutcome::AlreadyMember { team_id });
        }
        let members: i64 = tx.query_row(
            "SELECT COUNT(*) FROM team_members WHERE team_id = ?1",
            params![team_id],
            |row| row.get(0),
        )?;
        if members >= MAX_TEAM_MEMBERS {
            return Ok(JoinOutcome::TeamFull);
        }
        if teams_of(&tx, user_id)? >= MAX_TEAMS_PER_USER {
            return Ok(JoinOutcome::TooManyTeams);
        }
        // An invite never grants ownership, whatever a newer version stored.
        let role = TeamRole::from_stored(&role).min(TeamRole::Admin);
        tx.execute("UPDATE team_invites SET used_count = used_count + 1 WHERE digest = ?1", params![digest])?;
        tx.execute(
            "INSERT INTO team_members (team_id, user_id, role, joined_at) VALUES (?1, ?2, ?3, ?4)",
            params![team_id, user_id, role.as_str(), Utc::now().to_rfc3339()],
        )?;
        audit(&tx, &team_id, user_id, "member.join", Some(user_id), Some(role.as_str()))?;
        tx.commit()?;
        Ok(JoinOutcome::Joined { team_id, role })
    }

    /// Removes a member who is not the owner. `action` is `member.leave` or `member.remove`.
    pub fn remove_team_member(&self, team_id: &str, user_id: &str, actor: &str, action: &str) -> anyhow::Result<bool> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let removed = tx.execute(
            "DELETE FROM team_members WHERE team_id = ?1 AND user_id = ?2 AND role <> 'owner'",
            params![team_id, user_id],
        )?;
        if removed > 0 {
            audit(&tx, team_id, actor, action, Some(user_id), None)?;
        }
        tx.commit()?;
        Ok(removed > 0)
    }

    /// Changes a member's role. Making someone the owner hands ownership over:
    /// the previous owner becomes an admin.
    pub fn set_team_member_role(&self, team_id: &str, user_id: &str, role: TeamRole, actor: &str) -> anyhow::Result<RoleChange> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        let current: Option<String> = tx
            .query_row(
                "SELECT role FROM team_members WHERE team_id = ?1 AND user_id = ?2",
                params![team_id, user_id],
                |row| row.get(0),
            )
            .optional()?;
        if current.is_none() {
            return Ok(RoleChange::NotFound);
        }
        if role == TeamRole::Owner {
            // The departing owner could otherwise leave no admin able to rotate.
            let needs_key: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM team_keys WHERE team_id=?1) AND NOT EXISTS(
                    SELECT 1 FROM team_key_grants g JOIN e2ee_device_keys k
                    ON k.device_id=g.device_id AND k.user_id=g.user_id AND k.public_key=g.public_key
                    WHERE g.team_id=?1 AND g.user_id=?2 AND k.wrapped_account_key IS NOT NULL)",
                params![team_id, user_id],
                |row| row.get(0),
            )?;
            if needs_key {
                return Ok(RoleChange::NeedsTeamKey);
            }
            tx.execute(
                "UPDATE team_members SET role = 'admin' WHERE team_id = ?1 AND role = 'owner'",
                params![team_id],
            )?;
            tx.execute("UPDATE teams SET owner_user_id = ?2 WHERE id = ?1", params![team_id, user_id])?;
            // Team backend rows name the owner for the users foreign key.
            tx.execute("UPDATE storage_backends SET user_id = ?2 WHERE team_id = ?1", params![team_id, user_id])?;
        }
        tx.execute(
            "UPDATE team_members SET role = ?3 WHERE team_id = ?1 AND user_id = ?2",
            params![team_id, user_id, role.as_str()],
        )?;
        audit(&tx, team_id, actor, "member.role", Some(user_id), Some(role.as_str()))?;
        tx.commit()?;
        Ok(RoleChange::Updated)
    }

    /// Records an action on the team's items or shares. `detail` must never
    /// carry file contents or shared text.
    pub fn add_team_audit(&self, team_id: &str, actor: &str, action: &str, target: Option<&str>, detail: Option<&str>) -> anyhow::Result<()> {
        let conn = self.lock_conn();
        audit(&conn, team_id, actor, action, target, detail)?;
        Ok(())
    }

    /// The newest entries first.
    pub fn list_team_audit(&self, team_id: &str) -> anyhow::Result<Vec<TeamAuditRow>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare(
            "SELECT l.at, l.actor_user_id, a.username, l.action, l.target, t.username, l.detail
             FROM team_audit_log l
             LEFT JOIN users a ON a.id = l.actor_user_id
             LEFT JOIN users t ON t.id = l.target
             WHERE l.team_id = ?1 ORDER BY l.id DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![team_id, AUDIT_PAGE], |row| {
            Ok(TeamAuditRow {
                at: parse_ts(&row.get::<_, String>(0)?),
                actor_user_id: row.get(1)?,
                actor_username: row.get(2)?,
                action: row.get(3)?,
                target: row.get(4)?,
                target_username: row.get(5)?,
                detail: row.get(6)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    #[doc(hidden)]
    pub fn expire_team_invites_for_test(&self, team_id: &str) -> anyhow::Result<()> {
        let conn = self.lock_conn();
        conn.execute(
            "UPDATE team_invites SET expires_at = '2000-01-01T00:00:00+00:00' WHERE team_id = ?1",
            params![team_id],
        )?;
        Ok(())
    }
}
