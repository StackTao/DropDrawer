//! Public share links: creating and listing them, the passcode gate, and the
//! public page, metadata and download endpoints.

use super::*;

pub(super) async fn create_share_link(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<CreateShareRequest>,
) -> Result<Json<ShareLinkInfo>, (StatusCode, String)> {
    let req = protocol::CreateBatchShareRequest {
        item_ids: vec![id],
        title: None,
        passcode: req.passcode,
        expires_hours: req.expires_hours,
        max_downloads: req.max_downloads,
        e2ee: req.e2ee,
    };
    create_share_for_items(&state, &auth.user_id, req).await.map(Json)
}

pub(super) async fn create_batch_share_link(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(req): Json<CreateBatchShareRequest>,
) -> Result<Json<ShareLinkInfo>, (StatusCode, String)> {
    create_share_for_items(&state, &auth.user_id, req).await.map(Json)
}

pub(super) fn format_share_display_name(custom_title: Option<&str>, items: &[DrawerItemRow]) -> String {
    if let Some(t) = custom_title.map(str::trim).filter(|s| !s.is_empty()) {
        return t.to_string();
    }
    if items.len() == 1 {
        return items[0].name.clone();
    }
    let first = &items[0].name;
    // "A 等 3 项" counts every item; English names the first and counts the rest.
    if crate::i18n::is_en() {
        let more = items.len() - 1;
        format!("{first} and {more} more {}", if more == 1 { "item" } else { "items" })
    } else {
        format!("{first} 等 {} 项", items.len())
    }
}

pub(super) async fn create_share_for_items(
    state: &Arc<AppState>,
    user_id: &str,
    req: protocol::CreateBatchShareRequest,
) -> Result<ShareLinkInfo, (StatusCode, String)> {
    let protocol::CreateBatchShareRequest { item_ids: raw_item_ids, title, passcode, expires_hours, max_downloads, e2ee } =
        req;
    let mut unique_ids = Vec::new();
    for id in raw_item_ids {
        if !unique_ids.contains(&id) {
            unique_ids.push(id);
        }
    }
    if unique_ids.is_empty() {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("请至少选择一个文件或文本条目", "Select at least one file or text item").to_string(),
        ));
    }

    let mut items = Vec::with_capacity(unique_ids.len());
    for id in &unique_ids {
        let item = crate::access::accessible_item(&state.db, id, user_id)
            .map_err(internal_err)?
            .filter(|item| !item.is_expired(Utc::now()))
            .ok_or_else(|| (StatusCode::NOT_FOUND, t!("抽屉条目不存在", "Drawer item not found").to_string()))?;

        items.push(item);
    }
    // Encrypted items need their content keys wrapped for this link; the
    // link's own key stays in its `#k=` fragment (docs/E2EE.md §4.4).
    let encrypted: Vec<&str> = items.iter().filter(|it| it.encryption.is_some()).map(|it| it.id.as_str()).collect();
    if crate::e2ee::check_share_keys(e2ee.as_ref(), &encrypted).is_err() {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("外链缺少加密条目的解密密钥，请更新应用后重试", "The link is missing keys for its encrypted items. Update the app and try again.").to_string(),
        ));
    }
    if state.db.items_blocked(user_id, &unique_ids).map_err(internal_err)? {
        return Err(removed_for_abuse());
    }

    let terms = policy::share_terms(
        state,
        user_id,
        passcode.as_deref(),
        expires_hours,
        max_downloads,
    )?;
    let (expires_hours, max_downloads) = (terms.expires_hours, terms.max_downloads);

    let code = generate_short_code();
    let passcode_hash = match passcode.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(passcode) => Some(hash_password_blocking(passcode).await.map_err(internal_err)?),
        None => None,
    };

    let clean_title = title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    let now = Utc::now();
    let expires_at = expires_hours
        .filter(|&h| h > 0)
        .map(|h| now + Duration::hours(h as i64));

    let primary_item_id = items[0].id.clone();
    let display_name = format_share_display_name(clean_title.as_deref(), &items);
    let titled = clean_title.is_some();
    let total_size: u64 = items.iter().map(DrawerItemRow::display_size).sum();
    let item_count = items.len() as u64;
    let primary_kind = if items.iter().any(|it| it.kind == DrawerItemKind::File) {
        DrawerItemKind::File
    } else {
        DrawerItemKind::Text
    };

    let extended_expiries: Vec<_> = items
        .iter()
        .filter_map(|item| {
            policy::share_extended_item_expiry(state, item, expires_at)
                .map(|next| (item.id.as_str(), item.user_id.as_str(), next))
        })
        .collect();
    let db_expiries: Vec<_> = extended_expiries
        .iter()
        .map(|&(id, _, next)| (id, next))
        .collect();

    let row = crate::db::ShareLinkRow {
        code: code.clone(),
        user_id: user_id.to_string(),
        item_id: primary_item_id.clone(),
        title: clean_title,
        passcode_hash: passcode_hash.clone(),
        max_downloads: max_downloads.filter(|&n| n > 0),
        download_count: 0,
        expires_at,
        created_at: now,
    };
    state
        .db
        .create_share_link_with_keys(&row, &unique_ids, e2ee.as_ref(), &db_expiries)
        .map_err(internal_err)?;
    for &(item_id, owner_user_id, _) in &extended_expiries {
        if let Ok(Some(hydrated)) = state.hydrate_single_item(owner_user_id, item_id) {
            state.broadcast_item(&hydrated, WsEvent::ItemUpdated(hydrated.clone()));
        }
    }
    let mut teams: Vec<&str> = items.iter().filter_map(|it| it.team_id.as_deref()).collect();
    teams.sort_unstable();
    teams.dedup();
    for team_id in teams {
        if let Err(err) = state.db.add_team_audit(team_id, user_id, "share.create", Some(&code), None) {
            tracing::warn!(team_id, "cannot record team audit entry: {err}");
        }
    }

    Ok(ShareLinkInfo {
        code: code.clone(),
        item_id: primary_item_id,
        item_name: display_name,
        item_kind: primary_kind,
        item_size: total_size,
        item_count,
        has_passcode: passcode_hash.is_some(),
        max_downloads: row.max_downloads,
        download_count: 0,
        expires_at,
        created_at: now,
        share_path: format!("/s/{code}"),
        titled,
        e2ee_key_epoch: e2ee.as_ref().and_then(|_| state.db.e2ee_account(user_id).ok().flatten()).map(|a| a.key_epoch),
        e2ee_key_id: e2ee.map(|k| k.key_id),
    })
}

