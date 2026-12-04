// Run with node --test crates/server/tests/public_share_preview.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../src/routes/public_share.html", import.meta.url), "utf8");
const script = html.split("<script>")[1].split("</script>")[0].replace(/load\(\);\s*$/, "");

function page(items = [], userAgent = "") {
  const elements = new Map();
  const saved = [];
  const element = () => ({
    sandbox: "", srcdoc: "",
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
  const context = vm.createContext({
    document, window: { navigator: { userAgent }, _bundleItems: items, addEventListener(name, fn) { this[name] = fn; } }, location: { search: "", origin: "https://drawer.example" },
    URLSearchParams, Blob, AbortController, clearTimeout, setTimeout: fn => fn(),
    URL: { createObjectURL: () => "blob:test", revokeObjectURL() {} },
  });
  vm.runInContext(script, context);
  return { context, saved, get: document.getElementById };
}

const file = (name, size = 3) => ({ id: name, name, size, kind: "file", cloud_ready: true });

test("only supported files within the preview limits get an action", () => {
  const { context: p } = page();
  assert.equal(p.previewType(file("page.HTM")), "html");
  assert.equal(p.previewType(file("photo.JPG", 20 * 1024 ** 2)), "image/jpeg");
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

function bootstrap(doc, window = {}) {
  const script = doc.split('<script type="text/javascript">')[1].split("</script>")[0];
  let markup;
  vm.runInNewContext(script, {
    window, addEventListener() {}, document: { write(value) { markup = value; } },
  });
  return markup;
}

test("interactive HTML runs only in a separate script-only sandbox with policy before content", () => {
  const { context: p } = page();
  const source = '<html lang="ja"><body><script>draw()</script></body></html>';
  const frame = p.htmlFrame(source, "index.html", true);
  assert.equal(frame.sandbox, "allow-scripts");
  assert.equal(frame.referrerPolicy, "no-referrer");
  assert.equal(frame.src, undefined);
  const doc = frame.srcdoc;
  assert.equal(bootstrap(doc), source);
  const fixed = Object.defineProperty({}, "RTCPeerConnection", { value: function () {} });
  assert.throws(() => bootstrap(doc, fixed), /Cannot redefine/);
  const policy = doc;
  assert.match(policy, /default-src 'none'/);
  assert.match(policy, /script-src 'unsafe-inline'/);
  for (const directive of ["connect-src", "frame-src", "worker-src", "object-src"]) {
    assert.ok(policy.includes(directive + " 'none'"));
  }
  assert.match(frame.allow, /clipboard-write 'none'/);
  assert.match(policy, /form-action 'none'/);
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
  assert.equal(p.htmlFrame("<script>draw()</script>", "index.html", false), null);
});

test("HTML preview requires browser sandbox support", () => {
  const { context: p } = page();
  p.document.createElement = () => ({});
  assert.throws(() => p.htmlFrame("example", "index.html", true), /Cannot display/);
});

test("leaving the share removes the running frame and its controls", () => {
  const { context: p, get } = page();
  get("preview").showModal();
  get("preview-body").replaceChildren(p.htmlFrame("example", "index.html", true));
  get("preview-mode").onclick = () => {};
  p.window.pagehide();
  assert.equal(get("preview").open, false);
  assert.equal(get("preview-body").child, undefined);
  assert.equal(get("preview-mode").onclick, null);
});

test("the pinned Three.js module resolves locally without allowing CDN scripts", () => {
  const { context: p } = page();
  const url = "https://cdn.jsdelivr.net/npm/three@0.160.0/build/three.module.js";
  const source = `<script type="module">await import("${url}")</script>`;
  const render = text => p.htmlFrame(text, "scene.html", true).srcdoc;
  const doc = render(source);
  const local = "https://drawer.example/api/preview/three-0.160.0.js";
  const map = JSON.parse(doc.split('<script type="importmap">')[1].split("</script>")[0]);
  assert.equal(map.imports[url], local);
  assert.ok(Object.values(map.imports).every(value => value === local));
  const policy = doc.split('content="default-src')[1].split('"')[0];
  assert.ok(policy.includes("script-src 'unsafe-inline' " + local + ";"));
  assert.ok(!policy.includes("jsdelivr"));
  assert.equal(bootstrap(doc), source);
  assert.ok(!render(source.replace("0.160.0", "0.161.0")).includes(local));
});

test("module pages with a loading overlay offer the run action before rendering", () => {
  const { context: p } = page();
  p.document.createElement = () => ({
    sandbox: "", srcdoc: "", setAttribute() {},
    content: { querySelector: selector => selector.includes("module") || selector.includes("#loader") },
  });
  assert.equal(p.htmlFrame("scene", "scene.html", false), null);
});

test("only the active preview can display the fixed runtime error notice", () => {
  const { context: p, get } = page();
  const source = {};
  get("preview-body").querySelector = () => ({ contentWindow: source });
  const notify = from => p.window.message({ data: "preview-runtime-error", origin: "null", source: from });
  notify({});
  assert.equal(get("preview-message").textContent, undefined);
  notify(source);
  assert.match(get("preview-message").textContent, /could not run/);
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

test("browsers without import maps use the same local Three.js module", () => {
  const { context: p } = page();
  p.HTMLScriptElement = {};
  const source = '<script type="module">import("https://unpkg.com/three@0.160.0/build/three.module.js")</script>';
  const frame = p.htmlFrame(source, "scene.html", true);
  const doc = frame.srcdoc;
  assert.ok(bootstrap(doc).includes('import("https://drawer.example/api/preview/three-0.160.0.js")'));
  assert.ok(!doc.includes("unpkg.com"));
  assert.equal(frame.sandbox, "allow-scripts");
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

test("a WebGL startup failure offers a system-browser fallback", () => {
  const { context: p, get } = page();
  const source = {};
  get("preview-body").querySelector = () => ({ contentWindow: source });
  p.window.message({ data: "preview-graphics-error", origin: "null", source });
  assert.match(get("preview-message").textContent, /WebGL/);
  assert.equal(get("preview-copy").hidden, false);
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
