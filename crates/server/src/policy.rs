//! Enforcement of administrator policies (feature switches, quotas, per-user
//! restrictions) on user-facing endpoints. Handlers call these helpers so the
//! rules live in one place instead of being scattered through `routes.rs`.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use axum::http::StatusCode;
use chrono::{DateTime, Duration, Utc};
use protocol::{DevicePlatform, StorageBackendConfig, StorageBackendKind};

use crate::db::StorageBackendRecord;
use crate::settings::{RuntimeSettings, StoragePolicy};
use crate::state::AppState;

pub type PolicyError = (StatusCode, String);

pub(crate) fn ensure_content_allowed(
    state: &AppState, blake3: Option<&str>, sha256: Option<&str>,
) -> Result<(), PolicyError> {
    if (blake3.is_some() || sha256.is_some()) && state.db.content_blocked(blake3, sha256).map_err(internal)? {
        return Err((StatusCode::UNAVAILABLE_FOR_LEGAL_REASONS, t!("此内容已被封禁", "This content has been blocked").into()));
    }
    Ok(())
}

fn forbidden(msg: impl Into<String>) -> PolicyError {
    (StatusCode::FORBIDDEN, msg.into())
}

fn internal(err: impl std::fmt::Display) -> PolicyError {
    tracing::error!("policy lookup failed: {err}");
    (StatusCode::INTERNAL_SERVER_ERROR, err.to_string())
}

pub fn backend_kind_label(kind: StorageBackendKind) -> &'static str {
    match kind {
        StorageBackendKind::Local => t!("服务器本地存储", "server local storage"),
        StorageBackendKind::GoogleDrive => "Google Drive",
        StorageBackendKind::Quark => t!("夸克网盘", "Quark Drive"),
        StorageBackendKind::BaiduNetdisk => t!("百度网盘", "Baidu Netdisk"),
        StorageBackendKind::WebDav => "WebDAV",
        StorageBackendKind::S3 => t!("S3 兼容存储", "S3-compatible storage"),
    }
}

// ---- Accounts ----------------------------------------------------------------

/// Usernames are shown in admin tables and share pages; refuse markup-significant
/// and control characters so they can never be mistaken for code.
pub fn validate_username(username: &str) -> Result<(), PolicyError> {
    let len = username.chars().count();
    if len < 2 {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("用户名至少 2 个字符，密码至少 6 位", "Usernames need at least 2 characters and passwords at least 6").to_string(),
        ));
    }
    if len > 64 {
        return Err((StatusCode::BAD_REQUEST, t!("用户名最长 64 个字符", "Usernames can be at most 64 characters").to_string()));
    }
    if username
        .chars()
        .any(|c| c.is_control() || matches!(c, '<' | '>' | '"' | '\'' | '`' | '&' | '\\' | '/'))
    {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("用户名不能包含 < > \" ' ` & \\ / 或控制字符", "Usernames can't contain < > \" ' ` & \\ / or control characters").to_string(),
        ));
    }
    Ok(())
}

// ---- Devices & drawer items --------------------------------------------------

/// Refuse clients older than the administrator's minimum version (426 Upgrade Required).
pub fn ensure_client_version(state: &AppState, app_version: Option<&str>) -> Result<(), PolicyError> {
    let settings = state.runtime_settings();
    let Some(min) = settings.client_policy.min_version.as_deref() else {
        return Ok(());
    };
    if crate::settings::version_below(app_version, min) {
        return Err((
            StatusCode::UPGRADE_REQUIRED,
            tf!("客户端版本过低（当前 {}，服务器要求 {min} 或更新），请更新 DropDrawer 后再登录", "This client version is too old (current {}, the server requires {min} or later). Update DropDrawer and sign in again",
                app_version.unwrap_or(t!("未知", "unknown"))
            ),
        ));
    }
    Ok(())
}

