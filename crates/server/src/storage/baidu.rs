use std::sync::{Arc, LazyLock};

use async_trait::async_trait;
use dashmap::DashMap;
use futures_util::TryStreamExt;
use md5::{Digest as Md5Digest, Md5};
use protocol::StorageBackendConfig;
use serde::Deserialize;
use tokio::sync::Mutex;

use super::{ByteStream, DownloadResolution, PutResult, StorageProvider};

const BAIDU_SLICE_SIZE: usize = 4 * 1024 * 1024; // 4 MiB standard xpan slice

#[derive(Debug, Clone)]
pub struct BaiduNetdiskConfig {
    pub client_id: String,
    pub client_secret: String,
    pub refresh_token: String,
    pub access_token: String,
    /// Unix time when `access_token` expires (`None`: unknown, refresh first).
    pub access_token_expires_at: Option<i64>,
    pub root_path: String,
    pub api_base_url: Option<String>,
}

impl BaiduNetdiskConfig {
    pub fn from_backend(config: &StorageBackendConfig) -> Option<Self> {
        let StorageBackendConfig::BaiduNetdisk {
            client_id,
            client_secret,
            refresh_token,
            access_token,
            access_token_expires_at,
            root_path,
            api_base_url,
        } = config
        else {
            return None;
        };
        Some(Self {
            client_id: client_id.clone(),
            client_secret: client_secret.clone(),
            refresh_token: refresh_token.clone(),
            access_token: access_token.clone(),
            access_token_expires_at: *access_token_expires_at,
            root_path: root_path.clone(),
            api_base_url: api_base_url.clone(),
        })
    }
}

/// A token pair issued by Baidu. Refresh tokens work only once: every refresh
/// returns a new one and invalidates the old, so the pair must be saved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BaiduTokens {
    pub access_token: String,
    pub refresh_token: String,
    /// Unix seconds.
    pub expires_at: i64,
}

/// Saves a rotated token pair back into the storage configuration.
pub type BaiduTokenSink =
    Arc<dyn Fn(&BaiduTokens, &BaiduTokens) -> anyhow::Result<bool> + Send + Sync>;

struct TokenSession {
    current: BaiduTokens,
    /// The refresh token `current` was obtained with: a provider built from a
    /// config snapshot taken just before the rotation was saved still matches.
    issued_from: BaiduTokens,
    client_secret: String,
    persisted: bool,
}

/// Providers are built per request, so the latest tokens are shared per
/// backend, and refreshes of one backend are serialized: two concurrent
/// requests must not both spend the same single-use refresh token.
static TOKEN_SESSIONS: LazyLock<DashMap<String, Arc<Mutex<Option<TokenSession>>>>> =
    LazyLock::new(DashMap::new);

/// Native Baidu Netdisk OpenAPI xpan storage provider (OAuth2 + precreate/superfile2/create).
/// Zero external sidecars required.
pub struct BaiduNetdiskProvider {
    http: reqwest::Client,
    cfg: BaiduNetdiskConfig,
    /// Storage backend ID; keys the shared token session.
    session_key: String,
    token_sink: Option<BaiduTokenSink>,
    guard: crate::net_guard::PrivateNetworkGuard,
}

#[derive(Debug, Deserialize)]
struct BaiduOAuthResp {
    access_token: String,
    #[serde(default)]
    refresh_token: Option<String>,
    #[serde(default = "default_baidu_exp")]
    expires_in: u64,
}

fn default_baidu_exp() -> u64 {
    2592000
}

#[derive(Debug, Deserialize)]
struct BaiduPrecreateResp {
    errno: i32,
    #[serde(default)]
    uploadid: String,
}

#[derive(Debug, Deserialize)]
struct BaiduCreateResp {
    errno: i32,
    #[serde(default)]
    fs_id: u64,
    #[serde(default)]
    path: String,
}

#[derive(Debug, Deserialize)]
struct BaiduFileMetasResp {
    errno: i32,
    #[serde(default)]
    list: Vec<BaiduFileMeta>,
}

