use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock, Weak};
use std::time::{Duration, Instant};

use dashmap::{DashMap, DashSet};
use protocol::{DeviceInfo, DrawerItem, StorageBackendConfig, WsEvent};
use tokio::sync::{mpsc, Mutex, OwnedMutexGuard};

use crate::db::{hydrate_drawer_item, Database, StorageBackendRecord};
use crate::google_login::{GoogleLogin, GoogleLoginConfig};
use crate::mailer::{EmailSender, OutgoingEmail, SmtpEmailSender};
use crate::net_guard::PrivateNetworkGuard;
use crate::settings::{
    GoogleProviderSettings, RUNTIME_SETTINGS_KEY, RegistrationMode, RuntimeSettings, SmtpSettings,
};
use crate::storage::{build_provider, local::LocalProvider, StorageProvider};

#[derive(Clone)]
pub struct ConnectionHandle {
    pub user_id: String,
    pub device_id: String,
    pub tx: mpsc::Sender<WsEvent>,
}

/// The queue of one open WebSocket, plus a signal that ends its handler at
/// once. Removing a connection from [`AppState::connections`] alone would only
/// take effect after the queued events drained, which never happens when the
/// connection is dropped for being stuck.
#[derive(Clone)]
pub struct WsConnection {
    tx: mpsc::Sender<WsEvent>,
    closed: tokio_util::sync::CancellationToken,
}

impl WsConnection {
    pub fn new(tx: mpsc::Sender<WsEvent>) -> Self {
        Self {
            tx,
            closed: tokio_util::sync::CancellationToken::new(),
        }
    }

    /// Ends the connection's handler now, even with events still queued.
    pub fn close(&self) {
        self.closed.cancel();
    }

    pub fn closed_signal(&self) -> tokio_util::sync::CancellationToken {
        self.closed.clone()
    }
}

impl std::ops::Deref for WsConnection {
    type Target = mpsc::Sender<WsEvent>;

    fn deref(&self) -> &Self::Target {
        &self.tx
    }
}

impl From<mpsc::Sender<WsEvent>> for WsConnection {
    fn from(tx: mpsc::Sender<WsEvent>) -> Self {
        Self::new(tx)
    }
}

/// Events queued for one WebSocket before the client counts as stuck. A
/// client that stops reading is disconnected (it resyncs from a snapshot when
/// it reconnects) instead of making the server buffer without limit.
pub const WS_QUEUE_CAPACITY: usize = 4096;

#[derive(Debug, Clone)]
pub struct PendingGoogleOAuth {
    // Existing backend ID and credential snapshot for a conditional update.
    pub reconnect: Option<(String, String)>,
    pub confirmation: String,
    pub user_id: String,
    pub name: String,
    pub client_id: String,
    pub client_secret: String,
    pub folder_id: String,
    pub is_default: bool,
    pub redirect_uri: String,
    pub expires_at: Instant,
}

