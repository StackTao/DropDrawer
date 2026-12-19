use std::path::Path;
use std::sync::{Arc, Mutex};

use chrono::{DateTime, Utc};
use protocol::{
    DeviceInfo, DevicePlatform, DrawerItem, DrawerItemKind, RegisterDeviceRequest,
    StorageBackendConfig,
    StorageBackendSummary, TransferMode, UserProfile,
};
use rusqlite::{params, Connection, OptionalExtension};

use crate::secret_box::{self, SecretBox};

mod admin;
mod admins;
pub(crate) mod admin_passkeys;
mod preview;
pub(crate) use preview::{network as client_network, PreviewKey};
mod push;
mod reports;
mod terms;
mod pickup;
mod transfer_stats;
mod system;
mod users;
mod devices;
mod backends;
mod items;
mod shares;
mod teams;
pub(crate) mod team_keys;
mod billing;
mod branding;
mod e2ee;
mod e2ee_rotate;

pub use backends::{owner_team, storage_namespace, team_owner};
pub use billing::{BillingOrder, PaymentOutcome, SubscriptionRow};
pub use branding::{BrandingSaved, BrandingUpdate, TeamBranding};
pub use e2ee::{DeviceKeySaved, E2eeAccount, E2eeDeviceKey, ShareItemKeys};
pub use e2ee_rotate::{Rotated, Rotation, WrappedItemKey};
pub use push::PushTokenRecord;
pub use teams::{JoinOutcome, RoleChange, TeamAuditRow, TeamMemberRow, TeamRole, TeamRow, MAX_TEAMS_PER_USER, MAX_TEAM_MEMBERS};
pub use reports::{BlockedContentRow, ReportFiled, ShareReportRow};
pub use transfer_stats::TransferSummaryRow;

pub use admins::{AdminAccount, AdminAccountSummary, AdminRole};

pub use admin::{
    AdminBackendKindCount, AdminDeviceRow, AdminItemRow, AdminOverviewStats, AdminShareRow,
    AdminUserSummary, AdminVersionCount, UserAuthState, UserPolicy,
};
pub use system::{AuditEntry, InviteCodeRecord};

/// Associated data that binds each sealed value to the row that holds it.
pub(crate) fn backend_context(id: &str) -> String {
    format!("storage_backends/{id}/config")
}
pub(crate) fn setting_context(key: &str) -> String {
    format!("system_settings/{key}")
}
pub(crate) fn totp_context(id: &str) -> String {
    format!("admin_accounts/{id}/totp_secret")
}

/// RFC 7396 JSON merge patch: `null` removes a key, objects merge recursively.
fn merge_patch(target: &mut serde_json::Value, patch: &serde_json::Value) {
    let serde_json::Value::Object(patch) = patch else {
        *target = patch.clone();
        return;
    };
    if !target.is_object() {
        *target = serde_json::Value::Object(serde_json::Map::new());
    }
    if let serde_json::Value::Object(target) = target {
        for (key, value) in patch {
            if value.is_null() {
                target.remove(key);
            } else {
                merge_patch(target.entry(key.clone()).or_insert(serde_json::Value::Null), value);
            }
        }
    }
}

/// The request owns this pin until it commits, fails, or is cancelled. Temporary
/// SQLite rows also disappear when the server process closes its connection.
pub(crate) struct ActiveStorageUpload {
    db: Database,
    item_id: String,
}

impl Drop for ActiveStorageUpload {
    fn drop(&mut self) {
        if let Err(err) = self.db.lock_conn().execute(
            "DELETE FROM active_storage_uploads WHERE item_id = ?1", [&self.item_id],
        ) {
            tracing::error!("could not release storage upload: {err}");
        }
    }
}

pub enum BackendDeletion {
    Deleted,
    Missing,
    InUse(u64),
}

#[derive(Clone)]
pub struct Database {
    conn: Arc<Mutex<Connection>>,
    /// Seals credentials before they reach SQLite (see [`crate::secret_box`]).
    secrets: Arc<SecretBox>,
}

#[derive(Debug, Clone)]
pub struct UserRecord {
    pub id: String,
    pub username: String,
    pub password_hash: String,
    pub email: Option<String>,
    pub email_verified: bool,
    pub disabled: bool,
    pub created_at: DateTime<Utc>,
    /// Bumped to revoke every JWT issued to this user (forced sign-out, password change).
    pub token_version: u64,
}

