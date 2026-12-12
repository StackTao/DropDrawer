use super::*;
use tempfile::TempDir;

#[tokio::test]
async fn either_peer_can_cancel_a_pull_and_retry() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let start = |name: &str| {
            P2pNode::start(
                P2pConfig {
                    data_dir: dir.path().join(name).display().to_string(),
                    custom_relay_url: None,
                    disable_relay: true,
                    log_dir: None,
                },
                true,
            )
        };
        let sender = start("sender").await.unwrap();
        let receiver = start("receiver").await.unwrap();
        let src = dir.path().join("source.bin");
        let dest = dir.path().join("received.bin");
        let part = partial_directory(&dest, "item")
            .unwrap()
            .join(part_path_for(&dest).file_name().unwrap());
        std::fs::File::create(&src)
            .unwrap()
            .set_len(32 * 1024 * 1024)
            .unwrap();
        let source = sender.register_file("item".into(), &src).await.unwrap();
        // Tokens are single-use: every retry gets a fresh one from the server.
        let pull = |transfer| {
            let token = Uuid::new_v4().to_string();
            sender.authorize_token(
                "item".into(),
                token.clone(),
                Utc::now() + chrono::Duration::minutes(1),
            );
            let info = sender.node_info();
            let dest = dest.clone();
            let receiver = receiver.clone();
            tokio::spawn(async move {
                receiver
                    .run_download(
                        transfer,
                        DownloadFileReq {
                            item_id: "item".into(),
                            remote_node_id: info.node_id,
                            remote_relay_url: info.relay_url,
                            remote_direct_addrs: info.direct_addrs,
                            replica_hash: None,
                            transfer_token: token,
                            dest_path: dest,
                            skip_legacy_resume: false,
                        },
                    )
                    .await
            })
        };

        // Cancellation is registered synchronously, even before connect runs.
        let first = receiver.transfers.begin("item".into(), None);
        receiver.transfers.cancel(&first.progress.transfer_id);
        assert!(pull(first).await.unwrap().unwrap_err().is::<Cancelled>());
        assert!(!part.exists());

        for cancel_at_sender in [true, false] {
            let previous = std::fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
            let handle = receiver.transfers.begin("item".into(), None);
            let download_id = handle.progress.transfer_id.clone();
            let download = pull(handle);
            let upload_id = loop {
                if let Some(event) = sender.drain_events().into_iter().find(|e| !e.finished) {
                    assert_eq!(event.sending_to, Some(receiver.node_info().node_id));
                    break event.transfer_id;
                }
                tokio::task::yield_now().await;
            };
            while !std::fs::metadata(&part).is_ok_and(|m| m.len() > previous) {
                tokio::task::yield_now().await;
            }
            if cancel_at_sender {
                sender.transfers.cancel(&upload_id);
            } else {
                receiver.transfers.cancel(&download_id);
            }
            assert!(download.await.unwrap().unwrap_err().is::<Cancelled>());
            assert!(
                receiver
                    .drain_events()
                    .iter()
                    .any(|e| e.transfer_id == download_id
                        && e.finished
                        && e.cancelled
                        && e.error.is_none())
            );
            loop {
                if let Some(end) = sender
                    .drain_events()
                    .into_iter()
                    .find(|e| e.finished && e.transfer_id == upload_id)
                {
                    assert!(end.cancelled && end.error.is_none(), "{end:?}");
                    break;
                }
                tokio::task::yield_now().await;
            }
            assert!(!dest.exists());
            assert!(std::fs::metadata(&part).unwrap().len() < source.size);
        }

        let complete = pull(receiver.transfers.begin("item".into(), None))
            .await
            .unwrap()
            .unwrap();
        assert!(complete.finished && !complete.cancelled);
        assert_eq!(
            compute_file_blake3(&dest).await.unwrap(),
            (source.size, source.blake3_hash)
        );
        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("cancelled transfers must terminate on both peers");
}