pub(super) async fn list_share_links(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
) -> Result<Json<Vec<ShareLinkInfo>>, (StatusCode, String)> {
    let rows = state
        .db
        .list_share_links(&auth.user_id)
        .map_err(internal_err)?;
    let mut key_ids = state.db.share_key_ids(&auth.user_id).map_err(internal_err)?;
    let mut out = Vec::new();
    for r in rows {
        let items = state
            .db
            .get_share_link_items(&r.code, &r.item_id)
            .map_err(internal_err)?;
        if items.is_empty() {
            continue;
        }
        let display_name = format_share_display_name(r.title.as_deref(), &items);
        let total_size: u64 = items.iter().map(DrawerItemRow::display_size).sum();
        let primary_kind = if items.iter().any(|it| it.kind == DrawerItemKind::File) {
            DrawerItemKind::File
        } else {
            DrawerItemKind::Text
        };
        let (e2ee_key_id, e2ee_key_epoch) = key_ids.remove(&r.code).unzip();
        out.push(ShareLinkInfo {
            share_path: format!("/s/{}", r.code),
            titled: r.title.as_deref().is_some_and(|t| !t.trim().is_empty()),
            code: r.code,
            item_id: items[0].id.clone(),
            item_name: display_name,
            item_kind: primary_kind,
            item_size: total_size,
            item_count: items.len() as u64,
            has_passcode: r.passcode_hash.is_some(),
            max_downloads: r.max_downloads,
            download_count: r.download_count,
            expires_at: r.expires_at,
            created_at: r.created_at,
            e2ee_key_id,
            e2ee_key_epoch,
        });
    }
    Ok(Json(out))
}

