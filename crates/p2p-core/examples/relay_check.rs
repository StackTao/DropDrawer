//! Opt-in relay comparison. No account, saved identity, direct IP path or public fallback.
use std::time::{Duration, Instant};

use anyhow::{Result, ensure};
use iroh::{
    Endpoint, RelayUrl, TransportAddr,
    endpoint::{RelayMode, presets},
};
use tokio::time::timeout;

const ALPN: &[u8] = b"/dropdrawer/relay-check/1";
const SIZE: usize = 160 * 1024;

fn origin(raw: &str) -> Option<RelayUrl> {
    let url = raw.parse::<RelayUrl>().ok()?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "[::1]"));
    ((url.scheme() == "https" || (local && url.scheme() == "http"))
        && url.has_host()
        && url.port() != Some(0)
        && url.username().is_empty()
        && url.password().is_none()
        && url.path() == "/"
        && url.query().is_none()
        && url.fragment().is_none())
    .then_some(url)
}

fn median(mut rates: [u64; 3]) -> u64 {
    rates.sort_unstable();
    rates[1]
}

// Zero denotes an unusable round. Require two good samples, and a 20% lead
// over the current route both in the median and in two paired rounds.
fn choose(samples: &[[u64; 3]]) -> Option<usize> {
    let first = *samples.first()?;
    let baseline = median(first);
    let mut winner = None;
    let mut best = 0;
    for (index, &rates) in samples.iter().enumerate() {
        let speed = median(rates);
        if speed <= best {
            continue;
        }
        if index != 0 && baseline != 0 {
            let wins = rates
                .into_iter()
                .zip(first)
                .filter(|&(a, b)| b > 0 && a * 5 >= b * 6)
                .count();
            if wins < 2 || speed * 5 < baseline * 6 {
                continue;
            }
        }
        best = speed;
        winner = Some(index);
    }
    winner
}

async fn endpoint(url: &RelayUrl) -> Result<Endpoint> {
    Ok(Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .relay_mode(RelayMode::Custom(url.clone().into()))
        .alpns(vec![ALPN.to_vec()])
        .bind()
        .await?)
}

async fn measure(a: &Endpoint, b: &Endpoint, url: &RelayUrl) -> Result<u64> {
    let start = Instant::now();
    // online() waits for a connected home. Each endpoint has only this relay.
    timeout(Duration::from_secs(8), async {
        tokio::join!(a.online(), b.online());
    })
    .await?;
    let online = start.elapsed();
    let connect = Instant::now();
    let (tx, rx) = tokio::try_join!(
        async { Ok::<_, anyhow::Error>(a.connect(b.addr(), ALPN).await?) },
        async {
            Ok::<_, anyhow::Error>(
                b.accept()
                    .await
                    .ok_or_else(|| anyhow::anyhow!("closed"))?
                    .await?,
            )
        },
    )?;
    let setup = connect.elapsed();
    let bytes: Vec<_> = (0..SIZE).map(|n| (n % 251) as u8).collect();
    let start = Instant::now();
    let (_, elapsed) = tokio::try_join!(
        async {
            let mut stream = tx.open_uni().await?;
            stream.write_all(&bytes).await?;
            stream.finish()?;
            ensure!(stream.stopped().await?.is_none());
            Ok::<_, anyhow::Error>(())
        },
        async {
            let mut stream = rx.accept_uni().await?;
            ensure!(stream.read_to_end(SIZE).await? == bytes);
            Ok::<_, anyhow::Error>(start.elapsed())
        },
    )?;
    for conn in [&tx, &rx] {
        ensure!(
            conn.paths().iter().any(|p| p.is_selected()
                && matches!(p.remote_addr(), TransportAddr::Relay(r) if r == url))
        );
    }
    let limited = [a, b]
        .iter()
        .any(|ep| ep.metrics().socket.relay_conns_ratelimited.get() > 0);
    let rate = (SIZE as f64 / elapsed.as_secs_f64()) as u64;
    println!(
        "online={online:.2?} connect={setup:.2?} receive={elapsed:.2?} {:.1} KiB/s limited={limited}",
        rate as f64 / 1024.
    );
    Ok(if limited { 0 } else { rate })
}

async fn probe(url: &RelayUrl) -> Result<u64> {
    let (a, b) = tokio::try_join!(endpoint(url), endpoint(url))?;
    let result = timeout(Duration::from_secs(40), measure(&a, &b, url)).await;
    tokio::join!(a.close(), b.close());
    result?
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let mut routes = Vec::new();
    for arg in std::env::args().skip(1) {
        let Some(url) = origin(&arg) else {
            anyhow::bail!("expected HTTPS relay origins without credentials, paths or queries")
        };
        ensure!(!routes.contains(&url), "duplicate relay");
        routes.push(url);
    }
    ensure!(
        !routes.is_empty(),
        "usage: relay_check <current-origin> [other-origin ...]"
    );
    let mut samples = vec![[0; 3]; routes.len()];
    for round in [0, 1, 2] {
        // Rotate the starting route, avoiding competition for the same uplink.
        for offset in 0..routes.len() {
            let i = (round + offset) % routes.len();
            print!("round {} route {}  ", round + 1, i + 1);
            match probe(&routes[i]).await {
                Ok(rate) => samples[i][round] = rate,
                Err(e) if e.is::<tokio::time::error::Elapsed>() => println!("timeout"),
                Err(_) => println!("connection or verification failed"),
            }
        }
    }
    let Some(index) = choose(&samples) else {
        anyhow::bail!("no route with two usable samples")
    };
    println!(
        "Recommended route {} ({:.1} KiB/s median)",
        index + 1,
        median(samples[index]) as f64 / 1024.
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_unsafe_or_ambiguous_origins() {
        assert!(origin("https://relay.example:8443/").is_some());
        assert!(origin("http://127.0.0.1:3340").is_some());
        for raw in [
            "http://relay.example",
            "http://127.0.0.1.example",
            "https://a@relay.example",
            "https://relay.example:0",
            "https://relay.example/other",
            "https://relay.example/?q=data",
            "https://relay.example/#data",
            "",
        ] {
            assert!(origin(raw).is_none());
        }
    }

    #[test]
    fn requires_repeatable_improvement_over_the_first_route() {
        let primary = [40, 40, 40];
        assert_eq!(choose(&[primary, [150, 10, 120]]), Some(1));
        assert_eq!(choose(&[primary, [30, 30, 900]]), Some(0));
        assert_eq!(choose(&[primary, [41, 43, 42]]), Some(0));
        assert_eq!(choose(&[primary, [70, 80, 80], [120, 120, 30]]), Some(2));
        // A higher median alone need not translate to a win in two rounds.
        assert_eq!(choose(&[[10, 20, 300], [9, 100, 120]]), Some(0));
    }

    #[test]
    fn unusable_samples_cannot_win() {
        assert_eq!(choose(&[[0, 0, 800], [20, 0, 20]]), Some(1));
        assert_eq!(choose(&[[30, 40, 20], [900, 0, 0]]), Some(0));
        assert_eq!(choose(&[[0, 0, 0], [0, 0, 900]]), None);
        assert_eq!(choose(&[[0, 40, 400], [0, 190, 50]]), Some(0));
        assert_eq!(choose(&[[0, 40, 400], [200, 190, 50]]), Some(0));
    }
}
