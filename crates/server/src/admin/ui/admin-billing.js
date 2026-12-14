/* DropDrawer Admin console: plans, payment providers and subscriptions.
 *
 * Loaded before admin.js, which calls DDBillingAdmin.render() with its DOM
 * helpers. Same rendering rule as admin.js: DOM APIs only, no innerHTML.
 * Secrets are never sent back by the server: their inputs start empty and
 * an empty value on save keeps what is stored.
 */
"use strict";
(() => {
  const GB = 1024 * 1024 * 1024;
  const SECRET_FIELDS = {
    stripe: ["secret_key", "webhook_secret"],
    alipay: ["private_key"],
    wechat: ["private_key", "api_v3_key"],
  };

  /** Editable copy of the server's settings, secrets blank. */
  function draftFrom(settings) {
    const d = JSON.parse(JSON.stringify(settings));
    for (const [provider, keys] of Object.entries(SECRET_FIELDS)) {
      for (const key of keys) d[provider][key] = "";
    }
    return d;
  }

  function limitInputs(ui, plan) {
    const { h, t } = ui;
    const number = (key, label, scale, unit) => {
      const raw = plan.limits[key];
      const input = h("input", {
        class: "input", type: "number", min: 0, step: "any", inputmode: "decimal",
        placeholder: t("沿用全站"), value: raw == null ? "" : String(raw / scale), "aria-label": label,
      });
      input.addEventListener("input", () => {
        const v = parseFloat(input.value);
        plan.limits[key] = Number.isFinite(v) && v > 0 ? Math.round(v * scale) : null;
      });
      return ui.field(label, h("div", { class: "input-unit" }, input, unit ? h("span", { text: unit }) : null));
    };
    return h("div", { class: "grid-2" },
      number("local_quota_bytes", t("本机存储空间"), GB, "GB"),
      number("max_items", t("抽屉条目上限"), 1, t("项")),
      number("max_devices", t("设备上限"), 1, t("台")),
      number("max_share_expires_hours", t("外链最长有效期"), 24, t("天")),
      number("max_teams", t("可创建团队数"), 1, t("个团队")),
      number("max_items_per_team", t("每个团队条目上限"), 1, t("项")),
      number("team_local_quota_bytes", t("每个团队存储空间"), GB, "GB"));
  }

  function text(ui, obj, key, label, opts = {}) {
    const input = ui.h(opts.multiline ? "textarea" : "input", {
      class: opts.multiline ? "textarea" : "input", rows: opts.multiline ? 3 : null,
      type: opts.secret ? "password" : "text", autocomplete: "off",
      placeholder: opts.placeholder || "", "aria-label": label,
    });
    input.value = obj[key] ?? "";
    input.addEventListener("input", () => { obj[key] = opts.number ? (parseInt(input.value, 10) || 0) : input.value; });
    return ui.field(label, input);
  }

  function toggle(ui, obj, key, label, desc) {
    return ui.row({
      title: label, desc,
      control: ui.switchEl({ checked: !!obj[key], label, onchange: (v) => { obj[key] = v; } }),
    });
  }

  function planCard(ui, d, plan, index) {
    const { h, t, btn } = ui;
    const priceInput = h("input", { class: "input", type: "number", min: 0, step: "0.01", value: (plan.price_cents / 100).toFixed(2), "aria-label": t("价格") });
    priceInput.addEventListener("input", () => { plan.price_cents = Math.max(0, Math.round((parseFloat(priceInput.value) || 0) * 100)); });
    return h("div", { class: "card billing-card" },
      h("div", { class: "toolbar" },
        h("strong", { text: plan.name || plan.id || t("新套餐") }),
        plan.is_default ? ui.pill(t("默认套餐"), "ok") : null,
        h("span", { class: "spacer" }),
        btn(t("删除"), { size: "sm", kind: "danger", onclick: () => { d.plans.splice(index, 1); ui.renderPage({ keepScroll: true }); } })),
      h("div", { class: "grid-2" },
        text(ui, plan, "id", t("套餐 ID"), { placeholder: "pro" }),
        text(ui, plan, "name", t("名称"), { placeholder: t("个人版") }),
        ui.field(d.currency ? t("每期价格（{currency}）", { currency: d.currency }) : t("价格"), priceInput),
        text(ui, plan, "period_days", t("每期天数"), { number: true }),
        text(ui, plan, "stripe_price_id", t("Stripe 价格 ID"), { placeholder: "price_…" })),
      toggle(ui, plan, "is_default", t("默认套餐"), t("没有订阅或订阅到期的账号使用这个套餐，不能购买。")),
      limitInputs(ui, plan),
      toggle(ui, plan.features, "teams", t("可以创建团队"), t("加入别人的团队不受限制。")),
      toggle(ui, plan.features, "brand_page", t("团队外链品牌页"), t("所有者是这个套餐的团队可以设置分享页的 logo 和配色。")));
  }

  function providerSection(ui, d, saved) {
    const { h, t } = ui;
    const kept = (has) => has ? t("已设置，留空保留") : "";
    return [
      ui.sectionTitle("Stripe", t("海外银行卡，按期自动续费。在 Stripe 后台添加下方的 Webhook 地址，订阅 checkout.session.completed、checkout.session.async_payment_succeeded、invoice.paid 和 customer.subscription.*。")),
      h("div", { class: "card billing-card" },
        toggle(ui, d.stripe, "enabled", t("启用 Stripe")),
        h("div", { class: "grid-2" },
          text(ui, d.stripe, "secret_key", t("Secret key"), { secret: true, placeholder: kept(saved.stripe.has_secret_key) }),
          text(ui, d.stripe, "webhook_secret", t("Webhook 签名密钥"), { secret: true, placeholder: kept(saved.stripe.has_webhook_secret) }))),
      ui.sectionTitle(t("支付宝"), t("电脑网站支付，每次付款开通一期，不自动续费。密钥用 RSA2。")),
      h("div", { class: "card billing-card" },
        toggle(ui, d.alipay, "enabled", t("启用支付宝")),
        h("div", { class: "grid-2" },
          text(ui, d.alipay, "app_id", "APPID"),
          text(ui, d.alipay, "gateway", t("网关（留空为正式环境）"), { placeholder: "https://openapi.alipay.com/gateway.do" })),
        text(ui, d.alipay, "private_key", t("应用私钥（PKCS#8）"), { multiline: true, placeholder: kept(saved.alipay.has_private_key) }),
        text(ui, d.alipay, "alipay_public_key", t("支付宝公钥"), { multiline: true })),
      ui.sectionTitle(t("微信支付"), t("Native 扫码支付（APIv3），每次付款开通一期。使用微信支付公钥验签。")),
      h("div", { class: "card billing-card" },
        toggle(ui, d.wechat, "enabled", t("启用微信支付")),
        h("div", { class: "grid-2" },
          text(ui, d.wechat, "mch_id", t("商户号")),
          text(ui, d.wechat, "app_id", "AppID"),
          text(ui, d.wechat, "merchant_serial_no", t("商户证书序列号")),
          text(ui, d.wechat, "api_v3_key", t("APIv3 密钥"), { secret: true, placeholder: kept(saved.wechat.has_api_v3_key) }),
          text(ui, d.wechat, "platform_public_key_id", t("微信支付公钥 ID"), { placeholder: "PUB_KEY_ID_…" })),
        text(ui, d.wechat, "private_key", t("商户 API 私钥"), { multiline: true, placeholder: kept(saved.wechat.has_private_key) }),
        text(ui, d.wechat, "platform_public_key", t("微信支付公钥"), { multiline: true })),
    ];
  }

  function grantForm(ui, d) {
    const { h, t, btn, api, run } = ui;
    const user = h("input", { class: "input", placeholder: t("用户 ID"), "aria-label": t("用户 ID") });
    const plan = h("select", { class: "select", "aria-label": t("套餐") },
      d.plans.map((p) => h("option", { value: p.id, text: p.name || p.id })));
    const until = h("input", { class: "input", type: "date", "aria-label": t("到期日") });
    const submit = (remove) => async (e) => {
      if (!user.value.trim()) return;
      const body = remove ? { plan_id: null } : { plan_id: plan.value, until: until.value ? new Date(until.value + "T23:59:59").toISOString() : null };
      const path = "/api/admin/users/" + encodeURIComponent(user.value.trim()) + "/subscription";
      if ((await run(e.currentTarget, () => api(path, { method: "PUT", body }), t("已保存"))) !== undefined) ui.reload();
    };
    return h("div", { class: "toolbar billing-grant" }, user, plan, until,
      btn(t("开通"), { kind: "primary", size: "sm", onclick: submit(false) }),
      btn(t("取消订阅"), { size: "sm", onclick: submit(true) }));
  }

  function lists(ui, view) {
    const { h, t, table, fmtDate, pill } = ui;
    const providerName = { stripe: "Stripe", alipay: t("支付宝"), wechat: t("微信支付"), admin: t("管理员开通") };
    const statusPill = (o) => o.status === "paid" ? pill(t("已支付"), "ok") : pill(t("待支付"));
    return h("div", { class: "page" },
      ui.sectionTitle(t("订阅"), t("到期后自动回到默认套餐。")),
      ui.isSuper() ? grantForm(ui, ui.S.billingDraft) : null,
      table([
        { label: t("用户"), render: (s) => h("div", null, h("div", { text: s.username || "—" }), h("div", { class: "cell-sub mono", text: s.user_id })) },
        { label: t("套餐"), render: (s) => s.plan_id },
        { label: t("方式"), render: (s) => providerName[s.provider] || s.provider },
        { label: t("到期"), render: (s) => h("div", { class: "nowrap", text: fmtDate(s.current_period_end) }) },
        { label: t("状态"), render: (s) => new Date(s.current_period_end) < new Date() ? pill(t("已到期")) : s.canceled ? pill(t("到期不续"), "warn") : pill(t("有效"), "ok") },
      ], view.subscriptions, { emptyIcon: "users", emptyText: t("还没有订阅") }),
      ui.sectionTitle(t("最近订单")),
      table([
        { label: t("订单号"), render: (o) => h("div", { class: "mono truncate", text: o.id }) },
        { label: t("套餐"), render: (o) => o.plan_id },
        { label: t("方式"), render: (o) => providerName[o.provider] || o.provider },
        { label: t("金额"), render: (o) => (o.amount_cents / 100).toFixed(2) + " " + o.currency },
        { label: t("时间"), render: (o) => h("div", { class: "nowrap", text: fmtDate(o.created_at) }) },
        { label: t("状态"), render: statusPill },
      ], view.orders, { emptyIcon: "log", emptyText: t("还没有订单") }));
  }

  function render(ui) {
    const { h, t, S, btn, api, run } = ui;
    const view = S.billing;
    if (!view) return h("div", { class: "page" });
    if (!S.billingDraft) S.billingDraft = draftFrom(view.settings);
    const d = S.billingDraft;
    const readonly = !ui.isSuper();
    const save = async (e) => {
      const saved = await run(e.currentTarget, () => api("/api/admin/billing", { method: "PUT", body: d }), t("已保存"));
      if (saved) { S.billing = saved; S.billingDraft = draftFrom(saved.settings); ui.renderPage({ keepScroll: true }); }
    };
    const addPlan = () => {
      d.plans.push({ id: "", name: "", price_cents: 0, period_days: 30, stripe_price_id: "", is_default: d.plans.length === 0, limits: {}, features: { teams: false, brand_page: false } });
      ui.renderPage({ keepScroll: true });
    };
    return h("div", { class: "page" },
      readonly ? ui.callout("", t("只有超级管理员可以修改套餐和支付设置。")) : null,
      h("div", { class: "card billing-card" },
        toggle(ui, d, "enabled", t("启用付费套餐"), t("关闭时所有账号使用「功能与限额」里的全站设置，所有功能都可用（自托管）。开启后按套餐生效；套餐里留空的限额沿用全站设置，管理员给单个用户设置的配额仍然优先。")),
        h("div", { class: "grid-2" },
          text(ui, d, "public_origin", t("公网地址"), { placeholder: "https://drop.example.com" }),
          text(ui, d, "currency", t("币种"), { placeholder: "CNY" })),
        view.webhooks.length
          ? h("div", { class: "callout" }, h("div", null, t("支付回调地址："), view.webhooks.map(([p, url]) => h("div", { class: "mono", text: p + "  " + url }))))
          : null),
      ui.sectionTitle(t("套餐"), t("同一套餐续费时时长叠加；换套餐从付款时起重新计算。")),
      d.plans.map((p, i) => planCard(ui, d, p, i)),
      readonly ? null : btn(t("添加套餐"), { iconName: "plus", onclick: addPlan }),
      providerSection(ui, d, view.settings),
      readonly ? null : h("div", { class: "toolbar" }, h("span", { class: "spacer" }), btn(t("保存"), { kind: "primary", onclick: save })),
      lists(ui, view));
  }

  window.DDBillingAdmin = { render };
})();
