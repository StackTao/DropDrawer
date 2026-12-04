// Decodes the primary picture of a HEIC/HEIF file into RGBA pixels for
// browsers that cannot show HEIC themselves. libheif is loaded from the
// versioned assets next to this worker, so nothing leaves this server.
"use strict";

// Larger pictures would exhaust memory on phones.
const MAX_PIXELS = 64e6;
let library = null;

function load() {
  if (!library) {
    library = new Promise((resolve, reject) => {
      importScripts("libheif.js");
      const config = { onRuntimeInitialized: () => resolve(config), onAbort: reject };
      self.libheif(config);
    });
  }
  return library;
}

function decodePixels(image, width, height) {
  const pixels = new Uint8ClampedArray(width * height * 4);
  return new Promise(resolve => image.display({ data: pixels, width, height }, result => resolve(result ? pixels : null)));
}

self.onmessage = async ({ data }) => {
  try {
    const heif = await load();
    const decoder = new heif.HeifDecoder();
    const images = decoder.decode(new Uint8Array(data));
    const image = images.find(candidate => candidate.is_primary()) || images[0];
    const width = image ? image.get_width() : 0;
    const height = image ? image.get_height() : 0;
    if (!width || !height || width * height > MAX_PIXELS) throw new Error("Unsupported picture");
    const pixels = await decodePixels(image, width, height);
    if (!pixels) throw new Error("Unsupported picture");
    self.postMessage({ width, height, pixels: pixels.buffer }, [pixels.buffer]);
  } catch {
    self.postMessage(null);
  }
};
