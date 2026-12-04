// Pictures with zoom and pan. Formats a browser cannot show itself (TIFF, and
// HEIC outside Safari) are decoded here into PNG first. SVG is shown as an
// image from a data: URL, so its scripts never run and nothing it references
// is loaded, even if the visitor opens it in a new tab.
const assets = new URL("./", import.meta.url).href;
const MAX_PIXELS = 64e6;
const NATIVE = {
  jpg: "image/jpeg", jpeg: "image/jpeg", png: "image/png", gif: "image/gif", webp: "image/webp",
  avif: "image/avif", bmp: "image/bmp", ico: "image/x-icon",
};
// Tried natively first (Safari shows both), then decoded here.
const CONVERTED = { tif: ["image/tiff", tiffToPng], tiff: ["image/tiff", tiffToPng], heic: ["image/heic", heicToPng], heif: ["image/heif", heicToPng] };
const DECODE_TIMEOUT = 30000;
const MAX_SCALE = 8;

export function imageSupported(ext) {
  return ext === "svg" || ext in NATIVE || ext in CONVERTED;
}

function loadImage(src, name) {
  const img = new Image();
  img.alt = name;
  img.decoding = "async";
  return new Promise((resolve, reject) => {
    img.onload = () => resolve(img);
    img.onerror = () => reject(new Error("Unsupported picture"));
    img.src = src;
  });
}

function dataUrl(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

function pngFromPixels(width, height, pixels) {
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  canvas.getContext("2d").putImageData(new ImageData(new Uint8ClampedArray(pixels), width, height), 0, 0);
  return new Promise((resolve, reject) =>
    canvas.toBlob(png => png ? resolve(png) : reject(new Error("Unsupported picture")), "image/png"));
}

/** The first page of a TIFF file. */
async function tiffToPng(blob) {
  const { default: UTIF } = await import(assets + "utif.mjs");
  const buffer = await blob.arrayBuffer();
  const page = UTIF.decode(buffer).find(ifd => ifd.t256 && ifd.t257);
  const width = page ? page.t256[0] : 0;
  const height = page ? page.t257[0] : 0;
  if (!width || !height || width * height > MAX_PIXELS) throw new Error("Unsupported picture");
  UTIF.decodeImage(buffer, page);
  return pngFromPixels(page.width, page.height, UTIF.toRGBA8(page).buffer);
}

/** The primary picture of a HEIC/HEIF file, decoded by libheif in a worker. */
async function heicToPng(blob, signal) {
  const bytes = await blob.arrayBuffer();
  const worker = new Worker(assets + "heic_worker.js");
  try {
    const result = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("Unsupported picture")), DECODE_TIMEOUT);
      signal.addEventListener("abort", () => { clearTimeout(timer); reject(new Error("Aborted")); }, { once: true });
      worker.onerror = () => { clearTimeout(timer); reject(new Error("Unsupported picture")); };
      worker.onmessage = event => { clearTimeout(timer); resolve(event.data); };
      worker.postMessage(bytes, [bytes]);
    });
    if (!result) throw new Error("Unsupported picture");
    return pngFromPixels(result.width, result.height, result.pixels);
  } finally {
    worker.terminate();
  }
}

/**
 * Some engines report a size for HEIC or TIFF they cannot actually paint.
 * A fully transparent picture of these formats is rare enough to retry.
 */
async function painted(img) {
  await img.decode().catch(() => {});
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 16;
  const context = canvas.getContext("2d");
  context.drawImage(img, 0, 0, 16, 16);
  const pixels = context.getImageData(0, 0, 16, 16).data;
  for (let alpha = 3; alpha < pixels.length; alpha += 4) if (pixels[alpha]) return true;
  return false;
}

/** An <img> for `blob`, converting it when the browser cannot show it. */
async function pictureFor(blob, ext, name, signal, track) {
  if (ext === "svg") return loadImage(await dataUrl(blob.slice(0, undefined, "image/svg+xml")), name);
  if (ext in NATIVE) return loadImage(track(blob.slice(0, undefined, NATIVE[ext])), name);
  const [type, convert] = CONVERTED[ext];
  try {
    const img = await loadImage(track(blob.slice(0, undefined, type)), name);
    if (await painted(img)) return img;
    throw new Error("Unsupported picture");
  } catch {
    if (signal.aborted) throw new Error("Aborted");
    return loadImage(track(await convert(blob, signal)), name);
  }
}

function toolButton(label, aria, action) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = label;
  button.title = aria;
  button.setAttribute("aria-label", aria);
  button.onclick = action;
  return button;
}

async function addZoom(stage, img, bar, t, signal) {
  const { default: Panzoom } = await import(assets + "panzoom.mjs");
  const zoom = Panzoom(img, { maxScale: MAX_SCALE, minScale: 1, step: 0.35, panOnlyWhenZoomed: true, cursor: "grab" });
  const level = document.createElement("span");
  level.className = "image-level";
  const show = () => {
    const scale = zoom.getScale();
    level.textContent = Math.round(scale * 100) + "%";
    // Swiping to the next file only applies when the picture is not zoomed.
    if (scale > 1.01) img.dataset.zoomed = "true";
    else delete img.dataset.zoomed;
  };
  img.addEventListener("panzoomchange", show);
  stage.addEventListener("wheel", zoom.zoomWithWheel, { passive: false });
  img.addEventListener("dblclick", event => zoom.getScale() > 1.01 ? zoom.reset() : zoom.zoomToPoint(2.5, event));
  const keys = event => {
    if (event.altKey || event.ctrlKey || event.metaKey || /^(INPUT|TEXTAREA|SELECT)$/.test(event.target.tagName || "")) return;
    if (event.key === "+" || event.key === "=") zoom.zoomIn();
    else if (event.key === "-") zoom.zoomOut();
    else if (event.key === "0") zoom.reset();
  };
  document.addEventListener("keydown", keys);
  signal.addEventListener("abort", () => {
    document.removeEventListener("keydown", keys);
    stage.removeEventListener("wheel", zoom.zoomWithWheel);
    zoom.destroy();
  }, { once: true });
  bar.append(toolButton("−", t.zoomOut, () => zoom.zoomOut()), level,
    toolButton("+", t.zoomIn, () => zoom.zoomIn()), toolButton(t.fitImage, t.fitImage, () => zoom.reset()));
  show();
}

/** Shows `blob` (a picture with extension `ext`) in `root`. Throws when it cannot be shown. */
export async function showImage(root, blob, { name, ext, t, signal }) {
  const urls = [];
  const track = part => { const url = URL.createObjectURL(part); urls.push(url); return url; };
  signal.addEventListener("abort", () => urls.forEach(url => URL.revokeObjectURL(url)), { once: true });
  const img = await pictureFor(blob, ext, name, signal, track);
  if (signal.aborted) return;
  const stage = document.createElement("div");
  stage.className = "image-stage";
  stage.append(img);
  const bar = document.createElement("div");
  bar.className = "viewer-bar image-bar";
  root.className = "image-view";
  root.replaceChildren(stage, bar);
  try {
    await addZoom(stage, img, bar, t, signal);
  } catch {
    bar.remove();
  }
}
