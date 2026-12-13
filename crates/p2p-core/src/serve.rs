//! The source side: answer pull requests for registered files and confirm
//! delivery.

use super::*;

pub(crate) async fn handle_incoming_connection(
    conn: Connection,
    source: Arc<SourceState>,
    transfers: Arc<Transfers>,
) -> anyhow::Result<()> {
    // The request header must arrive promptly; an idle peer can't hold a slot.
    let (mut send, mut recv) = match tokio::time::timeout(REQUEST_HEADER_TIMEOUT, conn.accept_bi()).await {
        Err(_) => anyhow::bail!("peer opened no request stream in time"),
        Ok(Ok(streams)) => streams,
        Ok(Err(ConnectionError::ApplicationClosed(reason)))
            if reason.error_code == PROBE_CODE.into() =>
        {
            return Ok(());
        }
        Ok(Err(err)) => return Err(err.into()),
    };
    let req_bytes = tokio::time::timeout(REQUEST_HEADER_TIMEOUT, read_frame(&mut recv))
        .await
        .map_err(|_| anyhow::anyhow!("peer sent no request header in time"))??;
    let req: PullRequestHeader = serde_json::from_slice(&req_bytes)?;

    if source.require_auth_token {
        let remote = conn.remote_id().to_string();
        if !source.redeem_token(&req.token, &req.item_id, &remote).await {
            return reject_pull_with_linger(
                &conn,
                &mut send,
                "unauthorized or expired P2P transfer token",
                AUTH_REJECTION_LINGER,
            )
            .await;
        }
    }

    let Some(entry) = source.shared_files.get(&req.item_id).map(|e| e.clone()) else {
        return reject_pull(&conn, &mut send, "file not found on source device").await;
    };

    let (mut file, (entry_size, entry_hash)) = match source.open_hashed(&entry).await {
        Ok(opened) => opened,
        Err(err) => {
            return reject_pull(&conn, &mut send, &format!("source file unreadable: {err}")).await;
        }
    };

    let mut transfer = transfers.begin(req.item_id, Some(conn.remote_id().to_string()));
    let progress = &mut transfer.progress;
    progress.total_bytes = entry_size;
    progress.path_kind = detect_path_kind(&conn);
    progress.bytes_transferred = req.offset.min(entry_size);
    transfers.report(progress);
    let send_file = async {
        let mut start_offset = if req.offset <= entry_size {
            req.offset
        } else {
            0
        };
        let mut resumed_legacy = false;
        if let Some(prefix) = req.legacy_prefix
            && req.offset == 0
            && prefix.size > 0
            && prefix.size <= entry_size
        {
            let mut reader = (&mut file).take(prefix.size);
            let mut hasher = blake3::Hasher::new();
            let mut buf = vec![0; CHUNK_SIZE];
            loop {
                let n = reader.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                hasher.update(&buf[..n]);
            }
            resumed_legacy = hasher.finalize().to_hex().as_str() == prefix.hash;
            if resumed_legacy {
                start_offset = prefix.size;
            }
        }
        file.seek(std::io::SeekFrom::Start(start_offset)).await?;
        let resp = PullResponseHeader {
            ok: true,
            error: None,
            size: entry_size,
            blake3_hash: entry_hash,
            resumed_legacy,
            supports_receipt: req.wants_receipt,
        };
        write_frame(&mut send, &serde_json::to_vec(&resp)?).await?;
        progress.bytes_transferred = start_offset;
        let mut buf = vec![0u8; CHUNK_SIZE];
        let mut last_report = Instant::now();
        let mut bytes_since_report = 0u64;
        loop {
            // Never send past the advertised size, even if the file is growing.
            let left = entry_size.saturating_sub(progress.bytes_transferred);
            let want = buf.len().min(usize::try_from(left).unwrap_or(usize::MAX));
            if want == 0 {
                break;
            }
            let n = file.read(&mut buf[..want]).await?;
            if n == 0 {
                break;
            }
            send.write_all(&buf[..n]).await?;
            progress.bytes_transferred += n as u64;
            crate::transfers::count_payload(progress, n as u64);
            bytes_since_report += n as u64;
            let elapsed = last_report.elapsed();
            if elapsed >= Duration::from_millis(200) {
                progress.speed_bps =
                    (bytes_since_report as f64 / elapsed.as_secs_f64().max(0.001)) as u64;
                let path = detect_path_kind(&conn);
                if path != P2pPathKind::Unknown {
                    progress.path_kind = path;
                }
                transfers.report(progress);
                last_report = Instant::now();
                bytes_since_report = 0;
            }
        }
        let grew = file.read(&mut [0u8; 1]).await? > 0;
        anyhow::ensure!(
            progress.bytes_transferred == entry_size && !grew,
            "source size changed while sending"
        );
        send.finish()?;
        confirm_sent(send.stopped().await)?;
        if req.wants_receipt {
            let reason = conn.closed().await;
            return confirm_sent(Err(StoppedError::ConnectionLost(reason)));
        }
        Ok(())
    };
    let result = while_connected(&conn, &mut transfer.cancel, send_file).await;
    transfer.finish(&result);
    result
}

pub(crate) const DELIVERED_CODE: u32 = 0x4444;
/// How long a rejecting source keeps the connection open for the requester to read why.
pub(crate) const REJECTION_LINGER: Duration = Duration::from_secs(10);
/// Shorter linger for unauthenticated rejections so bogus peers can't pin slots.
pub(crate) const AUTH_REJECTION_LINGER: Duration = Duration::from_secs(2);
pub(crate) const REJECTION_WRITE_TIMEOUT: Duration = Duration::from_secs(5);

/// Sends a failed `PullResponseHeader`. Returning straight away would drop the
/// connection and could discard the response, so wait for the requester to close it.
pub(crate) async fn reject_pull(
    conn: &Connection,
    send: &mut iroh::endpoint::SendStream,
    error: &str,
) -> anyhow::Result<()> {
    reject_pull_with_linger(conn, send, error, REJECTION_LINGER).await
}

pub(crate) async fn reject_pull_with_linger(
    conn: &Connection,
    send: &mut iroh::endpoint::SendStream,
    error: &str,
    linger: Duration,
) -> anyhow::Result<()> {
    let resp = PullResponseHeader {
        resumed_legacy: false,
        supports_receipt: false,
        ok: false,
        error: Some(error.to_string()),
        size: 0,
        blake3_hash: String::new(),
    };
    let _ = tokio::time::timeout(
        REJECTION_WRITE_TIMEOUT,
        write_frame(send, &serde_json::to_vec(&resp)?),
    )
    .await;
    let _ = send.finish();
    let _ = tokio::time::timeout(linger, conn.closed()).await;
    Ok(())
}

pub(crate) fn confirm_sent(result: Result<Option<VarInt>, StoppedError>) -> anyhow::Result<()> {
    match result {
        Ok(None) => Ok(()),
        Ok(Some(code)) if code == CANCEL_CODE.into() => Err(Cancelled.into()),
        Ok(Some(code)) => anyhow::bail!("receiver stopped the stream ({code})"),
        Err(StoppedError::ConnectionLost(ConnectionError::ApplicationClosed(close)))
            if close.error_code == DELIVERED_CODE.into() =>
        {
            Ok(())
        }
        Err(StoppedError::ConnectionLost(ConnectionError::ApplicationClosed(close)))
            if close.error_code == CANCEL_CODE.into() =>
        {
            Err(Cancelled.into())
        }
        Err(e) => Err(anyhow::anyhow!("delivery unconfirmed: {e}")),
    }
}
