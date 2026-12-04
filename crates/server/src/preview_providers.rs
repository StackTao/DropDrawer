//! External preview services an admin can put in front of the built-in viewers:
//! kkFileView, OnlyOffice Docs, WOPI clients (Collabora Online, Office Online
//! Server) and plain URL templates (for example Microsoft's online viewer).
//!
//! Every service fetches the file itself through a preview grant URL, so a
//! service only works for files with a cloud copy. Kinds and open modes are
//! strings: settings written by a newer server must still parse here.

use serde::{Deserialize, Serialize};

use crate::preview_settings::{MAX_PREVIEW_BYTES, normalize_extensions};

pub const KIND_KKFILEVIEW: &str = "kkfileview";
pub const KIND_ONLYOFFICE: &str = "onlyoffice";
pub const KIND_WOPI: &str = "wopi";
pub const KIND_URL_TEMPLATE: &str = "url_template";
const KINDS: &[&str] = &[KIND_KKFILEVIEW, KIND_ONLYOFFICE, KIND_WOPI, KIND_URL_TEMPLATE];

pub const OPEN_EMBED: &str = "embed";
pub const OPEN_NEW_TAB: &str = "new_tab";

pub const MAX_PROVIDERS: usize = 16;
const MAX_NAME_CHARS: usize = 64;
const MAX_URL_LEN: usize = 2048;
const MAX_SECRET_LEN: usize = 512;
const DEFAULT_MAX_BYTES: u64 = 100 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalProvider {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub kind: String,
    /// Service base URL (kkFileView, OnlyOffice), discovery URL (WOPI) or
    /// the template itself.
    #[serde(default)]
    pub url: String,
    /// OnlyOffice JWT secret. Never sent to a browser; blank on save keeps it.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub secret: String,
    /// Only set in what the admin console reads back.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_secret: bool,
    #[serde(default)]
    pub extensions: Vec<String>,
    #[serde(default = "default_max_bytes")]
    pub max_bytes: u64,
    #[serde(default)]
    pub open_mode: String,
}

fn default_true() -> bool {
    true
}

fn default_max_bytes() -> u64 {
    DEFAULT_MAX_BYTES
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProviderError {
    TooMany,
    InvalidUrl(String),
    InvalidTemplate(String),
    InvalidExtension(String),
    InvalidSize(String),
    SecretTooLong(String),
    InvalidPublicOrigin,
    MissingPublicOrigin(String),
    InvalidPreviewOrigin,
    PreviewOriginNotSeparate,
}

impl ProviderError {
    pub fn message(&self) -> String {
        match self {
            Self::TooMany => tf!(
                "最多只能添加 {MAX_PROVIDERS} 个外部预览服务",
                "You can add up to {MAX_PROVIDERS} external preview services"
            ),
            Self::InvalidUrl(name) => tf!(
                "预览服务「{name}」的地址必须是 http:// 或 https:// 开头的完整网址",
                "The address of the preview service \"{name}\" must be a full http:// or https:// URL"
            ),
            Self::InvalidTemplate(name) => tf!(
                "预览服务「{name}」的网址模板必须以 http:// 或 https:// 开头、域名里不能有占位符，并包含 {{url}} 或 {{url_base64}}",
                "The URL template of the preview service \"{name}\" must start with http:// or https://, keep placeholders out of the host and include {{url}} or {{url_base64}}"
            ),
            Self::InvalidExtension(ext) => tf!(
                "预览扩展名「{ext}」无效，只能包含字母和数字（最多 16 个字符）",
                "The preview extension \"{ext}\" is invalid. Use up to 16 letters and digits"
            ),
            Self::InvalidSize(name) => tf!(
                "预览服务「{name}」的大小上限必须在 1 字节到 2048 MB 之间",
                "The size limit of the preview service \"{name}\" must be between 1 byte and 2048 MB"
            ),
            Self::SecretTooLong(name) => tf!(
                "预览服务「{name}」的密钥太长",
                "The secret of the preview service \"{name}\" is too long"
            ),
            Self::InvalidPublicOrigin => t!(
                "公网地址只能填协议、域名和端口，例如 https://drop.example.com",
                "The public address must be a scheme, host and optional port, such as https://drop.example.com"
            )
            .to_string(),
            Self::InvalidPreviewOrigin => t!(
                "预览域名只能填协议、域名和端口，例如 https://preview.example.net",
                "The preview origin must be a scheme, host and optional port, such as https://preview.example.net"
            )
            .to_string(),
            Self::PreviewOriginNotSeparate => t!(
                "预览域名必须和 DropDrawer 的公网地址、以及你现在打开管理端的地址都不同",
                "The preview origin must differ from DropDrawer's public address and from the address you are using for this console"
            )
            .to_string(),
            Self::MissingPublicOrigin(name) => tf!(
                "预览服务「{name}」需要从服务器取文件，请先填写 DropDrawer 的公网地址",
                "The preview service \"{name}\" fetches files from this server. Enter DropDrawer's public address first"
            ),
        }
    }
}

/// `scheme://host[:port]` of an http(s) URL.
pub fn http_origin(raw: &str) -> Option<String> {
    let url = url::Url::parse(raw).ok()?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return None;
    }
    Some(url.origin().ascii_serialization())
}