#[derive(Debug, Clone)]
pub struct StorageBackendRecord {
    pub id: String,
    /// The account that created it; for a team backend, the team's owner.
    pub user_id: String,
    /// Set for a team's backend.
    pub team_id: Option<String>,
    pub name: String,
    pub config: StorageBackendConfig,
    pub is_default: bool,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone)]
pub struct DrawerItemRow {
    pub id: String,
    pub user_id: String,
    pub owner_device_id: String,
    pub kind: DrawerItemKind,
    pub name: String,
    pub size: u64,
    pub mime_type: Option<String>,
    pub blake3_hash: Option<String>,
    pub text_content: Option<String>,
    pub thumbnail_base64: Option<String>,
    pub transfer_mode: TransferMode,
    pub storage_backend_id: Option<String>,
    pub storage_path: Option<String>,
    pub cloud_ready: bool,
    pub expires_at: Option<DateTime<Utc>>,
    pub created_at: DateTime<Utc>,
    /// Devices it was sent to; empty means every device of the account.
    pub target_device_ids: Vec<String>,
    /// The team whose drawer holds it; `None` is `user_id`'s personal drawer.
    /// `user_id` is then whoever put it there.
    pub team_id: Option<String>,
    /// JSON of [`protocol::ItemEncryption`]; `None` for plaintext items.
    pub encryption: Option<String>,
}

impl DrawerItemRow {
    /// See [`protocol::DrawerItem::is_for_device`].
    pub fn is_for_device(&self, device_id: &str) -> bool {
        self.target_device_ids.is_empty()
            || self.owner_device_id == device_id
            || self.target_device_ids.iter().any(|d| d == device_id)
    }

    /// Past its TTL. The cleanup task removes such items only periodically
    /// (and retries when storage deletion fails), so reads must not serve them.
    pub fn is_expired(&self, now: DateTime<Utc>) -> bool {
        self.expires_at.is_some_and(|expires| expires <= now)
    }

    /// The encryption record of an end-to-end encrypted item.
    pub fn encryption_record(&self) -> Option<protocol::ItemEncryption> {
        self.encryption.as_deref().and_then(|e| serde_json::from_str(e).ok())
    }

    /// The size people see: the plaintext size of an encrypted item, whose
    /// `size` is its ciphertext.
    pub fn display_size(&self) -> u64 {
        self.encryption_record().map_or(self.size, |e| e.plain_size)
    }
}

