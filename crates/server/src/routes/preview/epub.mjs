// EPUB books, one chapter at a time. The book is unpacked in memory; each
// chapter is sanitized, its pictures, styles and fonts are inlined as data:
// URLs, and it is shown in a sandboxed frame with no scripts and no network.
const assets = new URL("./", import.meta.url).href;

const MAX_UNPACKED = 300 * 1024 * 1024;
const SVG = "http://www.w3.org/2000/svg";
const XLINK = "http://www.w3.org/1999/xlink";
const OPS = "http://www.idpf.org/2007/ops";
const CHAPTER_TYPES = new Set(["application/xhtml+xml", "text/html"]);
const MIME = {
  png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", svg: "image/svg+xml",
  ttf: "font/ttf", otf: "font/otf", woff: "font/woff", woff2: "font/woff2", css: "text/css",
};
const POLICY = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'";
const BOOK_STYLE = `body{max-width:40em;margin:auto;padding:clamp(16px,5vw,56px);font:17px/1.8 Georgia,"Songti SC",serif;
color:#222;background:#fff;overflow-wrap:anywhere}img,svg{max-width:100%;height:auto}`;

function dirname(path) {
  const slash = path.lastIndexOf("/");
  return slash < 0 ? "" : path.slice(0, slash + 1);
}

/** A path inside the book, from `href` relative to the folder `base`. */
export function resolvePath(base, href) {
  let clean;
  try {
    clean = decodeURIComponent(href.split("#")[0].split("?")[0]);
  } catch {
    return null;
  }
  if (!clean || /^[a-z][a-z0-9+.-]*:/i.test(clean)) return null;
  const parts = [];
  for (const part of (clean.startsWith("/") ? clean.slice(1) : base + clean).split("/")) {
    if (part === "..") parts.pop();
    else if (part && part !== ".") parts.push(part);
  }
  return parts.join("/");
}

const byTag = (node, name) => [...node.getElementsByTagNameNS("*", name)];

function parseXml(text) {
  const doc = new DOMParser().parseFromString(text || "", "application/xml");
  if (doc.getElementsByTagName("parsererror").length) throw new Error("Not a readable EPUB");
  return doc;
}

