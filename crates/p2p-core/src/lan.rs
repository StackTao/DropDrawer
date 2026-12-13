//! No-account LAN sharing (`/dropdrawer/lan/1`).
//!
//! The sender registers its files, authorizes one pull token per file for the
//! receiving node only, and sends an offer (names, sizes, BLAKE3). Nothing
//! moves until the person on the receiving device accepts: the receiver then
//! pulls every file over the normal `/dropdrawer/file/1` path, which brings
//! resumable chunks, BLAKE3 verification and delivery receipts.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::Utc;
use dashmap::DashMap;
use iroh::{EndpointAddr, EndpointId, TransportAddr, endpoint::Connection};
use serde::{Deserialize, Serialize};
use tokio::sync::oneshot;
use uuid::Uuid;

use super::{P2pNode, read_frame, write_frame};

pub const LAN_ALPN: &[u8] = b"/dropdrawer/lan/1";
const PROTOCOL_VERSION: u32 = 1;
/// Close code for "this device is not taking offers right now".
const DECLINED_CODE: u32 = 0x4c44;
/// How long an offer waits for the person to answer.
const ANSWER_WINDOW: Duration = Duration::from_secs(120);
/// Pull tokens and registrations outlive the answer by this much.
const TRANSFER_WINDOW: Duration = Duration::from_secs(60 * 60);
const HEADER_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_FILES: usize = 64;
const MAX_PENDING_OFFERS: usize = 8;
const MAX_NAME_CHARS: usize = 64;

/// Who may send this device offers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum LanVisibility {
    #[default]
    Off,
    Everyone,
    /// Everyone, for this many minutes from when it was set.
    EveryoneFor {
        minutes: u32,
    },
}

/// A nearby device, found by discovery or given by the app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanPeer {
    pub node_id: String,
    pub name: String,
    #[serde(default)]
    pub addrs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanFileOffer {
    /// Transfer events for this file carry this id.
    pub item_id: String,
    pub name: String,
    pub size: u64,
    pub blake3: String,
}

/// An offer waiting for the person on this device to answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanOffer {
    pub offer_id: String,
    pub from_node_id: String,
    pub sender_name: String,
    pub files: Vec<LanFileOffer>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LanSendOutcome {
    Accepted,
    /// Declined, not answered in time, or the device is not taking offers.
    Declined,
}

#[derive(Serialize, Deserialize)]
struct OfferFrame {
    v: u32,
    sender_name: String,
    #[serde(default)]
    relay_url: Option<String>,
    #[serde(default)]
    addrs: Vec<String>,
    files: Vec<WireFile>,
}

#[derive(Serialize, Deserialize)]
struct WireFile {
    item_id: String,
    name: String,
    size: u64,
    blake3: String,
    token: String,
}

#[derive(Serialize, Deserialize, PartialEq, Eq, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
enum ReplyFrame {
    Accept,
    Decline,
    /// The receiver finished pulling; the sender can forget the files.
    Done,
}

enum Answer {
    Accept { done: oneshot::Receiver<()> },
    Decline,
}

struct PendingOffer {
    offer: LanOffer,
    relay_url: Option<String>,
    addrs: Vec<String>,
    tokens: Vec<String>,
    answer: oneshot::Sender<Answer>,
}

#[derive(Default)]
pub(crate) struct LanState {
    visibility: Mutex<(LanVisibility, Option<Instant>)>,
    offers: DashMap<String, PendingOffer>,
    #[cfg(not(target_os = "ios"))]
    discovery: Mutex<Option<crate::lan_discovery::LanDiscovery>>,
}

impl LanState {
    pub(crate) fn set_visibility(&self, visibility: LanVisibility) {
        let until = match visibility {
            LanVisibility::EveryoneFor { minutes } => {
                Some(Instant::now() + Duration::from_secs(u64::from(minutes) * 60))
            }
            _ => None,
        };
        *self.visibility.lock().unwrap_or_else(|e| e.into_inner()) = (visibility, until);
    }

    pub(crate) fn visible(&self) -> bool {
        let (visibility, until) = *self.visibility.lock().unwrap_or_else(|e| e.into_inner());
        match visibility {
            LanVisibility::Off => false,
            LanVisibility::Everyone => true,
            LanVisibility::EveryoneFor { .. } => until.is_some_and(|until| Instant::now() < until),
        }
    }

    pub(crate) fn offers(&self) -> Vec<LanOffer> {
        self.offers
            .iter()
            .map(|entry| entry.offer.clone())
            .collect()
    }
}

