// Text previews by extension: rendered Markdown, highlighted code, CSV/TSV
// tables and a JSON tree, each with a way back to the plain source. Shared
// text is never parsed as HTML in this page: Markdown output is sanitized and
// shown in a sandboxed frame, everything else is built from text nodes.
const assets = new URL("./", import.meta.url).href;

// Highlighting larger files would freeze the page.
const HIGHLIGHT_LIMIT = 512 * 1024;
const TREE_LIMIT = 1024 * 1024;
const ROW_BATCH = 500;
const CHILD_BATCH = 500;
const LANGUAGES = {
  js: "javascript", mjs: "javascript", cjs: "javascript", jsx: "javascript", ts: "typescript", tsx: "typescript",
  py: "python", rs: "rust", go: "go", java: "java", swift: "swift", dart: "dart", sql: "sql",
  sh: "bash", bash: "bash", zsh: "bash", css: "css", scss: "scss", less: "less", xml: "xml", vue: "xml",
  yaml: "yaml", yml: "yaml", toml: "ini", ini: "ini", conf: "ini", cfg: "ini", properties: "properties",
  c: "c", h: "c", cpp: "cpp", cc: "cpp", hpp: "cpp", cs: "csharp", kt: "kotlin", kts: "kotlin",
  rb: "ruby", php: "php", lua: "lua", pl: "perl", r: "r", scala: "scala", m: "objectivec", mm: "objectivec",
  gradle: "gradle", bat: "dos", cmd: "dos", ps1: "powershell", diff: "diff", patch: "diff",
  json: "json", jsonl: "json", mk: "makefile", dockerfile: "dockerfile",
};

// Token colours for both light and dark pages; shared by code and Markdown.
const THEME = `.hljs{color:inherit}
.hljs-comment,.hljs-quote{color:#6a737d;font-style:italic}
.hljs-keyword,.hljs-selector-tag,.hljs-literal,.hljs-type,.hljs-doctag{color:#cf222e}
.hljs-string,.hljs-regexp,.hljs-addition,.hljs-meta .hljs-string{color:#0a7f3f}
.hljs-number,.hljs-symbol,.hljs-bullet,.hljs-variable,.hljs-template-variable{color:#0550ae}
.hljs-title,.hljs-section,.hljs-function .hljs-title{color:#8250df}
.hljs-attr,.hljs-attribute,.hljs-name,.hljs-tag,.hljs-selector-class,.hljs-selector-id{color:#116329}
.hljs-built_in,.hljs-meta{color:#953800}.hljs-deletion{color:#b31d28}
.hljs-emphasis{font-style:italic}.hljs-strong{font-weight:600}
@media (prefers-color-scheme:dark){.hljs-comment,.hljs-quote{color:#8b949e}
.hljs-keyword,.hljs-selector-tag,.hljs-literal,.hljs-type,.hljs-doctag{color:#ff7b72}
.hljs-string,.hljs-regexp,.hljs-addition,.hljs-meta .hljs-string{color:#7ee787}
.hljs-number,.hljs-symbol,.hljs-bullet,.hljs-variable,.hljs-template-variable{color:#79c0ff}
.hljs-title,.hljs-section,.hljs-function .hljs-title{color:#d2a8ff}
.hljs-attr,.hljs-attribute,.hljs-name,.hljs-tag,.hljs-selector-class,.hljs-selector-id{color:#7ee787}
.hljs-built_in,.hljs-meta{color:#ffa657}.hljs-deletion{color:#ffa198}}`;

const MARKDOWN_STYLE = `:root{color-scheme:light dark}
body{max-width:860px;margin:auto;padding:clamp(16px,4vw,48px);font:16px/1.7 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif;overflow-wrap:anywhere;color:#1f2328;background:#fff}
h1,h2{padding-bottom:.3em;border-bottom:1px solid #d1d9e0}h1,h2,h3,h4{line-height:1.3;margin:1.4em 0 .6em}
a{color:#0969da}code,pre{font:13.5px/1.55 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
code{padding:.15em .35em;border-radius:5px;background:#eff1f3}pre{padding:14px 16px;border-radius:8px;background:#f6f8fa;overflow:auto}
pre code{padding:0;background:none}blockquote{margin:0;padding:0 1em;color:#59636e;border-left:.25em solid #d1d9e0}
table{border-collapse:collapse;display:block;overflow:auto}th,td{padding:6px 12px;border:1px solid #d1d9e0}
img{max-width:100%}hr{border:0;border-top:1px solid #d1d9e0}.blocked{color:#59636e;font-size:.9em}
@media (prefers-color-scheme:dark){body{color:#e6edf3;background:#0d1117}h1,h2,th,td,hr{border-color:#3d444d}
a{color:#4493f8}code{background:#2a313c}pre{background:#151b23}blockquote,.blocked{color:#9198a1;border-color:#3d444d}}`;

