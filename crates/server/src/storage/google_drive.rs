use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::{StreamExt, TryStreamExt};
use reqwest::StatusCode;
use serde::Deserialize;
use serde_json::json;
use tokio::sync::Mutex;

use super::{ByteRange, ByteStream, DownloadResolution, PutResult, StorageProvider, partial_content};

/// Google Drive resumable uploads require intermediate chunks to be multiples
/// of 256 KiB. 16 MiB keeps memory bounded while ensuring each PUT receives a
/// `308 Resume Incomplete` response well within `reqwest`'s 120s read timeout
/// and allowing per-chunk retries on transient network resets.
const RESUMABLE_CHUNK_GRANULARITY: usize = 256 * 1024;
const DEFAULT_UPLOAD_CHUNK_SIZE: usize = 16 * 1024 * 1024;
const MAX_CHUNK_ATTEMPTS: usize = 4;
const TOKEN_URL: &str = "https://oauth2.googleapis.com/token";

#[derive(Debug, Clone)]
pub struct GoogleDriveConfig {
    pub client_id: String,
    pub client_secret: String,
    pub refresh_token: String,
    pub folder_id: String,
    pub api_base_url: Option<String>,
    pub token_url: Option<String>,
}

struct CachedToken {
    access_token: String,
    expires_at: Instant,
}

type TokenSlot = Arc<Mutex<Option<CachedToken>>>;

/// A provider is built for every request, so the access token is cached per
/// credential set for the whole process; otherwise each request would spend an
/// extra round trip refreshing it. Keyed by a hash so no secret is held twice.
static TOKEN_CACHE: std::sync::LazyLock<dashmap::DashMap<[u8; 32], TokenSlot>> =
    std::sync::LazyLock::new(dashmap::DashMap::new);

fn token_slot(token_endpoint: &str, cfg: &GoogleDriveConfig) -> TokenSlot {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    for part in [
        token_endpoint,
        &cfg.client_id,
        &cfg.client_secret,
        &cfg.refresh_token,
    ] {
        hasher.update((part.len() as u64).to_be_bytes());
        hasher.update(part.as_bytes());
    }
    let key: [u8; 32] = hasher.finalize().into();
    TOKEN_CACHE.entry(key).or_default().clone()
}

/// Native Google Drive API v3 storage provider (OAuth2 refresh token + Resumable Upload).
/// Zero external sidecars required.
pub struct GoogleDriveProvider {
    http: reqwest::Client,
    cfg: GoogleDriveConfig,
    token_cache: TokenSlot,
    guard: crate::net_guard::PrivateNetworkGuard,
    chunk_size: usize,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OAuthTokenResp {
    access_token: String,
    #[serde(default = "default_expires")]
    expires_in: u64,
}

fn default_expires() -> u64 {
    3600
}

pub(crate) fn validate_client(id: &str, secret: &str) -> Result<(), (StatusCode, String)> {
    if id.trim().is_empty() || secret.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, t!(
            "请填写同一个 Google OAuth 客户端的 Client ID 和 Client Secret",
            "Enter the Client ID and Client Secret from the same Google OAuth client"
        ).into()));
    }
    Ok(())
}

// Token endpoints may echo submitted credentials. Only return known error
// codes and local guidance, never the provider's response or request URL.
pub(crate) async fn token_error(mut response: reqwest::Response) -> (StatusCode, &'static str) {
    let mut bytes = Vec::new();
    while let Ok(Some(chunk)) = response.chunk().await {
        if bytes.len() + chunk.len() > 8192 {
            break;
        }
        bytes.extend_from_slice(&chunk);
    }
    let body = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap_or_default();
    match body.get("error").and_then(|value| value.as_str()) {
        Some("invalid_client" | "deleted_client") => (StatusCode::BAD_REQUEST, t!(
            "Google Drive 拒绝了客户端凭据（invalid_client）。请核对 Google Cloud 中的 Client ID 和配套的 Client Secret。若原客户端已删除，请用有效客户端重新添加存储。",
            "Google Drive rejected the OAuth client (invalid_client). Check the Client ID and matching Client Secret in Google Cloud. If the client was deleted, add storage again with a valid client."
        )),
        Some("invalid_grant") => (StatusCode::BAD_REQUEST, t!(
            "Google Drive 授权无效或已过期（invalid_grant）。请用原 Google 账号重新授权，并确认刷新令牌来自同一个 OAuth 客户端。",
            "Google Drive authorization is invalid or expired (invalid_grant). Authorize again with the original Google account and check that the refresh token belongs to the same OAuth client."
        )),
        _ => (StatusCode::BAD_GATEWAY, t!("Google Drive 授权失败，请稍后重试", "Google Drive authorization failed. Try again later.")),
    }
}

