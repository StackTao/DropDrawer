//! Finds nearby DropDrawer devices over mDNS (`_dropdrawer._udp.local.`).
//!
//! Every device with LAN sharing on browses; only a device that is visible
//! advertises itself. The TXT record carries the iroh endpoint id (`id`), the
//! device name (`n`) and the protocol version (`v`); addresses and port come
//! from the record itself. iOS speaks the same records through Bonjour in
//! Swift, so this module is not built there.

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use dashmap::DashMap;
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};

use crate::lan::LanPeer;

pub const SERVICE_TYPE: &str = "_dropdrawer._udp.local.";
const MAX_PEERS: usize = 64;

pub(crate) struct LanDiscovery {
    daemon: ServiceDaemon,
    node_id: String,
    name: String,
    port: u16,
    advertised: Mutex<Option<String>>,
    peers: Arc<DashMap<String, LanPeer>>,
    task: tokio::task::JoinHandle<()>,
}

impl LanDiscovery {
    pub(crate) fn start(node_id: String, name: String, port: u16) -> anyhow::Result<Self> {
        let daemon = ServiceDaemon::new()?;
        let events = daemon.browse(SERVICE_TYPE)?;
        let peers: Arc<DashMap<String, LanPeer>> = Arc::default();
        let (own, found) = (node_id.clone(), peers.clone());
        let task = tokio::spawn(async move {
            while let Ok(event) = events.recv_async().await {
                match event {
                    ServiceEvent::ServiceResolved(info) => {
                        let Some(id) = info.get_property_val_str("id").map(str::to_string) else {
                            continue;
                        };
                        if id == own
                            || (found.len() >= MAX_PEERS
                                && !found.contains_key(info.get_fullname()))
                        {
                            continue;
                        }
                        let name = info.get_property_val_str("n").unwrap_or_default();
                        let port = info.get_port();
                        let addrs = info
                            .get_addresses()
                            .iter()
                            .map(|ip| SocketAddr::new(ip.to_ip_addr(), port).to_string())
                            .collect();
                        found.insert(
                            info.get_fullname().to_string(),
                            LanPeer {
                                node_id: id,
                                name: name.chars().take(64).collect(),
                                addrs,
                            },
                        );
                    }
                    ServiceEvent::ServiceRemoved(_, fullname) => {
                        found.remove(&fullname);
                    }
                    _ => {}
                }
            }
        });
        Ok(Self {
            daemon,
            node_id,
            name,
            port,
            advertised: Mutex::new(None),
            peers,
            task,
        })
    }

    /// Nearby devices, one entry per device.
    pub(crate) fn peers(&self) -> Vec<LanPeer> {
        let mut peers: Vec<LanPeer> = self
            .peers
            .iter()
            .map(|entry| entry.value().clone())
            .collect();
        peers.sort_by(|a, b| a.name.cmp(&b.name).then(a.node_id.cmp(&b.node_id)));
        peers.dedup_by(|a, b| a.node_id == b.node_id);
        peers
    }

    /// Starts or stops answering for this device.
    pub(crate) fn advertise(&self, visible: bool) {
        let mut advertised = self.advertised.lock().unwrap_or_else(|e| e.into_inner());
        match (visible, advertised.as_ref()) {
            (true, None) => {
                let instance = self.node_id.chars().take(16).collect::<String>();
                let host = format!("dd-{instance}.local.");
                let properties = [
                    ("id", self.node_id.as_str()),
                    ("n", self.name.as_str()),
                    ("v", "1"),
                ];
                let info = ServiceInfo::new(
                    SERVICE_TYPE,
                    &instance,
                    &host,
                    "",
                    self.port,
                    &properties[..],
                )
                .map(ServiceInfo::enable_addr_auto);
                match info.and_then(|info| {
                    let fullname = info.get_fullname().to_string();
                    self.daemon.register(info).map(|()| fullname)
                }) {
                    Ok(fullname) => *advertised = Some(fullname),
                    Err(err) => tracing::warn!("cannot advertise on the LAN: {err}"),
                }
            }
            (false, Some(fullname)) => {
                let _ = self.daemon.unregister(fullname);
                *advertised = None;
            }
            _ => {}
        }
    }
}

impl Drop for LanDiscovery {
    fn drop(&mut self) {
        self.task.abort();
        if let Some(fullname) = self
            .advertised
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            let _ = self.daemon.unregister(&fullname);
        }
        let _ = self.daemon.shutdown();
    }
}
