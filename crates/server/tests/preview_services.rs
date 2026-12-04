//! External preview services on public shares: signed OnlyOffice configs and
//! the read-only WOPI host, both reading files through preview grants.

use std::sync::Arc;

use axum::{
    body::Body,
    http::{header, HeaderMap, Request, StatusCode},
    routing::get,
    Router,
};
use dropdrawer_server::{
    db::Database,
    preview_providers::ExternalProvider,
    preview_settings::PreviewSettings,
    routes::build_router,
    state::AppState,
};
use protocol::{AuthResponse, DrawerItem, ShareLinkInfo, UploadPlan};
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

const PUBLIC: &str = "https://drop.example";
const DOC: &[u8] = b"pretend-docx-bytes";

fn test_server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("test.db")).unwrap();
    let state = AppState::new(db, "test-jwt-secret".into(), tmp.path().join("local_blobs"));
    (build_router(state.clone()), state, tmp)
}

async fn request(
    app: &Router,
    method: &str,
    uri: &str,
    headers: &[(&str, &str)],
    body: Option<Value>,
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let mut builder = Request::builder().method(method).uri(uri);
    for (name, value) in headers {
        builder = builder.header(*name, *value);
    }
    let req = match body {
        Some(body) => builder
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(serde_json::to_vec(&body).unwrap()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    };
    let resp = app.clone().oneshot(req).await.unwrap();
    let (status, headers) = (resp.status(), resp.headers().clone());
    let bytes = axum::body::to_bytes(resp.into_body(), 10 * 1024 * 1024).await.unwrap();
    (status, headers, bytes.to_vec())
}

async fn post_json(app: &Router, uri: &str, token: Option<&str>, body: Value) -> (StatusCode, Value) {
    let auth = token.map(|t| format!("Bearer {t}"));
    let headers: Vec<(&str, &str)> = auth.iter().map(|a| ("authorization", a.as_str())).collect();
    let (status, _, bytes) = request(app, "POST", uri, &headers, Some(body)).await;
    (status, serde_json::from_slice(&bytes).unwrap_or_else(|_| json!(String::from_utf8_lossy(&bytes))))
}

fn provider(id: &str, kind: &str, url: &str, ext: &str, secret: &str) -> ExternalProvider {
    ExternalProvider {
        id: id.into(),
        name: id.into(),
        enabled: true,
        kind: kind.into(),
        url: url.into(),
        secret: secret.into(),
        has_secret: false,
        extensions: vec![ext.into()],
        max_bytes: 1024 * 1024,
        open_mode: String::new(),
    }
}

fn use_providers(state: &AppState, providers: Vec<ExternalProvider>) {
    let mut settings = state.runtime_settings();
    settings.preview = PreviewSettings { public_origin: PUBLIC.into(), providers, ..PreviewSettings::default() }
        .normalized(&PreviewSettings::default())
        .unwrap();
    state.apply_and_persist_settings(settings).unwrap();
}

/// A shared, cloud-backed file. Returns the share code, item ID and a grant.
async fn shared_file(app: &Router, name: &str) -> (String, String, String) {
    let (_, auth) = post_json(app, "/api/auth/register", None,
        json!({"username": format!("owner-{}", name.replace('.', "-")), "password": "test-password"})).await;
    let auth: AuthResponse = serde_json::from_value(auth).unwrap();
    let token = auth.token;
    let (status, item) = post_json(app, "/api/drawer/items", Some(&token), json!({
        "device_id": "mac", "kind": "file", "name": name, "size": DOC.len(), "transfer_mode": "cloud_cached",
    })).await;
    assert_eq!(status, StatusCode::OK);
    let item: DrawerItem = serde_json::from_value(item).unwrap();
    let (_, plan) = post_json(app, &format!("/api/drawer/items/{}/upload-plan", item.id), Some(&token), json!({})).await;
    let UploadPlan::ServerStreamPut { url, .. } = serde_json::from_value(plan).unwrap() else { panic!("local upload") };
    let put = Request::put(url).header(header::AUTHORIZATION, format!("Bearer {token}")).body(Body::from(DOC)).unwrap();
    assert_eq!(app.clone().oneshot(put).await.unwrap().status(), StatusCode::OK);
    let (_, share) = post_json(app, &format!("/api/drawer/items/{}/share", item.id), Some(&token), json!({})).await;
    let share: ShareLinkInfo = serde_json::from_value(share).unwrap();
    let (status, grant) = post_json(app, &format!("/api/s/{}/preview-grant", share.code), None, json!({"item_id": item.id})).await;
    assert_eq!(status, StatusCode::OK, "{grant}");
    (share.code, item.id, grant["grant"].as_str().unwrap().to_owned())
}

#[tokio::test]
async fn onlyoffice_gets_a_signed_view_only_config_for_the_granted_file() {
    let (app, state, _tmp) = test_server();
    use_providers(&state, vec![
        provider("oo", "onlyoffice", "https://office.example", "docx", "oo-secret"),
        provider("kk", "kkfileview", "https://kk.example", "dwg", ""),
    ]);
    let (code, item_id, grant) = shared_file(&app, "plan.docx").await;
    let session = format!("/api/s/{code}/preview-session/onlyoffice");
    let (status, config) = post_json(&app, &session, None,
        json!({"item_id": item_id, "grant": grant, "provider_id": "oo"})).await;
    assert_eq!(status, StatusCode::OK, "{config}");
    let mut validation = jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256);
    validation.required_spec_claims.clear();
    validation.validate_exp = false;
    let claims = jsonwebtoken::decode::<Value>(
        config["token"].as_str().unwrap(),
        &jsonwebtoken::DecodingKey::from_secret(b"oo-secret"),
        &validation,
    )
    .unwrap()
    .claims;
    let file_url = format!("{PUBLIC}/api/s/{code}/preview/{item_id}?grant={grant}&download=1");
    assert_eq!(claims["document"]["url"], file_url);
    assert_eq!(claims["editorConfig"]["mode"], "view");
    assert_eq!(claims["document"]["permissions"]["edit"], false);
    // The service reads exactly that URL, without counting another download.
    let (status, _, body) = request(&app, "GET", file_url.strip_prefix(PUBLIC).unwrap(), &[], None).await;
    assert_eq!((status, body.as_slice()), (StatusCode::OK, DOC));

    // Another kind of service, another file's grant or a forged grant: refused.
    for (body, expected) in [
        (json!({"item_id": item_id, "grant": grant, "provider_id": "kk"}), StatusCode::FORBIDDEN),
        (json!({"item_id": item_id, "grant": "forged", "provider_id": "oo"}), StatusCode::FORBIDDEN),
        (json!({"item_id": "other", "grant": grant, "provider_id": "oo"}), StatusCode::FORBIDDEN),
    ] {
        assert_eq!(post_json(&app, &session, None, body.clone()).await.0, expected, "{body}");
    }
    // A format only an external service opens can still be granted.
    shared_file(&app, "site.dwg").await;
}