/// Whether the server has terms the user hasn't agreed to in their current version.
fn terms_outdated(state: &AppState, settings: &RuntimeSettings, user_id: &str) -> Result<bool, PolicyError> {
    let Some(terms) = settings.terms.info() else {
        return Ok(false);
    };
    let accepted = state.db.accepted_terms_version(user_id).map_err(internal)?;
    Ok(accepted.as_deref() != Some(terms.version.as_str()))
}

/// Effective switches and announcement for `user_id`'s clients.
pub fn client_config(state: &AppState, user_id: &str) -> Result<protocol::ClientConfig, PolicyError> {
    let settings = state.runtime_settings();
    let user = state.db.user_policy(user_id).map_err(internal)?;
    let relay = state.db.account_relay(user_id).map_err(internal)?;
    let plan = crate::billing::for_user(state, user_id).map_err(internal)?;
    let f = &settings.features;
    Ok(protocol::ClientConfig {
        sentry_dsn: state.sentry_dsn.get().cloned(),
        server_version: env!("CARGO_PKG_VERSION").to_string(),
        features: protocol::ClientFeatures {
            browser_share_enabled: true,
            share_create_enabled: f.share_create_enabled && !user.share_blocked,
            cloud_upload_enabled: f.cloud_upload_enabled && !user.upload_blocked,
            share_requires_passcode: settings.share_policy.require_passcode,
            max_share_expires_hours: plan.max_share_expires_hours,
            max_share_downloads: settings.share_policy.max_downloads_cap,
            max_item_ttl_hours: settings.limits.max_item_ttl_hours,
            disabled_storage_kinds: settings.storage_policy.disabled_backend_kinds.clone(),
        },
        announcement: settings.client_announcement(),
        min_client_version: settings.client_policy.min_version.clone(),
        push: state.push().map(|push| push.client_config()),
        p2p_relay_url: relay.as_deref().filter(|s| !s.is_empty()).or(state.p2p_relay_url()).map(str::to_owned),
        account_p2p_relay_url: relay,
        terms_outdated: terms_outdated(state, &settings, user_id)?,
        terms: settings.terms.info(),
        billing: settings.billing.enabled.then(|| protocol::ClientBilling {
            plan_id: plan.plan_id.clone(),
            plan_name: plan.plan_name.clone(),
            until: plan.until,
            can_upgrade: settings.billing.plans.iter().any(|p| p.sellable()) && !settings.billing.providers().is_empty(),
        }),
    })
}

pub fn ensure_device_slot(
    state: &AppState,
    user_id: &str,
    requested_id: Option<&str>,
    platform: DevicePlatform,
    iroh_node_id: Option<&str>,
) -> Result<(), PolicyError> {
    let Some(limit) = crate::billing::for_user(state, user_id).map_err(internal)?.max_devices else {
        return Ok(());
    };
    let is_new = state
        .db
        .device_would_be_new(requested_id, user_id, platform, iroh_node_id)
        .map_err(internal)?;
    if is_new && state.db.count_devices(user_id).map_err(internal)? >= limit {
        return Err(forbidden(tf!("已达到每个账号最多 {limit} 台设备的上限，请先在其他设备上退出或联系管理员移除旧设备", "This account has reached the limit of {limit} devices. Sign out on another device or ask an administrator to remove an old one"
        )));
    }
    Ok(())
}

pub fn ensure_item_slot(state: &AppState, user_id: &str) -> Result<(), PolicyError> {
    let Some(limit) = crate::billing::for_user(state, user_id).map_err(internal)?.max_items else {
        return Ok(());
    };
    if state.db.count_drawer_items(user_id).map_err(internal)? >= limit {
        return Err(forbidden(tf!("抽屉已达到 {limit} 项的上限，请先清理旧条目", "The drawer has reached its limit of {limit} items. Remove some old items first"
        )));
    }
    Ok(())
}

pub fn ensure_team_item_slot(state: &AppState, team_id: &str) -> Result<(), PolicyError> {
    let Some(limit) = crate::billing::for_team(state, team_id).map_err(internal)?.max_items_per_team else {
        return Ok(());
    };
    if state.db.count_team_items(team_id).map_err(internal)? >= limit {
        return Err(forbidden(tf!("团队抽屉已达到 {limit} 项的上限，请先清理旧条目", "The team drawer has reached its limit of {limit} items. Remove some old items first"
        )));
    }
    Ok(())
}

