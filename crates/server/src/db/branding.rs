//! Team share-page branding (#25, docs/TEAMS.md §12): name, colors, logo and
//! an optional custom domain. Values are validated before they get here
//! (`crate::branding`); the share page inlines them.

use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;

use super::Database;

pub(super) fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS team_branding (
             team_id TEXT PRIMARY KEY REFERENCES teams(id) ON DELETE CASCADE,
             display_name TEXT NOT NULL DEFAULT '',
             accent_color TEXT,
             background_color TEXT,
             logo BLOB,
             logo_type TEXT,
             custom_domain TEXT UNIQUE,
             updated_at TEXT NOT NULL
         );",
    )
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct TeamBranding {
    pub team_id: String,
    pub display_name: String,
    pub accent_color: Option<String>,
    pub background_color: Option<String>,
    pub has_logo: bool,
    /// Changes with every edit; logo URLs carry it to bust caches.
    pub version: String,
    pub custom_domain: Option<String>,
}

/// New text settings for a team's branding.
pub struct BrandingUpdate<'a> {
    pub display_name: &'a str,
    pub accent_color: Option<&'a str>,
    pub background_color: Option<&'a str>,
    pub custom_domain: Option<&'a str>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum BrandingSaved {
    Saved,
    /// Another team already uses the custom domain.
    DomainTaken,
}

const COLUMNS: &str = "team_id, display_name, accent_color, background_color, logo IS NOT NULL, updated_at, custom_domain";

fn map(r: &rusqlite::Row<'_>) -> rusqlite::Result<TeamBranding> {
    Ok(TeamBranding {
        team_id: r.get(0)?,
        display_name: r.get(1)?,
        accent_color: r.get(2)?,
        background_color: r.get(3)?,
        has_logo: r.get(4)?,
        version: r.get(5)?,
        custom_domain: r.get(6)?,
    })
}

fn ensure_row(conn: &Connection, team: &str) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT OR IGNORE INTO team_branding (team_id, updated_at) VALUES (?1, ?2)",
        params![team, Utc::now().to_rfc3339()],
    )?;
    Ok(())
}

impl Database {
    pub fn team_branding(&self, team: &str) -> anyhow::Result<Option<TeamBranding>> {
        Ok(self
            .lock_conn()
            .query_row(&format!("SELECT {COLUMNS} FROM team_branding WHERE team_id = ?1"), params![team], map)
            .optional()?)
    }

    pub fn set_team_branding(&self, team: &str, actor: &str, update: &BrandingUpdate<'_>) -> anyhow::Result<BrandingSaved> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        if let Some(domain) = update.custom_domain {
            let owner: Option<String> = tx
                .query_row("SELECT team_id FROM team_branding WHERE custom_domain = ?1", params![domain], |r| r.get(0))
                .optional()?;
            if owner.is_some_and(|owner| owner != team) {
                return Ok(BrandingSaved::DomainTaken);
            }
        }
        ensure_row(&tx, team)?;
        tx.execute(
            "UPDATE team_branding SET display_name = ?2, accent_color = ?3, background_color = ?4, custom_domain = ?5, updated_at = ?6
             WHERE team_id = ?1",
            params![team, update.display_name, update.accent_color, update.background_color, update.custom_domain, Utc::now().to_rfc3339()],
        )?;
        super::teams::audit(&tx, team, actor, "branding.update", None, update.custom_domain)?;
        tx.commit()?;
        Ok(BrandingSaved::Saved)
    }

    /// Sets (`Some`) or removes the logo.
    pub fn set_team_logo(&self, team: &str, actor: &str, logo: Option<(&[u8], &str)>) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let tx = conn.transaction()?;
        ensure_row(&tx, team)?;
        let (bytes, kind) = logo.map_or((None, None), |(b, k)| (Some(b), Some(k)));
        tx.execute(
            "UPDATE team_branding SET logo = ?2, logo_type = ?3, updated_at = ?4 WHERE team_id = ?1",
            params![team, bytes, kind, Utc::now().to_rfc3339()],
        )?;
        super::teams::audit(&tx, team, actor, "branding.logo", None, None)?;
        tx.commit()?;
        Ok(())
    }

    pub fn team_logo(&self, team: &str) -> anyhow::Result<Option<(Vec<u8>, String)>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT logo, logo_type FROM team_branding WHERE team_id = ?1 AND logo IS NOT NULL",
                params![team],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?)
    }

    /// The team whose item a share link points at, if any.
    pub fn share_team(&self, code: &str) -> anyhow::Result<Option<String>> {
        Ok(self
            .lock_conn()
            .query_row(
                "SELECT d.team_id FROM share_links s JOIN drawer_items d ON d.id = s.item_id WHERE s.code = ?1",
                params![code],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten())
    }

    /// Custom domain → team, for every team that set one.
    pub fn branding_domains(&self) -> anyhow::Result<Vec<(String, String)>> {
        let conn = self.lock_conn();
        let mut stmt = conn.prepare("SELECT custom_domain, team_id FROM team_branding WHERE custom_domain IS NOT NULL")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }
}
