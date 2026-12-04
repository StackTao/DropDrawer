pub mod baidu;
pub mod google_drive;
pub mod local;
pub mod quark;
pub mod s3;
pub mod webdav;

use std::pin::Pin;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::Stream;
use protocol::StorageBackendConfig;

pub type ByteStream = Pin<Box<dyn Stream<Item = Result<Bytes, anyhow::Error>> + Send + 'static>>;

/// Inclusive byte range of a stored object, already checked against its size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ByteRange {
    pub start: u64,
    pub end: u64,
}

impl ByteRange {
    #[allow(clippy::len_without_is_empty)] // A range always covers at least one byte.
    pub fn len(self) -> u64 {
        self.end - self.start + 1
    }

    pub fn header_value(self) -> String {
        format!("bytes={}-{}", self.start, self.end)
    }
}

/// Accepts only a 206 response whose `Content-Range` covers exactly `range`,
/// so a backend that ignores `Range` can never pass off the whole file.
pub(crate) fn partial_content(
    response: reqwest::Response,
    range: ByteRange,
) -> anyhow::Result<ByteStream> {
    use futures_util::TryStreamExt;
    anyhow::ensure!(
        response.status() == reqwest::StatusCode::PARTIAL_CONTENT,
        "storage ignored the range request ({})",
        response.status()
    );
    let served = response
        .headers()
        .get(reqwest::header::CONTENT_RANGE)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("bytes "))
        .and_then(|value| value.split('/').next())
        .and_then(|value| value.split_once('-'))
        .and_then(|(start, end)| Some((start.parse::<u64>().ok()?, end.parse::<u64>().ok()?)));
    anyhow::ensure!(
        served == Some((range.start, range.end)),
        "storage returned a different range"
    );
    Ok(Box::pin(response.bytes_stream().map_err(|err| err.without_url().into())))
}

static MAX_SPOOL_BYTES: std::sync::OnceLock<u64> = std::sync::OnceLock::new();

/// Sets the spool limit once at startup (from the environment or the env
/// file, like every other setting).
pub fn set_max_spool_bytes(bytes: u64) {
    let _ = MAX_SPOOL_BYTES.set(bytes);
}

/// Temporary copy of an upload for providers that must hash the whole file
/// before sending it (Quark, Baidu). The file is removed when this value is
/// dropped, so an aborted or failed upload never leaves data behind.
pub(crate) struct SpoolFile {
    path: std::path::PathBuf,
}

impl SpoolFile {
    pub(crate) fn new(prefix: &str) -> Self {
        Self {
            path: std::env::temp_dir().join(format!("{prefix}_{}.tmp", uuid::Uuid::new_v4())),
        }
    }

    pub(crate) fn path(&self) -> &std::path::Path {
        &self.path
    }

    /// Writes `stream` into the spool file, calling `inspect` on every chunk.
    /// Enforces the declared length and any explicitly configured spool limit.
    pub(crate) async fn fill(
        &self,
        mut stream: ByteStream,
        declared_len: Option<u64>,
        mut inspect: impl FnMut(&[u8]),
    ) -> anyhow::Result<u64> {
        use futures_util::StreamExt;
        use tokio::io::AsyncWriteExt;

        let cap = MAX_SPOOL_BYTES.get().copied();
        if let (Some(len), Some(cap)) = (declared_len, cap) && len > cap {
            anyhow::bail!("upload exceeds server spool limit ({len} > {cap} bytes)");
        }

        let mut opts = tokio::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut file = opts.open(&self.path).await?;
        let mut total = 0u64;
        while let Some(chunk) = stream.next().await {
            let chunk = chunk?;
            total += chunk.len() as u64;
            if let Some(cap) = cap && total > cap {
                anyhow::bail!("upload exceeds server spool limit ({cap} bytes)");
            }
            if declared_len.is_some_and(|len| total > len) {
                anyhow::bail!("upload is larger than its declared size");
            }
            inspect(&chunk);
            file.write_all(&chunk).await?;
        }
        file.flush().await?;
        Ok(total)
    }
}

impl Drop for SpoolFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Result returned by a storage provider after storing an object.
/// `stored_key` is persisted on the drawer item (e.g. a Google Drive fileId, Quark fid, Baidu fs_id|path, or S3 key).
#[derive(Debug, Clone)]
pub struct PutResult {
    pub bytes_written: u64,
    pub stored_key: String,
}

pub enum DownloadResolution {
    /// Direct URL (e.g. S3 presigned GET URL) that clients can pull without server bandwidth.
    DirectUrl(String),
    /// Streamed proxy response from server.
    Stream {
        stream: ByteStream,
        content_length: Option<u64>,
        content_type: Option<String>,
    },
}

#[derive(Debug, Clone)]
pub struct PresignedUpload {
    pub url: String,
    pub headers: Vec<(String, String)>,
}

