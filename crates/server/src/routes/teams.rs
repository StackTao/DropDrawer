//! `/api/teams/*`: teams, members, invites and the audit log (docs/TEAMS.md).

use super::*;
use crate::access::{self, require_team_role};
use crate::admin::ClientIp;
use crate::db::{JoinOutcome, TeamRole, TeamRow};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::RngCore;
use serde::Serialize;
use sha2::{Digest, Sha256};

const MAX_NAME_CHARS: usize = 64;
const DEFAULT_INVITE_HOURS: i64 = 72;
const MAX_INVITE_HOURS: i64 = 24 * 14;
const MAX_INVITE_USES: i64 = 50;

#[derive(Serialize)]
pub(super) struct TeamInfo {
    id: String,
    name: String,
    role: &'static str,
    member_count: i64,
    key_epoch: i64,
    rotation_pending: bool,
    created_at: chrono::DateTime<Utc>,
}

impl From<TeamRow> for TeamInfo {
    fn from(row: TeamRow) -> Self {
        Self {
            id: row.id,
            name: row.name,
            role: row.role.as_str(),
            member_count: row.member_count,
            key_epoch: row.key_epoch,
            rotation_pending: row.rotation_pending,
            created_at: row.created_at,
        }
    }
}

#[derive(Deserialize)]
pub(super) struct TeamName {
    name: String,
}

#[derive(Deserialize, Default)]
pub(super) struct NewInvite {
    #[serde(default)]
    role: Option<String>,
    #[serde(default)]
    max_uses: Option<i64>,
    #[serde(default)]
    expires_in_hours: Option<i64>,
}

#[derive(Serialize)]
pub(super) struct InviteInfo {
    code: String,
    role: &'static str,
    max_uses: i64,
    expires_at: chrono::DateTime<Utc>,
}

#[derive(Deserialize)]
pub(super) struct JoinTeam {
    code: String,
}

#[derive(Deserialize)]
pub(super) struct NewRole {
    role: String,
}

#[derive(Serialize)]
pub(super) struct MemberInfo {
    user_id: String,
    username: String,
    role: &'static str,
    joined_at: chrono::DateTime<Utc>,
}

#[derive(Serialize)]
pub(super) struct AuditInfo {
    at: chrono::DateTime<Utc>,
    actor_user_id: String,
    actor_username: Option<String>,
    action: String,
    target: Option<String>,
    target_username: Option<String>,
    detail: Option<String>,
}

fn bad_request(message: String) -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, message)
}

fn checked_name(raw: &str) -> Result<String, (StatusCode, String)> {
    let name = raw.trim();
    if name.is_empty() || name.chars().count() > MAX_NAME_CHARS || name.chars().any(char::is_control) {
        return Err(bad_request(
            t!("团队名称需为 1–64 个字符", "Team names must be 1–64 characters").to_string(),
        ));
    }
    Ok(name.to_owned())
}

fn invite_digest(code: &str) -> String {
    hex::encode(Sha256::digest(code.trim().as_bytes()))
}

/// Tells every device of `user_id` to refetch its teams.
fn teams_changed(state: &AppState, user_id: &str) {
    state.broadcast_user(user_id, WsEvent::TeamsChanged);
}

fn team_for(state: &AppState, team_id: &str, user_id: &str) -> Result<TeamInfo, (StatusCode, String)> {
    state
        .db
        .get_team_for_user(team_id, user_id)
        .map_err(internal_err)?
        .map(TeamInfo::from)
        .ok_or_else(access::team_not_found)
}

pub(super) async fn list_teams(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
) -> Result<Json<Vec<TeamInfo>>, (StatusCode, String)> {
    let teams = state.db.list_teams_for_user(&auth.user_id).map_err(internal_err)?;
    Ok(Json(teams.into_iter().map(TeamInfo::from).collect()))
}

pub(super) async fn create_team(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Json(req): Json<TeamName>,
) -> Result<Json<TeamInfo>, (StatusCode, String)> {
    let name = checked_name(&req.name)?;
    crate::policy::ensure_team_creation(&state, &auth.user_id)?;
    let created = state
        .db
        .create_team(&Uuid::new_v4().to_string(), &name, &auth.user_id)
        .map_err(internal_err)?
        .ok_or_else(|| {
            (
                StatusCode::CONFLICT,
                t!("加入的团队已达上限", "You are in too many teams").to_string(),
            )
        })?;
    teams_changed(&state, &auth.user_id);
    Ok(Json(created.into()))
}

pub(super) async fn rename_team(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team_id): Path<String>,
    Json(req): Json<TeamName>,
) -> Result<Json<TeamInfo>, (StatusCode, String)> {
    require_team_role(&state.db, &team_id, &auth.user_id, TeamRole::Admin)?;
    let name = checked_name(&req.name)?;
    state.db.rename_team(&team_id, &name, &auth.user_id).map_err(internal_err)?;
    for member in state.db.team_member_ids(&team_id).map_err(internal_err)? {
        teams_changed(&state, &member);
    }
    team_for(&state, &team_id, &auth.user_id).map(Json)
}