function base64(bytes) {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

/** The spine (reading order) and table of contents of an unpacked book. */
export function readBook(files) {
  const text = path => path && files[path] ? new TextDecoder().decode(files[path]) : null;
  const rootfile = byTag(parseXml(text("META-INF/container.xml")), "rootfile")[0];
  const opfPath = rootfile && rootfile.getAttribute("full-path");
  const opf = parseXml(text(opfPath));
  const base = dirname(opfPath);
  const manifest = new Map();
  for (const item of byTag(opf, "item")) {
    manifest.set(item.getAttribute("id"), {
      path: resolvePath(base, item.getAttribute("href") || ""),
      type: item.getAttribute("media-type") || "",
      properties: item.getAttribute("properties") || "",
    });
  }
  const spine = byTag(opf, "itemref").map(ref => manifest.get(ref.getAttribute("idref")))
    .filter(item => item && item.path && files[item.path] && CHAPTER_TYPES.has(item.type)).map(item => item.path);
  if (!spine.length) throw new Error("Not a readable EPUB");
  const titles = new Map();
  const nav = [...manifest.values()].find(item => item.properties.split(/\s+/).includes("nav"));
  if (nav && files[nav.path]) {
    const doc = new DOMParser().parseFromString(text(nav.path), "application/xhtml+xml");
    const toc = byTag(doc, "nav").find(el => (el.getAttributeNS(OPS, "type") || el.getAttribute("epub:type") || "").includes("toc"));
    for (const link of toc ? byTag(toc, "a") : []) {
      const path = resolvePath(dirname(nav.path), link.getAttribute("href") || "");
      if (path && !titles.has(path)) titles.set(path, link.textContent.trim());
    }
  }
  const ncx = [...manifest.values()].find(item => item.type === "application/x-dtbncx+xml");
  if (!titles.size && ncx && files[ncx.path]) {
    for (const point of byTag(parseXml(text(ncx.path)), "navPoint")) {
      const label = byTag(point, "text")[0];
      const content = byTag(point, "content")[0];
      const path = content && resolvePath(dirname(ncx.path), content.getAttribute("src") || "");
      if (path && label && !titles.has(path)) titles.set(path, label.textContent.trim());
    }
  }
  return { spine, titles, text };
}

/** One chapter as sanitized markup with its resources inlined. */
function chapterMarkup(book, files, path, DOMPurify) {
  const dir = dirname(path);
  const dataUrl = resource => {
    const bytes = resource && files[resource];
    if (!bytes) return null;
    const ext = resource.slice(resource.lastIndexOf(".") + 1).toLowerCase();
    return MIME[ext] && MIME[ext] !== "text/css" ? `data:${MIME[ext]};base64,${base64(bytes)}` : null;
  };
  // Only url()s that point into the book survive; @import is dropped.
  const inlineCss = (css, from) => (css || "")
    .replace(/@import[^;]*;/gi, "")
    .replace(/url\(\s*(['"]?)([^'")]+)\1\s*\)/gi, (_, __, href) => `url("${dataUrl(resolvePath(from, href)) || "data:,"}")`);
  const raw = book.text(path);
  let doc = new DOMParser().parseFromString(raw, "application/xhtml+xml");
  if (doc.getElementsByTagName("parsererror").length) doc = new DOMParser().parseFromString(raw, "text/html");
  let css = "";
  for (const link of doc.querySelectorAll("link")) {
    if (!/stylesheet/i.test(link.getAttribute("rel") || "")) continue;
    const sheet = resolvePath(dir, link.getAttribute("href") || "");
    css += inlineCss(book.text(sheet), dirname(sheet || "")) + "\n";
  }
  for (const style of doc.querySelectorAll("style")) css += inlineCss(style.textContent, dir) + "\n";
  for (const img of doc.querySelectorAll("img")) {
    const src = dataUrl(resolvePath(dir, img.getAttribute("src") || ""));
    if (src) img.setAttribute("src", src);
    else img.remove();
  }
  for (const image of doc.getElementsByTagNameNS(SVG, "image")) {
    const href = image.getAttributeNS(XLINK, "href") || image.getAttribute("href") || "";
    image.removeAttributeNS(XLINK, "href");
    const src = dataUrl(resolvePath(dir, href));
    if (src) image.setAttribute("href", src);
    else image.removeAttribute("href");
  }
  const body = doc.body || doc.documentElement;
  const clean = DOMPurify.sanitize(body.innerHTML, {
    FORBID_TAGS: ["style", "link", "form", "input", "button", "textarea", "select", "video", "audio", "source"],
  });
  const template = document.createElement("template");
  template.innerHTML = clean;
  for (const link of template.content.querySelectorAll("a[href]")) link.removeAttribute("href");
  return `<style>${BOOK_STYLE}\n${css.replace(/<\/style/gi, "<\\/style")}</style>` + template.innerHTML;
}

function chapterFrame(markup, t) {
  const frame = document.createElement("iframe");
  frame.title = t.document;
  frame.setAttribute("sandbox", "");
  frame.referrerPolicy = "no-referrer";
  frame.srcdoc = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${POLICY}">
    <meta name="viewport" content="width=device-width,initial-scale=1">` + markup;
  return frame;
}

function button(label, aria, action) {
  const el = document.createElement("button");
  el.type = "button";
  el.textContent = label;
  el.title = aria;
  el.setAttribute("aria-label", aria);
  el.onclick = action;
  return el;
}

/** Shows the EPUB in `blob`, starting at the first chapter. */
export async function showEpub(root, blob, { t, signal }) {
  const [{ unzipSync }, { DOMPurify }] = await Promise.all([import(assets + "fflate.mjs"), import(assets + "markdown.mjs")]);
  const bytes = new Uint8Array(await blob.arrayBuffer());
  if (signal.aborted) return;
  let unpacked = 0;
  const files = unzipSync(bytes, { filter: file => (unpacked += file.originalSize) <= MAX_UNPACKED });
  const book = readBook(files);
  const bar = document.createElement("div");
  bar.className = "viewer-bar epub-bar";
  const select = document.createElement("select");
  select.className = "epub-chapters";
  select.setAttribute("aria-label", t.chapters);
  book.spine.forEach((path, index) => {
    const option = document.createElement("option");
    option.value = String(index);
    option.textContent = book.titles.get(path) || t.chapter(index + 1);
    select.append(option);
  });
  const holder = document.createElement("div");
  holder.className = "epub-holder";
  const prev = button("‹", t.previousChapter, () => show(current - 1));
  const next = button("›", t.nextChapter, () => show(current + 1));
  select.onchange = () => show(Number(select.value));
  bar.append(prev, select, next);
  root.className = "epub-view";
  root.replaceChildren(bar, holder);
  let current = 0;
  function show(index) {
    current = Math.max(0, Math.min(book.spine.length - 1, index));
    select.value = String(current);
    prev.disabled = current === 0;
    next.disabled = current === book.spine.length - 1;
    holder.replaceChildren(chapterFrame(chapterMarkup(book, files, book.spine[current], DOMPurify), t));
  }
  show(0);
}
