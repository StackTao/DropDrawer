// Share page viewer: which files preview, how text and HTML render, and moving
// between files. Loaded asynchronously as a classic script. These
// functions share the page globals (T, body, message, mode, ...) at call time.
"use strict";

// Set by the admin console. Missing or broken config means no previews.
const PREVIEW_CONFIG = (() => {
  const fallback = { enabled: false, formats: [], providers: [], interactive_html: false, preview_origin: "" };
  try {
    const node = document.getElementById("preview-config");
    const parsed = JSON.parse(node && node.textContent || "null");
    if (!parsed || !Array.isArray(parsed.formats)) return fallback;
    return { ...parsed, providers: Array.isArray(parsed.providers) ? parsed.providers : [] };
  } catch {
    return fallback;
  }
})();

// Pictures images.mjs can show: natively, as SVG, or after decoding TIFF/HEIC.
const IMAGE_EXTENSIONS = new Set(["jpg", "jpeg", "png", "gif", "webp", "avif", "bmp", "ico", "svg", "tif", "tiff", "heic", "heif"]);
// Shown as they are; every other text file goes through text.mjs.
const PLAIN_TEXT = new Set(["txt", "log"]);
// Asked of canPlayType before a download is spent. QuickTime files are usually
// H.264, which browsers play even though they reject "video/quicktime".
const MEDIA_TYPES = {
  mp4: "video/mp4", m4v: "video/mp4", mov: "video/mp4", webm: "video/webm", ogv: "video/ogg",
  mp3: "audio/mpeg", m4a: "audio/mp4", aac: "audio/aac", wav: "audio/wav", flac: "audio/flac",
  ogg: "audio/ogg", oga: "audio/ogg", opus: "audio/ogg; codecs=opus",
};
// Without a cloud copy media and archives arrive whole over the LAN and stay in memory.
const LAN_MEDIA_LIMIT = 300 * 1024 * 1024;
const LAN_ARCHIVE_LIMIT = 200 * 1024 * 1024;

function extensionOf(name) {
  const dot = name.lastIndexOf(".");
  return dot < 0 ? "" : name.slice(dot + 1).toLowerCase();
}

/**
 * The external service that opens this file, or null. Services download the
 * cloud copy themselves, so files without one keep the built-in viewers.
 */
function previewProvider(item) {
  // An outside service would get ciphertext, and must never get the key.
  if (!PREVIEW_CONFIG.enabled || !item || item.kind !== "file" || !item.cloud_ready || item.encryption) return null;
  const ext = extensionOf(item.name);
  return PREVIEW_CONFIG.providers.find(p => ext && p.extensions.includes(ext) && item.size <= p.max_bytes) || null;
}

/** Viewer for a drawer item, or null. */
function previewType(item) {
  return builtinType(item) || (previewProvider(item) ? "external" : null);
}

function builtinType(item) {
  if (!PREVIEW_CONFIG.enabled || !item || item.kind !== "file") return null;
  // Encrypted files are read whole and decrypted here: no ranged reads.
  if (item.encryption) {
    if (!item.contentKey || !item.cloud_ready) return null;
    item = { ...item, cloud_ready: false };
  }
  const ext = extensionOf(item.name);
  if (!ext) return null;
  const format = PREVIEW_CONFIG.formats.find(f => f.extensions.includes(ext));
  if (!format || item.size > format.max_bytes) return null;
  const streamed = item.cloud_ready && ["pdf", "archive", "video", "audio"].includes(format.category);
  if (usage && usage.max && !streamed && item.size > 64 * 1024 * 1024) return null;
  if (format.category === "video" || format.category === "audio") {
    return MEDIA_TYPES[ext] && ((item.cloud_ready && item.ranges !== false) || item.size <= LAN_MEDIA_LIMIT) ? format.category : null;
  }
  if (format.category === "archive") return (item.cloud_ready && item.ranges !== false) || item.size <= LAN_ARCHIVE_LIMIT ? "archive" : null;
  if (format.category !== "image") return format.category;
  return IMAGE_EXTENSIONS.has(ext) ? "image" : null;
}