#[derive(Debug, Clone)]
pub struct ShareLinkRow {
    pub code: String,
    pub user_id: String,
    pub item_id: String,
    pub title: Option<String>,
    pub passcode_hash: Option<String>,
    pub max_downloads: Option<u64>,
    pub download_count: u64,
    pub expires_at: Option<DateTime<Utc>>,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoogleResolveError {
    RegistrationClosed,
    InviteRequired,
    InviteInvalid,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoogleSignupPolicy<'a> {
    Closed,
    Open,
    InviteOnly(Option<&'a str>),
}

impl Database {
    /// Opens the database with the key from the `secret_key` file next to it
    /// (generated on first use). In-memory databases get a throwaway key.
    pub fn open(path: impl AsRef<Path>) -> anyhow::Result<Self> {
        Self::open_with_secret_key(path, None)
    }

    /// Opens the database, sealing credentials with `key` when given (from
    /// `DROPDRAWER_SECRET_KEY`) and otherwise with the `secret_key` file next to it.
    pub fn open_with_secret_key(
        path: impl AsRef<Path>,
        key: Option<[u8; 32]>,
    ) -> anyhow::Result<Self> {
        let in_memory = {
            let raw = path.as_ref().to_string_lossy();
            raw == ":memory:" || raw.starts_with("file::memory:")
        };
        let key_path = path
            .as_ref()
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."))
            .join(secret_box::KEY_FILE_NAME);
        let conn = Self::open_connection(path.as_ref())?;
        let secrets = match key {
            Some(key) => SecretBox::from_key(&key),
            None if in_memory => SecretBox::ephemeral(),
            None => {
                let existing = secret_box::load_key_file(&key_path, false)?;
                let key = match existing {
                    Some(key) => key,
                    None => {
                        if Self::has_sealed_values(&conn)? {
                            anyhow::bail!(
                                "{} is missing, but this database contains encrypted credentials. \
                                 Restore the secret_key file that belongs to it, or set DROPDRAWER_SECRET_KEY.",
                                key_path.display()
                            );
                        }
                        secret_box::load_key_file(&key_path, true)?
                            .ok_or_else(|| anyhow::anyhow!("cannot create {}", key_path.display()))?
                    }
                };
                SecretBox::from_key(&key)
            }
        };
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
            secrets: Arc::new(secrets),
        };
        db.seal_plaintext_secrets()?;
        Ok(db)
    }

    fn open_connection(path: &Path) -> anyhow::Result<Connection> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(path)?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA busy_timeout = 5000;
             PRAGMA foreign_keys = ON;

             CREATE TABLE IF NOT EXISTS users (
                 id TEXT PRIMARY KEY,
                 username TEXT NOT NULL UNIQUE,
                 password_hash TEXT NOT NULL,
                 created_at TEXT NOT NULL
             );

             CREATE TABLE IF NOT EXISTS user_relay_preferences (
                 user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
                 relay_url TEXT NOT NULL
             );

             CREATE TABLE IF NOT EXISTS google_accounts (
                 subject TEXT PRIMARY KEY,
                 user_id TEXT NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE
             );

             CREATE TABLE IF NOT EXISTS devices (
                 id TEXT PRIMARY KEY,
                 user_id TEXT NOT NULL,
                 name TEXT NOT NULL,
                 platform TEXT NOT NULL,
                 iroh_node_id TEXT,
                 iroh_relay_url TEXT,
                 direct_addrs_json TEXT NOT NULL DEFAULT '[]',
                 last_seen_at TEXT NOT NULL,
                 FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
             );

             CREATE TABLE IF NOT EXISTS storage_backends (
                 id TEXT PRIMARY KEY,
                 user_id TEXT NOT NULL,
                 name TEXT NOT NULL,
                 config_json TEXT NOT NULL,
                 kind TEXT,
                 is_default INTEGER NOT NULL DEFAULT 0,
                 created_at TEXT NOT NULL,
                 FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
             );

             CREATE TABLE IF NOT EXISTS drawer_items (
                 id TEXT PRIMARY KEY,
                 user_id TEXT NOT NULL,
                 owner_device_id TEXT NOT NULL,
                 kind TEXT NOT NULL,
                 name TEXT NOT NULL,
                 size INTEGER NOT NULL,
                 mime_type TEXT,
                 blake3_hash TEXT,
                 text_content TEXT,
                 thumbnail_base64 TEXT,
                 transfer_mode TEXT NOT NULL,
                 storage_backend_id TEXT,
                 storage_path TEXT,
                 content_sha256 TEXT,
                 cloud_ready INTEGER NOT NULL DEFAULT 0,
                 expires_at TEXT,
                 created_at TEXT NOT NULL,
                 FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
             );

             CREATE TABLE IF NOT EXISTS storage_upload_plans (
                 item_id TEXT NOT NULL REFERENCES drawer_items(id) ON DELETE CASCADE,
                 backend_id TEXT NOT NULL REFERENCES storage_backends(id) ON DELETE CASCADE,
                 expires_at INTEGER NOT NULL,
                 remote_key TEXT,
                 PRIMARY KEY (item_id, backend_id)
             );
             CREATE TABLE IF NOT EXISTS direct_upload_objects (
                 backend_id TEXT NOT NULL REFERENCES storage_backends(id) ON DELETE CASCADE,
                 remote_key TEXT NOT NULL,
                 expires_at INTEGER NOT NULL,
                 PRIMARY KEY (backend_id, remote_key)
             );
             CREATE INDEX IF NOT EXISTS idx_direct_upload_expiry ON direct_upload_objects(expires_at);
             CREATE TEMP TABLE active_storage_uploads (
                 item_id TEXT PRIMARY KEY,
                 backend_id TEXT NOT NULL
             );

             CREATE INDEX IF NOT EXISTS idx_drawer_items_user_created
                 ON drawer_items(user_id, created_at DESC);
             CREATE INDEX IF NOT EXISTS idx_drawer_items_expires
                 ON drawer_items(expires_at);

             CREATE TABLE IF NOT EXISTS share_links (
                 code TEXT PRIMARY KEY,
                 user_id TEXT NOT NULL,
                 item_id TEXT NOT NULL,
                 title TEXT,
                 passcode_hash TEXT,
                 max_downloads INTEGER,
                 download_count INTEGER NOT NULL DEFAULT 0,
                 expires_at TEXT,
                 created_at TEXT NOT NULL,
                 FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE,
                 FOREIGN KEY(item_id) REFERENCES drawer_items(id) ON DELETE CASCADE
             );

             CREATE TABLE IF NOT EXISTS preview_grants (
                 digest TEXT PRIMARY KEY,
                 code TEXT NOT NULL REFERENCES share_links(code) ON DELETE CASCADE,
                 item_id TEXT NOT NULL REFERENCES drawer_items(id) ON DELETE CASCADE,
                 client TEXT NOT NULL,
                 expires INTEGER NOT NULL,
                 charged INTEGER NOT NULL DEFAULT 0
             );
             CREATE INDEX IF NOT EXISTS idx_preview_expiry ON preview_grants(expires);
             CREATE INDEX IF NOT EXISTS idx_preview_client ON preview_grants(client);

             CREATE INDEX IF NOT EXISTS idx_preview_code ON preview_grants(code);
             CREATE TABLE IF NOT EXISTS preview_file_ranges (
                 digest TEXT NOT NULL REFERENCES preview_grants(digest) ON DELETE CASCADE,
                 item_id TEXT NOT NULL REFERENCES drawer_items(id) ON DELETE CASCADE,
                 ranges INTEGER NOT NULL,
                 PRIMARY KEY(digest,item_id)
             );

             CREATE TABLE IF NOT EXISTS share_link_items (
                 share_code TEXT NOT NULL,
                 item_id TEXT NOT NULL,
                 position INTEGER NOT NULL DEFAULT 0,
                 PRIMARY KEY (share_code, item_id),
                 FOREIGN KEY(share_code) REFERENCES share_links(code) ON DELETE CASCADE,
                 FOREIGN KEY(item_id) REFERENCES drawer_items(id) ON DELETE CASCADE
             );

             CREATE INDEX IF NOT EXISTS idx_share_links_user
                 ON share_links(user_id, created_at DESC);
             CREATE INDEX IF NOT EXISTS idx_devices_user
                 ON devices(user_id);
             CREATE INDEX IF NOT EXISTS idx_storage_backends_user
                 ON storage_backends(user_id);

             CREATE TABLE IF NOT EXISTS system_settings (
                 key TEXT PRIMARY KEY,
                 value_json TEXT NOT NULL,
                 updated_at TEXT NOT NULL
             );

             CREATE TABLE IF NOT EXISTS invite_codes (
                 code TEXT PRIMARY KEY,
                 note TEXT,
                 max_uses INTEGER NOT NULL DEFAULT 1,
                 used_count INTEGER NOT NULL DEFAULT 0,
                 expires_at TEXT,
                 created_at TEXT NOT NULL
             );

             CREATE TABLE IF NOT EXISTS email_verifications (
                 id TEXT PRIMARY KEY,
                 email TEXT NOT NULL,
                 purpose TEXT NOT NULL,
                 code_hash TEXT NOT NULL,
                 attempts INTEGER NOT NULL DEFAULT 0,
                 expires_at TEXT NOT NULL,
                 consumed INTEGER NOT NULL DEFAULT 0,
                 created_at TEXT NOT NULL
             );

             CREATE INDEX IF NOT EXISTS idx_email_verifications_lookup
                 ON email_verifications(email, purpose, created_at DESC);
            ",
        )?;
        // Keep outstanding grants valid across upgrades.
        for (column, definition) in [("issued", "INTEGER NOT NULL DEFAULT 0"), ("ranges", "INTEGER"), ("page_scope", "INTEGER NOT NULL DEFAULT 0")] {
            if !conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preview_grants') WHERE name=?1)",
                [column], |r| r.get::<_, bool>(0),
            )? {
                conn.execute(&format!("ALTER TABLE preview_grants ADD COLUMN {column} {definition}"), [])?;
            }
        }
        // Idempotent migrations for databases created before newer columns were added.
        if !conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('storage_upload_plans') WHERE name = 'remote_key')",
            [], |r| r.get::<_, bool>(0),
        )? {
            conn.execute("ALTER TABLE storage_upload_plans ADD COLUMN remote_key TEXT", [])?;
        }
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_upload_plan_object ON storage_upload_plans(backend_id, remote_key)",
            [],
        )?;
        let _ = conn.execute("ALTER TABLE share_links ADD COLUMN title TEXT", []);
        let _ = conn.execute(
            "ALTER TABLE drawer_items ADD COLUMN content_sha256 TEXT",
            [],
        );
        let _ = conn.execute("ALTER TABLE drawer_items ADD COLUMN target_device_ids TEXT", []);
        let _ = conn.execute("ALTER TABLE users ADD COLUMN email TEXT", []);
        let _ = conn.execute(
            "ALTER TABLE users ADD COLUMN email_verified INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0",
            [],
        );
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_drawer_items_dedup
             ON drawer_items(user_id, storage_backend_id, content_sha256, size)",
            [],
        )?;
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_users_email_lower
             ON users(LOWER(email))",
            [],
        )?;
        system::migrate(&conn)?;
        admin::migrate(&conn)?;
        admins::migrate(&conn)?;
        push::migrate(&conn)?;
        reports::migrate(&conn)?;
        terms::migrate(&conn)?;
        transfer_stats::migrate(&conn)?;
        pickup::migrate(&conn)?;
        teams::migrate(&conn)?;
        billing::migrate(&conn)?;
        branding::migrate(&conn)?;
        e2ee::migrate(&conn)?;
        team_keys::migrate(&conn)?;
        // The backend kind gets its own column so statistics never need to read
        // the (encrypted) configuration. Backfill it while configs are still plaintext.
        let _ = conn.execute("ALTER TABLE storage_backends ADD COLUMN kind TEXT", []);
        conn.execute(
            "UPDATE storage_backends SET kind = json_extract(config_json, '$.kind')
             WHERE kind IS NULL AND json_valid(config_json)",
            [],
        )?;
        Ok(conn)
    }

    fn has_sealed_values(conn: &Connection) -> anyhow::Result<bool> {
        let pattern = "enc:v1:%";
        let found: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM storage_backends WHERE config_json LIKE ?1)
                 OR EXISTS(SELECT 1 FROM system_settings WHERE value_json LIKE ?1)
                 OR EXISTS(SELECT 1 FROM admin_accounts WHERE totp_secret LIKE ?1)",
            params![pattern],
            |row| row.get(0),
        )?;
        Ok(found)
    }

    /// Encrypts legacy plaintext and verifies existing sealed values at startup.
    fn seal_plaintext_secrets(&self) -> anyhow::Result<()> {
        let mut conn = self.lock_conn();
        let sealed = Self::rewrite_credentials(&mut conn, &self.secrets, true)?;
        if sealed > 0 {
            // Rebuild the file so the old plaintext does not linger in free pages or the WAL.
            conn.execute_batch("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);")?;
            tracing::info!(sealed, "encrypted stored credentials that were saved as plaintext");
        }
        Ok(())
    }

    /// Exports a consistent snapshot readable by versions before encryption.
    /// Plaintext exists only in the mode-0600 export; the live database stays
    /// encrypted. An existing destination is never replaced.
    pub fn export_legacy_database(&self, dest: &Path) -> anyhow::Result<()> {
        let parent = dest
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let temporary = tempfile::NamedTempFile::new_in(parent)?;
        self.backup_to(temporary.path())?;
        {
            let mut conn = Connection::open(temporary.path())?;
            conn.execute_batch("PRAGMA journal_mode = DELETE;")?;
            Self::rewrite_credentials(&mut conn, &self.secrets, false)?;
        }
        temporary.as_file().sync_all()?;
        temporary.persist_noclobber(dest)?;
        Ok(())
    }

    fn rewrite_credentials(
        conn: &mut Connection,
        secrets: &SecretBox,
        encrypt: bool,
    ) -> anyhow::Result<usize> {
        type CredentialColumn = (&'static str, &'static str, fn(&str) -> String);
        const COLUMNS: [CredentialColumn; 3] = [
            (
                "SELECT id, config_json FROM storage_backends",
                "UPDATE storage_backends SET config_json = ?1 WHERE id = ?2",
                backend_context,
            ),
            (
                "SELECT key, value_json FROM system_settings",
                "UPDATE system_settings SET value_json = ?1 WHERE key = ?2",
                setting_context,
            ),
            (
                "SELECT id, totp_secret FROM admin_accounts WHERE totp_secret IS NOT NULL",
                "UPDATE admin_accounts SET totp_secret = ?1 WHERE id = ?2",
                totp_context,
            ),
        ];
        let tx = conn.transaction()?;
        let mut changed = 0;
        for (read, write, context) in COLUMNS {
            let rows: Vec<(String, String)> = {
                let mut stmt = tx.prepare(read)?;
                let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
                rows.collect::<rusqlite::Result<_>>()?
            };
            for (id, stored) in rows {
                let context = context(&id);
                if SecretBox::is_sealed(&stored) {
                    let plaintext = secrets.open(&context, &stored)?;
                    if !encrypt {
                        changed += tx.execute(write, params![plaintext, id])?;
                    }
                } else if encrypt {
                    changed += tx.execute(write, params![secrets.seal(&context, &stored), id])?;
                }
            }
        }
        tx.commit()?;
        Ok(changed)
    }

    pub(crate) fn secrets(&self) -> &SecretBox {
        &self.secrets
    }

    fn lock_conn(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

}

