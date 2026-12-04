//! Preview grants: one download pays for a file's preview, then the page may
//! read any part of it (video seeking, PDF pages) and save it until the grant
//! expires. Grants live in memory and only cover files with a cloud copy.

use std::{
    collections::HashMap,
    time::{Duration as StdDuration, Instant},
};

use tokio::sync::Mutex;

use super::*;
use crate::storage::ByteRange;

const GRANT_TTL: StdDuration = StdDuration::from_secs(2 * 60 * 60);
const MAX_GRANTS: usize = 8192;
const MAX_GRANTS_PER_CLIENT: usize = 64;

struct Grant {
    code: String,
    item_id: String,
    client: String,
    expires: Instant,
}

#[derive(Default)]
pub(crate) struct Grants(Mutex<HashMap<String, Grant>>);

impl Grants {
    /// Reuses a live grant for the same visitor and file, so asking twice
    /// never costs a second download.
    async fn existing(&self, client: &str, code: &str, item_id: &str) -> Option<(String, StdDuration)> {
        let mut grants = self.0.lock().await;
        let now = Instant::now();
        grants.retain(|_, grant| grant.expires > now);
        grants
            .iter()
            .find(|(_, g)| g.client == client && g.code == code && g.item_id == item_id)
            .map(|(id, g)| (id.clone(), g.expires - now))
    }

    async fn has_room(&self, client: &str) -> bool {
        let grants = self.0.lock().await;
        grants.len() < MAX_GRANTS
            && grants.values().filter(|g| g.client == client).count() < MAX_GRANTS_PER_CLIENT
    }

    async fn insert(&self, code: &str, item_id: &str, client: &str) -> String {
        let id = random_token();
        self.0.lock().await.insert(
            id.clone(),
            Grant {
                code: code.to_owned(),
                item_id: item_id.to_owned(),
                client: client.to_owned(),
                expires: Instant::now() + GRANT_TTL,
            },
        );
        id
    }

    /// Time left on a grant for this share's file. Reads are not tied to the
    /// visitor's address: phones change networks mid-video, and external
    /// preview services fetch from their own servers.
    pub(super) async fn remaining(&self, id: &str, code: &str, item_id: &str) -> Option<StdDuration> {
        let now = Instant::now();
        self.0
            .lock()
            .await
            .get(id)
            .filter(|g| g.code == code && g.item_id == item_id && g.expires > now)
            .map(|g| g.expires - now)
    }
}

fn random_token() -> String {
    use rand::{RngCore, rngs::OsRng};
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

#[derive(Deserialize)]
pub(super) struct GrantRequest {
    item_id: String,
    #[serde(default)]
    ticket: Option<String>,
}

fn unavailable() -> (StatusCode, String) {
    (StatusCode::SERVICE_UNAVAILABLE, t!("文件没有云端副本，请从分享页尝试局域网下载", "This file has no cloud copy. Try a LAN download from the share page").to_string())
}

fn limit_reached() -> (StatusCode, String) {
    (StatusCode::GONE, t!("该分享链接已达到下载次数上限", "This share link has reached its download limit").to_string())
}

/// The share's item that may be previewed, after the share's own checks.
fn previewable_item(
    state: &AppState,
    share: &crate::db::ShareLinkRow,
    item_id: &str,
) -> Result<DrawerItemRow, (StatusCode, String)> {
    let item = state
        .db
        .get_share_link_items(&share.code, &share.item_id)
        .map_err(internal_err)?
        .into_iter()
        .find(|it| it.id == item_id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("所请求的文件不在该分享中", "The requested file isn't part of this share").to_string()))?;
    if item.kind != DrawerItemKind::File {
        return Err((StatusCode::BAD_REQUEST, t!("只能预览文件", "Only files can be previewed").to_string()));
    }
    let cloud_copy = item.cloud_ready && item.storage_backend_id.is_some() && item.storage_path.is_some();
    if state.runtime_settings().preview.target_for(&item.name, item.size, cloud_copy).is_none() {
        return Err((StatusCode::FORBIDDEN, t!("此文件不支持预览", "This file can't be previewed").to_string()));
    }
    Ok(item)
}