function previewButton(item, idx, style) {
  const builtin = builtinType(item);
  const ext = extensionOf(item.name);
  const format = PREVIEW_CONFIG.formats.find(f => f.extensions.includes(ext));
  const provider = previewProvider(item);
  if (!builtin && !provider && PREVIEW_CONFIG.enabled && format && item.size <= format.max_bytes) {
    const media = ["video", "audio"].includes(format.category);
    const reason = media && !MEDIA_TYPES[ext] ? T.mediaUnsupported
      : usage && usage.max && !item.cloud_ready && item.size > 64 * 1024 * 1024 ? T.tooLarge
      : media || format.category === "archive" ? T.wholeTooLarge
      : usage && usage.max && item.size > 64 * 1024 * 1024 ? T.tooLarge : "";
    if (reason) return `<span class="preview-note">${reason}</span>`;
  }
  const button = (label, external, interactive = false) => `<button class="${style}" data-preview aria-label="${esc(label)} ${esc(item.name)}" onclick="openPreview(${idx}, ${external}, ${interactive})">${esc(label)}</button>`;
  const interactive = builtin === "html" && Boolean(PREVIEW_CONFIG.interactive_html && PREVIEW_CONFIG.preview_origin);
  const warning = interactive ? `<span class="preview-note preview-trust">${T.trust}</span>` : "";
  return warning + (builtin ? button(T.preview, false, interactive) : "") + (provider ? button(T.external, true) : "");
}

/** Whether this browser can probably play the file. "" from canPlayType means no. */
function mediaPlayable(type, name) {
  const probe = document.createElement(type);
  return typeof probe.canPlayType !== "function" || probe.canPlayType(MEDIA_TYPES[extensionOf(name)] || "") !== "";
}

/** Native player. `src` is a ranged preview URL or a blob URL. */
function showMedia(type, src, name) {
  const player = document.createElement(type);
  player.controls = true;
  player.preload = "metadata";
  player.setAttribute("playsinline", "");
  player.setAttribute("aria-label", name);
  player.onerror = () => { if (player.isConnected) message.textContent = T.mediaUnsupported; };
  player.src = src;
  body.className = "media-view";
  body.replaceChildren(player);
}

// Text files from Windows tools are often GB18030 (GBK). Try strict UTF-8 first.
async function decodeText(blob) {
  const bytes = new Uint8Array(await blob.arrayBuffer());
  const decode = (label, view = bytes, fatal = false) => new TextDecoder(label, { fatal }).decode(view);
  if (bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) return decode("utf-8", bytes.subarray(3));
  if (bytes[0] === 0xff && bytes[1] === 0xfe) return decode("utf-16le", bytes.subarray(2));
  if (bytes[0] === 0xfe && bytes[1] === 0xff) return decode("utf-16be", bytes.subarray(2));
  try {
    return decode("utf-8", bytes, true);
  } catch {
    try {
      return decode("gb18030");
    } catch {
      return decode("utf-8");
    }
  }
}

// Pages that import these exact, pinned Three.js URLs get the local copy on
// the preview origin instead, which blocks every other network load.
const threeModules = [
  "https://cdn.jsdelivr.net/npm/three@0.160.0/build/three.module.js",
  "https://fastly.jsdelivr.net/npm/three@0.160.0/build/three.module.js",
  "https://unpkg.com/three@0.160.0/build/three.module.js",
  "https://registry.npmmirror.com/three/0.160.0/files/build/three.module.js",
];
// How long the preview tab has to say it is ready for the page.
const HANDOFF_TIMEOUT = 20000;

/** The copy of a shared page that runs on the preview origin; the download stays unchanged. */
function interactiveCopy(text, previewOrigin) {
  const local = previewOrigin + "/api/preview/three-0.160.0.js";
  return threeModules.reduce((copy, url) => copy.split(url).join(local), text);
}

function randomHex(bytes) {
  return Array.from(crypto.getRandomValues(new Uint8Array(bytes)), b => b.toString(16).padStart(2, "0")).join("");
}

let handoff = null;
// The admin opens this page without an opener. Exercise the same HTTPS,
// popup handshake, sandbox and local module as a real share, without a file.
function checkPreviewSite(root) {
  const origin = PREVIEW_CONFIG.preview_origin;
  if (!PREVIEW_CONFIG.interactive_html || !origin || origin === location.origin ||
      (!origin.startsWith("https://") && !/^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(origin))) {
    root.textContent = T.checkConfig;
    return;
  }
  const button = document.createElement("button");
  button.textContent = T.checkSite + " · " + origin;
  const result = document.createElement("p");
  result.id = "check-result";
  button.onclick = () => {
    const sample = '<script type="module">import { REVISION } from "https://unpkg.com/three@0.160.0/build/three.module.js";' +
      'document.body.textContent = ' + JSON.stringify(T.checkOk) + ' + REVISION;</script>';
    runInNewTab(sample, T.checkSite, null, result);
  };
  root.replaceChildren(button, result);
}

