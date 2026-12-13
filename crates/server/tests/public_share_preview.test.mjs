// Run with node --test crates/server/tests/public_share_preview.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../src/routes/public_share.html", import.meta.url), "utf8");
const script = html.split("<script>")[1].split("</script>")[0].replace(/load\(\);\s*$/, "");
const viewer = readFileSync(new URL("../src/routes/preview/share_viewer.js", import.meta.url), "utf8");
const MB = 1024 ** 2;
// Every built-in category switched on, so each viewer can be exercised.
export const allFormatsConfig = {
  enabled: true,
  interactive_html: false,
  preview_origin: "",
  providers: [],
  public_origin: "",
  formats: [
    { category: "image", extensions: ["png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "ico", "svg", "tif", "tiff", "heic", "heif"], max_bytes: 20 * MB },
    { category: "pdf", extensions: ["pdf"], max_bytes: 50 * MB },
    { category: "office", extensions: ["doc", "docx", "xls", "xlsx", "ppt", "pptx"], max_bytes: 20 * MB },
    { category: "text", extensions: ["txt", "md", "markdown", "json", "csv", "tsv", "log", "xml", "yaml", "yml", "toml",
      "ini", "conf", "css", "scss", "less", "js", "jsx", "ts", "tsx", "py", "rs", "go", "java", "kt", "swift", "dart",
      "c", "h", "cpp", "hpp", "cs", "rb", "php", "lua", "sql", "sh", "ps1", "bat", "diff", "patch"], max_bytes: 2 * MB },
    { category: "html", extensions: ["html", "htm"], max_bytes: 2 * MB },
    { category: "video", extensions: ["mp4", "m4v", "mov", "webm", "ogv"], max_bytes: 2048 * MB },
    { category: "audio", extensions: ["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus"], max_bytes: 500 * MB },
    { category: "archive", extensions: ["zip"], max_bytes: 2048 * MB },
    { category: "epub", extensions: ["epub"], max_bytes: 50 * MB },
    { category: "model", extensions: ["glb", "gltf", "stl", "obj"], max_bytes: 50 * MB },
    { category: "font", extensions: ["ttf", "otf", "woff", "woff2"], max_bytes: 20 * MB },
  ],
};

// Mirrors PreviewSettings::default().public_config() on the server: the
// advanced categories (html, epub, model, font) start off.
const OFF_BY_DEFAULT = ["html", "epub", "model", "font"];
export const defaultConfig = {
  ...allFormatsConfig,
  formats: allFormatsConfig.formats.filter(f => !OFF_BY_DEFAULT.includes(f.category)),
};

function page(items = [], userAgent = "", config = allFormatsConfig, extra = {}) {
  const elements = new Map();
  const saved = [];
  const element = () => ({
    sandbox: "", srcdoc: "",
    addEventListener(name, fn) { (this.listeners ??= {})[name] = fn; },
    close() { this.open = false; },
    querySelector: () => ({}),
    hasAttribute(name) { return !!this[name]; },
    remove() {},
    showModal() { this.open = true; },
    setAttribute(key, value) { this[key] = value; },
    append(...nodes) { this.children = [...(this.children || []), ...nodes]; },
    replaceChildren(...nodes) { this.children = nodes; this.child = nodes[0]; },
    click() { saved.push(this.download); },
    add(option) { (this.options ??= []).push(option); },
    reset() { this.value = undefined; },
  });
  const document = {
    addEventListener(name, fn) { (this.listeners ??= {})[name] = fn; },
    body: { append() {} },
    documentElement: { lang: "en" },
    createElement: element,
    querySelector: () => null,
    querySelectorAll: () => [],
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, element());
      return elements.get(id);
    },
  };
  document.getElementById("preview-config").textContent = JSON.stringify(config);
  let issued = 0;
  const context = vm.createContext({
    fetch: async (url, options) => {
      const answer = extra.fetch && await extra.fetch(url, options);
      if (answer) return answer;
      if (url.endsWith("/preview-grant")) return Response.json({ grant: "test-" + ++issued, expires_in: 7200 });
      if (options.method === "HEAD") return new Response(null, { headers: { "x-share-download-count": String(issued) } });
      throw new Error("unexpected request");
    },
    document, window: {
      navigator: { userAgent }, _bundleItems: items,
      addEventListener(name, fn) { this[name] = fn; },
      removeEventListener(name, fn) { if (this[name] === fn) delete this[name]; },
    },
    location: { search: "", origin: "https://drawer.example" },
    Option: class { constructor(text, value) { this.text = text; this.value = value; } },
    crypto, URLSearchParams, Blob, AbortController, TextDecoder, clearTimeout, setTimeout: () => 1,
    URL: { createObjectURL: () => "blob:test", revokeObjectURL() {} },
    ...extra.globals,
  });
  vm.runInContext(viewer, context);
  vm.runInContext(script, context);
  return { context, saved, get: document.getElementById };
}

const settle = () => new Promise(resolve => setTimeout(resolve, 20));
const file = (name, size = 3) => ({ id: name, name, size, kind: "file", cloud_ready: true });

test("only supported files within the preview limits get an action", () => {
  const { context: p } = page();
  assert.equal(p.previewType(file("page.HTM")), "html");
  assert.equal(p.previewType(file("photo.JPG", 20 * 1024 ** 2)), "image");
  for (const name of ["logo.svg", "scan.TIFF", "IMG_1.heic", "x.heif"]) assert.equal(p.previewType(file(name)), "image");
  assert.equal(p.previewType(file("readme.md")), "text");
  for (const item of [file("x.rar"), file("x.png", 20 * 1024 ** 2 + 1),
    file("x.html", 2 * 1024 ** 2 + 1), { ...file("x.txt"), kind: "text" }]) {
    assert.equal(p.previewType(item), null);
  }
});

test("a fresh server leaves web pages, e-books, 3D models and fonts unpreviewed", () => {
  const { context: p } = page([], "", defaultConfig);
  for (const name of ["page.html", "book.epub", "scene.glb", "type.woff2"]) assert.equal(p.previewType(file(name)), null);
  assert.equal(p.previewType(file("photo.jpg")), "image");
  assert.equal(p.previewType(file("clip.mp4")), "video");
});

test("LAN previews display literal text and save both originals without another claim", async () => {
  const items = [file("one.txt"), file("two.md")];
  const { context: p, saved, get } = page(items);
  let claims = 0;
  p.window.receiveLanShare = async (...args) => {
    assert.equal(args[5], true);
    claims++;
    return new Blob(["<b>"]);
  };
  await p.load(null, { items, item_count: 2, download_count: 0, max_downloads: 2, size: 6 });
  await p.openPreview(0);
  assert.equal(get("preview-body").child.textContent, "<b>");
  await p.openPreview(1);
  get("preview-save").onclick();
  await p.downloadFile(0);
  assert.deepEqual(saved, ["two.md", "one.txt"]);
  assert.equal(claims, 2);
  assert.match(get("usage").textContent, /2\/2/);
});