pub(crate) async fn request_access_token(
    http: &reqwest::Client,
    token_url: Option<&str>,
    client_id: &str,
    client_secret: &str,
    refresh_token: &str,
) -> Result<OAuthTokenResp, (StatusCode, String)> {
    validate_client(client_id, client_secret)?;
    if refresh_token.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, t!("请填写 Google Drive 刷新令牌", "Enter a Google Drive refresh token").into()));
    }
    let response = http.post(token_url.unwrap_or(TOKEN_URL))
        .timeout(Duration::from_secs(20))
        .form(&[
            ("client_id", client_id.trim()),
            ("client_secret", client_secret.trim()),
            ("refresh_token", refresh_token.trim()),
            ("grant_type", "refresh_token"),
        ])
        .send().await.map_err(|_| (StatusCode::BAD_GATEWAY, t!(
            "无法连接 Google OAuth 服务器", "Can't reach the Google OAuth server"
        ).to_string()))?;
    if !response.status().is_success() {
        let (status, message) = token_error(response).await;
        return Err((status, message.into()));
    }
    response.json::<OAuthTokenResp>().await.ok()
        .filter(|tokens| !tokens.access_token.trim().is_empty())
        .ok_or_else(|| (StatusCode::BAD_GATEWAY, t!(
            "Google 授权响应格式无效", "Invalid Google authorization response"
        ).into()))
}

#[derive(Debug, Deserialize)]
struct DriveFileResp {
    id: String,
    #[serde(default)]
    size: Option<String>,
}

#[derive(Debug, Deserialize)]
struct DriveAboutResp {
    user: Option<DriveAboutUser>,
    #[serde(rename = "storageQuota")]
    storage_quota: Option<DriveQuota>,
}

#[derive(Debug, Deserialize)]
struct DriveAboutUser {
    #[serde(rename = "emailAddress")]
    email_address: Option<String>,
}

#[derive(Debug, Deserialize)]
struct DriveQuota {
    limit: Option<String>,
    usage: Option<String>,
}

impl GoogleDriveProvider {
    pub fn new(http: reqwest::Client, cfg: GoogleDriveConfig) -> Self {
        let token_cache = token_slot(cfg.token_url.as_deref().unwrap_or(TOKEN_URL), &cfg);
        Self {
            http,
            cfg,
            token_cache,
            guard: Default::default(),
            chunk_size: DEFAULT_UPLOAD_CHUNK_SIZE,
        }
    }

    #[cfg(test)]
    pub fn with_chunk_size(mut self, bytes: usize) -> Self {
        let aligned = (bytes.max(RESUMABLE_CHUNK_GRANULARITY) / RESUMABLE_CHUNK_GRANULARITY)
            * RESUMABLE_CHUNK_GRANULARITY;
        self.chunk_size = aligned;
        self
    }

    /// Applies the storage policy's private-network block to URLs this
    /// provider receives from the remote API.
    pub fn with_network_guard(mut self, guard: crate::net_guard::PrivateNetworkGuard) -> Self {
        self.guard = guard;
        self
    }

    fn api_base(&self) -> String {
        self.cfg
            .api_base_url
            .as_deref()
            .unwrap_or("https://www.googleapis.com")
            .trim_end_matches('/')
            .to_string()
    }

    async fn access_token(&self) -> anyhow::Result<String> {
        let mut guard = self.token_cache.lock().await;
        if let Some(cached) = guard.as_ref()
            && cached.expires_at > Instant::now() + Duration::from_secs(60)
        {
            return Ok(cached.access_token.clone());
        }

        let parsed = request_access_token(
            &self.http, self.cfg.token_url.as_deref(), &self.cfg.client_id,
            &self.cfg.client_secret, &self.cfg.refresh_token,
        ).await.map_err(|(_, message)| anyhow::anyhow!(message))?;
        let ttl = parsed.expires_in.saturating_sub(60).max(60);
        *guard = Some(CachedToken {
            access_token: parsed.access_token.clone(),
            expires_at: Instant::now() + Duration::from_secs(ttl),
        });
        Ok(parsed.access_token)
    }

    async fn query_resumable_offset(
        &self,
        session_uri: &str,
        total_header: &str,
    ) -> anyhow::Result<ResumeQueryOutcome> {
        let resp = self
            .http
            .put(session_uri)
            .header("Content-Length", "0")
            .header("Content-Range", format!("bytes */{total_header}"))
            .send()
            .await?;
        let status = resp.status();
        if status.is_success() {
            let created: DriveFileResp = resp.json().await?;
            return Ok(ResumeQueryOutcome::Completed(created));
        }
        if status.as_u16() == 308 {
            return Ok(ResumeQueryOutcome::ConfirmedOffset(
                confirmed_offset(resp.headers())?.unwrap_or(0),
            ));
        }
        let text = resp.text().await.unwrap_or_default();
        anyhow::bail!("Google Drive resume status check failed ({status}): {text}");
    }

