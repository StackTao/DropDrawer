// End-to-end encrypted shares, opened in the browser (docs/E2EE.md §2.1, §4.4).
// The link's `#k=` key unwraps each item's content key; content is `DDE1`:
// a 17-byte header, then AES-256-GCM chunks of `chunk + 16` bytes. Nonce =
// 7-byte prefix ‖ chunk index (u32, big-endian) ‖ last-chunk flag; the header
// is every chunk's additional data. Checked against crates/p2p-core/tests/e2ee_vectors.json.

const HEADER = 17;
const TAG = 16;
const MIN_CHUNK = 4 * 1024;
const MAX_CHUNK = 16 * 1024 * 1024;
const subtle = globalThis.crypto.subtle;
const encoder = new TextEncoder();

export class SealedError extends Error {}

function fromBase64(value) {
  const text = atob(value.replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(text, c => c.charCodeAt(0));
}

/** The 32-byte link key in a `#k=…` fragment (base64url), or null. */
export function linkKeyFromHash(hash) {
  // Not URLSearchParams: it would turn a standard-base64 `+` into a space.
  const match = /(?:^#?|&)k=([^&]*)/.exec(String(hash || ""));
  if (!match || !match[1]) return null;
  try {
    const key = fromBase64(decodeURIComponent(match[1]));
    return key.length === 32 ? key : null;
  } catch {
    return null;
  }
}

function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

/**
 * The content key of a shared item: its `encryption.wrapped_key` (nonce ‖
 * ciphertext ‖ tag) opened with the link key, bound to the share's key id
 * and the item id.
 */
export async function contentKey(linkKey, itemId, encryption) {
  if (!linkKey || !encryption || !encryption.wrapped_key || !encryption.key_id) throw new SealedError("no key");
  const wrapped = fromBase64(encryption.wrapped_key);
  if (wrapped.length !== 12 + 32 + TAG) throw new SealedError("bad key");
  const kek = await subtle.importKey("raw", linkKey, "AES-GCM", false, ["decrypt"]);
  const aad = concat([encoder.encode("dd-share-v1\0"), encoder.encode(encryption.key_id), encoder.encode("\0"), encoder.encode(itemId)]);
  let raw;
  try {
    raw = new Uint8Array(await subtle.decrypt({ name: "AES-GCM", iv: wrapped.subarray(0, 12), additionalData: aad }, kek, wrapped.subarray(12)));
  } catch {
    throw new SealedError("wrong key");
  }
  return subtle.importKey("raw", raw, "AES-GCM", false, ["decrypt"]);
}

/**
 * Decrypts `DDE1` content of exactly `storedSize` bytes as it arrives:
 * `push` takes the next bytes and returns plaintext chunks ready so far,
 * `finish` the rest. Any damage, truncation or extra byte throws.
 */
export function opener(key, storedSize) {
  let pending = new Uint8Array(0);
  let header = null;
  let step = 0;
  let count = 0;
  let index = 0;
  let received = 0;

  async function open(body) {
    const iv = new Uint8Array(12);
    iv.set(header.subarray(10, 17));
    new DataView(iv.buffer).setUint32(7, index);
    iv[11] = index === count - 1 ? 1 : 0;
    index += 1;
    try {
      return new Uint8Array(await subtle.decrypt({ name: "AES-GCM", iv, additionalData: header }, key, body));
    } catch {
      throw new SealedError("damaged");
    }
  }

  function readHeader() {
    header = pending.slice(0, HEADER);
    pending = pending.slice(HEADER);
    const magic = String.fromCharCode(...header.subarray(0, 4));
    const chunk = new DataView(header.buffer).getUint32(6);
    if (magic !== "DDE1" || header[4] !== 1 || chunk < MIN_CHUNK || chunk > MAX_CHUNK) throw new SealedError("format");
    step = chunk + TAG;
    count = Math.max(1, Math.ceil((storedSize - HEADER) / step));
  }

  return {
    async push(bytes) {
      received += bytes.length;
      if (received > storedSize) throw new SealedError("too long");
      pending = concat([pending, bytes]);
      if (!header && pending.length >= HEADER) readHeader();
      const out = [];
      // The last chunk waits for `finish`, which knows it is the last.
      while (header && index < count - 1 && pending.length >= step) {
        const body = pending.slice(0, step);
        pending = pending.slice(step);
        out.push(await open(body));
      }
      return out;
    },
    async finish() {
      if (received !== storedSize || !header || index !== count - 1 || pending.length < TAG || pending.length > step) {
        throw new SealedError("truncated");
      }
      const last = await open(pending);
      pending = new Uint8Array(0);
      return [last];
    },
  };
}

/** Whole `DDE1` bytes to plaintext. */
export async function openBytes(key, sealed) {
  const stream = opener(key, sealed.length);
  const parts = await stream.push(sealed);
  return concat([...parts, ...(await stream.finish())]);
}

/** An encrypted text item's `text_content` (base64 `DDE1`) to its text. */
export async function openText(key, sealedBase64) {
  return new TextDecoder().decode(await openBytes(key, fromBase64(sealedBase64)));
}

/**
 * The share's items, ready for the page: encrypted ones get `contentKey`
 * (a CryptoKey) and their text opened, or `sealed: "nokey" | "damaged"` when
 * that can't be done. Plain items come back as they are.
 */
export async function openItems(items, linkKey) {
  return Promise.all(items.map(async item => {
    if (!item.encryption) return item;
    if (!linkKey) return { ...item, text_content: null, sealed: "nokey" };
    try {
      const key = await contentKey(linkKey, item.id, item.encryption);
      const text = item.text_content ? await openText(key, item.text_content) : item.text_content;
      const name = item.encryption.sealed_name ? await openText(key, item.encryption.sealed_name) : item.name;
      return { ...item, contentKey: key, text_content: text, name };
    } catch (error) {
      if (!(error instanceof SealedError)) throw error;
      return { ...item, text_content: null, sealed: "damaged" };
    }
  }));
}

/**
 * Decrypts a download `response` of an encrypted item as it arrives, handing
 * plaintext to `write`. `progress` gets the share of ciphertext read, 0–100.
 */
export async function readSealed(response, item, write, progress = () => {}) {
  const stored = item.encryption.stored_size;
  const stream = opener(item.contentKey, stored);
  if (!response.body || !response.body.getReader) {
    for (const part of await stream.push(new Uint8Array(await response.arrayBuffer()))) await write(part);
  } else {
    const reader = response.body.getReader();
    let received = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      received += value.byteLength;
      try {
        for (const part of await stream.push(value)) await write(part);
      } catch (error) {
        reader.cancel().catch(() => {});
        throw error;
      }
      progress(stored ? Math.floor(received * 100 / stored) : 100);
    }
  }
  for (const part of await stream.finish()) await write(part);
}