#[derive(Debug, Deserialize)]
struct BaiduFileMeta {
    #[serde(default)]
    dlink: String,
    #[serde(default)]
    size: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct BaiduQuotaResp {
    errno: i32,
    #[serde(default)]
    total: u64,
    #[serde(default)]
    used: u64,
}

impl BaiduNetdiskProvider {
    async fn download_metadata(
        &self,
        stored_key: &str,
        token: &str,
    ) -> anyhow::Result<BaiduFileMeta> {
        let (fs_id, _) = Self::parse_stored_key(stored_key);
        let url = format!(
            "{}/rest/2.0/xpan/multimedia?method=filemetas&access_token={}&fsids=[{}]&dlink=1",
            self.pan_base(),
            urlencoding::encode(token),
            fs_id
        );

        let resp = self
            .http
            .get(&url)
            .send()
            .await
            .map_err(reqwest::Error::without_url)?;
        let metas: BaiduFileMetasResp = resp.json().await.map_err(reqwest::Error::without_url)?;
        if metas.errno != 0 {
            anyhow::bail!("Baidu filemetas failed (errno {})", metas.errno);
        }
        metas
            .list
            .into_iter()
            .next()
            .ok_or_else(|| anyhow::anyhow!("Baidu filemetas returned empty list"))
    }

    /// Whether Baidu no longer knows `stored_key`'s `fs_id`: `filemetas`
    /// succeeds with an empty list. Any other failure is not treated as missing.
    async fn is_missing(&self, stored_key: &str, token: &str) -> bool {
        let (fs_id, _) = Self::parse_stored_key(stored_key);
        if fs_id == 0 {
            return false;
        }
        let url = format!(
            "{}/rest/2.0/xpan/multimedia?method=filemetas&access_token={}&fsids=[{}]",
            self.pan_base(),
            urlencoding::encode(token),
            fs_id
        );
        let Ok(resp) = self.http.get(&url).send().await else {
            return false;
        };
        if !resp.status().is_success() { return false; }
        let Ok(metas) = resp.json::<serde_json::Value>().await else {
            return false;
        };
        metas["errno"].as_i64() == Some(0) && metas["list"].as_array().is_some_and(Vec::is_empty)
    }

    pub fn new(http: reqwest::Client, cfg: BaiduNetdiskConfig) -> Self {
        let session_key = format!("refresh:{}", cfg.refresh_token.trim());
        Self {
            http,
            cfg,
            session_key,
            token_sink: None,
            guard: Default::default(),
        }
    }

    /// Applies the storage policy's private-network block to URLs this
    /// provider receives from the remote API.
    pub fn with_network_guard(mut self, guard: crate::net_guard::PrivateNetworkGuard) -> Self {
        self.guard = guard;
        self
    }

    /// Shares tokens across requests for `backend_id` and saves rotated pairs with `sink`.
    pub fn with_token_store(mut self, backend_id: &str, sink: BaiduTokenSink) -> Self {
        self.session_key = format!("backend:{backend_id}");
        self.token_sink = Some(sink);
        self
    }

    fn oauth_url(&self) -> String {
        match self.cfg.api_base_url.as_deref() {
            Some(base) => format!("{}/oauth/2.0/token", base.trim_end_matches('/')),
            None => "https://openapi.baidu.com/oauth/2.0/token".to_string(),
        }
    }

    fn pan_base(&self) -> String {
        self.cfg
            .api_base_url
            .as_deref()
            .unwrap_or("https://pan.baidu.com")
            .trim_end_matches('/')
            .to_string()
    }

    fn pcs_base(&self) -> String {
        self.cfg
            .api_base_url
            .as_deref()
            .unwrap_or("https://d.pcs.baidu.com")
            .trim_end_matches('/')
            .to_string()
    }

    fn remote_path(&self, remote_key: &str) -> String {
        let name = remote_key
            .rsplit('/')
            .next()
            .filter(|s| !s.is_empty())
            .unwrap_or("file.bin");
        let root = self.cfg.root_path.trim().trim_end_matches('/');
        if root.is_empty() {
            format!("/apps/dropdrawer/{name}")
        } else if root.starts_with('/') {
            format!("{root}/{name}")
        } else {
            format!("/{root}/{name}")
        }
    }

    fn persist_rotation(&self, session: &mut TokenSession) -> anyhow::Result<bool> {
        if !session.persisted {
            if let Some(sink) = &self.token_sink
                && !sink(&session.issued_from, &session.current)?
            {
                return Ok(false);
            }
            session.persisted = true;
        }
        Ok(true)
    }

