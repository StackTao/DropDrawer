//! Drawer items: list, create and delete (personal or team drawers), cloud
//! upload plans and streaming uploads. Downloads are in `downloads.rs`.

use super::*;

/// Maximum devices selected for a single delivery.
pub(super) const MAX_TARGETS: usize = 32;

#[derive(Debug, Deserialize)]
pub(super) struct ListItemsQuery {
    /// The asking device; items sent to other devices are left out. Older
    /// clients omit it and see only untargeted items.
    #[serde(default)]
    device_id: Option<String>,
    /// `personal` (the default) or `team:<id>`.
    #[serde(default)]
    space: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct SpaceQuery {
    #[serde(default)]
    space: Option<String>,
}

pub(super) fn item_gone() -> (StatusCode, String) {
    (StatusCode::NOT_FOUND, t!("条目不存在或已被移出", "The item doesn't exist or was removed").to_string())
}

/// The caller's personal item, or an item of one of their teams.
pub(super) fn readable_item(state: &AppState, user_id: &str, id: &str) -> Result<DrawerItemRow, (StatusCode, String)> {
    crate::access::accessible_item(&state.db, id, user_id)
        .map_err(internal_err)?
        .ok_or_else(item_gone)
}

/// Only the member who put an item there uploads its content.
fn own_item(state: &AppState, user_id: &str, id: &str) -> Result<DrawerItemRow, (StatusCode, String)> {
    let item = readable_item(state, user_id, id)?;
    if item.user_id != user_id {
        return Err(item_gone());
    }
    Ok(item)
}

pub(super) async fn list_drawer_items(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Query(query): Query<ListItemsQuery>,
) -> Result<Json<Vec<DrawerItem>>, (StatusCode, String)> {
    let space = crate::access::Space::parse(query.space.as_deref())?;
    crate::access::require_writable(&state.db, &space, &auth.user_id)?;
    let mut items = match space.team_id() {
        None => state.list_hydrated_items(&auth.user_id),
        Some(team_id) => state.list_hydrated_team_items(team_id),
    }
    .map_err(internal_err)?;
    if let Some(device) = query.device_id.as_deref() {
        items.retain(|item| item.is_for_device(device));
    } else {
        items.retain(|item| item.target_device_ids.is_empty());
    }
    Ok(Json(items))
}

/// Deduplicated targets, all of them devices of this account.
fn checked_targets(state: &AppState, user_id: &str, targets: Vec<String>) -> Result<Vec<String>, (StatusCode, String)> {
    let mut unique: Vec<String> = Vec::new();
    for id in targets {
        if !unique.contains(&id) {
            unique.push(id);
        }
    }
    if unique.len() > MAX_TARGETS {
        return Err((StatusCode::BAD_REQUEST, t!("选择的设备太多", "Too many devices selected").into()));
    }
    if unique.is_empty() {
        return Ok(unique);
    }
    let devices = state.db.list_devices(user_id).map_err(internal_err)?;
    if unique.iter().any(|id| !devices.iter().any(|d| &d.id == id)) {
        return Err((StatusCode::BAD_REQUEST, t!("目标设备不存在", "The chosen device doesn't exist").into()));
    }
    Ok(unique)
}

pub(super) async fn create_drawer_item(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    Query(space): Query<SpaceQuery>,
    Json(req): Json<CreateDrawerItemRequest>,
) -> Result<Json<DrawerItem>, (StatusCode, String)> {
    let space = crate::access::Space::parse(space.space.as_deref())?;
    crate::access::require_writable(&state.db, &space, &auth.user_id)?;
    let team_id = space.team_id().map(str::to_owned);
    policy::ensure_content_allowed(&state, req.blake3_hash.as_deref(), None)?;
    let encryption = checked_encryption(&state, &auth.user_id, team_id.as_deref(), &req)?;
    // The share extension retries queued entries after a lost response. Give one
    // queue entry a stable UUID within this account/device, before checking quota.
    let (id, _retry_lock) = if let Some(key) = headers.get("idempotency-key") {
        use sha2::{Digest, Sha256};
        let key = key.as_bytes();
        if key.len() != 64 || !key.iter().all(u8::is_ascii_hexdigit) {
            return Err((StatusCode::BAD_REQUEST, t!("无效的重试标识", "Invalid retry identifier").into()));
        }
        let mut hash = Sha256::new();
        hash.update(auth.user_id.as_bytes());
        hash.update([0]);
        hash.update(req.device_id.as_bytes());
        hash.update(key);
        let mut bytes = [0; 16];
        bytes.copy_from_slice(&hash.finalize()[..16]);
        let id = uuid::Builder::from_custom_bytes(bytes).into_uuid().to_string();
        let lock = state.lock_drawer_item(&id).await;
        if let Some(existing) = state.hydrate_single_item(&auth.user_id, &id).map_err(internal_err)? {
            return Ok(Json(existing));
        }
        (id, Some(lock))
    } else {
        (Uuid::new_v4().to_string(), None)
    };
    // Team items go to every member; choosing devices only applies to one's own drawer.
    let target_device_ids = match team_id {
        None => checked_targets(&state, &auth.user_id, req.target_device_ids)?,
        Some(_) => Vec::new(),
    };
    match &team_id {
        Some(team) => policy::ensure_team_item_slot(&state, team)?,
        None => policy::ensure_item_slot(&state, &auth.user_id)?,
    }
    // A team item goes to the team's storage; a member's own backend is ignored.
    let storage_backend_id = match (&team_id, req.storage_backend_id) {
        (Some(team), Some(id)) => state
            .db
            .get_storage_backend(&id, &crate::db::team_owner(team))
            .map_err(internal_err)?
            .map(|b| b.id),
        (_, requested) => requested,
    };
    let now = Utc::now();
    let expires_at = Some(policy::item_expiry(&state, req.ttl_hours, now));

    let is_text = req.kind == protocol::DrawerItemKind::Text;
    // An encrypted name never reaches storage, logs or pushes: the stored
    // name is a placeholder and the type isn't kept (docs/E2EE.md §4.3).
    let sealed_name = req.encryption.as_ref().is_some_and(|e| e.sealed_name.is_some());
    let (name, mime_type) = if sealed_name {
        (protocol::SEALED_FILE_NAME.to_owned(), None)
    } else {
        (req.name, req.mime_type)
    };
    let row = DrawerItemRow {
        team_id: team_id.clone(),
        encryption,
        id: id.clone(),
        user_id: auth.user_id.clone(),
        owner_device_id: req.device_id,
        kind: req.kind,
        name,
        size: req.size,
        mime_type,
        blake3_hash: req.blake3_hash,
        text_content: req.text_content,
        thumbnail_base64: req.thumbnail_base64,
        transfer_mode: req.transfer_mode,
        storage_backend_id,
        storage_path: None,
        cloud_ready: is_text,
        expires_at,
        created_at: now,
        target_device_ids,
    };

    if !state.db.create_drawer_item(&row).map_err(internal_err)? {
        // The INSERT compares epochs atomically with the write, including
        // a plaintext request racing the first enable.
        if team_id.is_some() { return Err(team_key_changed()); }
        if state.db.e2ee_account(&auth.user_id).map_err(internal_err)?.map(|a| a.key_epoch)
            != req.encryption.as_ref().map(|e| e.key_epoch)
        {
            return Err((StatusCode::CONFLICT, t!("加密密钥已更换，请刷新后重试", "The encryption key changed. Refresh and try again.").into()));
        }
        return Err(storage_backend_not_found());
    }
    let hydrated = state
        .hydrate_single_item(&auth.user_id, &id)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::INTERNAL_SERVER_ERROR, t!("条目不存在", "Item not found").to_string()))?;

    state.broadcast_item(&hydrated, WsEvent::ItemAdded(hydrated.clone()));
    crate::push::notify_item_added(&state, &auth.user_id, &hydrated);
    if let Some(team_id) = &team_id {
        audit_item(&state, team_id, &auth.user_id, "item.add", &hydrated.id, &hydrated);
    }
    Ok(Json(hydrated))
}

