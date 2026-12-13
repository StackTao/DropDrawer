use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Client operating system platform.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DevicePlatform {
    Macos,
    Windows,
    Linux,
    Android,
    Ios,
    Web,
}

/// How a drawer item's payload is currently stored / available.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransferMode {
    /// File remains on source device; pulled via end-to-end P2P (QUIC / relay fallback).
    P2pOnly,
    /// File is stored on a configured server/cloud storage backend (downloadable even if sender is offline).
    CloudCached,
    /// Available both via P2P when sender is online and via cloud backend when offline.
    Hybrid,
}

/// Kind of content held in a drawer slot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DrawerItemKind {
    File,
    Text,
}

/// Supported native server-side / cloud storage backend types (zero external sidecars required).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StorageBackendKind {
    /// Local disk on the DropDrawer server.
    Local,
    /// Native Google Drive API v3 (OAuth2 refresh token + Resumable Upload).
    GoogleDrive,
    /// Native Quark Cloud Drive (drive-pc.quark.cn Cookie + OSS direct upload).
    Quark,
    /// Native Baidu Netdisk OpenAPI xpan (OAuth2 + precreate/superfile2/create).
    BaiduNetdisk,
    /// Standard WebDAV server.
    WebDav,
    /// S3-compatible object storage (AWS S3, Cloudflare R2, Aliyun OSS, MinIO) with Presigned URLs.
    S3,
}

/// Transport path actually used during a P2P transfer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum P2pPathKind {
    Direct,
    Relay,
    Unknown,
}

// ============================================================================
// Auth & User Models
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisterRequest {
    pub username: String,
    pub password: String,
    #[serde(default)]
    pub email: Option<String>,
    #[serde(default)]
    pub email_code: Option<String>,
    #[serde(default)]
    pub invite_code: Option<String>,
    /// Version of the server's terms the user agreed to, when it has terms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepted_terms_version: Option<String>,
}

