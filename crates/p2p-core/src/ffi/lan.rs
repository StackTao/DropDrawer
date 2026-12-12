//! C ABI for no-account LAN sharing. Results of `lan_send` arrive through
//! `lan_poll`, like transfer progress arrives through `poll_events`.

use std::ffi::c_char;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use super::{current_node, ffi_call, parse_c_str, runtime};
use crate::{LanOffer, LanPeer, LanSendOutcome, LanVisibility};

/// Finished sends not yet collected by `lan_poll`.
static SENDS: Mutex<Vec<LanSendResult>> = Mutex::new(Vec::new());

#[derive(Deserialize)]
struct ConfigureReq {
    name: String,
    visibility: LanVisibility,
    /// Browse for (and, while visible, announce to) nearby devices.
    #[serde(default)]
    discovery: bool,
}

#[derive(Serialize)]
struct Poll {
    visible: bool,
    peers: Vec<LanPeer>,
    offers: Vec<LanOffer>,
    sends: Vec<LanSendResult>,
}

#[derive(Serialize, Clone)]
struct LanSendResult {
    send_id: String,
    outcome: Option<LanSendOutcome>,
    error: Option<String>,
}

#[derive(Deserialize)]
struct SendReq {
    peer: LanPeer,
    sender_name: String,
    paths: Vec<String>,
}

#[derive(Deserialize)]
struct RespondReq {
    offer_id: String,
    /// Folder to save into; absent or null declines.
    #[serde(default)]
    inbox: Option<String>,
}

fn take_sends() -> Vec<LanSendResult> {
    std::mem::take(&mut *SENDS.lock().unwrap_or_else(|e| e.into_inner()))
}

/// # Safety
/// A non-null `req_json` must point to a readable NUL-terminated string
/// for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dropdrawer_p2p_lan_configure(req_json: *const c_char) -> *mut c_char {
    ffi_call(|| -> Result<_, String> {
        let node = current_node()?;
        let raw = unsafe { parse_c_str(req_json)? };
        let req: ConfigureReq = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
        node.set_lan_visibility(req.visibility);
        if req.discovery {
            let _runtime = runtime().enter();
            node.lan_start_discovery(req.name)
                .map_err(|e| e.to_string())?;
        } else {
            node.lan_stop_discovery();
        }
        Ok(node.lan_visible())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dropdrawer_p2p_lan_poll() -> *mut c_char {
    ffi_call(|| -> Result<_, String> {
        let node = current_node()?;
        Ok(Poll {
            visible: node.lan_visible(),
            peers: node.lan_peers(),
            offers: node.lan_offers(),
            sends: take_sends(),
        })
    })
}

/// Starts offering files; returns a send id that a later `lan_poll` reports.
///
/// # Safety
/// A non-null `req_json` must point to a readable NUL-terminated string
/// for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dropdrawer_p2p_lan_send(req_json: *const c_char) -> *mut c_char {
    ffi_call(|| -> Result<_, String> {
        let node = current_node()?;
        let raw = unsafe { parse_c_str(req_json)? };
        let req: SendReq = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
        let send_id = uuid::Uuid::new_v4().to_string();
        let id = send_id.clone();
        runtime().spawn(async move {
            let paths = req.paths.into_iter().map(PathBuf::from).collect();
            let result = node.lan_send(req.peer, req.sender_name, paths).await;
            let (outcome, error) = match result {
                Ok(outcome) => (Some(outcome), None),
                Err(err) => (None, Some(err.to_string())),
            };
            SENDS
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(LanSendResult {
                    send_id: id,
                    outcome,
                    error,
                });
        });
        Ok(send_id)
    })
}

/// # Safety
/// A non-null `req_json` must point to a readable NUL-terminated string
/// for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dropdrawer_p2p_lan_respond(req_json: *const c_char) -> *mut c_char {
    ffi_call(|| -> Result<_, String> {
        let node = current_node()?;
        let raw = unsafe { parse_c_str(req_json)? };
        let req: RespondReq = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
        let _runtime = runtime().enter();
        node.lan_respond(&req.offer_id, req.inbox.map(PathBuf::from))
            .map_err(|e| e.to_string())?;
        Ok(true)
    })
}
