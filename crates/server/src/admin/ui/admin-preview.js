/* DropDrawer Admin console: share-page preview settings.
 *
 * Loaded before admin.js, which calls DDPreviewAdmin.render() with its DOM and
 * draft helpers. Same rendering rule as admin.js: DOM APIs only, no innerHTML.
 */
"use strict";
(() => {
  const MB = 1024 * 1024;
  const MAX_MB = 2048;

  function categoryInfo(t) {
    return {
      image: { title: t("图片"), desc: t("可以缩放和拖动。支持常见位图、SVG（只显示图像，不运行脚本）、TIFF（第一页）和 HEIC/HEIF（Safari 原生显示，其他浏览器在本地解码）。") },
      pdf: { title: "PDF", desc: t("在浏览器里用 pdf.js 渲染，文件不会发给第三方。") },
      office: { title: t("Office 文档"), desc: t("DOCX 按页面版式显示，其他 Word、Excel、PowerPoint 转为阅读视图，多个工作表可以切换。排版可能与原文件不同。") },
      text: { title: t("文本与代码"), desc: t("Markdown 渲染显示（不加载网络图片），CSV/TSV 显示为表格，JSON 显示为可折叠的树，常见源代码语法高亮，都可以切换到源码。") },
      html: { title: t("网页（HTML）"), desc: t("开启交互预览后，点击预览即可运行网页。关闭时仅显示静态内容。") },
      video: { title: t("视频"), desc: t("用浏览器自带的播放器播放，可以拖动进度。只在本机设备上的文件最多预览 300 MB。") },
      audio: { title: t("音频"), desc: t("用浏览器自带的播放器播放。浏览器不支持的编码会提示下载。") },
      archive: { title: t("压缩包"), desc: t("支持分段读取时只读取 ZIP 目录和选中的条目。无法分段时最多读取 200 MiB。") },
      epub: { title: "EPUB", desc: t("按章节阅读电子书，图片和样式都在书里，不加载网络资源。") },
      model: { title: t("3D 模型"), desc: t("glTF/GLB、STL、OBJ，可以旋转和缩放。只显示单个文件里的内容，不读取它引用的其他文件。") },
      font: { title: t("字体"), desc: t("用字体文件显示示例文字，访客可以输入自己的文字。") },
    };
  }

  function parseExtensions(raw) {
    const list = raw.split(/[\s,;]+/)
      .map((s) => s.trim().replace(/^\.+/, "").toLowerCase())
      .filter(Boolean);
    return [...new Set(list)];
  }

  function extensionArea({ h, t, setDraft }, path, key, extensions) {
    const area = h("textarea", {
      class: "textarea", rows: 2, id: "preview-ext-" + key,
      placeholder: t("例如 png, jpg"), "aria-label": t("扩展名"),
    });
    area.value = extensions.join(", ");
    area.addEventListener("input", () => setDraft(path, parseExtensions(area.value)));
    return area;
  }

  function sizeInput({ h, t, setDraft }, path, key, maxBytes) {
    const input = h("input", {
      class: "input", type: "number", min: 1, max: MAX_MB, step: 1, inputmode: "numeric",
      id: "preview-size-" + key, "aria-label": t("大小上限"),
      value: String(Math.round((maxBytes / MB) * 100) / 100),
    });
    input.addEventListener("input", () => {
      const mb = parseFloat(input.value);
      // The server rejects 0 with a readable message, so invalid input is passed on.
      setDraft(path, Number.isFinite(mb) && mb > 0 ? Math.round(mb * MB) : 0);
    });
    return h("div", { class: "input-unit" }, input, h("span", { text: "MB" }));
  }

  function resetButton({ t, S, btn, setDraft }, index, format) {
    const defaults = (S.draft.preview_defaults || []).find((f) => f.category === format.category);
    if (!defaults) return null;
    const unchanged = JSON.stringify(defaults.extensions) === JSON.stringify(format.extensions)
      && defaults.max_bytes === format.max_bytes;
    return btn(t("恢复默认"), {
      size: "sm",
      disabled: unchanged,
      onclick: () => {
        setDraft(`preview.builtin.${index}.extensions`, [...defaults.extensions]);
        setDraft(`preview.builtin.${index}.max_bytes`, defaults.max_bytes, { rerender: true });
      },
    });
  }

  // Mirrors OFF_BY_DEFAULT in preview_settings.rs.
  const OFF_BY_DEFAULT = ["html", "epub", "model", "font"];

  function builtinGroup(ctx, master) {
    const { h, t, row, field, draftSwitch } = ctx;
    const info = categoryInfo(t);
    const rows = [];
    ctx.S.draft.preview.builtin.forEach((format, index) => {
      const known = info[format.category];
      if (!known) return;
      rows.push(row({
        title: known.title,
        desc: OFF_BY_DEFAULT.includes(format.category)
          ? known.desc + " " + t("新安装默认关闭：会在访客浏览器里运行更多代码。")
          : known.desc,
        disabled: !master,
        control: draftSwitch(`preview.builtin.${index}.enabled`, {
          disabled: !master, rerender: true, label: known.title, id: "preview-on-" + format.category,
        }),
      }));
      rows.push(h("div", { class: "row stack sub" + (!master || !format.enabled ? " disabled" : "") },
        h("div", { class: "fields" },
          field(t("扩展名"), extensionArea(ctx, `preview.builtin.${index}.extensions`, format.category, format.extensions)),
          field(t("大小上限"), sizeInput(ctx, `preview.builtin.${index}.max_bytes`, format.category, format.max_bytes),
            resetButton(ctx, index, format)))));
    });
    return h("div", { class: "group" }, rows);
  }

  // External services --------------------------------------------------------
  const OFFICE = ["doc", "docx", "odt", "rtf", "xls", "xlsx", "ods", "csv", "ppt", "pptx", "odp"];

  function presets(t) {
    return [
      { key: "kkfileview", label: "kkFileView", provider: { kind: "kkfileview", name: "kkFileView", url: "http://kkfileview:8012",
        extensions: [...OFFICE, "wps", "et", "dps", "ofd", "dwg", "dxf", "psd", "tif", "tiff", "zip", "rar", "7z", "epub"], max_bytes: 100 * MB } },
      { key: "onlyoffice", label: "OnlyOffice", provider: { kind: "onlyoffice", name: "OnlyOffice", url: "https://office.example.com",
        extensions: OFFICE, max_bytes: 100 * MB } },
      { key: "collabora", label: "Collabora Online", provider: { kind: "wopi", name: "Collabora Online", url: "https://collabora.example.com/hosting/discovery",
        extensions: OFFICE, max_bytes: 100 * MB } },
      { key: "oos", label: "Office Online Server", provider: { kind: "wopi", name: "Office Online Server", url: "https://oos.example.com/hosting/discovery",
        extensions: ["doc", "docx", "xls", "xlsx", "ppt", "pptx"], max_bytes: 100 * MB } },
      { key: "microsoft", label: t("Microsoft 在线查看器"), provider: { kind: "url_template", name: t("Microsoft 在线查看器"),
        url: "https://view.officeapps.live.com/op/embed.aspx?src={url}", extensions: ["doc", "docx", "xls", "xlsx", "ppt", "pptx"], max_bytes: 10 * MB } },
      { key: "template", label: t("自定义网址模板"), provider: { kind: "url_template", name: t("自定义网址模板"),
        url: "https://viewer.example.com/?url={url}", extensions: [], max_bytes: 100 * MB } },
    ];
  }

  function kindInfo(t, kind) {
    return {
      kkfileview: { label: "kkFileView", url: t("服务地址"), desc: t("开源文件预览服务，支持 Office、PDF、CAD、压缩包等上百种格式。") },
      onlyoffice: { label: "OnlyOffice", url: t("服务地址"), desc: t("用 OnlyOffice 文档服务只读打开。配置由本服务器签名，访客无法改成编辑模式。") },
      wopi: { label: "WOPI", url: t("discovery 地址"), desc: t("Collabora Online、Office Online Server 等支持 WOPI 的服务，只读打开，不支持锁定和保存。") },
      url_template: { label: t("网址模板"), url: t("网址模板"), desc: t("把文件地址填进模板后打开。可用占位符：{url}、{url_base64}、{name}、{ext}、{size}。") },
    }[kind] || { label: kind, url: t("地址"), desc: t("此版本不认识这种服务，它会被保留但不会使用。") };
  }

  function providerPath(index, key) {
    return `preview.providers.${index}.${key}`;
  }

  function setProviders(ctx, next) {
    ctx.setDraft("preview.providers", next, { rerender: true });
  }

  function textInput(ctx, index, key, placeholder, label) {
    const value = ctx.S.draft.preview.providers[index][key] || "";
    const input = ctx.h("input", { class: "input", value, placeholder, autocomplete: "off", "aria-label": label,
      id: `preview-provider-${index}-${key}` });
    input.addEventListener("input", () => ctx.setDraft(providerPath(index, key), input.value.trim()));
    return input;
  }

  function secretField(ctx, index, provider) {
    const { h, t, setDraft } = ctx;
    const input = h("input", { class: "input", type: "password", autocomplete: "new-password", value: provider.secret || "",
      id: `preview-provider-${index}-secret`, "aria-label": t("JWT 密钥"),
      placeholder: provider.has_secret ? t("已保存 · 留空表示不修改") : t("OnlyOffice 未开启 JWT 时留空") });
    input.addEventListener("input", () => setDraft(providerPath(index, "secret"), input.value));
    return input;
  }

  function openModeSelect(ctx, index, provider) {
    const { h, t, setDraft } = ctx;
    const select = h("select", { class: "select", id: `preview-provider-${index}-open`, "aria-label": t("打开方式") },
      [["embed", t("在分享页内显示")], ["new_tab", t("在新标签页打开")]]
        .map(([value, label]) => h("option", { value, selected: (provider.open_mode || "embed") === value }, label)));
    select.addEventListener("change", () => setDraft(providerPath(index, "open_mode"), select.value));
    return select;
  }

  async function testProvider(ctx, index, button) {
    const { t, api, run, toast, confirmDialog, setDraft } = ctx;
    const provider = ctx.S.draft.preview.providers[index];
    const result = await run(button, () => api("/api/admin/preview/test", {
      method: "POST", body: { kind: provider.kind, url: provider.url },
    }));
    if (!result) return;
    toast(result.message, result.ok ? "ok" : "err");
    const found = result.extensions || [];
    if (result.ok && found.length && await confirmDialog(t("使用检测到的格式？"),
      t("服务可以只读打开 %d 种格式。要用它们替换这个服务的扩展名列表吗？").replace("%d", found.length),
      { confirmText: t("替换") })) {
      setDraft(providerPath(index, "extensions"), found, { rerender: true });
    }
  }

  function providerCard(ctx, index, master) {
    const { h, t, row, field, btn, callout, confirmDialog } = ctx;
    const providers = ctx.S.draft.preview.providers;
    const provider = providers[index];
    const info = kindInfo(t, provider.kind);
    const off = !master || !provider.enabled;
    const move = (step) => {
      const next = [...providers];
      [next[index], next[index + step]] = [next[index + step], next[index]];
      setProviders(ctx, next);
    };
    const remove = async () => {
      if (await confirmDialog(t("删除预览服务？"), t("保存后，分享页不再使用「%s」。").replace("%s", provider.name || info.label),
        { confirmText: t("删除"), danger: true })) {
        setProviders(ctx, providers.filter((_, i) => i !== index));
      }
    };
    const actions = [
      btn(t("上移"), { size: "sm", disabled: index === 0, onclick: () => move(-1) }),
      btn(t("下移"), { size: "sm", disabled: index === providers.length - 1, onclick: () => move(1) }),
      btn(null, { size: "sm", iconName: "trash", title: t("删除"), onclick: remove }),
      ctx.draftSwitch(providerPath(index, "enabled"), { disabled: !master, rerender: true,
        label: provider.name || info.label, id: `preview-provider-${index}-enabled` }),
    ];
    const test = btn(t("测试连接"), { size: "sm", onclick: (e) => testProvider(ctx, index, e.currentTarget) });
    const embedOnly = provider.kind === "onlyoffice" || provider.kind === "wopi";
    const sendsToMicrosoft = /(^|\.)officeapps\.live\.com/.test((() => {
      try { return new URL(provider.url.replace(/[{}]/g, "")).hostname; } catch { return ""; }
    })());
    return h("div", { class: "group" },
      row({ title: provider.name || info.label, desc: info.desc, disabled: !master, control: actions,
        badges: ctx.pill ? ctx.pill(info.label, null, false) : null }),
      h("div", { class: "row stack sub" + (off ? " disabled" : "") },
        sendsToMicrosoft ? callout("warn", t("文件会发送到微软的服务器，并且 DropDrawer 必须能从公网访问。")) : null,
        h("div", { class: "fields" },
          field(t("名称"), textInput(ctx, index, "name", info.label, t("名称"))),
          field(info.url, textInput(ctx, index, "url", "https://", info.url), test),
          provider.kind === "onlyoffice" ? field(t("JWT 密钥"), secretField(ctx, index, provider),
            provider.has_secret ? ctx.pill(t("已保存"), "ok") : null) : null,
          embedOnly ? null : field(t("打开方式"), openModeSelect(ctx, index, provider)),
          field(t("扩展名"), extensionArea(ctx, `preview.providers.${index}.extensions`, `provider-${index}`, provider.extensions)),
          field(t("大小上限"), sizeInput(ctx, `preview.providers.${index}.max_bytes`, `provider-${index}`, provider.max_bytes)))));
  }

  function addProvider(ctx) {
    const { h, t, btn } = ctx;
    const choices = presets(t);
    const select = h("select", { class: "select", id: "preview-provider-preset", "aria-label": t("服务类型") },
      choices.map((p) => h("option", { value: p.key }, p.label)));
    const add = btn(t("添加服务"), { iconName: "plus", onclick: () => {
      const preset = choices.find((p) => p.key === select.value);
      setProviders(ctx, [...ctx.S.draft.preview.providers,
        { id: "", enabled: true, open_mode: "embed", secret: "", ...preset.provider, extensions: [...preset.provider.extensions] }]);
    } });
    return ctx.row({ title: t("添加预览服务"), desc: t("先选一个预设，再改成你的服务地址。"), control: [select, add] });
  }

  function providerSection(ctx, master) {
    const { h, t, field, callout } = ctx;
    const providers = ctx.S.draft.preview.providers || [];
    const origin = h("input", { class: "input", value: ctx.S.draft.preview.public_origin || "", id: "preview-public-origin",
      placeholder: "https://drop.example.com", autocomplete: "off", "aria-label": t("DropDrawer 公网地址") });
    origin.addEventListener("input", () => ctx.setDraft("preview.public_origin", origin.value.trim()));
    return [
      callout("warn", t("外部服务会下载分享的文件内容。只添加你信任的服务，并确认它能访问下面的公网地址。只有超级管理员可以修改这一部分。")),
      h("div", { class: "group" },
        h("div", { class: "row stack" + (master ? "" : " disabled") },
          h("div", { class: "fields" },
            field(t("DropDrawer 公网地址"), origin))),
        addProvider(ctx)),
      providers.map((_, index) => providerCard(ctx, index, master)),
    ];
  }

  function render(ctx) {
    const { h, t, row, draftSwitch, sectionTitle } = ctx;
    const master = ctx.S.draft.preview.enabled;
    const general = h("div", { class: "group" },
      row({
        title: t("分享页预览"),
        desc: t("关闭后分享页不再显示「预览」按钮，访客只能下载。内置预览在访客的浏览器里解析文件，不经过第三方。"),
        control: draftSwitch("preview.enabled", { rerender: true, label: t("分享页预览"), id: "preview-enabled" }),
      }));
    const previewOrigin = h("input", { class: "input", value: ctx.S.draft.preview.interactive_html.preview_origin || "",
      id: "preview-origin", placeholder: "https://preview.example.net", autocomplete: "off", "aria-label": t("预览站点地址") });
    previewOrigin.addEventListener("input", () => ctx.setDraft("preview.interactive_html.preview_origin", previewOrigin.value.trim()));
    const interactive = h("div", { class: "group" },
      row({
        title: t("允许运行网页脚本"),
        desc: t("可信网页可在独立站点的隔离框中运行脚本。部分浏览器仍允许 WebRTC 联网，可能暴露访客 IP。请勿输入敏感信息。"),
        disabled: !master,
        control: draftSwitch("preview.interactive_html.enabled", {
          disabled: !master, label: t("允许运行网页脚本"), id: "preview-interactive",
        }),
      }),
      h("div", { class: "row stack" + (master ? "" : " disabled") },
        h("div", { class: "fields" },
          ctx.field(t("预览站点地址"), previewOrigin)),
        ctx.btn(t("测试已保存的预览站点"), { size: "sm", onclick: () => {
          // Keep the admin opener isolated. The public test page performs
          // exactly the same popup handoff as a recipient, using a sample.
          const raw = ctx.S.draft.preview.public_origin || location.origin;
          let url;
          try { url = new URL("/s/preview-check", raw); } catch { return ctx.toast(t("请检查公网地址"), "err"); }
          if (!["http:", "https:"].includes(url.protocol)) return ctx.toast(t("请检查公网地址"), "err");
          window.open(url.href, "_blank", "noopener,noreferrer");
        } }),
        h("div", { class: "row-desc" }, t("建议使用独立注册域名和 HTTPS，反向代理须保留 Host 和非默认端口。保存并启用后，点击测试，在新页运行内置样例。未配置时仅显示静态内容。"))));
    return h("div", { class: "page" },
      sectionTitle(t("总开关")), general,
      sectionTitle(t("内置预览"), t("按类别设置扩展名和大小上限。超过上限或不在列表里的文件只提供下载。同一扩展名只能属于一个已启用的类别。")),
      builtinGroup(ctx, master),
      sectionTitle(t("外部预览服务"), t("内置预览优先。云端文件可另选列表中首个匹配的外部服务，访客确认后该服务可读取原件。")),
      providerSection(ctx, master),
      sectionTitle(t("网页预览")), interactive);
  }

  window.DDPreviewAdmin = { render };
})();