async function read(p, item) {
  const signal = new AbortController().signal;
  return p.readPreview(item, signal, await p.previewGrant(item, signal));
}

test("cloud fallback reuses the LAN grant and ticket, keeps the passcode out of URLs and checks size", async () => {
  const { context: p } = page();
  p.location.search = "?p=example";
  vm.runInContext('currentPasscode = new URLSearchParams(location.search).get("p")', p);
  p.window.receiveLanShare = async (_, item, pass, progress, attempt) => {
    attempt.session = "claimed";
    throw new Error("offline");
  };
  p.fetch = async (url, options) => {
    assert.ok(!url.includes("example"));
    if (url.endsWith("/ticket")) {
      assert.equal(JSON.parse(options.body).passcode, "example");
      return Response.json({ ticket: "temporary" });
    }
    if (url.endsWith("/preview-grant")) {
      assert.deepEqual(JSON.parse(options.body), { ticket: "temporary", item_id: "x.txt" });
      return Response.json({ grant: "shared", expires_in: 7200 });
    }
    assert.match(url, /preview\/x.txt\?grant=shared$/);
    return new Response("abc");
  };
  assert.equal(await (await read(p, file("x.txt"))).text(), "abc");
  await assert.rejects(read(p, file("x.txt", 2)), /Cannot display/);
  await assert.rejects(read(p, file("x.txt", 4)), /Cannot display/);
});

test("the report dialog posts the chosen reason and shows the server's answer as text", async () => {
  const { context: p, get } = page();
  assert.equal(get("report-open").textContent, "Report this share");
  assert.deepEqual(get("report-reason").options.map(o => o.value),
    ["copyright", "malware", "phishing", "illegal", "privacy", "other"]);
  const sent = [];
  let reply = new Response(null, { status: 202 });
  p.fetch = async (url, options) => { sent.push([url, JSON.parse(options.body)]); return reply; };
  get("report-open").onclick();
  assert.equal(get("report").open, true);
  get("report-reason").value = "malware";
  get("report-detail").value = "<img src=x onerror=alert(1)>";
  await get("report-form").onsubmit({ preventDefault() {} });
  assert.deepEqual(sent, [["/api/s/__SHARE_CODE__/report", { reason: "malware", detail: "<img src=x onerror=alert(1)>" }]]);
  assert.equal(get("report-status").textContent, "Thanks. The administrator will review this share.");
  assert.equal(get("report-submit").hidden, true);

  reply = new Response("Too many reports. Try again later", { status: 429 });
  get("report-open").onclick();
  assert.equal(get("report-submit").hidden, false);
  await get("report-form").onsubmit({ preventDefault() {} });
  assert.equal(get("report-status").textContent, "Too many reports. Try again later");
  assert.equal(get("report-submit").disabled, false);
});

test("programs and installers are flagged before download", () => {
  const { context: p } = page();
  for (const name of ["setup.EXE", "app.apk", "Tool.dmg", "run.ps1", "x.tar.sh", "doc.pdf.scr", "a.lnk", "archive.zip", "a.RAR", "backup.tar.gz", "x.7z"]) {
    assert.equal(p.riskyName(name), true, name);
  }
  for (const name of ["photo.jpg", "notes.txt", "exe", "", undefined]) {
    assert.equal(p.riskyName(name), false, String(name));
  }
  assert.match(p.riskNotice([{ kind: "file", name: "setup.exe" }]), /program/);
  assert.equal(p.riskNotice([{ kind: "text", name: "setup.exe" }, { kind: "file", name: "a.png" }]), "");
});

test("denied access never triggers a second transfer", async () => {
  const { context: p } = page();
  p.window.receiveLanShare = async () => { throw Object.assign(new Error("expired"), { accessDenied: true }); };
  await assert.rejects(read(p, file("x.txt")), /expired/);
});

test("a script-only document starts with an explicit action instead of an empty frame", () => {
  const { context: p } = page();
  p.document.createElement = tag => tag === "template" ? {
    content: {
      cloneNode: () => ({ textContent: "", querySelector: () => null, querySelectorAll: () => [] }), querySelector: selector => selector === "script",
      querySelectorAll: () => [],
      childNodes: [{ nodeType: 3, textContent: "\n" }],
    },
  } : { sandbox: "", srcdoc: "", setAttribute(key, value) { this[key] = value; } };
  assert.equal(p.htmlFrame("<script>draw()</script>", "index.html"), null);
});

test("HTML preview requires browser sandbox support", () => {
  const { context: p } = page();
  p.document.createElement = () => ({});
  assert.throws(() => p.htmlFrame("example", "index.html"), /Cannot display/);
});

test("leaving the share removes the running frame and its controls", () => {
  const { context: p, get } = page();
  get("preview").showModal();
  get("preview-body").replaceChildren({ tagName: "IFRAME" });
  get("preview-mode").onclick = () => {};
  p.window.pagehide();
  assert.equal(get("preview").open, false);
  assert.equal(get("preview-body").child, undefined);
  assert.equal(get("preview-mode").onclick, null);
});

const PREVIEW_ORIGIN = "https://preview.example";
const scriptsOn = { ...allFormatsConfig, interactive_html: true, preview_origin: PREVIEW_ORIGIN };

test("static HTML previews run no scripts and load nothing", () => {
  const { context: p } = page();
  p.document.createElement = tag => tag === "template" ? {
    innerHTML: "",
    content: { querySelector: () => null, querySelectorAll: () => [], childNodes: [{ nodeType: 3, textContent: "hi" }] },
  } : { sandbox: "", srcdoc: "", setAttribute(key, value) { this[key] = value; } };
  const frame = p.htmlFrame("<p>hi</p>", "index.html");
  assert.equal(frame.sandbox, "");
  assert.equal(frame.referrerPolicy, "no-referrer");
  assert.match(frame.srcdoc, /default-src 'none'/);
  assert.ok(!frame.srcdoc.includes("script-src"));
  assert.match(frame.allow, /clipboard-write 'none'/);
});

test("the pinned Three.js module resolves to the preview origin's copy only", () => {
  const { context: p } = page();
  const url = "https://cdn.jsdelivr.net/npm/three@0.160.0/build/three.module.js";
  const source = `<script type="module">import * as T from "${url}"; import("${url}")</script>`;
  const copy = p.interactiveCopy(source, PREVIEW_ORIGIN);
  assert.equal(copy.split(PREVIEW_ORIGIN + "/api/preview/three-0.160.0.js").length, 3);
  assert.ok(!copy.includes("jsdelivr"));
  const other = source.replaceAll("0.160.0", "0.161.0");
  assert.equal(p.interactiveCopy(other, PREVIEW_ORIGIN), other);
});

