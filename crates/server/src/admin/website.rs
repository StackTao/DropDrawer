//! Aggregate website events and public GitHub release download counts.
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::{
    Json,
    extract::State,
    http::{HeaderMap, StatusCode},
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;

use super::{AdminSession, ClientIp};
use crate::state::AppState;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum WebsiteEvent {
    PageView,
    DownloadClick,
}

pub(super) async fn record_event(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    headers: HeaderMap,
    Json(event): Json<WebsiteEvent>,
) -> Result<StatusCode, StatusCode> {
    if headers
        .get("sec-fetch-site")
        .is_some_and(|site| site != "same-origin")
    {
        return Err(StatusCode::FORBIDDEN);
    }
    if state.website_events_by_ip.is_blocked(&ip) {
        return Err(StatusCode::TOO_MANY_REQUESTS);
    }
    state.website_events_by_ip.record_failure(&ip);
    let key = match event {
        WebsiteEvent::PageView => "page_view",
        WebsiteEvent::DownloadClick => "download_click",
    };
    state.db.record_website_event(key).map_err(|error| {
        tracing::error!(%error, "could not record website event");
        StatusCode::INTERNAL_SERVER_ERROR
    })?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct Release {
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    id: u64,
    name: String,
    download_count: u64,
}

fn is_package(name: &str) -> bool {
    matches!(
        name,
        "DropDrawer-macOS-arm64.dmg"
            | "DropDrawer-macOS-x64.dmg"
            | "DropDrawer-macOS.dmg"
            | "DropDrawer-Windows-x64-Setup.exe"
            | "DropDrawer-Linux-x64.AppImage"
            | "DropDrawer-Linux-x64.tar.gz"
            | "DropDrawer-Android-arm64.apk"
            | "DropDrawer-Android-universal.apk"
            | "DropDrawer-iOS-native-arm64-unsigned.ipa"
    )
}

async fn fetch_downloads(client: &reqwest::Client, releases_url: &str) -> anyhow::Result<u64> {
    let mut total = 0;
    let mut seen = HashSet::new();
    for page in 1u32.. {
        let response = client
            .get(releases_url)
            .header("User-Agent", "DropDrawer-Admin")
            .query(&[("per_page", 100), ("page", page)])
            .send()
            .await?
            .error_for_status()?;
        let more = response
            .headers()
            .get("link")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|links| {
                links
                    .split(',')
                    .any(|link| link.trim_end().ends_with("rel=\"next\""))
            });
        for release in response.json::<Vec<Release>>().await? {
            for asset in release.assets {
                if is_package(&asset.name) && seen.insert(asset.id) {
                    total += asset.download_count;
                }
            }
        }
        if !more {
            break;
        }
    }
    Ok(total)
}

#[derive(Clone, Serialize)]
pub(super) struct DownloadCount {
    total: u64,
    updated_at: DateTime<Utc>,
}

struct Cache {
    snapshot: Option<DownloadCount>,
    retry_at: Option<Instant>,
}

// All admin sessions read the same public repository. Serialize refreshes, including failures.
static CACHE: Mutex<Cache> = Mutex::const_new(Cache {
    snapshot: None,
    retry_at: None,
});

pub(super) async fn github_downloads(
    _admin: AdminSession,
    State(state): State<Arc<AppState>>,
) -> Json<Option<DownloadCount>> {
    let mut cache = CACHE.lock().await;
    if cache.retry_at.is_some_and(|at| at > Instant::now()) {
        return Json(cache.snapshot.clone());
    }
    let fetch = fetch_downloads(
        &state.http,
        "https://api.github.com/repos/StackTao/DropDrawer/releases",
    );
    let delay = match tokio::time::timeout(Duration::from_secs(10), fetch).await {
        Ok(Ok(total)) => {
            cache.snapshot = Some(DownloadCount {
                total,
                updated_at: Utc::now(),
            });
            Duration::from_secs(15 * 60)
        }
        _ => Duration::from_secs(60),
    };
    cache.retry_at = Some(Instant::now() + delay);
    Json(cache.snapshot.clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, extract::Query, response::IntoResponse, routing::get};
    use serde_json::json;

    #[tokio::test]
    async fn counts_packages_across_release_pages_once() {
        #[derive(Deserialize)]
        struct Page {
            page: u32,
        }
        let routes = Router::new().route("/releases", get(|Query(query): Query<Page>| async move {
            let package = json!({"id": 1, "name": "DropDrawer-macOS-arm64.dmg", "download_count": 9});
            match query.page {
                1 => ([("link", "</releases?page=2>; rel=\"next\"")], Json(json!([{"assets": [
                    package, {"id": 2, "name": "SHA256SUMS.txt", "download_count": 8},
                    {"id": 3, "name": "DropDrawer-Linux-x64.AppImage.sig", "download_count": 4}
                ]}]))).into_response(),
                2 => Json(json!([{"assets": [package]}, {"assets": [
                    {"id": 4, "name": "DropDrawer-iOS-native-arm64-unsigned.ipa", "download_count": 6},
                    {"id": 5, "name": "DropDrawer-macOS-x64.dmg", "download_count": 3}
                ]}])).into_response(),
                _ => StatusCode::BAD_REQUEST.into_response(),
            }
        }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/releases", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, routes).await.unwrap() });
        let result = fetch_downloads(&reqwest::Client::new(), &url).await;
        server.abort();
        assert_eq!(result.unwrap(), 18);
    }
}