pub fn item_expiry(state: &AppState, requested_hours: Option<u64>, now: DateTime<Utc>) -> DateTime<Utc> {
    let hours = state.runtime_settings().limits.item_ttl_hours(requested_hours);
    now + Duration::hours(hours.min(i64::MAX as u64 / 3600) as i64)
}

/// A batch link can last only as long as its earliest item. A new cap
/// restricts extensions without shortening previously granted lifetimes.
pub fn share_expiry(
    state: &AppState,
    items: &[crate::db::DrawerItemRow],
    now: DateTime<Utc>,
    hours: Option<u64>,
) -> Result<Option<DateTime<Utc>>, PolicyError> {
    let deadline = |start: DateTime<Utc>, hours: u64| {
        i64::try_from(hours).ok().and_then(Duration::try_hours)
            .and_then(|delta| start.checked_add_signed(delta))
            .ok_or_else(|| (StatusCode::BAD_REQUEST, t!("有效期过长", "Expiration is too far in the future").to_string()))
    };
    let mut expiry = hours.filter(|&h| h > 0).map(|h| deadline(now, h)).transpose()?;
    if let Some(cap) = state.runtime_settings().limits.max_item_ttl_hours {
        for item in items {
            if let Some(current) = item.expires_at {
                let limit = current.max(deadline(item.created_at, cap)?);
                expiry = Some(expiry.map_or(limit, |requested| requested.min(limit)));
            }
        }
    }
    Ok(expiry)
}

// ---- Uploads & storage backends ---------------------------------------------

pub(crate) fn delete_storage_backend(state: &AppState, id: &str, user: &str) -> Result<(), PolicyError> {
    use crate::db::BackendDeletion;
    match state.db.delete_storage_backend(id, user).map_err(internal)? {
        BackendDeletion::Deleted => Ok(()),
        BackendDeletion::Missing => Err((StatusCode::NOT_FOUND, t!("存储策略不存在", "Storage not found").into())),
        BackendDeletion::InUse(count) => Err((StatusCode::CONFLICT, tf!(
            "仍有 {count} 个条目使用此存储，请先移出相关条目。",
            "Storage is still in use. Remove the associated drawer items first (count: {count})."
        ))),
    }
}

pub fn ensure_backend_kind_allowed(
    policy: &StoragePolicy,
    kind: StorageBackendKind,
) -> Result<(), PolicyError> {
    if policy.kind_allowed(kind) {
        Ok(())
    } else {
        Err(forbidden(tf!("管理员已停用「{}」类型的存储", "The administrator has disabled “{}” storage",
            backend_kind_label(kind)
        )))
    }
}

/// Cloud/server uploads (not P2P) for `user_id` into `backend`.
pub fn ensure_upload_allowed(
    state: &AppState,
    user_id: &str,
    backend: &StorageBackendRecord,
) -> Result<(), PolicyError> {
    let settings = state.runtime_settings();
    if !settings.features.cloud_upload_enabled {
        return Err(forbidden(
            t!("管理员已关闭云端中转上传，请使用设备间 P2P 直传", "The administrator has turned off cloud relay uploads. Send files device-to-device over P2P"),
        ));
    }
    if state.db.user_policy(user_id).map_err(internal)?.upload_blocked {
        return Err(forbidden(t!("你的账号已被管理员限制上传到云端", "An administrator has blocked cloud uploads for your account")));
    }
    ensure_backend_kind_allowed(&settings.storage_policy, backend.config.kind())
}