pub(super) async fn create_preview_grant(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(request): Json<GrantRequest>,
) -> Result<Response, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;
    let ticket_ok = request.ticket.as_deref().is_some_and(|ticket| {
        super::share_ticket::verify_ticket(&state.jwt_secret, &share.code, ticket, Utc::now().timestamp())
    });
    if ticket_ok {
        validate_share_terms(&share, false)?;
    } else {
        validate_share_access(&state, &share, None, false).await?;
    }
    let item = previewable_item(&state, &share, &request.item_id)?;
    if !item.cloud_ready || item.storage_backend_id.is_none() || item.storage_path.is_none() {
        return Err(unavailable());
    }
    let (grant, ttl) = match state.preview_grants.existing(&ip, &share.code, &item.id).await {
        Some(found) => found,
        None => {
            validate_share_terms(&share, true)?;
            if !state.preview_grants.has_room(&ip).await {
                return Err((StatusCode::TOO_MANY_REQUESTS, t!("预览请求过多，请稍后再试", "Too many previews. Try again later").to_string()));
            }
            if !state.db.increment_share_download(&share.code).map_err(internal_err)? {
                return Err(limit_reached());
            }
            (state.preview_grants.insert(&share.code, &item.id, &ip).await, GRANT_TTL)
        }
    };
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(serde_json::json!({ "grant": grant, "expires_in": ttl.as_secs() })),
    )
        .into_response())
}

#[derive(Deserialize)]
pub(super) struct PreviewQuery {
    grant: String,
    #[serde(default)]
    download: Option<String>,
}

/// Single ranges only (`a-b`, `a-`, `-n`). `Ok(None)` means "send it all";
/// `Err` means the range cannot be satisfied.
pub(super) fn parse_range(header: Option<&str>, size: u64) -> Result<Option<ByteRange>, ()> {
    let Some(spec) = header.and_then(|value| value.trim().strip_prefix("bytes=")) else {
        return Ok(None);
    };
    // Several ranges would need multipart replies. Sending everything is allowed.
    if spec.contains(',') || size == 0 {
        return Ok(None);
    }
    let (start, end) = spec.split_once('-').ok_or(())?;
    let (start, end) = match (start.trim(), end.trim()) {
        ("", suffix) => {
            let len: u64 = suffix.parse().map_err(|_| ())?;
            if len == 0 {
                return Err(());
            }
            (size.saturating_sub(len), size - 1)
        }
        (start, "") => (start.parse().map_err(|_| ())?, size - 1),
        (start, end) => {
            let start: u64 = start.parse().map_err(|_| ())?;
            let end: u64 = end.parse().map_err(|_| ())?;
            (start, end.min(size - 1))
        }
    };
    if start > end || start >= size {
        return Err(());
    }
    Ok(Some(ByteRange { start, end }))
}

/// Types a browser may play or render inline. Everything else is a download.
fn inline_type(name: &str) -> &'static str {
    let ext = name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        "ogv" => "video/ogg",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "aac" => "audio/aac",
        "wav" => "audio/wav",
        "flac" => "audio/flac",
        "ogg" | "oga" | "opus" => "audio/ogg",
        "pdf" => "application/pdf",
        _ => "application/octet-stream",
    }
}

/// A file covered by a live grant, after the share's own checks, and the time
/// left on the grant. Revoking, expiring or suspending the share, or turning
/// its previews off, ends the grant at once.
pub(super) async fn granted_item(
    state: &AppState,
    ip: &str,
    code: &str,
    item_id: &str,
    grant: &str,
) -> Result<(crate::db::ShareLinkRow, DrawerItemRow, StdDuration), (StatusCode, String)> {
    let share = lookup_public_share(state, ip, code)?;
    let Some(remaining) = state.preview_grants.remaining(grant, &share.code, item_id).await else {
        return Err((StatusCode::FORBIDDEN, t!("预览已过期，请重新打开预览", "This preview has expired. Open it again").to_string()));
    };
    policy::ensure_share_access(state, &share.user_id)?;
    validate_share_terms(&share, false)?;
    let item = previewable_item(state, &share, item_id)?;
    Ok((share, item, remaining))
}

/// The storage holding a file's cloud copy, and its key there.
pub(super) async fn cloud_copy(
    state: &AppState,
    item: &DrawerItemRow,
) -> Result<(Box<dyn crate::storage::StorageProvider>, String), (StatusCode, String)> {
    let (Some(backend_id), Some(storage_path)) =
        (item.storage_backend_id.as_deref(), item.storage_path.as_deref())
    else {
        return Err(unavailable());
    };
    let backend = state
        .db
        .get_storage_backend(backend_id, &item.user_id)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("存储策略不存在", "Storage not found").to_string()))?;
    Ok((provider_for(state, &backend).await?, storage_path.to_owned()))
}

pub(super) fn storage_error(_: anyhow::Error) -> (StatusCode, String) {
    tracing::warn!("public share preview read failed");
    (StatusCode::BAD_GATEWAY, t!("云盘下载暂时不可用", "Storage download is temporarily unavailable").to_string())
}