/** True when `ext` gets more than a plain text view. */
export function richText(ext) {
  return ext === "md" || ext === "markdown" || ext === "csv" || ext === "tsv" || ext in LANGUAGES;
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function plain(text) {
  return el("pre", "", text);
}

async function highlighted(text, language) {
  const pre = el("pre", "code-view");
  const code = el("code", "hljs");
  pre.append(code);
  if (text.length > HIGHLIGHT_LIMIT) {
    code.textContent = text;
    return pre;
  }
  const { default: hljs } = await import(assets + "highlight.mjs");
  // highlight.js escapes the source; the result only contains its own spans.
  code.innerHTML = hljs.highlight(text, { language, ignoreIllegals: true }).value;
  return pre;
}

/** The token colours, added to the page once. */
function ensureTheme() {
  if (document.getElementById("code-theme")) return;
  const style = document.createElement("style");
  style.id = "code-theme";
  style.textContent = THEME;
  document.head.append(style);
}

function sourceView(text, ext) {
  const language = LANGUAGES[ext];
  return language ? highlighted(text, language) : Promise.resolve(plain(text));
}

/** Markdown as sanitized HTML in a frame with no scripts and no network. */
async function markdownFrame(text, name, t) {
  const [{ MarkdownIt, DOMPurify }, { default: hljs }] = await Promise.all([
    import(assets + "markdown.mjs"), import(assets + "highlight.mjs")]);
  const md = new MarkdownIt({
    html: false, linkify: true,
    highlight: (source, lang) => lang && hljs.getLanguage(lang)
      ? hljs.highlight(source, { language: lang, ignoreIllegals: true }).value : "",
  });
  const clean = DOMPurify.sanitize(md.render(text), {
    FORBID_TAGS: ["style", "form", "input", "button", "textarea", "select"], FORBID_ATTR: ["style"],
  });
  const template = document.createElement("template");
  template.innerHTML = clean;
  // Pictures from the web would tell their hosts who is reading.
  let blocked = 0;
  for (const img of template.content.querySelectorAll("img")) {
    if ((img.getAttribute("src") || "").startsWith("data:image/")) continue;
    blocked++;
    img.replaceWith(el("span", "blocked", "[" + (img.getAttribute("alt") || t.image) + "]"));
  }
  for (const link of template.content.querySelectorAll("a[href]")) {
    const href = link.getAttribute("href");
    if (href.startsWith("#")) continue;
    link.title = href;
    link.removeAttribute("href");
  }
  const frame = el("iframe");
  frame.title = name;
  frame.setAttribute("sandbox", "");
  frame.referrerPolicy = "no-referrer";
  frame.srcdoc = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy"
    content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
    <meta name="viewport" content="width=device-width,initial-scale=1"><style>${MARKDOWN_STYLE}${THEME}</style>`
    + template.innerHTML;
  return { frame, blocked };
}

async function markdownView(text, name, t) {
  const { frame, blocked } = await markdownFrame(text, name, t);
  if (!blocked) return frame;
  const wrap = el("div", "text-stack");
  wrap.append(el("div", "office-note", t.blockedImages(blocked)), frame);
  return wrap;
}

function tableView(text, ext, t, Papa) {
  const rows = Papa.parse(text, { delimiter: ext === "tsv" ? "\t" : "", skipEmptyLines: "greedy" }).data;
  if (!rows.length) return plain(text);
  const width = rows.reduce((max, row) => Math.max(max, row.length), 0);
  const stage = el("div", "table-stage");
  const table = el("table", "data-table");
  const head = el("tr");
  head.append(el("th", "row-number", ""));
  for (let i = 0; i < width; i++) head.append(el("th", "", rows[0][i] ?? ""));
  const thead = el("thead");
  thead.append(head);
  const tbody = el("tbody");
  table.append(thead, tbody);
  stage.append(el("div", "table-count", t.rows(rows.length - 1)), table);
  let next = 1;
  const sentinel = el("div", "table-more");
  function more() {
    const end = Math.min(rows.length, next + ROW_BATCH);
    const fragment = document.createDocumentFragment();
    for (; next < end; next++) {
      const tr = el("tr");
      tr.append(el("td", "row-number", String(next)));
      for (let i = 0; i < width; i++) tr.append(el("td", "", rows[next][i] ?? ""));
      fragment.append(tr);
    }
    tbody.append(fragment);
    if (next >= rows.length) sentinel.remove();
  }
  more();
  if (next < rows.length) {
    stage.append(sentinel);
    new IntersectionObserver(entries => { if (entries.some(entry => entry.isIntersecting)) more(); },
      { root: stage, rootMargin: "400px" }).observe(sentinel);
  }
  return stage;
}

function jsonValue(value) {
  if (value === null) return el("span", "json-null", "null");
  if (typeof value === "string") return el("span", "json-string", JSON.stringify(value));
  return el("span", typeof value === "number" ? "json-number" : "json-boolean", String(value));
}

function jsonNode(key, value, depth, t) {
  const label = key === null ? null : el("span", "json-key", key + ": ");
  if (!value || typeof value !== "object") {
    const line = el("div", "json-line");
    if (label) line.append(label);
    line.append(jsonValue(value));
    return line;
  }
  const entries = Array.isArray(value) ? value.map((item, index) => [String(index), item]) : Object.entries(value);
  const details = el("details", "json-node");
  const summary = el("summary");
  if (label) summary.append(label);
  summary.append(el("span", "json-count", Array.isArray(value) ? `[${entries.length}]` : `{${entries.length}}`));
  details.append(summary);
  let shown = 0;
  const children = el("div", "json-children");
  details.append(children);
  function more() {
    const end = Math.min(entries.length, shown + CHILD_BATCH);
    for (; shown < end; shown++) children.append(jsonNode(entries[shown][0], entries[shown][1], depth + 1, t));
    children.querySelector(":scope > .json-more")?.remove();
    if (shown < entries.length) {
      const button = el("button", "json-more", t.showMore(entries.length - shown));
      button.type = "button";
      button.onclick = more;
      children.append(button);
    }
  }
  // Children are built when first opened, so large files stay quick.
  details.addEventListener("toggle", () => { if (details.open && !shown) more(); });
  details.open = depth < 2;
  if (details.open) more();
  return details;
}

function treeView(text, t) {
  if (text.length > TREE_LIMIT) return null;
  let value;
  try {
    value = JSON.parse(text);
  } catch {
    return null;
  }
  const tree = el("div", "json-tree");
  tree.append(jsonNode(null, value, 0, t));
  return tree;
}

function withViews(root, views) {
  if (views.length === 1) return views[0].render().then(view => root.replaceChildren(view));
  const bar = el("div", "viewer-bar text-bar");
  bar.setAttribute("role", "tablist");
  const holder = el("div", "text-holder");
  const buttons = views.map((view, index) => {
    const button = el("button", "", view.label);
    button.type = "button";
    button.setAttribute("role", "tab");
    button.onclick = () => select(index);
    return button;
  });
  bar.append(...buttons);
  root.replaceChildren(bar, holder);
  async function select(index) {
    buttons.forEach((button, i) => button.setAttribute("aria-selected", String(i === index)));
    holder.replaceChildren(await views[index].render());
  }
  return select(0);
}

/** Shows `text` from a file with extension `ext` in `root`. */
export async function showText(root, text, { name, ext, t }) {
  ensureTheme();
  root.className = "text-view";
  const source = { label: t.source, render: () => sourceView(text, ext) };
  let views = [source];
  if (ext === "md" || ext === "markdown") {
    views = [{ label: t.rendered, render: () => markdownView(text, name, t) }, source];
  } else if (ext === "csv" || ext === "tsv") {
    const { Papa } = await import(assets + "papaparse.mjs");
    views = [{ label: t.table, render: async () => tableView(text, ext, t, Papa) }, source];
  } else if (ext === "json") {
    const tree = treeView(text, t);
    if (tree) views = [{ label: t.tree, render: async () => tree }, source];
  }
  return withViews(root, views);
}