pub(super) async fn delete_share_link(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(code): Path<String>,
) -> Result<StatusCode, (StatusCode, String)> {
    let ok = state
        .db
        .delete_share_link(&code, &auth.user_id)
        .map_err(internal_err)?;
    if !ok {
        return Err((StatusCode::NOT_FOUND, t!("分享链接不存在", "Share link not found").to_string()));
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Debug, Deserialize)]
pub(super) struct PublicShareQuery {
    #[serde(default)]
    passcode: Option<String>,
    #[serde(default)]
    item_id: Option<String>,
    #[serde(default)]
    peer_session: Option<String>,
    /// Download ticket from `POST /api/s/{code}/ticket`, in place of the passcode.
    #[serde(default)]
    ticket: Option<String>,
}

/// Whether `passcode` unlocks `share`. Failed attempts are rate limited per share code.
pub(super) async fn share_unlocked(
    state: &AppState,
    share: &crate::db::ShareLinkRow,
    passcode: Option<&str>,
) -> Result<bool, (StatusCode, String)> {
    let Some(ref hash) = share.passcode_hash else {
        return Ok(true);
    };
    let provided = passcode.unwrap_or("").trim();
    if provided.is_empty() {
        return Ok(false);
    }
    if state.failed_passcodes.is_blocked(&share.code) {
        return Err((
            StatusCode::TOO_MANY_REQUESTS,
            t!("提取码尝试次数过多，请稍后再试", "Too many passcode attempts. Try again later").to_string(),
        ));
    }
    if verify_password_blocking(provided, hash).await {
        Ok(true)
    } else {
        state.failed_passcodes.record_failure(&share.code);
        Ok(false)
    }
}

pub(super) async fn validate_share_access(
    state: &AppState,
    share: &crate::db::ShareLinkRow,
    passcode: Option<&str>,
    check_limit: bool,
) -> Result<(), (StatusCode, String)> {
    validate_share_terms(share, check_limit)?;
    if !share_unlocked(state, share, passcode).await? {
        return Err((StatusCode::FORBIDDEN, t!("需要正确的提取码", "A correct passcode is required").to_string()));
    }
    Ok(())
}

/// Rejects shares past their expiry or, when `check_limit`, their download limit.
pub(super) fn validate_share_terms(
    share: &crate::db::ShareLinkRow,
    check_limit: bool,
) -> Result<(), (StatusCode, String)> {
    if let Some(exp) = share.expires_at
        && exp <= Utc::now()
    {
        return Err((StatusCode::GONE, t!("该分享链接已过期", "This share link has expired").to_string()));
    }
    if check_limit
        && let Some(max) = share.max_downloads
        && share.download_count >= max
    {
        return Err((StatusCode::GONE, t!("该分享链接已达到下载次数上限", "This share link has reached its download limit").to_string()));
    }
    Ok(())
}