/// Deletes the team after removing its items, so their stored objects go too.
pub(super) async fn delete_team(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team_id): Path<String>,
) -> Result<StatusCode, (StatusCode, String)> {
    require_team_role(&state.db, &team_id, &auth.user_id, TeamRole::Owner)?;
    let members = state.db.team_member_ids(&team_id).map_err(internal_err)?;
    state.delete_team(&team_id).await.map_err(internal_err)?;
    // Its custom domain, if any, stops answering.
    crate::branding::forget_domains(&state);
    for member in members {
        teams_changed(&state, &member);
    }
    Ok(StatusCode::OK)
}

pub(super) async fn create_invite(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team_id): Path<String>,
    body: Option<Json<NewInvite>>,
) -> Result<Response, (StatusCode, String)> {
    let caller = require_team_role(&state.db, &team_id, &auth.user_id, TeamRole::Admin)?;
    let req = body.map(|Json(b)| b).unwrap_or_default();
    let role = match req.role.as_deref() {
        None => TeamRole::Member,
        Some(raw) => match TeamRole::parse(raw) {
            Some(role @ (TeamRole::Member | TeamRole::Admin)) => role,
            _ => return Err(bad_request(t!("无效的角色", "Invalid role").to_string())),
        },
    };
    if role == TeamRole::Admin && caller != TeamRole::Owner {
        return Err(access::not_allowed());
    }
    let max_uses = req.max_uses.unwrap_or(1);
    let hours = req.expires_in_hours.unwrap_or(DEFAULT_INVITE_HOURS);
    if !(1..=MAX_INVITE_USES).contains(&max_uses) || !(1..=MAX_INVITE_HOURS).contains(&hours) {
        return Err(bad_request(
            t!("邀请次数或有效期超出范围", "Invite uses or lifetime out of range").to_string(),
        ));
    }
    let mut raw = [0u8; 24];
    rand::rngs::OsRng.fill_bytes(&mut raw);
    let code = URL_SAFE_NO_PAD.encode(raw);
    let expires_at = Utc::now() + Duration::hours(hours);
    state
        .db
        .create_team_invite(&invite_digest(&code), &team_id, role, max_uses, expires_at, &auth.user_id)
        .map_err(internal_err)?;
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(InviteInfo { code, role: role.as_str(), max_uses, expires_at }),
    )
        .into_response())
}

/// Wrong codes count against the account and the address, like pairing codes.
pub(super) async fn join_team(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    ClientIp(ip): ClientIp,
    Json(req): Json<JoinTeam>,
) -> Result<Json<TeamInfo>, (StatusCode, String)> {
    let keys = [format!("team-user:{}", auth.user_id), format!("team-ip:{ip}")];
    if keys.iter().any(|k| state.team_joins.is_blocked(k)) {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            t!("尝试次数过多，请稍后再试", "Too many attempts. Try again later.").to_string(),
        ));
    }
    let outcome = state
        .db
        .redeem_team_invite(&invite_digest(&req.code), &auth.user_id)
        .map_err(internal_err)?;
    let team_id = match outcome {
        JoinOutcome::Joined { team_id, .. } => {
            for member in state.db.team_member_ids(&team_id).map_err(internal_err)? {
                teams_changed(&state, &member);
            }
            team_id
        }
        JoinOutcome::AlreadyMember { team_id } => team_id,
        JoinOutcome::Invalid => {
            keys.iter().for_each(|k| state.team_joins.record_failure(k));
            return Err((
                StatusCode::NOT_FOUND,
                t!("邀请不存在、已用完或已过期", "This invite does not exist, is used up or has expired").to_string(),
            ));
        }
        JoinOutcome::TeamFull => {
            return Err((StatusCode::CONFLICT, t!("团队成员已满", "This team is full").to_string()));
        }
        JoinOutcome::TooManyTeams => {
            return Err((StatusCode::CONFLICT, t!("加入的团队已达上限", "You are in too many teams").to_string()));
        }
    };
    team_for(&state, &team_id, &auth.user_id).map(Json)
}

pub(super) async fn list_members(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team_id): Path<String>,
) -> Result<Json<Vec<MemberInfo>>, (StatusCode, String)> {
    access::team_role(&state.db, &team_id, &auth.user_id)?;
    let members = state.db.list_team_members(&team_id).map_err(internal_err)?;
    Ok(Json(
        members
            .into_iter()
            .map(|m| MemberInfo { user_id: m.user_id, username: m.username, role: m.role.as_str(), joined_at: m.joined_at })
            .collect(),
    ))
}