const DISCOVERY: &str = r#"<?xml version="1.0" encoding="utf-8"?><wopi-discovery><net-zone name="external-http">
<app name="writer"><action ext="docx" name="edit" urlsrc="ORIGIN/browser/x/cool.html?"/>
<action ext="docx" name="view" urlsrc="ORIGIN/browser/x/cool.html?"/></app></net-zone></wopi-discovery>"#;

async fn spawn_discovery() -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let xml = DISCOVERY.replace("ORIGIN", &origin);
    let router = Router::new().route("/hosting/discovery", get(move || async move { xml }));
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    origin
}

#[tokio::test]
async fn wopi_host_serves_read_only_info_and_contents_to_grant_holders() {
    let (app, state, _tmp) = test_server();
    let wopi = spawn_discovery().await;
    use_providers(&state, vec![provider("w", "wopi", &format!("{wopi}/hosting/discovery"), "docx", "")]);
    let (code, item_id, grant) = shared_file(&app, "plan.docx").await;
    let (status, session) = post_json(&app, &format!("/api/s/{code}/preview-session/wopi"), None,
        json!({"item_id": item_id, "grant": grant, "provider_id": "w"})).await;
    assert_eq!(status, StatusCode::OK, "{session}");
    let file_id = format!("{code}_{item_id}");
    let wopi_src = format!("{PUBLIC}/wopi/files/{file_id}");
    assert_eq!(
        session["action_url"],
        format!("{wopi}/browser/x/cool.html?WOPISrc={}", urlencoding::encode(&wopi_src))
    );
    assert_eq!(session["access_token"], grant);
    assert!(session["access_token_ttl"].as_i64().unwrap() > chrono::Utc::now().timestamp_millis());

    let info_url = format!("/wopi/files/{file_id}?access_token={grant}");
    let (status, _, info) = request(&app, "GET", &info_url, &[], None).await;
    assert_eq!(status, StatusCode::OK);
    let info: Value = serde_json::from_slice(&info).unwrap();
    assert_eq!(info["BaseFileName"], "plan.docx");
    assert_eq!(info["Size"], DOC.len());
    assert_eq!((info["ReadOnly"].clone(), info["UserCanWrite"].clone()), (json!(true), json!(false)));
    let count = || state.db.get_share_link(&code).unwrap().unwrap().download_count;
    let contents = format!("/wopi/files/{file_id}/contents?access_token={grant}");
    assert_eq!(request(&app, "HEAD", &contents, &[], None).await.0, StatusCode::OK);
    assert_eq!(count(), 0, "metadata and HEAD do not consume a download");
    let bearer = format!("Bearer {grant}");
    let (status, headers, body) = request(&app, "GET", &format!("/wopi/files/{file_id}/contents"),
        &[("authorization", bearer.as_str())], None).await;
    assert_eq!((status, body.as_slice()), (StatusCode::OK, DOC));
    assert_eq!(headers[header::CONTENT_SECURITY_POLICY], "sandbox");
    assert_eq!(request(&app, "GET", &contents, &[], None).await.0, StatusCode::OK);
    assert_eq!(count(), 1, "repeated WOPI reads share the same charge");

    assert_eq!(request(&app, "GET", &format!("/wopi/files/{file_id}?access_token=forged"), &[], None).await.0, StatusCode::FORBIDDEN);
    assert_eq!(request(&app, "GET", &format!("/wopi/files/{file_id}"), &[], None).await.0, StatusCode::UNAUTHORIZED);
    assert_eq!(request(&app, "POST", &info_url, &[], None).await.0, StatusCode::METHOD_NOT_ALLOWED, "no locks or writes");

    // Without an enabled WOPI service the host serves nothing, even with a grant.
    use_providers(&state, vec![]);
    assert_eq!(request(&app, "GET", &info_url, &[], None).await.0, StatusCode::FORBIDDEN);
}
