//! `/api/e2ee/*`: the account's end-to-end encryption keys (docs/E2EE.md §4.2).
//! Bodies carry only public keys and wrapped keys; the server checks their
//! shape and who may write them, never their contents.

use super::*;
use std::collections::BTreeMap;

use crate::db::{DeviceKeySaved, E2eeDeviceKey, Rotated, Rotation};
use crate::e2ee::{is_key, PUBLIC_KEY_LEN, SEALED_KEY_LEN, WRAPPED_KEY_LEN};
use serde::Serialize;

#[derive(Serialize)]
pub(super) struct E2eeState {
    enabled: bool,
    key_epoch: i64,
    /// The account key wrapped by the recovery code.
    recovery_wrapped_key: Option<String>,
    /// From the last rotation: devices holding the previous key check it
    /// before taking the new one.
    #[serde(skip_serializing_if = "Option::is_none")]
    rotation_proof: Option<String>,
    /// Every device that registered a key; a missing `wrapped_account_key`
    /// means it waits for another device to hand it the account key.
    devices: Vec<E2eeDeviceKey>,
}

fn state_of(state: &AppState, user: &str) -> Result<E2eeState, (StatusCode, String)> {
    let account = state.db.e2ee_account(user).map_err(internal_err)?;
    let devices = state.db.e2ee_device_keys(user).map_err(internal_err)?;
    Ok(E2eeState {
        enabled: account.is_some(),
        key_epoch: account.as_ref().map_or(0, |a| a.key_epoch),
        rotation_proof: account.as_ref().and_then(|a| a.rotation_proof.clone()),
        recovery_wrapped_key: account.and_then(|a| a.recovery_wrapped_key),
        devices,
    })
}

fn bad_key() -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, t!("密钥格式不正确", "The key has the wrong format").to_owned())
}

fn key_replaced() -> (StatusCode, String) {
    (StatusCode::CONFLICT, t!("加密密钥已更换，请刷新后重试", "The encryption key changed. Refresh and try again.").to_owned())
}

fn no_device() -> (StatusCode, String) {
    (StatusCode::NOT_FOUND, t!("设备不存在", "The device doesn't exist").to_owned())
}

pub(super) async fn get_state(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
) -> Result<Response, (StatusCode, String)> {
    let body = state_of(&state, &auth.user_id)?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(body)).into_response())
}

#[derive(Deserialize)]
pub(super) struct EnableRequest {
    device_id: String,
    public_key: String,
    /// The account key sealed to `public_key`.
    wrapped_account_key: String,
    recovery_wrapped_key: String,
}

pub(super) async fn enable(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(req): Json<EnableRequest>,
) -> Result<Json<E2eeState>, (StatusCode, String)> {
    if !is_key(&req.public_key, PUBLIC_KEY_LEN)
        || !is_key(&req.wrapped_account_key, SEALED_KEY_LEN)
        || !is_key(&req.recovery_wrapped_key, WRAPPED_KEY_LEN)
    {
        return Err(bad_key());
    }
    let enabled = state
        .db
        .enable_e2ee(&auth.user_id, &req.device_id, &req.public_key, &req.wrapped_account_key, &req.recovery_wrapped_key)
        .map_err(internal_err)?;
    match enabled {
        None => return Err(no_device()),
        Some(false) => {
            return Err((
                StatusCode::CONFLICT,
                t!("这个账号已经开启了端到端加密", "End-to-end encryption is already on for this account").to_owned(),
            ));
        }
        Some(true) => {}
    }
    tracing::info!(user = %auth.user_id, "end-to-end encryption turned on");
    state.broadcast_user(&auth.user_id, WsEvent::E2eeChanged);
    Ok(Json(state_of(&state, &auth.user_id)?))
}

#[derive(Deserialize)]
pub(super) struct DeviceKeyRequest {
    public_key: String,
    /// The account key sealed to `public_key`: from another device approving
    /// this one, or from this device after entering the recovery code.
    #[serde(default)]
    wrapped_account_key: Option<String>,
    /// The epoch of the account key in `wrapped_account_key`; refused when a
    /// rotation replaced it. Older clients leave it out.
    #[serde(default)]
    key_epoch: Option<i64>,
}

