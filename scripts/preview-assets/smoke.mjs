// The Rust integration test serves the real page, policies and embedded assets.
// Only share metadata and file transfers use synthetic fixtures.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { chromium, webkit } from "playwright";

const origin = process.argv[2];
const fixture = name => readFileSync(new URL("./fixtures/" + name, import.meta.url));
const files = new Map([
  ["sample.pdf", fixture("sample.pdf")],
  ["sample.docx", fixture("sample.docx")],
  ["scene.html", Buffer.from(`<script type="module">
    import { REVISION } from "https://unpkg.com/three@0.160.0/build/three.module.js";
    document.body.textContent = [REVISION, self.origin, typeof RTCPeerConnection].join("/");
  </script>`)],
]);
const items = [...files].map(([name, data]) => ({
  id: name, name, kind: "file", size: data.length, cloud_ready: true,
}));

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    console.log(engine.name(), browser.version(), origin);
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, locale: "zh-CN" });
    page.setDefaultTimeout(15000);
    const external = [];
    await page.route("**/*", route => {
      const url = new URL(route.request().url());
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
      if (url.pathname.startsWith("/api/s/")) return route.fulfill({ status: 503 });
      return route.continue();
    });
    await page.goto(origin + "/s/abcdefgh");
    const open = name => page.locator(`[data-preview][aria-label$="${name}"]`).click();
    const close = () => page.locator("#preview-close").click();
    const frame = page.frameLocator("#preview-body iframe");
    // The canvas exists before PDF.js paints. Check for visible ink on each page.
    const painted = number => page.waitForFunction(n => {
      const canvas = document.querySelector(`canvas[aria-label="${n} / 2"]`);
      if (!canvas) return false;
      const pixels = canvas.getContext("2d").getImageData(0, 0, canvas.width, canvas.height).data;
      for (let i = 0; i < pixels.length; i += 4) {
        if (pixels[i] < 160 && pixels[i + 3] > 0) return true;
      }
      return false;
    }, number, { polling: 150, timeout: 15000 });
    await open("sample.pdf");
    await painted(1);
    await page.getByText("下一页", { exact: true }).click();
    await painted(2);
    await close();
    await open("sample.docx");
    await frame.getByText("DropDrawer 中文标题").waitFor();
    await close();
    await open("scene.html");
    await page.locator(".launch button").click();
    await frame.getByText("160/null/undefined").waitFor();
    assert.ok(await page.locator("#preview-warning").isVisible());
    await page.locator("#preview-mode").click();
    assert.ok(await page.locator("#preview-warning").isHidden());
    await close();
    assert.deepEqual(external, []);
  } finally {
    await browser.close();
  }
}