fn team_key_changed() -> (StatusCode,String) {
    (StatusCode::CONFLICT,t!("请刷新团队密钥，或联系管理员授权此设备","Refresh team keys or ask an administrator to approve this device").into())
}

/// The item's encryption record as stored, after checking it fits the
/// account's keys and the item's size (docs/E2EE.md §4.3).
fn checked_encryption(
    state: &AppState,
    user_id: &str,
    team: Option<&str>,
    req: &CreateDrawerItemRequest,
) -> Result<Option<String>, (StatusCode, String)> {
    let epoch = if let Some(team) = team {
        let row = state.db.get_team_for_user(team,user_id).map_err(internal_err)?
            .ok_or_else(crate::access::team_not_found)?;
        if row.rotation_pending || (row.key_epoch > 0 && req.encryption.is_none()) {
            return Err(team_key_changed());
        }
        if let Some(enc) = &req.encryption {
            if row.key_epoch == 0 || (req.kind == protocol::DrawerItemKind::File && enc.sealed_name.is_none()) {
                return Err((StatusCode::BAD_REQUEST,t!("团队加密信息不正确","Invalid team encryption details").into()))
            }
        }
        Some(row.key_epoch)
    } else {
        state.db.e2ee_account(user_id).map_err(internal_err)?.map(|a| a.key_epoch)
    };
    let Some(enc) = &req.encryption else {return Ok(None)};
    let text = req.text_content.as_deref();
    match crate::e2ee::check_item(enc, epoch, req.size, text, req.thumbnail_base64.as_deref()) {
        Ok(()) => Ok(Some(serde_json::to_string(enc).map_err(internal_err)?)),
        Err(crate::e2ee::Invalid::NotEnabled) => Err((
            StatusCode::CONFLICT,
            t!("这个账号还没有开启端到端加密", "End-to-end encryption isn't on for this account").into(),
        )),
        Err(crate::e2ee::Invalid::StaleEpoch) => Err((
            StatusCode::CONFLICT,
            t!("加密密钥已更换，请刷新后重试", "The encryption key changed. Refresh and try again.").into(),
        )),
        Err(crate::e2ee::Invalid::Malformed) => Err((
            StatusCode::BAD_REQUEST,
            t!("加密信息不正确", "The encryption details are invalid").into(),
        )),
    }
}

