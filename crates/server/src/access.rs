//! The one place that decides who may read or change a team and its items
//! (docs/TEAMS.md §4). Membership is read from the database on every request,
//! so a removed member loses access on their next request.

use axum::http::StatusCode;

use crate::db::{Database, DrawerItemRow, TeamRole};

pub type HttpError = (StatusCode, String);

fn internal(err: anyhow::Error) -> HttpError {
    tracing::error!("access check failed: {err}");
    (StatusCode::INTERNAL_SERVER_ERROR, err.to_string())
}

/// Non-members get the same answer as for a team that does not exist.
pub fn team_not_found() -> HttpError {
    (
        StatusCode::NOT_FOUND,
        t!("团队不存在", "This team does not exist").to_string(),
    )
}

pub fn not_allowed() -> HttpError {
    (
        StatusCode::FORBIDDEN,
        t!("你在这个团队里没有这项权限", "Your team role does not allow this").to_string(),
    )
}

/// Where items are listed or added.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Space {
    Personal,
    Team(String),
}

impl Space {
    /// `personal` (or absent, for older clients) or `team:<id>`.
    pub fn parse(raw: Option<&str>) -> Result<Self, HttpError> {
        match raw.map(str::trim) {
            None | Some("") | Some("personal") => Ok(Self::Personal),
            Some(other) => match other.strip_prefix("team:") {
                Some(id) if !id.is_empty() => Ok(Self::Team(id.to_owned())),
                _ => Err((
                    StatusCode::BAD_REQUEST,
                    t!("无效的空间", "Invalid space").to_string(),
                )),
            },
        }
    }

    pub fn team_id(&self) -> Option<&str> {
        match self {
            Self::Personal => None,
            Self::Team(id) => Some(id),
        }
    }
}

/// The caller's role, or 404 when they are not in the team.
pub fn team_role(db: &Database, team_id: &str, user_id: &str) -> Result<TeamRole, HttpError> {
    db.team_role(team_id, user_id)
        .map_err(internal)?
        .ok_or_else(team_not_found)
}

/// Like [`team_role`], and 403 when the role is below `min`.
pub fn require_team_role(db: &Database, team_id: &str, user_id: &str, min: TeamRole) -> Result<TeamRole, HttpError> {
    let role = team_role(db, team_id, user_id)?;
    if role < min {
        return Err(not_allowed());
    }
    Ok(role)
}

/// Checks that the caller may add items to `space`.
pub fn require_writable(db: &Database, space: &Space, user_id: &str) -> Result<(), HttpError> {
    match space {
        Space::Personal => Ok(()),
        Space::Team(team_id) => team_role(db, team_id, user_id).map(|_| ()),
    }
}

/// An item the caller may read and change: their own personal item, or an
/// item of a team they belong to. Everything else looks like a missing item.
pub fn accessible_item(db: &Database, item_id: &str, user_id: &str) -> anyhow::Result<Option<DrawerItemRow>> {
    let Some(item) = db.get_drawer_item_by_id(item_id)? else {
        return Ok(None);
    };
    let allowed = match &item.team_id {
        None => item.user_id == user_id,
        Some(team_id) => db.team_role(team_id, user_id)?.is_some(),
    };
    Ok(allowed.then_some(item))
}

/// Recheck the role inside the transaction publishing team key material.
pub(crate) fn manages_keys(role: &str, enabling: bool) -> bool {
    TeamRole::from_stored(role) >= if enabling { TeamRole::Owner } else { TeamRole::Admin }
}