/// Server-local quota for a storage owner (a user ID or `team:<id>`): the admin
/// ceiling (per-user override, else the plan's or server default; the owner's
/// team quota for teams) caps whatever was configured on the backend itself.
pub fn effective_local_quota(state: &AppState, owner: &str, backend_max: Option<u64>) -> Option<u64> {
    let admin_cap = match crate::db::owner_team(owner) {
        Some(team) => crate::billing::for_team(state, team)
            .map(|e| e.team_local_quota_bytes)
            .unwrap_or_else(|_| state.runtime_settings().limits.team_local_quota_bytes),
        None => state
            .db
            .user_policy(owner)
            .ok()
            .and_then(|p| p.local_quota_bytes)
            .or_else(|| crate::billing::for_user(state, owner).ok().and_then(|e| e.local_quota_bytes)),
    }
    .or_else(|| state.default_user_local_quota_bytes());
    match (backend_max, admin_cap) {
        (Some(own), Some(cap)) => Some(own.min(cap)),
        (own, cap) => own.or(cap),
    }
}

/// Endpoints the server itself will contact for this backend.
fn backend_endpoints(config: &StorageBackendConfig) -> Vec<&str> {
    match config {
        StorageBackendConfig::Local { .. } => Vec::new(),
        StorageBackendConfig::GoogleDrive {
            api_base_url,
            token_url,
            ..
        } => api_base_url
            .iter()
            .chain(token_url.iter())
            .map(String::as_str)
            .collect(),
        StorageBackendConfig::Quark { api_base_url, .. }
        | StorageBackendConfig::BaiduNetdisk { api_base_url, .. } => {
            api_base_url.iter().map(String::as_str).collect()
        }
        StorageBackendConfig::WebDav { base_url, .. } => vec![base_url.as_str()],
        StorageBackendConfig::S3 { endpoint, .. } => vec![endpoint.as_str()],
    }
}

/// With `block_private_endpoints` on, refuse backends whose endpoints resolve to
/// loopback / private / link-local addresses (SSRF into the server's network).
pub async fn ensure_endpoints_allowed(
    settings: &RuntimeSettings,
    config: &StorageBackendConfig,
) -> anyhow::Result<()> {
    if !settings.storage_policy.block_private_endpoints {
        return Ok(());
    }
    for raw in backend_endpoints(config) {
        let raw = raw.trim();
        if raw.is_empty() {
            continue;
        }
        let url = url::Url::parse(raw).map_err(|_| anyhow::anyhow!("{}", tf!("存储地址无效：{raw}", "Invalid storage URL: {raw}")))?;
        let host = url
            .host()
            .ok_or_else(|| anyhow::anyhow!("{}", tf!("存储地址缺少主机名：{raw}", "The storage URL has no host name: {raw}")))?;
        let port = url.port_or_known_default().unwrap_or(443);
        let addrs: Vec<IpAddr> = match host {
            url::Host::Ipv4(ip) => vec![IpAddr::V4(ip)],
            url::Host::Ipv6(ip) => vec![IpAddr::V6(ip)],
            url::Host::Domain(name) => {
                if name.eq_ignore_ascii_case("localhost") || name.ends_with(".localhost") {
                    vec![IpAddr::V4(Ipv4Addr::LOCALHOST)]
                } else {
                    // Fail closed: a name that can't be checked can't be allowed.
                    tokio::net::lookup_host((name, port))
                        .await
                        .map(|it| it.map(|sa| sa.ip()).collect::<Vec<_>>())
                        .ok()
                        .filter(|addrs| !addrs.is_empty())
                        .ok_or_else(|| {
                            anyhow::anyhow!(
                                "{}",
                                tf!("无法解析存储地址 {name}，安全策略要求先确认它不是内网地址", "Couldn't resolve the storage host {name}; the security policy needs to confirm it isn't a private address")
                            )
                        })?
                }
            }
        };
        if let Some(ip) = addrs.into_iter().find(|ip| is_restricted_ip(*ip)) {
            anyhow::bail!(
                "{}", tf!("存储地址 {} 指向内网或本机地址（{ip}），已被管理员的安全策略禁止", "The storage URL {} points to a private or local address ({ip}), which the administrator's security policy blocks",
                url.host_str().unwrap_or(raw)
            ));
        }
    }
    Ok(())
}

