// Font specimens. The font is loaded from the file's bytes into this page
// only while the viewer is open.
const SIZES = [14, 20, 28, 40, 64];
const GLYPHS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n0123456789 !?@#$%&*()[]{}.,;:";

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

/** Shows the font in `blob` with an editable sample text. */
export async function showFont(root, blob, { t, signal }) {
  const family = "dropdrawer-preview-" + Array.from(crypto.getRandomValues(new Uint8Array(6)), b => b.toString(16)).join("");
  const face = new FontFace(family, await blob.arrayBuffer());
  await face.load();
  if (signal.aborted) return;
  document.fonts.add(face);
  signal.addEventListener("abort", () => document.fonts.delete(face), { once: true });
  const input = el("input", "font-sample-input");
  input.type = "text";
  input.value = t.fontSample;
  input.setAttribute("aria-label", t.sampleText);
  const bar = el("div", "viewer-bar font-bar");
  bar.append(input);
  const sheet = el("div", "font-sheet");
  sheet.style.fontFamily = `"${family}"`;
  const lines = SIZES.map(size => {
    const line = el("div", "font-line");
    const label = el("span", "font-size", size + "px");
    const sample = el("div", "font-text", input.value);
    sample.style.fontSize = size + "px";
    line.append(label, sample);
    return sample;
  });
  sheet.append(...lines.map(sample => sample.parentNode), el("pre", "font-glyphs", GLYPHS));
  input.addEventListener("input", () => lines.forEach(sample => { sample.textContent = input.value || t.fontSample; }));
  root.className = "font-view";
  root.replaceChildren(bar, sheet);
}