function previewTab(p) {
  const tab = { posted: [], postMessage(data, origin) { this.posted.push({ data, origin }); } };
  p.window.open = (url, target) => { tab.url = url; tab.target = target; return tab; };
  return tab;
}

test("interactive pages go only to the preview tab that answers with its nonce", () => {
  const { context: p, get } = page([], "", scriptsOn);
  p.setTimeout = () => 1;
  const tab = previewTab(p);
  p.runInNewTab("<p>scene</p>");
  const [base, nonce] = tab.url.split("#");
  assert.equal(base, PREVIEW_ORIGIN + "/");
  assert.match(nonce, /^[0-9a-f]{32}$/);
  assert.equal(tab.target, "_blank");
  const ready = { type: "dropdrawer-preview-ready", nonce };
  for (const event of [
    { source: {}, origin: PREVIEW_ORIGIN, data: ready },
    { source: tab, origin: "https://drawer.example", data: ready },
    { source: tab, origin: PREVIEW_ORIGIN, data: { ...ready, nonce: "0".repeat(32) } },
    { source: tab, origin: PREVIEW_ORIGIN, data: "dropdrawer-preview-ready" },
  ]) p.window.message(event);
  assert.equal(tab.posted.length, 0);
  p.window.message({ source: tab, origin: PREVIEW_ORIGIN, data: ready });
  assert.deepEqual(JSON.parse(JSON.stringify(tab.posted)), [{
    data: { type: "dropdrawer-preview-content", nonce, html: "<p>scene</p>", parentToolbar: false }, origin: PREVIEW_ORIGIN,
  }]);
  assert.doesNotMatch(get("preview-message").textContent, /Check the new tab/);
  p.window.message({ source: tab, origin: PREVIEW_ORIGIN, data: { ...ready, type: "dropdrawer-preview-accepted" } });
  assert.equal(p.window.message, undefined);
  assert.match(get("preview-message").textContent, /Check the new tab/);
});

test("a fast preview tab can connect before the file arrives", () => {
  const { context: p } = page([], "", scriptsOn);
  const tab = previewTab(p);
  const pending = p.openViewerTab();
  const nonce = tab.url.split("#")[1];
  p.window.message({ source: tab, origin: PREVIEW_ORIGIN,
    data: { type: "dropdrawer-preview-ready", nonce } });
  assert.equal(tab.posted.length, 0);
  let sent = false;
  pending.send("<p>late</p>", "late.html", null, () => { sent = true; }, assert.fail);
  assert.equal(sent, false);
  p.window.message({ source: tab, origin: PREVIEW_ORIGIN, data: { type: "dropdrawer-preview-accepted", nonce } });
  assert.equal(sent, true);
  assert.equal(tab.posted[0].data.html, "<p>late</p>");
  assert.equal(p.window.message, undefined);
});

test("a blocked or silent preview tab says what went wrong", () => {
  const { context: p, get } = page([], "", scriptsOn);
  p.window.open = () => null;
  p.runInNewTab("<p>scene</p>");
  assert.match(get("preview-message").textContent, /blocked the new tab/);
  const tab = previewTab(p);
  let expire;
  p.setTimeout = fn => { expire = fn; return 1; };
  p.runInNewTab("<p>scene</p>");
  expire();
  assert.match(get("preview-message").textContent, /did not respond/);
  assert.equal(p.window.message, undefined);
  assert.equal(tab.posted.length, 0);
});

test("script-only pages offer to run in a new tab when the admin allows it", () => {
  const { context: p, get } = page([], "", scriptsOn);
  p.document.createElement = tag => tag === "template" ? {
    innerHTML: "",
    content: { cloneNode: () => ({ textContent: "", querySelector: () => null, querySelectorAll: () => [] }), querySelector: selector => selector === "script" ? {} : null, querySelectorAll: () => [], childNodes: [] },
  } : {
    sandbox: "", srcdoc: "", setAttribute(key, value) { this[key] = value; },
    querySelector() { return (this.button ??= {}); },
  };
  p.setTimeout = () => 1;
  const tab = previewTab(p);
  p.showHtml("<script>draw()</script>", "scene.html");
  assert.equal(get("preview-mode").hidden, true);
  const card = get("preview-body").child;
  assert.match(card.innerHTML, /Run in new tab/);
  card.button.onclick();
  assert.ok(tab.url.startsWith(PREVIEW_ORIGIN + "/#"));
});

test("module pages with a loading overlay offer the run action before rendering", () => {
  const { context: p } = page();
  p.document.createElement = () => ({
    sandbox: "", srcdoc: "", setAttribute() {},
    content: { querySelector: selector => selector.includes("module") || selector.includes("#loader") },
  });
  assert.equal(p.htmlFrame("scene", "scene.html", false), null);
});

test("PDF and Office use separate limits and accept uppercase extensions", () => {
  const { context: p } = page();
  const mib = 1024 ** 2;
  assert.equal(p.previewType(file("report.PDF", 50 * mib)), "pdf");
  assert.equal(p.previewType(file("report.pdf", 50 * mib + 1)), null);
  for (const ext of ["doc", "DOCX", "xls", "xlsx", "ppt", "pptx"]) {
    assert.equal(p.previewType(file("sample." + ext, 20 * mib)), "office");
    assert.equal(p.previewType(file("sample." + ext, 20 * mib + 1)), null);
  }
});

test("one delivery allows reopening and saving on this page, but leaving clears the copy", async () => {
  const items = [file("once.txt")];
  const { context: p, saved, get } = page(items);
  let claims = 0;
  p.window.receiveLanShare = async () => {
    claims++;
    return new Blob(["abc"]);
  };
  await p.load(null, { items, item_count: 1, download_count: 0, max_downloads: 1, size: 3 });
  await p.openPreview(0);
  get("preview-close").onclick();
  await p.openPreview(0);
  get("preview-save").onclick();
  get("preview-close").onclick();
  await p.downloadFile(0);
  assert.deepEqual(saved, ["once.txt", "once.txt"]);
  assert.equal(claims, 1);
  assert.match(get("usage").textContent, /1\/1/);
  p.window.pagehide();
  assert.equal(vm.runInContext("previews.size", p), 0);
});

test("closing during the last transfer keeps the delivered copy without reopening the viewer", async () => {
  const items = [file("once.txt")];
  const { context: p, saved, get } = page(items);
  let finish;
  p.window.receiveLanShare = () => new Promise(resolve => { finish = resolve; });
  await p.load(null, { items, item_count: 1, download_count: 0, max_downloads: 1, size: 3 });
  const opening = p.openPreview(0);
  await settle();
  get("preview-close").onclick();
  finish(new Blob(["abc"]));
  await opening;
  assert.equal(get("preview").open, false);
  await p.downloadFile(0);
  assert.deepEqual(saved, ["once.txt"]);
});

