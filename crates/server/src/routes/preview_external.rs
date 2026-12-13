//! Server side of external preview services: signed, view-only OnlyOffice
//! configs and a read-only WOPI host (Collabora Online, Office Online Server)
//! with cached discovery. Services fetch the file through its preview grant.

use std::{
    collections::HashMap,
    time::{Duration as StdDuration, Instant},
};

use sha2::{Digest, Sha256};
use tokio::sync::Mutex;

use super::preview_grants::{granted_item, whole_file};
use super::*;
use crate::preview_providers::{ExternalProvider, KIND_ONLYOFFICE, KIND_WOPI, http_origin};

const DISCOVERY_TTL: StdDuration = StdDuration::from_secs(60 * 60);
const DISCOVERY_TIMEOUT: StdDuration = StdDuration::from_secs(10);
const MAX_DISCOVERY_BYTES: usize = 4 * 1024 * 1024;

#[derive(Deserialize)]
pub(super) struct ExternalRequest {
    item_id: String,
    grant: String,
    provider_id: String,
    #[serde(default)]
    mobile: bool,
}

fn refused() -> (StatusCode, String) {
    (StatusCode::FORBIDDEN, t!("此文件不能用这个预览服务打开", "This file can't be opened with this preview service").to_string())
}

/// The grant's file, the service that should open it and this server's
/// public address. The service must be enabled, of `kind` and claim the file.
async fn resolve(
    state: &AppState,
    ip: &str,
    code: &str,
    request: &ExternalRequest,
    kind: &str,
) -> Result<(String, DrawerItemRow, StdDuration, ExternalProvider, String), (StatusCode, String)> {
    let (share, item, remaining) = granted_item(state, ip, code, &request.item_id, &request.grant, false).await?;
    // An outside service would only get ciphertext, and must not get the key.
    if item.encryption.is_some() {
        return Err(refused());
    }
    let settings = state.runtime_settings().preview;
    let provider = settings
        .provider_for(&request.provider_id, &item.name, item.size)
        .filter(|p| p.kind == kind)
        .cloned()
        .ok_or_else(refused)?;
    if settings.public_origin.is_empty() {
        return Err(refused());
    }
    Ok((share.code, item, remaining, provider, settings.public_origin))
}

/// Where a service downloads the file. Only this file, until the grant expires.
fn grant_url(origin: &str, code: &str, item_id: &str, grant: &str) -> String {
    format!(
        "{origin}/api/s/{}/preview/{}?grant={}&download=1",
        urlencoding::encode(code),
        urlencoding::encode(item_id),
        urlencoding::encode(grant)
    )
}

fn extension(name: &str) -> String {
    name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase()).unwrap_or_default()
}

/// Identifies one version of a file to caching services.
fn document_key(item: &DrawerItemRow) -> String {
    let digest = Sha256::digest(format!(
        "{}:{}:{}",
        item.id,
        item.size,
        item.blake3_hash.as_deref().unwrap_or_default()
    ));
    hex::encode(&digest[..16])
}

fn onlyoffice_document_type(ext: &str) -> &'static str {
    match ext {
        "xls" | "xlsx" | "xlsm" | "xlsb" | "xlt" | "xltx" | "xltm" | "ods" | "ots" | "csv" | "et" | "ett" => "cell",
        "ppt" | "pptx" | "pptm" | "pps" | "ppsx" | "ppsm" | "pot" | "potx" | "potm" | "odp" | "otp" | "dps"
        | "dpt" => "slide",
        _ => "word",
    }
}

/// A view-only OnlyOffice config, signed with the service's JWT secret when it
/// has one, so visitors cannot turn on editing or point it at another file.
pub(crate) fn onlyoffice_config(
    provider: &ExternalProvider,
    item: &DrawerItemRow,
    file_url: &str,
    mobile: bool,
) -> anyhow::Result<serde_json::Value> {
    let ext = extension(&item.name);
    let mut config = serde_json::json!({
        "document": {
            "fileType": ext,
            "key": document_key(item),
            "title": item.name,
            "url": file_url,
            "permissions": {
                "edit": false, "review": false, "comment": false, "fillForms": false,
                "modifyFilter": false, "modifyContentControl": false, "chat": false,
                "protect": false, "download": false, "print": true, "copy": true,
            },
        },
        "documentType": onlyoffice_document_type(&ext),
        "editorConfig": {
            "mode": "view",
            "lang": if crate::i18n::is_en() { "en" } else { "zh-CN" },
            "customization": {
                "chat": false, "comments": false, "help": false, "plugins": false,
                "feedback": false, "goback": false, "compactHeader": true, "hideRightMenu": true,
            },
        },
        "type": if mobile { "mobile" } else { "desktop" },
        "width": "100%",
        "height": "100%",
    });
    if !provider.secret.is_empty() {
        let token = jsonwebtoken::encode(
            &jsonwebtoken::Header::new(jsonwebtoken::Algorithm::HS256),
            &config,
            &jsonwebtoken::EncodingKey::from_secret(provider.secret.as_bytes()),
        )?;
        config["token"] = serde_json::Value::String(token);
    }
    Ok(config)
}