pub(super) async fn public_share_meta(
    method: axum::http::Method,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Query(query): Query<PublicShareQuery>,
    headers: axum::http::HeaderMap,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;

    validate_share_terms(&share, true)?;

    let items = state
        .db
        .get_share_link_items(&share.code, &share.item_id)
        .map_err(internal_err)?;
    if items.is_empty() {
        return Err((StatusCode::NOT_FOUND, t!("关联文件已被删除", "The linked file has been deleted").to_string()));
    }

    let passcode = super::share_ticket::request_passcode(&headers, query.passcode.as_deref());
    let locked = !share_unlocked(&state, &share, passcode.as_deref()).await?;

    // Without a title chosen by the sharer, the name comes from the files, which
    // the passcode protects. Before unlocking, show a neutral title instead.
    let has_custom_title = share.title.as_deref().is_some_and(|t| !t.trim().is_empty());
    let display_name = if locked && !has_custom_title {
        t!("此分享需要提取码", "This share needs a passcode").to_string()
    } else {
        format_share_display_name(share.title.as_deref(), &items)
    };
    let reveals_text = method != axum::http::Method::HEAD && !locked
        && items.iter().any(|it| it.kind == DrawerItemKind::Text);
    let mut download_count = share.download_count;
    let mut visit = None;
    let total_size: u64 = items.iter().map(DrawerItemRow::display_size).sum();
    let primary_kind = if items.iter().any(|it| it.kind == DrawerItemKind::File) {
        DrawerItemKind::File
    } else {
        DrawerItemKind::Text
    };
    let single_text = if !locked && items.len() == 1 && items[0].kind == DrawerItemKind::Text {
        items[0].text_content.clone()
    } else {
        None
    };

    // A passcode protects the file list too: before unlocking, visitors see only
    // the share's title, item count and total size.
    let visible_items: &[DrawerItemRow] = if locked { &[] } else { &items };
    let range_backends = state
        .db
        .range_backends(visible_items.iter().filter_map(|it| it.storage_backend_id.as_deref()))
        .map_err(internal_err)?;
    let share_keys = if visible_items.iter().any(|it| it.encryption.is_some()) {
        state.db.share_item_keys(&share.code).map_err(internal_err)?
    } else {
        Default::default()
    };
    let serialized_items: Vec<serde_json::Value> = visible_items
        .iter()
        .map(|it| {
            // Encrypted items: the page decrypts with the link's `#k=` key.
            // Only the share-wrapped content key is given out, never the
            // copy wrapped by the account key.
            let encryption = it.encryption_record().map(|e| serde_json::json!({
                "chunk_size": e.chunk_size,
                "stored_size": it.size,
                "key_id": share_keys.key_id,
                "wrapped_key": share_keys.items.get(&it.id),
                "sealed_name": e.sealed_name,
            }));
            serde_json::json!({
                "id": it.id,
                "name": it.name,
                "kind": it.kind,
                "size": it.display_size(),
                "encryption": encryption,
                "cloud_ready": it.cloud_ready,
                "ranges": it.cloud_ready && it.storage_backend_id.as_ref().is_some_and(|id| range_backends.contains(id)),
                "text_content": if !locked && it.kind == DrawerItemKind::Text {
                    it.text_content.clone()
                } else {
                    None
                },
            })
        })
        .collect();

    // Mixed shares deliver text here. Charge before revealing it, then let
    // this same page read the remaining files even at the download limit.
    if reveals_text && share.max_downloads.is_some() {
        let charged = if primary_kind == DrawerItemKind::File {
            let token = super::preview_grants::issue_visit(&state, &ip, &share)?;
            let key = crate::db::PreviewKey::visit(&token);
            visit = Some(token);
            state.db.charge_preview(&key, &code, &share.item_id)
        } else {
            state.db.increment_share_download(&code)
        }.map_err(internal_err)?;
        if !charged { return Err(super::preview_grants::limit_reached()); }
        crate::alerts::share_counted(&state, &code);
        download_count += 1;
    }

    let meta = Json(serde_json::json!({
        "code": share.code,
        "name": display_name,
        "kind": primary_kind,
        "size": total_size,
        "item_count": items.len(),
        "visit_supported": true,
        "visit": visit,
        "expires_in": super::preview_grants::GRANT_TTL.as_secs(),
        "items": serialized_items,
        "locked": locked,
        "has_passcode": share.passcode_hash.is_some(),
        "download_count": download_count,
        "max_downloads": share.max_downloads,
        "expires_at": share.expires_at,
        "text_content": single_text,
        // Without a title the name comes from the items; the page rebuilds it
        // from their decrypted names.
        "titled": share.title.is_some(),
    }));
    Ok(([(header::CACHE_CONTROL, "private, no-store")], meta))
}