test("WeChat and QQ read cloud previews directly but still support LAN-only files", async () => {
  for (const ua of ["Mobile MicroMessenger/8.0", "MQQBrowser/6.2 QQ/9.1"]) {
    const { context: p } = page([], ua);
    let peers = 0;
    p.window.receiveLanShare = async () => { peers++; return new Blob(["lan"]); };
    p.fetch = async url => url.endsWith("/preview-grant") ? Response.json({ grant: "mobile", expires_in: 7200 }) : new Response("web");
    assert.equal(await (await read(p, file("x.txt"))).text(), "web");
    assert.equal(peers, 0);
    assert.equal(await (await read(p, { ...file("x.txt"), cloud_ready: false })).text(), "lan");
    assert.equal(peers, 1);
  }
});

for (const [count, size] of [[16, 3], [3, 20 * 1024 ** 2]]) {
  test(`limited shares retain cached files before fetching beyond ${count} entries of ${size} bytes`, async () => {
    const items = Array.from({ length: count + 1 }, (_, i) => file(i + ".png", size));
    const { context: p, get, saved } = page(items);
    await p.load(null, { items, item_count: items.length, download_count: 0,
      max_downloads: count + 1, size: size * items.length });
    const blob = new Blob([new Uint8Array(size)]);
    p.Image = class {};
    let reads = 0;
    p.readPreview = async () => { reads++; return blob; };
    for (let i = 0; i < count; i++) {
      await p.openPreview(i);
      p.closePreview();
    }
    await p.openPreview(count);
    assert.match(get("preview-message").textContent, /storage is full/);
    p.closePreview();
    await p.openPreview(0);
    get("preview-save").onclick();
    await p.downloadFile(0);
    assert.deepEqual(saved, ["0.png", "0.png"]);
    assert.equal(reads, count);
  });
}

test("the admin's preview settings decide which files get a preview action", () => {
  const off = page([], "", { ...allFormatsConfig, enabled: false }).context;
  assert.equal(off.previewType(file("a.png")), null);
  const custom = page([], "", {
    enabled: true, interactive_html: false,
    formats: [{ category: "text", extensions: ["conf"], max_bytes: 10 }],
  }).context;
  assert.equal(custom.previewType(file("nginx.CONF")), "text");
  assert.equal(custom.previewType(file("nginx.conf", 11)), null);
  assert.equal(custom.previewType(file("notes.txt")), null);
  // A missing or broken config block never enables previews.
  const broken = page([], "", "not json").context;
  assert.equal(broken.previewType(file("a.png")), null);
});

test("text previews decode UTF-8, byte-order marks and GB18030", async () => {
  const { context: p } = page();
  const decode = bytes => p.decodeText(new Blob([new Uint8Array(bytes)]));
  assert.equal(await decode([0xe4, 0xb8, 0xad, 0xe6, 0x96, 0x87]), "中文");
  assert.equal(await decode([0xd6, 0xd0, 0xce, 0xc4]), "中文");
  assert.equal(await decode([0xef, 0xbb, 0xbf, 0x41]), "A");
  assert.equal(await decode([0xff, 0xfe, 0x2d, 0x4e]), "中");
  assert.equal(await decode([0xfe, 0xff, 0x4e, 0x2d]), "中");
});

test("the viewer steps between previewable files and skips the rest", async () => {
  const items = [file("a.txt"), file("b.rar"), file("c.log"), { ...file("d"), kind: "text" }, file("e.txt")];
  const { context: p, get } = page(items);
  // Each file is three bytes of its first letter.
  p.window.receiveLanShare = async (_, item) => new Blob([item.name[0].repeat(3)]);
  await p.load(null, { items, item_count: items.length, download_count: 0, max_downloads: null, size: 15 });
  assert.equal(p.neighbour(0, 1), 2);
  assert.equal(p.neighbour(2, -1), 0);
  assert.equal(p.neighbour(4, 1), null);
  await p.openPreview(0);
  assert.equal(get("preview-body").child.textContent, "aaa");
  assert.equal(get("preview-position").textContent, "1 / 3");
  assert.equal(get("preview-prev").disabled, true);
  assert.equal(get("preview-next").disabled, false);
  const keydown = p.document.listeners.keydown;
  keydown({ key: "ArrowRight", target: {}, preventDefault() {} });
  await settle();
  assert.equal(get("preview-body").child.textContent, "ccc");
  assert.equal(get("preview-position").textContent, "2 / 3");
  // Typing in a field never changes the file.
  keydown({ key: "ArrowRight", target: { tagName: "INPUT" }, preventDefault() {} });
  await settle();
  assert.equal(get("preview-body").child.textContent, "ccc");
});

test("with page scripts disabled HTML stays static and offers no run action", () => {
  const { context: p, get } = page([], "", { ...allFormatsConfig, interactive_html: false });
  p.document.createElement = tag => tag === "template" ? {
    innerHTML: "",
    content: {
      cloneNode: () => ({ textContent: "", querySelector: () => null, querySelectorAll: () => [] }), querySelector: selector => selector === "script" ? {} : null,
      querySelectorAll: () => [],
      childNodes: [],
    },
  } : { sandbox: "", srcdoc: "", setAttribute(key, value) { this[key] = value; } };
  p.showHtml('<script>draw()</script>', "scene.html");
  assert.equal(get("preview-mode").hidden, true);
  assert.match(get("preview-body").child.textContent, /needs scripts/);
});

test("a preview stays cached by item id when the list is rendered again", async () => {
  const items = [file("a.txt")];
  const { context: p, saved } = page(items);
  let claims = 0;
  p.window.receiveLanShare = async () => { claims++; return new Blob(["abc"]); };
  const meta = () => ({ items: items.map(item => ({ ...item })), item_count: 1, download_count: 0, max_downloads: 1, size: 3 });
  await p.load(null, meta());
  await p.openPreview(0);
  p.closePreview();
  await p.load(null, meta());
  await p.downloadFile(0);
  assert.deepEqual(saved, ["a.txt"]);
  assert.equal(claims, 1);
});

test("media previews need a cloud copy above the LAN limit and a known container", () => {
  const { context: p } = page([], "", {
    ...allFormatsConfig,
    formats: allFormatsConfig.formats.map(f => f.category === "video" ? { ...f, extensions: [...f.extensions, "mkv"] } : f),
  });
  assert.equal(p.previewType(file("clip.MP4", 1500 * MB)), "video");
  assert.equal(p.previewType({ ...file("clip.mp4", 301 * MB), cloud_ready: false }), null);
  assert.equal(p.previewType({ ...file("clip.mp4", 100 * MB), cloud_ready: false }), "video");
  assert.equal(p.previewType(file("song.flac")), "audio");
  assert.equal(p.previewType(file("clip.mkv")), null, "no browser container type for mkv");
});