pub(super) async fn onlyoffice(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(request): Json<ExternalRequest>,
) -> Result<Response, (StatusCode, String)> {
    let (code, item, _, provider, origin) = resolve(&state, &ip, &code, &request, KIND_ONLYOFFICE).await?;
    let file_url = grant_url(&origin, &code, &item.id, &request.grant);
    let config = onlyoffice_config(&provider, &item, &file_url, request.mobile).map_err(internal_err)?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(config)).into_response())
}

// ---------------------------------------------------------------------------
// WOPI discovery
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct WopiAction {
    pub name: String,
    pub ext: String,
    pub urlsrc: String,
}

fn unescape_xml(value: &str) -> String {
    value
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

/// `key="value"` pairs of one start tag.
fn attributes(tag: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let mut rest = tag;
    while let Some(eq) = rest.find('=') {
        let key = rest[..eq].trim().rsplit(char::is_whitespace).next().unwrap_or_default().to_owned();
        let after = rest[eq + 1..].trim_start();
        let Some(quote) = after.chars().next().filter(|c| *c == '"' || *c == '\'') else { break };
        let Some(end) = after[1..].find(quote) else { break };
        out.insert(key, unescape_xml(&after[1..1 + end]));
        rest = &after[end + 2..];
    }
    out
}

/// The `<action>` elements of a WOPI discovery document.
pub(crate) fn parse_discovery(xml: &str) -> Vec<WopiAction> {
    xml.split("<action")
        .skip(1)
        .filter(|chunk| chunk.starts_with(char::is_whitespace))
        .filter_map(|chunk| {
            let attrs = attributes(&chunk[..chunk.find('>')?]);
            Some(WopiAction {
                name: attrs.get("name")?.clone(),
                ext: attrs.get("ext")?.to_ascii_lowercase(),
                urlsrc: attrs.get("urlsrc")?.clone(),
            })
        })
        .filter(|action| !action.ext.is_empty())
        .collect()
}

/// Extensions a WOPI client can open read-only.
pub(crate) fn viewable_extensions(actions: &[WopiAction]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for action in actions.iter().filter(|a| a.name == "view" || a.name == "embedview") {
        if !out.contains(&action.ext) {
            out.push(action.ext.clone());
        }
    }
    out
}

pub(crate) async fn fetch_discovery(http: &reqwest::Client, url: &str) -> anyhow::Result<Vec<WopiAction>> {
    use futures_util::StreamExt;
    let response = http.get(url).timeout(DISCOVERY_TIMEOUT).send().await?.error_for_status()?;
    let mut body = Vec::new();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        body.extend_from_slice(&chunk?);
        anyhow::ensure!(body.len() <= MAX_DISCOVERY_BYTES, "discovery document too large");
    }
    let actions = parse_discovery(&String::from_utf8_lossy(&body));
    anyhow::ensure!(!actions.is_empty(), "no WOPI actions in the discovery document");
    Ok(actions)
}

type Cached = (Instant, Arc<Vec<WopiAction>>);

/// Discovery documents by URL, kept for an hour. Failures are not cached.
#[derive(Default)]
pub(crate) struct Discovery(Mutex<HashMap<String, Cached>>);

impl Discovery {
    async fn actions(&self, http: &reqwest::Client, url: &str) -> anyhow::Result<Arc<Vec<WopiAction>>> {
        if let Some((fetched, actions)) = self.0.lock().await.get(url)
            && fetched.elapsed() < DISCOVERY_TTL
        {
            return Ok(actions.clone());
        }
        let actions = Arc::new(fetch_discovery(http, url).await?);
        let mut cache = self.0.lock().await;
        cache.retain(|_, (fetched, _)| fetched.elapsed() < DISCOVERY_TTL);
        cache.insert(url.to_owned(), (Instant::now(), actions.clone()));
        Ok(actions)
    }
}

/// Fills the UI language into `<ui=UI_LLCC&>`-style options and drops the
/// rest, then appends `WOPISrc`.
pub(crate) fn action_url(urlsrc: &str, wopi_src: &str) -> String {
    let lang = if crate::i18n::is_en() { "en-US" } else { "zh-CN" };
    let mut url = String::new();
    let mut rest = urlsrc;
    while let Some(open) = rest.find('<') {
        url.push_str(&rest[..open]);
        let Some(close) = rest[open..].find('>') else {
            rest = "";
            break;
        };
        let option = &rest[open + 1..open + close];
        if let Some((name, _)) = option.split_once('=')
            && matches!(name, "ui" | "rs")
        {
            url.push_str(&format!("{name}={lang}&"));
        }
        rest = &rest[open + close + 1..];
    }
    url.push_str(rest);
    if !url.ends_with('?') && !url.ends_with('&') {
        url.push(if url.contains('?') { '&' } else { '?' });
    }
    url.push_str("WOPISrc=");
    url.push_str(&urlencoding::encode(wopi_src));
    url
}