/// A file name that stays inside the inbox: no directories, no control
/// characters, never empty, `.` or `..`.
pub fn lan_safe_file_name(raw: &str) -> String {
    let last = raw.rsplit(['/', '\\']).next().unwrap_or_default();
    let clean: String = last.chars().filter(|c| !c.is_control()).take(255).collect();
    let clean = clean.trim();
    if clean.is_empty() || clean == "." || clean == ".." {
        "file".to_string()
    } else {
        clean.to_string()
    }
}

fn truncated(name: &str) -> String {
    name.chars()
        .filter(|c| !c.is_control())
        .take(MAX_NAME_CHARS)
        .collect()
}

/// `dir/name`, or `dir/name (n).ext` when that is taken.
fn free_path(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.is_symlink() && !candidate.exists() {
        return candidate;
    }
    let (stem, ext) = match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() => (stem, format!(".{ext}")),
        _ => (name, String::new()),
    };
    (1..)
        .map(|n| dir.join(format!("{stem} ({n}){ext}")))
        .find(|path| !path.is_symlink() && !path.exists())
        .expect("an unused name exists")
}

/// Publish only to a vacant name, even if another application saved a
/// file while the download was running.
pub(super) fn publish(part: &Path, dest: &Path) -> std::io::Result<PathBuf> {
    let (Some(dir), Some(name)) = (dest.parent(), dest.file_name().and_then(|name| name.to_str())) else {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid LAN destination"));
    };
    let mut staged = tempfile::TempPath::try_from_path(part)?;
    let mut target = dest.to_owned();
    loop {
        match staged.persist_noclobber(&target) {
            Ok(()) => return Ok(target),
            Err(err) if err.error.kind() == std::io::ErrorKind::AlreadyExists => {
                staged = err.path;
                target = free_path(dir, name);
            }
            Err(err) => {
                let _ = err.path.keep();
                return Err(err.error);
            }
        }
    }
}

/// Receiving side of an incoming `/dropdrawer/lan/1` connection.
pub(crate) async fn handle_offer(conn: Connection, state: Arc<LanState>) -> anyhow::Result<()> {
    if !state.visible() || state.offers.len() >= MAX_PENDING_OFFERS {
        conn.close(DECLINED_CODE.into(), b"not taking offers");
        return Ok(());
    }
    let (mut send, mut recv) = tokio::time::timeout(HEADER_TIMEOUT, conn.accept_bi()).await??;
    let bytes = tokio::time::timeout(HEADER_TIMEOUT, read_frame(&mut recv)).await??;
    let frame: OfferFrame = serde_json::from_slice(&bytes)?;
    anyhow::ensure!(
        frame.v == PROTOCOL_VERSION,
        "unsupported LAN offer version {}",
        frame.v
    );
    anyhow::ensure!(
        (1..=MAX_FILES).contains(&frame.files.len()),
        "an offer carries 1 to {MAX_FILES} files"
    );

    anyhow::ensure!(
        frame.files.iter().all(|file| file.item_id.starts_with("lan-")),
        "invalid LAN item id"
    );
    let offer_id = Uuid::new_v4().to_string();
    let (answer_tx, answer_rx) = oneshot::channel();
    let offer = LanOffer {
        offer_id: offer_id.clone(),
        from_node_id: conn.remote_id().to_string(),
        sender_name: truncated(&frame.sender_name),
        files: frame
            .files
            .iter()
            .map(|f| LanFileOffer {
                item_id: f.item_id.clone(),
                name: lan_safe_file_name(&f.name),
                size: f.size,
                blake3: f.blake3.clone(),
            })
            .collect(),
    };
    state.offers.insert(
        offer_id.clone(),
        PendingOffer {
            offer,
            relay_url: frame.relay_url,
            addrs: frame.addrs,
            tokens: frame.files.into_iter().map(|f| f.token).collect(),
            answer: answer_tx,
        },
    );

    let answer = tokio::select! {
        answer = tokio::time::timeout(ANSWER_WINDOW, answer_rx) => answer.ok().and_then(Result::ok),
        _ = conn.closed() => None,
    };
    state.offers.remove(&offer_id);
    let Some(Answer::Accept { done }) = answer else {
        write_reply(&mut send, &ReplyFrame::Decline).await?;
        send.finish()?;
        // Dropping the connection now could discard the reply; the sender
        // closes it once read.
        let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
        return Ok(());
    };
    write_reply(&mut send, &ReplyFrame::Accept).await?;
    let _ = tokio::time::timeout(TRANSFER_WINDOW, done).await;
    write_reply(&mut send, &ReplyFrame::Done).await?;
    send.finish()?;
    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    Ok(())
}

async fn write_reply(
    send: &mut iroh::endpoint::SendStream,
    reply: &ReplyFrame,
) -> anyhow::Result<()> {
    write_frame(send, &serde_json::to_vec(reply)?).await
}

