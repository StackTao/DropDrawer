//! Plans and payments (docs/BILLING.md): plan limits, admin configuration,
//! signed provider callbacks applied once, and what accounts see.

use std::collections::BTreeMap;
use std::sync::Arc;

use axum::{
    body::Body,
    http::{header, Request, StatusCode},
    Router,
};
use chrono::{Duration, Utc};
use dropdrawer_server::{
    auth::hash_password,
    billing::{alipay, crypto::rsa_sign},
    db::{AdminRole, BillingOrder, Database},
    routes::build_router,
    settings::RuntimeSettings,
    state::AppState,
};
use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::Sha256;
use tempfile::TempDir;
use tower::ServiceExt;

/// Test-only keys from the billing unit tests; they sign nothing real.
const TEST_PRIVATE_KEY: &str = include_str!("../src/billing/testdata/test_rsa_pkcs8.pem");
const TEST_PUBLIC_KEY: &str = include_str!("../src/billing/testdata/test_rsa_spki.pem");
const ALIPAY_APP: &str = "2021000000000000";
const STRIPE_WEBHOOK_SECRET: &str = "whsec_test_only";

fn server() -> (Router, Arc<AppState>, TempDir) {
    let tmp = TempDir::new().unwrap();
    let db = Database::open(tmp.path().join("billing.db")).unwrap();
    db.create_admin_account("super-id", "test.super@gmail.com", &hash_password("test-super-password").unwrap(), AdminRole::Super)
        .unwrap();
    db.create_admin_account("ops-id", "test.ops@gmail.com", &hash_password("test-ops-password").unwrap(), AdminRole::Admin)
        .unwrap();
    let state = AppState::with_full_config(db, "test-jwt-secret".into(), tmp.path().join("blobs"), RuntimeSettings::default(), true);
    (build_router(state.clone()), state, tmp)
}

async fn send(app: &Router, req: Request<Body>) -> (StatusCode, Value) {
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    (status, serde_json::from_slice(&bytes).unwrap_or_else(|_| json!(String::from_utf8_lossy(&bytes))))
}

async fn call(app: &Router, method: &str, uri: &str, token: Option<&str>, body: Option<Value>) -> (StatusCode, Value) {
    let mut req = Request::builder().method(method).uri(uri).header(header::CONTENT_TYPE, "application/json");
    if let Some(token) = token {
        req = req.header(header::AUTHORIZATION, format!("Bearer {token}"));
    }
    send(app, req.body(body.map(|b| Body::from(b.to_string())).unwrap_or_else(Body::empty)).unwrap()).await
}

