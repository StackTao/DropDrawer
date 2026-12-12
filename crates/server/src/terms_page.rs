//! Built-in terms of service page at `/terms`.
//!
//! A generic template for servers whose operator has not published their own
//! terms; `TermsSettings::url` points clients elsewhere when they have.

use axum::{http::header, response::Html, response::IntoResponse};

fn escape(raw: &str) -> String {
    raw.chars()
        .map(|c| match c {
            '&' => "&amp;".to_string(),
            '<' => "&lt;".to_string(),
            '>' => "&gt;".to_string(),
            '"' => "&quot;".to_string(),
            '\'' => "&#39;".to_string(),
            c => c.to_string(),
        })
        .collect()
}

pub(crate) async fn terms_page(
    axum::extract::State(state): axum::extract::State<std::sync::Arc<crate::state::AppState>>,
) -> impl IntoResponse {
    let en = crate::i18n::is_en();
    let version = state.runtime_settings().terms.info().map(|t| t.version).unwrap_or_else(|| "—".to_string());
    let html = include_str!("terms.html")
        .replace("__LANG__", crate::i18n::current().html_tag())
        .replace("__TITLE__", if en { "Terms of Service · DropDrawer" } else { "服务条款 · DropDrawer" })
        .replace("__ORDER__", if en { "en-first" } else { "zh-first" })
        .replace("__VERSION__", &escape(&version));
    ([(header::VARY, "Accept-Language")], Html(html))
}
