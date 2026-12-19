//! Download plans (P2P from the source device or a LAN replica, or cloud)
//! and server-side downloads of cloud copies.

use super::*;
use super::items::{item_gone, readable_item};

#[derive(Debug, Deserialize)]
pub(super) struct DownloadPlanQuery {
    #[serde(default)]
    prefer_replica: bool,
    #[serde(default)]
    requester_device_id: Option<String>,
}

// Private addresses can be routed on a wider LAN than /24. Prefer subnet
// matches, and let QUIC authenticate the peer and confirm actual reachability.
pub(super) fn lan_candidates(requester: &[String], source: &[String]) -> (bool, Vec<String>) {
    use std::net::{IpAddr, SocketAddr};
    let ips: Vec<_> = requester
        .iter()
        .filter_map(|s| s.parse::<SocketAddr>().ok().map(|a| a.ip()))
        .collect();
    let mut same_prefix = false;
    let mut addresses = Vec::new();
    for address in source {
        let Ok(socket) = address.parse::<SocketAddr>() else {
            continue;
        };
        let mut usable = false;
        for ip in &ips {
            match (*ip, socket.ip()) {
                (IpAddr::V4(a), IpAddr::V4(b)) if a != b && a.is_private() && b.is_private() => {
                    usable = true;
                    same_prefix |= a.octets()[..3] == b.octets()[..3];
                }
                (IpAddr::V6(a), IpAddr::V6(b))
                    if a != b
                        && !a.is_unicast_link_local()
                        && !a.is_loopback()
                        && !a.is_unspecified()
                        && a.octets()[..8] == b.octets()[..8] =>
                {
                    usable = true;
                    same_prefix = true;
                }
                _ => {}
            }
        }
        if usable {
            addresses.push(address.clone());
        }
    }
    (same_prefix, addresses)
}