test("cloud media plays from one preview grant that also covers saving", async () => {
  const items = [file("clip.mp4", 16)];
  const { context: p, get } = page(items);
  p.location.search = "?p=example";
  vm.runInContext('currentPasscode = new URLSearchParams(location.search).get("p")', p);
  const calls = [];
  p.fetch = async (url, options) => {
    calls.push(url);
    assert.ok(!url.includes("example"), "the passcode never appears in a URL");
    if (url.endsWith("/ticket")) return Response.json({ ticket: "temporary" });
    if (options.method === "HEAD") return new Response(null, { headers: { "x-share-download-count": "1" } });
    assert.ok(url.endsWith("/preview-grant"));
    assert.deepEqual(JSON.parse(options.body), { item_id: "clip.mp4", ticket: "temporary" });
    return Response.json({ grant: "g/1", expires_in: 7200 });
  };
  p.window.receiveLanShare = async () => { throw new Error("media must not go over the LAN when cloud ranges exist"); };
  await p.load(null, { items, item_count: 1, download_count: 0, max_downloads: 3, size: 16 });
  await p.openPreview(0);
  const player = get("preview-body").child;
  assert.equal(player.src, "/api/s/__SHARE_CODE__/preview/clip.mp4?grant=g%2F1");
  assert.equal(player.controls, true);
  p.closePreview();
  await settle();
  await p.openPreview(0);
  await p.downloadFile(0);
  assert.equal(calls.filter(url => url.endsWith("/preview-grant")).length, 1);
  assert.match(get("usage").textContent, /1\/3/);
});

test("media the browser cannot play is refused before a download is spent", async () => {
  const items = [file("clip.webm", 16)];
  const { context: p, get } = page(items);
  const create = p.document.createElement;
  p.document.createElement = tag => tag === "video" ? { canPlayType: () => "" } : create(tag);
  p.fetch = async () => { throw new Error("no grant expected"); };
  await p.load(null, { items, item_count: 1, download_count: 0, max_downloads: 1, size: 16 });
  await p.openPreview(0);
  assert.match(get("preview-message").textContent, /can.t play/);
  assert.equal(vm.runInContext("usage.count", p), 0);
});

const external = await import("../src/routes/preview/external.mjs");

test("kkFileView and URL templates receive the encoded grant URL and nothing else", () => {
  const fileUrl = "https://drop.example/api/s/abc/preview/i?grant=g&download=1";
  const kk = new URL(external.kkFileViewUrl("http://kk.example:8012", fileUrl, "季度 报告.docx"));
  assert.equal(kk.origin + kk.pathname, "http://kk.example:8012/onlinePreview");
  const decoded = new TextDecoder().decode(Uint8Array.from(atob(kk.searchParams.get("url")), c => c.charCodeAt(0)));
  assert.equal(decoded, fileUrl + "&fullfilename=" + encodeURIComponent("季度 报告.docx"));
  const filled = external.templateUrl("https://view.example/embed?src={url}&n={name}&e={ext}&s={size}&b={url_base64}",
    { fileUrl, name: "a&b.DOCX", size: 42 });
  const params = new URL(filled).searchParams;
  assert.equal(params.get("src"), fileUrl);
  assert.equal(params.get("n"), "a&b.DOCX");
  assert.equal(params.get("e"), "docx");
  assert.equal(params.get("s"), "42");
  assert.equal(atob(params.get("b")), fileUrl);
  assert.equal(external.base64("中"), "5Lit");
});

test("built-in previews remain available alongside optional external services", () => {
  const config = {
    ...allFormatsConfig, public_origin: "https://drop.example",
    providers: [
      { id: "kk", kind: "kkfileview", name: "kk", url: "https://kk.example", extensions: ["docx", "dwg"], max_bytes: 100, open_mode: "embed" },
      { id: "ms", kind: "url_template", name: "ms", url: "https://v.example/?u={url}", extensions: ["docx", "pptx"], max_bytes: 1000, open_mode: "new_tab" },
    ],
  };
  const { context: p } = page([], "", config);
  assert.equal(p.previewType(file("plan.docx", 50)), "office");
  assert.equal(p.previewProvider(file("plan.docx", 50)).id, "kk");
  assert.equal(p.previewProvider(file("plan.docx", 500)).id, "ms", "the next service takes larger files");
  assert.equal(p.previewType({ ...file("plan.docx", 50), cloud_ready: false }), "office");
  assert.equal(p.previewType({ ...file("site.dwg", 50), cloud_ready: false }), null);
  assert.equal(p.previewType(file("site.dwg", 50)), "external");
  const off = page([], "", { ...config, enabled: false }).context;
  assert.equal(off.previewType(file("site.dwg", 50)), null);
});

// ZIP browsing ------------------------------------------------------------------

const archive = await import(new URL("../src/routes/preview/archive.mjs", import.meta.url));

/** A stored-only ZIP. `zip64` moves every size and offset into ZIP64 extra fields. */
function storedZip(entries, { zip64 = false } = {}) {
  const parts = [];
  const central = [];
  let offset = 0;
  for (const { name, data, utf8 = true, encrypted = false } of entries) {
    const nameBytes = typeof name === "string" ? Buffer.from(name) : name;
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(nameBytes.length, 26);
    parts.push(local, nameBytes, data);
    const extra = zip64 ? Buffer.alloc(28) : Buffer.alloc(0);
    if (zip64) {
      extra.writeUInt16LE(1, 0);
      extra.writeUInt16LE(24, 2);
      extra.writeBigUInt64LE(BigInt(data.length), 4);
      extra.writeBigUInt64LE(BigInt(data.length), 12);
      extra.writeBigUInt64LE(BigInt(offset), 20);
    }
    const header = Buffer.alloc(46);
    header.writeUInt32LE(0x02014b50, 0);
    header.writeUInt16LE((utf8 ? 0x800 : 0) | (encrypted ? 1 : 0), 8);
    header.writeUInt16LE((2024 - 1980) << 9 | 3 << 5 | 9, 14);
    header.writeUInt32LE(zip64 ? 0xffffffff : data.length, 20);
    header.writeUInt32LE(zip64 ? 0xffffffff : data.length, 24);
    header.writeUInt16LE(nameBytes.length, 28);
    header.writeUInt16LE(extra.length, 30);
    header.writeUInt32LE(zip64 ? 0xffffffff : offset, 42);
    central.push(header, nameBytes, extra);
    offset += 30 + nameBytes.length + data.length;
  }
  const directory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  const tail = [];
  if (zip64) {
    const record = Buffer.alloc(56);
    record.writeUInt32LE(0x06064b50, 0);
    record.writeBigUInt64LE(BigInt(entries.length), 32);
    record.writeBigUInt64LE(BigInt(directory.length), 40);
    record.writeBigUInt64LE(BigInt(offset), 48);
    const locator = Buffer.alloc(20);
    locator.writeUInt32LE(0x07064b50, 0);
    locator.writeBigUInt64LE(BigInt(offset + directory.length), 8);
    tail.push(record, locator);
    end.writeUInt16LE(0xffff, 10);
    end.writeUInt32LE(0xffffffff, 12);
    end.writeUInt32LE(0xffffffff, 16);
  }
  return new Uint8Array(Buffer.concat([...parts, directory, ...tail, end]));
}