pub(super) async fn public_share_download(
    method: axum::http::Method,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Query(query): Query<PublicShareQuery>,
) -> Result<Response, (StatusCode, String)> {
    let share = lookup_public_share(&state, &ip, &code)?;
    policy::ensure_share_access(&state, &share.user_id)?;

    let retry_session = match (&query.peer_session, &query.item_id) {
        (Some(session), Some(item)) if state.browser_shares.can_fallback(session, &code, item).await => {
            Some(session.as_str())
        }
        _ => None,
    };
    let ticket_ok = query.ticket.as_deref().is_some_and(|ticket| {
        super::share_ticket::verify_ticket(&state.jwt_secret, &share.code, ticket, Utc::now().timestamp())
    });
    if ticket_ok {
        validate_share_terms(&share, retry_session.is_none())?;
    } else {
        validate_share_access(&state, &share, query.passcode.as_deref(), retry_session.is_none()).await?;
    }

    let items = state
        .db
        .get_share_link_items(&share.code, &share.item_id)
        .map_err(internal_err)?;
    if items.is_empty() {
        return Err((StatusCode::NOT_FOUND, t!("关联文件已被删除", "The linked file has been deleted").to_string()));
    }

    let item = if let Some(ref target_id) = query.item_id {
        items
            .into_iter()
            .find(|it| &it.id == target_id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, t!("所请求的文件不在该分享中", "The requested file isn't part of this share").to_string()))?
    } else {
        items.into_iter().next().unwrap()
    };

    // Axum dispatches HEAD through GET. Never claim a LAN fallback or
    // open storage just to return headers.
    if method == axum::http::Method::HEAD {
        let size = if item.kind == DrawerItemKind::Text {
            item.text_content.as_deref().unwrap_or_default().len() as u64
        } else if item.storage_backend_id.is_some() && item.storage_path.is_some() {
            item.size
        } else {
            return Err((StatusCode::SERVICE_UNAVAILABLE, t!("文件没有云端副本", "No cloud copy available").into()));
        };
        return Response::builder().header(header::CONTENT_LENGTH, size.to_string())
            .header(header::CACHE_CONTROL, "private, no-store").body(Body::empty()).map_err(internal_err);
    }

    if item.kind == DrawerItemKind::Text {
        if !state
            .db
            .increment_share_download(&code)
            .map_err(internal_err)?
        {
            return Err((StatusCode::GONE, t!("该分享链接已达到下载次数上限", "This share link has reached its download limit").to_string()));
        }
        crate::alerts::share_counted(&state, &code);
        let text = item.text_content.unwrap_or_default();
        // Shared text never runs as a page of this origin, like uploaded files.
        return Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, "text/plain; charset=utf-8")
            .header(header::CACHE_CONTROL, "private, no-store")
            .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
            .header(header::CONTENT_SECURITY_POLICY, "sandbox")
            .body(super::preview_grants::metered_body(&state, &code, Body::from(text)))
            .map_err(internal_err);
    }

    let (Some(backend_id), Some(storage_path)) =
        (item.storage_backend_id.as_deref(), item.storage_path.as_deref())
    else {
        return Err((StatusCode::SERVICE_UNAVAILABLE, t!("文件没有云端副本，请从分享页尝试局域网下载", "This file has no cloud copy. Try a LAN download from the share page").to_string()));
    };

    let backend = state
        .db
        .get_item_backend(backend_id, &item)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("存储策略不存在", "Storage not found").to_string()))?;

    let provider = provider_for(&state, &backend).await?;
    let resolved = provider.resolve_share_download(storage_path).await.map_err(|_| {
        tracing::warn!(backend_id, "public share storage download failed");
        (StatusCode::BAD_GATEWAY, t!("云盘下载暂时不可用", "Storage download is temporarily unavailable").to_string())
    })?;
    let DownloadResolution::Stream { stream, content_length, content_type } = resolved else {
        return Err((StatusCode::BAD_GATEWAY, t!("云盘下载暂时不可用", "Storage download is temporarily unavailable").into()));
    };
    let body = super::preview_grants::readable_body(&item, Body::from_stream(stream)).await?;
    let reserved = match retry_session {
        Some(session) => state.browser_shares.take_fallback(session, &code, &item.id).await,
        None => false,
    };
    if reserved {
        let share_now = lookup_public_share(&state, &ip, &code)?;
        policy::ensure_share_access(&state, &share_now.user_id)?;
        if share_now.expires_at.is_some_and(|expires| expires <= Utc::now()) {
            return Err((StatusCode::GONE, t!("该分享链接已过期", "This share link has expired").to_string()));
        }
    } else if !state.db.increment_share_download(&code).map_err(internal_err)? {
        return Err((StatusCode::GONE, t!("该分享链接已达到下载次数上限", "This share link has reached its download limit").to_string()));
    } else {
        crate::alerts::share_counted(&state, &code);
    }

    let mut builder = Response::builder().status(StatusCode::OK);
    let ct = content_type.unwrap_or_else(|| "application/octet-stream".to_string());
    builder = builder.header(header::CONTENT_TYPE, ct);
    if let Some(len) = content_length {
        builder = builder.header(header::CONTENT_LENGTH, len.to_string());
    }
    let encoded_name = urlencoding::encode(&item.name);
    builder = builder.header(
        header::CONTENT_DISPOSITION,
        format!("attachment; filename*=UTF-8''{encoded_name}"),
    );
    // Uploaded content never runs as a page of this origin.
    builder = builder
        .header(header::CACHE_CONTROL, "private, no-store")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::CONTENT_SECURITY_POLICY, "sandbox");
    builder.body(super::preview_grants::metered_body(&state, &code, body)).map_err(internal_err)
}