async fn register(app: &Router, name: &str) -> (String, String) {
    let (status, body) =
        call(app, "POST", "/api/auth/register", None, Some(json!({"username": name, "password": "test-password"}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    (body["token"].as_str().unwrap().into(), body["user"]["id"].as_str().unwrap().into())
}

async fn admin(app: &Router, user: &str, password: &str) -> String {
    let (status, body) = call(app, "POST", "/api/admin/login", None, Some(json!({"username": user, "password": password}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["token"].as_str().unwrap().into()
}

fn billing_settings() -> Value {
    json!({
        "enabled": true,
        "public_origin": "https://drop.example.com",
        "currency": "CNY",
        "plans": [
            {"id": "free", "name": "Free", "is_default": true, "limits": {"max_items": 2}},
            {"id": "pro", "name": "Pro", "price_cents": 1200, "period_days": 30, "stripe_price_id": "price_test",
             "limits": {"max_items": 100, "max_teams": 1}, "features": {"teams": true}}
        ],
        "alipay": {"enabled": true, "app_id": ALIPAY_APP, "private_key": TEST_PRIVATE_KEY, "alipay_public_key": TEST_PUBLIC_KEY},
        "stripe": {"enabled": true, "secret_key": "sk_test_only", "webhook_secret": STRIPE_WEBHOOK_SECRET}
    })
}

async fn configure(app: &Router) {
    let token = admin(app, "test.super@gmail.com", "test-super-password").await;
    let (status, body) = call(app, "PUT", "/api/admin/billing", Some(&token), Some(billing_settings())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

async fn add_item(app: &Router, token: &str) -> StatusCode {
    let item = json!({"kind": "text", "name": "note", "size": 1, "transfer_mode": "p2p_only", "device_id": "dev", "text_content": "x"});
    call(app, "POST", "/api/drawer/items", Some(token), Some(item)).await.0
}

/// A notification as Alipay would send it, signed with the test key.
async fn alipay_notify(app: &Router, order: &str, trade_no: &str, amount: &str) -> (StatusCode, Value) {
    let mut params: BTreeMap<String, String> = [
        ("app_id", ALIPAY_APP),
        ("out_trade_no", order),
        ("trade_no", trade_no),
        ("total_amount", amount),
        ("trade_status", "TRADE_SUCCESS"),
        ("sign_type", "RSA2"),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_owned(), v.to_owned()))
    .collect();
    let sign = rsa_sign(TEST_PRIVATE_KEY, alipay::signing_string(&params, true).as_bytes()).unwrap();
    params.insert("sign".into(), sign);
    let body = url::form_urlencoded::Serializer::new(String::new()).extend_pairs(&params).finish();
    let req = Request::builder()
        .method("POST")
        .uri("/api/billing/webhooks/alipay")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(body))
        .unwrap();
    send(app, req).await
}

async fn stripe_event(app: &Router, event: Value) -> StatusCode {
    let payload = event.to_string();
    let t = Utc::now().timestamp();
    let mut mac = Hmac::<Sha256>::new_from_slice(STRIPE_WEBHOOK_SECRET.as_bytes()).unwrap();
    mac.update(format!("{t}.{payload}").as_bytes());
    let req = Request::builder()
        .method("POST")
        .uri("/api/billing/webhooks/stripe")
        .header("stripe-signature", format!("t={t},v1={}", hex::encode(mac.finalize().into_bytes())))
        .body(Body::from(payload))
        .unwrap();
    send(app, req).await.0
}

#[tokio::test]
async fn only_super_admins_change_billing_and_secrets_stay_on_the_server() {
    let (app, _state, _tmp) = server();
    let ops = admin(&app, "test.ops@gmail.com", "test-ops-password").await;
    let (status, _) = call(&app, "PUT", "/api/admin/billing", Some(&ops), Some(billing_settings())).await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    configure(&app).await;
    let (status, view) = call(&app, "GET", "/api/admin/billing", Some(&ops), None).await;
    assert_eq!(status, StatusCode::OK);
    let text = view.to_string();
    assert!(!text.contains("sk_test_only") && !text.contains("PRIVATE KEY") && !text.contains(STRIPE_WEBHOOK_SECRET), "{text}");
    assert_eq!(view["settings"]["stripe"]["has_secret_key"], true);

    // Saving again with blank secrets keeps them: payments still verify.
    let token = admin(&app, "test.super@gmail.com", "test-super-password").await;
    let mut blank = billing_settings();
    blank["stripe"]["secret_key"] = json!("");
    blank["stripe"]["webhook_secret"] = json!("");
    blank["alipay"]["private_key"] = json!("");
    let (status, view) = call(&app, "PUT", "/api/admin/billing", Some(&token), Some(blank)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(view["settings"]["stripe"]["has_webhook_secret"], true);
    assert_eq!(view["settings"]["alipay"]["has_private_key"], true);
}

#[tokio::test]
async fn an_alipay_payment_upgrades_the_account_once() {
    let (app, state, _tmp) = server();
    configure(&app).await;
    let (token, user) = register(&app, "payer").await;

    // The free plan's limits apply and teams are not included.
    assert_eq!(add_item(&app, &token).await, StatusCode::OK);
    assert_eq!(add_item(&app, &token).await, StatusCode::OK);
    assert_eq!(add_item(&app, &token).await, StatusCode::FORBIDDEN);
    let (status, _) = call(&app, "POST", "/api/teams", Some(&token), Some(json!({"name": "Studio"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (_, config) = call(&app, "GET", "/api/client/config", Some(&token), None).await;
    assert_eq!(config["billing"]["plan_id"], "free");
    assert_eq!(config["billing"]["can_upgrade"], true);

    let (status, checkout) =
        call(&app, "POST", "/api/billing/checkout", Some(&token), Some(json!({"plan_id": "pro", "provider": "alipay"}))).await;
    assert_eq!(status, StatusCode::OK, "{checkout}");
    let order = checkout["order_id"].as_str().unwrap().to_owned();
    assert!(checkout["url"].as_str().unwrap().contains("alipay.trade.page.pay"));

    // A forged amount is refused and changes nothing.
    let (status, _) = alipay_notify(&app, &order, "T1", "0.01").await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(state.db.subscription(&user).unwrap().is_none());

    let (status, body) = alipay_notify(&app, &order, "T1", "12.00").await;
    assert_eq!((status, body), (StatusCode::OK, json!("success")));
    let first_end = state.db.subscription(&user).unwrap().unwrap().current_period_end;
    // Alipay retries: same result, the period isn't extended twice.
    let (status, _) = alipay_notify(&app, &order, "T1", "12.00").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(state.db.subscription(&user).unwrap().unwrap().current_period_end, first_end);
    assert!(first_end > Utc::now() + Duration::days(29));

    let (_, status) = call(&app, "GET", &format!("/api/billing/orders/{order}"), Some(&token), None).await;
    assert_eq!(status["status"], "paid");
    assert_eq!(add_item(&app, &token).await, StatusCode::OK);
    let (status, _) = call(&app, "POST", "/api/teams", Some(&token), Some(json!({"name": "Studio"}))).await;
    assert_eq!(status, StatusCode::OK);
    // `max_teams: 1`.
    let (status, _) = call(&app, "POST", "/api/teams", Some(&token), Some(json!({"name": "Second"}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    // Another account can't see the order.
    let (other, _) = register(&app, "other").await;
    let (status, _) = call(&app, "GET", &format!("/api/billing/orders/{order}"), Some(&other), None).await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // Unsigned or tampered callbacks are refused.
    let req = Request::builder()
        .method("POST")
        .uri("/api/billing/webhooks/alipay")
        .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Body::from(format!("app_id={ALIPAY_APP}&out_trade_no={order}&trade_no=T2&total_amount=12.00&trade_status=TRADE_SUCCESS")))
        .unwrap();
    assert_eq!(send(&app, req).await.0, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn stripe_events_start_renew_and_end_a_subscription() {
    let (app, state, _tmp) = server();
    configure(&app).await;
    let (token, user) = register(&app, "subscriber").await;
    // Checkout itself talks to Stripe; the order it records is made directly.
    let order = BillingOrder {
        id: "0123456789abcdef0123456789abcdef".into(),
        user_id: user.clone(),
        plan_id: "pro".into(),
        provider: "stripe".into(),
        amount_cents: 1200,
        currency: "CNY".into(),
        status: "pending".into(),
        provider_ref: Some("cs_test".into()),
        view_key: "k".into(),
        created_at: Utc::now(),
        paid_at: None,
    };
    state.db.create_billing_order(&order).unwrap();

    // A renewal that arrives before checkout completes is retried later.
    let renewal_end = (Utc::now() + Duration::days(60)).timestamp();
    let renewal = json!({"id": "evt_renew", "type": "invoice.paid", "data": {"object":
        {"subscription": "sub_test", "billing_reason": "subscription_cycle", "status": "paid",
         "amount_paid": 1200, "currency": "cny",
         "lines": {"data": [{"type": "subscription", "period": {"end": renewal_end}}]}}}});
    assert_eq!(stripe_event(&app, renewal.clone()).await, StatusCode::CONFLICT);

    let completed = json!({"id": "evt_done", "type": "checkout.session.completed", "data": {"object":
        {"id": "cs_test", "amount_total": 1200, "currency": "cny",
         "client_reference_id": order.id, "subscription": "sub_test", "payment_status": "paid"}}});
    for (field, value) in [("amount_total", json!(1)), ("currency", json!("usd")), ("id", json!("cs_other"))] {
        let mut wrong = completed.clone();
        wrong["data"]["object"][field] = value;
        assert_eq!(stripe_event(&app, wrong).await, StatusCode::CONFLICT);
        assert!(state.db.subscription(&user).unwrap().is_none());
    }
    assert_eq!(stripe_event(&app, completed.clone()).await, StatusCode::OK);
    assert_eq!(stripe_event(&app, completed).await, StatusCode::OK);
    assert_eq!(state.db.subscription(&user).unwrap().unwrap().plan_id, "pro");

    // An unpaid update and an invoice with the wrong amount cannot extend access.
    let before = state.db.subscription(&user).unwrap().unwrap().current_period_end;
    let overdue = json!({"id": "evt_past_due", "created": 5, "type": "customer.subscription.updated",
        "data": {"object": {"id": "sub_test", "status": "past_due", "current_period_end": renewal_end}}});
    assert_eq!(stripe_event(&app, overdue).await, StatusCode::OK);
    let mut underpaid = renewal.clone();
    underpaid["data"]["object"]["amount_paid"] = json!(1);
    assert_eq!(stripe_event(&app, underpaid).await, StatusCode::CONFLICT);
    assert_eq!(state.db.subscription(&user).unwrap().unwrap().current_period_end, before);

    // The retried renewal now applies.
    assert_eq!(stripe_event(&app, renewal.clone()).await, StatusCode::OK);
    let sub = state.db.subscription(&user).unwrap().unwrap();
    assert_eq!(sub.current_period_end.timestamp(), renewal_end);
    // A second Stripe checkout would double-charge.
    let (status, _) =
        call(&app, "POST", "/api/billing/checkout", Some(&token), Some(json!({"plan_id": "pro", "provider": "stripe"}))).await;
    assert_eq!(status, StatusCode::CONFLICT);

    let (status, _) =
        call(&app, "POST", "/api/billing/checkout", Some(&token), Some(json!({"plan_id": "pro", "provider": "alipay"}))).await;
    assert_eq!(status, StatusCode::CONFLICT);
    let other = pending_order("other", &user, "pro");
    state.db.create_billing_order(&other).unwrap();
    assert_eq!(state.db.complete_billing_order("alipay", "other", "other", 1200, None, 30, None).unwrap(),
        dropdrawer_server::db::PaymentOutcome::Rejected);
    let ended = json!({"id": "evt_end", "created": 20, "type": "customer.subscription.deleted", "data": {"object": {"id": "sub_test", "status": "canceled"}}});
    assert_eq!(stripe_event(&app, ended).await, StatusCode::OK);
    let late = json!({"id": "evt_late", "created": 10, "type": "customer.subscription.updated", "data": {"object":
        {"id": "sub_test", "status": "active", "current_period_end": renewal_end}}});
    assert_eq!(stripe_event(&app, late).await, StatusCode::OK);
    let mut delayed_invoice = renewal;
    delayed_invoice["id"] = json!("evt_delayed_invoice");
    assert_eq!(stripe_event(&app, delayed_invoice).await, StatusCode::OK);
    let (_, overview) = call(&app, "GET", "/api/billing", Some(&token), None).await;
    assert_eq!(overview["current"]["plan_id"], "free");

    // A bad signature is refused.
    let req = Request::builder()
        .method("POST")
        .uri("/api/billing/webhooks/stripe")
        .header("stripe-signature", format!("t={},v1=00", Utc::now().timestamp()))
        .body(Body::from("{}"))
        .unwrap();
    assert_eq!(send(&app, req).await.0, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn admins_grant_plans_and_self_hosting_keeps_every_feature() {
    let (app, _state, _tmp) = server();
    let (token, user) = register(&app, "member").await;
    // Billing off: no plan, teams allowed, no billing block in the config.
    let (status, _) = call(&app, "POST", "/api/teams", Some(&token), Some(json!({"name": "Home"}))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, config) = call(&app, "GET", "/api/client/config", Some(&token), None).await;
    assert!(config.get("billing").is_none());

    configure(&app).await;
    let super_token = admin(&app, "test.super@gmail.com", "test-super-password").await;
    let until = (Utc::now() + Duration::days(10)).to_rfc3339();
    let uri = format!("/api/admin/users/{user}/subscription");
    let (status, _) = call(&app, "PUT", &uri, Some(&super_token), Some(json!({"plan_id": "missing", "until": until}))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (status, _) = call(&app, "PUT", &uri, Some(&super_token), Some(json!({"plan_id": "pro", "until": until}))).await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    let (_, overview) = call(&app, "GET", "/api/billing", Some(&token), None).await;
    assert_eq!(overview["current"]["plan_id"], "pro");
    assert_eq!(overview["usage"]["owned_teams"], 1);
    let (_, view) = call(&app, "GET", "/api/admin/billing", Some(&super_token), None).await;
    assert_eq!(view["subscriptions"][0]["username"], "member");
}

fn pending_order(id: &str, user: &str, plan: &str) -> BillingOrder {
    BillingOrder {
        id: id.into(),
        user_id: user.into(),
        plan_id: plan.into(),
        provider: "alipay".into(),
        amount_cents: 1200,
        currency: "CNY".into(),
        status: "pending".into(),
        provider_ref: None,
        view_key: "k".into(),
        created_at: Utc::now(),
        paid_at: None,
    }
}

#[tokio::test]
async fn renewals_add_up_and_switching_plans_starts_over() {
    use dropdrawer_server::db::PaymentOutcome::*;
    let (app, state, _tmp) = server();
    let (_, user) = register(&app, "renewer").await;
    let db = &state.db;
    for (id, plan) in [("a", "pro"), ("b", "pro"), ("c", "team")] {
        db.create_billing_order(&pending_order(id, &user, plan)).unwrap();
    }
    let days_left = || (db.subscription(&user).unwrap().unwrap().current_period_end - Utc::now()).num_days();

    assert_eq!(db.complete_billing_order("alipay", "T-a", "a", 1200, None, 30, None).unwrap(), Applied);
    assert_eq!(days_left(), 29);
    // A different notification for an order already paid changes nothing.
    assert_eq!(db.complete_billing_order("alipay", "T-a2", "a", 1200, None, 30, None).unwrap(), Duplicate);
    assert_eq!(days_left(), 29);
    // Paying for the same plan again adds to what is left.
    assert_eq!(db.complete_billing_order("alipay", "T-b", "b", 1200, None, 30, None).unwrap(), Applied);
    assert_eq!(days_left(), 59);
    // Another plan starts from now.
    assert_eq!(db.complete_billing_order("alipay", "T-c", "c", 1200, None, 30, None).unwrap(), Applied);
    assert_eq!(days_left(), 29);
    assert_eq!(db.subscription(&user).unwrap().unwrap().plan_id, "team");
    // Wrong provider for the order.
    assert_eq!(db.complete_billing_order("wechat", "T-x", "a", 1200, None, 30, None).unwrap(), Rejected);
}

/// The fixture is generated by two authenticated loopback relay clients.
#[tokio::test]
#[ignore = "run sh deploy/relay/test-metered.sh to build and run the patched relay first"]
async fn metered_relay_account_usage() {
    let directory = std::path::PathBuf::from(std::env::var_os("DROPDRAWER_RELAY_USAGE_DIR").unwrap());
    let nodes = std::fs::read_to_string(directory.join("test-nodes")).unwrap();
    assert_eq!(nodes.lines().count(), 2);
    let (app, state, _tmp) = server();
    state.metered_relay.set(()).unwrap();
    let mut tokens = vec![];
    for (index, id) in nodes.lines().enumerate() {
        let (token, _) = register(&app, &format!("meter{index}")).await;
        let device = json!({"name":"test", "platform":"macos", "iroh_node_id":id});
        let (status, body) = call(&app, "POST", "/api/devices", Some(&token), Some(device)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        tokens.push(token);
    }
    state.db.import_relay_usage(&directory).unwrap();
    state.db.import_relay_usage(&directory).unwrap();
    for (token, expected) in tokens.iter().zip([1152, 63]) {
        let batch = json!({"reports":[{"direction":"send","path":"p2p_relay","outcome":"ok","bytes":17,"duration_ms":5}]});
        let (status, body) = call(&app, "POST", "/api/telemetry/transfers", Some(token), Some(batch)).await;
        assert_eq!(status, StatusCode::NO_CONTENT, "{body}");
        let (status, body) = call(&app, "GET", "/api/billing", Some(token), None).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["usage"]["relay_bytes_this_month"], expected);
    }
}
