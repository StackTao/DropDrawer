//! Share page previews, preview assets and the separate preview origin.

use super::*;

#[tokio::test]
#[ignore = "requires Playwright Chromium and WebKit (see ci.yml)"]
async fn public_preview_browser_smoke() {
    use dropdrawer_server::{preview_providers::ExternalProvider, preview_settings::PreviewSettings};
    let (app, state, _tmp) = spawn_test_server().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    // Two external services on the test origin; smoke.mjs serves their pages.
    let service = |id: &str, kind: &str, url: String, ext: &str| ExternalProvider {
        id: id.into(), name: id.into(), enabled: true, kind: kind.into(), url, secret: String::new(),
        has_secret: false, extensions: vec![ext.into()], max_bytes: 1024 * 1024, open_mode: String::new(),
    };
    let mut settings = state.runtime_settings();
    // Exercise all viewers, including advanced formats disabled on fresh installs.
    for format in &mut settings.preview.builtin {
        format.enabled = true;
    }
    settings.preview.interactive_html.enabled = true;
    // Same server under another host name: a separate origin for page scripts.
    let preview_origin = origin.replace("127.0.0.1", "localhost");
    settings.preview.interactive_html.preview_origin = preview_origin.clone();
    settings.preview.public_origin = origin.clone();
    settings.preview.providers = vec![
        service("Viewer", "url_template", format!("{origin}/fake-viewer?src={{url}}&n={{name}}"), "odt"),
        service("Docs", "onlyoffice", format!("{origin}/oo"), "pptx"),
    ];
    settings.preview = settings.preview.normalized(&PreviewSettings::default()).unwrap();
    state.apply_and_persist_settings(settings).unwrap();
    let server = tokio::spawn(async move {
        let service = app.into_make_service_with_connect_info::<std::net::SocketAddr>();
        axum::serve(listener, service).await.unwrap();
    });
    let status = tokio::process::Command::new("node")
        .arg("../../scripts/preview-assets/smoke.mjs")
        .arg(origin)
        .arg(preview_origin)
        .status().await.unwrap();
    server.abort();
    assert!(status.success());
}

