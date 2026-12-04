// Browsing ZIP archives without downloading them whole. Only the end of the
// file and its central directory are read (ranged reads of the cloud copy),
// and a single small entry is fetched and inflated when it is opened.
const assets = new URL("./", import.meta.url).href;

const EOCD = 0x06054b50;
const ZIP64_LOCATOR = 0x07064b50;
const ZIP64_EOCD = 0x06064b50;
const CENTRAL = 0x02014b50;
const LOCAL = 0x04034b50;
const EOCD_SEARCH = 22 + 0xffff;
const MAX_DIRECTORY = 64 * 1024 * 1024;
const MAX_ENTRIES = 200000;
// Entries opened inside the archive are read into memory.
export const MAX_INNER = 20 * 1024 * 1024;

const view = bytes => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

function invalid() {
  return new Error("Not a readable ZIP archive");
}

/** Names without the UTF-8 flag are usually GBK on Chinese systems. */
function decodeName(bytes, utf8) {
  if (!utf8) {
    try {
      return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    } catch {
      return new TextDecoder("gb18030").decode(bytes);
    }
  }
  return new TextDecoder().decode(bytes);
}

function dosDate(date, time) {
  if (!date) return null;
  const value = new Date(1980 + (date >> 9), ((date >> 5) & 15) - 1, date & 31,
    time >> 11, (time >> 5) & 63, (time & 31) * 2);
  return Number.isNaN(value.getTime()) ? null : value;
}

function u64(data, offset) {
  const value = data.getBigUint64(offset, true);
  if (value > BigInt(Number.MAX_SAFE_INTEGER)) throw invalid();
  return Number(value);
}

/** Where the central directory is, from the end-of-central-directory records. */
async function locateDirectory(source) {
  // Most archives have no comment, so a short tail usually holds the record.
  let tail, data, at = -1;
  for (const length of [1024, EOCD_SEARCH]) {
    tail = await source.read(Math.max(0, source.size - length), source.size);
    data = view(tail);
    for (let i = tail.length - 22; i >= 0; i--) {
      if (data.getUint32(i, true) === EOCD) { at = i; break; }
    }
    if (at >= 0 || tail.length === source.size) break;
  }
  if (at < 0) throw invalid();
  let entries = data.getUint16(at + 10, true);
  let size = data.getUint32(at + 12, true);
  let offset = data.getUint32(at + 16, true);
  if (entries === 0xffff || size === 0xffffffff || offset === 0xffffffff) {
    const locator = at - 20;
    if (locator < 0 || data.getUint32(locator, true) !== ZIP64_LOCATOR) throw invalid();
    const recordAt = u64(data, locator + 8);
    const record = view(await source.read(recordAt, recordAt + 56));
    if (record.getUint32(0, true) !== ZIP64_EOCD) throw invalid();
    entries = u64(record, 32);
    size = u64(record, 40);
    offset = u64(record, 48);
  }
  if (entries > MAX_ENTRIES || size > MAX_DIRECTORY || offset + size > source.size) throw invalid();
  return { entries, size, offset };
}

/** Sizes and offsets that do not fit 32 bits are in the ZIP64 extra field. */
function applyZip64(entry, data, start, length) {
  for (let at = start; at + 4 <= start + length;) {
    const id = data.getUint16(at, true);
    const size = data.getUint16(at + 2, true);
    if (id === 1) {
      let field = at + 4;
      for (const key of ["size", "compressedSize", "offset"]) {
        if (entry[key] !== 0xffffffff) continue;
        if (field + 8 > at + 4 + size) throw invalid();
        entry[key] = u64(data, field);
        field += 8;
      }
      return;
    }
    at += 4 + size;
  }
}

/** Every entry in the archive's central directory. */
export async function readDirectory(source) {
  const { entries, size, offset } = await locateDirectory(source);
  const bytes = await source.read(offset, offset + size);
  const data = view(bytes);
  const list = [];
  let at = 0;
  for (let i = 0; i < entries; i++) {
    if (at + 46 > bytes.length || data.getUint32(at, true) !== CENTRAL) throw invalid();
    const flags = data.getUint16(at + 8, true);
    const nameLength = data.getUint16(at + 28, true);
    const extraLength = data.getUint16(at + 30, true);
    const commentLength = data.getUint16(at + 32, true);
    if (at + 46 + nameLength + extraLength > bytes.length) throw invalid();
    const name = decodeName(bytes.subarray(at + 46, at + 46 + nameLength), (flags & 0x800) !== 0);
    const entry = {
      name,
      method: data.getUint16(at + 10, true),
      modified: dosDate(data.getUint16(at + 14, true), data.getUint16(at + 12, true)),
      compressedSize: data.getUint32(at + 20, true),
      size: data.getUint32(at + 24, true),
      offset: data.getUint32(at + 42, true),
      encrypted: (flags & 1) !== 0,
      directory: name.endsWith("/"),
    };
    applyZip64(entry, data, at + 46 + nameLength, extraLength);
    list.push(entry);
    at += 46 + nameLength + extraLength + commentLength;
  }
  return list;
}

/** The uncompressed bytes of one stored or deflated entry. */
export async function readEntry(source, entry) {
  if (entry.encrypted || entry.directory || (entry.method !== 0 && entry.method !== 8)) throw invalid();
  if (entry.size > MAX_INNER || entry.compressedSize > MAX_INNER) throw invalid();
  const header = view(await source.read(entry.offset, entry.offset + 30));
  if (header.getUint32(0, true) !== LOCAL) throw invalid();
  const start = entry.offset + 30 + header.getUint16(26, true) + header.getUint16(28, true);
  if (start + entry.compressedSize > source.size) throw invalid();
  const data = await source.read(start, start + entry.compressedSize);
  if (entry.method === 0) {
    if (data.length !== entry.size) throw invalid();
    return data;
  }
  const { inflateSync } = await import(assets + "fflate.mjs");
  const out = inflateSync(data, { out: new Uint8Array(entry.size) });
  if (out.length !== entry.size) throw invalid();
  return out;
}