pub(super) async fn put_device_key(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Path(device): Path<String>,
    Json(req): Json<DeviceKeyRequest>,
) -> Result<Json<E2eeState>, (StatusCode, String)> {
    if !is_key(&req.public_key, PUBLIC_KEY_LEN)
        || req.wrapped_account_key.as_deref().is_some_and(|w| !is_key(w, SEALED_KEY_LEN))
    {
        return Err(bad_key());
    }
    let saved = state
        .db
        .set_e2ee_device_key(&auth.user_id, &device, &req.public_key, req.wrapped_account_key.as_deref(), req.key_epoch)
        .map_err(internal_err)?;
    match saved {
        DeviceKeySaved::Saved => {}
        DeviceKeySaved::NoDevice => return Err(no_device()),
        DeviceKeySaved::NotEnabled => {
            return Err((
                StatusCode::CONFLICT,
                t!("这个账号还没有开启端到端加密", "End-to-end encryption isn't on for this account").to_owned(),
            ));
        }
        DeviceKeySaved::StaleEpoch => return Err(key_replaced()),
        DeviceKeySaved::KeyChanged => {
            return Err((
                StatusCode::CONFLICT,
                t!("这台设备的密钥已更换，请刷新后重试", "This device's key changed. Refresh and try again.").to_owned(),
            ));
        }
    }
    state.broadcast_user(&auth.user_id, WsEvent::E2eeChanged);
    Ok(Json(state_of(&state, &auth.user_id)?))
}

/// Every encrypted item's wrapped content key, for rotating the account key.
pub(super) async fn item_keys(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
) -> Result<Response, (StatusCode, String)> {
    let keys = state.db.e2ee_item_keys(&auth.user_id).map_err(internal_err)?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(keys)).into_response())
}

/// Most items one rotation re-wraps; the body limit of the route follows it.
const MAX_ROTATED_ITEMS: usize = 100_000;
pub(super) const ROTATE_BODY_LIMIT: usize = 32 * 1024 * 1024;

#[derive(Deserialize)]
pub(super) struct RotateRequest {
    expected_epoch: i64,
    /// The new account key wrapped by a new recovery code.
    recovery_wrapped_key: String,
    /// Made with the previous account key over the new one.
    rotation_proof: String,
    /// Device id → the new account key sealed to it. Devices left out lose it.
    devices: BTreeMap<String, String>,
    /// Item id → its content key wrapped by the new account key.
    items: BTreeMap<String, String>,
}

pub(super) async fn rotate(
    auth: AuthUser,
    State(state): State<Arc<AppState>>,
    Json(req): Json<RotateRequest>,
) -> Result<Json<E2eeState>, (StatusCode, String)> {
    let well_formed = is_key(&req.recovery_wrapped_key, WRAPPED_KEY_LEN)
        && is_key(&req.rotation_proof, 32)
        && !req.devices.is_empty()
        && req.devices.values().all(|k| is_key(k, SEALED_KEY_LEN))
        && req.items.len() <= MAX_ROTATED_ITEMS
        && req.items.values().all(|k| is_key(k, WRAPPED_KEY_LEN));
    if !well_formed {
        return Err(bad_key());
    }
    let rotation = Rotation {
        expected_epoch: req.expected_epoch,
        recovery_wrapped_key: &req.recovery_wrapped_key,
        proof: &req.rotation_proof,
        devices: &req.devices,
        items: &req.items,
    };
    match state.db.rotate_e2ee(&auth.user_id, &rotation).map_err(internal_err)? {
        Rotated::Done(epoch) => {
            tracing::info!(user = %auth.user_id, epoch, items = req.items.len(), "end-to-end encryption key rotated");
        }
        Rotated::NotEnabled => {
            return Err((
                StatusCode::CONFLICT,
                t!("这个账号还没有开启端到端加密", "End-to-end encryption isn't on for this account").to_owned(),
            ));
        }
        Rotated::StaleEpoch => return Err(key_replaced()),
        Rotated::ItemsChanged => {
            return Err((
                StatusCode::CONFLICT,
                t!("加密条目有变化，请重试", "Encrypted items changed meanwhile. Try again.").to_owned(),
            ));
        }
        Rotated::UnknownDevice => return Err(no_device()),
    }
    state.broadcast_user(&auth.user_id, WsEvent::E2eeChanged);
    Ok(Json(state_of(&state, &auth.user_id)?))
}