/// `{code}_{item_id}`: share codes are alphanumeric, so the first `_` splits.
fn wopi_file_id(code: &str, item_id: &str) -> String {
    format!("{code}_{item_id}")
}

pub(super) async fn wopi_session(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(code): Path<String>,
    Json(request): Json<ExternalRequest>,
) -> Result<Response, (StatusCode, String)> {
    let (code, item, remaining, provider, origin) = resolve(&state, &ip, &code, &request, KIND_WOPI).await?;
    let unavailable = |_| {
        tracing::warn!(provider = %provider.id, "WOPI discovery failed");
        (StatusCode::BAD_GATEWAY, t!("预览服务暂时不可用", "The preview service is temporarily unavailable").to_string())
    };
    let actions = state.wopi_discovery.actions(&state.http, &provider.url).await.map_err(unavailable)?;
    let ext = extension(&item.name);
    let action = ["view", "embedview"]
        .iter()
        .find_map(|name| actions.iter().find(|a| a.ext == ext && a.name == *name))
        .ok_or_else(refused)?;
    // The share page only allows forms to the discovery URL's origin.
    if http_origin(&action.urlsrc) != provider.origin() {
        return Err(unavailable(anyhow::anyhow!("action on another origin")));
    }
    let wopi_src = format!("{origin}/wopi/files/{}", wopi_file_id(&code, &item.id));
    let expires_ms = (Utc::now() + chrono::Duration::from_std(remaining).unwrap_or_default()).timestamp_millis();
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(serde_json::json!({
            "action_url": action_url(&action.urlsrc, &wopi_src),
            "access_token": request.grant,
            "access_token_ttl": expires_ms,
        })),
    )
        .into_response())
}

// ---------------------------------------------------------------------------
// Read-only WOPI host
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
pub(super) struct WopiQuery {
    #[serde(default)]
    access_token: Option<String>,
}

/// The grant's file, if an enabled WOPI service handles it.
async fn wopi_item(
    state: &AppState,
    ip: &str,
    file_id: &str,
    query: &WopiQuery,
    headers: &axum::http::HeaderMap,
) -> Result<(DrawerItemRow, String), (StatusCode, String)> {
    let token = query.access_token.clone().or_else(|| {
        headers
            .get(header::AUTHORIZATION)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("Bearer "))
            .map(str::to_owned)
    });
    let (Some(token), Some((code, item_id))) = (token, file_id.split_once('_')) else {
        return Err((StatusCode::UNAUTHORIZED, String::new()));
    };
    let (_, item, _) = granted_item(state, ip, code, item_id, &token, false).await?;
    let settings = state.runtime_settings().preview;
    if item.encryption.is_some() || !settings.enabled || !settings.providers.iter().any(|p| p.kind == KIND_WOPI && p.claims(&item.name, item.size)) {
        return Err(refused());
    }
    Ok((item, token))
}

/// CheckFileInfo: a read-only file without locks.
pub(super) async fn wopi_check_file_info(
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(file_id): Path<String>,
    Query(query): Query<WopiQuery>,
    headers: axum::http::HeaderMap,
) -> Result<Response, (StatusCode, String)> {
    let (item, _) = wopi_item(&state, &ip, &file_id, &query, &headers).await?;
    let info = serde_json::json!({
        "BaseFileName": item.name,
        "Size": item.size,
        "Version": document_key(&item),
        "OwnerId": "dropdrawer",
        "UserId": "guest",
        "UserFriendlyName": t!("访客", "Guest"),
        "LastModifiedTime": item.created_at.to_rfc3339(),
        "ReadOnly": true,
        "UserCanWrite": false,
        "UserCanRename": false,
        "UserCanNotWriteRelative": true,
        "SupportsUpdate": false,
        "SupportsLocks": false,
        "SupportsRename": false,
        "DisableExport": true,
        "HideSaveOption": true,
        "HideExportOption": true,
    });
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(info)).into_response())
}