#[tokio::test]
async fn test_p2p_end_to_end_transfer_with_blake3_verification() {
    let dir_a = TempDir::new().unwrap();
    let dir_b = TempDir::new().unwrap();

    let node_a = P2pNode::start(
        P2pConfig {
            data_dir: dir_a.path().to_string_lossy().to_string(),
            custom_relay_url: None,
            disable_relay: true,
            log_dir: None,
        },
        true,
    )
    .await
    .unwrap();

    let node_b = P2pNode::start(
        P2pConfig {
            data_dir: dir_b.path().to_string_lossy().to_string(),
            custom_relay_url: None,
            disable_relay: true,
            log_dir: None,
        },
        true,
    )
    .await
    .unwrap();

    // Create a 1.5 MB test file on node A
    let src_file = dir_a.path().join("sample.bin");
    let payload: Vec<u8> = (0..(1500 * 1024)).map(|i| (i % 251) as u8).collect();
    tokio::fs::write(&src_file, &payload).await.unwrap();

    let info = node_a
        .register_file("item-42".to_string(), &src_file)
        .await
        .unwrap();
    assert_eq!(info.size, payload.len() as u64);

    let dest_file = dir_b.path().join("received.bin");
    let legacy = dest_file.with_extension("dropdrawer.part");
    for matches in [false, true] {
        let prefix = if matches {
            &payload[..65536]
        } else {
            b"another file"
        };
        tokio::fs::write(&legacy, prefix).await.unwrap();
        // Authorize a single-use pull token on node A.
        let token = format!("secret-transfer-token-{matches}");
        node_a.authorize_token(
            "item-42".to_string(),
            token.clone(),
            Utc::now() + chrono::Duration::minutes(5),
        );
        let info_a = node_a.node_info();
        let progress = node_b
            .download_file(
                "item-42".into(),
                info_a.node_id,
                info_a.relay_url,
                info_a.direct_addrs,
                token.clone(),
                dest_file.clone(),
            )
            .await
            .unwrap();
        assert!(progress.finished);
        assert_eq!(progress.total_bytes, payload.len() as u64);
        assert!(
            node_b
                .drain_events()
                .iter()
                .any(|e| !e.finished && e.path_kind == P2pPathKind::Direct)
        );
        assert_eq!(tokio::fs::read(&dest_file).await.unwrap(), payload);
        assert_eq!(tokio::fs::read(&legacy).await.unwrap(), prefix);
    }

    node_a.shutdown().await;
    let phone = lan_node(dir_a.path(), "phone").await;
    let copy = node_b.node_info();
    let expected = copy.ready_files["item-42"].clone();
    let phone_dest = dir_a.path().join("from-replica.bin");
    for valid in [false, true] {
        let token = Uuid::new_v4().to_string();
        node_b.authorize_token_for(
            "item-42".into(),
            token.clone(),
            Utc::now() + chrono::Duration::minutes(1),
            Some(phone.node_info().node_id),
        );
        let result = phone
            .run_download(
                phone.transfers.begin("item-42".into(), None),
                DownloadFileReq {
                    item_id: "item-42".into(),
                    remote_node_id: copy.node_id.clone(),
                    remote_direct_addrs: copy.direct_addrs.clone(),
                    remote_relay_url: None,
                    replica_hash: Some(if valid {
                        expected.clone()
                    } else {
                        "bad".into()
                    }),
                    dest_path: phone_dest.clone(),
                    transfer_token: token,
                    skip_legacy_resume: false,
                },
            )
            .await;
        if valid {
            assert_eq!(result.unwrap().path_kind, P2pPathKind::Direct);
            assert_eq!(tokio::fs::read(&phone_dest).await.unwrap(), payload);
        } else {
            assert!(
                result
                    .unwrap_err()
                    .to_string()
                    .contains("replica content has changed")
            );
            assert!(!phone_dest.exists());
        }
    }
    phone.shutdown().await;
    node_b.shutdown().await;
}

async fn lan_node(dir: &Path, name: &str) -> Arc<P2pNode> {
    P2pNode::start(
        P2pConfig {
            data_dir: dir.join(name).display().to_string(),
            custom_relay_url: None,
            disable_relay: true,
            log_dir: None,
        },
        true,
    )
    .await
    .unwrap()
}

async fn pull(
    receiver: &Arc<P2pNode>,
    sender: &Arc<P2pNode>,
    item_id: &str,
    token: &str,
    dest: &Path,
) -> anyhow::Result<P2pTransferProgress> {
    let info = sender.node_info();
    receiver
        .download_file(
            item_id.into(),
            info.node_id,
            info.relay_url,
            info.direct_addrs,
            token.into(),
            dest.to_path_buf(),
        )
        .await
}