/// Records a team item action; text items are named only by kind (4b).
fn audit_item(state: &AppState, team_id: &str, actor: &str, action: &str, item_id: &str, item: &DrawerItem) {
    let detail = (item.kind != protocol::DrawerItemKind::Text).then_some(item.name.as_str());
    if let Err(err) = state.db.add_team_audit(team_id, actor, action, Some(item_id), detail) {
        tracing::warn!(team_id, "cannot record team audit entry: {err}");
    }
}

/// Removes an item the caller can reach: their own, or any item of a team
/// they are in. `Ok(false)` when there is no such item.
async fn remove_item(state: &AppState, user_id: &str, id: &str) -> anyhow::Result<bool> {
    let Some(item) = crate::access::accessible_item(&state.db, id, user_id)? else {
        return Ok(false);
    };
    let hydrated = item.team_id.as_ref().map(|_| crate::db::hydrate_drawer_item(&item, &[], &[]));
    let deleted = state.delete_drawer_item(&item.user_id, id).await?;
    if let (true, Some(team_id), Some(hydrated)) = (deleted, &item.team_id, &hydrated) {
        audit_item(state, team_id, user_id, "item.remove", id, hydrated);
    }
    Ok(deleted)
}

pub(super) async fn delete_drawer_item(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<StatusCode, (StatusCode, String)> {
    let deleted = remove_item(&state, &auth.user_id, &id)
        .await
        .map_err(|_| {
            tracing::warn!(item_id = %id, "drawer resource deletion failed");
            (
                StatusCode::BAD_GATEWAY,
                "could not delete drawer resource; retry later".to_string(),
            )
        })?;
    if !deleted {
        return Err((StatusCode::NOT_FOUND, t!("条目不存在或已被移出", "The item doesn't exist or was removed").to_string()));
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Debug, Deserialize)]
pub(super) struct BatchDeleteRequest {
    #[serde(default)]
    item_ids: Vec<String>,
    #[serde(default)]
    clear_all: bool,
}

pub(super) async fn batch_delete_drawer_items(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Query(space): Query<SpaceQuery>,
    Json(req): Json<BatchDeleteRequest>,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    let space = crate::access::Space::parse(space.space.as_deref())?;
    crate::access::require_writable(&state.db, &space, &auth.user_id)?;
    let mut targets = if req.clear_all {
        match space.team_id() {
            None => state.db.list_all_drawer_items(&auth.user_id),
            Some(team_id) => state.db.list_all_team_items(team_id),
        }
            .map_err(internal_err)?
            .into_iter()
            .map(|item| item.id)
            .collect()
    } else {
        req.item_ids
    };
    let mut seen = std::collections::HashSet::with_capacity(targets.len());
    targets.retain(|id| seen.insert(id.clone()));

    let mut deleted_ids = Vec::with_capacity(targets.len());
    let mut failed_ids = Vec::new();
    for id in targets {
        match remove_item(&state, &auth.user_id, &id).await {
            Ok(true) => deleted_ids.push(id),
            Ok(false) => {}
            Err(_) => {
                tracing::warn!(item_id = %id, "drawer resource deletion failed");
                failed_ids.push(id);
            }
        }
    }

    Ok(Json(serde_json::json!({
        "deleted": deleted_ids.len(),
        "item_ids": deleted_ids,
        "failed_item_ids": failed_ids,
    })))
}

#[derive(Debug, Deserialize)]
pub(super) struct UploadPlanRequest {
    #[serde(default)]
    storage_backend_id: Option<String>,
    #[serde(default)]
    content_sha256: Option<String>,
    #[serde(default)]
    size: Option<u64>,
}

pub(super) fn normalize_sha256(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        Some(trimmed.to_ascii_lowercase())
    } else {
        None
    }
}