function stopHandoff() {
  if (!handoff) return;
  clearTimeout(handoff.timer);
  window.removeEventListener("message", handoff.listener);
  handoff = null;
}

function canEmbedPreview() {
  return PREVIEW_CONFIG.public_origin === location.origin &&
    !!PREVIEW_CONFIG.preview_origin && PREVIEW_CONFIG.preview_origin !== location.origin;
}

// Both transports use the same origin, source and nonce checks. File bytes
// stay in browser memory. No passcode or grant is placed in the preview URL.
// The shell and file can finish loading in either order. Start the timeout
// only when there is content to send, so slow downloads don't lose the tab.
function connectViewer(target, nonce, parentToolbar = false) {
  stopHandoff();
  const origin = PREVIEW_CONFIG.preview_origin;
  let connected = false, sent = false, deliver, accepted;
  const listener = event => {
    const data = event.data;
    if (event.source !== target || event.origin !== origin || !data || data.nonce !== nonce) return;
    if (data.type === "dropdrawer-preview-ready") {
      connected = true;
      if (deliver) deliver();
    } else if (sent && data.type === "dropdrawer-preview-accepted") {
      stopHandoff();
      accepted();
    }
  };
  window.addEventListener("message", listener);
  handoff = { listener, timer: null };
  return (text, name, original, ready, failed) => {
    accepted = ready;
    const fail = () => { stopHandoff(); failed(); };
    deliver = () => {
      try {
        if (target.closed) return fail();
        target.postMessage({ type: "dropdrawer-preview-content", nonce,
          html: interactiveCopy(text, origin), name, original, parentToolbar }, origin);
        sent = true;
      } catch { fail(); }
    };
    handoff.timer = setTimeout(fail, HANDOFF_TIMEOUT);
    if (connected) deliver();
  };
}

function openViewerTab() {
  const nonce = randomHex(16);
  let tab;
  try { tab = window.open(PREVIEW_CONFIG.preview_origin + "/#" + nonce, "_blank"); }
  catch { return null; }
  return tab && { send: connectViewer(tab, nonce), close: () => { stopHandoff(); tab.close(); } };
}

function embedViewer(container, text, name, parentToolbar, ready, failed) {
  const origin = PREVIEW_CONFIG.preview_origin;
  const nonce = randomHex(16);
  const frame = document.createElement("iframe");
  frame.title = name;
  frame.referrerPolicy = "no-referrer";
  frame.src = origin + "/#" + nonce;
  container.replaceChildren(frame);
  const target = frame.contentWindow;
  const reload = () => target.postMessage({ type: "dropdrawer-preview-reload", nonce }, origin);
  connectViewer(target, nonce, parentToolbar)(text, name, undefined, () => ready(reload), failed);
}

function runInNewTab(text, name, original, output = message) {
  const tab = embedded && canEmbedPreview() ? null : openViewerTab();
  if (output === message && canEmbedPreview()) return openInteractive(text, name, original, tab);
  const fallback = reason => {
    if (!canEmbedPreview()) { output.textContent = reason; return; }
    embedViewer(output, text, name, false, () => {}, () => { output.textContent = T.tabFailed; });
  };
  if (!tab) return fallback(T.popupBlocked);
  output.textContent = "";
  tab.send(text, name, original, () => { output.textContent = T.tabOpened; }, () => fallback(T.tabFailed));
}