function bytesSource(bytes) {
  const reads = [];
  return { reads, size: bytes.length, read: async (start, end) => { reads.push([start, end]); return bytes.subarray(start, end); } };
}

test("ZIP listings read only the directory and decode UTF-8 and GBK names", async () => {
  const big = Buffer.alloc(200 * 1024, 7);
  const zip = storedZip([
    { name: "docs/readme.txt", data: Buffer.from("hello") },
    { name: Buffer.from([0xd6, 0xd0, 0xce, 0xc4, 0x2e, 0x74, 0x78, 0x74]), data: Buffer.from("gbk"), utf8: false },
    { name: "media/big.bin", data: big },
    { name: "secret.txt", data: Buffer.from("x"), encrypted: true },
    { name: "empty/", data: Buffer.alloc(0) },
  ]);
  const source = bytesSource(zip);
  const entries = await archive.readDirectory(source);
  assert.deepEqual(entries.map(e => e.name), ["docs/readme.txt", "中文.txt", "media/big.bin", "secret.txt", "empty/"]);
  const read = source.reads.reduce((sum, [start, end]) => sum + end - start, 0);
  assert.ok(read < 2048, "the file bodies are never read for the listing");
  assert.equal(entries[3].encrypted, true);
  assert.equal(entries[0].modified.getFullYear(), 2024);
  const tree = archive.folderTree(entries);
  assert.deepEqual([...tree.folders.keys()], ["docs", "media", "empty"]);
  assert.deepEqual(tree.files.map(f => f.label), ["中文.txt", "secret.txt"]);
  assert.equal(new TextDecoder().decode(await archive.readEntry(source, entries[0])), "hello");
  await assert.rejects(archive.readEntry(source, entries[3]), /ZIP/);
});

test("ZIP64 archives report sizes and offsets from their extra fields", async () => {
  const zip = storedZip([{ name: "a.txt", data: Buffer.from("first") }, { name: "b/c.txt", data: Buffer.from("second") }], { zip64: true });
  const source = bytesSource(zip);
  const entries = await archive.readDirectory(source);
  assert.deepEqual(entries.map(e => [e.name, e.size]), [["a.txt", 5], ["b/c.txt", 6]]);
  assert.equal(new TextDecoder().decode(await archive.readEntry(source, entries[1])), "second");
});

test("broken or hostile ZIP data is refused instead of read", async () => {
  await assert.rejects(archive.readDirectory(bytesSource(new Uint8Array(100))), /ZIP/);
  const zip = storedZip([{ name: "../../evil.txt", data: Buffer.from("x") }]);
  const tree = archive.folderTree(await archive.readDirectory(bytesSource(zip)));
  assert.deepEqual(tree.files.map(f => f.label), ["evil.txt"], "path segments never climb out");
  // A directory that claims to extend past the end of the file.
  const lying = storedZip([{ name: "a", data: Buffer.from("x") }]);
  new DataView(lying.buffer).setUint32(lying.length - 6, 0x7fffffff, true);
  await assert.rejects(archive.readDirectory(bytesSource(lying)), /ZIP/);
});

test("archives without a cloud copy preview only up to the LAN limit", () => {
  const { context: p } = page();
  assert.equal(p.previewType(file("big.zip", 300 * MB)), "archive");
  assert.equal(p.previewType({ ...file("big.zip", 300 * MB), cloud_ready: false }), null);
  assert.equal(p.previewType({ ...file("small.zip", 10 * MB), cloud_ready: false }), "archive");
  assert.equal(p.innerKind("photo.png", 10), "image");
  assert.equal(p.innerKind("notes.md", 10), "text");
  assert.equal(p.innerKind("tool.exe", 10), null);
});

test("whole-only storage does not advertise oversized archives or media", () => {
  const { context: p } = page();
  for (const name of ["large.zip", "large.mp4"]) {
    const item = { ...file(name, 400 * MB), ranges: false };
    assert.equal(p.previewType(item), null);
    assert.match(p.previewButton(item, 0, "mini-btn"), /full transfer/);
    assert.ok(p.previewType({ ...item, size: MB }));
  }
});

test("concurrent calls share one page grant and expiry requires an explicit decision", async () => {
  const item = file("clip.mp4");
  const { context: p } = page([item]);
  let reads = 0;
  p.fetch = async () => { reads++; return Response.json({ grant: "sample", expires_in: 7200 }); };
  const signal = new AbortController().signal;
  const urls = await Promise.all([p.previewGrant(item, signal), p.previewGrant(item, signal)]);
  assert.equal(urls[0], urls[1]);
  vm.runInContext('grants.get("clip.mp4").expires = 0', p);
  p.window.confirm = () => false;
  await assert.rejects(p.previewGrant(item, signal), /expired/);
  assert.equal(reads, 1);
});

test("declining mobile handoff or external delivery does not start a transfer", async () => {
  for (const name of ["page.html", "plan.dwg"]) {
    const items = [file(name)];
    const { context: p, get } = page(items, "MicroMessenger/8.0", {
      ...scriptsOn, providers: [{ name: "Viewer", extensions: ["dwg"], max_bytes: MB }],
    });
    await p.load(null, { items, item_count: 1, download_count: 0, max_downloads: 1, size: 3 });
    let prompts = 0;
    p.window.confirm = () => { prompts++; return false; };
    await p.openPreview(0, false, name === "page.html");
    assert.equal(prompts, 1);
    assert.ok(!get("preview").open);
  }
});