#[tokio::test]
async fn document_preview_assets_are_embedded_and_typed() {
    let (app, _, _tmp) = spawn_test_server().await;
    let page = app.clone().oneshot(Request::builder().uri("/s/abcdefgh")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(page.headers()["x-dns-prefetch-control"], "off");
    let html = axum::body::to_bytes(page.into_body(), 1024 * 1024).await.unwrap();
    let version = std::str::from_utf8(&html).unwrap().split("/api/preview/docs/")
        .nth(1).unwrap().split('/').next().unwrap();
    assert_eq!(version.len(), 64);
    let base = format!("/api/preview/docs/{version}");
    let stale = app.clone().oneshot(Request::builder().uri("/api/preview/docs/old/viewer.mjs")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(stale.status(), StatusCode::NOT_FOUND);
    for (name, mime) in [
        ("viewer.mjs", "text/javascript"),
        ("share-viewer.js", "text/javascript"),
        ("pdf.min.mjs", "text/javascript"),
        ("pdf.worker.min.mjs", "text/javascript"),
        ("office.js", "text/javascript"),
        ("pdf_viewer.mjs", "text/javascript"),
        ("pdf_viewer.css", "text/css"),
        ("cmap-UniGB-UCS2-H.bcmap", "application/octet-stream"),
        ("font-FoxitFixed.pfb", "application/octet-stream"),
        ("LICENSES.txt", "text/plain"),
        ("images.mjs", "text/javascript"),
        ("text.mjs", "text/javascript"),
        ("highlight.mjs", "text/javascript"),
        ("markdown.mjs", "text/javascript"),
        ("papaparse.mjs", "text/javascript"),
        ("docx.mjs", "text/javascript"),
        ("utif.mjs", "text/javascript"),
        ("panzoom.mjs", "text/javascript"),
        ("libheif.js", "text/javascript"),
        ("libheif.wasm", "application/wasm"),
        ("archive.mjs", "text/javascript"),
        ("epub.mjs", "text/javascript"),
        ("model.mjs", "text/javascript"),
        ("font.mjs", "text/javascript"),
        ("fflate.mjs", "text/javascript"),
        ("three-addons.mjs", "text/javascript"),
    ] {
        let response = app.clone().oneshot(Request::builder()
            .uri(format!("{base}/{name}"))
            .header(header::ACCEPT_ENCODING, "gzip")
            .body(Body::empty()).unwrap()).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK, "{name}");
        assert_eq!(response.headers()["cache-control"], "public, max-age=31536000, immutable");
        assert_eq!(response.headers()["content-encoding"], "gzip");
        assert!(response.headers().get_all(header::VARY).iter().any(|value|
            value.to_str().unwrap().to_ascii_lowercase().contains("accept-encoding")));
        assert!(response.headers()["content-type"].to_str().unwrap().starts_with(mime));
        assert_eq!(response.headers()["x-content-type-options"], "nosniff");
        assert_eq!(response.headers()["content-security-policy"], "default-src 'none'; script-src 'self'");
    }
    // Only the HEIC worker may compile WebAssembly and fetch its module.
    let worker = app.clone().oneshot(Request::builder().uri(format!("{base}/heic_worker.js"))
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(worker.headers()["content-security-policy"],
        "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self'");
    let licenses = app.clone().oneshot(Request::builder().uri(format!("{base}/LICENSES.txt"))
        .body(Body::empty()).unwrap()).await.unwrap();
    let licenses = axum::body::to_bytes(licenses.into_body(), 4 * 1024 * 1024).await.unwrap();
    let licenses = String::from_utf8_lossy(&licenses);
    for notice in ["libde265", "GNU LESSER GENERAL PUBLIC LICENSE", "node_modules/highlight.js/", "node_modules/dompurify/", "node_modules/docx-preview/"] {
        assert!(licenses.contains(notice), "{notice}");
    }
    let response = app.oneshot(Request::builder()
        .uri(format!("{base}/unknown.js"))
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn preview_module_is_public_and_versioned() {
    let (app, _, _tmp) = spawn_test_server().await;
    let response = app.oneshot(Request::builder()
        .uri("/api/preview/three-0.160.0.js")
        .body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()["content-type"], "text/javascript; charset=utf-8");
    let bytes = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let module = std::str::from_utf8(&bytes).unwrap();
    assert!(module.contains("MIT License"));
    assert!(module.contains("REVISION"));
}

#[tokio::test]
async fn admin_preview_settings_shape_the_share_page() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let share_page_config = |app: Router| async move {
        let response = app.oneshot(Request::get("/s/abcdefgh").body(Body::empty()).unwrap()).await.unwrap();
        let html = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
        let html = String::from_utf8(html.to_vec()).unwrap();
        let block = html.split(r#"<script type="application/json" id="preview-config">"#).nth(1).unwrap();
        serde_json::from_str::<serde_json::Value>(block.split("</script>").next().unwrap()).unwrap()
    };

    let defaults = share_page_config(app.clone()).await;
    assert_eq!(defaults["enabled"], true);
    assert_eq!(defaults["interactive_html"], false, "page scripts are opt-in");
    let (_, saved): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    assert_eq!(saved["preview"]["builtin"].as_array().unwrap().len(), 11);
    assert_eq!(saved["preview_defaults"][1]["category"], "pdf");

    // Extensions are cleaned up, and a disabled category disappears from the page.
    let mut preview = saved["preview"].clone();
    preview["builtin"][0]["enabled"] = json!(false);
    preview["builtin"][3]["extensions"] = json!([".CONF", "txt", "conf"]);
    preview["interactive_html"]["enabled"] = json!(true);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    assert_eq!(share_page_config(app.clone()).await["interactive_html"], false, "scripts need a preview origin");
    preview["interactive_html"]["preview_origin"] = json!("https://preview.example.net/");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    let config = share_page_config(app.clone()).await;
    let categories: Vec<&str> = config["formats"].as_array().unwrap().iter()
        .map(|f| f["category"].as_str().unwrap()).collect();
    assert!(!categories.contains(&"image"));
    let text = config["formats"].as_array().unwrap().iter().find(|f| f["category"] == "text").unwrap();
    assert_eq!(text["extensions"], json!(["conf", "txt"]));
    assert_eq!(config["interactive_html"], true);
    assert_eq!(config["preview_origin"], "https://preview.example.net");

    // Invalid settings are refused with a readable message and nothing changes.
    let mut bad = preview.clone();
    bad["builtin"][1]["extensions"] = json!(["pdf", "../x"]);
    let mut payload = admin_settings_payload();
    payload["preview"] = bad;
    let (status, body) = send_raw(&app, "PUT", "/api/admin/settings", Some(&admin), Some(payload)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("扩展名"));
    let mut clash = preview.clone();
    clash["builtin"][2]["extensions"] = json!(["pdf"]);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": clash })).await, StatusCode::BAD_REQUEST);

    // The master switch removes every preview action.
    preview["enabled"] = json!(false);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    let config = share_page_config(app.clone()).await;
    assert_eq!(
        config,
        json!({"enabled": false, "formats": [], "providers": [], "public_origin": "", "interactive_html": false, "preview_origin": ""})
    );

    let response = app.oneshot(Request::get("/admin/assets/admin-preview.js").body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
}

#[tokio::test]
async fn interactive_previews_run_only_on_the_separate_preview_origin() {
    let (app, _state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let get = |app: Router, host: &'static str, method: &'static str, uri: &'static str| async move {
        app.oneshot(Request::builder().method(method).uri(uri).header(header::HOST, host)
            .body(Body::empty()).unwrap()).await.unwrap()
    };
    let (_, saved): (_, serde_json::Value) =
        send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    let mut preview = saved["preview"].clone();
    preview["interactive_html"]["enabled"] = json!(true);

    // The console's own host, or the public address, can never be the preview origin.
    let mut payload = admin_settings_payload();
    preview["interactive_html"]["preview_origin"] = json!("http://drawer.example");
    payload["preview"] = preview.clone();
    let response = app.clone().oneshot(Request::put("/api/admin/settings")
        .header(header::HOST, "drawer.example")
        .header(header::AUTHORIZATION, format!("Bearer {admin}"))
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(serde_json::to_vec(&payload).unwrap())).unwrap()).await.unwrap();
    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    let mut same = preview.clone();
    same["public_origin"] = json!("https://drop.example.com");
    same["interactive_html"]["preview_origin"] = json!("https://drop.example.com");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": same })).await, StatusCode::BAD_REQUEST);
    preview["interactive_html"]["preview_origin"] = json!("https://preview.example.net");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);

    // The share page may keep its link to the preview tab it opens.
    let page = get(app.clone(), "drawer.example", "GET", "/s/abcdefgh").await;
    assert_eq!(page.headers()["cross-origin-opener-policy"], "same-origin-allow-popups");

    let dedicated = dropdrawer_server::routes::preview_router(_state.clone());
    assert_eq!(get(dedicated.clone(), "preview.example.net", "GET", "/").await.status(), StatusCode::OK);
    assert_eq!(get(dedicated.clone(), "drawer.example", "GET", "/health").await.status(), StatusCode::NOT_FOUND);
    let module = get(dedicated, "preview.example.net", "GET", "/api/preview/three-0.160.0.js").await;
    assert_eq!(module.headers()[header::ACCESS_CONTROL_ALLOW_ORIGIN], "*");

    // On the preview origin only the preview page and Three.js exist.
    for host in ["preview.example.net", "PREVIEW.example.net:443"] {
        let shell = get(app.clone(), host, "GET", "/").await;
        assert_eq!(shell.status(), StatusCode::OK, "{host}");
        let headers = shell.headers().clone();
        let csp = headers["content-security-policy"].to_str().unwrap();
        for directive in ["webrtc 'block'", "connect-src 'none'", "frame-ancestors 'none'", "form-action 'none'", "worker-src 'none'"] {
            assert!(csp.contains(directive), "{directive}");
        }
        assert_eq!(headers["clear-site-data"], "\"storage\"");
        assert_eq!(headers["cache-control"], "no-store");
        assert!(headers.get("cross-origin-opener-policy").is_none());
        let body = axum::body::to_bytes(shell.into_body(), 1024 * 1024).await.unwrap();
        let body = String::from_utf8(body.to_vec()).unwrap();
        assert!(body.contains("dropdrawer-preview-content"));
        assert!(!body.contains("__"), "every placeholder is filled");
    }
    let module = get(app.clone(), "preview.example.net", "GET", "/api/preview/three-0.160.0.js").await;
    assert_eq!(module.status(), StatusCode::OK);
    for (method, uri) in [("GET", "/s/abcdefgh"), ("GET", "/api/auth/config"), ("GET", "/admin"),
        ("GET", "/health"), ("POST", "/"), ("GET", "/api/s/abcdefgh/meta"), ("GET", "/index.html")] {
        let response = get(app.clone(), "preview.example.net", method, uri).await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "{method} {uri}");
    }
    // The main origin never serves the preview page.
    let main = get(app.clone(), "drawer.example", "GET", "/").await;
    let body = axum::body::to_bytes(main.into_body(), 1024 * 1024).await.unwrap();
    assert!(!String::from_utf8_lossy(&body).contains("dropdrawer-preview-content"));

    // Embedded viewers require an explicit, matching share origin on both sides.
    preview["public_origin"] = json!("https://drawer.example");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    for (host, path, directive) in [
        ("drawer.example", "/s/abcdefgh", "frame-src https://preview.example.net"),
        ("preview.example.net", "/", "frame-ancestors https://drawer.example"),
    ] {
        let response = get(app.clone(), host, "GET", path).await;
        let policy = response.headers()["content-security-policy"].to_str().unwrap();
        assert!(policy.split("; ").any(|part| part == directive), "{policy}");
    }

    // Turning page scripts off closes the preview origin too.
    preview["interactive_html"]["enabled"] = json!(false);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);
    assert_eq!(get(app.clone(), "preview.example.net", "GET", "/").await.status(), StatusCode::NOT_FOUND);
    let page = get(app.clone(), "drawer.example", "GET", "/s/abcdefgh").await;
    assert_eq!(page.headers()["cross-origin-opener-policy"], "same-origin");
}

#[tokio::test]
async fn admin_preview_services_keep_secrets_and_shape_the_share_page_policy() {
    let (app, state, _tmp) = admin_test_server();
    let admin = admin_login(&app).await;
    let (_, saved): (_, serde_json::Value) = send_json(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    let mut preview = saved["preview"].clone();
    preview["providers"] = json!([{
        "kind": "onlyoffice", "name": "Docs", "url": "https://office.example/", "secret": "oo-secret",
        "extensions": ["DOCX"], "max_bytes": 1048576,
    }]);
    // Services download from this server, so they need its public address.
    let mut payload = admin_settings_payload();
    payload["preview"] = preview.clone();
    let (status, body) = send_raw(&app, "PUT", "/api/admin/settings", Some(&admin), Some(payload)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(String::from_utf8_lossy(&body).contains("公网地址"));
    preview["public_origin"] = json!("https://Drop.example/");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": preview })).await, StatusCode::OK);

    // The console reads back a flag, never the secret.
    let (status, raw) = send_raw(&app, "GET", "/api/admin/settings", Some(&admin), None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(!String::from_utf8_lossy(&raw).contains("oo-secret"));
    let saved: serde_json::Value = serde_json::from_slice(&raw).unwrap();
    let provider = &saved["preview"]["providers"][0];
    assert_eq!(provider["has_secret"], true);
    assert_eq!(provider["url"], "https://office.example");
    assert_eq!(provider["extensions"], json!(["docx"]));
    assert_eq!(saved["preview"]["public_origin"], "https://drop.example");

    // Saving again with the secret left blank keeps it.
    let mut again = saved["preview"].clone();
    again["providers"][0]["name"] = json!("Docs 2");
    assert_eq!(put_settings(&app, &admin, json!({ "preview": again })).await, StatusCode::OK);
    let stored = state.runtime_settings().preview;
    assert_eq!((stored.providers[0].name.as_str(), stored.providers[0].secret.as_str()), ("Docs 2", "oo-secret"));

    // The share page allows the service's origin and never sees the secret.
    let response = app.clone().oneshot(Request::get("/s/abcdefgh").body(Body::empty()).unwrap()).await.unwrap();
    let csp = response.headers()["content-security-policy"].to_str().unwrap().to_owned();
    assert!(csp.contains("script-src 'self' 'unsafe-inline' https://office.example;"), "{csp}");
    assert!(csp.contains("frame-src https://office.example;"), "{csp}");
    assert!(csp.contains("form-action 'none'"), "{csp}");
    let html = axum::body::to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let html = String::from_utf8_lossy(&html);
    assert!(!html.contains("oo-secret"));
    assert!(html.contains(r#""public_origin":"https://drop.example""#));

    // A template that could choose the host is refused.
    let mut bad = again.clone();
    bad["providers"] = json!([{ "kind": "url_template", "url": "https://{name}.example/?u={url}", "extensions": ["pdf"] }]);
    assert_eq!(put_settings(&app, &admin, json!({ "preview": bad })).await, StatusCode::BAD_REQUEST);

    // Only super admins decide where shared files are sent.
    let (status, _) = send_raw(&app, "POST", "/api/admin/admins", Some(&admin),
        Some(json!({"username": "operator", "password": "correct horse battery", "role": "admin"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, login): (_, serde_json::Value) = send_json(&app, "POST", "/api/admin/login", None,
        Some(json!({"username": "operator", "password": "correct horse battery"}))).await;
    let operator = login["token"].as_str().unwrap().to_string();
    let mut renamed = again.clone();
    renamed["providers"][0]["name"] = json!("Elsewhere");
    assert_eq!(put_settings(&app, &operator, json!({ "preview": renamed })).await, StatusCode::FORBIDDEN);
    assert_eq!(put_settings(&app, &operator, json!({ "preview": again })).await, StatusCode::OK, "unchanged services");
    let (status, _) = send_raw(&app, "POST", "/api/admin/preview/test", Some(&operator),
        Some(json!({"kind": "url_template", "url": "https://v.example/?u={url}"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, result): (_, serde_json::Value) = send_json(&app, "POST", "/api/admin/preview/test", Some(&admin),
        Some(json!({"kind": "url_template", "url": "https://v.example/?u={url}"}))).await;
    assert_eq!((status, result["ok"].clone()), (StatusCode::OK, json!(true)));
}