function openInteractive(text, name, original, tab) {
  const fallback = (reason = T.tabFailed) => {
    stopHandoff();
    reloadPage.hidden = sharedWarning.hidden = true;
    reloadPage.onclick = null;
    showHtml(text, name, original);
    message.textContent = reason;
  };
  const inline = () => {
    if (!canEmbedPreview()) return fallback(tab ? T.tabFailed : T.popupBlocked);
    if (embedded || window.matchMedia?.("(pointer: coarse)").matches) trackPreview();
    mode.hidden = true;
    // The shell displays its own loading notice. Reserve the full viewport
    // before it starts scripts that size a canvas only once.
    message.textContent = "";
    sharedWarning.hidden = false;
    reloadPage.hidden = true;
    embedViewer(body, text, name, true, reload => {
      reloadPage.onclick = reload;
      reloadPage.hidden = false;
    }, fallback);
  };
  if (!tab) return inline();
  mode.hidden = !canEmbedPreview();
  mode.textContent = T.inlinePreview;
  mode.onclick = () => { tab.close(); inline(); };
  message.textContent = T.loading;
  tab.send(text, name, original, closePreview, () => { tab.close(); inline(); });
}

/**
 * A static copy of a shared page: no scripts, forms, frames, links or network
 * loads. Returns null when the page shows nothing without its scripts.
 */
function htmlFrame(text, name) {
  const frame = document.createElement("iframe");
  if (!("sandbox" in frame) || !("srcdoc" in frame)) throw new Error(T.previewError);
  frame.title = name;
  frame.referrerPolicy = "no-referrer";
  frame.setAttribute("sandbox", "");
  frame.setAttribute("allow", "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; display-capture 'none'; fullscreen 'none'; payment 'none'");
  // Parse in an inert template and strip navigation before display.
  const template = document.createElement("template");
  template.innerHTML = text;
  if (template.content.querySelector('script[type="module" i]') &&
      template.content.querySelector('#loader, #loading, .loader, .loading, [role="progressbar"]')) return null;
  const scripted = template.content.querySelector("script");
  template.content.querySelectorAll("meta,base,link,script,iframe,object,embed,template").forEach(el => el.remove());
  if (scripted) {
    // Inspect a detached copy so hiding placeholders never alters the original layout.
    const visible = template.content.cloneNode(true);
    visible.querySelectorAll('title,style,noscript,canvas,[hidden],[aria-hidden="true"],#loader,#loading,.loader,.loading,[role="progressbar"]').forEach(el => el.remove());
    visible.querySelectorAll("[style]").forEach(el => {
      if (el.style.display === "none" || el.style.visibility === "hidden") el.remove();
    });
    const label = visible.textContent.trim();
    if (!visible.querySelector("img[src],svg > *,picture,video[poster],table td,[style*='background' i]") &&
        (!label || /^(loading|please wait|加载中|正在加载|请稍候)[.。…\s]*$/i.test(label))) return null;
  }
  template.content.querySelectorAll("a,area").forEach(el => {
    el.removeAttribute("href");
    el.removeAttribute("xlink:href");
  });
  frame.srcdoc = `<!doctype html><meta http-equiv="Content-Security-Policy"
    content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
    <meta name="viewport" content="width=device-width,initial-scale=1"><style>img{max-width:100%}</style>` + template.innerHTML;
  return frame;
}

function scriptOnlyNotice() {
  const note = document.createElement("p");
  note.className = "preview-note";
  note.textContent = T.scriptsOff;
  return note;
}

function runCard(text, name, original) {
  const launch = document.createElement("section");
  launch.className = "launch";
  launch.innerHTML = `<svg aria-hidden="true" viewBox="0 0 32 32" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round">
    <rect x="2" y="4" width="28" height="24" rx="4"/><path d="M2 10h28M14 15l7 4-7 4z"/></svg>
    <h2>${T.webTitle}</h2><p>${T.needsScript}</p><button>${embedded && canEmbedPreview() ? T.inlinePreview : T.runInTab}</button>`;
  launch.querySelector("button").onclick = () => runInNewTab(text, name, original);
  return launch;
}

/** Shows the static copy, plus a way to run the page when the admin allows it. */
function showHtml(text, name, original) {
  message.textContent = "";
  const runs = Boolean(PREVIEW_CONFIG.interactive_html && PREVIEW_CONFIG.preview_origin);
  const frame = htmlFrame(text, name);
  if (!frame) {
    mode.hidden = true;
    return body.replaceChildren(runs ? runCard(text, name, original) : scriptOnlyNotice());
  }
  mode.hidden = !runs;
  mode.textContent = embedded && canEmbedPreview() ? T.inlinePreview : T.runInTab;
  mode.onclick = () => runInNewTab(text, name, original);
  body.replaceChildren(frame);
}