fn pin_upload_backend(state: &AppState, item: &str, user: &str, backend: &str) -> Result<crate::db::ActiveStorageUpload, (StatusCode, String)> {
    state.db.begin_storage_upload(item, user, backend)
        .map_err(internal_err)?.ok_or_else(storage_backend_not_found)
}

// The item lock is held by the caller. Release the previous object only after
// publishing the new reference and after any concurrent deduplication has finished.
async fn release_replaced_object(state: &AppState, item: &DrawerItemRow, backend: &str, key: &str) {
    let (Some(old_backend), Some(old_key)) = (&item.storage_backend_id, &item.storage_path) else {
        return;
    };
    if old_backend == backend && old_key == key {
        return;
    }
    if state
        .delete_unreferenced_object(old_backend, old_key)
        .await
        .is_err()
    {
        tracing::warn!(item_id = %item.id, "could not remove replaced storage object");
    }
}

pub(super) async fn request_upload_plan(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<UploadPlanRequest>,
) -> Result<Json<UploadPlan>, (StatusCode, String)> {
    let _item_lock = state.lock_drawer_item(&id).await;
    let item = own_item(&state, &auth.user_id, &id)?;

    let backend_id = req
        .storage_backend_id
        .as_deref()
        .or(item.storage_backend_id.as_deref());
    let backend = state
        .resolve_upload_backend(&item, backend_id)
        .map_err(internal_err)?;
    policy::ensure_upload_allowed(&state, &auth.user_id, &backend)?;
    let expected_size = req.size.unwrap_or(item.size);
    encrypted_size_matches(&item, expected_size)?;
    let sha256 = normalize_sha256(req.content_sha256.as_deref());
    policy::ensure_content_allowed(&state, item.blake3_hash.as_deref(), sha256.as_deref())?;
    if matches!(&backend.config, StorageBackendConfig::Local { .. }) {
        LocalUploadTooLarge::check(state.local_max_file_bytes(), item.size.max(expected_size))
            .map_err(|err| (StatusCode::PAYLOAD_TOO_LARGE, err.to_string()))?;
    }
    let provider = provider_for(&state, &backend).await?;
    let _pin = pin_upload_backend(&state, &item.id, &backend.owner_key(), &backend.id)?;

    // Telegram-style instant deduplication: strictly scoped to the same user
    // and same storage backend, verified against physical storage before reuse.
    if let Some(content_sha256) = sha256
        && let Some(reused_path) = state
            .db
            .find_reusable_cloud_object(
                &auth.user_id,
                &backend.id,
                &content_sha256,
                expected_size,
                &item.id,
            )
            .map_err(internal_err)?
    {
        let _storage_lock = state.lock_storage_object(&backend.id, &reused_path).await;
        let still_referenced = state
            .db
            .count_other_storage_refs(&backend.id, &reused_path, &item.id)
            .map_err(internal_err)?
            > 0;
        if still_referenced && provider.object_exists(&reused_path).await.unwrap_or(false) {
            state
                .db
                .mark_item_cloud_ready_with_sha256(
                    &item.id,
                    &auth.user_id,
                    &backend.id,
                    &reused_path,
                    Some(expected_size),
                    None,
                    Some(&content_sha256),
                )
                .map_err(internal_err)?;
            drop(_storage_lock);
            release_replaced_object(&state, &item, &backend.id, &reused_path).await;
            let hydrated = state
                .hydrate_single_item(&auth.user_id, &item.id)
                .map_err(internal_err)?
                .ok_or_else(|| (StatusCode::NOT_FOUND, t!("条目已被移出", "The item was removed").to_string()))?;
            state.broadcast_item(&hydrated, WsEvent::ItemUpdated(hydrated.clone()));
            return Ok(Json(UploadPlan::AlreadyCached {
                item: Box::new(hydrated),
            }));
        }
    }

    let remote_key = item_storage_key(
        &crate::db::storage_namespace(&backend.owner_key()),
        &Uuid::new_v4().to_string(),
        &item.name,
    );

    const DIRECT_UPLOAD_SECONDS: u64 = 1800;
    if let Some(presigned) = provider.presign_upload(&remote_key, DIRECT_UPLOAD_SECONDS) {
        state.db.record_direct_upload_plan(
            &item.id, &backend.id, &remote_key, Utc::now().timestamp() + DIRECT_UPLOAD_SECONDS as i64,
        ).map_err(internal_err)?;
        return Ok(Json(UploadPlan::DirectPresignedPut {
            url: presigned.url,
            headers: presigned.headers,
            storage_backend_id: backend.id,
            remote_key,
        }));
    }

    Ok(Json(UploadPlan::ServerStreamPut {
        url: format!(
            "/api/drawer/items/{}/upload?storage_backend_id={}",
            item.id, backend.id
        ),
        storage_backend_id: backend.id,
    }))
}

