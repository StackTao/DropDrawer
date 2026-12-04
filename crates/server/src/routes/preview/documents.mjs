// Only the format being viewed is loaded. No file bytes or share tickets leave
// the browser to reach a third-party viewer.
const assets = new URL("./", import.meta.url).href;
// pdf.js asks for one CMap or standard font at a time; each is a separate,
// versioned (immutable) asset, so only the ones a document uses are fetched.
async function resource(name) {
  if (!/^[A-Za-z0-9_.-]+$/.test(name)) throw new Error("Invalid document resource");
  const response = await fetch(assets + name);
  if (!response.ok) throw new Error("Missing document resource");
  return new Uint8Array(await response.arrayBuffer());
}

class CMaps {
  async fetch({ name }) {
    return { cMapData: await resource("cmap-" + name + ".bcmap"), isCompressed: true };
  }
}
class Fonts {
  fetch({ filename }) { return resource("font-" + filename); }
}

function button(label, action, aria) {
  const el = document.createElement("button");
  el.type = "button";
  el.textContent = label;
  el.onclick = action;
  if (aria) {
    el.title = aria;
    el.setAttribute("aria-label", aria);
  }
  return el;
}

// pdf_viewer.mjs reads the core library from globalThis.pdfjsLib when it loads.
let modules;
function pdfModules() {
  modules ||= (async () => {
    const pdf = await import("./pdf.min.mjs");
    pdf.GlobalWorkerOptions.workerSrc = assets + "pdf.worker.min.mjs";
    globalThis.pdfjsLib = pdf;
    return { pdf, viewer: await import("./pdf_viewer.mjs") };
  })().catch(error => { modules = null; throw error; });
  return modules;
}

let styles;
function pdfStyles() {
  styles ||= new Promise((resolve, reject) => {
    const link = document.createElement("link");
    link.rel = "stylesheet";
    link.href = assets + "pdf_viewer.css";
    link.onload = resolve;
    link.onerror = () => { link.remove(); styles = null; reject(new Error("Missing viewer styles")); };
    document.head.append(link);
  });
  return styles;
}

// Without this the viewer would fetch Mozilla's locale files. The page sets
// its own labels, so viewer strings are left empty.
const quietL10n = {
  getLanguage: () => document.documentElement.lang || "en",
  getDirection: () => "ltr",
  get: async ids => Array.isArray(ids) ? ids.map(() => "") : "",
  translate: async () => {}, translateOnce: async () => {}, destroy: async () => {},
  pause() {}, resume() {},
};

const MIN_SCALE = 0.25, MAX_SCALE = 5;

/**
 * Continuous PDF viewer with selectable text and search. `source` is a Blob,
 * or `{ url, length }` for a ranged preview URL: pages then load on demand.
 */