/// The whole file as a response body.
pub(super) async fn whole_file(state: &AppState, item: &DrawerItemRow) -> Result<Body, (StatusCode, String)> {
    let (provider, storage_path) = cloud_copy(state, item).await?;
    match provider.resolve_share_download(&storage_path).await.map_err(storage_error)? {
        DownloadResolution::Stream { stream, .. } => Ok(Body::from_stream(stream)),
        DownloadResolution::DirectUrl(_) => Err(storage_error(anyhow::anyhow!("direct url"))),
    }
}

pub(super) async fn read_preview(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path((code, item_id)): Path<(String, String)>,
    Query(query): Query<PreviewQuery>,
    headers: axum::http::HeaderMap,
) -> Result<Response, (StatusCode, String)> {
    let (_, item, _) = granted_item(&state, &ip, &code, &item_id, &query.grant).await?;
    let (provider, storage_path) = cloud_copy(&state, &item).await?;
    let storage_path = storage_path.as_str();

    let requested = headers.get(header::RANGE).and_then(|value| value.to_str().ok());
    let range = match parse_range(requested, item.size) {
        Ok(range) => range.filter(|_| provider.supports_ranges()),
        Err(()) => {
            return Response::builder()
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{}", item.size))
                .body(Body::empty())
                .map_err(internal_err);
        }
    };
    let (status, body, length) = match range {
        Some(range) => match provider.resolve_share_range(storage_path, range).await.map_err(storage_error)? {
            Some(stream) => (StatusCode::PARTIAL_CONTENT, Body::from_stream(stream), range.len()),
            None => return Err(storage_error(anyhow::anyhow!("ranges unsupported"))),
        },
        None => (StatusCode::OK, whole_file(&state, &item).await?, item.size),
    };

    let download = query.download.is_some();
    let disposition = if download { "attachment" } else { "inline" };
    let mut builder = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, if download { "application/octet-stream" } else { inline_type(&item.name) })
        .header(header::CONTENT_LENGTH, length.to_string())
        .header(header::ACCEPT_RANGES, if provider.supports_ranges() { "bytes" } else { "none" })
        .header(
            header::CONTENT_DISPOSITION,
            format!("{disposition}; filename*=UTF-8''{}", urlencoding::encode(&item.name)),
        )
        // Uploaded content never runs as a page of this origin.
        .header(header::CACHE_CONTROL, "private, no-store")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::CONTENT_SECURITY_POLICY, "sandbox")
        .header(header::REFERRER_POLICY, "no-referrer");
    if let Some(range) = range {
        builder = builder.header(header::CONTENT_RANGE, format!("bytes {}-{}/{}", range.start, range.end, item.size));
    }
    // External preview services fetch saved copies from their own servers.
    if !download {
        builder = builder.header(header::HeaderName::from_static("cross-origin-resource-policy"), "same-origin");
    }
    builder.body(body).map_err(internal_err)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn range(start: u64, end: u64) -> Option<ByteRange> {
        Some(ByteRange { start, end })
    }

    #[test]
    fn single_ranges_are_parsed_against_the_size() {
        assert_eq!(parse_range(None, 10), Ok(None));
        assert_eq!(parse_range(Some("bytes=0-3"), 10), Ok(range(0, 3)));
        assert_eq!(parse_range(Some("bytes=4-"), 10), Ok(range(4, 9)));
        assert_eq!(parse_range(Some("bytes=-3"), 10), Ok(range(7, 9)));
        assert_eq!(parse_range(Some("bytes=-30"), 10), Ok(range(0, 9)));
        assert_eq!(parse_range(Some("bytes=5-99"), 10), Ok(range(5, 9)));
    }

    #[test]
    fn unsatisfiable_or_multiple_ranges_are_handled() {
        assert_eq!(parse_range(Some("bytes=10-"), 10), Err(()));
        assert_eq!(parse_range(Some("bytes=5-2"), 10), Err(()));
        assert_eq!(parse_range(Some("bytes=-0"), 10), Err(()));
        assert_eq!(parse_range(Some("bytes=x-1"), 10), Err(()));
        assert_eq!(parse_range(Some("bytes=0-1,4-5"), 10), Ok(None));
        assert_eq!(parse_range(Some("items=0-1"), 10), Ok(None));
        assert_eq!(parse_range(Some("bytes=0-1"), 0), Ok(None));
    }

    #[test]
    fn only_playable_types_are_inline() {
        assert_eq!(inline_type("clip.MP4"), "video/mp4");
        assert_eq!(inline_type("song.opus"), "audio/ogg");
        assert_eq!(inline_type("page.html"), "application/octet-stream");
        assert_eq!(inline_type("noext"), "application/octet-stream");
    }
}
