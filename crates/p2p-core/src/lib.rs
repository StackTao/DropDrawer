mod browser_share;
mod lan;
#[cfg(not(target_os = "ios"))]
mod lan_discovery;
pub use lan::{LAN_ALPN, LanFileOffer, LanOffer, LanPeer, LanSendOutcome, LanVisibility, lan_safe_file_name};
pub mod e2ee;
pub mod ffi;
pub mod native_log;
mod transfers;
mod partial;
mod receive;
mod serve;
use partial::*;
use serve::*;

use transfers::{CANCEL_CODE, Cancelled, PROBE_CODE, Transfer, Transfers, while_connected};

mod preferred_relay;
mod relay_probe;

use std::ffi::OsString;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use dashmap::{DashMap, DashSet};
use futures_util::StreamExt;
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayUrl, SecretKey, TransportAddr,
    endpoint::{Connection, ConnectionError, RelayMode, StoppedError, VarInt},
};
use protocol::{P2pPathKind, P2pTransferProgress};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{Notify, Semaphore};
use uuid::Uuid;

pub const DROPDRAWER_ALPN: &[u8] = b"/dropdrawer/file/1";
const CHUNK_SIZE: usize = 256 * 1024; // 256 KiB QUIC streaming chunks
/// How long a source waits for the control server's token push to arrive when a
/// pull request races ahead of it.
const TOKEN_ARRIVAL_GRACE: Duration = Duration::from_secs(5);
/// Incoming connections handled at once (each is one pull or probe).
const MAX_INCOMING_CONNECTIONS: usize = 64;
/// Time a connecting peer has to open its stream and send the request header.
/// Must exceed `RELAY_PROBE_PATH_GRACE` (10s) plus network RTT so auxiliary
/// relay probes can close with `PROBE_CODE` without racing this timeout.
const REQUEST_HEADER_TIMEOUT: Duration = Duration::from_secs(15);
/// Give the preferred relay time to connect or recover after a network change.
const PREFERRED_RELAY_GRACE: Duration = Duration::from_secs(8);
/// Files hashed concurrently in the background (startup re-registers every seeded file).
const MAX_CONCURRENT_HASHES: usize = 2;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct P2pConfig {
    /// Directory where the persistent device Ed25519 key is stored.
    pub data_dir: String,
    /// Preferred relay URL; unconfigured nodes use Iroh public relays.
    #[serde(default)]
    pub custom_relay_url: Option<String>,
    /// If true, disable relay servers (useful for pure LAN / offline testing).
    #[serde(default)]
    pub disable_relay: bool,
    /// Apps pass their log folder; warnings and panics then go to `p2p.log` there.
    #[serde(default)]
    pub log_dir: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalNodeInfo {
    pub node_id: String,
    pub relay_url: Option<String>,
    pub direct_addrs: Vec<String>,
    #[serde(default)]
    pub ready_files: std::collections::BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisteredFileInfo {
    pub item_id: String,
    pub path: String,
    pub size: u64,
    pub blake3_hash: String,
}

/// `(size, blake3 hex)` of a shared file.
type FileDigest = (u64, String);

#[derive(Debug, PartialEq, Eq)]
struct FileStamp {
    size: u64,
    modified: std::time::SystemTime,
    #[cfg(unix)]
    identity: (u64, u64, i64, i64),
}

impl FileStamp {
    fn read(file: &std::fs::File) -> std::io::Result<Self> {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        let meta = file.metadata()?;
        Ok(Self {
            size: meta.len(),
            modified: meta.modified()?,
            #[cfg(unix)]
            identity: (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()),
        })
    }
}

#[derive(Debug)]
struct CachedDigest {
    stamp: FileStamp,
    digest: FileDigest,
}

impl CachedDigest {
    fn compute(file: &mut std::fs::File, stamp: FileStamp) -> anyhow::Result<Self> {
        let digest = hash_open_file(file)?;
        anyhow::ensure!(
            FileStamp::read(file)? == stamp,
            "file changed while hashing"
        );
        Ok(Self { stamp, digest })
    }
}

#[derive(Debug, Clone)]
struct SharedFileEntry {
    path: PathBuf,
    digest: Arc<tokio::sync::Mutex<Option<CachedDigest>>>,
}

#[derive(Debug, Clone)]
struct AuthorizedToken {
    item_id: String,
    expires_at: DateTime<Utc>,
    /// When known, only this peer may redeem the token.
    requester_node_id: Option<String>,
}

/// State shared between the node and its incoming-connection handlers.
struct SourceState {
    shared_files: DashMap<String, SharedFileEntry>,
    /// Map of `token -> AuthorizedToken`. Each token is redeemed at most once.
    authorized_tokens: DashMap<String, AuthorizedToken>,
    token_added: Notify,
    hash_permits: Semaphore,
    require_auth_token: bool,
}

impl SourceState {
    async fn open_hashed(
        &self,
        entry: &SharedFileEntry,
    ) -> anyhow::Result<(tokio::fs::File, FileDigest)> {
        let mut cached = entry.digest.lock().await;
        let file = tokio::fs::File::open(&entry.path).await?.into_std().await;
        let stamp = FileStamp::read(&file)?;
        // Without a file identity and change time, a same-size replacement can retain its mtime.
        if let Some(previous) = cached.as_ref().filter(|d| cfg!(unix) && d.stamp == stamp) {
            return Ok((tokio::fs::File::from_std(file), previous.digest.clone()));
        }
        let _permit = self.hash_permits.acquire().await?;
        let (file, digest) = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
            let mut file = file;
            let digest = CachedDigest::compute(&mut file, stamp)?;
            std::io::Seek::rewind(&mut file)?;
            Ok((file, digest))
        })
        .await??;
        let result = digest.digest.clone();
        *cached = Some(digest);
        Ok((tokio::fs::File::from_std(file), result))
    }

    /// Redeems `token` for `item_id`, waiting briefly in case the control server's
    /// authorization push has not reached this device yet.
    async fn redeem_token(&self, token: &str, item_id: &str, remote_node_id: &str) -> bool {
        let deadline = tokio::time::Instant::now() + TOKEN_ARRIVAL_GRACE;
        loop {
            let added = self.token_added.notified();
            tokio::pin!(added);
            added.as_mut().enable();
            let now = Utc::now();
            if self
                .authorized_tokens
                .remove_if(token, |_, t| {
                    t.item_id == item_id
                        && t.expires_at > now
                        && t.requester_node_id.as_deref().is_none_or(|r| r == remote_node_id)
                })
                .is_some()
            {
                return true;
            }
            if self.authorized_tokens.contains_key(token) {
                // Known but expired, for another item, or for another peer.
                return false;
            }
            if tokio::time::timeout_at(deadline, added).await.is_err() {
                return false;
            }
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct LegacyPrefix {
    size: u64,
    hash: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct PullRequestHeader {
    item_id: String,
    token: String,
    offset: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    legacy_prefix: Option<LegacyPrefix>,
    #[serde(default)]
    wants_receipt: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct PullResponseHeader {
    #[serde(default)]
    resumed_legacy: bool,
    #[serde(default)]
    supports_receipt: bool,
    ok: bool,
    error: Option<String>,
    size: u64,
    blake3_hash: String,
}

#[derive(Deserialize)]
struct DownloadFileReq {
    item_id: String,
    remote_node_id: String,
    #[serde(default)]
    remote_relay_url: Option<String>,
    #[serde(default)]
    remote_direct_addrs: Vec<String>,
    #[serde(default)]
    replica_hash: Option<String>,
    transfer_token: String,
    dest_path: PathBuf,
    #[serde(default)]
    skip_legacy_resume: bool,
}

pub struct P2pNode {
    endpoint: Endpoint,
    partial_paths: DashSet<PathBuf>,
    source: Arc<SourceState>,
    transfers: Arc<Transfers>,
    accept_task: tokio::task::JoinHandle<()>,
    relay_probe: relay_probe::RelayProbe,
    browser_share_permits: Arc<Semaphore>,
    browser_share_shutdown: tokio_util::sync::CancellationToken,
    lan: Arc<lan::LanState>,
}

impl P2pNode {
    pub async fn start(config: P2pConfig, require_auth_token: bool) -> anyhow::Result<Arc<Self>> {
        let data_dir = PathBuf::from(&config.data_dir);
        tokio::fs::create_dir_all(&data_dir).await?;
        let secret_key = load_or_create_secret_key(&data_dir.join("iroh_secret.key")).await?;

        let preferred_relay = if config.disable_relay {
            None
        } else {
            config
                .custom_relay_url
                .as_deref()
                .map(str::trim)
                .filter(|url| !url.is_empty())
                .and_then(|url| match url.parse::<RelayUrl>() {
                    Ok(relay) => Some(relay),
                    Err(_) => {
                        tracing::warn!("invalid preferred P2P relay; using public relays");
                        None
                    }
                })
        };
        let relay_mode = match &preferred_relay {
            Some(url) => RelayMode::Custom(url.clone().into()),
            None => RelayMode::Default,
        };

        let endpoint = if config.disable_relay {
            Endpoint::builder(iroh::endpoint::presets::Minimal)
                .secret_key(secret_key)
                .alpns(vec![DROPDRAWER_ALPN.to_vec(), LAN_ALPN.to_vec()])
                .relay_mode(RelayMode::Disabled)
                .bind()
                .await?
        } else {
            Endpoint::builder(iroh::endpoint::presets::N0)
                .secret_key(secret_key)
                .alpns(vec![DROPDRAWER_ALPN.to_vec(), LAN_ALPN.to_vec()])
                .relay_mode(relay_mode)
                // Retire a silent direct path promptly when there is a backup.
                // Iroh gives relay paths their own longer idle timeout.
                .transport_config(
                    iroh::endpoint::QuicTransportConfig::builder()
                        .default_path_keep_alive_interval(Duration::from_secs(2))
                        .default_path_max_idle_timeout(Duration::from_secs(5))
                        .build(),
                )
                .bind()
                .await?
        };

        let transfers = Arc::new(Transfers::default());
        if let Some(url) = preferred_relay {
            let activity = transfers.clone();
            let ep = endpoint.clone();
            tokio::spawn(async move {
                ep.closed()
                    .run_until(preferred_relay::monitor(
                        &ep,
                        &url,
                        RelayMode::Default.relay_map(),
                        &activity.relay_activity,
                        PREFERRED_RELAY_GRACE,
                        Duration::from_secs(30),
                    ))
                    .await;
            });
        }

        let source = Arc::new(SourceState {
            shared_files: DashMap::new(),
            authorized_tokens: DashMap::new(),
            token_added: Notify::new(),
            hash_permits: Semaphore::new(MAX_CONCURRENT_HASHES),
            require_auth_token,
        });
        let incoming_transfers = transfers.clone();

        let lan = Arc::new(lan::LanState::default());
        let lan_clone = lan.clone();
        let ep_clone = endpoint.clone();
        let source_clone = source.clone();
        let relay_probe = relay_probe::RelayProbe::new(endpoint.clone());
        let accept_task = tokio::spawn(async move {
            // Anyone who knows the endpoint id can connect before a token is
            // checked, so concurrent incoming connections are capped.
            let slots = Arc::new(tokio::sync::Semaphore::new(MAX_INCOMING_CONNECTIONS));
            while let Some(incoming) = ep_clone.accept().await {
                let Ok(slot) = slots.clone().try_acquire_owned() else {
                    tracing::warn!("refusing P2P connection: too many open connections");
                    incoming.refuse();
                    continue;
                };
                let source = source_clone.clone();
                let transfers = incoming_transfers.clone();
                let lan = lan_clone.clone();
                tokio::spawn(async move {
                    let _slot = slot;
                    let _active = transfers.relay_activity.read().await;
                    match incoming.await {
                        Ok(conn) if conn.alpn() == LAN_ALPN => {
                            if let Err(err) = lan::handle_offer(conn, lan).await {
                                tracing::warn!("LAN offer error: {err}");
                            }
                        }
                        Ok(conn) => {
                            if let Err(err) =
                                handle_incoming_connection(conn, source, transfers.clone()).await
                            {
                                tracing::warn!("incoming P2P connection error: {err}");
                            }
                        }
                        Err(err) => {
                            tracing::warn!("failed accepting P2P connection: {err}");
                        }
                    }
                });
            }
        });

        Ok(Arc::new(Self {
            endpoint,
            partial_paths: DashSet::new(),
            source,
            transfers,
            accept_task,
            relay_probe,
            browser_share_permits: Arc::new(Semaphore::new(3)),
            browser_share_shutdown: tokio_util::sync::CancellationToken::new(),
            lan,
        }))
    }

    /// Returns this node's EndpointId, active relay URL, and direct socket addresses.
    pub fn node_info(&self) -> LocalNodeInfo {
        let addr = self.endpoint.addr();
        let relay_url = addr.relay_urls().next().map(|u| u.to_string());
        let direct_addrs = addr.ip_addrs().map(|a| a.to_string()).collect();
        LocalNodeInfo {
            node_id: self.endpoint.id().to_string(),
            relay_url,
            direct_addrs,
            ready_files: self
                .source
                .shared_files
                .iter()
                .filter_map(|entry| {
                    let cached = entry.digest.try_lock().ok()?;
                    Some((entry.key().clone(), cached.as_ref()?.digest.1.clone()))
                })
                .collect(),
        }
    }

    /// Registers a local file by reference (zero disk duplication) and computes its BLAKE3 hash.
    pub async fn register_file(
        &self,
        item_id: String,
        path: impl AsRef<Path>,
    ) -> anyhow::Result<RegisteredFileInfo> {
        let mut info = self.register_file_deferred(item_id, path)?;
        let (size, blake3_hash) = self.ensure_hashed(&info.item_id).await?;
        info.size = size;
        info.blake3_hash = blake3_hash;
        Ok(info)
    }

    /// Registers a local file without reading it. The BLAKE3 hash is computed later by
    /// [`Self::ensure_hashed`] or by the first incoming pull; `blake3_hash` is empty here.
    pub fn register_file_deferred(
        &self,
        item_id: String,
        path: impl AsRef<Path>,
    ) -> anyhow::Result<RegisteredFileInfo> {
        let path = path.as_ref().to_path_buf();
        let meta = std::fs::metadata(&path)?;
        anyhow::ensure!(meta.is_file(), "not a regular file: {}", path.display());
        self.source.shared_files.insert(
            item_id.clone(),
            SharedFileEntry {
                path: path.clone(),
                digest: Arc::default(),
            },
        );
        Ok(RegisteredFileInfo {
            item_id,
            path: path.to_string_lossy().to_string(),
            size: meta.len(),
            blake3_hash: String::new(),
        })
    }

    /// Computes or refreshes and returns the registered file's size and BLAKE3 hash.
    pub async fn ensure_hashed(&self, item_id: &str) -> anyhow::Result<(u64, String)> {
        let entry = self
            .source
            .shared_files
            .get(item_id)
            .map(|e| e.clone())
            .ok_or_else(|| anyhow::anyhow!("file not registered: {item_id}"))?;
        Ok(self.source.open_hashed(&entry).await?.1)
    }

    pub fn unregister_file(&self, item_id: &str) {
        self.source.shared_files.remove(item_id);
    }

    /// Authorizes a single-use, short-lived pull token pushed by the control server.
    pub fn authorize_token(&self, item_id: String, token: String, expires_at: DateTime<Utc>) {
        self.authorize_token_for(item_id, token, expires_at, None);
    }

    /// Like [`Self::authorize_token`], optionally restricted to one requesting peer.
    pub fn authorize_token_for(
        &self,
        item_id: String,
        token: String,
        expires_at: DateTime<Utc>,
        requester_node_id: Option<String>,
    ) {
        let now = Utc::now();
        self.source
            .authorized_tokens
            .retain(|_, t| t.expires_at > now);
        self.source.authorized_tokens.insert(
            token,
            AuthorizedToken {
                item_id,
                expires_at,
                requester_node_id: requester_node_id.filter(|id| !id.is_empty()),
            },
        );
        self.source.token_added.notify_waiters();
    }

    pub fn drain_events(&self) -> Vec<P2pTransferProgress> {
        self.transfers.drain()
    }

    /// Pulls a file from a remote peer directly via QUIC (with automatic NAT hole-punching & relay fallback).
    /// Supports resuming from an existing `.part` file and verifies the final BLAKE3 hash.
    pub async fn download_file(
        self: &Arc<Self>,
        item_id: String,
        remote_node_id: String,
        remote_relay_url: Option<String>,
        remote_direct_addrs: Vec<String>,
        transfer_token: String,
        dest_path: PathBuf,
    ) -> anyhow::Result<P2pTransferProgress> {
        let transfer = self.transfers.begin(item_id.clone(), None);
        self.run_download(
            transfer,
            DownloadFileReq {
                item_id,
                remote_node_id,
                remote_relay_url,
                remote_direct_addrs,
                replica_hash: None,
                transfer_token,
                dest_path,
                skip_legacy_resume: false,
            },
        )
        .await
    }

    async fn run_download(
        &self,
        mut transfer: Transfer,
        req: DownloadFileReq,
    ) -> anyhow::Result<P2pTransferProgress> {
        let _active = self.transfers.relay_activity.read().await;
        let result = self.receive_file(&mut transfer, req).await;
        transfer.finish(&result);
        result.map(|()| transfer.progress.clone())
    }

    pub async fn shutdown(&self) {
        self.browser_share_shutdown.cancel();
        self.accept_task.abort();
        self.endpoint.close().await;
    }

    pub fn requires_auth_token(&self) -> bool {
        self.source.require_auth_token
    }
}

fn detect_path_kind(conn: &Connection) -> P2pPathKind {
    for p in conn.paths().iter() {
        if p.is_selected() {
            return match p.remote_addr() {
                TransportAddr::Ip(_) => P2pPathKind::Direct,
                TransportAddr::Relay(_) => P2pPathKind::Relay,
                _ => P2pPathKind::Unknown,
            };
        }
    }
    P2pPathKind::Unknown
}

async fn write_frame<W: AsyncWriteExt + Unpin>(w: &mut W, data: &[u8]) -> anyhow::Result<()> {
    let len = data.len() as u32;
    w.write_all(&len.to_be_bytes()).await?;
    w.write_all(data).await?;
    Ok(())
}

const MAX_FRAME_LEN: usize = 64 * 1024;

async fn read_frame<R: AsyncReadExt + Unpin>(r: &mut R) -> anyhow::Result<Vec<u8>> {
    let mut len_buf = [0u8; 4];
    r.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    // Headers are small JSON documents; this is read before the token is checked.
    if len > MAX_FRAME_LEN {
        anyhow::bail!("protocol frame too large: {len}");
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).await?;
    Ok(buf)
}

pub async fn compute_file_blake3(path: &Path) -> anyhow::Result<(u64, String)> {
    let path = path.to_path_buf();
    tokio::task::spawn_blocking(move || hash_open_file(&mut std::fs::File::open(path)?)).await?
}

fn hash_open_file(file: &mut std::fs::File) -> anyhow::Result<FileDigest> {
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; CHUNK_SIZE];
    let mut total = 0u64;
    loop {
        let n = std::io::Read::read(file, &mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((total, hasher.finalize().to_hex().to_string()))
}

async fn load_or_create_secret_key(path: &Path) -> anyhow::Result<SecretKey> {
    if path.exists() {
        let bytes = tokio::fs::read(path).await?;
        if bytes.len() == 32 {
            let arr: [u8; 32] = bytes.try_into().unwrap();
            return Ok(SecretKey::from_bytes(&arr));
        }
    }
    let mut raw = [0u8; 32];
    raw[..16].copy_from_slice(Uuid::new_v4().as_bytes());
    raw[16..].copy_from_slice(Uuid::new_v4().as_bytes());
    let key = SecretKey::from_bytes(&raw);
    let bytes = key.to_bytes();
    let path = path.to_path_buf();
    tokio::task::spawn_blocking(move || {
        use std::io::Write;
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        // The node identity key must not be readable by other local users.
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        options.open(&path)?.write_all(&bytes)
    })
    .await??;
    Ok(key)
}

#[cfg(test)]
mod tests;