export async function pdfViewer(root, source, signal, t, fail) {
  const [{ pdf, viewer: components }] = await Promise.all([pdfModules(), pdfStyles()]);
  if (signal.aborted) return;
  const common = {
    isEvalSupported: false, enableXfa: false, maxImageSize: 16777216,
    CMapReaderFactory: CMaps, StandardFontDataFactory: Fonts, useWorkerFetch: false,
  };
  const task = pdf.getDocument(source instanceof Blob
    ? { ...common, data: await source.arrayBuffer() }
    : { ...common, url: source.url, length: source.length, rangeChunkSize: 262144,
        disableAutoFetch: true, disableStream: true });
  const cleanup = [];
  signal.addEventListener("abort", () => {
    cleanup.forEach(fn => fn());
    task.destroy().catch(() => {});
  }, { once: true });
  const doc = await task.promise;
  if (signal.aborted) return;

  const stage = document.createElement("div");
  stage.className = "pdf-stage";
  const container = document.createElement("div");
  container.className = "pdf-container";
  const pages = document.createElement("div");
  pages.className = "pdfViewer";
  container.append(pages);
  stage.append(container);
  const bar = document.createElement("nav");
  bar.className = "pdf-bar";
  root.replaceChildren(bar, stage);

  const eventBus = new components.EventBus();
  const linkService = new components.PDFLinkService({
    eventBus, externalLinkTarget: components.LinkTarget.BLANK, externalLinkRel: "noopener noreferrer nofollow",
  });
  const findController = new components.PDFFindController({ eventBus, linkService });
  const viewer = new components.PDFViewer({
    container, viewer: pages, eventBus, linkService, findController, l10n: quietL10n,
    textLayerMode: 1, annotationMode: pdf.AnnotationMode.ENABLE, removePageBorders: false,
    maxCanvasPixels: 8000000,
  });
  linkService.setViewer(viewer);
  cleanup.push(() => { viewer.cleanup(); linkService.setDocument(null); viewer.setDocument(null); });

  const input = document.createElement("input");
  input.inputMode = "numeric";
  input.setAttribute("aria-label", t.pageNumber);
  const total = document.createElement("span");
  total.textContent = "/ " + doc.numPages;
  const prev = button("‹", () => viewer.previousPage(), t.previous);
  const next = button("›", () => viewer.nextPage(), t.next);
  const minus = button("−", () => viewer.decreaseScale(), t.zoomOut);
  const plus = button("+", () => viewer.increaseScale(), t.zoomIn);
  input.onchange = () => {
    const target = Number(input.value);
    if (Number.isInteger(target) && target >= 1 && target <= doc.numPages) viewer.currentPageNumber = target;
    else input.value = String(viewer.currentPageNumber);
  };
  input.onkeydown = event => { if (event.key === "Enter") input.blur(); };

  const search = document.createElement("input");
  search.type = "search";
  search.className = "pdf-search";
  search.placeholder = t.searchDocument;
  search.setAttribute("aria-label", t.searchDocument);
  const matches = document.createElement("span");
  matches.className = "pdf-matches";
  matches.setAttribute("aria-live", "polite");
  const find = (type, findPrevious = false) => eventBus.dispatch("find", {
    source: null, type, query: search.value, caseSensitive: false, entireWord: false,
    highlightAll: true, findPrevious, matchDiacritics: false,
  });
  const findPrev = button("↑", () => find("again", true), t.findPrevious);
  const findNext = button("↓", () => find("again"), t.findNext);
  search.oninput = () => find("");
  search.onkeydown = event => {
    if (event.key !== "Enter") return;
    event.preventDefault();
    find("again", event.shiftKey);
  };
  const pageGroup = document.createElement("span");
  pageGroup.className = "pdf-group";
  pageGroup.append(prev, input, total, next, minus, plus);
  const findGroup = document.createElement("span");
  findGroup.className = "pdf-group";
  findGroup.append(search, matches, findPrev, findNext);
  bar.append(pageGroup, findGroup);

  const update = () => {
    const page = viewer.currentPageNumber;
    if (document.activeElement !== input) input.value = String(page);
    prev.disabled = page <= 1;
    next.disabled = page >= doc.numPages;
    minus.disabled = viewer.currentScale <= MIN_SCALE;
    plus.disabled = viewer.currentScale >= MAX_SCALE;
  };
  const showMatches = ({ matchesCount, state }) => {
    const searching = search.value.trim() !== "";
    findPrev.disabled = findNext.disabled = !searching || !matchesCount || !matchesCount.total;
    if (!searching) matches.textContent = "";
    else if (state === components.FindState.NOT_FOUND || (matchesCount && matchesCount.total === 0)) matches.textContent = t.notFound;
    else if (matchesCount && matchesCount.total) matches.textContent = t.matches(matchesCount.current, matchesCount.total);
  };
  eventBus.on("pagesinit", () => {
    viewer.currentScaleValue = container.clientWidth < 700 ? "page-width" : "auto";
    update();
  });
  eventBus.on("pagechanging", update);
  eventBus.on("scalechanging", update);
  eventBus.on("updatefindmatchescount", showMatches);
  eventBus.on("updatefindcontrolstate", showMatches);
  eventBus.on("pagerendered", ({ error }) => { if (error && !signal.aborted) fail(error); });
  // Keep fitted zoom levels fitted when a phone rotates or the window resizes.
  let resizeTimer;
  const resize = () => {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      const value = viewer.currentScaleValue;
      if (value === "auto" || value === "page-width" || value === "page-fit") viewer.currentScaleValue = value;
    }, 150);
  };
  window.addEventListener("resize", resize);
  cleanup.push(() => { clearTimeout(resizeTimer); window.removeEventListener("resize", resize); });

  findPrev.disabled = findNext.disabled = true;
  viewer.setDocument(doc);
  linkService.setDocument(doc, null);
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