impl StorageBackendRecord {
    /// `team:<id>` for a team backend, else the user ID (see `db::backends`).
    pub fn owner_key(&self) -> String {
        match &self.team_id {
            Some(team) => team_owner(team),
            None => self.user_id.clone(),
        }
    }

    pub fn to_summary(&self) -> StorageBackendSummary {
        let display_target = match &self.config {
            StorageBackendConfig::Local { root_dir, .. } => root_dir.clone(),
            StorageBackendConfig::GoogleDrive { folder_id, .. } => {
                format!("Google Drive (folder: {folder_id})")
            }
            StorageBackendConfig::Quark { root_folder_id, .. } => {
                tf!("夸克网盘 (fid: {root_folder_id})", "Quark Drive (fid: {root_folder_id})")
            }
            StorageBackendConfig::BaiduNetdisk { root_path, .. } => {
                tf!("百度网盘 ({root_path})", "Baidu Netdisk ({root_path})")
            }
            StorageBackendConfig::WebDav { base_url, .. } => base_url.clone(),
            StorageBackendConfig::S3 {
                endpoint,
                bucket,
                prefix,
                ..
            } => {
                // Match the authority used by the S3 provider. Show the bucket
                // and prefix separately so the display isn't mistaken for an endpoint.
                let endpoint = url::Url::parse(endpoint)
                    .ok()
                    .filter(|url| matches!(url.scheme(), "http" | "https"))
                    .map(|url| url.origin().ascii_serialization())
                    .unwrap_or_else(|| endpoint.trim_end_matches('/').to_string());
                let prefix = prefix.trim_matches('/');
                if prefix.is_empty() {
                    format!("{endpoint} · {bucket}")
                } else {
                    format!("{endpoint} · {bucket}/{prefix}")
                }
            }
        };
        StorageBackendSummary {
            id: self.id.clone(),
            name: self.name.clone(),
            kind: self.config.kind(),
            is_default: self.is_default,
            created_at: self.created_at,
            display_target,
        }
    }
}