test("a truncated cloud preview can retry and save on the original one-use grant", async () => {
  const items = [file("once.txt")];
  const { context: p, get, saved } = page(items, "Mobile MicroMessenger/8.0");
  let issued = 0;
  const reads = [];
  p.fetch = async (url, options) => {
    if (url.endsWith("/preview-grant")) return Response.json({ grant: "once-" + ++issued, expires_in: 7200 });
    if (options.method === "HEAD") return new Response(null, { headers: { "x-share-download-count": "1" } });
    reads.push(url);
    return new Response(reads.length === 1 ? "a" : "abc");
  };
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: 3 });
  await p.openPreview(0);
  assert.equal(get("preview-save").disabled, false);
  assert.match(get("preview-message").textContent, /Cannot display/);
  await p.openPreview(0);
  assert.equal(get("preview-body").child.textContent, "abc");
  assert.equal(issued, 1);
  assert.equal(reads.length, 2);
  assert.equal(reads[0], reads[1]);
  await get("preview-save").onclick();
  assert.deepEqual(saved, ["once.txt"]);
  assert.match(get("usage").textContent, /1\/1/);
});

test("failed cloud preview can save via LAN without starting an ordinary download", async () => {
  const items = [file("lost.txt")];
  const { context: p, get } = page(items, "Mobile MicroMessenger/8.0");
  const transfers = [];
  p.window.receiveLanShare = async (...args) => transfers.push([args[5], args[7]]);
  p.fetch = async url => url.endsWith("/preview-grant")
    ? Response.json({ grant: "same-file", expires_in: 7200 })
    : new Response("offline", { status: 502 });
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: 3 });
  await p.openPreview(0);
  assert.equal(get("preview-save").disabled, false);
  await get("preview-save").onclick();
  assert.deepEqual(transfers, [[false, "same-file"]]);
});

test("explicit cancellation leaves the grant available for retry", async () => {
  const items = [file("stop.txt")];
  const { context: p, get } = page(items);
  const tokens = [];
  p.window.receiveLanShare = async (...args) => {
    tokens.push(args[7]);
    if (tokens.length === 1) await new Promise((_, reject) =>
      args[6].addEventListener("abort", () => reject(new Error("cancelled"))));
    return new Blob(["abc"]);
  };
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: 3 });
  const first = p.openPreview(0);
  await settle();
  get("preview-mode").onclick();
  await first;
  assert.match(get("preview-message").textContent, /stopped/);
  await p.openPreview(0);
  assert.deepEqual(tokens, ["test-1", "test-1"]);
  assert.equal(get("preview-body").child.textContent, "abc");
});

test("large archives check actual range support before reading any bytes", async () => {
  const items = [file("huge.zip", 250 * MB)];
  const { context: p, get } = page(items);
  const requests = [];
  p.fetch = async (url, options) => {
    requests.push(options.method);
    return url.endsWith("/preview-grant") ? Response.json({ grant: "dav", expires_in: 7200 })
      : new Response(null, { headers: { "accept-ranges": "none" } });
  };
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: items[0].size });
  await p.openPreview(0);
  assert.deepEqual(requests, ["POST", "HEAD"]);
  assert.match(get("preview-message").textContent, /full transfer/);
  assert.equal(get("preview-save").disabled, false);
});

test("a background read times out only after idle time and late data cannot replace the retry", async () => {
  const items = [file("once.txt")];
  const { context: p, get } = page(items, "Mobile MicroMessenger/8.0");
  const timers = new Map();
  let serial = 0;
  p.setTimeout = (fn, ms) => { timers.set(++serial, { fn, ms }); return serial; };
  p.clearTimeout = id => timers.delete(id);
  const idle = () => [...timers.values()].filter(t => t.ms === 60000);
  const normal = p.fetch;
  const reads = [];
  let stream, firstSignal;
  p.fetch = async (url, options) => {
    if (url.endsWith("/preview-grant") || options.method === "HEAD") return normal(url, options);
    reads.push(url);
    if (reads.length > 1) return new Response("new");
    firstSignal = options.signal;
    return new Response(new ReadableStream({ start(controller) { stream = controller; } }));
  };
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: 3 });
  const first = p.openPreview(0);
  await settle();
  p.closePreview();
  const before = idle()[0];
  stream.enqueue(new Uint8Array([97]));
  await settle();
  assert.equal(idle().length, 1);
  assert.notEqual(idle()[0], before);
  assert.match(get("status-0").child.textContent, /33%/);
  idle()[0].fn();
  await first;
  assert.ok(firstSignal.aborted);
  assert.equal(get("download-0").disabled, false);
  assert.match(get("status-0").textContent, /60 seconds/);
  await get("status-0").children.at(-1).onclick();
  assert.equal(reads.length, 2);
  assert.equal(reads[0], reads[1]);
  stream.enqueue(new Uint8Array([98, 99]));
  await settle();
  assert.equal(get("preview-body").child.textContent, "new");
  assert.equal(await vm.runInContext('previews.get("once.txt").text()', p), "new");
  assert.equal(idle().length, 0);
});

test("stopping a pending grant after closing releases the request even if fetch ignores abort", async () => {
  const items = [file("once.txt")];
  const { context: p, get } = page(items);
  const normal = p.fetch;
  let release;
  p.fetch = () => new Promise(resolve => { release = resolve; });
  await p.load(null, { items, max_downloads: 1, download_count: 0, size: 3 });
  const opening = p.openPreview(0);
  p.closePreview();
  get("status-0").children[1].onclick();
  await opening;
  assert.equal(get("download-0").disabled, false);
  p.fetch = normal;
  p.window.receiveLanShare = async () => new Blob(["abc"]);
  await p.openPreview(0);
  release(Response.json({ grant: "late", expires_in: 7200 }));
  await settle();
  assert.equal(vm.runInContext('grants.get("once.txt").grant', p), "test-1");
  assert.equal(get("preview-body").child.textContent, "abc");
});

test("standalone QQ Browser still attempts a local transfer", async () => {
  const { context: p } = page([], "Mobile MQQBrowser/15.2");
  p.window.receiveLanShare = async () => new Blob(["lan"]);
  p.fetch = async () => Response.json({ grant: "mobile", expires_in: 7200 });
  assert.equal(await (await read(p, file("x.txt"))).text(), "lan");
});

test("parallel preview and attachment requests share one page secret, never in a URL", async () => {
  const { context: p } = page();
  vm.runInContext("visitsEnabled = true", p);
  const requests = [];
  let visits = 0;
  p.fetch = async (url, init) => {
    assert.ok(!url.includes("page-secret"));
    if (url.endsWith("/visit")) {
      visits++;
      return Response.json({ visit: "page-secret", expires_in: 7200 });
    }
    requests.push(JSON.parse(init.body));
    return Response.json({ grant: "file-only", expires_in: 7200 });
  };
  const signal = new AbortController().signal;
  await Promise.all([p.previewGrant(file("a.txt"), signal), p.requestGrant(file("b.bin"), signal, true)]);
  assert.equal(visits, 1);
  assert.deepEqual(requests.sort((a,b) => a.item_id.localeCompare(b.item_id)), [
    { item_id: "a.txt", visit: "page-secret", download_only: false },
    { item_id: "b.bin", visit: "page-secret", download_only: true },
  ]);
  vm.runInContext("visit.expires = 0", p);
  p.window.confirm = () => false;
  await assert.rejects(p.requestGrant(file("c.bin"), signal, true));
  assert.equal(visits, 1);
});