    async fn upload_chunk_with_retry(
        &self,
        session_uri: &str,
        offset: u64,
        chunk: Bytes,
        total_for_header: Option<u64>,
    ) -> anyhow::Result<ChunkUploadOutcome> {
        let chunk_len = chunk.len() as u64;
        let chunk_end = offset + chunk_len - 1;
        let expected_next = offset + chunk_len;
        let total_header = total_for_header
            .map(|t| t.to_string())
            .unwrap_or_else(|| "*".to_string());

        let mut local_offset: usize = 0;
        let mut last_err: Option<anyhow::Error> = None;

        for attempt in 1..=MAX_CHUNK_ATTEMPTS {
            let slice = chunk.slice(local_offset..);
            let start = offset + local_offset as u64;
            let content_range = format!("bytes {start}-{chunk_end}/{total_header}");

            let send_res = self
                .http
                .put(session_uri)
                .header("Content-Type", "application/octet-stream")
                .header("Content-Length", slice.len().to_string())
                .header("Content-Range", content_range)
                .body(slice)
                .send()
                .await;

            let mut retry_delay = Duration::from_millis(200 * (1u64 << (attempt - 1)));
            let (confirmed, query_required) = match send_res {
                Ok(resp) => {
                    let status = resp.status();
                    if status.is_success() {
                        let created: DriveFileResp = resp.json().await?;
                        return Ok(ChunkUploadOutcome::Completed(created));
                    }
                    if status.as_u16() == 308 {
                        last_err = Some(anyhow::anyhow!(
                            "Google Drive did not confirm the complete chunk ({start}-{chunk_end})"
                        ));
                        match confirmed_offset(resp.headers())? {
                            Some(confirmed) => (Some(confirmed), false),
                            None if offset == 0 => (Some(0), false),
                            // Check the session before retrying when earlier chunks
                            // would no longer be available to replay.
                            None => (None, true),
                        }
                    } else {
                        let code = status.as_u16();
                        if code == 429 {
                            retry_delay = rate_limit_delay(resp.headers(), attempt);
                        }
                        let text = resp.text().await.unwrap_or_default();
                        if code != 429 && !(500..=599).contains(&code) {
                            anyhow::bail!("Google Drive upload chunk failed ({status}): {text}");
                        }
                        last_err = Some(anyhow::anyhow!(
                            "Google Drive transient upload error ({status}): {text}"
                        ));
                        (None, false)
                    }
                }
                Err(err) => {
                    last_err = Some(anyhow::anyhow!(
                        "Google Drive upload chunk network error: {err}"
                    ));
                    (None, false)
                }
            };

            let confirmed = match confirmed {
                Some(confirmed) => confirmed,
                None if attempt < MAX_CHUNK_ATTEMPTS || query_required => {
                    if !query_required {
                        tokio::time::sleep(retry_delay).await;
                    }
                    match self
                        .query_resumable_offset(session_uri, &total_header)
                        .await
                    {
                        Ok(ResumeQueryOutcome::Completed(created)) => {
                            return Ok(ChunkUploadOutcome::Completed(created));
                        }
                        Ok(ResumeQueryOutcome::ConfirmedOffset(confirmed)) => confirmed,
                        Err(err) if query_required => return Err(err),
                        Err(_) => continue,
                    }
                }
                None => break,
            };

            anyhow::ensure!(
                (offset..=expected_next).contains(&confirmed),
                "Google Drive confirmed byte {confirmed} outside the retained range {offset}..={expected_next}"
            );
            let is_final = total_for_header == Some(expected_next);
            if confirmed == expected_next {
                anyhow::ensure!(
                    !is_final,
                    "Google Drive returned 308 after final chunk (offset={expected_next})"
                );
                return Ok(ChunkUploadOutcome::Continue(confirmed));
            }

            let remaining = (expected_next - confirmed) as usize;
            if !is_final && !remaining.is_multiple_of(RESUMABLE_CHUNK_GRANULARITY) {
                // Retain the tail and fill it from the stream so the next
                // non-final PUT still has a length divisible by 256 KiB.
                return Ok(ChunkUploadOutcome::Continue(confirmed));
            }
            local_offset = (confirmed - offset) as usize;
        }

        Err(last_err.unwrap_or_else(|| anyhow::anyhow!("Google Drive chunk upload failed")))
    }
}

enum ChunkUploadOutcome {
    Continue(u64),
    Completed(DriveFileResp),
}