impl P2pNode {
    pub fn set_lan_visibility(&self, visibility: LanVisibility) {
        self.lan.set_visibility(visibility);
        self.sync_advertising();
    }

    /// Browses for nearby devices and, while visible, answers as `name`.
    /// On iOS discovery runs in Swift (Bonjour), so this does nothing there.
    pub fn lan_start_discovery(&self, name: String) -> anyhow::Result<()> {
        #[cfg(not(target_os = "ios"))]
        {
            let port = self
                .endpoint
                .bound_sockets()
                .iter()
                .find(|addr| addr.is_ipv4())
                .or(self.endpoint.bound_sockets().first())
                .map(|addr| addr.port())
                .ok_or_else(|| anyhow::anyhow!("the P2P socket is not bound"))?;
            let discovery = crate::lan_discovery::LanDiscovery::start(
                self.endpoint.id().to_string(),
                truncated(&name),
                port,
            )?;
            discovery.advertise(self.lan.visible());
            *self.lan.discovery.lock().unwrap_or_else(|e| e.into_inner()) = Some(discovery);
        }
        #[cfg(target_os = "ios")]
        let _ = name;
        Ok(())
    }

    pub fn lan_stop_discovery(&self) {
        #[cfg(not(target_os = "ios"))]
        self.lan
            .discovery
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
    }

    /// Nearby devices found by discovery (always empty on iOS).
    pub fn lan_peers(&self) -> Vec<LanPeer> {
        self.sync_advertising();
        #[cfg(not(target_os = "ios"))]
        if let Some(discovery) = self
            .lan
            .discovery
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
        {
            return discovery.peers();
        }
        Vec::new()
    }

    /// Stops answering once a timed visibility runs out.
    fn sync_advertising(&self) {
        #[cfg(not(target_os = "ios"))]
        if let Some(discovery) = self
            .lan
            .discovery
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
        {
            discovery.advertise(self.lan.visible());
        }
    }

    pub fn lan_visible(&self) -> bool {
        self.lan.visible()
    }

    /// Offers waiting for an answer on this device.
    pub fn lan_offers(&self) -> Vec<LanOffer> {
        self.lan.offers()
    }

    /// Answers an offer: `Some(inbox)` accepts and pulls every file into
    /// `inbox` in the background (progress arrives as transfer events), `None`
    /// declines. Fails for offers that are unknown or already answered.
    pub fn lan_respond(
        self: &Arc<Self>,
        offer_id: &str,
        inbox: Option<PathBuf>,
    ) -> anyhow::Result<()> {
        let (_, pending) = self
            .lan
            .offers
            .remove(offer_id)
            .ok_or_else(|| anyhow::anyhow!("no pending offer {offer_id}"))?;
        let Some(inbox) = inbox else {
            let _ = pending.answer.send(Answer::Decline);
            return Ok(());
        };
        let (done_tx, done_rx) = oneshot::channel();
        if pending
            .answer
            .send(Answer::Accept { done: done_rx })
            .is_err()
        {
            anyhow::bail!("the sender went away");
        }
        let node = self.clone();
        tokio::spawn(async move {
            if let Err(err) = tokio::fs::create_dir_all(&inbox).await {
                tracing::warn!("cannot create the LAN inbox: {err}");
            }
            for (file, token) in pending.offer.files.iter().zip(pending.tokens) {
                let dest = free_path(&inbox, &file.name);
                if let Err(err) = node
                    .download_file(
                        file.item_id.clone(),
                        pending.offer.from_node_id.clone(),
                        pending.relay_url.clone(),
                        pending.addrs.clone(),
                        token,
                        dest,
                    )
                    .await
                {
                    tracing::warn!("LAN file transfer failed: {err}");
                }
            }
            let _ = done_tx.send(());
        });
        Ok(())
    }

    /// Offers `paths` to `peer` and waits for the answer. Accepted files stay
    /// available to that peer only, until it reports it is done or an hour
    /// passes.
    pub async fn lan_send(
        self: &Arc<Self>,
        peer: LanPeer,
        sender_name: String,
        paths: Vec<PathBuf>,
    ) -> anyhow::Result<LanSendOutcome> {
        anyhow::ensure!(
            (1..=MAX_FILES).contains(&paths.len()),
            "send 1 to {MAX_FILES} files at a time"
        );
        let remote: EndpointId = peer.node_id.parse()?;
        let mut files = Vec::with_capacity(paths.len());
        let expires = Utc::now() + chrono::Duration::from_std(ANSWER_WINDOW + TRANSFER_WINDOW)?;
        for path in &paths {
            let item_id = format!("lan-{}", Uuid::new_v4());
            let registered = self.register_file(item_id.clone(), path).await;
            let info = match registered {
                Ok(info) => info,
                Err(err) => {
                    self.forget(&files);
                    return Err(err);
                }
            };
            let token = Uuid::new_v4().to_string();
            self.authorize_token_for(
                item_id.clone(),
                token.clone(),
                expires,
                Some(peer.node_id.clone()),
            );
            let name = path
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            files.push(WireFile {
                item_id,
                name,
                size: info.size,
                blake3: info.blake3_hash,
                token,
            });
        }
        let item_ids: Vec<String> = files.iter().map(|f| f.item_id.clone()).collect();
        let result = self.offer(remote, &peer.addrs, sender_name, files).await;
        if !matches!(result, Ok(LanSendOutcome::Accepted)) {
            for id in &item_ids {
                self.unregister_file(id);
            }
        }
        result
    }

