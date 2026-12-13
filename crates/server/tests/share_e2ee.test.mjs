// Run: node --test crates/server/tests/share_e2ee.test.mjs
// The share page's decryption (routes/preview/e2ee.mjs) against the
// published vectors and content sealed independently with node:crypto.
import assert from "node:assert/strict";
import { createCipheriv } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { contentKey, linkKeyFromHash, openBytes, opener, openItems, openText, readSealed, SealedError } from "../src/routes/preview/e2ee.mjs";

const vectors = JSON.parse(readFileSync(new URL("../../p2p-core/tests/e2ee_vectors.json", import.meta.url), "utf8"));
const fromHex = hex => Uint8Array.from(hex.match(/../g) ?? [], b => parseInt(b, 16));
const rawKey = bytes => crypto.subtle.importKey("raw", bytes, "AES-GCM", false, ["decrypt"]);

/** DDE1 written by node:crypto, independently of the module under test. */
function seal(key, plain, chunk = 4096, prefix = Buffer.alloc(7, 5)) {
  const header = Buffer.alloc(17);
  header.write("DDE1", 0, "ascii");
  header[4] = 1;
  header.writeUInt32BE(chunk, 6);
  prefix.copy(header, 10);
  const count = Math.max(1, Math.ceil(plain.length / chunk));
  const parts = [header];
  for (let i = 0; i < count; i++) {
    const iv = Buffer.alloc(12);
    prefix.copy(iv, 0);
    iv.writeUInt32BE(i, 7);
    iv[11] = i === count - 1 ? 1 : 0;
    const c = createCipheriv("aes-256-gcm", key, iv);
    c.setAAD(header);
    parts.push(c.update(plain.subarray(i * chunk, (i + 1) * chunk)), c.final(), c.getAuthTag());
  }
  return new Uint8Array(Buffer.concat(parts));
}

async function streamOpen(key, sealed, sizes) {
  const stream = opener(key, sealed.length);
  const out = [];
  let at = 0;
  for (let i = 0; at < sealed.length; i++) {
    const n = sizes[i % sizes.length];
    out.push(...await stream.push(sealed.subarray(at, at + n)));
    at += n;
  }
  out.push(...await stream.finish());
  return Buffer.concat(out);
}

for (const v of vectors.stream) {
  test(`decrypts the "${v.name}" vector whole and in pieces`, async () => {
    const key = await rawKey(fromHex(v.key));
    const sealed = fromHex(v.ciphertext);
    assert.deepEqual(await openBytes(key, sealed), fromHex(v.plaintext));
    assert.deepEqual(new Uint8Array(await streamOpen(key, sealed, [1, 7, 4113, 333])), fromHex(v.plaintext));
  });
}

test("damage, truncation and extra bytes are refused", async () => {
  const v = vectors.stream.at(-1);
  const key = await rawKey(fromHex(v.key));
  const sealed = fromHex(v.ciphertext);
  const flipped = sealed.slice();
  flipped[20] ^= 1;
  await assert.rejects(openBytes(key, flipped), SealedError);
  await assert.rejects(openBytes(key, sealed.subarray(0, sealed.length - 1)), SealedError);
  const stream = opener(key, sealed.length);
  await assert.rejects(stream.push(new Uint8Array([...sealed, 0])), SealedError);
  // A stream cut at a chunk boundary must not pass as complete.
  const twoChunks = seal(Buffer.alloc(32, 9), Buffer.alloc(8192, 1));
  const short = twoChunks.subarray(0, 17 + 4096 + 16);
  await assert.rejects(openBytes(await rawKey(new Uint8Array(32).fill(9)), short), SealedError);
});

test("the link key opens the share-wrapped content key, for that item only", async () => {
  const [v] = vectors.share;
  const linkKey = fromHex(v.share_key);
  const encryption = { key_id: v.share_key_id, wrapped_key: Buffer.from(fromHex(v.wrapped_key)).toString("base64") };
  const ck = await contentKey(linkKey, v.item_id, encryption);
  const plain = Buffer.from("hello, encrypted share ".repeat(400));
  const sealed = seal(Buffer.from(fromHex(v.content_key)), plain);
  assert.deepEqual(Buffer.from(await openBytes(ck, sealed)), plain);
  const text = seal(Buffer.from(fromHex(v.content_key)), Buffer.from("你好"));
  assert.equal(await openText(ck, Buffer.from(text).toString("base64")), "你好");

  await assert.rejects(contentKey(linkKey, "other-item", encryption), SealedError);
  await assert.rejects(contentKey(new Uint8Array(32), v.item_id, encryption), SealedError);
  await assert.rejects(contentKey(null, v.item_id, encryption), SealedError);
  await assert.rejects(contentKey(linkKey, v.item_id, { key_id: v.share_key_id }), SealedError);
});

test("the link key is read from the fragment", () => {
  const key = Buffer.alloc(32, 250);
  const b64url = key.toString("base64url");
  assert.deepEqual(linkKeyFromHash("#k=" + b64url), new Uint8Array(key));
  assert.deepEqual(linkKeyFromHash("k=" + key.toString("base64").replace(/=+$/, "")), new Uint8Array(key));
  assert.equal(linkKeyFromHash(""), null);
  assert.equal(linkKeyFromHash("#k=short"), null);
  assert.equal(linkKeyFromHash("#k=!!!"), null);
  assert.equal(linkKeyFromHash("#k=%E0%A4%A"), null);
});

test("items open with the link key; without it they stay sealed", async () => {
  const [v] = vectors.share;
  const ck = Buffer.from(fromHex(v.content_key));
  const encryption = { key_id: v.share_key_id, wrapped_key: Buffer.from(fromHex(v.wrapped_key)).toString("base64") };
  const plain = Buffer.from("x".repeat(10000));
  const sealedFile = seal(ck, plain);
  const items = [
    { id: v.item_id, kind: "text", text_content: Buffer.from(seal(ck, Buffer.from("秘密"))).toString("base64"), encryption },
    { id: "plain", kind: "text", text_content: "hi" },
    { id: "moved", kind: "file", encryption },
    { id: v.item_id, kind: "file", name: "encrypted",
      encryption: { ...encryption, sealed_name: Buffer.from(seal(ck, Buffer.from("报告.pdf"))).toString("base64") } },
  ];
  const [text, open, moved, named] = await openItems(items, fromHex(v.share_key));
  assert.equal(named.name, "报告.pdf");
  assert.equal(text.text_content, "秘密");
  assert.equal(open, items[1]);
  assert.equal(moved.sealed, "damaged", "a key bound to another item doesn't open");
  assert.equal(items[0].contentKey, undefined, "the input stays as it was");
  const locked = await openItems(items, null);
  assert.equal(locked[0].sealed, "nokey");
  assert.equal(locked[0].text_content, null);

  // Streamed and whole responses both decrypt; a cut response fails.
  const file = { encryption: { stored_size: sealedFile.length }, contentKey: text.contentKey };
  for (const response of [new Response(sealedFile), { arrayBuffer: async () => sealedFile.buffer }]) {
    const parts = [];
    const seen = [];
    await readSealed(response, file, p => parts.push(p), n => seen.push(n));
    assert.deepEqual(Buffer.concat(parts), plain);
  }
  await assert.rejects(readSealed(new Response(sealedFile.subarray(0, 5000)), file, () => {}), SealedError);
});
