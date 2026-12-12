//! Admin-configurable file previews on public share pages.
//!
//! Categories are stored as strings so a settings blob written by a newer
//! server never fails to parse on an older one (which would reset every
//! runtime setting to its defaults). Unknown categories are kept but ignored.

use serde::{Deserialize, Serialize};

use crate::preview_providers::{self, ExternalProvider, ProviderError};

const MB: u64 = 1024 * 1024;
/// No built-in viewer reads more than this into the browser at once.
pub const MAX_PREVIEW_BYTES: u64 = 2048 * MB;
const MAX_EXTENSION_LEN: usize = 16;

/// Categories the share page can render, with their default extensions and size caps.
const DEFAULT_FORMATS: &[(&str, &[&str], u64)] = &[
    (
        "image",
        &["png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "ico", "svg", "tif", "tiff", "heic", "heif"],
        20 * MB,
    ),
    ("pdf", &["pdf"], 50 * MB),
    ("office", &["doc", "docx", "xls", "xlsx", "ppt", "pptx"], 20 * MB),
    (
        "text",
        &[
            "txt", "md", "markdown", "json", "csv", "tsv", "log", "xml", "yaml", "yml", "toml",
            "ini", "conf", "css", "scss", "less", "js", "jsx", "ts", "tsx", "py", "rs", "go", "java",
            "kt", "swift", "dart", "c", "h", "cpp", "hpp", "cs", "rb", "php", "lua", "sql", "sh",
            "ps1", "bat", "diff", "patch",
        ],
        2 * MB,
    ),
    ("html", &["html", "htm"], 2 * MB),
    // Played from ranged reads of the cloud copy, so size matters little.
    ("video", &["mp4", "m4v", "mov", "webm", "ogv"], 2048 * MB),
    ("audio", &["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus"], 500 * MB),
    // Listed from ranged reads of the central directory, so size matters little.
    ("archive", &["zip"], 2048 * MB),
    ("epub", &["epub"], 50 * MB),
    ("model", &["glb", "gltf", "stl", "obj"], 50 * MB),
    ("font", &["ttf", "otf", "woff", "woff2"], 20 * MB),
];

/// Categories a fresh install leaves off: they run more code in the visitor's
/// browser for files people rarely share. Saved settings keep their own choice.
const OFF_BY_DEFAULT: &[&str] = &["html", "epub", "model", "font"];

pub fn known_category(category: &str) -> bool {
    DEFAULT_FORMATS.iter().any(|(name, _, _)| *name == category)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BuiltinFormat {
    pub category: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub extensions: Vec<String>,
    #[serde(default)]
    pub max_bytes: u64,
}

impl BuiltinFormat {
    fn default_for(category: &str) -> Option<Self> {
        DEFAULT_FORMATS
            .iter()
            .find(|(name, _, _)| *name == category)
            .map(|(name, extensions, max_bytes)| Self {
                category: (*name).to_owned(),
                enabled: !OFF_BY_DEFAULT.contains(name),
                extensions: extensions.iter().map(|ext| (*ext).to_owned()).collect(),
                max_bytes: *max_bytes,
            })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractiveHtml {
    /// Lets visitors run the sender's scripts. Off by default.
    #[serde(default)]
    pub enabled: bool,
    /// A separate origin served by this server (e.g. `https://preview.example.net`),
    /// where scripts run in a new tab that can never reach the share page.
    /// Without one, HTML only previews statically.
    #[serde(default)]
    pub preview_origin: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreviewSettings {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_formats")]
    pub builtin: Vec<BuiltinFormat>,
    #[serde(default)]
    pub interactive_html: InteractiveHtml,
    /// Optional external viewers, in order of preference for the external action.
    #[serde(default)]
    pub providers: Vec<ExternalProvider>,
    /// How external services reach this server, e.g. `https://drop.example.com`.
    #[serde(default)]
    pub public_origin: String,
}

impl Default for PreviewSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            builtin: default_formats(),
            interactive_html: InteractiveHtml::default(),
            providers: Vec::new(),
            public_origin: String::new(),
        }
    }
}

/// How a file is previewed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreviewTarget {
    Builtin(String),
    External(ExternalProvider),
}

fn default_true() -> bool {
    true
}

pub fn default_formats() -> Vec<BuiltinFormat> {
    DEFAULT_FORMATS
        .iter()
        .filter_map(|(name, _, _)| BuiltinFormat::default_for(name))
        .collect()
}

/// Lowercases, strips leading dots and drops duplicates. Rejects anything
/// that is not a short alphanumeric extension.
pub fn normalize_extensions(raw: &[String]) -> Result<Vec<String>, String> {
    let mut out: Vec<String> = Vec::new();
    for entry in raw {
        for part in entry.split([',', ';', '\n', ' ']) {
            let ext = part.trim().trim_start_matches('.').to_ascii_lowercase();
            if ext.is_empty() {
                continue;
            }
            if ext.len() > MAX_EXTENSION_LEN || !ext.bytes().all(|b| b.is_ascii_alphanumeric()) {
                return Err(ext);
            }
            if !out.contains(&ext) {
                out.push(ext);
            }
        }
    }
    Ok(out)
}

impl PreviewSettings {
    /// Stored formats plus defaults for categories added since they were saved.
    pub fn builtin_formats(&self) -> Vec<BuiltinFormat> {
        let mut formats = self.builtin.clone();
        for (name, _, _) in DEFAULT_FORMATS {
            if !formats.iter().any(|f| f.category == *name)
                && let Some(format) = BuiltinFormat::default_for(name)
            {
                formats.push(format);
            }
        }
        formats
    }

    /// The settings as the admin console shows them: every category listed,
    /// service secrets replaced by a flag.
    pub fn with_defaults_filled(&self) -> Self {
        Self {
            builtin: self.builtin_formats(),
            providers: self.providers.iter().map(ExternalProvider::sanitized).collect(),
            ..self.clone()
        }
    }

    /// Normalizes extensions and fills in missing categories. Service secrets
    /// left blank are taken from `previous`. Returns the offending value when
    /// the settings cannot be saved as they are.
    pub fn normalized(&self, previous: &PreviewSettings) -> Result<Self, PreviewSettingsError> {
        let public_origin = preview_providers::normalize_public_origin(&self.public_origin)?;
        let providers = preview_providers::normalize_providers(&self.providers, &previous.providers, &public_origin)?;
        let interactive_html = InteractiveHtml {
            enabled: self.interactive_html.enabled,
            preview_origin: preview_providers::normalize_preview_origin(
                &self.interactive_html.preview_origin,
                &public_origin,
            )?,
        };
        let mut builtin = Vec::new();
        for format in self.builtin_formats() {
            if builtin.iter().any(|f: &BuiltinFormat| f.category == format.category) {
                continue;
            }
            let extensions = normalize_extensions(&format.extensions)
                .map_err(PreviewSettingsError::InvalidExtension)?;
            if known_category(&format.category)
                && (format.max_bytes == 0 || format.max_bytes > MAX_PREVIEW_BYTES)
            {
                return Err(PreviewSettingsError::InvalidSize(format.category));
            }
            builtin.push(BuiltinFormat { extensions, ..format });
        }
        let next = Self { builtin, providers, public_origin, interactive_html, ..self.clone() };
        if let Some(ext) = next.duplicate_extension() {
            return Err(PreviewSettingsError::DuplicateExtension(ext));
        }
        Ok(next)
    }

    /// An extension claimed by two enabled categories would be ambiguous.
    fn duplicate_extension(&self) -> Option<String> {
        let mut seen: Vec<&str> = Vec::new();
        for format in self.builtin.iter().filter(|f| f.enabled && known_category(&f.category)) {
            for ext in &format.extensions {
                if seen.contains(&ext.as_str()) {
                    return Some(ext.clone());
                }
                seen.push(ext);
            }
        }
        None
    }

    /// Prefer local rendering. A configured external viewer remains an explicit choice.
    pub fn target_for(&self, name: &str, size: u64, cloud_copy: bool) -> Option<PreviewTarget> {
        if !self.enabled {
            return None;
        }
        if let Some(category) = self.category_for(name, size) {
            return Some(PreviewTarget::Builtin(category));
        }
        if cloud_copy && let Some(provider) = self.providers.iter().find(|p| p.claims(name, size)) {
            return Some(PreviewTarget::External(provider.clone()));
        }
        None
    }

    /// An enabled external service by ID that claims `name` at `size`.
    pub fn provider_for(&self, id: &str, name: &str, size: u64) -> Option<&ExternalProvider> {
        self.enabled.then_some(())?;
        self.providers.iter().find(|p| p.id == id && p.claims(name, size))
    }

    /// The category that previews `name` at `size`, if any.
    pub fn category_for(&self, name: &str, size: u64) -> Option<String> {
        if !self.enabled {
            return None;
        }
        let (_, ext) = name.rsplit_once('.')?;
        let ext = ext.to_ascii_lowercase();
        self.builtin_formats()
            .into_iter()
            .find(|f| f.enabled && known_category(&f.category) && f.extensions.contains(&ext))
            .filter(|f| size <= f.max_bytes)
            .map(|f| f.category)
    }

    /// What the share page needs, without anything an admin did not enable.
    pub fn public_config(&self) -> serde_json::Value {
        let formats: Vec<serde_json::Value> = if self.enabled {
            self.builtin_formats()
                .into_iter()
                .filter(|f| f.enabled && known_category(&f.category) && !f.extensions.is_empty())
                .map(|f| {
                    serde_json::json!({
                        "category": f.category,
                        "extensions": f.extensions,
                        "max_bytes": f.max_bytes,
                    })
                })
                .collect()
        } else {
            Vec::new()
        };
        let providers: Vec<serde_json::Value> = if self.enabled {
            self.providers
                .iter()
                .filter(|p| p.enabled && p.known() && !p.extensions.is_empty())
                .map(ExternalProvider::public_config)
                .collect()
        } else {
            Vec::new()
        };
        serde_json::json!({
            "enabled": self.enabled && !(formats.is_empty() && providers.is_empty()),
            "formats": formats,
            "providers": providers,
            "public_origin": self.public_origin,
            "interactive_html": self.runs_scripts(),
            "preview_origin": if self.runs_scripts() { self.interactive_html.preview_origin.as_str() } else { "" },
        })
    }

    /// Scripts run only on the separate preview origin, never on the share page.
    pub fn runs_scripts(&self) -> bool {
        self.enabled && self.interactive_html.enabled && !self.interactive_html.preview_origin.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreviewSettingsError {
    InvalidExtension(String),
    DuplicateExtension(String),
    InvalidSize(String),
    Provider(ProviderError),
}

impl From<ProviderError> for PreviewSettingsError {
    fn from(error: ProviderError) -> Self {
        Self::Provider(error)
    }
}

impl PreviewSettingsError {
    pub fn message(&self) -> String {
        match self {
            Self::InvalidExtension(ext) => tf!(
                "预览扩展名「{ext}」无效，只能包含字母和数字（最多 16 个字符）",
                "The preview extension \"{ext}\" is invalid. Use up to 16 letters and digits"
            ),
            Self::DuplicateExtension(ext) => tf!(
                "扩展名「{ext}」同时出现在多个已启用的预览类别中",
                "The extension \"{ext}\" appears in more than one enabled preview category"
            ),
            Self::InvalidSize(category) => tf!(
                "预览类别「{category}」的大小上限必须在 1 字节到 2048 MB 之间",
                "The size limit for the \"{category}\" preview category must be between 1 byte and 2048 MB"
            ),
            Self::Provider(error) => error.message(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_saved_before_previews_existed_use_defaults() {
        let parsed: PreviewSettings = serde_json::from_str("{}").unwrap();
        assert!(parsed.enabled);
        assert!(!parsed.interactive_html.enabled);
        assert_eq!(parsed.category_for("Report.PDF", 1024).as_deref(), Some("pdf"));
        assert_eq!(parsed.category_for("noext", 1), None);
    }

    #[test]
    fn advanced_categories_start_off_but_saved_choices_are_kept() {
        let fresh = PreviewSettings::default();
        for category in ["html", "epub", "model", "font"] {
            let format = fresh.builtin.iter().find(|f| f.category == category).unwrap();
            assert!(!format.enabled, "{category} should be off by default");
        }
        assert_eq!(fresh.category_for("page.html", 1), None);
        assert_eq!(fresh.category_for("book.epub", 1), None);
        assert_eq!(fresh.category_for("a.png", 1).as_deref(), Some("image"));

        // A blob saved by an older server lists every category as enabled.
        let saved: PreviewSettings = serde_json::from_str(
            r#"{"builtin":[{"category":"epub","enabled":true,"extensions":["epub"],"max_bytes":1048576}]}"#,
        )
        .unwrap();
        assert_eq!(saved.category_for("book.epub", 1).as_deref(), Some("epub"));
        // Categories it never saw fall back to their new defaults.
        assert_eq!(saved.category_for("font.woff2", 1), None);
        // An entry without an "enabled" field keeps meaning on.
        let legacy: PreviewSettings =
            serde_json::from_str(r#"{"builtin":[{"category":"font","extensions":["ttf"],"max_bytes":1048576}]}"#)
                .unwrap();
        assert_eq!(legacy.category_for("a.ttf", 1).as_deref(), Some("font"));
    }

    #[test]
    fn categories_added_later_are_filled_in_and_unknown_ones_kept() {
        let parsed: PreviewSettings = serde_json::from_str(
            r#"{"builtin":[{"category":"pdf","enabled":false,"extensions":["pdf"],"max_bytes":1},
                           {"category":"hologram","extensions":["holo"],"max_bytes":1}]}"#,
        )
        .unwrap();
        let normalized = parsed.normalized(&PreviewSettings::default()).unwrap();
        assert!(normalized.builtin.iter().any(|f| f.category == "image"));
        assert!(normalized.builtin.iter().any(|f| f.category == "hologram"));
        assert_eq!(normalized.category_for("a.pdf", 1), None, "disabled category");
        assert_eq!(normalized.category_for("a.holo", 1), None, "unknown category");
    }

    #[test]
    fn extensions_are_cleaned_and_validated() {
        assert_eq!(
            normalize_extensions(&[".PNG, jpg;png".into(), " .Webp".into()]).unwrap(),
            vec!["png", "jpg", "webp"]
        );
        assert_eq!(normalize_extensions(&["tar.gz".into()]), Err("tar.gz".into()));
        assert_eq!(normalize_extensions(&["../x".into()]), Err("/x".into()));
    }

    #[test]
    fn invalid_settings_are_rejected() {
        let mut settings = PreviewSettings::default();
        settings.builtin[0].extensions.push("pdf".into());
        assert_eq!(
            settings.normalized(&PreviewSettings::default()),
            Err(PreviewSettingsError::DuplicateExtension("pdf".into()))
        );
        let mut settings = PreviewSettings::default();
        settings.builtin[1].max_bytes = 0;
        assert_eq!(settings.normalized(&PreviewSettings::default()), Err(PreviewSettingsError::InvalidSize("pdf".into())));
    }

    #[test]
    fn size_limits_and_master_switch_apply() {
        let mut settings = PreviewSettings::default();
        assert_eq!(settings.category_for("a.png", 20 * MB).as_deref(), Some("image"));
        assert_eq!(settings.category_for("a.png", 20 * MB + 1), None);
        settings.enabled = false;
        assert_eq!(settings.category_for("a.png", 1), None);
        assert_eq!(settings.public_config()["enabled"], false);
        assert_eq!(settings.public_config()["formats"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn public_config_lists_only_enabled_categories() {
        let mut settings = PreviewSettings::default();
        settings.builtin.retain(|f| f.category != "audio");
        settings.builtin[0].enabled = false;
        let config = settings.public_config();
        let categories: Vec<&str> = config["formats"]
            .as_array()
            .unwrap()
            .iter()
            .map(|f| f["category"].as_str().unwrap())
            .collect();
        assert!(!categories.contains(&"image"));
        assert!(categories.contains(&"audio"), "missing defaults are filled in");
        assert!(!categories.contains(&"html"), "off by default");
        assert_eq!(config["interactive_html"], false);
    }
}

#[cfg(test)]
mod provider_tests {
    use super::*;
    use crate::preview_providers::KIND_KKFILEVIEW;

    #[test]
    fn external_services_are_optional_for_cloud_copies() {
        let mut settings = PreviewSettings {
            public_origin: "https://drop.example".into(),
            ..PreviewSettings::default()
        };
        settings.providers.push(ExternalProvider {
            id: "kk".into(),
            name: "kk".into(),
            enabled: true,
            kind: KIND_KKFILEVIEW.into(),
            url: "https://kk.example".into(),
            secret: String::new(),
            has_secret: false,
            extensions: vec!["docx".into(), "dwg".into()],
            max_bytes: 1024,
            open_mode: String::new(),
        });
        let settings = settings.normalized(&PreviewSettings::default()).unwrap();
        assert_eq!(settings.target_for("a.docx", 10, true), Some(PreviewTarget::Builtin("office".into())));
        assert!(matches!(settings.target_for("a.dwg", 10, true), Some(PreviewTarget::External(p)) if p.id == "kk"));
        assert_eq!(settings.target_for("a.docx", 10, false), Some(PreviewTarget::Builtin("office".into())));
        assert_eq!(settings.target_for("a.docx", 4096, true), Some(PreviewTarget::Builtin("office".into())));
        assert_eq!(settings.target_for("a.dwg", 10, false), None);
        assert!(settings.provider_for("kk", "a.dwg", 10).is_some());
        assert!(settings.provider_for("kk", "a.pdf", 10).is_none());
        let config = settings.public_config();
        assert_eq!(config["providers"][0]["id"], "kk");
        assert_eq!(config["public_origin"], "https://drop.example");
    }
}