/// Normalizes the public address: an origin without a path, or empty.
pub fn normalize_public_origin(raw: &str) -> Result<String, ProviderError> {
    bare_origin(raw).ok_or(ProviderError::InvalidPublicOrigin)
}

/// Normalizes the separate origin interactive pages run on, or empty.
pub fn normalize_preview_origin(raw: &str, public_origin: &str) -> Result<String, ProviderError> {
    let origin = bare_origin(raw).ok_or(ProviderError::InvalidPreviewOrigin)?;
    if !origin.is_empty() && origin == public_origin {
        return Err(ProviderError::PreviewOriginNotSeparate);
    }
    Ok(origin)
}

fn bare_origin(raw: &str) -> Option<String> {
    let raw = raw.trim().trim_end_matches('/');
    if raw.is_empty() {
        return Some(String::new());
    }
    let url = url::Url::parse(raw).ok()?;
    let origin = http_origin(raw)?;
    (url.path() == "/" && url.query().is_none() && url.fragment().is_none() && url.username().is_empty())
        .then_some(origin)
}

/// Whether a request's `Host` header names `origin` (default ports included).
pub fn host_matches(origin: &str, host: &str) -> bool {
    let (Ok(origin), Ok(request)) = (url::Url::parse(origin), url::Url::parse(&format!("http://{host}"))) else {
        return false;
    };
    // A Host without a port means the default port of the origin's scheme.
    let default = match origin.scheme() { "https" => 443, _ => 80 };
    let port = request.port().or(Some(default));
    origin.host_str().is_some_and(|h| request.host_str().is_some_and(|r| h.eq_ignore_ascii_case(r)))
        && port == origin.port_or_known_default()
}