/// GetFile: the whole file.
pub(super) async fn wopi_get_file(
    method: axum::http::Method,
    State(state): State<Arc<AppState>>,
    ClientIp(ip): ClientIp,
    Path(file_id): Path<String>,
    Query(query): Query<WopiQuery>,
    headers: axum::http::HeaderMap,
) -> Result<Response, (StatusCode, String)> {
    let (item, token) = wopi_item(&state, &ip, &file_id, &query, &headers).await?;
    let body = if method == axum::http::Method::HEAD {
        Body::empty()
    } else {
        let body = whole_file(&state, &item).await?;
        let code = file_id.split_once('_').ok_or_else(refused)?.0;
        super::preview_grants::paid_body(&state, code, &item, &token, body).await?
    };
    Response::builder()
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CONTENT_LENGTH, item.size.to_string())
        .header(header::CACHE_CONTROL, "private, no-store")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::CONTENT_SECURITY_POLICY, "sandbox")
        .header("X-WOPI-ItemVersion", document_key(&item))
        .body(body)
        .map_err(internal_err)
}

#[cfg(test)]
mod tests {
    use super::*;

    const DISCOVERY: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<wopi-discovery><net-zone name="external-http">
  <app name="writer"><action default="true" ext="docx" name="edit" urlsrc="https://office.example/browser/1/cool.html?"/>
    <action ext="docx" name="view" urlsrc="https://office.example/browser/1/cool.html?"/></app>
  <app name="Word"><action name="view" ext="doc"
    urlsrc="https://office.example/wv/wordviewerframe.aspx?&lt;ui=UI_LLCC&amp;&gt;&lt;rs=DC_LLCC&amp;&gt;&lt;showpagestats=PERFSTATS&amp;&gt;" />
  </app><actionable ext="x"/>
</net-zone></wopi-discovery>"#;

    #[test]
    fn discovery_actions_are_parsed() {
        let actions = parse_discovery(DISCOVERY);
        assert_eq!(actions.len(), 3);
        assert_eq!(actions[1], WopiAction {
            name: "view".into(),
            ext: "docx".into(),
            urlsrc: "https://office.example/browser/1/cool.html?".into(),
        });
        assert_eq!(viewable_extensions(&actions), ["docx", "doc"]);
    }

    #[test]
    fn action_urls_fill_language_and_drop_other_options() {
        let actions = parse_discovery(DISCOVERY);
        let src = "https://drop.example/wopi/files/abc_1";
        assert_eq!(
            action_url(&actions[1].urlsrc, src),
            "https://office.example/browser/1/cool.html?WOPISrc=https%3A%2F%2Fdrop.example%2Fwopi%2Ffiles%2Fabc_1"
        );
        let oos = action_url(&actions[2].urlsrc, src);
        assert!(oos.starts_with("https://office.example/wv/wordviewerframe.aspx?ui=zh-CN&rs=zh-CN&WOPISrc="), "{oos}");
        assert_eq!(action_url("https://x.example/view", src), format!("https://x.example/view?WOPISrc={}", urlencoding::encode(src)));
    }

    #[test]
    fn onlyoffice_configs_are_view_only_and_signed() {
        let item = DrawerItemRow {
            team_id: None,
            encryption: None,
            id: "item-1".into(),
            user_id: "u".into(),
            owner_device_id: "d".into(),
            kind: DrawerItemKind::File,
            name: "Budget.XLSX".into(),
            size: 10,
            mime_type: None,
            blake3_hash: None,
            text_content: None,
            thumbnail_base64: None,
            transfer_mode: protocol::TransferMode::CloudCached,
            storage_backend_id: None,
            storage_path: None,
            cloud_ready: true,
            expires_at: None,
            created_at: Utc::now(),
            target_device_ids: Vec::new(),
        };
        let provider = ExternalProvider {
            id: "oo".into(),
            name: "OnlyOffice".into(),
            enabled: true,
            kind: KIND_ONLYOFFICE.into(),
            url: "https://office.example".into(),
            secret: "jwt-secret".into(),
            has_secret: false,
            extensions: vec!["xlsx".into()],
            max_bytes: 100,
            open_mode: String::new(),
        };
        let config = onlyoffice_config(&provider, &item, "https://drop.example/file", false).unwrap();
        assert_eq!(config["documentType"], "cell");
        assert_eq!(config["document"]["fileType"], "xlsx");
        assert_eq!(config["editorConfig"]["mode"], "view");
        assert_eq!(config["document"]["permissions"]["edit"], false);
        let mut validation = jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256);
        validation.required_spec_claims.clear();
        validation.validate_exp = false;
        let claims = jsonwebtoken::decode::<serde_json::Value>(
            config["token"].as_str().unwrap(),
            &jsonwebtoken::DecodingKey::from_secret(b"jwt-secret"),
            &validation,
        )
        .unwrap()
        .claims;
        assert_eq!(claims["document"]["url"], "https://drop.example/file");
        assert_eq!(claims["editorConfig"]["mode"], "view");
        let unsigned = onlyoffice_config(&ExternalProvider { secret: String::new(), ..provider }, &item, "u", true).unwrap();
        assert!(unsigned.get("token").is_none());
        assert_eq!(unsigned["type"], "mobile");
    }
}