#[tokio::test]
async fn tokens_are_single_use_bound_to_peer_and_tolerate_late_push() {
    tokio::time::timeout(Duration::from_secs(60), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let other = lan_node(dir.path(), "other").await;
        let src = dir.path().join("src.bin");
        std::fs::write(&src, vec![7u8; 300 * 1024]).unwrap();

        // Registration does not read the file; the first pull hashes it.
        let info = sender.register_file_deferred("item".into(), &src).unwrap();
        assert_eq!(info.size, 300 * 1024);
        assert!(info.blake3_hash.is_empty());

        // The pull may reach the source before the control server's token push.
        let late = {
            let sender = sender.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(500)).await;
                sender.authorize_token(
                    "item".into(),
                    "late".into(),
                    Utc::now() + chrono::Duration::minutes(1),
                );
            })
        };
        let dest = dir.path().join("a.bin");
        pull(&receiver, &sender, "item", "late", &dest).await.unwrap();
        late.await.unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), vec![7u8; 300 * 1024]);

        // A redeemed token cannot be replayed.
        let replay = pull(&receiver, &sender, "item", "late", &dir.path().join("b.bin")).await;
        assert!(replay.unwrap_err().to_string().contains("unauthorized"));

        // A token issued for one peer is useless to another.
        sender.authorize_token_for(
            "item".into(),
            "bound".into(),
            Utc::now() + chrono::Duration::minutes(1),
            Some(receiver.node_info().node_id),
        );
        let stolen = pull(&other, &sender, "item", "bound", &dir.path().join("c.bin")).await;
        assert!(stolen.unwrap_err().to_string().contains("unauthorized"));
        pull(&receiver, &sender, "item", "bound", &dir.path().join("d.bin"))
            .await
            .unwrap();

        // Expired tokens are rejected and pruned when new ones arrive.
        sender.authorize_token(
            "item".into(),
            "expired".into(),
            Utc::now() - chrono::Duration::seconds(1),
        );
        let expired = pull(&receiver, &sender, "item", "expired", &dir.path().join("e.bin")).await;
        assert!(expired.is_err());
        sender.authorize_token(
            "item".into(),
            "fresh".into(),
            Utc::now() + chrono::Duration::minutes(1),
        );
        assert!(!sender.source.authorized_tokens.contains_key("expired"));

        for node in [sender, receiver, other] {
            node.shutdown().await;
        }
    })
    .await
    .expect("token test must not hang");
}

#[tokio::test]
async fn partial_left_by_a_same_named_item_is_not_resumed() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let src = dir.path().join("src.bin");
        let payload: Vec<u8> = (0..(400 * 1024)).map(|i| (i % 253) as u8).collect();
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item-b".into(), &src).await.unwrap();

        let dest = dir.path().join("photo.png");
        let part = part_path_for(&dest);
        let owner = part_owner_path_for(&part);
        std::fs::write(&part, vec![0xAAu8; 100 * 1024]).unwrap();
        std::fs::write(&owner, "item-a").unwrap();

        sender.authorize_token(
            "item-b".into(),
            "t".into(),
            Utc::now() + chrono::Duration::minutes(1),
        );
        pull(&receiver, &sender, "item-b", "t", &dest).await.unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), payload);
        // Adjacent names can be ordinary user files. Never overwrite or remove them.
        assert_eq!(std::fs::read(&part).unwrap(), vec![0xAAu8; 100 * 1024]);
        assert_eq!(std::fs::read_to_string(&owner).unwrap(), "item-a");

        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("transfer must finish");
}

#[tokio::test]
async fn edited_source_uses_its_current_digest() {
    let dir = TempDir::new().unwrap();
    let node = lan_node(dir.path(), "sender").await;
    let path = dir.path().join("draft.txt");
    std::fs::write(&path, b"draft 1").unwrap();
    node.register_file("item".into(), &path).await.unwrap();
    std::fs::write(&path, b"draft 2").unwrap();
    assert_eq!(
        node.ensure_hashed("item").await.unwrap(),
        compute_file_blake3(&path).await.unwrap()
    );
    node.shutdown().await;
}

#[test]
fn require_delivery_confirmation() {
    assert!(confirm_sent(Ok(None)).is_ok());
    assert!(
        confirm_sent(Ok(Some(CANCEL_CODE.into())))
            .unwrap_err()
            .is::<Cancelled>()
    );
    assert!(confirm_sent(Ok(Some(7u32.into()))).is_err());
    assert!(
        confirm_sent(Err(StoppedError::ConnectionLost(ConnectionError::TimedOut))).is_err()
    );
}

#[test]
fn part_path_distinguishes_same_stem_different_extensions() {
    let dir = Path::new("/tmp/dropdrawer");
    let a = part_path_for(&dir.join("photo.png"));
    let b = part_path_for(&dir.join("photo.jpg"));
    assert_ne!(a, b);
    assert_eq!(a, dir.join("photo.png.dropdrawer.part"));
    assert_eq!(b, dir.join("photo.jpg.dropdrawer.part"));
}

#[test]
fn transfers_preserve_terminal_events_under_queue_pressure() {
    let transfers = Arc::new(Transfers::default());
    let mut t0 = transfers.begin("done-item".into(), None);
    t0.finish(&Ok(()));
    let done_id = t0.progress.transfer_id.clone();

    for i in 0..300 {
        let t = transfers.begin(format!("live-{i}"), None);
        transfers.report(&t.progress);
    }

    for i in 0..1100 {
        transfers.begin(format!("done-{i}"), None).finish(&Ok(()));
    }
    let drained = transfers.drain();
    assert_eq!(drained.iter().filter(|e| e.finished).count(), 1101);
    assert!(
        drained
            .iter()
            .any(|e| e.transfer_id == done_id && e.finished),
        "terminal event must not be evicted by live progress updates"
    );
}
