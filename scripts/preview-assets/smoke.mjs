// The Rust integration test serves the real page, policies and embedded assets.
// Only share metadata and file transfers use synthetic fixtures.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { chromium, webkit } from "playwright";
import { strToU8, zipSync } from "fflate";

const origin = process.argv[2];
// Interactive pages run here, in a new tab.
const previewOrigin = process.argv[3];
// Set SMOKE_SCREENSHOTS to a directory to keep screenshots for a visual check.
const shots = process.env.SMOKE_SCREENSHOTS;
const shot = (page, name) => shots ? page.screenshot({ path: `${shots}/${page.context().browser().browserType().name()}-${name}.png` }) : null;
const fixture = name => readFileSync(new URL("./fixtures/" + name, import.meta.url));
// One second of 8 kHz silence: every engine plays PCM WAV.
function wav(rate = 8000) {
  const data = Buffer.alloc(44 + rate, 128);
  data.write("RIFF", 0); data.writeUInt32LE(36 + rate, 4); data.write("WAVEfmt ", 8);
  data.writeUInt32LE(16, 16); data.writeUInt16LE(1, 20); data.writeUInt16LE(1, 22);
  data.writeUInt32LE(rate, 24); data.writeUInt32LE(rate, 28); data.writeUInt16LE(1, 32);
  data.writeUInt16LE(8, 34); data.write("data", 36); data.writeUInt32LE(rate, 40);
  return data;
}
const TYPES = { pdf: "application/pdf", wav: "audio/wav", zip: "application/zip" };
// An EPUB with a navigation document, a stylesheet and an SVG picture.
function epub() {
  const chapter = (title, body) => strToU8(`<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml">
    <head><title>${title}</title><link rel="stylesheet" href="style.css"/></head><body>${body}</body></html>`);
  return zipSync({
    mimetype: [strToU8("application/epub+zip"), { level: 0 }],
    "META-INF/container.xml": strToU8(`<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>`),
    "OEBPS/content.opf": strToU8(`<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0"><manifest>
      <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
      <item id="c1" href="one.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="two.xhtml" media-type="application/xhtml+xml"/>
      <item id="css" href="style.css" media-type="text/css"/><item id="dot" href="images/dot.svg" media-type="image/svg+xml"/>
      </manifest><spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>`),
    "OEBPS/nav.xhtml": strToU8(`<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
      <nav epub:type="toc"><ol><li><a href="one.xhtml">开始</a></li><li><a href="two.xhtml#end">结局</a></li></ol></nav></body></html>`),
    "OEBPS/style.css": strToU8("p { color: rgb(1, 2, 3); } @import url(https://example.com/x.css);"),
    "OEBPS/images/dot.svg": strToU8(`<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><circle cx="5" cy="5" r="5"/></svg>`),
    "OEBPS/one.xhtml": chapter("一", `<h1>第一章</h1><p>开头</p><img src="images/dot.svg" alt="dot"/><img src="https://example.com/x.png"/>`),
    "OEBPS/two.xhtml": chapter("二", `<p id="end">第二章内容</p>`),
  });
}
// One triangle with its buffer embedded, as glTF exporters write it.
function gltf() {
  const positions = Buffer.from(new Float32Array([0, 0, 0, 1, 0, 0, 0, 1, 0]).buffer);
  return Buffer.from(JSON.stringify({
    asset: { version: "2.0" }, scene: 0, scenes: [{ nodes: [0] }], nodes: [{ mesh: 0 }],
    meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }],
    buffers: [{ uri: "data:application/octet-stream;base64," + positions.toString("base64"), byteLength: 36 }],
    bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 36 }],
    accessors: [{ bufferView: 0, componentType: 5126, count: 3, type: "VEC3", min: [0, 0, 0], max: [1, 1, 0] }],
  }));
}
// Stands in for OnlyOffice's api.js: records the config it is given.
const FAKE_DOCS_API = `window.DocsAPI = { DocEditor: function (id, config) {
  window.docsConfig = config;
  const frame = document.createElement("iframe");
  document.getElementById(id).append(frame);
  this.destroyEditor = () => { window.docsDestroyed = true; };
  setTimeout(() => config.events.onAppReady());
} };`;
const files = new Map([
  ["sample.pdf", fixture("sample.pdf")],
  ["sample.docx", fixture("sample.docx")],
  ["scene.html", Buffer.from(`<script>
    window.initialViewport = [innerWidth, innerHeight];
  </script><script type="module">
    import { REVISION } from "https://unpkg.com/three@0.160.0/build/three.module.js";
    document.body.textContent = [REVISION, self.origin, window.opener === null].join("|");
  </script>`)],
  ["tone.wav", wav()],
  // Opened by the external services the Rust test configures.
  ["plan.odt", Buffer.from("odt")],
  ["deck.pptx", Buffer.from("pptx")],
  // Built-in format viewers.
  ["logo.svg", Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" width="64" height="32"><rect width="64" height="32" fill="#2165d6"/>
    <image href="https://example.com/x.png" width="8" height="8"/><script>top.svgRan = true</script></svg>`)],
  ["scan.tiff", fixture("sample.tiff")],
  ["photo.heic", fixture("sample.heic")],
  ["notes.md", Buffer.from("# 发布说明\n\n| 项目 | 状态 |\n|---|---|\n| 预览 | 完成 |\n\n![远程图](https://example.com/a.png)\n\n```rust\nfn main() {}\n```\n")],
  ["data.csv", Buffer.from("名称,数量\n苹果,3\n梨,5\n")],
  ["config.json", Buffer.from(JSON.stringify({ server: { port: 8080, hosts: ["a", "b"] }, debug: false }))],
  ["main.rs", Buffer.from("fn main() {\n    let answer = 42;\n}\n")],
  ["budget.xlsx", fixture("sample.xlsx")],
  // Archives, books, models and fonts.
  ["bundle.zip", Buffer.from(zipSync({
    "docs/readme.txt": strToU8("archive text 压缩包"),
    "docs/notes.md": strToU8("# 内部说明"),
    "images/scan.tiff": [fixture("sample.tiff"), { level: 0 }],
    "tool.exe": strToU8("MZ"),
  }))],
  ["book.epub", Buffer.from(epub())],
  ["shape.stl", Buffer.from("solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n")],
  ["shape.gltf", gltf()],
  ["sans.ttf", readFileSync(new URL("../../crates/server/src/routes/vendor/documents/font/LiberationSans-Regular.ttf", import.meta.url))],
]);
const items = [...files].map(([name, data]) => ({
  id: name, name, kind: "file", size: data.length, cloud_ready: true,
}));

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    console.log(engine.name(), browser.version(), origin);
    const context = await browser.newContext({ viewport: { width: 390, height: 844 }, locale: "zh-CN" });
    const page = await context.newPage();
    page.setDefaultTimeout(15000);
    const external = [];
    // Preview grants and ranged reads, served like the real endpoints.
    let grants = 0;
    const ranged = new Set();
    const sessions = [];
    // On the context, so the preview tab's requests are checked too.
    await context.route("**/*", route => {
      const url = new URL(route.request().url());
      if (url.origin === previewOrigin) return route.continue();
      if (url.origin !== origin) {
        external.push(url.origin);
        return route.abort();
      }
      if (url.pathname.endsWith("/meta")) return route.fulfill({ json: {
        items, item_count: items.length, name: "Preview", download_count: 0, max_downloads: 3,
        size: items.reduce((n, item) => n + item.size, 0),
      } });
      if (url.pathname.endsWith("/download"))
        return route.fulfill({ body: files.get(url.searchParams.get("item_id")) });
      if (url.pathname.endsWith("/preview-grant")) {
        grants++;
        return route.fulfill({ json: { grant: "g1", expires_in: 7200 } });
      }
      const preview = /\/preview\/([^/]+)$/.exec(url.pathname);
      if (preview && url.searchParams.get("grant") === "g1") {
        const name = decodeURIComponent(preview[1]);
        const data = files.get(name);
        const headers = { "Accept-Ranges": "bytes", "Content-Type": TYPES[name.split(".").pop()] || "application/octet-stream" };
        const range = /^bytes=(\d+)-(\d*)$/.exec(route.request().headers().range || "");
        if (!range) return route.fulfill({ status: 200, headers, body: data });
        const start = Number(range[1]);
        const end = range[2] ? Math.min(Number(range[2]), data.length - 1) : data.length - 1;
        ranged.add(name);
        return route.fulfill({ status: 206, body: data.subarray(start, end + 1),
          headers: { ...headers, "Content-Range": `bytes ${start}-${end}/${data.length}` } });
      }
      if (url.pathname === "/fake-viewer") return route.fulfill({ contentType: "text/html", body: "<p>fake viewer</p>" });
      if (url.pathname === "/oo/web-apps/apps/api/documents/api.js")
        return route.fulfill({ contentType: "text/javascript", body: FAKE_DOCS_API });
      if (url.pathname.endsWith("/preview-session/onlyoffice")) {
        sessions.push(route.request().postDataJSON());
        return route.fulfill({ json: { documentType: "slide", document: { title: "deck.pptx" }, token: "signed" } });
      }
      if (url.pathname.startsWith("/api/s/")) return route.fulfill({ status: 503 });
      return route.continue();
    });
    await page.goto(origin + "/s/abcdefgh");
    const open = name => page.locator(`[data-preview][aria-label$="${name}"]`).click();
    const close = () => page.locator("#preview-close").click();
    const frame = page.frameLocator("#preview-body iframe");
    // The canvas exists before PDF.js paints. Check for visible ink on each page.
    const painted = number => page.waitForFunction(n => {
      const canvas = document.querySelector(`.page[data-page-number="${n}"] canvas`);
      if (!canvas) return false;
      const pixels = canvas.getContext("2d").getImageData(0, 0, canvas.width, canvas.height).data;
      for (let i = 0; i < pixels.length; i += 4) {
        if (pixels[i] < 160 && pixels[i + 3] > 0) return true;
      }
      return false;
    }, number, { polling: 150, timeout: 15000 });
    await open("sample.pdf");
    await painted(1);
    await page.getByRole("button", { name: "下一页", exact: true }).click();
    await painted(2);
    // Arrow keys move to the next previewable file without closing the viewer.
    await page.keyboard.press("ArrowRight");
    await frame.getByText("DropDrawer 中文标题").waitFor();
    assert.equal(await page.locator("#preview-position").textContent(), `2 / ${files.size}`);
    await page.locator("#preview-prev").click();
    await painted(1);
    // The text layer is searchable, including CJK text that needs CMaps.
    const search = page.getByRole("searchbox", { name: "搜索" });
    await search.fill("文档");
    await page.locator(".pdf-matches", { hasText: "1/2" }).waitFor();
    await search.press("Enter");
    await page.locator(".pdf-matches", { hasText: "2/2" }).waitFor();
    await shot(page, "pdf-search");
    await search.fill("没有这段文字");
    await page.locator(".pdf-matches", { hasText: "无匹配" }).waitFor();
    await close();
    // Seeking uses ranged reads of the same grant.
    await open("tone.wav");
    await page.waitForFunction(() => document.querySelector("#preview-body audio")?.readyState >= 1);
    await page.locator("#preview-body audio").evaluate(audio => { audio.currentTime = 0.6; });
    await page.waitForFunction(() => !document.querySelector("#preview-body audio").seeking);
    assert.ok(ranged.has("tone.wav"), "audio is read in ranges");
    await shot(page, "audio");
    await close();
    // Reopening and saving reuse the grants: one download per file.
    await open("sample.pdf");
    await painted(1);
    const saved = page.waitForEvent("download");
    await page.locator("#preview-save").click();
    assert.equal((await saved).suggestedFilename(), "sample.pdf");
    await close();
    assert.equal(grants, 3);
    // A URL-template service gets the grant URL of exactly this file.
    page.on("dialog", dialog => dialog.accept());
    await open("plan.odt");
    const viewer = page.locator("#preview-body iframe");
    await page.frameLocator("#preview-body iframe").getByText("fake viewer").waitFor();
    const src = new URL(await viewer.getAttribute("src"));
    assert.equal(src.origin + src.pathname, origin + "/fake-viewer");
    assert.equal(src.searchParams.get("src"), origin + "/api/s/abcdefgh/preview/plan.odt?grant=g1&download=1");
    assert.equal(src.searchParams.get("n"), "plan.odt");
    assert.match(await viewer.getAttribute("sandbox"), /allow-scripts/);
    assert.ok(await page.getByText("由「Viewer」提供预览").isVisible());
    await close();
    // OnlyOffice gets the server-signed config for the file's grant.
    await page.getByLabel("外部预览 deck.pptx").click();
    await page.waitForFunction(() => window.docsConfig);
    assert.deepEqual(sessions, [{ item_id: "deck.pptx", grant: "g1", provider_id: "Docs", mobile: true }]);
    assert.equal(await page.evaluate(() => window.docsConfig.token), "signed");
    await page.locator("#preview-body iframe").waitFor();
    assert.equal(await page.locator("#preview-message").textContent(), "");
    await close();
    assert.ok(await page.evaluate(() => window.docsDestroyed));
    assert.equal(grants, 5);
    // A pending external session must leave the built-in action usable.
    let release;
    const pending = new Promise(resolve => { release = resolve; });
    await page.route("**/preview-session/onlyoffice", async route => {
      await pending;
      await route.abort().catch(() => {});
    });
    const requested = page.waitForRequest("**/preview-session/onlyoffice");
    await page.getByLabel("外部预览 deck.pptx").click();
    await requested;
    try {
      await page.getByRole("button", { name: "内置预览" }).click();
      await page.waitForFunction(() => document.querySelector("#preview-mode").hidden);
      assert.equal(grants, 5);
    } finally {
      release();
      await page.unroute("**/preview-session/onlyoffice");
    }
    await close();
    await open("sample.docx");
    await frame.getByText("DropDrawer 中文标题").waitFor();
    // docx-preview lays out real pages.
    await frame.locator("section.docx").first().waitFor();
    await close();
    // Pictures: SVG never runs its script, TIFF and HEIC are decoded when needed.
    const picture = page.locator("#preview-body .image-stage img");
    // The fixtures are 40×24, magenta at the top left: check real pixels, not just the size.
    const shown = async width => {
      await page.waitForFunction(w => document.querySelector("#preview-body .image-stage img")?.naturalWidth === w, width);
      return picture.evaluate(async img => {
        await img.decode();
        const canvas = document.createElement("canvas");
        canvas.width = img.naturalWidth;
        canvas.height = img.naturalHeight;
        const context = canvas.getContext("2d");
        context.drawImage(img, 0, 0);
        return [...context.getImageData(4, 4, 1, 1).data];
      });
    };
    const magenta = ([r, g, b, a]) => r > 150 && g < 110 && b > 150 && a === 255;
    await open("logo.svg");
    await shown(64);
    assert.ok((await picture.getAttribute("src")).startsWith("data:image/svg+xml"));
    assert.equal(await page.evaluate(() => window.svgRan), undefined);
    await page.getByRole("button", { name: "放大" }).click();
    await page.waitForFunction(() => document.querySelector(".image-level").textContent !== "100%");
    await page.getByRole("button", { name: "适应" }).click();
    await page.locator(".image-level", { hasText: "100%" }).waitFor();
    await close();
    await open("scan.tiff");
    assert.ok(magenta(await shown(40)), "TIFF pixels");
    await close();
    await open("photo.heic");
    assert.ok(magenta(await shown(40)), "HEIC pixels");
    await shot(page, "heic");
    await close();
    // Markdown renders in a sandboxed frame without web images.
    await open("notes.md");
    await frame.getByRole("heading", { name: "发布说明" }).waitFor();
    await frame.getByRole("cell", { name: "完成" }).waitFor();
    assert.equal(await frame.locator("img").count(), 0);
    await page.getByText("为保护隐私，未加载 1 张网络图片").waitFor();
    await shot(page, "markdown");
    await page.getByRole("tab", { name: "源码" }).click();
    await page.locator("#preview-body pre", { hasText: "# 发布说明" }).waitFor();
    await close();
    await open("data.csv");
    await page.getByRole("columnheader", { name: "数量" }).waitFor();
    await page.getByRole("cell", { name: "梨" }).waitFor();
    await page.getByText("共 2 行").waitFor();
    await close();
    await open("config.json");
    await page.locator(".json-tree", { hasText: "port: 8080" }).waitFor();
    await page.getByRole("tab", { name: "源码" }).click();
    await page.locator("#preview-body code.hljs .hljs-attr").first().waitFor();
    await close();
    await open("main.rs");
    await page.locator("#preview-body code.hljs .hljs-keyword", { hasText: "fn" }).waitFor();
    await shot(page, "code");
    await close();
    // Workbooks with several sheets get tabs.
    await open("budget.xlsx");
    await frame.getByText("服务器").waitFor();
    await page.getByRole("tab", { name: "Notes" }).click();
    await frame.getByText("Second sheet note").waitFor();
    await shot(page, "sheets");
    await close();
    // ZIP archives are listed from ranged reads; small entries open inside.
    await open("bundle.zip");
    const row = name => page.locator(".archive-row", { hasText: name });
    await row("docs/").waitFor();
    await page.getByText("4 个文件").waitFor();
    assert.ok(await row("tool.exe").isDisabled());
    assert.ok(ranged.has("bundle.zip"), "the archive is read in ranges");
    await row("docs/").click();
    await row("readme.txt").click();
    await page.locator("#preview-body pre", { hasText: "archive text 压缩包" }).waitFor();
    await page.getByRole("button", { name: "‹ 返回列表" }).click();
    await page.getByRole("button", { name: "压缩包" }).click();
    await row("images/").click();
    await row("scan.tiff").click();
    assert.ok(magenta(await shown(40)), "an image inside the archive");
    await shot(page, "archive-image");
    await close();
    // EPUB chapters with their own styles and pictures, nothing from the web.
    await open("book.epub");
    await frame.getByText("开头").waitFor();
    assert.deepEqual(await page.locator(".epub-chapters option").allTextContents(), ["开始", "结局"]);
    assert.equal(await frame.locator("img").count(), 1);
    assert.ok((await frame.locator("img").getAttribute("src")).startsWith("data:image/svg+xml"));
    assert.equal(await frame.locator("p").first().evaluate(p => getComputedStyle(p).color), "rgb(1, 2, 3)");
    await page.getByRole("button", { name: "下一章" }).click();
    await frame.getByText("第二章内容").waitFor();
    await shot(page, "epub");
    await close();
    // 3D models render on a canvas, or explain that WebGL is missing.
    for (const name of ["shape.stl", "shape.gltf"]) {
      await open(name);
      await page.waitForFunction(() => document.querySelector(".model-stage canvas") || document.querySelector("#preview-message").textContent.includes("3D"));
      if (await page.locator(".model-stage canvas").count()) {
        assert.equal(await page.locator("#preview-message").textContent(), "", name);
        await page.getByRole("button", { name: "重置视角" }).click();
        await shot(page, "model-" + name.split(".").pop());
      }
      await close();
    }
    // Fonts load into this page only while the viewer is open.
    await open("sans.ttf");
    await page.locator(".font-text").first().waitFor();
    const loaded = () => page.evaluate(() => [...document.fonts].some(face => face.family.includes("dropdrawer-preview")));
    assert.ok(await loaded());
    await page.getByRole("textbox", { name: "示例文字" }).fill("Hello 字体");
    assert.equal(await page.locator(".font-text").first().textContent(), "Hello 字体");
    await shot(page, "font");
    await close();
    assert.equal(await loaded(), false);
    // Interactive pages run in a new tab on the preview origin, with the
    // local Three.js module and no way back to this page.
    let releaseScene;
    const pendingScene = new Promise(resolve => { releaseScene = resolve; });
    await page.route("**/preview/scene.html?*", async route => {
      await pendingScene;
      await route.fallback();
    });
    const popup = page.waitForEvent("popup");
    await page.getByLabel("预览 scene.html", { exact: true }).click();
    const tab = await popup;
    await tab.waitForLoadState();
    assert.match(new URL(tab.url()).hash, /^#[a-f0-9]{32}$/);
    await tab.reload();
    // A new tab can hand off the file before its sandbox has a viewport.
    // A scene that computes its camera once at startup cannot recover on resize.
    const pendingLayout = await tab.addStyleTag({ content:
      "iframe { flex: none !important; width: 0 !important; height: 0 !important; }" });
    releaseScene();
    const scene = tab.frameLocator("iframe").getByText("160|null|true");
    await tab.locator("iframe").waitFor({ state: "attached" });
    await tab.evaluate(() => new Promise(resolve =>
      requestAnimationFrame(() => requestAnimationFrame(resolve))));
    await pendingLayout.evaluate(style => style.remove());
    await scene.waitFor();
    const assertViewport = async locator => {
      const { initial, current } = await locator.evaluate(() => ({
        initial: window.initialViewport, current: [innerWidth, innerHeight],
      }));
      assert.ok(current.every(size => size > 0));
      assert.deepEqual(initial, current, "start at the final viewport, without a loading row");
    };
    await assertViewport(scene);
    // A blank child must not restore the masked constructor. No connection is made.
    assert.equal(await tab.frameLocator("iframe").locator("body").evaluate(() => {
      if (typeof window.RTCPeerConnection !== "undefined") return false;
      const child = document.createElement("iframe");
      document.body.append(child);
      try { return typeof child.contentWindow.RTCPeerConnection === "undefined"; }
      catch (error) { return error.name === "SecurityError"; }
      finally { child.remove(); }
    }), true);
    await tab.getByText(/请勿输入密码/).waitFor();
    await tab.getByRole("button", { name: "重载" }).click();
    await scene.waitFor();
    const original = tab.waitForEvent("download");
    await tab.getByRole("button", { name: "下载原件" }).click();
    assert.deepEqual(readFileSync(await (await original).path()), files.get("scene.html"));
    assert.equal(new URL(tab.url()).hash, "", "the nonce leaves the address bar");
    await page.locator("#preview-close").waitFor({ state: "hidden" });
    await tab.setViewportSize({ width: 1280, height: 720 });
    assert.ok((await tab.locator("header").boundingBox()).height <= 56);
    await shot(tab, "interactive-tab");
    await tab.frameLocator("iframe").locator("body").evaluate(() => window.dispatchEvent(new Event("webglcontextcreationerror")));
    await tab.locator("#status", { hasText: "WebGL" }).waitFor();
    await tab.getByRole("button", { name: "重载" }).click();
    await scene.waitFor();
    await tab.frameLocator("iframe").locator("body").evaluate(() => window.dispatchEvent(new ErrorEvent("error")));
    await tab.locator("#status", { hasText: "运行出错" }).waitFor();
    await tab.getByRole("button", { name: "返回" }).click();
    await page.goto(origin + "/s/preview-check");
    const check = page.waitForEvent("popup");
    await page.getByRole("button", { name: /测试预览站点/ }).click();
    const diagnostic = await check;
    await diagnostic.frameLocator("iframe").getByText(/模块加载成功.*160/).waitFor();
    await diagnostic.close();
    // The preview origin serves nothing else.
    const direct = await context.newPage();
    assert.equal((await direct.goto(previewOrigin + "/s/abcdefgh")).status(), 404);
    await direct.close();
    // WebViews can open a separate browser without retaining window.opener.
    // Simulate that constraint and a desktop popup blocker in both engines.
    for (const ua of ["Mobile MicroMessenger/8.0", "Mobile QQ/9.1", "Desktop"]) {
      const mobile = await context.newPage();
      mobile.setDefaultTimeout(10000);
      await mobile.addInitScript(value => {
        Object.defineProperty(navigator, "userAgent", { value });
        if (value === "Mobile QQ/9.1") {
          Object.defineProperty(navigator, "canShare", { value: data => !!data.files.length });
          Object.defineProperty(navigator, "share", { value: async data => { window.sharedName = data.files[0].name; } });
        }
        window.open = () => { window.attemptedPopup = true; return null; };
      }, ua);
      let reads = 0, shells = 0;
      mobile.on("request", request => {
        if (request.url().endsWith("/preview-grant")) reads++;
        if (request.isNavigationRequest() && new URL(request.url()).origin === previewOrigin) shells++;
      });
      if (ua !== "Desktop") {
        const item = items.find(file => file.name === "scene.html");
        await mobile.route("**/meta", route => route.fulfill({ json: {
          ...item, items: [item], item_count: 1, download_count: 0, max_downloads: 1,
        } }));
        await mobile.emulateMedia({ colorScheme: "dark" });
      }
      await mobile.goto(origin + "/s/abcdefgh");
      assert.equal(await mobile.locator("#browser-help, #preview-copy, #preview-url").count(), 0);
      await mobile.getByLabel("预览 scene.html", { exact: true }).click();
      const shell = mobile.frameLocator("#preview-body iframe");
      await shell.frameLocator("iframe").getByText("160|null|true").waitFor();
      await assertViewport(shell.frameLocator("iframe").locator("body"));
      assert.equal(await mobile.evaluate(() => !!window.attemptedPopup), ua === "Desktop");
      assert.equal(await shell.locator("header").isVisible(), false);
      await mobile.locator("#preview-warning").waitFor();
      if (ua !== "Desktop") {
        assert.ok((await mobile.locator(".preview-bar").boundingBox()).height <= 56);
        await shot(mobile, "interactive-inline");
      }
      await shell.frameLocator("iframe").locator("body").evaluate(el => el.textContent = "before reload");
      await mobile.getByRole("button", { name: "重载" }).click();
      await shell.frameLocator("iframe").getByText("160|null|true").waitFor();
      assert.equal(shells, 1, "reload reuses the connected shell");
      const savedOriginal = mobile.waitForEvent("download");
      await mobile.locator("#preview-save").click();
      assert.deepEqual(readFileSync(await (await savedOriginal).path()), files.get("scene.html"));
      if (ua === "Mobile QQ/9.1") {
        assert.equal(await mobile.evaluate(() => window.sharedName), undefined);
        await mobile.getByRole("button", { name: "系统分享或保存" }).click();
        assert.equal(await mobile.evaluate(() => window.sharedName), "scene.html");
        await mobile.goBack();
      } else await mobile.locator("#preview-close").click();
      await mobile.locator("#preview").waitFor({ state: "hidden" });
      assert.equal(await mobile.locator('[data-preview][aria-label$=" scene.html"]').count(), 1);
      await mobile.getByLabel("预览 scene.html", { exact: true }).click();
      await shell.frameLocator("iframe").getByText("160|null|true").waitFor();
      assert.equal(reads, 1);
      if (ua === "Mobile MicroMessenger/8.0") {
        await mobile.goto(origin + "/s/preview-check");
        await mobile.getByRole("button", { name: /测试预览站点/ }).click();
        await mobile.frameLocator("#check-result iframe").frameLocator("iframe").getByText(/模块加载成功.*160/).waitFor();
      }
      await mobile.close();
    }
    for (const markup of ["<div id=app></div>", "<main><div><canvas></canvas></div></main>", "<div>加载中…</div>"]) {
      assert.equal(await page.evaluate(html => htmlFrame(html + "<script>draw()</script>", "app.html") === null, markup), true);
    }
    assert.equal(await page.evaluate(() => !!htmlFrame("<main>Readable</main><script>draw()</script>", "app.html")), true);
    // A stale lazy import must leave the original available without a reload.
    const stale = await context.newPage();
    await stale.goto(origin + "/s/abcdefgh");
    await stale.route("**/text.mjs", route => route.fulfill({ status: 404 }));
    await stale.route("**/share-viewer.js", route => route.fulfill({ status: 404 }));
    await stale.getByLabel("预览 notes.md").click();
    await stale.getByText(/预览组件已更新/).waitFor();
    const originalText = stale.waitForEvent("download");
    await stale.locator("#preview-save").click();
    assert.deepEqual(readFileSync(await (await originalText).path()), files.get("notes.md"));
    await stale.close();

    // Hold the viewer script open. Unlock and download must work before it arrives.
    const slow = await context.newPage();
    slow.setDefaultTimeout(10000);
    let resumeViewer;
    const delayedViewer = new Promise(resolve => { resumeViewer = resolve; });
    await slow.route("**/share-viewer.js", async route => {
      await delayedViewer;
      await route.continue();
    });
    let metadata = 0;
    await slow.route("**/meta", route => {
      metadata++;
      const locked = route.request().headers()["x-share-passcode"] !== "1234";
      return route.fulfill({ json: { locked, items: locked ? [] : items, item_count: items.length,
        name: "Slow", size: 100, max_downloads: 1, download_count: 0 } });
    });
    await slow.route("**/ticket", route => route.fulfill({ json: { ticket: "test" } }));
    await slow.goto(origin + "/s/abcdefgh", { waitUntil: "domcontentloaded" });
    await slow.locator("#pw").fill("1234");
    await slow.locator("#pw").press("Enter");
    const earlyDownload = slow.waitForEvent("download");
    await slow.locator("#download-0").click();
    assert.equal((await earlyDownload).suggestedFilename(), items[0].name);
    await slow.evaluate(() => { window.originalButton = document.getElementById("download-0"); });
    resumeViewer();
    await slow.getByLabel("预览 notes.md").waitFor();
    assert.equal(metadata, 2);
    assert.ok(await slow.evaluate(() => window.originalButton === document.getElementById("download-0")));
    await slow.close();

    // Stop a background read from the list. Retrying must use the same grant.
    const background = await context.newPage();
    background.setDefaultTimeout(10000);
    let resumeRead;
    const delayedRead = new Promise(resolve => { resumeRead = resolve; });
    const reads = [];
    await background.route("**/preview/notes.md?*", async route => {
      if (route.request().method() === "HEAD") return route.fallback();
      reads.push(route.request().url());
      if (reads.length > 1) return route.fallback();
      await delayedRead;
      await route.abort().catch(() => {});
    });
    await background.goto(origin + "/s/abcdefgh");
    const issuedBefore = grants;
    const reading = background.waitForRequest("**/preview/notes.md?*");
    await background.getByLabel("预览 notes.md").click();
    await reading;
    await background.locator("#preview-close").click();
    await background.getByRole("button", { name: "停止传输" }).click();
    resumeRead();
    await background.getByRole("button", { name: "重试预览" }).click();
    await background.frameLocator("#preview-body iframe").getByRole("heading", { name: "发布说明" }).waitFor();
    assert.equal(grants, issuedBefore + 1);
    assert.equal(reads.length, 2);
    assert.equal(reads[0], reads[1]);
    await background.close();

    // A delayed renderer must not trap an already cached one-use original.
    const rendering = await context.newPage();
    rendering.setDefaultTimeout(10000);
    let resumeModule;
    const delayedModule = new Promise(resolve => { resumeModule = resolve; });
    await rendering.route("**/text.mjs", async route => {
      await delayedModule;
      await route.continue().catch(() => {});
    });
    await rendering.goto(origin + "/s/abcdefgh");
    const importing = rendering.waitForRequest("**/text.mjs");
    await rendering.getByLabel("预览 notes.md").click();
    await importing;
    await rendering.locator("#preview-close").click();
    try {
      const cached = rendering.waitForEvent("download");
      await rendering.locator("#download-" + items.findIndex(item => item.name === "notes.md")).click();
      assert.deepEqual(readFileSync(await (await cached).path()), files.get("notes.md"));
    } finally {
      resumeModule();
      await rendering.close();
    }

    // A LAN-only download may be clicked before the async peer script arrives.
    const peerPage = await context.newPage();
    let releasePeer;
    const waiting = new Promise(resolve => { releasePeer = resolve; });
    await peerPage.route("**/share-peer.js?*", async route => {
      await waiting;
      await route.fulfill({ contentType: "text/javascript",
        body: "window.receiveLanShare = async (...args) => { window.usedGrant = args[7]; }" });
    });
    const local = { ...items[0], cloud_ready: false };
    await peerPage.route("**/meta", route => route.fulfill({ json: {
      ...local, items: [local], item_count: 1, visit_supported: true, max_downloads: 1, download_count: 0,
    } }));
    await peerPage.route("**/visit", route => route.fulfill({ json: { visit: "local-page", expires_in: 7200 } }));
    await peerPage.route("**/preview-grant", route => {
      assert.deepEqual(route.request().postDataJSON(), { item_id: local.id, visit: "local-page", download_only: true });
      return route.fulfill({ json: { grant: "local-file", expires_in: 7200 } });
    });
    await peerPage.goto(origin + "/s/abcdefgh", { waitUntil: "domcontentloaded" });
    await peerPage.locator("#download-0").click();
    await peerPage.locator("#status-0", { hasText: "正在连接" }).waitFor();
    releasePeer();
    await peerPage.waitForFunction(() => window.usedGrant === "local-file");
    await peerPage.close();

    const degraded = await context.newPage();
    await degraded.route("**/share-viewer.js", route => route.abort());
    await degraded.goto(origin + "/s/abcdefgh");
    await degraded.getByText(/预览组件加载失败/).waitFor();
    assert.equal(await degraded.locator("[data-preview]").count(), 0);
    const download = degraded.waitForEvent("download");
    await degraded.locator("#download-0").click();
    assert.equal((await download).suggestedFilename(), items[0].name);
    let metaReads = 0;
    await degraded.route("**/meta", route => {
      metaReads++;
      const unlocked = route.request().headers()["x-share-passcode"] === "1234";
      return route.fulfill({ json: { locked: !unlocked, name: "note", kind: "text", size: 3,
        max_downloads: 1, download_count: unlocked ? 1 : 0, text_content: unlocked ? "abc" : null } });
    });
    await degraded.reload();
    await degraded.locator("#pw").fill("1234");
    await degraded.evaluate(() => Promise.all([unlock(), unlock()]));
    await degraded.locator("#txt", { hasText: "abc" }).waitFor();
    assert.equal(metaReads, 2);
    await degraded.close();
    assert.deepEqual(external, []);
  } finally {
    await browser.close();
  }
}
