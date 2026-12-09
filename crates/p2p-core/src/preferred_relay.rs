use std::time::Duration;

use iroh::{
    Endpoint, RelayMap, RelayUrl, Watcher,
    endpoint::{RelayMode, presets},
};
use tokio::{
    sync::RwLock,
    time::{sleep, timeout},
};

// Watch the specific relay: the previous home can still be online during a switch.
async fn wait_for(endpoint: &Endpoint, url: &RelayUrl, connected: bool) {
    let mut status = endpoint.home_relay_status();
    while status
        .get()
        .iter()
        .any(|r| r.url() == url && r.is_connected())
        != connected
    {
        if status.updated().await.is_err() {
            // The enclosing task is cancelled by Endpoint::closed().
            return std::future::pending().await;
        }
    }
}

// Check an actual relay handshake without changing the live node's home,
// publishing its identity again or displacing its existing relay connection.
async fn reachable(url: &RelayUrl, grace: Duration) -> bool {
    let Ok(probe) = Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .relay_mode(RelayMode::Custom(url.clone().into()))
        .bind()
        .await
    else {
        return false;
    };
    let ready = timeout(grace, probe.online()).await.is_ok()
        && timeout(Duration::from_secs(2), wait_for(&probe, url, false))
            .await
            .is_err();
    probe.close().await;
    ready
}

pub(super) async fn monitor(
    endpoint: &Endpoint,
    preferred: &RelayUrl,
    public: RelayMap,
    activity: &RwLock<()>,
    grace: Duration,
    retry: Duration,
) {
    let preferred_map = RelayMap::from(preferred.clone());
    let mut delay = retry;
    loop {
        if timeout(grace, wait_for(endpoint, preferred, true))
            .await
            .is_ok()
        {
            tracing::info!("preferred P2P relay connected");
            wait_for(endpoint, preferred, false).await;
            continue;
        }
        // Avoid logging raw relay errors, which may contain private URLs.
        let status = endpoint.home_relay_status().get();
        let reason = match status.iter().find(|r| r.url() == preferred) {
            Some(r) if r.auth_denied_reason().is_some() => "authentication denied",
            Some(r) if r.last_error().is_some() => "connection failed",
            _ => "connection deadline exceeded",
        };
        tracing::warn!(
            reason,
            "preferred P2P relay unavailable; switching to public relays"
        );
        for url in public.urls::<Vec<_>>() {
            if let Some(config) = public.get(&url) {
                endpoint.insert_relay(url, config).await;
            }
        }
        if !public.contains(preferred) {
            endpoint.remove_relay(preferred).await;
        }
        loop {
            sleep(delay).await;
            if activity.try_write().is_err() {
                delay = retry;
                continue;
            }
            if !reachable(preferred, grace).await {
                delay = (delay * 2).min(Duration::from_secs(300));
                continue;
            }
            delay = retry;
            // A transfer may have started during the probe. Never queue a writer
            // behind it, since that would also block other incoming transfers.
            let Ok(_idle) = activity.try_write() else {
                continue;
            };
            if let Some(config) = preferred_map.get(preferred) {
                endpoint.insert_relay(preferred.clone(), config).await;
            }
            for url in public.urls::<Vec<_>>() {
                if &url != preferred {
                    endpoint.remove_relay(&url).await;
                }
            }
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn failed_retry_keeps_fallback_and_identity() {
        let preferred: RelayUrl = "http://127.0.0.1:1".parse().unwrap();
        let fallback: RelayUrl = "http://127.0.0.1:2".parse().unwrap();
        let endpoint = Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Custom(preferred.clone().into()))
            .bind()
            .await
            .unwrap();
        let id = endpoint.id();
        let public = RelayMap::from(fallback.clone());
        let activity = RwLock::new(());
        let interval = Duration::from_millis(50);
        tokio::select! {
            _ = monitor(&endpoint, &preferred, public, &activity, interval, interval) => panic!("monitor stopped"),
            _ = sleep(Duration::from_millis(500)) => {}
        }
        assert!(endpoint.remove_relay(&preferred).await.is_none());
        assert!(endpoint.remove_relay(&fallback).await.is_some());
        assert_eq!(endpoint.id(), id);
        endpoint.close().await;
    }

    // Move this test node to the fallback to simulate losing the preferred home.
    // As in production, keep at least one relay configured throughout.
    // No file is sent and neither relay needs to be restarted.
    #[tokio::test]
    #[ignore = "requires two reachable Iroh relays in TEST_PREFERRED_RELAY and TEST_PUBLIC_RELAY"]
    async fn live_recovery_waits_for_idle_and_repeats() {
        let preferred: RelayUrl = std::env::var("TEST_PREFERRED_RELAY")
            .unwrap()
            .parse()
            .unwrap();
        let fallback: RelayUrl = std::env::var("TEST_PUBLIC_RELAY").unwrap().parse().unwrap();
        let endpoint = Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Custom(preferred.clone().into()))
            .bind()
            .await
            .unwrap();
        let id = endpoint.id();
        let activity = RwLock::new(());
        let check = async {
            wait_for(&endpoint, &preferred, true).await;
            for round in 1..=2 {
                eprintln!("round {round}: preferred connected");
                let busy = activity.read().await;
                let map = RelayMap::from(fallback.clone());
                endpoint
                    .insert_relay(fallback.clone(), map.get(&fallback).unwrap())
                    .await;
                endpoint.remove_relay(&preferred).await.unwrap();
                wait_for(&endpoint, &fallback, true).await;
                eprintln!("fallback connected");
                sleep(Duration::from_secs(10)).await;
                assert!(endpoint.addr().relay_urls().any(|url| url == &fallback));
                drop(busy);
                eprintln!("idle, waiting for recovery");
                wait_for(&endpoint, &preferred, true).await;
                timeout(Duration::from_secs(5), async {
                    while !endpoint.addr().relay_urls().any(|url| url == &preferred) {
                        sleep(Duration::from_millis(50)).await;
                    }
                })
                .await
                .expect("preferred address was not advertised");
                assert_eq!(endpoint.id(), id);
            }
        };
        tokio::select! {
            _ = monitor(&endpoint, &preferred, fallback.clone().into(), &activity, Duration::from_secs(8), Duration::from_millis(300)) => panic!("monitor stopped"),
            result = timeout(Duration::from_secs(100), check) => result.unwrap(),
        }
        endpoint.close().await;
    }
}