pub struct AppState {
    pub db: Database,
    pub http: reqwest::Client,
    pub jwt_secret: String,
    pub default_local_storage_dir: PathBuf,
    /// Active WebSocket connections keyed by `(user_id, device_id)`.
    pub connections: DashMap<(String, String), WsConnection>,
    /// Cancelled when the server shuts down, so open WebSockets close and the
    /// graceful shutdown doesn't wait on them.
    pub ws_shutdown: tokio_util::sync::CancellationToken,
    pub(crate) ready_files: DashMap<(String, String), std::collections::BTreeMap<String, String>>,
    pub(crate) browser_share_devices: DashSet<(String, String)>,
    pub(crate) background_push_devices: DashSet<(String, String)>,
    pub(crate) browser_shares: crate::routes::browser_share::Sessions,
    pub(crate) wopi_discovery: crate::routes::preview_external::Discovery,
    // Order connection replacement, removal and the corresponding presence events.
    pub(crate) presence_changes: Mutex<()>,
    item_mutations: DashMap<String, Weak<Mutex<()>>>,
    storage_locks: DashMap<(String, String), Weak<Mutex<()>>>,
    settings: RwLock<RuntimeSettings>,
    google_login: RwLock<Option<Arc<GoogleLogin>>>,
    email_sender: RwLock<Arc<dyn EmailSender>>,
    has_custom_email_sender: AtomicBool,
    pub admin_enabled: bool,
    /// Short-lived Google OAuth2 authorization flows keyed by `state` nonce.
    pub pending_google_oauth: Mutex<std::collections::HashMap<String, PendingGoogleOAuth>>,
    /// Failed logins per client IP and normalized username.
    pub failed_logins: AttemptLimiter,
    pub failed_account_logins: AttemptLimiter,
    pub(crate) password_login_slots: Arc<tokio::sync::Semaphore>,
    /// Public share lookups that found no matching code, per client IP.
    pub failed_share_lookups: AttemptLimiter,
    /// Failed passcode attempts per share code.
    pub failed_passcodes: AttemptLimiter,
    /// Abuse reports filed per client IP.
    pub share_reports: AttemptLimiter,
    /// Wrong pickup codes per client IP, and across all clients.
    pub pickup_misses: AttemptLimiter,
    pub pickup_misses_total: AttemptLimiter,
    /// Highest download count already announced per share, and when its
    /// owner was last pushed about it.
    pub share_counts_seen: DashMap<String, u64>,
    pub share_pushes: DashMap<String, Instant>,
    /// When each (user, device) last relayed its clipboard.
    pub clipboard_sent: DashMap<(String, String), Instant>,
    /// Pending QR-code sign-ins.
    pub pairing: crate::pairing::PairingStore,
    /// Pairing requests started per client IP.
    pub pair_starts: AttemptLimiter,
    /// Wrong 6-digit pairing codes per account and per IP.
    pub pair_codes: AttemptLimiter,
    /// Wrong team invite codes per account and per IP.
    pub team_joins: AttemptLimiter,
    /// Transfer report requests per user.
    pub telemetry_reports: AttemptLimiter,
    /// Transfer counters for `/metrics`.
    pub transfer_metrics: crate::telemetry::TransferMetrics,
    /// Bearer token for `/metrics` (`DROPDRAWER_METRICS_TOKEN`); unset hides it.
    metrics_token: std::sync::OnceLock<String>,
    /// Failed admin token attempts per client IP.
    pub failed_admin_logins: AttemptLimiter,
    /// Server-wide ceiling on failed admin token attempts (all IPs together).
    pub failed_admin_logins_global: AttemptLimiter,
    pub(crate) admin_challenges: AttemptLimiter,
    pub(crate) admin_passkeys: crate::admin::passkeys::Challenges,
    pub(crate) admin_google_starts: AttemptLimiter,
    /// Mirrors `storage_policy.block_private_endpoints` into the HTTP client.
    network_guard: PrivateNetworkGuard,
    /// Serializes read-modify-write updates of the runtime settings.
    pub(crate) settings_update: Mutex<()>,
    pub started_at: Instant,
    /// Email verification send attempts per email.
    pub email_send_limiter: AttemptLimiter,
    /// Email verification sends per client IP (any address).
    pub email_sends_by_ip: AttemptLimiter,
    /// Account registrations per client IP.
    pub registrations_by_ip: AttemptLimiter,
    /// Google sign-in flows started per client IP.
    pub google_starts_by_ip: AttemptLimiter,
    /// Browser LAN download offers per client IP.
    pub browser_share_offers_by_ip: AttemptLimiter,
    pub(crate) website_events_by_ip: AttemptLimiter,
    /// APNs / FCM delivery, when configured (see [`crate::push`]).
    push: std::sync::OnceLock<Arc<crate::push::PushService>>,
    p2p_relay_url: std::sync::OnceLock<String>,
}

/// Fixed-window counter of failed attempts per key (username, share code, ...).
/// Keys over the limit are refused before any password hash is computed, which
/// bounds both guessing and Argon2 CPU cost.
pub struct AttemptLimiter {
    attempts: DashMap<String, (u32, Instant)>,
    max_failures: u32,
    window: Duration,
    /// Last time expired keys were swept, so a flood of new keys costs one
    /// full scan per second instead of one per failure.
    last_sweep: std::sync::Mutex<Instant>,
}

/// Keys tracked before expired entries are swept.
const LIMITER_SWEEP_AT: usize = 10_000;
/// Hard ceiling on tracked keys; past it, low-count/oldest entries are evicted
/// down to `LIMITER_TARGET_KEYS` so memory stays bounded under any key flood.
const LIMITER_MAX_KEYS: usize = 100_000;
const LIMITER_TARGET_KEYS: usize = LIMITER_MAX_KEYS * 3 / 4;

impl AttemptLimiter {
    pub fn new(max_failures: u32, window: Duration) -> Self {
        Self {
            attempts: DashMap::new(),
            max_failures,
            window,
            last_sweep: std::sync::Mutex::new(Instant::now()),
        }
    }

    pub fn is_blocked(&self, key: &str) -> bool {
        self.attempts
            .get(key)
            .is_some_and(|e| e.1.elapsed() < self.window && e.0 >= self.max_failures)
    }

    /// Whether `key` failed at least once in the current window.
    pub fn has_failures(&self, key: &str) -> bool {
        self.attempts
            .get(key)
            .is_some_and(|e| e.1.elapsed() < self.window && e.0 > 0)
    }

    pub fn record_failure(&self, key: &str) {
        let len = self.attempts.len();
        if len >= LIMITER_MAX_KEYS && !self.attempts.contains_key(key) {
            self.sweep(true);
        } else if len > LIMITER_SWEEP_AT {
            self.sweep(false);
        }
        let mut entry = self
            .attempts
            .entry(key.to_string())
            .or_insert((0, Instant::now()));
        if entry.1.elapsed() >= self.window {
            *entry = (0, Instant::now());
        }
        entry.0 += 1;
    }

