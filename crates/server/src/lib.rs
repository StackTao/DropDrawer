#[macro_use]
pub mod i18n;
pub mod access;
pub mod admin;
pub mod auth;
pub mod billing;
pub mod branding;
pub mod e2ee;
pub mod db;
pub mod google_login;
pub mod mailer;
pub mod net_guard;
pub mod policy;
pub mod preview_providers;
pub mod preview_settings;
pub mod push;
pub mod routes;
pub mod secret_box;
pub mod settings;
pub mod state;
pub mod alerts;
pub mod clipboard;
pub mod pairing;
pub mod storage;
pub mod telemetry;
pub mod terms_page;

use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;

use crate::state::AppState;

/// Spawns the periodic background task that cleans up expired drawer items and their cloud blobs.
pub fn spawn_ttl_cleanup_task(state: Arc<AppState>, interval_secs: u64) {
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_secs(interval_secs.max(10)));
        loop {
            ticker.tick().await;
            if let Err(err) = run_ttl_cleanup_once(&state).await {
                tracing::warn!("TTL cleanup cycle failed: {err}");
            }
        }
    });
}

pub async fn run_ttl_cleanup_once(state: &Arc<AppState>) -> anyhow::Result<usize> {
    let now = std::time::Instant::now();
    state.pending_google_oauth.lock().await.retain(|_, pending| pending.expires_at > now);
    let expired = state.db.list_expired_items(Utc::now())?;
    let mut cleaned = 0usize;
    for item in expired {
        match state.delete_drawer_item(&item.user_id, &item.id).await {
            Ok(true) => cleaned += 1,
            Ok(false) => {}
            Err(_) => tracing::warn!(item_id = %item.id, "expired drawer resource deletion failed"),
        }
    }
    for (_owner, backend, key) in state
        .db
        .expired_superseded_uploads(Utc::now().timestamp())?
    {
        if state
            .delete_unreferenced_object(&backend, &key)
            .await
            .is_ok()
        {
            state.db.forget_direct_upload_object(&backend, &key)?;
        } else {
            tracing::warn!(backend_id = %backend, "superseded upload cleanup failed");
        }
    }
    Ok(cleaned)
}