    fn forget(&self, files: &[WireFile]) {
        for file in files {
            self.unregister_file(&file.item_id);
        }
    }

    async fn offer(
        self: &Arc<Self>,
        remote: EndpointId,
        addrs: &[String],
        sender_name: String,
        files: Vec<WireFile>,
    ) -> anyhow::Result<LanSendOutcome> {
        let transport = addrs
            .iter()
            .filter_map(|a| a.parse().ok())
            .map(TransportAddr::Ip);
        let addr = EndpointAddr::from_parts(remote, transport.collect::<Vec<_>>());
        let conn = self.endpoint.connect(addr, LAN_ALPN).await?;
        let info = self.node_info();
        let frame = OfferFrame {
            v: PROTOCOL_VERSION,
            sender_name: truncated(&sender_name),
            relay_url: info.relay_url,
            addrs: info.direct_addrs,
            files,
        };
        let item_ids: Vec<String> = frame.files.iter().map(|f| f.item_id.clone()).collect();
        let reply = async {
            let (mut send, mut recv) = conn.open_bi().await?;
            write_frame(&mut send, &serde_json::to_vec(&frame)?).await?;
            let bytes = tokio::time::timeout(ANSWER_WINDOW + HEADER_TIMEOUT, read_frame(&mut recv))
                .await??;
            anyhow::Ok((serde_json::from_slice::<ReplyFrame>(&bytes)?, recv))
        }
        .await;
        let (reply, mut recv) = match reply {
            Ok(reply) => reply,
            Err(_) if is_declined(&conn) => return Ok(LanSendOutcome::Declined),
            Err(err) => return Err(err),
        };
        if reply != ReplyFrame::Accept {
            conn.close(0u32.into(), b"declined");
            return Ok(LanSendOutcome::Declined);
        }
        // Keep the files until the receiver says it is done or the window ends.
        let node = self.clone();
        tokio::spawn(async move {
            let _ = tokio::time::timeout(TRANSFER_WINDOW, read_frame(&mut recv)).await;
            for id in &item_ids {
                node.unregister_file(id);
            }
            conn.close(0u32.into(), b"done");
        });
        Ok(LanSendOutcome::Accepted)
    }
}

fn is_declined(conn: &Connection) -> bool {
    matches!(
        conn.close_reason(),
        Some(iroh::endpoint::ConnectionError::ApplicationClosed(reason))
            if reason.error_code == DECLINED_CODE.into()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timed_visibility_expires() {
        let state = LanState::default();
        assert!(!state.visible());
        state.set_visibility(LanVisibility::EveryoneFor { minutes: 0 });
        assert!(!state.visible());
        state.set_visibility(LanVisibility::EveryoneFor { minutes: 10 });
        assert!(state.visible());
        state.set_visibility(LanVisibility::Off);
        assert!(!state.visible());
    }

    #[test]
    fn publish_keeps_a_file_created_during_download() {
        let dir = tempfile::TempDir::new().unwrap();
        let dest = dir.path().join("a.txt");
        let part = dir.path().join("part");
        std::fs::write(&part, b"received").unwrap();
        std::fs::write(&dest, b"existing").unwrap();
        let saved = publish(&part, &dest).unwrap();
        assert_eq!(std::fs::read(dest).unwrap(), b"existing");
        assert_eq!(std::fs::read(saved).unwrap(), b"received");
    }

    #[test]
    fn taken_names_get_a_number() {
        let dir = tempfile::TempDir::new().unwrap();
        std::fs::write(dir.path().join("a.txt"), b"").unwrap();
        std::fs::write(dir.path().join("a (1).txt"), b"").unwrap();
        assert_eq!(free_path(dir.path(), "a.txt"), dir.path().join("a (2).txt"));
        assert_eq!(free_path(dir.path(), "b"), dir.path().join("b"));
    }
}