    fn sweep(&self, force: bool) {
        {
            let Ok(mut last) = self.last_sweep.lock() else {
                return;
            };
            if !force && last.elapsed() < Duration::from_secs(1) {
                return;
            }
            *last = Instant::now();
        }
        let window = self.window;
        self.attempts.retain(|_, e| e.1.elapsed() < window);
        if self.attempts.len() > LIMITER_MAX_KEYS {
            // Under a flood of distinct keys, first drop one-off failures so
            // accounts close to (or over) the limit stay tracked.
            self.attempts.retain(|_, e| e.0 > 1);
        }
        if self.attempts.len() > LIMITER_MAX_KEYS {
            // A flood hitting each distinct key >= 2 times still must not grow
            // unbounded: evict the lowest-count, oldest entries down to target.
            let mut entries: Vec<(String, u32, Instant)> = self
                .attempts
                .iter()
                .map(|e| (e.key().clone(), e.value().0, e.value().1))
                .collect();
            let to_drop = entries.len().saturating_sub(LIMITER_TARGET_KEYS);
            if to_drop > 0 {
                entries.select_nth_unstable_by(to_drop - 1, |a, b| a.1.cmp(&b.1).then(a.2.cmp(&b.2)));
                for (key, _, _) in entries.into_iter().take(to_drop) {
                    self.attempts.remove(&key);
                }
            }
        }
    }

    pub fn reset(&self, key: &str) {
        self.attempts.remove(key);
    }

    /// Clears every key ending in `suffix`, e.g. all `"{ip}|{username}"` login
    /// counters of one account after its password was changed.
    pub fn reset_suffix(&self, suffix: &str) {
        self.attempts.retain(|key, _| !key.ends_with(suffix));
    }
}

impl AppState {
    pub(crate) fn parse_p2p_relay_url(raw: &str) -> anyhow::Result<String> {
        let url = reqwest::Url::parse(raw)?;
        anyhow::ensure!(
            url.scheme() == "https"
                && url.has_host()
                && url.port() != Some(0)
                && url.username().is_empty()
                && url.password().is_none()
                && url.path() == "/"
                && url.query().is_none()
                && url.fragment().is_none(),
            "expected an HTTPS relay origin without credentials, path, query or fragment"
        );
        Ok(url.to_string())
    }

    pub fn set_p2p_relay_url(&self, raw: &str) -> anyhow::Result<()> {
        self.p2p_relay_url
            .set(Self::parse_p2p_relay_url(raw)?)
            .map_err(|_| anyhow::anyhow!("P2P relay already configured"))
    }

    pub(crate) fn p2p_relay_url(&self) -> Option<&str> {
        self.p2p_relay_url.get().map(String::as_str)
    }

    pub fn new(db: Database, jwt_secret: String, default_local_storage_dir: PathBuf) -> Arc<Self> {
        Self::with_google_login(db, jwt_secret, default_local_storage_dir, None, None)
    }

    pub fn with_google_login(
        db: Database,
        jwt_secret: String,
        default_local_storage_dir: PathBuf,
        google_config: Option<GoogleLoginConfig>,
        local_max_file_bytes: Option<u64>,
    ) -> Arc<Self> {
        let mut initial = RuntimeSettings {
            local_max_file_bytes,
            ..RuntimeSettings::default()
        };
        if let Some(cfg) = &google_config {
            initial.google = GoogleProviderSettings::from_google_config(cfg);
        }
        Self::with_full_config(db, jwt_secret, default_local_storage_dir, initial, false)
    }

