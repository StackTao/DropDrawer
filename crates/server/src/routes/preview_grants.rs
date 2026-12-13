//! A visit covers one share. Only scoped file grants leave the sharing page.
use super::*;
use crate::{db::PreviewKey, storage::ByteRange};
use futures_util::StreamExt;

pub(super) const GRANT_TTL: StdDuration = StdDuration::from_secs(2 * 60 * 60);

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
    visit: Option<String>,
    #[serde(default)]
    download_only: bool,
}

fn unavailable() -> (StatusCode, String) {
    (StatusCode::SERVICE_UNAVAILABLE, t!("文件没有云端副本，请从分享页尝试局域网下载", "This file has no cloud copy. Try a LAN download from the share page").to_string())
}

pub(super) fn limit_reached() -> (StatusCode, String) {
    (StatusCode::GONE, t!("该分享链接已达到下载次数上限", "This share link has reached its download limit").to_string())
}

/// The share's item that may be previewed, after the share's own checks.
fn previewable_item(
    state: &AppState,
    share: &crate::db::ShareLinkRow,
    item_id: &str,
    download_only: bool,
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
    if !download_only && state.runtime_settings().preview.target_for(&item.name, item.size, cloud_copy).is_none() {
        return Err((StatusCode::FORBIDDEN, t!("此文件不支持预览", "This file can't be previewed").to_string()));
    }
    Ok(item)
}

fn expired() -> (StatusCode, String) {
    (StatusCode::FORBIDDEN, t!("授权无效或已过期，请重新打开分享", "Access is invalid or expired. Reopen the share.").into())
}

pub(super) fn file_key(state: &AppState, code: &str, item: &str, token: &str)
    -> Result<PreviewKey, (StatusCode, String)> {
    PreviewKey::file(&state.jwt_secret, code, item, token).ok_or_else(expired)
}

fn issue(state: &AppState, ip: &str, code: &str, item: &str, key: &PreviewKey)
    -> Result<(), (StatusCode, String)> {
    let expires = Utc::now().timestamp() + GRANT_TTL.as_secs() as i64;
    if !state.db.issue_preview(key, code, item, ip, expires).map_err(internal_err)? {
        return Err((StatusCode::TOO_MANY_REQUESTS, t!("分享授权过多，请稍后再试", "Too many share grants. Try again later.").into()));
    }
    Ok(())
}

pub(super) fn issue_visit(state: &AppState, ip: &str, share: &crate::db::ShareLinkRow)
    -> Result<String, (StatusCode, String)> {
    let visit = random_token();
    issue(state, ip, &share.code, &share.item_id, &PreviewKey::visit(&visit))?;
    Ok(visit)
}

// File-only pages start lazily, so crawlers and idle landing pages use no slots.
pub(super) async fn create_visit(
    State(state): State<Arc<AppState>>, ClientIp(ip): ClientIp, Path(code): Path<String>,
    headers: axum::http::HeaderMap,
) -> Result<Response, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;
    let passcode = super::share_ticket::request_passcode(&headers, None);
    validate_share_access(&state, &share, passcode.as_deref(), true).await?;
    let visit = issue_visit(&state, &ip, &share)?;
    Ok(([(header::CACHE_CONTROL, "no-store")],
        Json(serde_json::json!({"visit":visit,"expires_in":GRANT_TTL.as_secs()}))).into_response())
}