/// The share behind a public code, refusing shares taken down by an admin or
/// holding blocked content.
pub(super) fn lookup_public_share(
    state: &AppState,
    ip: &str,
    code: &str,
) -> Result<crate::db::ShareLinkRow, (StatusCode, String)> {
    let share = find_public_share(state, ip, code)?;
    if state.db.share_removed(&share.code).map_err(internal_err)? {
        return Err(removed_for_abuse());
    }
    Ok(share)
}

pub(super) fn removed_for_abuse() -> (StatusCode, String) {
    (
        StatusCode::UNAVAILABLE_FOR_LEGAL_REASONS,
        t!("该分享因违反使用条款已被下架", "This share was removed for violating the terms of use").to_string(),
    )
}

/// The share behind a public code, whether or not it was taken down. Misses
/// count towards the per-address lookup limit.
pub(super) fn find_public_share(
    state: &AppState,
    ip: &str,
    code: &str,
) -> Result<crate::db::ShareLinkRow, (StatusCode, String)> {
    if state.failed_share_lookups.is_blocked(ip) {
        return Err((StatusCode::TOO_MANY_REQUESTS, t!("分享链接查询过多，请稍后重试", "Too many share link lookups. Try again later").to_string()));
    }
    // Both legacy eight-character codes and new twelve-character codes are valid.
    if matches!(code.len(), 8 | 12)
        && code.bytes().all(|byte| byte.is_ascii_alphanumeric())
        && let Some(share) = state.db.get_share_link(code).map_err(internal_err)?
    {
        return Ok(share);
    }
    state.failed_share_lookups.record_failure(ip);
    Err((StatusCode::NOT_FOUND, t!("分享链接不存在或已被撤销", "The share link doesn't exist or has been revoked").to_string()))
}