    pub fn with_full_config(
        db: Database,
        jwt_secret: String,
        default_local_storage_dir: PathBuf,
        env_defaults: RuntimeSettings,
        admin_enabled: bool,
    ) -> Arc<Self> {
        // Persisted admin settings take precedence over env defaults once saved.
        let effective_settings = db
            .get_setting(RUNTIME_SETTINGS_KEY)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str::<RuntimeSettings>(&raw).ok())
            .unwrap_or(env_defaults);
        let google_login = effective_settings
            .google
            .to_google_config()
            .ok()
            .flatten()
            .map(|cfg| Arc::new(GoogleLogin::new(cfg)));
        let network_guard =
            PrivateNetworkGuard::new(effective_settings.storage_policy.block_private_endpoints);
        let http = network_guard.build_client();
        Arc::new(Self {
            network_guard,
            db,
            http,
            jwt_secret,
            default_local_storage_dir,
            connections: DashMap::new(),
            ws_shutdown: tokio_util::sync::CancellationToken::new(),
            ready_files: DashMap::new(),
            browser_share_devices: DashSet::new(),
            background_push_devices: DashSet::new(),
            browser_shares: Default::default(),
            wopi_discovery: Default::default(),
            presence_changes: Mutex::new(()),
            item_mutations: DashMap::new(),
            storage_locks: DashMap::new(),
            settings: RwLock::new(effective_settings),
            google_login: RwLock::new(google_login),
            email_sender: RwLock::new(Arc::new(SmtpEmailSender)),
            has_custom_email_sender: AtomicBool::new(false),
            admin_enabled,
            pending_google_oauth: Mutex::default(),
            password_login_slots: Arc::new(tokio::sync::Semaphore::new(4)),
            failed_account_logins: AttemptLimiter::new(40, Duration::from_secs(15 * 60)),
            failed_logins: AttemptLimiter::new(10, Duration::from_secs(15 * 60)),
            failed_share_lookups: AttemptLimiter::new(60, Duration::from_secs(60)),
            failed_passcodes: AttemptLimiter::new(10, Duration::from_secs(15 * 60)),
            share_reports: AttemptLimiter::new(5, Duration::from_secs(60 * 60)),
            telemetry_reports: AttemptLimiter::new(60, Duration::from_secs(60)),
            pairing: Default::default(),
            share_counts_seen: DashMap::new(),
            share_pushes: DashMap::new(),
            clipboard_sent: DashMap::new(),
            pickup_misses: AttemptLimiter::new(10, Duration::from_secs(10 * 60)),
            pickup_misses_total: AttemptLimiter::new(2000, Duration::from_secs(10 * 60)),
            pair_starts: AttemptLimiter::new(20, Duration::from_secs(10 * 60)),
            pair_codes: AttemptLimiter::new(10, Duration::from_secs(10 * 60)),
            team_joins: AttemptLimiter::new(10, Duration::from_secs(10 * 60)),
            transfer_metrics: Default::default(),
            metrics_token: std::sync::OnceLock::new(),
            failed_admin_logins: AttemptLimiter::new(8, Duration::from_secs(15 * 60)),
            failed_admin_logins_global: AttemptLimiter::new(60, Duration::from_secs(15 * 60)),
            admin_challenges: AttemptLimiter::new(30, Duration::from_secs(60)),
            admin_passkeys: Default::default(),
            admin_google_starts: AttemptLimiter::new(15, Duration::from_secs(60)),
            settings_update: Mutex::new(()),
            started_at: Instant::now(),
            email_send_limiter: AttemptLimiter::new(10, Duration::from_secs(15 * 60)),
            email_sends_by_ip: AttemptLimiter::new(20, Duration::from_secs(15 * 60)),
            registrations_by_ip: AttemptLimiter::new(10, Duration::from_secs(60 * 60)),
            google_starts_by_ip: AttemptLimiter::new(20, Duration::from_secs(60)),
            browser_share_offers_by_ip: AttemptLimiter::new(60, Duration::from_secs(60)),
            website_events_by_ip: AttemptLimiter::new(240, Duration::from_secs(60)),
            push: std::sync::OnceLock::new(),
            p2p_relay_url: std::sync::OnceLock::new(),
        })
    }

    /// Enables push notifications. Set once at startup (or in tests).
    pub fn set_push_service(&self, service: Arc<crate::push::PushService>) {
        let _ = self.push.set(service);
    }

    pub fn set_metrics_token(&self, token: String) {
        let _ = self.metrics_token.set(token);
    }

    pub fn metrics_token(&self) -> Option<&str> {
        self.metrics_token.get().map(String::as_str)
    }

    pub fn push(&self) -> Option<Arc<crate::push::PushService>> {
        self.push.get().cloned()
    }

    pub fn runtime_settings(&self) -> RuntimeSettings {
        self.settings
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }

    pub fn apply_and_persist_settings(&self, next: RuntimeSettings) -> anyhow::Result<()> {
        let google = next
            .google
            .to_google_config()?
            .map(|cfg| Arc::new(GoogleLogin::new(cfg)));
        let serialized = serde_json::to_string(&next)?;
        self.db.set_setting(RUNTIME_SETTINGS_KEY, &serialized)?;
        self.network_guard
            .set(next.storage_policy.block_private_endpoints);
        *self.settings.write().unwrap_or_else(|p| p.into_inner()) = next;
        *self.google_login.write().unwrap_or_else(|p| p.into_inner()) = google;
        Ok(())
    }

    pub(crate) fn google_login(&self) -> Option<Arc<GoogleLogin>> {
        self.google_login
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }

    pub fn local_max_file_bytes(&self) -> Option<u64> {
        self.runtime_settings().local_max_file_bytes
    }

    pub fn default_user_local_quota_bytes(&self) -> Option<u64> {
        self.runtime_settings().default_user_local_quota_bytes
    }

    pub fn set_email_sender(&self, sender: Arc<dyn EmailSender>) {
        *self.email_sender.write().unwrap_or_else(|p| p.into_inner()) = sender;
        self.has_custom_email_sender.store(true, Ordering::Relaxed);
    }

    pub fn has_custom_email_sender(&self) -> bool {
        self.has_custom_email_sender.load(Ordering::Relaxed)
    }

    pub async fn send_email(&self, email: &OutgoingEmail) -> anyhow::Result<()> {
        let smtp = self.runtime_settings().smtp;
        if !smtp.is_usable() && !self.has_custom_email_sender() {
            anyhow::bail!("{}", tf!("服务器未启用 SMTP 邮件服务", "Email (SMTP) is not enabled on this server"));
        }
        self.send_email_with_config(&smtp, email).await
    }

    pub async fn send_email_with_config(
        &self,
        smtp: &SmtpSettings,
        email: &OutgoingEmail,
    ) -> anyhow::Result<()> {
        let sender = self
            .email_sender
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone();
        sender.send(smtp, email).await
    }

    pub fn registration_open(&self) -> bool {
        self.runtime_settings().registration_mode == RegistrationMode::Open
    }

    pub fn set_registration_open(&self, open: bool) {
        let mut guard = self.settings.write().unwrap_or_else(|p| p.into_inner());
        guard.registration_mode = if open {
            RegistrationMode::Open
        } else {
            RegistrationMode::Closed
        };
    }

    pub fn disconnect_user(&self, user_id: &str) {
        self.disconnect_user_except(user_id, None);
    }

    /// Keeps WebSocket registration and credential revocation ordered.
    pub(crate) async fn revoke_user_sessions(
        &self,
        user_id: &str,
        keep_device_id: Option<&str>,
    ) -> anyhow::Result<()> {
        let _presence = self.presence_changes.lock().await;
        self.db.bump_token_version(user_id)?;
        self.disconnect_user_except(user_id, keep_device_id);
        Ok(())
    }

    fn disconnect_user_except(&self, user_id: &str, keep_device_id: Option<&str>) {
        // Signed-out devices must not keep receiving file names by push.
        if let Err(err) = self.db.delete_push_tokens_except(user_id, keep_device_id) {
            tracing::warn!("cannot remove push tokens of signed-out devices: {err}");
        }
        let keys: Vec<(String, String)> = self
            .connections
            .iter()
            .filter(|e| e.key().0 == user_id && Some(e.key().1.as_str()) != keep_device_id)
            .map(|e| e.key().clone())
            .collect();
        for key in keys {
            if let Some((_, connection)) = self.connections.remove(&key) {
                connection.close();
            }
            self.ready_files.remove(&key);
            self.browser_share_devices.remove(&key);
            self.background_push_devices.remove(&key);
        }
    }

    // Serialize storage changes for one item without holding a map guard across an await.
    pub(crate) async fn lock_drawer_item(&self, item_id: &str) -> OwnedMutexGuard<()> {
        if self.item_mutations.len() > 1024 {
            self.item_mutations
                .retain(|_, lock| lock.strong_count() != 0);
        }
        let lock = {
            let mut entry = self.item_mutations.entry(item_id.to_owned()).or_default();
            match entry.upgrade() {
                Some(lock) => lock,
                None => {
                    let lock = Arc::new(Mutex::new(()));
                    *entry = Arc::downgrade(&lock);
                    lock
                }
            }
        };
        lock.lock_owned().await
    }

    // Serialize dedup reuse & ref-counted deletion of one `(storage_backend_id, storage_path)` blob.
    // Lock ordering invariant: always acquire `lock_drawer_item` BEFORE `lock_storage_object`.
    pub(crate) async fn lock_storage_object(
        &self,
        backend_id: &str,
        storage_path: &str,
    ) -> OwnedMutexGuard<()> {
        if self.storage_locks.len() > 1024 {
            self.storage_locks
                .retain(|_, lock| lock.strong_count() != 0);
        }
        let lock = {
            let mut entry = self
                .storage_locks
                .entry((backend_id.to_owned(), storage_path.to_owned()))
                .or_default();
            match entry.upgrade() {
                Some(lock) => lock,
                None => {
                    let lock = Arc::new(Mutex::new(()));
                    *entry = Arc::downgrade(&lock);
                    lock
                }
            }
        };
        lock.lock_owned().await
    }

    pub(crate) async fn delete_unreferenced_object(
        &self,
        user: &str,
        backend: &str,
        key: &str,
    ) -> anyhow::Result<()> {
        let _lock = self.lock_storage_object(backend, key).await;
        if self.db.count_other_storage_refs(user, backend, key, "")? == 0 {
            let backend = self.resolve_backend(user, Some(backend))?;
            crate::policy::ensure_endpoints_allowed(&self.runtime_settings(), &backend.config)
                .await?;
            self.build_storage_provider(&backend)?.delete(key).await?;
        }
        Ok(())
    }

    pub(crate) async fn delete_drawer_item(
        &self,
        user_id: &str,
        item_id: &str,
    ) -> anyhow::Result<bool> {
        self.delete_drawer_item_with_storage_policy(user_id, item_id, false).await
    }

    async fn delete_drawer_item_with_storage_policy(
        &self,
        user_id: &str,
        item_id: &str,
        require_storage_delete: bool,
    ) -> anyhow::Result<bool> {
        let _item_lock = self.lock_drawer_item(item_id).await;
        let Some(item) = self.db.get_drawer_item(item_id, user_id)? else {
            return Ok(false);
        };
        if let Some(storage_path) = item.storage_path.as_deref() {
            let backend_id = item
                .storage_backend_id
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("missing storage backend for drawer file"))?;
            let _storage_lock = self.lock_storage_object(backend_id, storage_path).await;
            let other_refs = self.db.count_other_storage_refs(
                user_id,
                backend_id,
                storage_path,
                item_id,
            )?;
            if other_refs == 0 {
                let backend = self.resolve_backend(user_id, Some(backend_id))?;
                let settings = self.runtime_settings();
                if let Err(err) =
                    crate::policy::ensure_endpoints_allowed(&settings, &backend.config).await
                {
                    if require_storage_delete {
                        return Err(err);
                    }
                    // Explicit item removal and TTL cleanup may drop the record
                    // without contacting a blocked endpoint.
                    tracing::warn!(item_id, "skipping remote blob deletion: {err}");
                } else {
                    self.build_storage_provider(&backend)?
                        .delete(storage_path)
                        .await?;
                }
            }
            self.db.delete_drawer_item(item_id, user_id)?;
        } else {
            self.db.delete_drawer_item(item_id, user_id)?;
        }
        self.broadcast_user(
            user_id,
            WsEvent::ItemDeleted {
                item_id: item_id.to_owned(),
            },
        );
        Ok(true)
    }

    /// Deletes a team: its items first, through the normal path so their
    /// stored objects are removed, then the team with its members and log.
    pub(crate) async fn delete_team(&self, team_id: &str) -> anyhow::Result<()> {
        for item in self.db.list_all_team_items(team_id)? {
            self.delete_drawer_item_with_storage_policy(&item.user_id, &item.id, true)
                .await?;
        }
        self.db.delete_team(team_id)?;
        Ok(())
    }

    /// Clears the per-IP login counters of an account (keys are `"{ip}|{name}"`).
    pub(crate) fn reset_login_failures(&self, username: &str, email: Option<&str>) {
        self.failed_account_logins.reset(&username.trim().to_lowercase());
        for name in std::iter::once(username).chain(email) {
            self.failed_logins
                .reset_suffix(&format!("|{}", name.trim().to_lowercase()));
        }
    }

    /// Deletes every drawer item of a user, storage files included: the teams
    /// they own with all their items, and what they put in other teams. Returns
    /// how many could not be removed; those keep their records so cleanup can retry.
    pub(crate) async fn delete_all_drawer_items(&self, user_id: &str) -> anyhow::Result<usize> {
        let mut failed = 0;
        for team in self.db.list_teams_for_user(user_id)? {
            if team.role != crate::db::TeamRole::Owner {
                continue;
            }
            let members = self.db.team_member_ids(&team.id)?;
            match self.delete_team(&team.id).await {
                Ok(()) => members.iter().for_each(|m| self.broadcast_user(m, WsEvent::TeamsChanged)),
                Err(err) => {
                    tracing::warn!(team_id = %team.id, "could not delete team: {err:#}");
                    failed += 1;
                }
            }
        }
        for item in self.db.list_all_items_put_by(user_id)? {
            if let Err(err) = self
                .delete_drawer_item_with_storage_policy(user_id, &item.id, true)
                .await
            {
                tracing::warn!(item_id = %item.id, "could not delete drawer item: {err:#}");
                failed += 1;
            }
        }
        Ok(failed)
    }

    /// The only directory a user's server-local storage may live in.
    pub fn user_local_storage_dir(&self, user_id: &str) -> PathBuf {
        self.default_local_storage_dir.join(user_id)
    }

    pub fn is_device_online(&self, user_id: &str, device_id: &str) -> bool {
        self.connections
            .get(&(user_id.to_string(), device_id.to_string()))
            .is_some_and(|tx| !tx.is_closed())
    }

    pub(crate) fn fill_device_presence(&self, device: &mut DeviceInfo) {
        device.online = self.is_device_online(&device.user_id, &device.id);
        device.replica_items = self
            .ready_files
            .get(&(device.user_id.clone(), device.id.clone()))
            .map(|files| files.keys().cloned().collect())
            .unwrap_or_default();
    }

    pub fn list_devices_with_presence(&self, user_id: &str) -> anyhow::Result<Vec<DeviceInfo>> {
        let mut devices = self.db.list_devices(user_id)?;
        for d in &mut devices {
            self.fill_device_presence(d);
        }
        Ok(devices)
    }

    pub fn list_hydrated_items(&self, user_id: &str) -> anyhow::Result<Vec<DrawerItem>> {
        let devices = self.list_devices_with_presence(user_id)?;
        let backends = self.db.list_storage_backends(user_id)?;
        let rows = self.db.list_drawer_items(user_id)?;
        Ok(rows
            .iter()
            .map(|r| hydrate_drawer_item(r, &devices, &backends))
            .collect())
    }

    pub fn hydrate_single_item(
        &self,
        user_id: &str,
        item_id: &str,
    ) -> anyhow::Result<Option<DrawerItem>> {
        let Some(row) = self.db.get_drawer_item(item_id, user_id)? else {
            return Ok(None);
        };
        let devices = self.list_devices_with_presence(user_id)?;
        let backends = self.db.list_storage_backends(user_id)?;
        Ok(Some(hydrate_drawer_item(&row, &devices, &backends)))
    }

    pub fn broadcast_user(&self, user_id: &str, event: WsEvent) {
        self.deliver(|key| key.0 == user_id, &event);
    }

    /// Sends `event` to every connection of `user_id` except `device_id`.
    pub fn broadcast_user_except(&self, user_id: &str, device_id: &str, event: WsEvent) {
        self.deliver(|key| key.0 == user_id && key.1 != device_id, &event);
    }

    /// Sends an item event only to the devices the item is meant for.
    pub fn broadcast_item(&self, item: &protocol::DrawerItem, event: WsEvent) {
        self.deliver(|key| key.0 == item.user_id && item.is_for_device(&key.1), &event);
    }

    pub fn broadcast_all(&self, event: WsEvent) {
        self.deliver(|_| true, &event);
    }

    pub fn send_to_device(&self, user_id: &str, device_id: &str, event: WsEvent) -> bool {
        let key = (user_id.to_string(), device_id.to_string());
        self.deliver(|k| *k == key, &event) > 0
    }

    /// Queues `event` for every connection whose key matches; returns how many
    /// took it. Connections whose queue is full are dropped (see
    /// [`WS_QUEUE_CAPACITY`]), after the map is no longer being iterated.
    fn deliver(&self, matches: impl Fn(&(String, String)) -> bool, event: &WsEvent) -> usize {
        let mut delivered = 0;
        let mut stuck = Vec::new();
        for entry in self.connections.iter().filter(|e| matches(e.key())) {
            match entry.value().try_send(event.clone()) {
                Ok(()) => delivered += 1,
                Err(mpsc::error::TrySendError::Full(_)) => {
                    stuck.push((entry.key().clone(), entry.value().clone()));
                }
                Err(mpsc::error::TrySendError::Closed(_)) => {}
            }
        }
        for (key, tx) in stuck {
            tracing::warn!(user_id = %key.0, device_id = %key.1, "dropping a WebSocket that stopped reading");
            // Its queue is full, so the receiver would not see the sender go
            // away until thousands of events drained. Signal the handler to end
            // now; it clears the presence maps and broadcasts offline.
            if let Some((_, connection)) = self
                .connections
                .remove_if(&key, |_, current| current.same_channel(&tx))
            {
                connection.close();
            }
        }
        delivered
    }

    pub fn resolve_backend(
        &self,
        user_id: &str,
        backend_id: Option<&str>,
    ) -> anyhow::Result<StorageBackendRecord> {
        if let Some(id) = backend_id {
            if let Some(rec) = self.db.get_storage_backend(id, user_id)? {
                return Ok(rec);
            }
            anyhow::bail!("storage backend '{id}' not found");
        }
        if let Some(rec) = self.db.get_default_storage_backend(user_id)? {
            return Ok(rec);
        }
        // Auto-provision a default local storage backend for the user if none is configured yet.
        let user_dir = self.user_local_storage_dir(user_id);
        // The admin quota is applied when the provider is built, so it can change later.
        let cfg = StorageBackendConfig::Local {
            root_dir: user_dir.to_string_lossy().to_string(),
            max_bytes: None,
        };
        let id = uuid::Uuid::new_v4().to_string();
        self.db
            .create_storage_backend(&id, user_id, "Server Local Disk", &cfg, true)
    }

    pub fn build_storage_provider(
        &self,
        record: &StorageBackendRecord,
    ) -> anyhow::Result<Box<dyn StorageProvider>> {
        if let StorageBackendConfig::Local {
            root_dir,
            max_bytes,
        } = &record.config
        {
            // Users must never point server-local storage at arbitrary server paths.
            // Older clients could store `root_dir` as the shared storage root itself,
            // so accept that or anything inside the owner's own directory, and pin
            // every key to the owner's namespace either way.
            let root = normalize_path(Path::new(root_dir));
            let shared = normalize_path(&self.default_local_storage_dir);
            let own = normalize_path(&self.user_local_storage_dir(&record.user_id));
            if root != shared && !root.starts_with(&own) {
                anyhow::bail!("local storage directory is outside the server storage area");
            }
            let effective_quota =
                crate::policy::effective_local_quota(self, &record.user_id, *max_bytes);
            return Ok(Box::new(
                LocalProvider::new(root, effective_quota)?
                    .with_max_file_bytes(self.local_max_file_bytes())
                    .restrict_keys_to(record.user_id.clone()),
            ));
        }
        if let Some(cfg) = crate::storage::baidu::BaiduNetdiskConfig::from_backend(&record.config) {
            // Baidu refresh tokens are single-use: save every rotated pair.
            let db = self.db.clone();
            let (backend_id, user_id) = (record.id.clone(), record.user_id.clone());
            let client_secret = cfg.client_secret.trim().to_owned();
            let sink: crate::storage::baidu::BaiduTokenSink = Arc::new(move |previous, tokens| {
                let mut patch = serde_json::Map::new();
                patch.insert("access_token".into(), tokens.access_token.clone().into());
                patch.insert("refresh_token".into(), tokens.refresh_token.clone().into());
                patch.insert("access_token_expires_at".into(), tokens.expires_at.into());
                db.patch_storage_backend_config_if_current(
                    &backend_id,
                    &user_id,
                    &[
                        ("client_secret", client_secret.as_str()),
                        ("refresh_token", previous.refresh_token.as_str()),
                        ("access_token", previous.access_token.as_str()),
                    ],
                    &patch,
                )
            });
            return Ok(Box::new(
                crate::storage::baidu::BaiduNetdiskProvider::new(self.http.clone(), cfg)
                    .with_token_store(&record.id, sink)
                    .with_network_guard(self.network_guard.clone()),
            ));
        }
        build_provider(&record.config, self.http.clone(), &self.network_guard)
    }

    /// Build a provider for a request handler, refusing endpoints blocked by the storage policy.
    pub async fn storage_provider(
        &self,
        record: &StorageBackendRecord,
    ) -> anyhow::Result<Box<dyn StorageProvider>> {
        crate::policy::ensure_endpoints_allowed(&self.runtime_settings(), &record.config).await?;
        self.build_storage_provider(record)
    }
}



