// Only the format being viewed is loaded. No file bytes or share tickets leave
// the browser to reach a third-party viewer.
const assets = new URL("./", import.meta.url).href;
const packs = new Map();
async function resource(pack, name) {
  if (!packs.has(pack)) {
    packs.set(pack, fetch(assets + pack + ".json").then(r => r.json())
      .catch(error => { packs.delete(pack); throw error; }));
  }
  const encoded = (await packs.get(pack))[name];
  if (typeof encoded !== "string") throw new Error("Missing document resource");
  return Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
}

class CMaps {
  async fetch({ name }) {
    return { cMapData: await resource("cmaps", name + ".bcmap"), isCompressed: true };
  }
}
class Fonts {
  fetch({ filename }) { return resource("standard_fonts", filename); }
}

function button(label, action) {
  const el = document.createElement("button");
  el.textContent = label;
  el.onclick = action;
  return el;
}

export async function pdfViewer(root, blob, signal, t, fail) {
  const pdf = await import("./pdf.min.mjs");
  const data = await blob.arrayBuffer();
  if (signal.aborted) return;
  pdf.GlobalWorkerOptions.workerSrc = assets + "pdf.worker.min.mjs";
  const task = pdf.getDocument({
    data, isEvalSupported: false, enableXfa: false, maxImageSize: 16777216,
    CMapReaderFactory: CMaps, StandardFontDataFactory: Fonts, useWorkerFetch: false,
  });
  let rendering, resizeTimer;
  const resize = () => {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(draw, 150);
  };
  signal.addEventListener("abort", () => {
    clearTimeout(resizeTimer);
    window.removeEventListener("resize", resize);
    rendering?.cancel();
    task.destroy().catch(() => {});
  }, { once: true });
  const doc = await task.promise;
  if (signal.aborted) return;
  const bar = document.createElement("nav");
  bar.className = "pdf-bar";
  const stage = document.createElement("div");
  stage.className = "pdf-stage";
  const input = document.createElement("input");
  input.inputMode = "numeric";
  input.setAttribute("aria-label", t.pageNumber);
  const status = document.createElement("span");
  status.setAttribute("aria-live", "polite");
  let number = 1, zoom = 1, generation = 0;
  const prev = button(t.previous, () => { number--; draw(); });
  const next = button(t.next, () => { number++; draw(); });
  const minus = button("−", () => { zoom /= 1.25; draw(); });
  const plus = button("+", () => { zoom *= 1.25; draw(); });
  minus.setAttribute("aria-label", t.zoomOut);
  plus.setAttribute("aria-label", t.zoomIn);
  input.onchange = () => {
    const target = Number(input.value);
    if (Number.isInteger(target) && target >= 1 && target <= doc.numPages) number = target;
    draw();
  };
  input.onkeydown = event => { if (event.key === "Enter") input.blur(); };
  bar.append(prev, input, status, next, minus, plus);
  root.replaceChildren(bar, stage);
  window.addEventListener("resize", resize);
  // Render just one page, capping the backing canvas on high-DPI phones.
  async function draw() {
    const id = ++generation;
    rendering?.cancel();
    prev.disabled = number <= 1;
    next.disabled = number >= doc.numPages;
    minus.disabled = zoom <= 0.55;
    plus.disabled = zoom >= 3;
    input.value = String(number);
    status.textContent = "/ " + doc.numPages;
    try {
      const page = await doc.getPage(number);
      if (signal.aborted || id !== generation) return;
      const base = page.getViewport({ scale: 1 });
      const width = Math.min(1050, Math.max(160, stage.clientWidth - 24)) * zoom;
      const height = width * base.height / base.width;
      const ratio = Math.min(devicePixelRatio || 1, 4096 / Math.max(width, height),
        Math.sqrt(8000000 / (width * height)));
      const viewport = page.getViewport({ scale: width * ratio / base.width });
      const canvas = document.createElement("canvas");
      canvas.width = Math.ceil(viewport.width);
      canvas.height = Math.ceil(viewport.height);
      canvas.style.width = width + "px";
      canvas.setAttribute("aria-label", number + " " + status.textContent);
      stage.replaceChildren(canvas);
      stage.scrollTop = stage.scrollLeft = 0;
      rendering = page.render({ canvasContext: canvas.getContext("2d"), viewport });
      await rendering.promise;
      page.cleanup();
    } catch (error) {
      if (!signal.aborted && id === generation) fail(error);
    }
  }
  await draw();
}

export async function officeViewer(root, blob, signal, t, fail) {
  const bytes = await blob.arrayBuffer();
  if (signal.aborted) return;
  const worker = new Worker(assets + "office.js");
  const loading = document.createElement("div");
  loading.className = "office-note";
  loading.textContent = t.loading;
  root.replaceChildren(loading);
  const timer = setTimeout(() => finish(null), 30000);
  function stop() {
    clearTimeout(timer);
    worker.terminate();
    signal.removeEventListener("abort", stop);
  }
  function finish(html) {
    stop();
    if (signal.aborted) return;
    if (!html) { root.replaceChildren(); return fail(); }
    // Keep converted markup outside the share DOM. Do not follow document links,
    // execute embedded content, submit forms or load remote images.
    const template = document.createElement("template");
    template.innerHTML = html;
    template.content.querySelectorAll("meta,base,link,script,iframe,object,embed,form,template").forEach(el => el.remove());
    template.content.querySelectorAll("a,area").forEach(el => {
      el.removeAttribute("href");
      el.removeAttribute("xlink:href");
    });
    const frame = document.createElement("iframe");
    frame.title = t.document;
    frame.setAttribute("sandbox", "");
    frame.referrerPolicy = "no-referrer";
    frame.srcdoc = `<!doctype html><meta http-equiv="Content-Security-Policy"
      content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <style>body{max-width:900px;margin:auto;padding:clamp(16px,4vw,48px);font:16px/1.65 system-ui;overflow-wrap:anywhere}
      img{max-width:100%;height:auto}table{border-collapse:collapse}td,th{padding:5px;border:1px solid #bbb}</style>` + template.innerHTML;
    const note = document.createElement("div");
    note.className = "office-note";
    note.textContent = t.flow;
    root.replaceChildren(note, frame);
  }
  signal.addEventListener("abort", stop, { once: true });
  worker.onerror = () => finish(null);
  worker.onmessage = event => finish(event.data);
  worker.postMessage(bytes, [bytes]);
}