#[derive(Debug, Deserialize)]
pub(super) struct UploadQuery {
    #[serde(default)]
    storage_backend_id: Option<String>,
}

/// An encrypted item's content is exactly the ciphertext it was created
/// for: a different size means a plaintext (or foreign) upload, which must
/// not be stored under an item other devices will try to decrypt.
fn encrypted_size_matches(item: &DrawerItemRow, size: u64) -> Result<(), (StatusCode, String)> {
    if item.encryption.is_some() && size != item.size {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("加密条目的上传大小与密文大小不符", "The upload size doesn't match the encrypted item's size").to_string(),
        ));
    }
    Ok(())
}

pub(super) async fn stream_upload_item(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(query): Query<UploadQuery>,
    headers: axum::http::HeaderMap,
    body: Body,
) -> Result<Json<DrawerItem>, (StatusCode, String)> {
    let _item_lock = state.lock_drawer_item(&id).await;
    let item = own_item(&state, &auth.user_id, &id)?;

    let backend = state
        .resolve_upload_backend(
            &item,
            query
                .storage_backend_id
                .as_deref()
                .or(item.storage_backend_id.as_deref()),
        )
        .map_err(internal_err)?;
    policy::ensure_upload_allowed(&state, &auth.user_id, &backend)?;
    let provider = provider_for(&state, &backend).await?;
    let _pin = pin_upload_backend(&state, &item.id, &backend.owner_key(), &backend.id)?;

    let content_length = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
        .or(if item.size > 0 { Some(item.size) } else { None });

    let remote_key = item_storage_key(
        &crate::db::storage_namespace(&backend.owner_key()),
        &Uuid::new_v4().to_string(),
        &item.name,
    );

    use sha2::{Digest, Sha256};

    let hasher = Arc::new(std::sync::Mutex::new(Sha256::new()));
    let hasher_for_stream = hasher.clone();
    let stream = body
        .into_data_stream()
        .map_err(|e| anyhow::anyhow!("request body stream error: {e}"))
        .map_ok(move |chunk| {
            if let Ok(mut h) = hasher_for_stream.lock() {
                h.update(&chunk);
            }
            chunk
        });

    let put_res = provider
        .put_stream(&remote_key, content_length, Box::pin(stream))
        .await
        .map_err(|err| match err.downcast_ref::<LocalUploadTooLarge>() {
            Some(limit) => (StatusCode::PAYLOAD_TOO_LARGE, limit.to_string()),
            None => internal_err(err),
        })?;

    let computed_sha256 = hasher
        .lock()
        .ok()
        .map(|h| hex::encode(h.clone().finalize()));
    if let Err(err) = encrypted_size_matches(&item, put_res.bytes_written)
        .and_then(|_| policy::ensure_content_allowed(&state, item.blake3_hash.as_deref(), computed_sha256.as_deref()))
    {
        let _ = provider.delete(&put_res.stored_key).await;
        return Err(err);
    }

    state
        .db
        .mark_item_cloud_ready_with_sha256(
            &item.id,
            &auth.user_id,
            &backend.id,
            &put_res.stored_key,
            Some(put_res.bytes_written),
            None,
            computed_sha256.as_deref(),
        )
        .map_err(internal_err)?;

    release_replaced_object(&state, &item, &backend.id, &put_res.stored_key).await;
    let hydrated = state
        .hydrate_single_item(&auth.user_id, &item.id)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("条目已被移出", "The item was removed").to_string()))?;

    state.broadcast_item(&hydrated, WsEvent::ItemUpdated(hydrated.clone()));
    Ok(Json(hydrated))
}