/// The server's terms of service. Absent when the server has none.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TermsInfo {
    pub version: String,
    /// Absolute URL, or a path on this server such as `/terms`.
    pub url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginRequest {
    pub username: String,
    pub password: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SendEmailCodeRequest {
    pub email: String,
    /// `"register"` or `"reset_password"`
    pub purpose: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResetPasswordRequest {
    pub email: String,
    pub code: String,
    pub new_password: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthProviderInfo {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthPublicConfig {
    /// `"open"` | `"invite_only"` | `"closed"`
    pub registration_mode: String,
    pub password_login_enabled: bool,
    pub email_verification_required: bool,
    pub email_password_reset_enabled: bool,
    #[serde(default)]
    pub providers: Vec<AuthProviderInfo>,
    /// Sign-up needs `RegisterRequest::accepted_terms_version` to match.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terms: Option<TermsInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserProfile {
    pub id: String,
    pub username: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthResponse {
    pub token: String,
    pub user: UserProfile,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AccountInfo {
    pub id: String,
    pub username: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(default)]
    pub email_verified: bool,
    #[serde(default)]
    pub has_password: bool,
    #[serde(default)]
    pub google_linked: bool,
    #[serde(default)]
    pub email_binding_available: bool,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangePasswordRequest {
    #[serde(default)]
    pub current_password: Option<String>,
    pub new_password: String,
    /// The device making the change. Its live connection is kept; every other
    /// device of the account is disconnected. Older clients omit it, and then
    /// all connections are closed.
    #[serde(default)]
    pub device_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BindEmailSendCodeRequest {
    pub email: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BindEmailConfirmRequest {
    pub email: String,
    pub code: String,
    /// Required when the account has a password: changing the recovery email
    /// must not be possible with a session alone.
    #[serde(default)]
    pub current_password: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeleteOwnAccountRequest {
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub confirm_username: Option<String>,
}

// ============================================================================
// Device Models
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisterDeviceRequest {
    pub device_id: Option<String>,
    pub name: String,
    pub platform: DevicePlatform,
    pub iroh_node_id: Option<String>,
    pub iroh_relay_url: Option<String>,
    #[serde(default)]
    pub direct_addrs: Vec<String>,
    /// Client app version (e.g. `"0.1.5"`); checked against the server's minimum version.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceInfo {
    pub id: String,
    pub user_id: String,
    pub name: String,
    pub platform: DevicePlatform,
    pub iroh_node_id: Option<String>,
    pub iroh_relay_url: Option<String>,
    #[serde(default)]
    pub direct_addrs: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replica_items: Vec<String>,
    pub online: bool,
    pub last_seen_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
}

// ============================================================================
// Storage Backend Configuration Models
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum StorageBackendConfig {
    Local {
        root_dir: String,
        #[serde(default)]
        max_bytes: Option<u64>,
    },
    GoogleDrive {
        client_id: String,
        client_secret: String,
        refresh_token: String,
        /// Optional Google Drive folder ID (defaults to "root").
        #[serde(default = "default_gdrive_folder")]
        folder_id: String,
        /// Optional override for API base URL (used in tests / custom proxies).
        #[serde(default)]
        api_base_url: Option<String>,
        /// Optional override for OAuth2 token URL (used in tests).
        #[serde(default)]
        token_url: Option<String>,
    },
    Quark {
        /// Cookie captured from pan.quark.cn.
        cookie: String,
        /// Target folder fid inside Quark Drive (defaults to "0" = root).
        #[serde(default = "default_quark_folder")]
        root_folder_id: String,
        #[serde(default)]
        api_base_url: Option<String>,
    },
    BaiduNetdisk {
        /// Either supply refresh_token + client_id + client_secret (auto-refreshes), or a direct access_token.
        #[serde(default)]
        client_id: String,
        #[serde(default)]
        client_secret: String,
        #[serde(default)]
        refresh_token: String,
        #[serde(default)]
        access_token: String,
        /// Unix time when `access_token` expires. Baidu refresh tokens work only
        /// once, so the server stores every rotated pair back into this config.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        access_token_expires_at: Option<i64>,
        /// Target path under Baidu app sandbox, e.g. "/apps/dropdrawer".
        #[serde(default = "default_baidu_root")]
        root_path: String,
        #[serde(default)]
        api_base_url: Option<String>,
    },
    WebDav {
        /// Base WebDAV URL, e.g. "https://dav.example.com/dav/dropdrawer".
        base_url: String,
        username: String,
        password: String,
    },
    S3 {
        /// S3 API endpoint, e.g. "https://s3.amazonaws.com" or "https://<account>.r2.cloudflarestorage.com".
        endpoint: String,
        region: String,
        bucket: String,
        access_key_id: String,
        secret_access_key: String,
        #[serde(default)]
        prefix: String,
        #[serde(default)]
        force_path_style: bool,
    },
}

fn default_gdrive_folder() -> String {
    "root".to_string()
}

fn default_quark_folder() -> String {
    "0".to_string()
}

fn default_baidu_root() -> String {
    "/apps/dropdrawer".to_string()
}

impl StorageBackendConfig {
    pub fn kind(&self) -> StorageBackendKind {
        match self {
            Self::Local { .. } => StorageBackendKind::Local,
            Self::GoogleDrive { .. } => StorageBackendKind::GoogleDrive,
            Self::Quark { .. } => StorageBackendKind::Quark,
            Self::BaiduNetdisk { .. } => StorageBackendKind::BaiduNetdisk,
            Self::WebDav { .. } => StorageBackendKind::WebDav,
            Self::S3 { .. } => StorageBackendKind::S3,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateStorageBackendRequest {
    pub name: String,
    pub config: StorageBackendConfig,
    #[serde(default)]
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StorageBackendSummary {
    pub id: String,
    pub name: String,
    pub kind: StorageBackendKind,
    pub is_default: bool,
    pub created_at: DateTime<Utc>,
    /// Non-secret summary fields for UI display (e.g. mount path / bucket / endpoint).
    pub display_target: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StorageHealthResponse {
    pub ok: bool,
    pub message: String,
}

// ============================================================================
// Drawer Item Models
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateDrawerItemRequest {
    pub device_id: String,
    pub kind: DrawerItemKind,
    pub name: String,
    pub size: u64,
    #[serde(default)]
    pub mime_type: Option<String>,
    #[serde(default)]
    pub blake3_hash: Option<String>,
    #[serde(default)]
    pub text_content: Option<String>,
    #[serde(default)]
    pub thumbnail_base64: Option<String>,
    pub transfer_mode: TransferMode,
    /// Optional explicit storage backend to use if uploading to cloud.
    #[serde(default)]
    pub storage_backend_id: Option<String>,
    /// Optional time-to-live in hours before automatic cleanup.
    #[serde(default)]
    pub ttl_hours: Option<u64>,
    /// Devices of the same account to deliver to; empty means every device.
    #[serde(default)]
    pub target_device_ids: Vec<String>,
    /// Present when the content is end-to-end encrypted (docs/E2EE.md). `size`
    /// is then the stored (encrypted) size.
    #[serde(default)]
    pub encryption: Option<ItemEncryption>,
}

/// How an item's content is encrypted (docs/E2EE.md §4.1). The server only
/// stores it; it never holds a key that opens `wrapped_key`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ItemEncryption {
    /// `dde1`.
    pub scheme: String,
    pub chunk_size: u32,
    /// Which account key wraps the content key.
    pub key_epoch: i64,
    /// base64 of the content key wrapped by the account key.
    pub wrapped_key: String,
    /// Random id the client picked; the wrapped key is bound to it.
    pub key_id: String,
    /// The size before encryption, for display.
    pub plain_size: u64,
    /// base64 `DDE1` of the file name under the content key. With it the
    /// item's `name` is [`SEALED_FILE_NAME`] and it has no MIME type.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sealed_name: Option<String>,
}

/// The stored name of a file whose real name is encrypted.
pub const SEALED_FILE_NAME: &str = "encrypted";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DrawerItem {
    pub id: String,
    pub user_id: String,
    pub owner_device_id: String,
    pub owner_device_name: Option<String>,
    pub owner_online: bool,
    pub owner_iroh_node_id: Option<String>,
    pub owner_iroh_relay_url: Option<String>,
    #[serde(default)]
    pub owner_direct_addrs: Vec<String>,
    pub kind: DrawerItemKind,
    pub name: String,
    pub size: u64,
    pub mime_type: Option<String>,
    pub blake3_hash: Option<String>,
    pub text_content: Option<String>,
    pub thumbnail_base64: Option<String>,
    pub transfer_mode: TransferMode,
    pub storage_backend_id: Option<String>,
    pub storage_backend_name: Option<String>,
    pub cloud_ready: bool,
    pub expires_at: Option<DateTime<Utc>>,
    pub created_at: DateTime<Utc>,
    /// Devices this item was sent to; empty means every device.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub target_device_ids: Vec<String>,
    /// The team drawer holding it; absent for the account's own drawer.
    /// `user_id` is then the member who put it there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub team_id: Option<String>,
    /// For team items, the username of the member who put it there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub added_by: Option<String>,
    /// End-to-end encrypted content; clients without the key can't open it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub encryption: Option<ItemEncryption>,
}

impl DrawerItem {
    /// Whether `device_id` should receive this item: every device when it has
    /// no targets, otherwise the sender and the chosen devices.
    pub fn is_for_device(&self, device_id: &str) -> bool {
        self.target_device_ids.is_empty()
            || self.owner_device_id == device_id
            || self.target_device_ids.iter().any(|d| d == device_id)
    }
}

/// Response returned when a client requests to upload a drawer item to cloud storage.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "strategy", rename_all = "snake_case")]
pub enum UploadPlan {
    /// Client should PUT directly to the returned presigned URL (S3/R2/OSS), then call /confirm.
    DirectPresignedPut {
        url: String,
        #[serde(default)]
        headers: Vec<(String, String)>,
        storage_backend_id: String,
        remote_key: String,
    },
    /// Client should stream bytes to the server proxy endpoint, which streams directly to Local/OpenList/WebDAV without disk buffering.
    ServerStreamPut {
        url: String,
        storage_backend_id: String,
    },
    /// Identical content already exists on the target storage backend for this user;
    /// the item was linked to the existing cloud object immediately with zero bytes uploaded.
    AlreadyCached {
        item: Box<DrawerItem>,
    },
}

/// Response returned when a client wants to download an item.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DownloadPlan {
    pub item_id: String,
    /// Present when source device is online and P2P transfer is available.
    pub p2p: Option<P2pSourceInfo>,
    /// Present when the item is cached on a storage backend.
    pub cloud: Option<CloudDownloadInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct P2pSourceInfo {
    pub device_id: String,
    pub iroh_node_id: String,
    pub iroh_relay_url: Option<String>,
    #[serde(default)]
    pub direct_addrs: Vec<String>,
    /// Short-lived token that receiver presents to sender over QUIC to authorize pulling this item.
    pub transfer_token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replica_hash: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CloudDownloadInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content_sha256: Option<String>,
    /// Either a direct CDN/presigned/OpenList 302 URL or server streaming download URL.
    pub url: String,
    pub is_direct_url: bool,
    pub backend_name: String,
}

// ============================================================================
// Public Share Link Models
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateShareRequest {
    /// Optional passcode required to access/download the shared item.
    #[serde(default)]
    pub passcode: Option<String>,
    /// Optional expiration in hours (None = never expires until item is deleted).
    #[serde(default)]
    pub expires_hours: Option<u64>,
    /// Optional max download count (e.g. Some(1) for burn-after-download).
    #[serde(default)]
    pub max_downloads: Option<u64>,
    /// Content keys wrapped for this link, when it shares encrypted items.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee: Option<ShareKeys>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateBatchShareRequest {
    pub item_ids: Vec<String>,
    /// Optional custom title for multi-item bundle shares.
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub passcode: Option<String>,
    #[serde(default)]
    pub expires_hours: Option<u64>,
    #[serde(default)]
    pub max_downloads: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee: Option<ShareKeys>,
}

fn default_share_item_count() -> u64 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShareLinkInfo {
    pub code: String,
    pub item_id: String,
    pub item_name: String,
    pub item_kind: DrawerItemKind,
    pub item_size: u64,
    #[serde(default = "default_share_item_count")]
    pub item_count: u64,
    pub has_passcode: bool,
    pub max_downloads: Option<u64>,
    pub download_count: u64,
    pub expires_at: Option<DateTime<Utc>>,
    pub created_at: DateTime<Utc>,
    /// Relative public URL path, e.g. "/s/a8k2m9xq".
    pub share_path: String,
    /// Whether the sharer chose the name. Otherwise it comes from the items,
    /// and a client may show encrypted file names in place of the
    /// placeholder the server has.
    #[serde(default)]
    pub titled: bool,
    /// For a link to encrypted items: the id its key is derived from, so a
    /// device with the account key can rebuild the full link (`#k=`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee_key_id: Option<String>,
    /// The account key epoch the link's key was derived from. After the
    /// account key is rotated, the link still works but no device can
    /// rebuild its `#k=` key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee_key_epoch: Option<i64>,
}

/// Content keys of a link's encrypted items, each wrapped by the link's
/// share key (docs/E2EE.md §4.4). The share key itself never reaches the
/// server.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ShareKeys {
    /// Client-chosen id the share key is derived from; bound into each
    /// wrapped key with the item id.
    pub key_id: String,
    /// Item id → wrapped content key (base64).
    pub items: std::collections::BTreeMap<String, String>,
}

// ============================================================================
// WebSocket Real-Time Events
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", content = "payload", rename_all = "snake_case")]
pub enum WsEvent {
    /// Initial snapshot sent immediately after WebSocket authentication.
    Snapshot {
        devices: Vec<DeviceInfo>,
        items: Vec<DrawerItem>,
    },
    DeviceUpdated(DeviceInfo),
    /// Server policy or announcement changed; clients should refetch `GET /api/client/config`.
    ConfigChanged,
    ItemAdded(DrawerItem),
    ItemUpdated(DrawerItem),
    ItemDeleted {
        item_id: String,
    },
    /// This account joined, left or was removed from a team, or a team it is
    /// in changed; clients refetch `GET /api/teams`.
    TeamsChanged,
    /// The account's end-to-end encryption keys changed (turned on, a device
    /// asks for or got the key); clients refetch `GET /api/e2ee/state`.
    E2eeChanged,
    /// Sent by server to source device to pre-authorize an incoming P2P pull token.
    AuthorizeP2pToken {
        item_id: String,
        token: String,
        requester_device_id: String,
        expires_at: DateTime<Utc>,
        /// iroh node id of the requesting device, when known; the source only
        /// accepts the token from this peer.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        requester_node_id: Option<String>,
    },
    BrowserShareOffer {
        session_id: String,
        item_id: String,
        size: u64,
        blake3_hash: Option<String>,
        sdp: String,
        start_token: String,
    },
    Pong,
    /// Someone downloaded from one of this account's shares. `name` is the
    /// share's title or first file name; never shared text.
    ShareDownloaded {
        code: String,
        #[serde(default)]
        name: Option<String>,
        download_count: u64,
        #[serde(default)]
        max_downloads: Option<u64>,
    },
    /// Another device of this account copied text and has clipboard sync on.
    /// Relayed live only; the server never stores it.
    ClipboardChanged {
        text: String,
        from_device_id: String,
        /// `text` is encrypted with the account key (salt ‖ `DDE1`, base64).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        sealed: bool,
    },
    /// Another device of this account finished sending an item over P2P and
    /// the recipient confirmed it was saved.
    ItemDelivered {
        item_id: String,
        from_device_id: String,
        #[serde(default)]
        to_device_id: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", content = "payload", rename_all = "snake_case")]
pub enum WsClientCommand {
    Ping,
    PushVisibility { foreground: bool },
    BrowserShareReady {},
    BrowserShareAnswer {
        session_id: String,
        sdp: Option<String>,
    },
    /// The source sent the whole file to the visitor of `session_id`, so the
    /// session's free HTTP fallback no longer applies.
    BrowserShareDelivered {
        session_id: String,
    },
    UpdateReadyFiles {
        files: std::collections::BTreeMap<String, String>,
    },
    UpdateNodeAddr {
        iroh_node_id: String,
        iroh_relay_url: Option<String>,
        direct_addrs: Vec<String>,
    },
    /// The user copied `text` on this device with clipboard sync on.
    // Older servers must ignore targeted clips instead of broadcasting them.
    ClipboardSetTargeted {
        text: String,
        #[serde(default)]
        sealed: bool,
        target_device_ids: Vec<String>,
    },
    ClipboardSet {
        text: String,
        #[serde(default)]
        sealed: bool,
    },
    /// This device finished sending `item_id` and the recipient (by its iroh
    /// node id, when known) confirmed it was saved.
    ItemDelivered {
        item_id: String,
        #[serde(default)]
        recipient_node_id: Option<String>,
    },
}

// ============================================================================
// P2P Progress & Transfer Events (shared with FFI / UI)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct P2pTransferProgress {
    /// Remote recipient for outgoing transfers; absent on downloads.
    #[serde(default)]
    pub sending_to: Option<String>,
    #[serde(default)]
    pub cancelled: bool,
    pub transfer_id: String,
    pub item_id: String,
    pub bytes_transferred: u64,
    /// Payload written on each sampled path, excluding any resumed prefix.
    #[serde(default)]
    pub direct_bytes: u64,
    #[serde(default)]
    pub relay_bytes: u64,
    pub total_bytes: u64,
    pub speed_bps: u64,
    pub path_kind: P2pPathKind,
    pub finished: bool,
    pub saved_path: Option<String>,
    pub error: Option<String>,
    /// Set on the single event that reports a browser share session (the
    /// server's `session_id`) sent every byte of its file. The client forwards
    /// it as [`WsClientCommand::BrowserShareDelivered`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub browser_session: Option<String>,
}

fn default_true() -> bool {
    true
}

/// Effective feature switches for the signed-in user (server switches combined
/// with the administrator's per-user restrictions). Unknown to older servers, so
/// every field defaults to the permissive value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientFeatures {
    #[serde(default)]
    pub browser_share_enabled: bool,
    #[serde(default = "default_true")]
    pub share_create_enabled: bool,
    #[serde(default = "default_true")]
    pub cloud_upload_enabled: bool,
    #[serde(default)]
    pub share_requires_passcode: bool,
    #[serde(default)]
    pub max_share_expires_hours: Option<u64>,
    #[serde(default)]
    pub max_share_downloads: Option<u64>,
    #[serde(default)]
    pub max_item_ttl_hours: Option<u64>,
    /// Storage backend kinds the administrator disabled (cannot be added or uploaded to).
    #[serde(default)]
    pub disabled_storage_kinds: Vec<StorageBackendKind>,
}

impl Default for ClientFeatures {
    fn default() -> Self {
        Self {
            browser_share_enabled: false,
            share_create_enabled: true,
            cloud_upload_enabled: true,
            share_requires_passcode: false,
            max_share_expires_hours: None,
            max_share_downloads: None,
            max_item_ttl_hours: None,
            disabled_storage_kinds: Vec::new(),
        }
    }
}

/// Server-wide announcement shown as a banner in the clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientAnnouncement {
    /// Changes whenever the announcement is edited, so a dismissed banner reappears.
    pub id: String,
    /// `"info"` | `"warning"` | `"critical"`
    pub level: String,
    pub title: String,
    pub message: String,
}

/// `GET /api/client/config` (authenticated).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClientConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sentry_dsn: Option<String>,
    pub server_version: String,
    #[serde(default)]
    pub features: ClientFeatures,
    #[serde(default)]
    pub announcement: Option<ClientAnnouncement>,
    #[serde(default)]
    pub min_client_version: Option<String>,
    /// Push notification services this server can deliver to. Absent on servers
    /// without push configured, or older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push: Option<PushClientConfig>,
    /// Account override. An empty string selects the deployment default.
    /// Missing on servers without account relay preferences.
    #[serde(default)]
    pub account_p2p_relay_url: Option<String>,
    /// Effective relay, also understood by clients predating account preferences.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p2p_relay_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terms: Option<TermsInfo>,
    /// The account has not agreed to the current `terms` yet; clients ask
    /// and send `POST /api/auth/me/terms`.
    #[serde(default)]
    pub terms_outdated: bool,
    /// The account's plan on a server that sells them; absent otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub billing: Option<ClientBilling>,
}

/// Plan summary for clients (`GET /api/billing` has the details).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ClientBilling {
    pub plan_id: Option<String>,
    pub plan_name: Option<String>,
    /// End of the paid period; absent on the free plan.
    #[serde(default)]
    pub until: Option<DateTime<Utc>>,
    /// Paid plans exist and a payment provider is set up.
    #[serde(default)]
    pub can_upgrade: bool,
}

/// Which push services the server is configured for.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct PushClientConfig {
    /// Apple Push Notification service (the native iOS app).
    #[serde(default)]
    pub apns: bool,
    /// Firebase Cloud Messaging options for the Android app. The app has no
    /// built-in Firebase project: it initializes Firebase with these values, so
    /// every deployment can use its own project.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fcm: Option<FcmClientOptions>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FcmClientOptions {
    pub project_id: String,
    pub application_id: String,
    pub api_key: String,
    pub sender_id: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PushProvider {
    Apns,
    Fcm,
}

/// `PUT /api/devices/{id}/push-token`
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisterPushTokenRequest {
    pub provider: PushProvider,
    pub token: String,
    /// APNs development environment from the signed app's provisioning.
    #[serde(default)]
    pub sandbox: bool,
}

/// One finished transfer, reported by a client so the operator can see how
/// often files go peer to peer, through a relay or through the cloud.
/// Carries no file names or addresses.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TransferReport {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size_bucket: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub direct_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_bytes: Option<u64>,
    /// `"send"` | `"receive"`
    pub direction: String,
    /// `"p2p_direct"` | `"p2p_relay"` | `"cloud"` | `"browser_lan"`
    pub path: String,
    /// `"ok"` | `"failed"` | `"cancelled"`
    pub outcome: String,
    pub bytes: u64,
    pub duration_ms: u64,
    /// Short snake_case failure code, never a message or a path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
}

/// Body of `POST /api/telemetry/transfers`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TransferReportBatch {
    #[serde(default)]
    pub reports: Vec<TransferReport>,
}
