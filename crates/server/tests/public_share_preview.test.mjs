// Run with node --test crates/server/tests/public_share_preview.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../src/routes/public_share.html", import.meta.url), "utf8");
const script = html.split("<script>")[1].split("</script>")[0].replace(/load\(\);\s*$/, "");
const viewer = readFileSync(new URL("../src/routes/preview/share_viewer.js", import.meta.url), "utf8");
const MB = 1024 ** 2;
// Mirrors PreviewSettings::default().public_config() on the server.
export const defaultConfig = {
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
  ],
};

function page(items = [], userAgent = "", config = defaultConfig) {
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
    replaceChildren(child) { this.child = child; },
    click() { saved.push(this.download); },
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
  const context = vm.createContext({
    document, window: {
      navigator: { userAgent }, _bundleItems: items,
      addEventListener(name, fn) { this[name] = fn; },
      removeEventListener(name, fn) { if (this[name] === fn) delete this[name]; },
    },
    location: { search: "", origin: "https://drawer.example" },
    crypto, URLSearchParams, Blob, AbortController, TextDecoder, clearTimeout, setTimeout: fn => fn(),
    URL: { createObjectURL: () => "blob:test", revokeObjectURL() {} },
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
  for (const item of [file("x.zip"), file("x.png", 20 * 1024 ** 2 + 1),
    file("x.html", 2 * 1024 ** 2 + 1), { ...file("x.txt"), kind: "text" }]) {
    assert.equal(p.previewType(item), null);
  }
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

test("cloud fallback carries the claim and ticket, keeps the passcode out of URLs and checks size", async () => {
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
    const params = new URL(url, "https://example.org").searchParams;
    assert.equal(params.get("ticket"), "temporary");
    assert.equal(params.get("peer_session"), "claimed");
    assert.equal(params.get("item_id"), "x.txt");
    return new Response("abc");
  };
  assert.equal(await (await p.readPreview(file("x.txt"))).text(), "abc");
  await assert.rejects(p.readPreview(file("x.txt", 2)), /Cannot display/);
  await assert.rejects(p.readPreview(file("x.txt", 4)), /Cannot display/);
});

test("denied access never triggers a second transfer", async () => {
  const { context: p } = page();
  p.window.receiveLanShare = async () => { throw Object.assign(new Error("expired"), { accessDenied: true }); };
  await assert.rejects(p.readPreview(file("x.txt")), /expired/);
});

test("a script-only document starts with an explicit action instead of an empty frame", () => {
  const { context: p } = page();
  p.document.createElement = tag => tag === "template" ? {
    content: {
      querySelector: selector => selector === "script",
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
const scriptsOn = { ...defaultConfig, interactive_html: true, preview_origin: PREVIEW_ORIGIN };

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
    data: { type: "dropdrawer-preview-content", nonce, html: "<p>scene</p>" }, origin: PREVIEW_ORIGIN,
  }]);
  assert.equal(p.window.message, undefined);
  assert.match(get("preview-message").textContent, /running in the new tab/);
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
    content: { querySelector: selector => selector === "script" ? {} : null, querySelectorAll: () => [], childNodes: [] },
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
    p.fetch = async () => new Response("web");
    assert.equal(await (await p.readPreview(file("x.txt"))).text(), "web");
    assert.equal(peers, 0);
    assert.equal(await (await p.readPreview({ ...file("x.txt"), cloud_ready: false })).text(), "lan");
    assert.equal(peers, 1);
  }
});

test("copying a share link never includes the legacy passcode or a download ticket", async () => {
  const { context: p } = page();
  p.location.search = "?p=example&ticket=temporary";
  let copied;
  p.navigator = { clipboard: { writeText: async url => { copied = url; } } };
  await p.copyShareLink({});
  assert.equal(copied, "https://drawer.example/s/__SHARE_CODE__");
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
  const off = page([], "", { ...defaultConfig, enabled: false }).context;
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
  const items = [file("a.txt"), file("b.zip"), file("c.log"), { ...file("d"), kind: "text" }, file("e.txt")];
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
  const { context: p, get } = page([], "", { ...defaultConfig, interactive_html: false });
  p.document.createElement = tag => tag === "template" ? {
    innerHTML: "",
    content: {
      querySelector: selector => selector === "script" ? {} : null,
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
    ...defaultConfig,
    formats: defaultConfig.formats.map(f => f.category === "video" ? { ...f, extensions: [...f.extensions, "mkv"] } : f),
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
  assert.match(get("usage").textContent, /1\/3/);
  p.closePreview();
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

test("external services take cloud copies first and leave other files to built-in viewers", () => {
  const config = {
    ...defaultConfig, public_origin: "https://drop.example",
    providers: [
      { id: "kk", kind: "kkfileview", name: "kk", url: "https://kk.example", extensions: ["docx", "dwg"], max_bytes: 100, open_mode: "embed" },
      { id: "ms", kind: "url_template", name: "ms", url: "https://v.example/?u={url}", extensions: ["docx", "pptx"], max_bytes: 1000, open_mode: "new_tab" },
    ],
  };
  const { context: p } = page([], "", config);
  assert.equal(p.previewType(file("plan.docx", 50)), "external");
  assert.equal(p.previewProvider(file("plan.docx", 50)).id, "kk");
  assert.equal(p.previewProvider(file("plan.docx", 500)).id, "ms", "the next service takes larger files");
  assert.equal(p.previewType({ ...file("plan.docx", 50), cloud_ready: false }), "office");
  assert.equal(p.previewType({ ...file("site.dwg", 50), cloud_ready: false }), null);
  assert.equal(p.previewType(file("site.dwg", 50)), "external");
  const off = page([], "", { ...config, enabled: false }).context;
  assert.equal(off.previewType(file("site.dwg", 50)), null);
});