    async fn access_token(&self) -> anyhow::Result<String> {
        let configured_refresh = self.cfg.refresh_token.trim();
        if configured_refresh.is_empty() {
            if !self.cfg.access_token.trim().is_empty() {
                return Ok(self.cfg.access_token.trim().to_string());
            }
            anyhow::bail!("Baidu Netdisk requires access_token or refresh_token");
        }

        let slot = TOKEN_SESSIONS
            .entry(self.session_key.clone())
            .or_default()
            .clone();
        let mut session = slot.lock().await;
        let from_config = BaiduTokens {
            access_token: self.cfg.access_token.trim().to_string(),
            refresh_token: configured_refresh.to_string(),
            expires_at: self.cfg.access_token_expires_at.unwrap_or(0),
        };
        let client_secret = self.cfg.client_secret.trim();
        let same_pair = |tokens: &BaiduTokens| {
            tokens.refresh_token == from_config.refresh_token
                && tokens.access_token == from_config.access_token
        };
        // Both the current config and a snapshot taken during the last
        // rotation can join the shared session. An edit starts a new one.
        if session.as_ref().is_some_and(|s| {
            s.client_secret != client_secret
                || (!same_pair(&s.current) && !same_pair(&s.issued_from))
        }) {
            *session = None;
        }
        if let Some(existing) = session.as_mut()
            && !self.persist_rotation(existing)?
        {
            *session = None;
            anyhow::bail!("Baidu Netdisk credentials changed during token refresh");
        }
        let current = session.as_ref().map(|s| s.current.clone()).unwrap_or(from_config);
        let now = chrono::Utc::now().timestamp();
        if !current.access_token.is_empty() && current.expires_at > now + 300 {
            let token = current.access_token.clone();
            if session.is_none() {
                *session = Some(TokenSession {
                    issued_from: current.clone(),
                    current,
                    client_secret: client_secret.to_owned(),
                    persisted: true,
                });
            }
            return Ok(token);
        }

        let resp = self
            .http
            .post(self.oauth_url())
            .form(&[
                ("grant_type", "refresh_token"),
                ("refresh_token", current.refresh_token.as_str()),
                ("client_id", self.cfg.client_id.trim()),
                ("client_secret", self.cfg.client_secret.trim()),
            ])
            .send()
            .await.map_err(reqwest::Error::without_url)?;

        if !resp.status().is_success() {
            let st = resp.status();
            anyhow::bail!("Baidu OAuth2 token refresh failed ({st})");
        }
        let parsed: BaiduOAuthResp = resp.json().await.map_err(reqwest::Error::without_url)?;
        let rotated = BaiduTokens {
            access_token: parsed.access_token,
            refresh_token: parsed
                .refresh_token
                .filter(|t| !t.trim().is_empty())
                .unwrap_or_else(|| current.refresh_token.clone()),
            expires_at: now + parsed.expires_in as i64,
        };
        let token = rotated.access_token.clone();
        let rotation = session.insert(TokenSession {
            issued_from: current,
            current: rotated,
            client_secret: client_secret.to_owned(),
            persisted: false,
        });
        // Keep the single-use pair in memory if saving fails transiently.
        if !self.persist_rotation(rotation)? {
            *session = None;
            anyhow::bail!("Baidu Netdisk credentials changed during token refresh");
        }
        Ok(token)
    }

    /// Parses stored key format `"<fs_id>|<path>"`.
    fn parse_stored_key(stored_key: &str) -> (u64, String) {
        if let Some((id_str, path)) = stored_key.split_once('|') {
            let fs_id = id_str.parse::<u64>().unwrap_or(0);
            (fs_id, path.to_string())
        } else {
            (stored_key.parse::<u64>().unwrap_or(0), stored_key.to_string())
        }
    }
}

/// `filemanager` reports a missing path as errno `-9`, or as batch errno `12`
/// whose per-file entries all carry `-9`.
fn delete_reports_missing(body: &serde_json::Value) -> bool {
    const NOT_FOUND: i64 = -9;
    match body["errno"].as_i64() {
        Some(NOT_FOUND) => true,
        Some(12) => body["info"].as_array().is_some_and(|info| {
            !info.is_empty() && info.iter().all(|entry| entry["errno"].as_i64() == Some(NOT_FOUND))
        }),
        _ => false,
    }
}

#[async_trait]
impl StorageProvider for BaiduNetdiskProvider {
    async fn put_stream(
        &self,
        remote_key: &str,
        content_length: Option<u64>,
        stream: ByteStream,
    ) -> anyhow::Result<PutResult> {
        let token = self.access_token().await?;
        let target_path = self.remote_path(remote_key);

        // Buffer to temp file to compute 4MB block MD5 list required by xpan precreate/create.
        // The spool file is removed on every exit path.
        let spool = super::SpoolFile::new("dropdrawer_baidu");
        let total_bytes = spool.fill(stream, content_length, |_| {}).await?;
        let (fs_id, final_path) = self
            .upload_slices(&token, &target_path, spool.path(), total_bytes)
            .await?;

        Ok(PutResult {
            bytes_written: total_bytes,
            stored_key: format!("{fs_id}|{final_path}"),
        })
    }