enum ResumeQueryOutcome {
    ConfirmedOffset(u64),
    Completed(DriveFileResp),
}

fn rate_limit_delay(headers: &reqwest::header::HeaderMap, attempt: usize) -> Duration {
    let retry_after = headers
        .get(reqwest::header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| {
            value
                .trim()
                .parse::<u64>()
                .ok()
                .map(Duration::from_secs)
                .or_else(|| {
                    httpdate::parse_http_date(value)
                        .ok()
                        .map(|date| date.duration_since(SystemTime::now()).unwrap_or_default())
                })
        });
    retry_after.unwrap_or_else(|| {
        let jitter = rand::random::<u64>() % 1_001;
        Duration::from_millis((2_000 << (attempt - 1)) + jitter)
    })
}

fn confirmed_offset(headers: &reqwest::header::HeaderMap) -> anyhow::Result<Option<u64>> {
    headers
        .get(reqwest::header::RANGE)
        .map(|value| {
            value
                .to_str()
                .ok()
                .and_then(parse_confirmed_offset)
                .ok_or_else(|| anyhow::anyhow!("Google Drive returned an invalid upload Range"))
        })
        .transpose()
}

fn parse_confirmed_offset(range_header: &str) -> Option<u64> {
    let trimmed = range_header.trim();
    let range = trimmed
        .strip_prefix("bytes=")
        .or_else(|| trimmed.strip_prefix("BYTES="))
        .unwrap_or(trimmed);
    let (start, end_str) = range.split_once('-')?;
    if start.trim() != "0" {
        return None;
    }
    let end = end_str.trim().parse::<u64>().ok()?;
    end.checked_add(1)
}

#[async_trait]
impl StorageProvider for GoogleDriveProvider {
    async fn put_stream(
        &self,
        remote_key: &str,
        content_length: Option<u64>,
        stream: ByteStream,
    ) -> anyhow::Result<PutResult> {
        let token = self.access_token().await?;
        let file_name = remote_key
            .rsplit('/')
            .next()
            .filter(|s| !s.is_empty())
            .unwrap_or("file.bin");

        let folder = self.cfg.folder_id.trim();
        let metadata = if folder.is_empty() || folder == "root" {
            json!({ "name": file_name })
        } else {
            json!({ "name": file_name, "parents": [folder] })
        };

        // Step 1: Initiate Google Drive API v3 Resumable Upload Session
        let init_url = format!(
            "{}/upload/drive/v3/files?uploadType=resumable",
            self.api_base()
        );
        let mut init_req = self
            .http
            .post(&init_url)
            .bearer_auth(&token)
            .header("X-Upload-Content-Type", "application/octet-stream");
        if let Some(len) = content_length {
            init_req = init_req.header("X-Upload-Content-Length", len.to_string());
        }

        let init_resp = init_req.json(&metadata).send().await?;
        if !init_resp.status().is_success() {
            let status = init_resp.status();
            let text = init_resp.text().await.unwrap_or_default();
            anyhow::bail!("Google Drive resumable init failed ({status}): {text}");
        }

        let session_uri = init_resp
            .headers()
            .get(reqwest::header::LOCATION)
            .and_then(|v| v.to_str().ok())
            .ok_or_else(|| anyhow::anyhow!("Google Drive resumable init missing Location header"))?
            .to_string();
        self.guard.check_url(&session_uri)?;

        // Step 2: Upload in resumable chunks (multiples of 256 KiB, default 16 MiB).
        // Each chunk gets a fast 308/200 response from Google Drive, preventing
        // reqwest's 120s read_timeout from aborting multi-GB uploads and enabling
        // automatic per-chunk recovery on transient network resets.
        let mut stream = stream;
        let chunk_size = self.chunk_size.max(RESUMABLE_CHUNK_GRANULARITY);

        let mut pending = Bytes::new();
        let mut remainder = Bytes::new();
        let mut stream_done = false;
        let mut offset: u64 = 0;

        loop {
            let target_cap = match content_length {
                Some(total) => (total - offset).min(chunk_size as u64) as usize,
                None => chunk_size,
            };
            let mut buf = Vec::with_capacity(target_cap);
            buf.extend_from_slice(&std::mem::take(&mut remainder));

            if !pending.is_empty() {
                let take = pending.len().min(target_cap - buf.len());
                buf.extend_from_slice(&pending[..take]);
                pending = pending.slice(take..);
            }

            while buf.len() < target_cap && !stream_done {
                match stream.next().await {
                    Some(Ok(piece)) => {
                        let take = piece.len().min(target_cap - buf.len());
                        buf.extend_from_slice(&piece[..take]);
                        pending = piece.slice(take..);
                    }
                    Some(Err(err)) => return Err(err),
                    None => stream_done = true,
                }
            }

            let next_offset = offset + buf.len() as u64;
            // Verify EOF before completing a known-length upload. For unknown
            // lengths the same lookahead identifies the last chunk.
            if (content_length.is_none() || content_length == Some(next_offset))
                && pending.is_empty()
                && !stream_done
            {
                loop {
                    match stream.next().await {
                        Some(Ok(piece)) if piece.is_empty() => continue,
                        Some(Ok(piece)) => {
                            pending = piece;
                            break;
                        }
                        Some(Err(err)) => return Err(err),
                        None => {
                            stream_done = true;
                            break;
                        }
                    }
                }
            }

            if let Some(expected) = content_length {
                anyhow::ensure!(
                    next_offset != expected || pending.is_empty(),
                    "upload body exceeded declared Content-Length ({expected})"
                );
                anyhow::ensure!(
                    !stream_done || next_offset == expected,
                    "upload stream ended early ({next_offset} of {expected} bytes received)"
                );
            }

            if buf.is_empty() {
                if offset == 0 {
                    // The stream is empty and its length has been validated.
                    let upload_resp = self
                        .http
                        .put(&session_uri)
                        .header("Content-Type", "application/octet-stream")
                        .header("Content-Length", "0")
                        .send()
                        .await?;
                    if !upload_resp.status().is_success() {
                        let status = upload_resp.status();
                        let text = upload_resp.text().await.unwrap_or_default();
                        anyhow::bail!("Google Drive empty upload failed ({status}): {text}");
                    }
                    let created: DriveFileResp = upload_resp.json().await?;
                    return Ok(PutResult {
                        bytes_written: 0,
                        stored_key: created.id,
                    });
                }
                anyhow::bail!("Google Drive upload ended without completion response");
            }

            let is_final = match content_length {
                Some(total) => next_offset == total,
                None => stream_done && pending.is_empty(),
            };
            let total_for_header = match content_length {
                Some(total) => Some(total),
                None if is_final => Some(next_offset),
                None => None,
            };

            let chunk = Bytes::from(buf);
            match self
                .upload_chunk_with_retry(&session_uri, offset, chunk.clone(), total_for_header)
                .await?
            {
                ChunkUploadOutcome::Continue(confirmed) => {
                    remainder = chunk.slice((confirmed - offset) as usize..);
                    offset = confirmed;
                }
                ChunkUploadOutcome::Completed(created) => {
                    let size = created
                        .size
                        .and_then(|s| s.parse::<u64>().ok())
                        .unwrap_or(next_offset);
                    return Ok(PutResult {
                        bytes_written: size,
                        stored_key: created.id,
                    });
                }
            }
        }
    }

