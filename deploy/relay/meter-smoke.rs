//! Loopback-only smoke test built as a binary of the patched relay crate.
use std::{fs, net::Ipv4Addr, path::PathBuf, time::Duration};

use iroh_base::{RelayUrl, SecretKey};
use iroh_dns::dns::DnsResolver;
use iroh_relay::{
    client::ClientBuilder,
    protos::relay::{ClientToRelayMsg, Datagrams, RelayToClientMsg},
    server::{RelayConfig, Server, ServerConfig},
    tls::{CaTlsConfig, default_provider},
};
use n0_future::{SinkExt, StreamExt};

#[tokio::main(flavor = "current_thread")]
async fn main() {
    tokio::time::timeout(Duration::from_secs(40), exercise())
        .await
        .expect("relay smoke test timed out");
}

async fn exercise() {
    let usage = PathBuf::from(std::env::var_os("DROPDRAWER_RELAY_USAGE_DIR").unwrap());
    assert!(usage.read_dir().unwrap().next().is_none());
    let mut config = ServerConfig::default();
    config.relay = Some(RelayConfig::new((Ipv4Addr::LOCALHOST, 0)));
    let server = Server::spawn(config).await.unwrap();
    let addr = server.http_addr().unwrap();
    let url: RelayUrl = format!("http://{addr}").parse().unwrap();
    let tls = CaTlsConfig::default()
        .client_config(default_provider())
        .unwrap();
    let mut peers = Vec::new();
    for _ in 0..2 {
        let key = SecretKey::generate();
        let id = key.public();
        let mut client = ClientBuilder::new(url.clone(), key, DnsResolver::new())
            .tls_client_config(tls.clone())
            .connect()
            .await
            .unwrap();
        // Wait until each connection is registered before sending a datagram.
        client.send(ClientToRelayMsg::Ping([1; 8])).await.unwrap();
        assert_eq!(
            client.next().await.unwrap().unwrap(),
            RelayToClientMsg::Pong([1; 8])
        );
        peers.push((id, client));
    }
    for (src, dst, size) in [(0, 1, 1024), (1, 0, 63), (0, 1, 128)] {
        let datagrams = Datagrams::from(vec![7; size]);
        let dst_endpoint_id = peers[dst].0;
        peers[src]
            .1
            .send(ClientToRelayMsg::Datagrams {
                dst_endpoint_id,
                datagrams: datagrams.clone(),
            })
            .await
            .unwrap();
        assert_eq!(
            peers[dst].1.next().await.unwrap().unwrap(),
            RelayToClientMsg::Datagrams {
                remote_endpoint_id: peers[src].0,
                datagrams,
            }
        );
    }
    let nodes = [peers[0].0.to_string(), peers[1].0.to_string()];
    let now = time::OffsetDateTime::now_utc();
    let snapshot = usage.join(format!("{}-{:02}.json", now.year(), now.month() as u8));
    while !snapshot.is_file() {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let totals: serde_json::Value = serde_json::from_slice(&fs::read(snapshot).unwrap()).unwrap();
    assert_eq!(
        totals,
        serde_json::json!({(nodes[0].clone()): 1152, (nodes[1].clone()): 63})
    );
    fs::write(usage.join("test-nodes"), nodes.join("\n")).unwrap();
    drop(peers);
    server.shutdown().await.unwrap();
    assert!(std::net::TcpStream::connect(addr).is_err());
    println!("Verified 1152 and 63 bytes from separate relay nodes. Released {addr}.");
}