    async fn object_exists(&self, stored_key: &str) -> anyhow::Result<bool> {
        let token = self.access_token().await?;
        Ok(self
            .download_metadata(stored_key, &token)
            .await
            .is_ok_and(|info| !info.dlink.is_empty() && self.guard.check_url(&info.dlink).is_ok()))
    }

    async fn resolve_download(&self, stored_key: &str) -> anyhow::Result<DownloadResolution> {
        let token = self.access_token().await?;
        let item = self.download_metadata(stored_key, &token).await?;

        let dlink_url = if item.dlink.contains('?') {
            format!("{}&access_token={}", item.dlink, urlencoding::encode(&token))
        } else {
            format!("{}?access_token={}", item.dlink, urlencoding::encode(&token))
        };

        self.guard.check_url(&item.dlink)?;
        let file_resp = self
            .http
            .get(&dlink_url)
            .header("User-Agent", "pan.baidu.com")
            .send()
            .await.map_err(reqwest::Error::without_url)?
            .error_for_status().map_err(reqwest::Error::without_url)?;
        let content_length = file_resp.content_length().or(item.size);
        let content_type = file_resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        let stream = file_resp.bytes_stream().map_err(reqwest::Error::without_url).map_err(anyhow::Error::from);

        Ok(DownloadResolution::Stream {
            stream: Box::pin(stream),
            content_length,
            content_type,
        })
    }

    async fn delete(&self, stored_key: &str) -> anyhow::Result<()> {
        let token = self.access_token().await?;
        let (_, path) = Self::parse_stored_key(stored_key);
        let url = format!(
            "{}/rest/2.0/xpan/file?method=filemanager&access_token={}&opera=delete",
            self.pan_base(),
            urlencoding::encode(&token)
        );
        let filelist = serde_json::to_string(&vec![path])?;
        let resp = self
            .http
            .post(&url)
            .form(&[("async", "0"), ("filelist", filelist.as_str())])
            .send()
            .await.map_err(reqwest::Error::without_url)?;
        let http_ok = resp.status().is_success();
        let body: serde_json::Value = resp.json().await.map_err(reqwest::Error::without_url)?;
        let errno = body["errno"].as_i64().unwrap_or(-1);
        // A file already removed in Baidu Netdisk counts as deleted, as on the
        // other backends; otherwise its drawer item could never be removed.
        if !(http_ok && (errno == 0 || delete_reports_missing(&body))) && !self.is_missing(stored_key, &token).await {
            anyhow::bail!("Baidu delete failed (errno {errno})");
        }
        Ok(())
    }