    async fn object_exists(&self, key: &str) -> anyhow::Result<bool> {
        let url = format!(
            "{}/drive/v3/files/{}",
            self.api_base(),
            urlencoding::encode(key)
        );
        let resp = self
            .http
            .get(url)
            .query(&[("fields", "id,trashed")])
            .bearer_auth(self.access_token().await?)
            .send()
            .await?;
        if !resp.status().is_success() {
            return Ok(false);
        }
        let metadata: serde_json::Value = resp.json().await?;
        Ok(metadata["id"].as_str() == Some(key) && metadata["trashed"].as_bool() == Some(false))
    }

    async fn resolve_download(&self, stored_key: &str) -> anyhow::Result<DownloadResolution> {
        let token = self.access_token().await?;
        let url = format!(
            "{}/drive/v3/files/{}?alt=media",
            self.api_base(),
            urlencoding::encode(stored_key)
        );

        let resp = self.http.get(&url).bearer_auth(&token).send().await?;
        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            anyhow::bail!("Google Drive download failed ({status}): {text}");
        }

        let content_length = resp.content_length();
        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        let stream = resp.bytes_stream().map_err(anyhow::Error::from);

        Ok(DownloadResolution::Stream {
            stream: Box::pin(stream),
            content_length,
            content_type,
        })
    }

    fn supports_ranges(&self) -> bool {
        true
    }

    async fn resolve_share_range(
        &self,
        stored_key: &str,
        range: ByteRange,
    ) -> anyhow::Result<Option<ByteStream>> {
        let token = self.access_token().await?;
        let url = format!(
            "{}/drive/v3/files/{}?alt=media",
            self.api_base(),
            urlencoding::encode(stored_key)
        );
        let response = self
            .http
            .get(&url)
            .bearer_auth(&token)
            .header(reqwest::header::RANGE, range.header_value())
            .send()
            .await?;
        partial_content(response, range).map(Some)
    }

    async fn delete(&self, stored_key: &str) -> anyhow::Result<()> {
        let token = self.access_token().await?;
        let url = format!(
            "{}/drive/v3/files/{}",
            self.api_base(),
            urlencoding::encode(stored_key)
        );
        let resp = self.http.delete(&url).bearer_auth(&token).send().await?;
        if !resp.status().is_success() && resp.status().as_u16() != 404 {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            anyhow::bail!("Google Drive delete failed ({status}): {text}");
        }
        Ok(())
    }

    async fn health_check(&self) -> anyhow::Result<String> {
        let token = self.access_token().await?;
        let url = format!(
            "{}/drive/v3/about?fields=user(emailAddress),storageQuota(limit,usage)",
            self.api_base()
        );
        let resp = self.http.get(&url).bearer_auth(&token).send().await?;
        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            anyhow::bail!("Google Drive about check failed ({status}): {text}");
        }
        let about: DriveAboutResp = resp.json().await?;
        let email = about
            .user
            .and_then(|u| u.email_address)
            .unwrap_or_else(|| "Google Drive".to_string());
        if let Some(q) = about.storage_quota {
            let used_gb = q
                .usage
                .and_then(|s| s.parse::<f64>().ok())
                .map(|b| b / 1e9)
                .unwrap_or(0.0);
            let limit_gb = q
                .limit
                .and_then(|s| s.parse::<f64>().ok())
                .map(|b| b / 1e9)
                .unwrap_or(0.0);
            if limit_gb > 0.0 {
                return Ok(tf!(
                    "Google Drive ({email}) · 已用 {used_gb:.2} GB / {limit_gb:.1} GB",
                    "Google Drive ({email}) · {used_gb:.2} GB of {limit_gb:.1} GB used"
                ));
            }
        }
        Ok(tf!(
            "Google Drive ({email}) 已连接",
            "Google Drive ({email}) connected"
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        Router,
        body::Bytes as AxumBytes,
        extract::State,
        http::{HeaderMap, StatusCode},
        response::{IntoResponse, Response},
        routing::{post, put},
    };
    use tokio::sync::Mutex as TokioMutex;

    #[derive(Default)]
    struct MockDriveState {
        data: Vec<u8>,
        ranges_seen: Vec<String>,
        fail_next_chunk_at: Option<u64>,
        partial_accept_bytes: usize,
        missing_range_at: Option<usize>,
    }

    async fn spawn_mock_drive(
        state: Arc<TokioMutex<MockDriveState>>,
    ) -> (String, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let base = format!("http://{addr}");
        let base_for_init = base.clone();

        let app = Router::new()
            .route(
                "/token",
                post(|| async {
                    axum::Json(json!({
                        "access_token": "mock-token",
                        "expires_in": 3600
                    }))
                }),
            )
            .route(
                "/drive/v3/files/{id}",
                axum::routing::get(
                    |axum::extract::Path(id): axum::extract::Path<String>| async move {
                        match id.as_str() {
                            "missing" => StatusCode::NOT_FOUND.into_response(),
                            _ => axum::Json(json!({"id": id, "trashed": id == "trashed"}))
                                .into_response(),
                        }
                    },
                ),
            )
            .route(
                "/upload/drive/v3/files",
                post(move || {
                    let loc = format!("{base_for_init}/session/abc");
                    async move {
                        Response::builder()
                            .status(StatusCode::OK)
                            .header("Location", loc)
                            .body(axum::body::Body::empty())
                            .unwrap()
                    }
                }),
            )
            .route(
                "/session/abc",
                put(
                    |State(st): State<Arc<TokioMutex<MockDriveState>>>,
                     headers: HeaderMap,
                     body: AxumBytes| async move {
                        let mut guard = st.lock().await;
                        let content_range = headers
                            .get("content-range")
                            .and_then(|v| v.to_str().ok())
                            .map(str::to_string);

                        if let Some(cr) = content_range {
                            guard.ranges_seen.push(cr.clone());
                            if let Some(rest) = cr.strip_prefix("bytes */") {
                                let _ = rest;
                                let mut builder =
                                    Response::builder().status(StatusCode::PERMANENT_REDIRECT);
                                if !guard.data.is_empty() {
                                    builder = builder.header(
                                        "Range",
                                        format!("bytes=0-{}", guard.data.len() - 1),
                                    );
                                }
                                return builder.body(axum::body::Body::empty()).unwrap();
                            }

                            let body_spec = cr.strip_prefix("bytes ").unwrap();
                            let (span, total_str) = body_spec.split_once('/').unwrap();
                            let (start_str, end_str) = span.split_once('-').unwrap();
                            let start: u64 = start_str.parse().unwrap();
                            let end: u64 = end_str.parse().unwrap();
                            assert_eq!(
                                start as usize,
                                guard.data.len(),
                                "expected contiguous upload"
                            );
                            assert_eq!((end - start + 1) as usize, body.len());
                            let is_final = total_str.parse::<u64>().ok() == Some(end + 1);
                            assert!(
                                is_final || body.len().is_multiple_of(RESUMABLE_CHUNK_GRANULARITY)
                            );

                            if guard.missing_range_at == Some(start as usize) {
                                guard.missing_range_at = None;
                                return StatusCode::PERMANENT_REDIRECT.into_response();
                            }

                            if guard.fail_next_chunk_at == Some(start) {
                                guard.fail_next_chunk_at = None;
                                let keep = guard.partial_accept_bytes.min(body.len());
                                if keep > 0 {
                                    guard.data.extend_from_slice(&body[..keep]);
                                }
                                return (StatusCode::SERVICE_UNAVAILABLE, "try again")
                                    .into_response();
                            }

                            guard.data.extend_from_slice(&body);
                            if total_str != "*" {
                                let total: usize = total_str.parse().unwrap();
                                if guard.data.len() == total {
                                    return axum::Json(json!({
                                        "id": "gdrive-file-1",
                                        "size": total.to_string(),
                                    }))
                                    .into_response();
                                }
                            }

                            return Response::builder()
                                .status(StatusCode::PERMANENT_REDIRECT)
                                .header("Range", format!("bytes=0-{}", guard.data.len() - 1))
                                .body(axum::body::Body::empty())
                                .unwrap();
                        }

                        // Empty 0-byte upload without Content-Range.
                        assert!(body.is_empty());
                        axum::Json(json!({ "id": "gdrive-empty", "size": "0" })).into_response()
                    },
                ),
            )
            .with_state(state);

        let handle = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (base, handle)
    }

    fn make_provider(base: &str) -> GoogleDriveProvider {
        GoogleDriveProvider::new(
            reqwest::Client::new(),
            GoogleDriveConfig {
                client_id: "cid".into(),
                client_secret: "csec".into(),
                refresh_token: format!("rt-{base}"),
                folder_id: "folder-1".into(),
                api_base_url: Some(base.to_string()),
                token_url: Some(format!("{base}/token")),
            },
        )
        .with_chunk_size(256 * 1024)
    }

    #[tokio::test]
    async fn reuse_requires_a_live_drive_file() {
        let (base, handle) = spawn_mock_drive(Arc::default()).await;
        let provider = make_provider(&base);
        assert!(provider.object_exists("present").await.unwrap());
        assert!(!provider.object_exists("trashed").await.unwrap());
        assert!(!provider.object_exists("missing").await.unwrap());
        handle.abort();
    }

    #[tokio::test]
    async fn chunked_upload_reassembles_and_recovers_from_partial_503() {
        let state = Arc::new(TokioMutex::new(MockDriveState {
            fail_next_chunk_at: Some(256 * 1024),
            partial_accept_bytes: 64 * 1024,
            ..Default::default()
        }));
        let (base, handle) = spawn_mock_drive(state.clone()).await;
        let provider = make_provider(&base);

        let payload: Vec<u8> = (0..(600 * 1024)).map(|i| (i % 251) as u8).collect();
        let pieces: Vec<Result<Bytes, anyhow::Error>> = payload
            .chunks(40 * 1024)
            .map(|c| Ok(Bytes::copy_from_slice(c)))
            .collect();
        let stream: ByteStream = Box::pin(futures_util::stream::iter(pieces));

        let res = provider
            .put_stream("user/item_big.bin", Some(payload.len() as u64), stream)
            .await
            .unwrap();

        handle.abort();
        assert_eq!(res.stored_key, "gdrive-file-1");
        assert_eq!(res.bytes_written, payload.len() as u64);

        let guard = state.lock().await;
        assert_eq!(guard.data, payload);
        // Chunk 1 -> Chunk 2 (503 with 64 KiB landed) -> status query */total ->
        // a full 256 KiB PUT combining the retained tail and new data -> final chunk.
        assert_eq!(
            guard.ranges_seen,
            vec![
                "bytes 0-262143/614400",
                "bytes 262144-524287/614400",
                "bytes */614400",
                "bytes 327680-589823/614400",
                "bytes 589824-614399/614400",
            ]
        );
    }

    #[tokio::test]
    async fn missing_range_retries_first_chunk_and_queries_later_chunks() {
        let chunk = RESUMABLE_CHUNK_GRANULARITY;
        let payload = Bytes::from(vec![42; chunk + 8]);
        for missing_at in [0, chunk] {
            let state = Arc::new(TokioMutex::new(MockDriveState {
                missing_range_at: Some(missing_at),
                ..Default::default()
            }));
            let (base, handle) = spawn_mock_drive(state.clone()).await;
            let provider = make_provider(&base);
            let stream: ByteStream = Box::pin(futures_util::stream::iter([Ok(payload.clone())]));
            let result = provider
                .put_stream("user/file.bin", Some(payload.len() as u64), stream)
                .await
                .unwrap();

            handle.abort();
            assert_eq!(result.bytes_written, payload.len() as u64);
            let guard = state.lock().await;
            assert_eq!(guard.data, payload);
            let first = format!("bytes 0-{}/{}", chunk - 1, payload.len());
            let last = format!("bytes {chunk}-{}/{}", payload.len() - 1, payload.len());
            let expected = if missing_at == 0 {
                vec![first.clone(), first, last]
            } else {
                vec![
                    first,
                    last.clone(),
                    format!("bytes */{}", payload.len()),
                    last,
                ]
            };
            assert_eq!(guard.ranges_seen, expected);
        }
    }

    #[tokio::test]
    async fn oversized_stream_is_rejected_before_the_final_put() {
        let chunk = RESUMABLE_CHUNK_GRANULARITY;
        let state = Arc::new(TokioMutex::new(MockDriveState::default()));
        let (base, handle) = spawn_mock_drive(state.clone()).await;
        let provider = make_provider(&base);
        let extra = Bytes::from_static(b"extra");
        for (expected, pieces) in [
            (chunk, vec![Bytes::from(vec![0; chunk + 1])]),
            (
                chunk,
                vec![Bytes::from(vec![0; chunk]), Bytes::new(), extra.clone()],
            ),
            (0, vec![extra]),
        ] {
            let stream: ByteStream =
                Box::pin(futures_util::stream::iter(pieces.into_iter().map(Ok)));
            let error = provider
                .put_stream("user/file.bin", Some(expected as u64), stream)
                .await
                .err()
                .expect("the oversized stream must fail");
            assert!(
                error
                    .to_string()
                    .contains("exceeded declared Content-Length")
            );
        }
        handle.abort();
        assert!(state.lock().await.ranges_seen.is_empty());
    }

    #[test]
    fn rate_limit_delay_uses_retry_after_or_exponential_backoff() {
        let mut headers = HeaderMap::new();
        for attempt in 1..MAX_CHUNK_ATTEMPTS {
            let base = Duration::from_secs(2 << (attempt - 1));
            let delay = rate_limit_delay(&headers, attempt);
            assert!((base..=base + Duration::from_secs(1)).contains(&delay));
        }
        headers.insert("retry-after", "20".parse().unwrap());
        assert_eq!(rate_limit_delay(&headers, 1), Duration::from_secs(20));

        let future = SystemTime::now() + Duration::from_secs(20);
        headers.insert(
            "retry-after",
            httpdate::fmt_http_date(future).parse().unwrap(),
        );
        let delay = rate_limit_delay(&headers, 1);
        assert!((Duration::from_secs(18)..=Duration::from_secs(20)).contains(&delay));
    }

    #[tokio::test]
    async fn chunked_upload_supports_unknown_length_stream_and_empty_file() {
        let state = Arc::new(TokioMutex::new(MockDriveState::default()));
        let (base, handle) = spawn_mock_drive(state.clone()).await;
        let provider = make_provider(&base);

        let payload: Vec<u8> = (0..(550 * 1024 + 17)).map(|i| (i % 199) as u8).collect();
        let pieces: Vec<Result<Bytes, anyhow::Error>> = payload
            .chunks(100 * 1024)
            .map(|c| Ok(Bytes::copy_from_slice(c)))
            .collect();
        let stream: ByteStream = Box::pin(futures_util::stream::iter(pieces));

        let res = provider
            .put_stream("user/item_stream.bin", None, stream)
            .await
            .unwrap();
        assert_eq!(res.bytes_written, payload.len() as u64);
        {
            let guard = state.lock().await;
            assert_eq!(guard.data, payload);
            assert_eq!(
                guard.ranges_seen,
                vec![
                    "bytes 0-262143/*".to_string(),
                    "bytes 262144-524287/*".to_string(),
                    format!("bytes 524288-{}/{}", payload.len() - 1, payload.len()),
                ]
            );
        }

        // Empty file upload
        let empty_stream: ByteStream = Box::pin(futures_util::stream::empty());
        let empty_res = provider
            .put_stream("user/empty.txt", Some(0), empty_stream)
            .await
            .unwrap();
        handle.abort();
        assert_eq!(empty_res.stored_key, "gdrive-empty");
        assert_eq!(empty_res.bytes_written, 0);
    }
}