fn is_restricted_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_broadcast()
        || ip.is_multicast() // 224.0.0.0/4
        || a == 0
        || a >= 240 // reserved 240.0.0.0/4
        || (a == 100 && (64..128).contains(&b)) // carrier-grade NAT
        || (a == 198 && (b == 18 || b == 19)) // benchmarking 198.18.0.0/15
        || (a == 192 && b == 0 && c == 0) // IETF protocol assignments 192.0.0.0/24
}

fn is_restricted_v6(ip: Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_restricted_v4(v4);
    }
    let segments = ip.segments();
    let first = segments[0];
    let embedded_v4 = |hi: u16, lo: u16| {
        let [a, b] = hi.to_be_bytes();
        let [c, d] = lo.to_be_bytes();
        Ipv4Addr::new(a, b, c, d)
    };
    // Deprecated IPv4-compatible addresses (`::a.b.c.d`).
    if segments[..6].iter().all(|&s| s == 0) && !ip.is_loopback() && !ip.is_unspecified() {
        return is_restricted_v4(embedded_v4(segments[6], segments[7]));
    }
    // NAT64 (64:ff9b::/96) reaches the embedded IPv4 address.
    if segments[..6] == [0x64, 0xff9b, 0, 0, 0, 0] {
        return is_restricted_v4(embedded_v4(segments[6], segments[7]));
    }
    // 6to4 (2002::/16) carries an IPv4 address in bits 16..48.
    if first == 0x2002 {
        return is_restricted_v4(embedded_v4(segments[1], segments[2]));
    }
    ip.is_loopback()
        || ip.is_unspecified()
        || ip.is_multicast() // ff00::/8
        || (first & 0xfe00) == 0xfc00 // unique local
        || (first & 0xffc0) == 0xfe80 // link local
        || (first & 0xffc0) == 0xfec0 // deprecated site local
}

pub fn is_restricted_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_restricted_v4(v4),
        IpAddr::V6(v6) => is_restricted_v6(v6),
    }
}

// ---- Public share links ------------------------------------------------------

pub struct ShareTerms {
    pub expires_hours: Option<u64>,
    pub max_downloads: Option<u64>,
}

/// Validate a new share request and clamp its lifetime / download count to the admin caps.
pub fn share_terms(
    state: &AppState,
    user_id: &str,
    passcode: Option<&str>,
    expires_hours: Option<u64>,
    max_downloads: Option<u64>,
) -> Result<ShareTerms, PolicyError> {
    let settings = state.runtime_settings();
    if !settings.features.share_create_enabled {
        return Err(forbidden(t!("管理员已关闭公网外链分享", "The administrator has turned off public share links")));
    }
    if state.db.user_policy(user_id).map_err(internal)?.share_blocked {
        return Err(forbidden(t!("你的账号已被管理员限制创建外链", "An administrator has blocked share links for your account")));
    }
    let policy = &settings.share_policy;
    ensure_share_quota(state, user_id, policy)?;
    if policy.require_passcode && passcode.map(str::trim).is_none_or(str::is_empty) {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("服务器要求外链必须设置提取码", "This server requires a passcode for share links").to_string(),
        ));
    }
    let clamp = |requested: Option<u64>, cap: Option<u64>| match (requested.filter(|&v| v > 0), cap) {
        (Some(v), Some(cap)) => Some(v.min(cap)),
        (None, Some(cap)) => Some(cap),
        (v, None) => v,
    };
    let max_hours = crate::billing::for_user(state, user_id).map_err(internal)?.max_share_expires_hours;
    Ok(ShareTerms {
        expires_hours: clamp(expires_hours, max_hours),
        max_downloads: clamp(max_downloads, policy.max_downloads_cap),
    })
}