pub fn hydrate_drawer_item(
    row: &DrawerItemRow,
    devices: &[DeviceInfo],
    backends: &[StorageBackendRecord],
) -> DrawerItem {
    let device = devices.iter().find(|d| d.id == row.owner_device_id);
    let backend = row
        .storage_backend_id
        .as_ref()
        .and_then(|bid| backends.iter().find(|b| &b.id == bid));

    DrawerItem {
        id: row.id.clone(),
        user_id: row.user_id.clone(),
        owner_device_id: row.owner_device_id.clone(),
        owner_device_name: device.map(|d| d.name.clone()),
        owner_online: device.map(|d| d.online).unwrap_or(false),
        owner_iroh_node_id: device.and_then(|d| d.iroh_node_id.clone()),
        owner_iroh_relay_url: device.and_then(|d| d.iroh_relay_url.clone()),
        owner_direct_addrs: device.map(|d| d.direct_addrs.clone()).unwrap_or_default(),
        kind: row.kind,
        name: row.name.clone(),
        size: row.size,
        mime_type: row.mime_type.clone(),
        blake3_hash: row.blake3_hash.clone(),
        text_content: row.text_content.clone(),
        thumbnail_base64: row.thumbnail_base64.clone(),
        transfer_mode: row.transfer_mode,
        storage_backend_id: row.storage_backend_id.clone(),
        storage_backend_name: backend.map(|b| b.name.clone()),
        cloud_ready: row.cloud_ready,
        expires_at: row.expires_at,
        created_at: row.created_at,
        target_device_ids: row.target_device_ids.clone(),
        team_id: row.team_id.clone(),
        added_by: None,
        encryption: row.encryption.as_deref().and_then(|e| serde_json::from_str(e).ok()),
    }
}

/// Parse a stored RFC 3339 timestamp, falling back to "now" for corrupt rows.
pub(crate) fn parse_ts(raw: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(raw)
        .map(|d| d.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now())
}

pub(crate) fn parse_opt_ts(raw: Option<String>) -> Option<DateTime<Utc>> {
    raw.and_then(|s| DateTime::parse_from_rfc3339(&s).ok().map(|d| d.with_timezone(&Utc)))
}