fn random_id() -> String {
    use rand::{RngCore, rngs::OsRng};
    let mut bytes = [0u8; 6];
    OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

fn clean_id(raw: &str) -> Option<String> {
    let id = raw.trim();
    (!id.is_empty() && id.len() <= 32 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
        .then(|| id.to_owned())
}

/// A base URL without a trailing slash, query or fragment.
pub fn clean_base_url(raw: &str) -> Option<String> {
    let raw = raw.trim().trim_end_matches('/');
    if raw.len() > MAX_URL_LEN {
        return None;
    }
    let url = url::Url::parse(raw).ok()?;
    http_origin(raw)?;
    (url.query().is_none() && url.fragment().is_none() && url.username().is_empty()).then(|| raw.to_owned())
}

/// The template's scheme and host must be fixed text: a shared file must not
/// be able to choose where the visitor's browser is sent.
fn template_origin(template: &str) -> Option<String> {
    let rest = template.strip_prefix("https://").or_else(|| template.strip_prefix("http://"))?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty() || authority.contains(['{', '}', '@']) {
        return None;
    }
    http_origin(&template.replace(['{', '}'], ""))
}

pub fn clean_template(raw: &str) -> Option<String> {
    let template = raw.trim();
    if template.len() > MAX_URL_LEN || !(template.contains("{url}") || template.contains("{url_base64}")) {
        return None;
    }
    template_origin(template)?;
    Some(template.to_owned())
}

impl ExternalProvider {
    pub fn known(&self) -> bool {
        KINDS.contains(&self.kind.as_str())
    }

    /// Only OnlyOffice and WOPI need a signed config or a host endpoint, so
    /// they always open embedded on the share page.
    pub fn opens_embedded(&self) -> bool {
        self.open_mode != OPEN_NEW_TAB || matches!(self.kind.as_str(), KIND_ONLYOFFICE | KIND_WOPI)
    }

    /// Whether this service handles `name` at `size`.
    pub fn claims(&self, name: &str, size: u64) -> bool {
        let ext = name.rsplit_once('.').map(|(_, ext)| ext.to_ascii_lowercase());
        self.enabled
            && self.known()
            && size <= self.max_bytes
            && ext.is_some_and(|ext| self.extensions.contains(&ext))
    }

    /// The origin the share page frames, posts to or loads scripts from.
    pub fn origin(&self) -> Option<String> {
        if self.kind == KIND_URL_TEMPLATE { template_origin(&self.url) } else { http_origin(&self.url) }
    }

    fn display_name(&self) -> String {
        if !self.name.trim().is_empty() {
            return self.name.trim().chars().take(MAX_NAME_CHARS).collect();
        }
        match self.kind.as_str() {
            KIND_KKFILEVIEW => "kkFileView".into(),
            KIND_ONLYOFFICE => "OnlyOffice".into(),
            KIND_WOPI => "WOPI".into(),
            _ => t!("网址模板", "URL template").to_string(),
        }
    }

    /// Validates and tidies one service. `previous` supplies a secret left blank.
    fn normalized(&self, previous: Option<&ExternalProvider>) -> Result<Self, ProviderError> {
        let name = self.display_name();
        if !self.known() {
            // A kind from a newer version: keep it untouched and unused.
            return Ok(Self { has_secret: false, ..self.clone() });
        }
        let url = if self.kind == KIND_URL_TEMPLATE {
            clean_template(&self.url).ok_or_else(|| ProviderError::InvalidTemplate(name.clone()))?
        } else {
            clean_base_url(&self.url).ok_or_else(|| ProviderError::InvalidUrl(name.clone()))?
        };
        let extensions = normalize_extensions(&self.extensions).map_err(ProviderError::InvalidExtension)?;
        if self.max_bytes == 0 || self.max_bytes > MAX_PREVIEW_BYTES {
            return Err(ProviderError::InvalidSize(name));
        }
        let secret = match self.secret.trim() {
            "" if self.kind == KIND_ONLYOFFICE => previous.map(|p| p.secret.clone()).unwrap_or_default(),
            "" => String::new(),
            secret if secret.len() > MAX_SECRET_LEN => return Err(ProviderError::SecretTooLong(name)),
            secret => secret.to_owned(),
        };
        let open_mode = if self.open_mode == OPEN_NEW_TAB { OPEN_NEW_TAB } else { OPEN_EMBED };
        Ok(Self {
            id: self.id.clone(),
            name,
            enabled: self.enabled,
            kind: self.kind.clone(),
            url,
            secret: if self.kind == KIND_ONLYOFFICE { secret } else { String::new() },
            has_secret: false,
            extensions,
            max_bytes: self.max_bytes,
            open_mode: open_mode.to_owned(),
        })
    }

    /// What the admin console reads back: secrets replaced by a flag.
    pub fn sanitized(&self) -> Self {
        Self { secret: String::new(), has_secret: !self.secret.is_empty(), ..self.clone() }
    }

    /// What the share page needs. WOPI discovery stays on the server.
    pub fn public_config(&self) -> serde_json::Value {
        serde_json::json!({
            "id": self.id,
            "kind": self.kind,
            "name": self.name,
            "url": if self.kind == KIND_WOPI { "" } else { self.url.as_str() },
            "extensions": self.extensions,
            "max_bytes": self.max_bytes,
            "open_mode": if self.opens_embedded() { OPEN_EMBED } else { OPEN_NEW_TAB },
        })
    }
}

/// Validates the service list, keeping secrets left blank, and checks that
/// services which fetch from this server know its public address.
pub fn normalize_providers(
    providers: &[ExternalProvider],
    previous: &[ExternalProvider],
    public_origin: &str,
) -> Result<Vec<ExternalProvider>, ProviderError> {
    if providers.len() > MAX_PROVIDERS {
        return Err(ProviderError::TooMany);
    }
    let mut out: Vec<ExternalProvider> = Vec::with_capacity(providers.len());
    for provider in providers {
        let id = clean_id(&provider.id)
            .filter(|id| !out.iter().any(|p| &p.id == id))
            .unwrap_or_else(random_id);
        let before = previous.iter().find(|p| p.id == id && p.kind == provider.kind);
        let next = ExternalProvider { id, ..provider.clone() }.normalized(before)?;
        if next.enabled && next.known() && public_origin.is_empty() {
            return Err(ProviderError::MissingPublicOrigin(next.name));
        }
        out.push(next);
    }
    Ok(out)
}

/// Origins the share page must allow for the enabled services.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct ProviderOrigins {
    pub frame: Vec<String>,
    pub script: Vec<String>,
    pub form: Vec<String>,
}

pub fn provider_origins(providers: &[ExternalProvider]) -> ProviderOrigins {
    let mut origins = ProviderOrigins::default();
    let push = |list: &mut Vec<String>, origin: &str| {
        if !list.iter().any(|o| o == origin) {
            list.push(origin.to_owned());
        }
    };
    for provider in providers.iter().filter(|p| p.enabled && p.known() && p.opens_embedded()) {
        let Some(origin) = provider.origin() else { continue };
        push(&mut origins.frame, &origin);
        match provider.kind.as_str() {
            KIND_ONLYOFFICE => push(&mut origins.script, &origin),
            KIND_WOPI => push(&mut origins.form, &origin),
            _ => {}
        }
    }
    origins
}

#[cfg(test)]
mod tests {
    use super::*;

    fn provider(kind: &str, url: &str) -> ExternalProvider {
        ExternalProvider {
            id: String::new(),
            name: String::new(),
            enabled: true,
            kind: kind.into(),
            url: url.into(),
            secret: String::new(),
            has_secret: false,
            extensions: vec!["docx".into()],
            max_bytes: 1024,
            open_mode: String::new(),
        }
    }

    #[test]
    fn templates_keep_placeholders_out_of_the_host() {
        assert!(clean_template("https://view.officeapps.live.com/op/embed.aspx?src={url}").is_some());
        assert!(clean_template("https://viewer.example/{url_base64}").is_some());
        assert!(clean_template("https://{name}.example/?u={url}").is_none());
        assert!(clean_template("https://a@evil.example/?u={url}").is_none());
        assert!(clean_template("https://viewer.example/?u=x").is_none(), "no file placeholder");
        assert!(clean_template("javascript:alert({url})").is_none());
    }

    #[test]
    fn public_origin_is_a_bare_origin() {
        assert_eq!(normalize_public_origin(" https://Drop.Example.com/ ").unwrap(), "https://drop.example.com");
        assert_eq!(normalize_public_origin("").unwrap(), "");
        assert!(normalize_public_origin("https://drop.example.com/app").is_err());
        assert!(normalize_public_origin("ftp://drop.example.com").is_err());
    }

    #[test]
    fn preview_origins_are_separate_and_matched_by_host() {
        assert_eq!(normalize_preview_origin("https://Preview.example.net/", "").unwrap(), "https://preview.example.net");
        assert_eq!(normalize_preview_origin("", "https://drop.example").unwrap(), "");
        assert_eq!(
            normalize_preview_origin("https://drop.example", "https://drop.example"),
            Err(ProviderError::PreviewOriginNotSeparate)
        );
        assert!(normalize_preview_origin("https://p.example/x", "").is_err());
        assert!(host_matches("https://preview.example.net", "PREVIEW.example.net"));
        assert!(host_matches("https://preview.example.net", "preview.example.net:443"));
        assert!(!host_matches("https://preview.example.net", "preview.example.net:8443"));
        assert!(host_matches("http://192.168.1.5:8081", "192.168.1.5:8081"));
        assert!(!host_matches("http://192.168.1.5:8081", "192.168.1.5"));
        assert!(!host_matches("http://192.168.1.5:8081", "evil/x@192.168.1.5:8081"));
    }

    #[test]
    fn services_need_the_public_origin_and_keep_blank_secrets() {
        let mut office = provider(KIND_ONLYOFFICE, "https://office.example/");
        office.secret = "s3cret".into();
        assert_eq!(
            normalize_providers(std::slice::from_ref(&office), &[], ""),
            Err(ProviderError::MissingPublicOrigin("OnlyOffice".into()))
        );
        let saved = normalize_providers(&[office], &[], "https://drop.example").unwrap();
        assert_eq!(saved[0].url, "https://office.example");
        assert_eq!(saved[0].id.len(), 12);
        let mut blank = saved[0].sanitized();
        assert!(blank.has_secret);
        assert!(blank.secret.is_empty());
        blank.has_secret = false;
        let kept = normalize_providers(&[blank], &saved, "https://drop.example").unwrap();
        assert_eq!(kept[0].secret, "s3cret");
        assert!(!kept[0].public_config().to_string().contains("s3cret"));
    }

    #[test]
    fn claims_respect_switches_sizes_and_extensions() {
        let mut kk = provider(KIND_KKFILEVIEW, "https://kk.example");
        assert!(kk.claims("Report.DOCX", 1024));
        assert!(!kk.claims("report.docx", 1025));
        assert!(!kk.claims("report.pdf", 1));
        kk.enabled = false;
        assert!(!kk.claims("report.docx", 1));
        let future = provider("hologram", "https://h.example");
        assert!(!future.claims("report.docx", 1));
        assert_eq!(normalize_providers(std::slice::from_ref(&future), &[], "").unwrap()[0].kind, "hologram");
    }

    #[test]
    fn share_page_origins_follow_kinds_and_open_modes() {
        let mut tab = provider(KIND_URL_TEMPLATE, "https://tab.example/?u={url}");
        tab.open_mode = OPEN_NEW_TAB.into();
        let mut wopi = provider(KIND_WOPI, "https://collabora.example/hosting/discovery");
        wopi.open_mode = OPEN_NEW_TAB.into();
        let origins = provider_origins(&[
            provider(KIND_ONLYOFFICE, "https://office.example/docs"),
            tab,
            wopi,
            provider(KIND_KKFILEVIEW, "http://kk.example:8012/preview"),
        ]);
        assert_eq!(origins.frame, ["https://office.example", "https://collabora.example", "http://kk.example:8012"]);
        assert_eq!(origins.script, ["https://office.example"]);
        assert_eq!(origins.form, ["https://collabora.example"]);
    }
}
