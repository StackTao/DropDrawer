//! No-account LAN sharing between two local nodes: the sender offers, the
//! receiver confirms, and only then are the files pulled and verified.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use dropdrawer_p2p::{LanOffer, LanPeer, LanSendOutcome, LanVisibility, P2pConfig, P2pNode};
use tempfile::TempDir;

async fn node(dir: &Path) -> Arc<P2pNode> {
    P2pNode::start(
        P2pConfig {
            data_dir: dir.to_string_lossy().to_string(),
            custom_relay_url: None,
            disable_relay: true,
            log_dir: None,
        },
        true,
    )
    .await
    .unwrap()
}

fn peer_of(node: &P2pNode) -> LanPeer {
    let info = node.node_info();
    LanPeer {
        node_id: info.node_id,
        name: "Receiver".into(),
        addrs: info.direct_addrs,
    }
}

async fn next_offer(node: &P2pNode) -> LanOffer {
    for _ in 0..200 {
        if let Some(offer) = node.lan_offers().into_iter().next() {
            return offer;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("no offer arrived");
}

async fn wait_for(path: &Path, len: usize) -> Vec<u8> {
    for _ in 0..500 {
        if let Ok(bytes) = tokio::fs::read(path).await
            && bytes.len() == len
        {
            return bytes;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("{} never arrived", path.display());
}

#[tokio::test]
async fn an_accepted_offer_is_pulled_and_verified() {
    let (dir_a, dir_b, inbox) = (
        TempDir::new().unwrap(),
        TempDir::new().unwrap(),
        TempDir::new().unwrap(),
    );
    let (sender, receiver) = (node(dir_a.path()).await, node(dir_b.path()).await);
    receiver.set_lan_visibility(LanVisibility::Everyone);
    let payload: Vec<u8> = (0..700_000).map(|i| (i % 253) as u8).collect();
    let file = dir_a.path().join("photo.jpg");
    tokio::fs::write(&file, &payload).await.unwrap();

    let send = {
        let (sender, peer) = (sender.clone(), peer_of(&receiver));
        tokio::spawn(async move {
            sender
                .lan_send(peer, "Alice's Mac".into(), vec![file])
                .await
        })
    };
    let offer = next_offer(&receiver).await;
    assert_eq!(offer.sender_name, "Alice's Mac");
    assert_eq!(offer.from_node_id, sender.node_info().node_id);
    assert_eq!(
        (offer.files[0].name.as_str(), offer.files[0].size),
        ("photo.jpg", payload.len() as u64)
    );
    assert_eq!(
        offer.files[0].blake3,
        blake3::hash(&payload).to_hex().to_string()
    );

    receiver
        .lan_respond(&offer.offer_id, Some(inbox.path().to_path_buf()))
        .unwrap();
    assert_eq!(send.await.unwrap().unwrap(), LanSendOutcome::Accepted);
    assert_eq!(
        wait_for(&inbox.path().join("photo.jpg"), payload.len()).await,
        payload
    );
    assert!(receiver.lan_offers().is_empty());
}

#[tokio::test]
async fn a_declined_offer_transfers_nothing() {
    let (dir_a, dir_b) = (TempDir::new().unwrap(), TempDir::new().unwrap());
    let (sender, receiver) = (node(dir_a.path()).await, node(dir_b.path()).await);
    receiver.set_lan_visibility(LanVisibility::Everyone);
    let file = dir_a.path().join("notes.txt");
    tokio::fs::write(&file, b"hello").await.unwrap();

    let send = {
        let (sender, peer) = (sender.clone(), peer_of(&receiver));
        tokio::spawn(async move { sender.lan_send(peer, "Mac".into(), vec![file]).await })
    };
    let offer = next_offer(&receiver).await;
    receiver.lan_respond(&offer.offer_id, None).unwrap();
    assert_eq!(send.await.unwrap().unwrap(), LanSendOutcome::Declined);
    assert!(
        receiver.lan_respond(&offer.offer_id, None).is_err(),
        "an answered offer is gone"
    );
}

#[tokio::test]
async fn a_hidden_device_refuses_offers() {
    let (dir_a, dir_b) = (TempDir::new().unwrap(), TempDir::new().unwrap());
    let (sender, receiver) = (node(dir_a.path()).await, node(dir_b.path()).await);
    let file = dir_a.path().join("a.bin");
    tokio::fs::write(&file, b"data").await.unwrap();
    let outcome = tokio::time::timeout(
        Duration::from_secs(10),
        sender.lan_send(peer_of(&receiver), "Mac".into(), vec![file]),
    )
    .await
    .expect("a hidden device answers promptly");
    assert_eq!(outcome.unwrap(), LanSendOutcome::Declined);
    assert!(receiver.lan_offers().is_empty());
}

#[tokio::test]
async fn offered_names_cannot_escape_the_inbox() {
    for (raw, safe) in [
        ("../../etc/passwd", "passwd"),
        ("..\\win.ini", "win.ini"),
        ("..", "file"),
        ("", "file"),
        ("a\u{0}b.txt", "ab.txt"),
    ] {
        assert_eq!(dropdrawer_p2p::lan_safe_file_name(raw), safe, "{raw:?}");
    }
}

/// Needs multicast on the test machine, which CI runners may not allow.
#[tokio::test]
#[ignore = "needs LAN multicast"]
async fn visible_devices_are_found_over_mdns() {
    let (dir_a, dir_b) = (TempDir::new().unwrap(), TempDir::new().unwrap());
    let (a, b) = (node(dir_a.path()).await, node(dir_b.path()).await);
    b.set_lan_visibility(LanVisibility::Everyone);
    a.lan_start_discovery("Mac".into()).unwrap();
    b.lan_start_discovery("Phone".into()).unwrap();
    let wanted = b.node_info().node_id;
    for _ in 0..150 {
        if let Some(peer) = a.lan_peers().into_iter().find(|p| p.node_id == wanted) {
            assert_eq!(peer.name, "Phone");
            assert!(!peer.addrs.is_empty());
            assert!(
                b.lan_peers()
                    .iter()
                    .all(|p| p.node_id != a.node_info().node_id),
                "a hidden device is not announced"
            );
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("the visible device was not found");
}
