//! The separate origin interactive HTML previews run on. Requests are told
//! apart by their `Host` header: on the preview origin this server serves the
//! preview shell and the pinned Three.js module. The shell renders the shared
//! document in an opaque sandbox and keeps the controls outside that frame.

use axum::{extract::Request, http::Method, middleware::Next};

use super::*;
use crate::preview_providers::host_matches;

const SHELL_HTML: &str = include_str!("preview/shell.html");
pub(super) const THREE_MODULE: &str = "/api/preview/three-0.160.0.js";

/// The shell and its srcdoc frame inherit this policy. The frame further
/// restricts script loading to inline code and the pinned module.
const SHELL_CSP: &str = "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; \
img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; \
webrtc 'block'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'";

pub(super) async fn three_module() -> Response {
    ([
        // The independent viewer runs the file in an opaque sandbox.
        (header::ACCESS_CONTROL_ALLOW_ORIGIN, "*"),
        (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
        (header::CACHE_CONTROL, "public, max-age=31536000, immutable"),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
    ], concat!("/*\n", include_str!("vendor/three-0.160.0/LICENSE"), "*/\n",
        include_str!("vendor/three-0.160.0/three.module.min.js"))).into_response()
}

// The optional second listener never falls through to the main application,
// even while an administrator changes or disables the preview origin.
pub fn preview_router(state: Arc<AppState>) -> Router {
    Router::new()
        .layer(axum::middleware::from_fn_with_state(state, guard))
        .layer(axum::middleware::from_fn(crate::i18n::scope_language))
}

pub(crate) async fn guard(State(state): State<Arc<AppState>>, request: Request, next: Next) -> Response {
    let preview = state.runtime_settings().preview;
    let origin = preview.interactive_html.preview_origin.as_str();
    let host = request.headers().get(header::HOST).and_then(|value| value.to_str().ok());
    if origin.is_empty() || !host.is_some_and(|host| host_matches(origin, host)) {
        return next.run(request).await;
    }
    if !preview.runs_scripts() {
        return StatusCode::NOT_FOUND.into_response();
    }
    match (request.method(), request.uri().path()) {
        (&Method::GET, "/") => shell(&preview.public_origin),
        (&Method::GET, THREE_MODULE) => three_module().await,
        _ => StatusCode::NOT_FOUND.into_response(),
    }
}

fn shell(share_origin: &str) -> Response {
    let ancestors = if share_origin.is_empty() { "'none'" } else { share_origin };
    let policy = format!("{SHELL_CSP}; frame-ancestors {ancestors}");
    let config = serde_json::json!({
        // With a public address set, only share pages there may hand over pages.
        "share_origin": share_origin,
        "loading": t!("正在启动网页…", "Starting the page…"),
        "direct": t!("请从 DropDrawer 分享页打开交互预览。", "Open interactive previews from a DropDrawer share page."),
    })
    .to_string()
    .replace('<', "\\u003c");
    let html = SHELL_HTML
        .replace("__TOOLBAR_CSS__", include_str!("preview/toolbar.css"))
        .replace("__LANG__", crate::i18n::current().html_tag())
        .replace("__TITLE__", t!("DropDrawer 交互预览", "DropDrawer interactive preview"))
        .replace("__WAITING__", t!("正在接收网页…", "Receiving the page…"))
        .replace("__SHELL_CONFIG__", &config);
    (
        [
            (header::CONTENT_SECURITY_POLICY, policy.as_str()),
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            // Each preview starts without what earlier shared pages stored on
            // this origin. Not "cookies": those are cleared for the whole site,
            // which may include the main origin.
            (header::HeaderName::from_static("clear-site-data"), "\"storage\""),
            (header::HeaderName::from_static("permissions-policy"),
             "camera=(), microphone=(), geolocation=(), display-capture=(), clipboard-read=(), payment=(), usb=(), serial=(), hid=()"),
            (header::HeaderName::from_static("x-dns-prefetch-control"), "off"),
        ],
        Html(html),
    )
        .into_response()
}
