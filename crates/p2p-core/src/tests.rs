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

fn patterned(len: usize, seed: u8) -> Vec<u8> {
    (0..len).map(|i| ((i % 251) as u8).wrapping_add(seed)).collect()
}

fn grant(sender: &Arc<P2pNode>, item: &str, token: &str) {
    sender.authorize_token(item.into(), token.into(), Utc::now() + chrono::Duration::minutes(1));
}

/// The partial a previous attempt left in the item's own directory.
fn seed_partial(dest: &Path, item: &str, bytes: &[u8]) -> PathBuf {
    let dir = partial_directory(dest, item).unwrap();
    let part = dir.join(part_path_for(dest).file_name().unwrap());
    std::fs::write(&part, bytes).unwrap();
    part
}

#[tokio::test]
async fn interrupted_download_resumes_from_its_partial_and_cleans_up() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let payload = patterned(700 * 1024, 3);
        let src = dir.path().join("src.bin");
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item".into(), &src).await.unwrap();

        let dest = dir.path().join("out").join("movie.bin");
        let part = seed_partial(&dest, "item", &payload[..300 * 1024]);
        grant(&sender, "item", "t");
        let done = pull(&receiver, &sender, "item", "t", &dest).await.unwrap();
        assert_eq!(done.bytes_transferred, payload.len() as u64);
        assert_eq!(std::fs::read(&dest).unwrap(), payload);
        // The partial and its directory go once the file is in place.
        assert!(!part.exists());
        assert!(!part.parent().unwrap().exists());
        assert_eq!(std::fs::read_dir(dest.parent().unwrap()).unwrap().count(), 1);

        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("resume must finish");
}

#[tokio::test]
async fn corrupted_partial_fails_verification_and_the_retry_starts_over() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let payload = patterned(500 * 1024, 9);
        let src = dir.path().join("src.bin");
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item".into(), &src).await.unwrap();

        // A partial whose bytes do not match the source: resuming from it
        // proves the partial was used, and the digest check must catch it.
        let dest = dir.path().join("doc.bin");
        let part = seed_partial(&dest, "item", &vec![0xEE; 200 * 1024]);
        grant(&sender, "item", "first");
        let err = pull(&receiver, &sender, "item", "first", &dest)
            .await
            .unwrap_err();
        assert!(err.to_string().contains("integrity mismatch"), "{err}");
        assert!(!dest.exists(), "a file that failed verification is never moved into place");
        assert!(!part.exists(), "the bad partial is discarded");

        grant(&sender, "item", "second");
        pull(&receiver, &sender, "item", "second", &dest).await.unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), payload);

        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("retry must finish");
}

#[tokio::test]
async fn adjacent_partial_resumes_only_when_the_source_confirms_its_prefix() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let payload = patterned(600 * 1024, 17);
        let src = dir.path().join("src.bin");
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item".into(), &src).await.unwrap();

        for (name, prefix) in [
            ("good.bin", payload[..250 * 1024].to_vec()),
            ("bad.bin", vec![0x11; 250 * 1024]),
        ] {
            let dest = dir.path().join(name);
            let adjacent = part_path_for(&dest);
            let owner = part_owner_path_for(&adjacent);
            std::fs::write(&adjacent, &prefix).unwrap();
            std::fs::write(&owner, "item").unwrap();

            grant(&sender, "item", name);
            pull(&receiver, &sender, "item", name, &dest).await.unwrap();
            assert_eq!(std::fs::read(&dest).unwrap(), payload, "{name}");
            // The adjacent name could be a user file: it is copied, never moved.
            assert_eq!(std::fs::read(&adjacent).unwrap(), prefix, "{name}");
            assert_eq!(std::fs::read_to_string(&owner).unwrap(), "item", "{name}");
        }

        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("adjacent resume must finish");
}

#[tokio::test]
async fn sender_reports_success_only_after_the_delivery_receipt() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let payload = patterned(400 * 1024, 1);
        let src = dir.path().join("src.bin");
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item".into(), &src).await.unwrap();
        grant(&sender, "item", "t");

        let dest = dir.path().join("got.bin");
        pull(&receiver, &sender, "item", "t", &dest).await.unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), payload);

        let receiver_id = receiver.node_info().node_id;
        let mut finished = None;
        for _ in 0..100 {
            finished = sender
                .drain_events()
                .into_iter()
                .find(|e| e.item_id == "item" && e.finished);
            if finished.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let event = finished.expect("the sender reports the finished transfer");
        assert_eq!(event.error, None);
        assert!(!event.cancelled);
        assert_eq!(event.bytes_transferred, payload.len() as u64);
        assert_eq!(event.sending_to.as_deref(), Some(receiver_id.as_str()));

        sender.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("receipt test must finish");
}