pub(super) async fn get_download_plan(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(query): Query<DownloadPlanQuery>,
) -> Result<Json<DownloadPlan>, (StatusCode, String)> {
    let item = Some(readable_item(&state, &auth.user_id, &id)?)
        .filter(|item| !item.is_expired(Utc::now()))
        .filter(|item| query.requester_device_id.as_deref().is_none_or(|d| item.is_for_device(d)))
        .ok_or_else(item_gone)?;

    let mut p2p = None;
    let can_pull = if item.encryption.is_some() {
        state.db.e2ee_device_keys(&auth.user_id).map_err(internal_err)?.iter().any(|key| {
            Some(&key.device_id) == query.requester_device_id.as_ref() && key.wrapped_account_key.is_some()
        })
    } else {
        true
    };
    if can_pull && item.transfer_mode != TransferMode::CloudCached {
        let devices = state
            .list_devices_with_presence(&auth.user_id)
            .map_err(internal_err)?;
        // A team item's source device belongs to the member who put it there.
        let putter_devices = if item.user_id == auth.user_id {
            Vec::new()
        } else {
            state.list_devices_with_presence(&item.user_id).map_err(internal_err)?
        };
        let requester = devices
            .iter()
            .find(|d| Some(&d.id) == query.requester_device_id.as_ref());
        let mut candidates = Vec::new();
        if query.prefer_replica
            && let (Some(rx), Some(hash)) = (
                requester.filter(|d| d.iroh_node_id.is_some()),
                item.blake3_hash.as_deref(),
            )
        {
            for d in devices
                .iter()
                .filter(|d| d.online && d.id != rx.id && d.id != item.owner_device_id)
            {
                let has_replica = state
                    .ready_files
                    .get(&(auth.user_id.clone(), d.id.clone()))
                    .is_some_and(|files| files.get(&id).is_some_and(|h| h == hash));
                if !has_replica {
                    continue;
                }
                let (same_prefix, addresses) = lan_candidates(&rx.direct_addrs, &d.direct_addrs);
                if !addresses.is_empty() {
                    candidates.push((!same_prefix, d, addresses, Some(hash.to_owned())));
                }
            }
        }
        candidates.sort_by_key(|(less_likely, ..)| *less_likely);
        if let Some(owner) = devices
            .iter()
            .chain(&putter_devices)
            .find(|d| d.user_id == item.user_id && d.id == item.owner_device_id && d.online)
        {
            candidates.push((false, owner, owner.direct_addrs.clone(), None));
        }
        for (_, source, direct_addrs, replica_hash) in candidates {
            let Some(node_id) = source.iroh_node_id.clone() else {
                continue;
            };
            let challenge = Uuid::new_v4();
            let token = if item.encryption.is_some() {
                if let Some(team) = &item.team_id {
                    format!("ak1:team:{team}:{challenge}")
                } else {
                    format!("ak1:{challenge}")
                }
            } else {
                challenge.to_string()
            };
            if state.send_to_device(
                &source.user_id,
                &source.id,
                WsEvent::AuthorizeP2pToken {
                    item_id: id.clone(),
                    token: token.clone(),
                    requester_device_id: query
                        .requester_device_id
                        .clone()
                        .unwrap_or_else(|| "unknown".into()),
                    expires_at: Utc::now() + Duration::minutes(10),
                    requester_node_id: requester.and_then(|d| d.iroh_node_id.clone()),
                },
            ) {
                p2p = Some(P2pSourceInfo {
                    device_id: source.id.clone(),
                    iroh_node_id: node_id,
                    iroh_relay_url: source.iroh_relay_url.clone(),
                    direct_addrs,
                    transfer_token: token,
                    replica_hash,
                });
                break;
            }
        }
    }

    let mut cloud = None;
    if item.cloud_ready
        && let (Some(backend_id), Some(storage_path)) = (
            item.storage_backend_id.as_deref(),
            item.storage_path.as_deref(),
        )
    {
        let settings = state.runtime_settings();
        let backend = state
            .db
            .get_item_backend(backend_id, &item)
            .map_err(internal_err)?;
        let backend = match backend {
            Some(b)
                if policy::ensure_endpoints_allowed(&settings, &b.config)
                    .await
                    .is_ok() =>
            {
                Some(b)
            }
            _ => None,
        };
        if let Some(backend) = backend {
            let provider = state
                .build_storage_provider(&backend)
                .map_err(internal_err)?;
            let content_sha256 = state.db.cloud_sha256(&item.id, backend_id, storage_path).map_err(internal_err)?;
            match provider.resolve_download(storage_path).await {
                Ok(DownloadResolution::DirectUrl(url)) => {
                    cloud = Some(CloudDownloadInfo {
                        url,
                        content_sha256,
                        is_direct_url: true,
                        backend_name: backend.name,
                    });
                }
                Ok(DownloadResolution::Stream { .. }) => {
                    cloud = Some(CloudDownloadInfo {
                        url: format!("/api/drawer/items/{}/download", item.id),
                        content_sha256,
                        is_direct_url: false,
                        backend_name: backend.name,
                    });
                }
                Err(err) => {
                    tracing::warn!("cloud download resolution failed for {}: {err}", item.id);
                }
            }
        }
    }

    Ok(Json(DownloadPlan {
        item_id: item.id,
        p2p,
        cloud,
    }))
}

pub(super) async fn download_item_content(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Response, (StatusCode, String)> {
    let item = Some(readable_item(&state, &auth.user_id, &id)?)
        .filter(|item| !item.is_expired(Utc::now()))
        .ok_or_else(item_gone)?;

    let (Some(backend_id), Some(storage_path)) =
        (item.storage_backend_id.as_deref(), item.storage_path.as_deref())
    else {
        return Err((
            StatusCode::BAD_REQUEST,
            "item is not cached on cloud storage".to_string(),
        ));
    };

    let backend = state
        .db
        .get_item_backend(backend_id, &item)
        .map_err(internal_err)?
        .ok_or_else(|| (StatusCode::NOT_FOUND, t!("存储策略不存在", "Storage not found").to_string()))?;
    let provider = provider_for(&state, &backend).await?;

    match provider
        .resolve_download(storage_path)
        .await
        .map_err(internal_err)?
    {
        DownloadResolution::DirectUrl(url) => Ok(Redirect::temporary(&url).into_response()),
        DownloadResolution::Stream {
            stream,
            content_length,
            content_type,
        } => {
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
            builder = builder
                .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
                .header(header::CONTENT_SECURITY_POLICY, "sandbox");
            let body = Body::from_stream(stream);
            builder.body(body).map_err(internal_err)
        }
    }
}
