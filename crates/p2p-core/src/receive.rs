//! The requesting side: connect to a source and receive a file into its
//! partial, verify it and move it into place.

use super::*;

impl P2pNode {
    pub(crate) async fn connect_source(
        &self,
        addr: &mut EndpointAddr,
        replica: bool,
    ) -> anyhow::Result<Connection> {
        if replica {
            // Two unrelated Wi-Fi networks can use the same subnet. Verify the
            // selected socket before sending the single-use file request.
            return tokio::time::timeout(Duration::from_secs(3), async {
                let conn = self.endpoint.connect(addr.clone(), DROPDRAWER_ALPN).await?;
                while !conn.paths().iter().any(|path| {
                    path.is_selected()
                        && matches!(path.remote_addr(), TransportAddr::Ip(ip)
                        if addr.ip_addrs().any(|candidate| candidate == ip))
                }) {
                    tokio::select! {
                        _ = conn.closed() => anyhow::bail!("LAN replica connection closed"),
                        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                    }
                }
                Ok(conn)
            })
            .await
            .map_err(|_| anyhow::anyhow!("LAN replica unreachable"))?;
        }

        use iroh::endpoint::{ConnectError, ConnectingError};
        let first = self.endpoint.connect(addr.clone(), DROPDRAWER_ALPN).await;
        let timed_out = matches!(
            &first,
            Err(ConnectError::Connection {
                source: ConnectionError::TimedOut,
                ..
            }) | Err(ConnectError::Connecting {
                source: ConnectingError::ConnectionError {
                    source: ConnectionError::TimedOut,
                    ..
                },
                ..
            })
        );
        if !timed_out {
            return first.map_err(|e| anyhow::anyhow!("P2P connection: {e}"));
        }

        // The signaling snapshot may predate a network change on either peer.
        // Rediscover the same node and retry once, before a file token is used.
        self.endpoint.network_change().await;
        let lookup = async {
            let mut results = self.endpoint.address_lookup().ok()?.resolve(addr.id);
            while let Some(result) = results.next().await {
                if let Ok(Ok(item)) = result {
                    let fresh = item.into_endpoint_addr();
                    if fresh.id == addr.id && !fresh.addrs.is_empty() {
                        return Some(fresh);
                    }
                }
            }
            None
        };
        // Later hole-punch attempts must use the same refreshed address as the retry.
        if let Ok(Some(fresh)) = tokio::time::timeout(Duration::from_secs(3), lookup).await {
            *addr = fresh;
        }
        self.endpoint
            .connect(addr.clone(), DROPDRAWER_ALPN)
            .await
            .map_err(|e| anyhow::anyhow!("P2P connection after rediscovery: {e}"))
    }