test("preview refusal distinguishes unsupported media from the limited page cache", () => {
  const formats = [...allFormatsConfig.formats, { category: "video", extensions: ["avi"], max_bytes: 200 * MB }];
  const { context: p } = page([], "", { ...allFormatsConfig, formats });
  vm.runInContext("usage = { max: 1 }", p);
  assert.match(p.previewButton(file("clip.avi"), 0, ""), /can't play/);
  assert.match(p.previewButton({ ...file("clip.mp4", 65 * MB), cloud_ready: false }, 0, ""), /64 MiB/);
});

// Encrypted shares (docs/E2EE.md §4.4): the key comes from `#k=`, leaves the
// address bar at once, and everything is read from the cloud copy and
// decrypted here. Content is sealed independently with node:crypto.
async function sealedShare() {
  const { createCipheriv, randomBytes } = await import("node:crypto");
  const e2ee = await import("../src/routes/preview/e2ee.mjs");
  const linkKey = randomBytes(32);
  const keyId = "s7Kq2LmZ";
  const wrap = (id, ck) => {
    const nonce = randomBytes(12);
    const c = createCipheriv("aes-256-gcm", linkKey, nonce);
    c.setAAD(Buffer.from(`dd-share-v1\0${keyId}\0${id}`));
    return Buffer.concat([nonce, c.update(ck), c.final(), c.getAuthTag()]).toString("base64");
  };
  const seal = (ck, plain) => {
    const header = Buffer.alloc(17);
    header.write("DDE1");
    header[4] = 1;
    header.writeUInt32BE(4096, 6);
    randomBytes(7).copy(header, 10);
    const parts = [header];
    const count = Math.max(1, Math.ceil(plain.length / 4096));
    for (let i = 0; i < count; i++) {
      const iv = Buffer.concat([header.subarray(10), Buffer.alloc(5)]);
      iv.writeUInt32BE(i, 7);
      iv[11] = i === count - 1 ? 1 : 0;
      const c = createCipheriv("aes-256-gcm", ck, iv);
      c.setAAD(header);
      parts.push(c.update(plain.subarray(i * 4096, (i + 1) * 4096)), c.final(), c.getAuthTag());
    }
    return Buffer.concat(parts);
  };
  const plain = Buffer.from("secret notes\n".repeat(700));
  const [ckText, ckFile] = [randomBytes(32), randomBytes(32)];
  const sealedFile = seal(ckFile, plain);
  const encryption = (id, ck, stored) => ({ chunk_size: 4096, stored_size: stored, key_id: keyId, wrapped_key: wrap(id, ck) });
  const sealedText = seal(ckText, Buffer.from("你好"));
  const items = [
    { id: "t1", name: "Text", kind: "text", size: 6, text_content: sealedText.toString("base64"), encryption: encryption("t1", ckText, sealedText.length) },
    { ...file("encrypted", plain.length), id: "f1",
      encryption: { ...encryption("f1", ckFile, sealedFile.length), sealed_name: seal(ckFile, Buffer.from("notes.txt")).toString("base64") } },
  ];
  const meta = { items, item_count: 2, download_count: 0, max_downloads: null, size: 6 + plain.length, name: "Text 等 2 项", titled: false };
  const requests = [];
  const replaced = [];
  const blobs = [];
  const config = { ...allFormatsConfig, providers: [{ name: "Viewer", extensions: ["docx"], max_bytes: MB }] };
  const open = hash => page([], "", config, {
    fetch: async url => {
      requests.push(url);
      return url.includes("/preview/f1") || url.includes("item_id=f1") ? new Response(sealedFile) : null;
    },
    globals: {
      location: { search: "", hash, pathname: "/s/x", origin: "https://drawer.example" },
      history: { replaceState: (...args) => replaced.push(args) },
      URL: { createObjectURL: blob => { blobs.push(blob); return "blob:test"; }, revokeObjectURL() {} },
    },
  });
  return { e2ee, meta, plain, requests, replaced, blobs, open, hash: "#k=" + linkKey.toString("base64url") };
}

test("an encrypted share opens with the link's key and is read only from the cloud copy", async () => {
  const s = await sealedShare();
  const { context: p, get, saved } = s.open(s.hash);
  assert.equal(s.replaced.length, 1, "the key leaves the address bar");
  p.e2eeKit = async () => s.e2ee;
  // A device would hand over plaintext.
  let lan = 0;
  p.window.receiveLanShare = async () => { lan++; return new Blob(["plain"]); };
  await p.load(null, s.meta);
  assert.match(get("app").innerHTML, /End-to-end encrypted/);
  assert.match(get("app").innerHTML, /Text and 1 more item/, "an untitled share is named after the opened names");
  assert.match(get("app").innerHTML, /notes\.txt/);
  assert.doesNotMatch(get("app").innerHTML, /encrypted</);
  assert.equal(p.window._bundleItems[0].text_content, "你好");
  const sealedFile = p.window._bundleItems[1];
  assert.equal(p.previewType(sealedFile), "text");
  assert.equal(p.previewProvider({ ...sealedFile, name: "x.docx" }), null);
  assert.ok(p.previewProvider({ ...sealedFile, encryption: undefined, name: "x.docx" }), "the service is there for plain files");

  await p.downloadFile(1);
  assert.deepEqual(saved, ["notes.txt"]);
  assert.equal(get("status-1").textContent, vm.runInContext("T.saved", p));
  assert.equal(await s.blobs[0].text(), s.plain.toString(), "the saved file is the plaintext");
  await p.openPreview(1);
  assert.equal(get("preview-body").child.textContent, s.plain.toString());
  assert.ok(s.requests.some(url => url.includes("/preview/f1")), "the preview read the cloud copy");
  assert.equal(lan, 0);
});

test("without the key an encrypted share stays locked", async () => {
  const s = await sealedShare();
  const { context: p, get } = s.open("");
  p.e2eeKit = async () => s.e2ee;
  await p.load(null, s.meta);
  assert.match(get("app").innerHTML, /missing its key/);
  assert.match(get("app").innerHTML, /Encrypted file/);
  assert.equal(p.window._bundleItems[0].text_content, null);
  assert.equal(p.previewType(p.window._bundleItems[1]), null);
  await p.downloadFile(1);
  assert.match(get("status-1").textContent, /missing its key/);
  assert.equal(s.requests.length, 0);
});