/// Storage key for an item's cached blob. Always derived server-side.
pub(super) fn item_storage_key(user_id: &str, item_id: &str, name: &str) -> String {
    format!("{user_id}/{item_id}_{}", sanitize_filename(name))
}

#[derive(Debug, Deserialize)]
pub(super) struct ConfirmUploadRequest {
    storage_backend_id: String,
    remote_key: String,
    #[serde(default)]
    size: Option<u64>,
    #[serde(default)]
    blake3_hash: Option<String>,
    #[serde(default)]
    content_sha256: Option<String>,
}

pub(super) async fn confirm_direct_upload(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<ConfirmUploadRequest>,
) -> Result<Json<DrawerItem>, (StatusCode, String)> {
    let _item_lock = state.lock_drawer_item(&id).await;
    let item = own_item(&state, &auth.user_id, &id)?;
    let backend = state
        .db
        .get_item_backend(&req.storage_backend_id, &item)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("存储策略不存在", "Storage not found").to_string()))?;
    policy::ensure_upload_allowed(&state, &auth.user_id, &backend)?;
    // Only presigned direct uploads are confirmed by the client, and only for the
    // exact key the server handed out in the upload plan.
    if !matches!(backend.config, StorageBackendConfig::S3 { .. })
        || !state
            .db
            .direct_upload_key_matches(
                &item.id,
                &backend.id,
                &req.remote_key,
                &item_storage_key(&auth.user_id, &item.id, &item.name),
            )
            .map_err(internal_err)?
    {
        return Err((
            StatusCode::BAD_REQUEST,
            t!("存储策略或文件路径与直传计划不符", "Storage or object key does not match the direct upload plan").to_string(),
        ));
    }
    let _pin = pin_upload_backend(&state, &id, &backend.owner_key(), &backend.id)?;
    let provider = provider_for(&state, &backend).await?;
    let stored_size = provider.direct_upload_size(&req.remote_key).await.map_err(|_| (
        StatusCode::BAD_GATEWAY,
        t!("暂时无法核实云端文件，请重试", "Unable to verify the stored file. Please retry.").to_string(),
    ))?;
    let Some(stored_size) = stored_size else {
        return Err((StatusCode::CONFLICT, t!("云端尚未找到已上传的文件", "The uploaded file was not found in storage").to_string()));
    };
    encrypted_size_matches(&item, stored_size)?;
    if stored_size != req.size.unwrap_or(item.size) {
        return Err((StatusCode::CONFLICT, t!("云端文件大小与上传大小不符", "Stored file size does not match the upload size").to_string()));
    }
    let normalized_sha256 = normalize_sha256(req.content_sha256.as_deref());
    policy::ensure_content_allowed(&state, item.blake3_hash.as_deref(), normalized_sha256.as_deref())?;
    policy::ensure_content_allowed(&state, req.blake3_hash.as_deref(), None)?;
    let ok = state
        .db
        .publish_cloud_object(
            &id,
            &auth.user_id,
            &req.storage_backend_id,
            &req.remote_key,
            Some(stored_size),
            req.blake3_hash.as_deref(),
            normalized_sha256.as_deref(),
            true,
        )
        .map_err(internal_err)?;
    if !ok {
        return Err((StatusCode::NOT_FOUND, t!("条目不存在或已被移出", "The item doesn't exist or was removed").to_string()));
    }
    release_replaced_object(&state, &item, &backend.id, &req.remote_key).await;
    let hydrated = state
        .hydrate_single_item(&auth.user_id, &id)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("条目不存在或已被移出", "The item doesn't exist or was removed").to_string()))?;
    state.broadcast_item(&hydrated, WsEvent::ItemUpdated(hydrated.clone()));
    Ok(Json(hydrated))
}