    pub(crate) async fn receive_file(
        &self,
        transfer: &mut Transfer,
        req: DownloadFileReq,
    ) -> anyhow::Result<()> {
        let endpoint_id: EndpointId = req.remote_node_id.parse()?;
        let dest_path = req.dest_path;
        let mut transport_addrs = Vec::new();
        if let Some(r) = req.remote_relay_url.filter(|s| !s.is_empty())
            && let Ok(relay_url) = r.parse::<RelayUrl>()
        {
            transport_addrs.push(TransportAddr::Relay(relay_url));
        }
        for s in &req.remote_direct_addrs {
            if let Ok(sock) = s.parse::<SocketAddr>() {
                transport_addrs.push(TransportAddr::Ip(sock));
            }
        }

        let mut remote_addr = EndpointAddr::from_parts(endpoint_id, transport_addrs);
        let conn = tokio::select! {
            biased;
            _ = &mut transfer.cancel => return Err(Cancelled.into()),
            conn = self.connect_source(&mut remote_addr, req.replica_hash.is_some()) => conn?,
        };

        let progress = &mut transfer.progress;
        progress.path_kind = detect_path_kind(&conn);
        let mut probes = relay_probe::ProbeSchedule::default();
        let locked_path = dest_path.clone();
        let _destination = PartialLease::acquire(&self.partial_paths, &locked_path)
            .ok_or_else(|| anyhow::anyhow!("download destination is already in use"))?;
        let dir = partial_directory(&dest_path, &progress.item_id)?;
        let part_path = dir.join(part_path_for(&dest_path).file_name().unwrap());
        let adjacent = part_path_for(&dest_path);
        let old_owner = part_owner_path_for(&adjacent);
        let legacy = if adjacent.is_file() {
            adjacent.clone()
        } else {
            dest_path.with_extension("dropdrawer.part")
        };
        let mut partial_file = None;
        let receive = async {
            let (mut send, mut recv) = conn.open_bi().await?;

            let mut existing_offset = match tokio::fs::symlink_metadata(&part_path).await {
                Ok(meta) if meta.is_file() => meta.len(),
                Ok(_) => anyhow::bail!("invalid partial file"),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
                Err(e) => return Err(e.into()),
            };
            let legacy_lease = if existing_offset == 0
                && legacy != dest_path
                && legacy.is_file()
                && (legacy != adjacent || partial_belongs_to(&old_owner, &progress.item_id).await)
                && (legacy == adjacent || !req.skip_legacy_resume)
            {
                PartialLease::acquire(&self.partial_paths, &legacy)
            } else {
                None
            };
            let legacy_prefix = if legacy_lease.is_some()
                && tokio::fs::symlink_metadata(&legacy)
                    .await
                    .is_ok_and(|m| m.is_file())
            {
                compute_file_blake3(&legacy)
                    .await
                    .ok()
                    .map(|(size, hash)| LegacyPrefix { size, hash })
            } else {
                None
            };
            // Release the old name before connecting if no candidate survived inspection.
            let legacy_lease = legacy_lease.filter(|_| legacy_prefix.is_some());
            let req_header = PullRequestHeader {
                item_id: progress.item_id.clone(),
                token: req.transfer_token,
                offset: existing_offset,
                wants_receipt: true,
                legacy_prefix,
            };
            write_frame(&mut send, &serde_json::to_vec(&req_header)?).await?;
            send.finish()?;

            let resp_bytes = read_frame(&mut recv)
                .await
                .map_err(|e| anyhow::anyhow!("waiting for P2P source: {e}"))?;
            let resp_header: PullResponseHeader = serde_json::from_slice(&resp_bytes)?;
            if !resp_header.ok {
                anyhow::bail!(
                    "remote peer rejected P2P pull: {}",
                    resp_header.error.unwrap_or_else(|| "unknown error".into())
                );
            }

            if let Some(expected) = &req.replica_hash {
                anyhow::ensure!(
                    expected == &resp_header.blake3_hash,
                    "replica content has changed"
                );
            }
            if resp_header.resumed_legacy {
                let prefix = req_header
                    .legacy_prefix
                    .as_ref()
                    .ok_or_else(|| anyhow::anyhow!("unexpected legacy resume offset"))?;
                // Both endpoints verified the old prefix against the requested source.
                // The leases keep another local transfer from moving either path.
                // The adjacent name might be a user file even when its bytes match.
                tokio::fs::copy(&legacy, &part_path).await?;
                existing_offset = prefix.size;
            }
            drop(legacy_lease);
            let total_bytes = resp_header.size;
            let mut offset = if existing_offset <= total_bytes {
                existing_offset
            } else {
                0
            };

            let file = partial_file.insert(if offset > 0 {
                let mut f = tokio::fs::OpenOptions::new()
                    .write(true)
                    .open(&part_path)
                    .await?;
                f.seek(std::io::SeekFrom::Start(offset)).await?;
                f
            } else {
                tokio::fs::File::create(&part_path).await?
            });

            let mut buf = vec![0u8; CHUNK_SIZE];
            let mut last_report = Instant::now();
            let mut bytes_since_report = 0u64;
            let report_interval = Duration::from_millis(200);
            progress.bytes_transferred = offset;
            progress.total_bytes = total_bytes;
            progress.path_kind = detect_path_kind(&conn);
            self.transfers.report(progress);
            let mut path_poll = tokio::time::interval_at(
                tokio::time::Instant::now() + report_interval,
                report_interval,
            );

            loop {
                let read = tokio::select! {
                    biased;
                    // A route can change while the receive stream is waiting for data.
                    _ = path_poll.tick() => {
                        let path = detect_path_kind(&conn);
                        if req.replica_hash.is_none() {
                            probes.poll(path, Instant::now(), || {
                                self.relay_probe.try_start(&conn, &remote_addr)
                            });
                        }
                        if path != progress.path_kind {
                            progress.path_kind = path;
                            progress.bytes_transferred = offset;
                            self.transfers.report(progress);
                        }
                        continue;
                    }
                    // QUIC's read future is cancel-safe.
                    read = recv.read(&mut buf) => read,
                };

                match read.map_err(|e| anyhow::anyhow!("receiving P2P file: {e}"))? {
                    Some(n) if n > 0 => {
                        anyhow::ensure!(
                            offset + n as u64 <= total_bytes,
                            "peer sent more data than the announced {total_bytes} bytes"
                        );
                        file.write_all(&buf[..n]).await?;
                        offset += n as u64;
                        progress.bytes_transferred = offset;
                        crate::transfers::count_payload(progress, n as u64);
                        bytes_since_report += n as u64;

                        let elapsed = last_report.elapsed();
                        if elapsed >= report_interval {
                            progress.bytes_transferred = offset;
                            progress.speed_bps = (bytes_since_report as f64
                                / elapsed.as_secs_f64().max(0.001))
                                as u64;
                            self.transfers.report(progress);
                            last_report = Instant::now();
                            bytes_since_report = 0;
                        }
                    }
                    _ => break,
                }
            }

            let path = detect_path_kind(&conn);
            if path != P2pPathKind::Unknown {
                progress.path_kind = path;
            }
            Ok(resp_header)
        };
        let received = while_connected(&conn, &mut transfer.cancel, receive).await;
        // A Tokio file can still have a pending write when its read loop is cancelled.
        // Finish that write before reporting completion and allowing a retry.
        if let Some(mut file) = partial_file {
            let flush = file.flush().await;
            if received.is_ok() {
                flush?;
                // Surface delayed allocation errors before replacing the destination
                // or acknowledging delivery to the sender.
                file.sync_data().await?;
            }
        }
        if received.is_err() && matches!(part_path.try_exists(), Ok(false)) {
            let _ = tokio::fs::remove_file(dir.join("owner")).await;
            let _ = tokio::fs::remove_dir(&dir).await;
        }
        let resp_header = received?;
        let total_bytes = resp_header.size;

        // Verify BLAKE3 integrity on the completed file before renaming.
        let verify_path = part_path.clone();
        let verified = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
            let mut file = std::fs::File::open(verify_path)?;
            let stamp = FileStamp::read(&file)?;
            CachedDigest::compute(&mut file, stamp)
        })
        .await??;
        let (actual_size, actual_hash) = &verified.digest;
        if transfer.cancel.try_recv().is_ok() {
            conn.close(transfers::CANCEL_CODE.into(), b"transfer cancelled");
            return Err(Cancelled.into());
        }
        if matches!(conn.close_reason(), Some(ConnectionError::ApplicationClosed(reason))
            if reason.error_code == CANCEL_CODE.into())
        {
            return Err(Cancelled.into());
        }
        if *actual_size != total_bytes || *actual_hash != resp_header.blake3_hash {
            let _ = tokio::fs::remove_file(&part_path).await;
            anyhow::bail!(
                "BLAKE3 integrity mismatch (expected {} bytes / {}, got {} bytes / {})",
                total_bytes,
                resp_header.blake3_hash,
                actual_size,
                actual_hash
            );
        }

        let dest_path = if progress.item_id.starts_with("lan-") {
            tokio::task::spawn_blocking(move || lan::publish(&part_path, &dest_path)).await??
        } else {
            tokio::fs::rename(&part_path, &dest_path).await?;
            dest_path
        };
        let _ = tokio::fs::remove_file(dir.join("owner")).await;
        let _ = tokio::fs::remove_dir(&dir).await;
        if resp_header.supports_receipt {
            conn.close(DELIVERED_CODE.into(), b"file verified and saved");
        }
        progress.bytes_transferred = total_bytes;
        progress.speed_bps = 0;
        // Only publish files after the digest check and final rename succeeded.
        self.source.shared_files.insert(
            progress.item_id.clone(),
            SharedFileEntry {
                path: dest_path.clone(),
                digest: Arc::new(tokio::sync::Mutex::new(Some(verified))),
            },
        );
        progress.saved_path = Some(dest_path.to_string_lossy().to_string());
        Ok(())
    }
}