#[async_trait]
pub trait StorageProvider: Send + Sync {
    /// Optional direct client-to-storage presigned PUT (used by S3-compatible backends).
    fn presign_upload(&self, _remote_key: &str, _expires_secs: u64) -> Option<PresignedUpload> {
        None
    }

    /// Read the stored byte count after a direct PUT. None means the object is missing.
    async fn direct_upload_size(&self, _remote_key: &str) -> anyhow::Result<Option<u64>> {
        anyhow::bail!("direct uploads are not supported by this provider")
    }

    /// Stream bytes into the storage backend.
    async fn put_stream(
        &self,
        remote_key: &str,
        content_length: Option<u64>,
        stream: ByteStream,
    ) -> anyhow::Result<PutResult>;

    /// Resolve a download either as a direct URL or as a server stream.
    async fn resolve_download(&self, stored_key: &str) -> anyhow::Result<DownloadResolution>;

    async fn resolve_share_download(&self, stored_key: &str) -> anyhow::Result<DownloadResolution> {
        self.resolve_download(stored_key).await
    }

    /// Whether `resolve_share_range` reads ranges. Clients are told up front.
    fn supports_ranges(&self) -> bool {
        false
    }

    /// Some servers decide range support per object.
    fn needs_range_probe(&self) -> bool {
        false
    }

    /// Part of a stored object for previews (video seeking, PDF pages).
    /// `None` means the provider cannot read ranges and the caller should
    /// fall back to the whole object.
    async fn resolve_share_range(
        &self,
        _stored_key: &str,
        _range: ByteRange,
    ) -> anyhow::Result<Option<ByteStream>> {
        Ok(None)
    }

    /// Check whether a stored object still physically exists before deduplicating onto it.
    async fn object_exists(&self, _stored_key: &str) -> anyhow::Result<bool> {
        Ok(false)
    }

    /// Delete a stored object (used for manual removal and TTL expiration).
    async fn delete(&self, stored_key: &str) -> anyhow::Result<()>;

    /// Verify connectivity & credentials.
    async fn health_check(&self) -> anyhow::Result<String>;
}

pub fn build_provider(
    config: &StorageBackendConfig,
    http: reqwest::Client,
    guard: &crate::net_guard::PrivateNetworkGuard,
) -> anyhow::Result<Box<dyn StorageProvider>> {
    match config {
        StorageBackendConfig::Local {
            root_dir,
            max_bytes,
        } => Ok(Box::new(local::LocalProvider::new(
            root_dir.clone(),
            *max_bytes,
        )?)),
        StorageBackendConfig::GoogleDrive {
            client_id,
            client_secret,
            refresh_token,
            folder_id,
            api_base_url,
            token_url,
        } => Ok(Box::new(google_drive::GoogleDriveProvider::new(
            http,
            google_drive::GoogleDriveConfig {
                client_id: client_id.clone(),
                client_secret: client_secret.clone(),
                refresh_token: refresh_token.clone(),
                folder_id: folder_id.clone(),
                api_base_url: api_base_url.clone(),
                token_url: token_url.clone(),
            },
        )
        .with_network_guard(guard.clone()))),
        StorageBackendConfig::Quark {
            cookie,
            root_folder_id,
            api_base_url,
        } => Ok(Box::new(quark::QuarkProvider::new(
            http,
            cookie.clone(),
            root_folder_id.clone(),
            api_base_url.clone(),
        )
        .with_network_guard(guard.clone()))),
        StorageBackendConfig::BaiduNetdisk { .. } => Ok(Box::new(baidu::BaiduNetdiskProvider::new(
            http,
            baidu::BaiduNetdiskConfig::from_backend(config)
                .ok_or_else(|| anyhow::anyhow!("not a Baidu Netdisk configuration"))?,
        )
        .with_network_guard(guard.clone()))),
        StorageBackendConfig::WebDav {
            base_url,
            username,
            password,
        } => Ok(Box::new(webdav::WebDavProvider::new(
            http,
            base_url.clone(),
            username.clone(),
            password.clone(),
        ))),
        StorageBackendConfig::S3 {
            endpoint,
            region,
            bucket,
            access_key_id,
            secret_access_key,
            prefix,
            force_path_style,
        } => Ok(Box::new(s3::S3Provider::new(
            http,
            s3::S3Config {
                endpoint: endpoint.clone(),
                region: region.clone(),
                bucket: bucket.clone(),
                access_key_id: access_key_id.clone(),
                secret_access_key: secret_access_key.clone(),
                prefix: prefix.clone(),
                force_path_style: *force_path_style,
            },
        )?)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn spool_file_is_private_and_removed_on_drop() {
        let spool = SpoolFile::new("dropdrawer_test_spool");
        let path = spool.path().to_path_buf();
        let stream: ByteStream =
            Box::pin(futures_util::stream::iter([Ok(bytes::Bytes::from_static(b"secret"))]));
        let n = spool.fill(stream, Some(6), |_| {}).await.unwrap();
        assert_eq!(n, 6);
        assert!(path.exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        drop(spool);
        assert!(!path.exists());
    }
}
