// Run with node --test crates/server/tests/public_share_preview.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = readFileSync(new URL("../src/routes/public_share.html", import.meta.url), "utf8");
const script = html.split("<script>")[1].split("</script>")[0].replace(/load\(\);\s*$/, "");

function page(items = []) {
  const elements = new Map();
  const saved = [];
  const element = () => ({
    sandbox: "",
    close() { this.open = false; },
    querySelector: () => ({}),
    showModal() { this.open = true; },
    setAttribute(key, value) { this[key] = value; },
    replaceChildren(child) { this.child = child; },
    click() { saved.push(this.download); },
  });
  const document = {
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
    document, window: { _bundleItems: items, addEventListener(name, fn) { this[name] = fn; } }, location: { search: "" },
    URLSearchParams, Blob, setTimeout: fn => fn(),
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

test("interactive HTML runs only in a separate script-only sandbox with policy before content", () => {
  const { context: p } = page();
  const source = '<html lang="ja"><body><script>draw()</script></body></html>';
  const frame = p.htmlFrame(source, "index.html", true);
  assert.equal(frame.sandbox, "allow-scripts");
  assert.equal(frame.referrerPolicy, "no-referrer");
  assert.match(frame.src, /^data:text\/html;charset=utf-8,/);
  const doc = decodeURIComponent(frame.src.slice(frame.src.indexOf(",") + 1));
  assert.ok(doc.endsWith(source));
  const policy = doc.slice(0, -source.length);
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
  } : { sandbox: "", setAttribute(key, value) { this[key] = value; } };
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