/// Absolute, lexically normalized form of `path` (`.`/`..` resolved without touching the filesystem).
fn normalize_path(path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("/"))
            .join(path)
    };
    let mut out = PathBuf::new();
    for comp in absolute.components() {
        match comp {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limiter_blocks_after_max_failures_until_reset() {
        let limiter = AttemptLimiter::new(3, Duration::from_secs(60));
        for _ in 0..3 {
            assert!(!limiter.is_blocked("k"));
            limiter.record_failure("k");
        }
        assert!(limiter.is_blocked("k"));
        assert!(!limiter.is_blocked("other"));
        limiter.reset("k");
        assert!(!limiter.is_blocked("k"));

        let short = AttemptLimiter::new(1, Duration::from_millis(1));
        short.record_failure("k");
        std::thread::sleep(Duration::from_millis(5));
        assert!(!short.is_blocked("k"));
    }

    #[test]
    fn suffix_reset_clears_every_address_of_an_account() {
        let limiter = AttemptLimiter::new(1, Duration::from_secs(60));
        for key in ["1.2.3.4|alice", "5.6.7.8|alice", "1.2.3.4|malice"] {
            limiter.record_failure(key);
        }
        limiter.reset_suffix("|alice");
        assert!(!limiter.is_blocked("1.2.3.4|alice"));
        assert!(!limiter.is_blocked("5.6.7.8|alice"));
        assert!(limiter.is_blocked("1.2.3.4|malice"));
    }

    #[test]
    fn limiter_stays_bounded_under_a_flood_of_keys() {
        let limiter = AttemptLimiter::new(3, Duration::from_secs(60));
        limiter.record_failure("target");
        limiter.record_failure("target");
        for i in 0..(LIMITER_MAX_KEYS + 10) {
            limiter.record_failure(&format!("junk-{i}"));
        }
        assert!(limiter.attempts.len() <= LIMITER_MAX_KEYS);
        assert!(limiter.has_failures("target"));
    }

    #[test]
    fn limiter_stays_bounded_when_flood_hits_each_key_twice() {
        let limiter = AttemptLimiter::new(3, Duration::from_secs(60));
        for _ in 0..3 {
            limiter.record_failure("blocked-target");
        }
        for i in 0..(LIMITER_MAX_KEYS + 500) {
            let key = format!("pair-{i}");
            limiter.record_failure(&key);
            limiter.record_failure(&key);
        }
        assert!(limiter.attempts.len() <= LIMITER_MAX_KEYS);
        assert!(limiter.is_blocked("blocked-target"));
    }

    #[test]
    fn normalize_resolves_dot_segments() {
        assert_eq!(
            normalize_path(Path::new("/data/blobs/../blobs/./u1")),
            PathBuf::from("/data/blobs/u1")
        );
        assert_eq!(normalize_path(Path::new("/data/../../etc")), PathBuf::from("/etc"));
    }
}