pub(super) async fn create_preview_grant(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(request): Json<GrantRequest>,
) -> Result<Response, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;
    if let Some(visit) = request.visit.as_deref() {
        let key = PreviewKey::visit(visit);
        let (remaining, paid) = state.db.preview_status(&key, &code, &share.item_id)
            .map_err(internal_err)?.ok_or_else(expired)?;
        validate_share_terms(&share, !paid)?;
        let item = previewable_item(&state, &share, &request.item_id, request.download_only)?;
        let grant = key.delegate(&state.jwt_secret, &code, &item.id, request.download_only);
        return Ok(([(header::CACHE_CONTROL, "no-store")],
            Json(serde_json::json!({"grant":grant,"expires_in":remaining}))).into_response());
    }
    // Older open pages continue to use independent file grants.
    let ticket_ok = request.ticket.as_deref().is_some_and(|ticket| {
        super::share_ticket::verify_ticket(&state.jwt_secret, &share.code, ticket, Utc::now().timestamp())
    });
    if ticket_ok {
        validate_share_terms(&share, false)?;
    } else {
        validate_share_access(&state, &share, None, false).await?;
    }
    let item = previewable_item(&state, &share, &request.item_id, false)?;
    validate_share_terms(&share, true)?;
    let grant = random_token();
    let ttl = GRANT_TTL;
    issue(&state, &ip, &share.code, &item.id, &PreviewKey::legacy(&grant))?;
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
    usage: Option<String>,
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
    allow_download: bool,
) -> Result<(crate::db::ShareLinkRow, DrawerItemRow, StdDuration), (StatusCode, String)> {
    let share = lookup_public_share(state, ip, code)?;
    let key = file_key(state, code, item_id, grant)?;
    if key.download && !allow_download { return Err(expired()); }
    let Some((remaining, paid)) = state.db.preview_status(&key, &share.code, item_id).map_err(internal_err)? else {
        return Err((StatusCode::FORBIDDEN, t!("预览已过期，请重新打开预览", "This preview has expired. Open it again").to_string()));
    };
    policy::ensure_share_access(state, &share.user_id)?;
    validate_share_terms(&share, !paid)?;
    let item = previewable_item(state, &share, item_id, key.download)?;
    Ok((share, item, StdDuration::from_secs(remaining)))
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
        .get_item_backend(backend_id, &item)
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

// Wait for the first nonempty chunk, without buffering the rest of the file.
// A missing object, empty/truncated first read or failed upstream costs nothing.
pub(super) async fn readable_body(
    item: &DrawerItemRow, body: Body,
) -> Result<Body, (StatusCode, String)> {
    let mut stream = body.into_data_stream();
    let first = loop {
        match stream.next().await {
            Some(Ok(bytes)) if bytes.is_empty() => continue,
            Some(Ok(bytes)) => break Some(Ok::<_, axum::Error>(bytes)),
            None if item.size == 0 => break None,
            _ => return Err(storage_error(anyhow::anyhow!("no file data"))),
        }
    };
    Ok(Body::from_stream(futures_util::stream::iter(first).chain(stream)))
}

// Count only chunks handed to HTTP, including partial reads on cancellation.
pub(super) fn metered_body(state: &AppState, code: &str, body: Body) -> Body {
    use futures_util::StreamExt;
    struct Traffic(crate::db::Database, String, u64);
    impl Traffic {
        fn count(&mut self, bytes: usize) {
            self.2 += bytes as u64;
        }
    }
    impl Drop for Traffic {
        fn drop(&mut self) {
            if self.2 > 0 && self.0.record_share_bytes(&self.1, self.2).is_err() {
                tracing::warn!("failed to record share traffic");
            }
        }
    }
    let mut traffic = Traffic(state.db.clone(), code.to_owned(), 0);
    Body::from_stream(body.into_data_stream().inspect(move |chunk| {
        if let Ok(data) = chunk {
            traffic.count(data.len());
        }
    }))
}

pub(super) async fn paid_body(
    state: &Arc<AppState>, code: &str, item: &DrawerItemRow, token: &str, body: Body,
) -> Result<Body, (StatusCode, String)> {
    let body = readable_body(item, body).await?;
    if !state.db.charge_preview(&file_key(state, code, &item.id, token)?, code, &item.id).map_err(internal_err)? {
        return Err(limit_reached());
    }
    crate::alerts::share_counted(state, code);
    Ok(metered_body(state, code, body))
}

pub(super) async fn read_preview(
    method: axum::http::Method,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path((code, item_id)): Path<(String, String)>,
    Query(query): Query<PreviewQuery>,
    headers: axum::http::HeaderMap,
) -> Result<Response, (StatusCode, String)> {
    let key = file_key(&state, &code, &item_id, &query.grant)?;
    let usage_only = method == axum::http::Method::HEAD && query.usage.is_some();
    let (share, item, _) = granted_item(&state, &ip, &code, &item_id, &query.grant,
        query.download.is_some() || usage_only).await?;
    if usage_only {
        return Response::builder()
            .header(header::CACHE_CONTROL, "private, no-store")
            .header("x-share-download-count", share.download_count.to_string())
            .body(Body::empty()).map_err(internal_err);
    }
    let (provider, storage_path) = cloud_copy(&state, &item).await?;
    let storage_path = storage_path.as_str();

    let requested = headers.get(header::RANGE).and_then(|value| value.to_str().ok());
    let mut range = match parse_range(requested, item.size) {
        Ok(range) => range,
        Err(()) => {
            return Response::builder()
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{}", item.size))
                .body(Body::empty())
                .map_err(internal_err);
        }
    };
    let head = method == axum::http::Method::HEAD;
    let ext = item.name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    let media = inline_type(&item.name).starts_with("video/") || inline_type(&item.name).starts_with("audio/");
    let seekable = media || matches!(ext.as_str(), "pdf" | "zip");
    let mut ranges = provider.supports_ranges();
    if provider.needs_range_probe() {
        ranges = match state.db.preview_ranges(&key, &item_id).map_err(internal_err)? {
            Some(value) => value,
            None if item.size > 0 && (range.is_some() || (seekable && query.download.is_none())) => {
                let supported = provider.resolve_share_range(storage_path, ByteRange { start: 0, end: 0 })
                    .await.map_err(storage_error)?.is_some();
                state.db.set_preview_ranges(&key, &item_id, supported).map_err(internal_err)?;
                supported
            }
            None => false,
        };
    }
    if !ranges {
        range = None;
    }
    let too_large = (ext == "zip" && item.size > 200 * 1024 * 1024)
        || (media && item.size > 300 * 1024 * 1024);
    let require_ranges = || (StatusCode::UNPROCESSABLE_ENTITY,
        t!("存储不支持分段读取，请直接下载原文件", "Storage cannot read ranges. Download the original instead").to_owned());
    if !head && !ranges && too_large && query.download.is_none() {
        return Err(require_ranges());
    }
    let (status, body, length) = match range {
        Some(range) if head => (StatusCode::PARTIAL_CONTENT, Body::empty(), range.len()),
        None if head => (StatusCode::OK, Body::empty(), item.size),
        Some(part) => match provider.resolve_share_range(storage_path, part).await.map_err(storage_error)? {
            Some(stream) => (StatusCode::PARTIAL_CONTENT, Body::from_stream(stream), part.len()),
            None => {
                ranges = false;
                if provider.needs_range_probe() {
                    state.db.set_preview_ranges(&key, &item_id, false).map_err(internal_err)?;
                }
                if query.download.is_none() && too_large {
                    return Err(require_ranges());
                }
                range = None;
                (StatusCode::OK, whole_file(&state, &item).await?, item.size)
            }
        },
        None => (StatusCode::OK, whole_file(&state, &item).await?, item.size),
    };

    let download = query.download.is_some();
    let disposition = if download { "attachment" } else { "inline" };
    let mut builder = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, if download { "application/octet-stream" } else { inline_type(&item.name) })
        .header(header::CONTENT_LENGTH, length.to_string())
        .header(header::ACCEPT_RANGES, if ranges { "bytes" } else { "none" })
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
    let body = if head {
        builder = builder.header("x-share-download-count", share.download_count.to_string());
        body
    } else {
        paid_body(&state, &code, &item, &query.grant, body).await?
    };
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
