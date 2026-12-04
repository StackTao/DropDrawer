//! Checks an external preview service from the server, which is where the
//! service will be reached from when visitors open previews.

use std::{sync::Arc, time::Duration};

use axum::{Json, extract::State, http::StatusCode};
use serde::Deserialize;

use super::{AdminSession, ApiResult, audit};
use crate::preview_providers::{
    KIND_KKFILEVIEW, KIND_ONLYOFFICE, KIND_URL_TEMPLATE, KIND_WOPI, clean_base_url, clean_template,
};
use crate::routes::preview_external::{fetch_discovery, viewable_extensions};
use crate::state::AppState;

const TEST_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Deserialize)]
pub(super) struct TestProviderRequest {
    kind: String,
    url: String,
}

fn bad_url() -> (StatusCode, String) {
    (
        StatusCode::BAD_REQUEST,
        t!("请填写 http:// 或 https:// 开头的完整网址", "Enter a full http:// or https:// URL").to_string(),
    )
}

fn result(ok: bool, message: String, extensions: Option<Vec<String>>) -> Json<serde_json::Value> {
    Json(serde_json::json!({ "ok": ok, "message": message, "extensions": extensions }))
}

/// A short, URL-free reason: the admin console shows it as is.
fn failure(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        t!("连接超时", "The connection timed out").to_string()
    } else if let Some(status) = error.status() {
        tf!("服务返回了 {status}", "The service answered {status}")
    } else {
        t!("无法连接到服务", "Couldn't connect to the service").to_string()
    }
}

pub(super) async fn test_provider(
    admin: AdminSession,
    State(state): State<Arc<AppState>>,
    Json(req): Json<TestProviderRequest>,
) -> ApiResult<Json<serde_json::Value>> {
    admin.require_super()?;
    let kind = req.kind.as_str();
    let reply = match kind {
        KIND_URL_TEMPLATE => {
            clean_template(&req.url).ok_or_else(bad_url)?;
            result(
                true,
                t!(
                    "模板格式正确。网址模板无法自动检测，请用一个分享实际打开试试。",
                    "The template is valid. URL templates can't be checked automatically, so try opening a share."
                )
                .to_string(),
                None,
            )
        }
        KIND_KKFILEVIEW | KIND_ONLYOFFICE => {
            let base = clean_base_url(&req.url).ok_or_else(bad_url)?;
            let probe = if kind == KIND_ONLYOFFICE { format!("{base}/healthcheck") } else { format!("{base}/") };
            let outcome = async {
                let response = state.http.get(&probe).timeout(TEST_TIMEOUT).send().await?.error_for_status()?;
                response.text().await
            }
            .await;
            match outcome {
                // OnlyOffice answers "true" when its document service is healthy.
                Ok(body) if kind == KIND_ONLYOFFICE && body.trim() != "true" => result(
                    false,
                    t!("服务有响应，但不像 OnlyOffice 文档服务", "The service answered, but it doesn't look like OnlyOffice Docs").to_string(),
                    None,
                ),
                Ok(_) => result(true, t!("连接成功", "Connected").to_string(), None),
                Err(error) => result(false, failure(&error), None),
            }
        }
        KIND_WOPI => {
            let url = clean_base_url(&req.url).ok_or_else(bad_url)?;
            match fetch_discovery(&state.http, &url).await {
                Ok(actions) => {
                    let extensions = viewable_extensions(&actions);
                    result(
                        true,
                        tf!(
                            "连接成功，可以只读打开 {} 种格式",
                            "Connected. It can open {} formats read-only",
                            extensions.len()
                        ),
                        Some(extensions),
                    )
                }
                Err(error) => {
                    let message = match error.downcast_ref::<reqwest::Error>() {
                        Some(error) => failure(error),
                        None => t!("没有读到有效的 WOPI discovery 文档", "No valid WOPI discovery document was found").to_string(),
                    };
                    result(false, message, None)
                }
            }
        }
        _ => return Err((StatusCode::BAD_REQUEST, t!("未知的预览服务类型", "Unknown preview service type").to_string())),
    };
    audit(&state, &admin, "preview.provider_test", Some(kind), None);
    Ok(reply)
}
