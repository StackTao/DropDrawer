// External preview services chosen by the admin. Each service downloads the
// file itself from its preview grant URL (one file, until the grant expires);
// no file bytes pass through this page.

// Services run their own scripts on their own origin. They may open links and
// downloads, but never get this page's origin.
const FRAME_SANDBOX = "allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox allow-downloads";

/** Base64 of the UTF-8 bytes, as kkFileView and URL templates expect. */
export function base64(text) {
  let binary = "";
  for (const byte of new TextEncoder().encode(text)) binary += String.fromCharCode(byte);
  return btoa(binary);
}

/** kkFileView guesses the type from `fullfilename` when the URL has no extension. */
export function kkFileViewUrl(base, fileUrl, name) {
  const source = fileUrl + "&fullfilename=" + encodeURIComponent(name);
  return base + "/onlinePreview?url=" + encodeURIComponent(base64(source));
}

/** Fills a URL template. Every value is encoded, so none can change the host. */
export function templateUrl(template, { fileUrl, name, size }) {
  const dot = name.lastIndexOf(".");
  const values = {
    url: encodeURIComponent(fileUrl),
    url_base64: encodeURIComponent(base64(fileUrl)),
    name: encodeURIComponent(name),
    ext: encodeURIComponent(dot < 0 ? "" : name.slice(dot + 1).toLowerCase()),
    size: String(size),
  };
  return template.replace(/\{(url_base64|url|name|ext|size)\}/g, (_, key) => values[key]);
}

function note(text) {
  const el = document.createElement("div");
  el.className = "office-note";
  el.textContent = text;
  return el;
}

function frame(t, name) {
  const el = document.createElement("iframe");
  el.title = t.document;
  el.setAttribute("sandbox", FRAME_SANDBOX);
  el.referrerPolicy = "no-referrer";
  if (name) el.name = name;
  return el;
}

function randomName(prefix) {
  const bytes = crypto.getRandomValues(new Uint8Array(8));
  return prefix + Array.from(bytes, b => b.toString(16).padStart(2, "0")).join("");
}

async function post(url, body, signal) {
  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal,
  });
  if (!response.ok) throw new Error((await response.text()) || response.statusText);
  return response.json();
}

const scripts = new Map();
function loadScript(src) {
  if (!scripts.has(src)) {
    scripts.set(src, new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = src;
      script.onload = resolve;
      script.onerror = () => { script.remove(); scripts.delete(src); reject(new Error("Preview service unavailable")); };
      document.head.append(script);
    }));
  }
  return scripts.get(src);
}

function showFrame(root, provider, src, ctx) {
  const view = frame(ctx.t);
  view.onload = ctx.ready;
  view.src = src;
  root.replaceChildren(note(ctx.t.previewBy(provider.name)), view);
}

function showNewTab(root, provider, src, t) {
  const link = document.createElement("a");
  link.className = "open-tab";
  link.href = src;
  link.target = "_blank";
  link.rel = "noopener noreferrer";
  link.textContent = t.openInNewTab;
  const launch = document.createElement("div");
  launch.className = "launch";
  const text = document.createElement("p");
  text.textContent = t.previewBy(provider.name);
  launch.append(text, link);
  root.replaceChildren(launch);
}

async function onlyOffice(root, provider, ctx) {
  const config = await post(ctx.shareApi + "/preview-session/onlyoffice", {
    ...ctx.request, mobile: matchMedia("(max-width: 700px)").matches,
  }, ctx.signal);
  await loadScript(provider.url + "/web-apps/apps/api/documents/api.js");
  if (ctx.signal.aborted) return;
  if (!window.DocsAPI || typeof window.DocsAPI.DocEditor !== "function") throw new Error("Preview service unavailable");
  const holder = document.createElement("div");
  holder.className = "external-holder";
  holder.id = randomName("onlyoffice-");
  const host = document.createElement("div");
  host.className = "external-host";
  host.append(holder);
  root.replaceChildren(note(ctx.t.previewBy(provider.name)), host);
  const editor = new window.DocsAPI.DocEditor(holder.id, {
    ...config,
    events: { onAppReady: ctx.ready, onError: () => ctx.fail() },
  });
  ctx.signal.addEventListener("abort", () => { try { editor.destroyEditor(); } catch { /* already gone */ } }, { once: true });
}

// A WOPI client is opened by posting the access token to its action URL.
async function wopi(root, provider, ctx) {
  const session = await post(ctx.shareApi + "/preview-session/wopi", ctx.request, ctx.signal);
  if (ctx.signal.aborted) return;
  const view = frame(ctx.t, randomName("wopi-"));
  view.onload = ctx.ready;
  const form = document.createElement("form");
  form.method = "post";
  form.action = session.action_url;
  form.target = view.name;
  form.hidden = true;
  for (const [name, value] of [["access_token", session.access_token], ["access_token_ttl", String(session.access_token_ttl)]]) {
    const input = document.createElement("input");
    input.type = "hidden";
    input.name = name;
    input.value = value;
    form.append(input);
  }
  root.replaceChildren(note(ctx.t.previewBy(provider.name)), view, form);
  form.submit();
  form.remove();
}

/**
 * Opens `item` with `provider`. `grant` is the item's preview grant and
 * `grantPath` its same-origin read URL.
 */
export async function openExternal(root, provider, { item, grant, grantPath, origin, shareApi, signal, t, ready, fail }) {
  const fileUrl = origin + grantPath + "&download=1";
  const ctx = { t, signal, shareApi, ready, fail, request: { item_id: item.id, grant, provider_id: provider.id } };
  if (provider.kind === "onlyoffice") return onlyOffice(root, provider, ctx);
  if (provider.kind === "wopi") return wopi(root, provider, ctx);
  const src = provider.kind === "kkfileview"
    ? kkFileViewUrl(provider.url, fileUrl, item.name)
    : templateUrl(provider.url, { fileUrl, name: item.name, size: item.size });
  if (provider.open_mode === "new_tab") {
    showNewTab(root, provider, src, t);
    ready();
  } else {
    showFrame(root, provider, src, ctx);
  }
}