    async fn health_check(&self) -> anyhow::Result<String> {
        let token = self.access_token().await?;
        let url = format!(
            "{}/api/quota?access_token={}&checkfree=1&checkexpire=1",
            self.pan_base(),
            urlencoding::encode(&token)
        );
        let resp = self.http.get(&url).send().await.map_err(reqwest::Error::without_url)?;
        let quota: BaiduQuotaResp = resp.json().await.map_err(reqwest::Error::without_url)?;
        if quota.errno != 0 {
            anyhow::bail!("{}", tf!("百度网盘凭证无效 (errno {})", "Baidu Netdisk credentials are invalid (errno {})", quota.errno));
        }
        let used_gb = quota.used as f64 / 1e9;
        let total_gb = quota.total as f64 / 1e9;
        Ok(tf!("百度网盘已连接 · 已用 {used_gb:.2} GB / {total_gb:.1} GB", "Baidu Netdisk connected · {used_gb:.2} GB of {total_gb:.1} GB used"
        ))
    }
}

impl BaiduNetdiskProvider {
    async fn upload_slices(
        &self,
        token: &str,
        target_path: &str,
        tmp_path: &std::path::Path,
        total_bytes: u64,
    ) -> anyhow::Result<(u64, String)> {
        // Compute 4MB slice MD5 list
        let mut block_list: Vec<String> = Vec::new();
        {
            let mut file = tokio::fs::File::open(tmp_path).await?;
            loop {
                let mut buf = vec![0u8; BAIDU_SLICE_SIZE];
                let mut read_len = 0usize;
                while read_len < BAIDU_SLICE_SIZE {
                    let n = tokio::io::AsyncReadExt::read(&mut file, &mut buf[read_len..]).await?;
                    if n == 0 {
                        break;
                    }
                    read_len += n;
                }
                if read_len == 0 && !block_list.is_empty() {
                    break;
                }
                buf.truncate(read_len);
                block_list.push(hex::encode(Md5::digest(&buf)));
                if read_len < BAIDU_SLICE_SIZE {
                    break;
                }
            }
        }
        let block_list_json = serde_json::to_string(&block_list)?;

        // Step 1: precreate
        let pre_url = format!(
            "{}/rest/2.0/xpan/file?method=precreate&access_token={}",
            self.pan_base(),
            urlencoding::encode(token)
        );
        let pre_resp = self
            .http
            .post(&pre_url)
            .form(&[
                ("path", target_path),
                ("size", &total_bytes.to_string()),
                ("isdir", "0"),
                ("autoinit", "1"),
                ("rtype", "3"),
                ("block_list", &block_list_json),
            ])
            .send()
            .await.map_err(reqwest::Error::without_url)?;
        let pre: BaiduPrecreateResp = pre_resp.json().await.map_err(reqwest::Error::without_url)?;
        if pre.errno != 0 {
            anyhow::bail!("Baidu precreate failed (errno {})", pre.errno);
        }

        // Step 2: upload slices via superfile2
        let mut file = tokio::fs::File::open(tmp_path).await?;
        for partseq in 0..block_list.len() {
            let mut buf = vec![0u8; BAIDU_SLICE_SIZE];
            let mut read_len = 0usize;
            while read_len < BAIDU_SLICE_SIZE {
                let n = tokio::io::AsyncReadExt::read(&mut file, &mut buf[read_len..]).await?;
                if n == 0 {
                    break;
                }
                read_len += n;
            }
            buf.truncate(read_len);

            let slice_url = format!(
                "{}/rest/2.0/pcs/superfile2?method=upload&access_token={}&type=tmpfile&path={}&uploadid={}&partseq={}",
                self.pcs_base(),
                urlencoding::encode(token),
                urlencoding::encode(target_path),
                urlencoding::encode(&pre.uploadid),
                partseq
            );
            let part = reqwest::multipart::Part::bytes(buf).file_name("slice.bin");
            let form = reqwest::multipart::Form::new().part("file", part);
            let up_resp = self.http.post(&slice_url).multipart(form).send().await.map_err(reqwest::Error::without_url)?;
            if !up_resp.status().is_success() {
                let st = up_resp.status();
                anyhow::bail!("Baidu superfile2 part {partseq} failed ({st})");
            }
        }

        // Step 3: create (merge)
        let create_url = format!(
            "{}/rest/2.0/xpan/file?method=create&access_token={}",
            self.pan_base(),
            urlencoding::encode(token)
        );
        let create_resp = self
            .http
            .post(&create_url)
            .form(&[
                ("path", target_path),
                ("size", &total_bytes.to_string()),
                ("isdir", "0"),
                ("rtype", "3"),
                ("uploadid", &pre.uploadid),
                ("block_list", &block_list_json),
            ])
            .send()
            .await.map_err(reqwest::Error::without_url)?;
        let created: BaiduCreateResp = create_resp.json().await.map_err(reqwest::Error::without_url)?;
        if created.errno != 0 {
            anyhow::bail!("Baidu create failed (errno {})", created.errno);
        }
        let final_path = if created.path.is_empty() {
            target_path.to_string()
        } else {
            created.path
        };
        Ok((created.fs_id, final_path))
    }
}