/// An admin removes a member, the owner removes anyone else, anyone but the
/// owner may leave. The owner hands ownership over before leaving.
pub(super) async fn remove_member(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path((team_id, user_id)): Path<(String, String)>,
) -> Result<StatusCode, (StatusCode, String)> {
    let caller = access::team_role(&state.db, &team_id, &auth.user_id)?;
    let leaving = user_id == auth.user_id;
    let target = state.db.team_role(&team_id, &user_id).map_err(internal_err)?;
    let Some(target) = target else {
        return Err((StatusCode::NOT_FOUND, t!("成员不存在", "No such member").to_string()));
    };
    if target == TeamRole::Owner {
        return Err(if leaving {
            (
                StatusCode::CONFLICT,
                t!("所有者需要先转让团队才能退出", "Hand the team over before leaving it").to_string(),
            )
        } else {
            access::not_allowed()
        });
    }
    if !leaving && (caller < TeamRole::Admin || (target == TeamRole::Admin && caller != TeamRole::Owner)) {
        return Err(access::not_allowed());
    }
    let action = if leaving { "member.leave" } else { "member.remove" };
    let members = state.db.team_member_ids(&team_id).map_err(internal_err)?;
    state
        .db
        .remove_team_member(&team_id, &user_id, &auth.user_id, action)
        .map_err(internal_err)?;
    for member in members {
        teams_changed(&state, &member);
    }
    Ok(StatusCode::OK)
}

pub(super) async fn set_member_role(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path((team_id, user_id)): Path<(String, String)>,
    Json(req): Json<NewRole>,
) -> Result<StatusCode, (StatusCode, String)> {
    require_team_role(&state.db, &team_id, &auth.user_id, TeamRole::Owner)?;
    let role = TeamRole::parse(&req.role).ok_or_else(|| bad_request(t!("无效的角色", "Invalid role").to_string()))?;
    if user_id == auth.user_id {
        return Err(bad_request(t!("不能修改自己的角色", "You cannot change your own role").to_string()));
    }
    let changed = state
        .db
        .set_team_member_role(&team_id, &user_id, role, &auth.user_id)
        .map_err(internal_err)?;
    match changed {
        crate::db::RoleChange::NotFound => {
            return Err((StatusCode::NOT_FOUND, t!("成员不存在", "No such member").to_string()));
        }
        crate::db::RoleChange::NeedsTeamKey => {
            return Err((StatusCode::CONFLICT, t!(
                "请先在团队加密设置中授权新所有者的设备",
                "Approve a device for the new owner in team encryption settings first"
            ).to_string()));
        }
        crate::db::RoleChange::Updated => {}
    }
    for member in state.db.team_member_ids(&team_id).map_err(internal_err)? {
        teams_changed(&state, &member);
    }
    Ok(StatusCode::OK)
}

pub(super) async fn list_audit(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team_id): Path<String>,
) -> Result<Json<Vec<AuditInfo>>, (StatusCode, String)> {
    require_team_role(&state.db, &team_id, &auth.user_id, TeamRole::Admin)?;
    let rows = state.db.list_team_audit(&team_id).map_err(internal_err)?;
    Ok(Json(
        rows.into_iter()
            .map(|r| AuditInfo {
                at: r.at,
                actor_user_id: r.actor_user_id,
                actor_username: r.actor_username,
                action: r.action,
                target: r.target,
                target_username: r.target_username,
                detail: r.detail,
            })
            .collect(),
    ))
}

use crate::db::team_keys::{Change as KeyChange, State as KeyState};

pub(super) async fn keys(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
) -> Result<Json<KeyState>, access::HttpError> {
    require_team_role(&state.db, &team, &auth.user_id, TeamRole::Member)?;
    state
        .db
        .team_key_state(&team, &auth.user_id)
        .map_err(internal_err)?
        .map(Json)
        .ok_or_else(access::team_not_found)
}

pub(super) async fn publish_keys(
    State(state): State<Arc<AppState>>,
    auth: AuthUser,
    Path(team): Path<String>,
    Json(update): Json<KeyChange>,
) -> Result<Json<KeyState>, access::HttpError> {
    use crate::e2ee::{PUBLIC_KEY_LEN, SEALED_KEY_LEN, WRAPPED_KEY_LEN, is_key};
    let required = if update.expected_epoch == 0 {
        TeamRole::Owner
    } else {
        TeamRole::Admin
    };
    require_team_role(&state.db, &team, &auth.user_id, required)?;
    if update.devices.is_empty()
        || update
            .devices
            .values()
            .any(|g| !is_key(&g.public_key, PUBLIC_KEY_LEN) || !is_key(&g.sealed, SEALED_KEY_LEN))
        || update.proof.as_ref().is_some_and(|v| !is_key(v, 32))
        || update
            .backup
            .as_ref()
            .is_some_and(|v| !is_key(v, WRAPPED_KEY_LEN))
        || update
            .backup_id
            .as_ref()
            .is_some_and(|v| !crate::e2ee::is_key_id(v))
        || update.items.values().any(|v| !is_key(v, WRAPPED_KEY_LEN))
    {
        return Err(bad_request(
            t!("密钥格式不正确", "Invalid key format").into(),
        ));
    }
    if !state
        .db
        .publish_team_keys(&team, &auth.user_id, &update)
        .map_err(internal_err)?
    {
        return Err((
            StatusCode::CONFLICT,
            t!(
                "团队密钥或设备已变化，请刷新后重试",
                "Team keys or devices changed. Refresh and retry."
            )
            .into(),
        ));
    }
    for member in state.db.team_member_ids(&team).map_err(internal_err)? {
        teams_changed(&state, &member);
    }
    keys(State(state), auth, Path(team)).await
}