pub(super) async fn public_share_page(
    State(state): State<Arc<AppState>>,
    Path(code): Path<String>,
) -> impl IntoResponse {
    // The landing page is static. The metadata and download routes look up
    // the code and enforce the shared miss limit.
    let safe_code: String = code
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    let brand = crate::branding::for_share(&state, &safe_code);
    let page_brand = crate::branding::page_brand(brand.as_ref());
    let default_brand = t!("DropDrawer 外链分享", "DropDrawer share");
    let html = PUBLIC_SHARE_HTML
        .replace("__BRAND_CSS__", &page_brand.css)
        .replace("__BRAND_LOGO__", page_brand.logo_url.as_deref().unwrap_or("/admin/assets/logo.svg"))
        .replace("__TOOLBAR_CSS__", include_str!("preview/toolbar.css"))
        .replace("__DOC_VERSION__", DOCUMENT_VERSION.as_str())
        .replace("__LANG__", crate::i18n::current().html_tag())
        .replace("__TITLE__", page_brand.name.as_deref().unwrap_or(t!("DropDrawer 外链提取", "DropDrawer shared files")))
        .replace("__BRAND__", page_brand.name.as_deref().unwrap_or(default_brand))
        .replace("__LOADING__", t!("正在加载分享信息...", "Loading the share…"))
        .replace("__BROWSER_HINT__", t!("若长时间没有显示，请从右上角菜单选择用系统浏览器打开。", "If the page stays blank, open the link in your system browser from the menu."))
        .replace("__SHARE_CODE__", &safe_code);
    let preview = state.runtime_settings().preview;
    let html = html.replace("__PREVIEW_CONFIG__", &preview_config_json(&preview));
    // Interactive previews open the preview origin in a new tab and hand the
    // page over by message, which needs the opener link.
    let opener_policy = if preview.runs_scripts() { "same-origin-allow-popups" } else { "same-origin" };
    (
        [
            (header::VARY, "Accept-Language"),
            (header::CACHE_CONTROL, "private, no-store"),
            (header::HeaderName::from_static("x-dns-prefetch-control"), "off"),
            (header::HeaderName::from_static("cross-origin-opener-policy"), opener_policy),
            // Keep clipboard writes available to the share page's copy buttons only.
            (header::HeaderName::from_static("permissions-policy"),
             "camera=(), microphone=(), geolocation=(), display-capture=(), clipboard-read=(), clipboard-write=(self), payment=(), usb=(), serial=(), hid=(), fullscreen=(self)"),
            (header::REFERRER_POLICY, "no-referrer"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (header::X_FRAME_OPTIONS, "DENY"),
        ],
        [(header::CONTENT_SECURITY_POLICY, share_page_csp(&preview))],
        Html(html),
    )
}

/// The admin's preview settings for the page's JSON data block. `<` is escaped
/// so no value can close the surrounding script element.
fn preview_config_json(preview: &crate::preview_settings::PreviewSettings) -> String {
    preview.public_config().to_string().replace('<', "\\u003c")
}

pub(super) fn generate_short_code() -> String {
    use rand::{distributions::Alphanumeric, rngs::OsRng, Rng};
    OsRng.sample_iter(Alphanumeric).take(12).map(char::from).collect()
}

pub(super) const PUBLIC_SHARE_HTML: &str = include_str!("public_share.html");

/// Interactive previews use sandboxed srcdoc frames. The share page itself
/// cannot be framed (clickjacking the download button). Enabled external
/// preview services add their origins: frames for all of them, OnlyOffice's
/// `api.js`, and the form a WOPI client is opened with.
fn share_page_csp(preview: &crate::preview_settings::PreviewSettings) -> String {
    let mut origins = if preview.enabled {
        crate::preview_providers::provider_origins(&preview.providers)
    } else {
        Default::default()
    };
    // Embedded browsers often discard window.opener. Allow only the configured
    // preview shell as an alternative when it can pin this share origin.
    if preview.runs_scripts() && !preview.public_origin.is_empty() {
        origins.frame.push(preview.interactive_html.preview_origin.clone());
    }
    let list = |origins: &[String]| if origins.is_empty() { "'none'".to_owned() } else { origins.join(" ") };
    let scripts: String = origins.script.iter().map(|o| format!(" {o}")).collect();
    format!(
        "default-src 'none'; script-src 'self' 'unsafe-inline'{scripts}; \
style-src 'self' 'unsafe-inline'; connect-src 'self' blob: data:; worker-src 'self'; font-src blob: data:; frame-src {}; img-src 'self' data: blob:; \
media-src 'self' blob:; base-uri 'none'; form-action {}; frame-ancestors 'none'",
        list(&origins.frame),
        list(&origins.form)
    )
}

/// Public, fixed assets only. Document bytes are parsed in the recipient's browser.
const DOCUMENT_ASSETS: &[(&str, &str, &[u8])] = &[
    ("viewer.mjs", "text/javascript", include_bytes!("preview/documents.mjs")),
    ("share-viewer.js", "text/javascript", include_bytes!("preview/share_viewer.js")),
    ("external.mjs", "text/javascript", include_bytes!("preview/external.mjs")),
    ("images.mjs", "text/javascript", include_bytes!("preview/images.mjs")),
    ("text.mjs", "text/javascript", include_bytes!("preview/text.mjs")),
    ("heic_worker.js", "text/javascript", include_bytes!("preview/heic_worker.js")),
    ("archive.mjs", "text/javascript", include_bytes!("preview/archive.mjs")),
    ("e2ee.mjs", "text/javascript", include_bytes!("preview/e2ee.mjs")),
    ("epub.mjs", "text/javascript", include_bytes!("preview/epub.mjs")),
    ("model.mjs", "text/javascript", include_bytes!("preview/model.mjs")),
    ("font.mjs", "text/javascript", include_bytes!("preview/font.mjs")),
    ("fflate.mjs", "text/javascript", include_bytes!("vendor/documents/fflate.mjs")),
    ("three-addons.mjs", "text/javascript", include_bytes!("vendor/documents/three-addons.mjs")),
    ("highlight.mjs", "text/javascript", include_bytes!("vendor/documents/highlight.mjs")),
    ("markdown.mjs", "text/javascript", include_bytes!("vendor/documents/markdown.mjs")),
    ("papaparse.mjs", "text/javascript", include_bytes!("vendor/documents/papaparse.mjs")),
    ("docx.mjs", "text/javascript", include_bytes!("vendor/documents/docx.mjs")),
    ("utif.mjs", "text/javascript", include_bytes!("vendor/documents/utif.mjs")),
    ("panzoom.mjs", "text/javascript", include_bytes!("vendor/documents/panzoom.mjs")),
    ("libheif.js", "text/javascript", include_bytes!("vendor/documents/libheif.js")),
    ("libheif.wasm", "application/wasm", include_bytes!("vendor/documents/libheif.wasm")),
    ("pdf.min.mjs", "text/javascript", include_bytes!("vendor/documents/pdf.min.mjs")),
    ("pdf.worker.min.mjs", "text/javascript", include_bytes!("vendor/documents/pdf.worker.min.mjs")),
    ("pdf_viewer.mjs", "text/javascript", include_bytes!("vendor/documents/pdf_viewer.mjs")),
    ("pdf_viewer.css", "text/css", include_bytes!("vendor/documents/pdf_viewer.css")),
    ("office.js", "text/javascript", include_bytes!("vendor/documents/office.js")),
    ("LICENSES.txt", "text/plain; charset=utf-8", include_bytes!("vendor/documents/LICENSES.txt")),
];

/// PDF character maps (`cmap-*`) and standard fonts (`font-*`), one per file.
const PDF_RESOURCES: &[(&str, &str, &[u8])] = include!("vendor/documents/assets.rs");

fn document_assets() -> impl Iterator<Item = &'static (&'static str, &'static str, &'static [u8])> {
    DOCUMENT_ASSETS.iter().chain(PDF_RESOURCES)
}

// Version the whole set together so relative worker and font URLs stay in sync.
static DOCUMENT_VERSION: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for &(name, mime, bytes) in document_assets() {
        hash.update(name);
        hash.update(mime);
        hash.update((bytes.len() as u64).to_be_bytes());
        hash.update(bytes);
    }
    hex::encode(hash.finalize())
});

pub(super) async fn document_asset(Path((version, name)): Path<(String, String)>) -> Response {
    if version != *DOCUMENT_VERSION {
        return StatusCode::NOT_FOUND.into_response();
    }
    let Some(&(_, mime, bytes)) = document_assets().find(|asset| asset.0 == name) else {
        return StatusCode::NOT_FOUND.into_response();
    };
    ([
        (header::CONTENT_TYPE, mime),
        (header::CACHE_CONTROL, "public, max-age=31536000, immutable"),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        (header::CONTENT_SECURITY_POLICY, asset_policy(name.as_str())),
    ], bytes).into_response()
}

/// Workers take their policy from their own response. Only the HEIC worker
/// compiles WebAssembly and fetches the module it compiles.
fn asset_policy(name: &str) -> &'static str {
    if name == "heic_worker.js" {
        "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self'"
    } else {
        "default-src 'none'; script-src 'self'"
    }
}