#[tokio::test]
#[ignore = "release stress test: sends 10 GiB, then resumes a 50 GiB sparse file"]
async fn large_file_and_64_bit_resume() {
    use std::io::{Seek, SeekFrom, Write};

    let dir = TempDir::new().unwrap();
    let sender = lan_node(dir.path(), "sender").await;
    let receiver = lan_node(dir.path(), "receiver").await;
    for (size, offset) in [
        (10_u64 << 30, 0),
        (50_u64 << 30, (50_u64 << 30) - 16_777_219),
    ] {
        let src = dir.path().join("source.bin");
        let dest = dir.path().join("received.bin");
        let mut file = std::fs::File::create(&src).unwrap();
        file.set_len(size).unwrap();
        file.seek(SeekFrom::Start(offset)).unwrap();
        file.write_all(b"start of payload").unwrap();
        file.seek(SeekFrom::End(-4)).unwrap();
        file.write_all(b"tail").unwrap();
        drop(file);
        if offset > 0 {
            let part = seed_partial(&dest, "large", &[]);
            std::fs::File::options()
                .write(true)
                .open(part)
                .unwrap()
                .set_len(offset)
                .unwrap();
        }
        sender.register_file("large".into(), &src).await.unwrap();
        let token = Uuid::new_v4().to_string();
        grant(&sender, "large", &token);
        let done = tokio::time::timeout(
            Duration::from_secs(900),
            pull(&receiver, &sender, "large", &token, &dest),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(done.bytes_transferred, size);
        assert_eq!(done.direct_bytes, size - offset);
        assert_eq!(std::fs::metadata(&dest).unwrap().len(), size);
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                if let Some(end) = sender.drain_events().into_iter().find(|e| e.finished) {
                    assert!(!end.cancelled && end.error.is_none(), "{end:?}");
                    assert_eq!(end.bytes_transferred, size);
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("missing delivery receipt");
        eprintln!("Verified {size} bytes with {offset} bytes resumed");
        std::fs::remove_file(dest).unwrap();
    }
    sender.shutdown().await;
    receiver.shutdown().await;
}

#[tokio::test]
async fn peer_restart_resumes_without_replacing_the_previous_copy_on_failure() {
    tokio::time::timeout(Duration::from_secs(45), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let receiver = lan_node(dir.path(), "receiver").await;
        let src = dir.path().join("src.bin");
        let dest = dir.path().join("dest.bin");
        std::fs::File::create(&src)
            .unwrap()
            .set_len(16 << 20)
            .unwrap();
        std::fs::write(&dest, b"previous").unwrap();
        let file = sender.register_file("item".into(), &src).await.unwrap();
        let part = seed_partial(&dest, "item", &[]);
        grant(&sender, "item", "first");
        let disconnect = async {
            while std::fs::metadata(&part).unwrap().len() == 0 {
                tokio::task::yield_now().await;
            }
            sender.shutdown().await;
        };
        let (first, ()) =
            tokio::join!(pull(&receiver, &sender, "item", "first", &dest), disconnect);
        assert!(first.is_err());
        assert_eq!(std::fs::read(&dest).unwrap(), b"previous");
        let offset = std::fs::metadata(&part).unwrap().len();
        assert!(offset > 0 && offset < file.size);
        let end = receiver
            .drain_events()
            .into_iter()
            .find(|e| e.finished)
            .unwrap();
        assert!(end.error.is_some() && !end.cancelled && end.saved_path.is_none());

        let restarted = lan_node(dir.path(), "sender").await;
        assert_eq!(restarted.node_info().node_id, sender.node_info().node_id);
        restarted.register_file("item".into(), &src).await.unwrap();
        grant(&restarted, "item", "retry");
        let done = pull(&receiver, &restarted, "item", "retry", &dest)
            .await
            .unwrap();
        assert_eq!(done.direct_bytes, file.size - offset);
        assert_eq!(
            compute_file_blake3(&dest).await.unwrap(),
            (file.size, file.blake3_hash)
        );
        assert!(!part.exists());
        restarted.shutdown().await;
        receiver.shutdown().await;
    })
    .await
    .expect("interrupted download and retry must finish");
}

#[tokio::test]
async fn simultaneous_receivers_have_independent_receipts() {
    tokio::time::timeout(Duration::from_secs(30), async {
        let dir = TempDir::new().unwrap();
        let sender = lan_node(dir.path(), "sender").await;
        let a = lan_node(dir.path(), "a").await;
        let b = lan_node(dir.path(), "b").await;
        let src = dir.path().join("src");
        let payload = patterned(1024 * 1024, 7);
        std::fs::write(&src, &payload).unwrap();
        sender.register_file("item".into(), &src).await.unwrap();
        grant(&sender, "item", "first");
        grant(&sender, "item", "second");
        let dest = dir.path().join("out");
        // Simulate a destination that becomes unavailable at the final rename.
        let blocked = dir.path().join("blocked");
        std::fs::create_dir(&blocked).unwrap();
        std::fs::write(blocked.join("keep"), b"previous").unwrap();
        let (ok, failed) = tokio::join!(
            pull(&a, &sender, "item", "first", &dest),
            pull(&b, &sender, "item", "second", &blocked),
        );
        ok.unwrap();
        assert!(failed.is_err());
        assert_eq!(std::fs::read(&dest).unwrap(), payload);
        assert_eq!(std::fs::read(blocked.join("keep")).unwrap(), b"previous");
        let mut finished = Vec::new();
        while finished.len() < 2 {
            finished.extend(sender.drain_events().into_iter().filter(|e| e.finished));
            tokio::task::yield_now().await;
        }
        for (peer, success) in [(a, true), (b, false)] {
            let id = peer.node_info().node_id;
            let end = finished
                .iter()
                .find(|e| e.sending_to.as_ref() == Some(&id))
                .unwrap();
            assert!(!end.cancelled);
            assert_eq!(end.error.is_none(), success);
            peer.shutdown().await;
        }
        sender.shutdown().await;
    })
    .await
    .expect("the sender must receive both terminal events");
}

#[tokio::test]
#[ignore = "requires a disposable volume with less than 32 MiB free in TEST_SMALL_VOLUME"]
async fn full_disk_preserves_destination_and_partial() {
    let source = TempDir::new().unwrap();
    let inbox = TempDir::new_in(std::env::var_os("TEST_SMALL_VOLUME").unwrap()).unwrap();
    let sender = lan_node(source.path(), "sender").await;
    let receiver = lan_node(source.path(), "receiver").await;
    let src = source.path().join("source");
    let dest = inbox.path().join("dest");
    std::fs::File::create(&src)
        .unwrap()
        .set_len(32 << 20)
        .unwrap();
    std::fs::write(&dest, b"previous").unwrap();
    let info = sender.register_file("item".into(), &src).await.unwrap();
    let part = seed_partial(&dest, "item", &[]);
    grant(&sender, "item", "full");
    let err = pull(&receiver, &sender, "item", "full", &dest)
        .await
        .unwrap_err();
    assert_eq!(
        err.downcast_ref::<std::io::Error>().unwrap().kind(),
        std::io::ErrorKind::StorageFull
    );
    assert_eq!(std::fs::read(&dest).unwrap(), b"previous");
    let offset = std::fs::metadata(&part).unwrap().len();
    assert!(offset > 0 && offset < info.size);
    let end = receiver
        .drain_events()
        .into_iter()
        .find(|e| e.finished)
        .unwrap();
    assert!(end.error.is_some() && end.saved_path.is_none());
    sender.shutdown().await;
    receiver.shutdown().await;
}

#[cfg(target_os = "macos")]
#[tokio::test]
#[ignore = "creates and verifies 10000 files using the macOS folder transfer format"]
async fn large_folder_archive_round_trip() {
    use std::process::Command;
    let dir = TempDir::new().unwrap();
    let sender = lan_node(dir.path(), "sender").await;
    let receiver = lan_node(dir.path(), "receiver").await;
    let folder = dir.path().join("folder");
    std::fs::create_dir(&folder).unwrap();
    for i in 0..10_000_u32 {
        std::fs::write(folder.join(format!("{i}.txt")), i.to_le_bytes()).unwrap();
    }
    let archive = dir.path().join("src.zip");
    assert!(
        Command::new("/usr/bin/ditto")
            .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
            .arg(&folder)
            .arg(&archive)
            .status()
            .unwrap()
            .success()
    );
    sender
        .register_file("folder".into(), &archive)
        .await
        .unwrap();
    grant(&sender, "folder", "archive");
    let dest = dir.path().join("dest.zip");
    pull(&receiver, &sender, "folder", "archive", &dest)
        .await
        .unwrap();
    let out = dir.path().join("out");
    assert!(
        Command::new("/usr/bin/ditto")
            .args(["-x", "-k"])
            .arg(dest)
            .arg(&out)
            .status()
            .unwrap()
            .success()
    );
    for i in 0..10_000_u32 {
        assert_eq!(
            std::fs::read(out.join(format!("folder/{i}.txt"))).unwrap(),
            i.to_le_bytes()
        );
    }
    sender.shutdown().await;
    receiver.shutdown().await;
}

/// Two long-lived nodes, alternating directions. Each iteration needs a fresh
/// connection, a new grant and a confirmed receipt for the exact payload.
#[tokio::test]
#[ignore = "sustained transfer test; set DROPDRAWER_SOAK_SECONDS for a longer run"]
async fn alternating_transfer_soak() {
    let duration = Duration::from_secs(
        std::env::var("DROPDRAWER_SOAK_SECONDS")
            .map(|s| s.parse::<u64>().expect("integer duration"))
            .unwrap_or(600),
    );
    assert!(!duration.is_zero());
    let dir = TempDir::new().unwrap();
    let a = lan_node(dir.path(), "a").await;
    let b = lan_node(dir.path(), "b").await;
    let src = dir.path().join("source");
    let dest = dir.path().join("received");
    let started = Instant::now();
    let mut count = 0u64;
    let mut bytes = 0u64;
    let mut next_report = Duration::ZERO;
    while started.elapsed() < duration {
        let (sender, receiver) = if count % 2 == 0 { (&a, &b) } else { (&b, &a) };
        let payload = patterned(
            [0, 71, 16384, CHUNK_SIZE + 1][count as usize % 4],
            count as u8,
        );
        std::fs::write(&src, &payload).unwrap();
        let token = Uuid::new_v4().to_string();
        tokio::time::timeout(Duration::from_secs(45), async {
            sender.register_file("item".into(), &src).await.unwrap();
            grant(sender, "item", &token);
            let done = pull(receiver, sender, "item", &token, &dest).await.unwrap();
            assert_eq!(done.direct_bytes, payload.len() as u64);
            assert_eq!(std::fs::read(&dest).unwrap(), payload);
            for node in [receiver, sender] {
                loop {
                    let mut finished = node.drain_events().into_iter().filter(|e| e.finished);
                    if let Some(event) = finished.next() {
                        assert!(finished.next().is_none());
                        assert_eq!(event.error, None);
                        assert!(!event.cancelled);
                        assert_eq!(event.bytes_transferred, done.total_bytes);
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                node.unregister_file("item");
            }
        })
        .await
        .expect("each transfer and its receipt must finish");
        count += 1;
        bytes += payload.len() as u64;
        if started.elapsed() >= next_report {
            eprintln!(
                "elapsed={} transfers={count} bytes={bytes}",
                started.elapsed().as_secs()
            );
            next_report += Duration::from_secs(30);
        }
        let remaining = duration.saturating_sub(started.elapsed());
        tokio::time::sleep(Duration::from_millis(100).min(remaining)).await;
    }
    a.shutdown().await;
    b.shutdown().await;
    eprintln!(
        "complete elapsed={} transfers={count} bytes={bytes}",
        started.elapsed().as_secs()
    );
}

#[test]
fn path_migration_keeps_the_last_sample_for_payload_accounting() {
    use crate::transfers::{count_payload, record_path};
    use P2pPathKind::{Direct, Relay, Unknown};

    let mut transfer = Arc::new(Transfers::default()).begin("item".into(), None);
    let progress = &mut transfer.progress;
    assert!(!record_path(progress, Unknown));
    assert_eq!(progress.path_kind, Unknown);
    assert!(record_path(progress, Relay));
    count_payload(progress, 7);
    assert!(!record_path(progress, Unknown));
    count_payload(progress, 11);
    assert!(record_path(progress, Direct));
    count_payload(progress, 13);
    assert_eq!((progress.relay_bytes, progress.direct_bytes), (18, 13));
}
