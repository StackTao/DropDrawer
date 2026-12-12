// Run: node --test crates/p2p-core/tests/e2ee_vectors.test.mjs
// Decrypts the DDE1 vectors with WebCrypto, the API share pages will use,
// so the format stays decryptable in a browser (docs/E2EE.md).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const vectors = JSON.parse(readFileSync(new URL("./e2ee_vectors.json", import.meta.url), "utf8"));
const HEADER = 17;
const TAG = 16;
const fromHex = (hex) => Uint8Array.from(hex.match(/../g) ?? [], (b) => parseInt(b, 16));

async function decrypt(rawKey, sealed) {
  const header = sealed.subarray(0, HEADER);
  assert.equal(new TextDecoder().decode(header.subarray(0, 4)), "DDE1");
  assert.equal(header[4], 1);
  const chunk = new DataView(header.buffer, header.byteOffset).getUint32(6);
  const key = await crypto.subtle.importKey("raw", rawKey, "AES-GCM", false, ["decrypt"]);
  const parts = [];
  const step = chunk + TAG;
  const count = Math.max(1, Math.ceil((sealed.length - HEADER) / step));
  for (let i = 0; i < count; i++) {
    const iv = new Uint8Array(12);
    iv.set(header.subarray(10, 17));
    new DataView(iv.buffer).setUint32(7, i);
    iv[11] = i === count - 1 ? 1 : 0;
    const body = sealed.subarray(HEADER + i * step, HEADER + (i + 1) * step);
    parts.push(new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv, additionalData: header }, key, body)));
  }
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

for (const v of vectors.stream) {
  test(`WebCrypto decrypts the "${v.name}" vector`, async () => {
    const plain = await decrypt(fromHex(v.key), fromHex(v.ciphertext));
    assert.deepEqual(plain, fromHex(v.plaintext));
  });
}

test("WebCrypto rejects a damaged chunk", async () => {
  const v = vectors.stream.at(-1);
  const sealed = fromHex(v.ciphertext);
  sealed[HEADER + 5] ^= 1;
  await assert.rejects(decrypt(fromHex(v.key), sealed));
});
