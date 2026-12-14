/* DropDrawer Admin console: abuse report queue and blocked content.
 *
 * Loaded before admin.js, which calls DDReportsAdmin.render() with its DOM
 * helpers. Same rendering rule as admin.js: elements are built with DOM APIs only.
 * Report text comes from anonymous visitors, so it is only ever set as text.
 */
"use strict";
(() => {
  function reasonLabels(t) {
    return {
      copyright: t("侵犯版权"),
      malware: t("病毒或恶意软件"),
      phishing: t("钓鱼或诈骗"),
      illegal: t("违法内容"),
      privacy: t("泄露他人隐私"),
      other: t("其他"),
    };
  }

  function statusPill(ui, r) {
    const { t, pill } = ui;
    if (r.status === "open") return r.taken_down ? pill(t("已自动下架，待处理"), "danger") : pill(t("待处理"), "warn");
    if (r.status === "actioned") return pill(r.taken_down ? t("已下架") : t("已处理"), "danger");
    return pill(t("已驳回"));
  }

  function shareCell(ui, r) {
    const { h, t } = ui;
    const names = r.file_names.length ? r.file_names.join(", ") : t("（已删除）");
    return h("div", { class: "truncate" },
      h("a", { class: "mono", href: "/s/" + encodeURIComponent(r.share_code), target: "_blank", rel: "noopener noreferrer", text: "/s/" + r.share_code }),
      h("div", { class: "cell-sub truncate", text: names, title: names }));
  }

  function reportCell(ui, r) {
    const { h } = ui;
    return h("div", { class: "report-detail" },
      h("div", { class: "cell-main", text: reasonLabels(ui.t)[r.reason] || r.reason }),
      r.detail ? h("div", { class: "cell-sub", text: r.detail, title: r.detail }) : null,
      r.contact ? h("div", { class: "cell-sub mono", text: r.contact }) : null);
  }

  function actions(ui, r) {
    const { h, t, btn, api, run, confirmDialog, reload } = ui;
    if (ui.readonly) return null;
    const resolve = (action, blockContent) => async (e) => {
      const message = action === "dismiss"
        ? t("驳回后该分享保持在线，此分享上的其他待处理举报也会一并关闭。")
        : blockContent
          ? t("/s/{code} 立即下架，其中文件的内容也会加入封禁列表：任何用户再分享相同的文件都会被拒绝。", { code: r.share_code })
          : t("/s/{code} 立即下架，分享者仍能在客户端看到它。之后可以恢复。", { code: r.share_code });
      const title = action === "dismiss" ? t("驳回举报") : t("下架分享");
      const trigger = e.currentTarget;
      const body = { action, block_content: !!blockContent };
      if (action === "dismiss") {
        if (!(await confirmDialog(title, message, { confirmText: title }))) return;
      } else {
        const remove = h("input", { type: "checkbox" });
        const disable = h("input", { type: "checkbox" });
        if (!(await ui.dialog({
          title,
          body: h("div", null, h("p", { text: message }),
            h("p", null, h("label", null, remove, t("永久删除此外链中的全部条目（含团队条目）"))),
            h("p", null, h("label", null, disable, t("停用分享者账号")))),
          actions: [{ label: t("取消"), value: false, kind: "ghost" }, { label: title, value: true, kind: "danger" }],
        }))) return;
        body.delete_items = remove.checked;
        body.disable_user = disable.checked;
      }
      const done = await run(trigger, () => api("/api/admin/reports/" + encodeURIComponent(r.id) + "/resolve", { method: "POST", body }));
      if (done) reload();
    };
    if (r.status === "open") {
      return h("div", { class: "report-actions" },
        btn(t("驳回"), { size: "sm", onclick: resolve("dismiss") }),
        btn(t("下架"), { size: "sm", kind: "danger", onclick: resolve("takedown", false) }),
        btn(t("下架并封禁内容"), { size: "sm", kind: "danger", onclick: resolve("takedown", true) }));
    }
    if (r.taken_down) {
      return btn(t("恢复分享"), {
        size: "sm",
        onclick: async (e) => {
          if (!(await confirmDialog(t("恢复分享"), t("/s/{code} 将重新可以访问。已封禁的内容仍然无法打开，需要在下方单独解除。", { code: r.share_code }), { confirmText: t("恢复") }))) return;
          const path = "/api/admin/shares/" + encodeURIComponent(r.share_code) + "/restore";
          if ((await run(e.currentTarget, () => api(path, { method: "POST" }), t("分享已恢复"))) !== undefined) reload();
        },
      });
    }
    return null;
  }

  function blockedList(ui) {
    const { h, t, table, btn, api, run, confirmDialog, fmtDate, reload, sectionTitle } = ui;
    const rows = ui.S.blockedContent || [];
    return h("div", { class: "page" },
      sectionTitle(t("已封禁的内容"), t("这些文件按内容指纹封禁，不论谁上传，都不能通过外链访问或再次分享。")),
      table([
        { label: t("内容指纹"), render: (b) => h("div", { class: "mono truncate", text: b.hash, title: b.hash }) },
        { label: t("举报"), render: (b) => reasonLabels(t)[b.reason] || "—" },
        { label: t("来源外链"), render: (b) => h("div", { class: "mono", text: b.share_code ? "/s/" + b.share_code : "—" }) },
        { label: t("操作人"), render: (b) => b.created_by },
        { label: t("时间"), render: (b) => h("div", { class: "nowrap", text: fmtDate(b.created_at) }) },
        {
          label: "", cls: "actions", render: (b) => ui.readonly ? null : btn(t("解除封禁"), {
            size: "sm",
            onclick: async (e) => {
              if (!(await confirmDialog(t("解除封禁"), t("相同内容的外链将重新可以访问（单独下架的除外）。"), { confirmText: t("解除封禁") }))) return;
              const path = "/api/admin/blocked-content/" + encodeURIComponent(b.hash);
              if ((await run(e.currentTarget, () => api(path, { method: "DELETE" }), t("已解除封禁"))) !== undefined) reload();
            },
          }),
        },
      ], rows, { emptyIcon: "shield", emptyText: t("没有封禁的内容") }));
  }

  function render(ui) {
    const { h, t, S, table, segmented, fmtDate, renderPage } = ui;
    const filter = S.reportFilter || "open";
    const rows = (S.reports || []).filter((r) => filter === "all" || r.status === filter);
    return h("div", { class: "page" },
      h("div", { class: "toolbar" },
        segmented([["open", t("待处理")], ["actioned", t("已下架")], ["dismissed", t("已驳回")], ["all", t("全部")]], filter,
          (v) => { S.reportFilter = v; renderPage({ keepScroll: true }); }),
        h("span", { class: "spacer" }),
        h("span", { class: "meta", text: t("{rowsLength} 条", { rowsLength: rows.length }) })),
      table([
        { label: t("外链"), render: (r) => shareCell(ui, r) },
        { label: t("举报"), render: (r) => reportCell(ui, r) },
        { label: t("分享者"), render: (r) => r.owner_username || "—" },
        { label: t("时间"), render: (r) => h("div", { class: "nowrap", text: fmtDate(r.created_at) }) },
        { label: t("状态"), render: (r) => statusPill(ui, r) },
        { label: "", cls: "actions", render: (r) => actions(ui, r) },
      ], rows, { emptyIcon: "shield", emptyText: filter === "open" ? t("没有待处理的举报") : t("暂无数据") }),
      blockedList(ui));
  }

  window.DDReportsAdmin = { render };
})();