/** Nested folders from the flat entry list. Folders only implied by paths are added. */
export function folderTree(entries) {
  const root = { name: "", folders: new Map(), files: [] };
  for (const entry of entries) {
    const parts = entry.name.split("/").filter(part => part && part !== "." && part !== "..");
    if (!parts.length) continue;
    const leaf = entry.directory ? null : parts.pop();
    let folder = root;
    for (const part of parts) {
      if (!folder.folders.has(part)) folder.folders.set(part, { name: part, folders: new Map(), files: [] });
      folder = folder.folders.get(part);
    }
    if (leaf) folder.files.push({ ...entry, label: leaf });
  }
  return root;
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function formatSize(bytes) {
  if (bytes < 1024) return bytes + " B";
  const units = ["KB", "MB", "GB", "TB"];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
  return value.toFixed(value < 10 ? 1 : 0) + " " + units[unit];
}

function countFiles(folder) {
  let files = folder.files.length;
  let bytes = folder.files.reduce((sum, file) => sum + file.size, 0);
  for (const child of folder.folders.values()) {
    const [n, size] = countFiles(child);
    files += n;
    bytes += size;
  }
  return [files, bytes];
}

/**
 * Lists `source` (a ZIP of `size` bytes with `read(start, end)`) in `root`.
 * `kindOf(name, size)` says whether an entry can be opened here ("image" or
 * "text"); `decodeText(blob)` reads text the way the share page does.
 */
export async function showArchive(root, source, { t, signal, kindOf, decodeText, date }) {
  const entries = await readDirectory(source);
  if (signal.aborted) return;
  const tree = folderTree(entries);
  const [fileCount, totalBytes] = countFiles(tree);
  const bar = el("div", "viewer-bar archive-bar");
  const holder = el("div", "archive-holder");
  root.className = "archive-view";
  root.replaceChildren(bar, holder);
  const path = [];
  // The entry being viewed; closed again when going back to the list.
  let opened = null;
  signal.addEventListener("abort", () => opened?.abort(), { once: true });

  function crumbs() {
    const nodes = [tree, ...path];
    bar.replaceChildren(...nodes.map((folder, index) => {
      const button = el("button", "", index ? folder.name : t.archiveRoot);
      button.type = "button";
      button.disabled = index === nodes.length - 1;
      button.onclick = () => { path.length = index; list(); };
      return button;
    }), el("span", "archive-summary", t.archiveSummary(fileCount, formatSize(totalBytes))));
  }

  function row(label, detail, action, className) {
    const button = el("button", "archive-row " + className);
    button.type = "button";
    button.append(el("span", "archive-name", label), el("span", "archive-detail", detail));
    if (action) button.onclick = action;
    else button.disabled = true;
    return button;
  }

  function list() {
    opened?.abort();
    opened = null;
    crumbs();
    const folder = path.length ? path[path.length - 1] : tree;
    const rows = [];
    const sorter = (a, b) => a.localeCompare(b, undefined, { numeric: true });
    for (const name of [...folder.folders.keys()].sort(sorter)) {
      const child = folder.folders.get(name);
      rows.push(row(name + "/", t.archiveItems(child.folders.size + child.files.length),
        () => { path.push(child); list(); }, "folder"));
    }
    for (const file of [...folder.files].sort((a, b) => sorter(a.label, b.label))) {
      const kind = kindOf(file.label, file.size);
      const openable = kind && !file.encrypted && (file.method === 0 || file.method === 8) && file.size <= MAX_INNER;
      const detail = [formatSize(file.size), file.modified ? date(file.modified) : "", file.encrypted ? t.encrypted : ""]
        .filter(Boolean).join(" · ");
      rows.push(row(file.label, detail, openable ? () => open(file, kind) : null, "file"));
    }
    const listNode = el("div", "archive-list");
    listNode.append(...(rows.length ? rows : [el("p", "archive-empty", t.emptyFolder)]));
    holder.replaceChildren(listNode);
  }

  async function open(file, kind) {
    opened = new AbortController();
    const innerSignal = opened.signal;
    const back = el("button", "", "‹ " + t.backToList);
    back.type = "button";
    back.onclick = list;
    bar.replaceChildren(back, el("span", "archive-summary", file.label));
    const inner = el("div", "archive-inner");
    const content = el("div");
    inner.append(content);
    content.append(el("p", "archive-empty", t.loading));
    holder.replaceChildren(inner);
    try {
      const blob = new Blob([await readEntry(source, file)]);
      if (innerSignal.aborted) return;
      const ext = file.label.includes(".") ? file.label.slice(file.label.lastIndexOf(".") + 1).toLowerCase() : "";
      if (kind === "image") {
        const { showImage } = await import(assets + "images.mjs");
        await showImage(content, blob, { name: file.label, ext, t, signal: innerSignal });
      } else {
        const text = await decodeText(blob);
        const { showText } = await import(assets + "text.mjs");
        await showText(content, text, { name: file.label, ext, t });
      }
    } catch {
      if (!innerSignal.aborted) content.replaceChildren(el("p", "archive-empty", t.previewError));
    }
  }

  list();
}