// Reading parts of a file ----------------------------------------------------

/** Byte ranges of a file already in this page. */
function blobSource(blob) {
  return { size: blob.size, read: async (start, end) => new Uint8Array(await blob.slice(start, end).arrayBuffer()) };
}

/**
 * Byte ranges of a preview grant. Storage that cannot serve ranges answers
 * with the whole file once; later reads use that copy.
 */
function rangeSource(url, size, signal) {
  let whole = null;
  return {
    size,
    async read(start, end) {
      if (whole) return whole.subarray(start, end);
      const response = await fetch(url, { headers: { Range: `bytes=${start}-${end - 1}` }, signal });
      if (response.status === 200 && size <= LAN_ARCHIVE_LIMIT) {
        whole = new Uint8Array(await response.arrayBuffer());
        if (whole.length !== size) throw new Error(T.previewError);
        return whole.subarray(start, end);
      }
      if (response.status !== 206) {
        response.body?.cancel();
        throw new Error(T.previewError);
      }
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.length !== end - start) throw new Error(T.previewError);
      return bytes;
    },
  };
}

/** What an entry inside an archive opens as here, or null. */
function innerKind(name, size) {
  const type = previewType({ kind: "file", name, size, cloud_ready: false });
  return type === "image" || type === "text" ? type : null;
}

// Moving between files ---------------------------------------------------------

/** Indexes of the items on this page that can be previewed. */
function previewableIndexes() {
  return (window._bundleItems || []).map((item, idx) => previewType(item) ? idx : -1).filter(idx => idx >= 0);
}

/** The previewable item before (-1) or after (+1) `idx`, or null. */
function neighbour(idx, step) {
  const list = previewableIndexes();
  const at = list.indexOf(idx);
  if (at < 0) return null;
  const next = list[at + step];
  return next === undefined ? null : next;
}

function showNavigation(idx) {
  const list = previewableIndexes();
  const prev = document.getElementById("preview-prev");
  const next = document.getElementById("preview-next");
  const position = document.getElementById("preview-position");
  const many = list.length > 1;
  document.getElementById("preview-pages").hidden = !many;
  if (!many) return;
  prev.disabled = neighbour(idx, -1) === null;
  next.disabled = neighbour(idx, 1) === null;
  position.textContent = T.position(list.indexOf(idx) + 1, list.length);
}

function step(direction) {
  if (!isOpen() || currentIndex === null) return;
  const button = document.getElementById(direction < 0 ? "preview-prev" : "preview-next");
  const target = neighbour(currentIndex, direction);
  if (target === null || button.disabled) return;
  openPreview(target);
}

function setupNavigation() {
  const prev = document.getElementById("preview-prev");
  const next = document.getElementById("preview-next");
  prev.title = T.previousFile;
  prev.setAttribute("aria-label", T.previousFile);
  next.title = T.nextFile;
  next.setAttribute("aria-label", T.nextFile);
  prev.onclick = () => step(-1);
  next.onclick = () => step(1);
  // Listen on the document: focus falls back to <body> when a viewer re-renders.
  document.addEventListener("keydown", event => {
    if (!isOpen()) return;
    const target = event.target;
    if (event.altKey || event.ctrlKey || event.metaKey || event.defaultPrevented) return;
    if (target && /^(INPUT|TEXTAREA|SELECT)$/.test(target.tagName || "")) return;
    if (event.key === "ArrowLeft") { event.preventDefault(); step(-1); }
    if (event.key === "ArrowRight") { event.preventDefault(); step(1); }
  });
  // Swipe only on pictures. Documents and pages scroll sideways themselves.
  let start = null;
  body.addEventListener("touchstart", event => {
    start = event.touches.length === 1 && event.target.tagName === "IMG" && !event.target.dataset.zoomed
      ? { x: event.touches[0].clientX, y: event.touches[0].clientY } : null;
  }, { passive: true });
  body.addEventListener("touchend", event => {
    if (!start || event.changedTouches.length !== 1) return;
    const dx = event.changedTouches[0].clientX - start.x;
    const dy = event.changedTouches[0].clientY - start.y;
    start = null;
    if (Math.abs(dx) > 60 && Math.abs(dx) > Math.abs(dy) * 1.5) step(dx > 0 ? -1 : 1);
  });
}