/// Abuse limits on creating share links: a waiting period for new accounts
/// and a daily cap per user.
fn ensure_share_quota(
    state: &AppState,
    user_id: &str,
    policy: &crate::settings::SharePolicy,
) -> Result<(), PolicyError> {
    let now = chrono::Utc::now();
    if let Some(hours) = policy.new_account_share_hours {
        let created = state.db.user_created_at(user_id).map_err(internal)?;
        if created.is_some_and(|at| now - at < chrono::Duration::hours(hours.min(i64::MAX as u64) as i64)) {
            return Err(forbidden(tf!(
                "新注册的账号需要等待 {hours} 小时后才能创建外链",
                "New accounts can create share links after {hours} hours"
            )));
        }
    }
    if let Some(max) = policy.max_shares_per_day {
        let recent = state
            .db
            .count_shares_since(user_id, now - chrono::Duration::hours(24))
            .map_err(internal)?;
        if recent >= max {
            return Err((
                StatusCode::TOO_MANY_REQUESTS,
                tf!(
                    "每天最多创建 {max} 个外链，请明天再试",
                    "You can create up to {max} share links a day. Try again tomorrow"
                ),
            ));
        }
    }
    Ok(())
}

/// Public access to a share owned by `owner_id`.
pub fn ensure_share_access(state: &AppState, owner_id: &str) -> Result<(), PolicyError> {
    if !state.runtime_settings().features.share_access_enabled {
        return Err(forbidden(t!("该服务器已暂停公网外链访问", "Public share links are paused on this server")));
    }
    match state.db.user_auth_state(owner_id).map_err(internal)? {
        Some(owner) if !owner.disabled => Ok(()),
        _ => Err(forbidden(t!("分享者的账号已停用，外链不可用", "The owner's account is disabled, so this link is unavailable"))),
    }
}

/// Creating a team: the plan must include teams and leave room for one more.
pub fn ensure_team_creation(state: &AppState, user_id: &str) -> Result<(), PolicyError> {
    let plan = crate::billing::for_user(state, user_id).map_err(internal)?;
    if !plan.teams {
        return Err(forbidden(t!("当前套餐不含团队功能，升级后可创建团队", "Your plan doesn't include teams. Upgrade to create one")));
    }
    if let Some(limit) = plan.max_teams
        && state.db.count_owned_teams(user_id).map_err(internal)? >= limit
    {
        return Err(forbidden(tf!("当前套餐最多可创建 {limit} 个团队", "Your plan allows up to {limit} teams")));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usernames_reject_markup_characters() {
        assert!(validate_username("alice_vip").is_ok());
        assert!(validate_username("someone@example.com (abc)").is_ok());
        assert!(validate_username("张三").is_ok());
        assert!(validate_username("x").is_err());
        assert!(validate_username("x');alert(1);//").is_err());
        assert!(validate_username("<img>").is_err());
        assert!(validate_username("tab\there").is_err());
    }

    #[test]
    fn restricted_ips_cover_internal_ranges() {
        for ip in [
            "127.0.0.1",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "0.0.0.0",
            "::1",
            "fd00::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "224.0.0.251",
            "240.0.0.1",
            "198.18.0.1",
            "192.0.0.8",
            "::127.0.0.1",
            "64:ff9b::a9fe:a9fe",
            "2002:7f00:1::",
            "ff02::1",
        ] {
            assert!(is_restricted_ip(ip.parse().unwrap()), "{ip} should be restricted");
        }
        for ip in ["1.1.1.1", "8.8.8.8", "2606:4700::1111", "64:ff9b::808:808", "2002:808:808::"] {
            assert!(!is_restricted_ip(ip.parse().unwrap()), "{ip} should be allowed");
        }
    }

    #[tokio::test]
    async fn endpoint_check_only_applies_when_enabled() {
        let webdav = StorageBackendConfig::WebDav {
            base_url: "http://127.0.0.1:8080/dav".into(),
            username: String::new(),
            password: String::new(),
        };
        let mut settings = RuntimeSettings::default();
        assert!(ensure_endpoints_allowed(&settings, &webdav).await.is_ok());
        settings.storage_policy.block_private_endpoints = true;
        assert!(ensure_endpoints_allowed(&settings, &webdav).await.is_err());
        let public = StorageBackendConfig::WebDav {
            base_url: "https://1.1.1.1/dav".into(),
            username: String::new(),
            password: String::new(),
        };
        assert!(ensure_endpoints_allowed(&settings, &public).await.is_ok());
    }
}

