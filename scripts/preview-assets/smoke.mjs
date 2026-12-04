// The Rust integration test serves the real page, policies and embedded assets.
// Only share metadata and file transfers use synthetic fixtures.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { chromium, webkit } from "playwright";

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
const TYPES = { pdf: "application/pdf", wav: "audio/wav" };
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
  ["scene.html", Buffer.from(`<script type="module">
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
        const headers = { "Accept-Ranges": "bytes", "Content-Type": TYPES[name.split(".").pop()] };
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
    assert.equal(grants, 2);
    // A URL-template service gets the grant URL of exactly this file.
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
    await open("deck.pptx");
    await page.waitForFunction(() => window.docsConfig);
    assert.deepEqual(sessions, [{ item_id: "deck.pptx", grant: "g1", provider_id: "Docs", mobile: true }]);
    assert.equal(await page.evaluate(() => window.docsConfig.token), "signed");
    await page.locator("#preview-body iframe").waitFor();
    assert.equal(await page.locator("#preview-message").textContent(), "");
    await close();
    assert.ok(await page.evaluate(() => window.docsDestroyed));
    assert.equal(grants, 4);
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
    // Interactive pages run in a new tab on the preview origin, with the
    // local Three.js module and no way back to this page.
    await open("scene.html");
    const popup = page.waitForEvent("popup");
    await page.getByRole("button", { name: "在新标签页运行" }).click();
    const tab = await popup;
    await tab.getByText(`160|${previewOrigin}|true`).waitFor();
    assert.equal(new URL(tab.url()).hash, "", "the nonce leaves the address bar");
    await page.locator("#preview-message", { hasText: "新标签页中运行" }).waitFor();
    await shot(tab, "interactive-tab");
    await tab.close();
    // The preview origin serves nothing else.
    const direct = await context.newPage();
    assert.equal((await direct.goto(previewOrigin + "/s/abcdefgh")).status(), 404);
    await direct.close();
    await close();
    assert.deepEqual(external, []);
  } finally {
    await browser.close();
  }
}
