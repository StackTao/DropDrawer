// Run npm ci --ignore-scripts && node build.mjs here. The server embeds the
// generated assets so self-hosted deployments do not need Node or a CDN.
import { build } from "esbuild";
import { readFileSync, writeFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const out = "../../crates/server/src/routes/vendor/documents";
const pdf = "node_modules/pdfjs-dist";
const write = (name, data) => writeFileSync(join(out, name), data);
const result = await build({
  entryPoints: ["office.js"], bundle: true, minify: true, platform: "browser",
  target: ["safari15", "firefox100", "chrome100"], legalComments: "inline",
  write: false, metafile: true,
});
write("office.js", result.outputFiles[0].contents);
for (const name of ["pdf.min.mjs", "pdf.worker.min.mjs"])
  write(name, readFileSync(join(pdf, "legacy/build", name)));

const licenses = [pdf + "/LICENSE", pdf + "/cmaps/LICENSE"];
for (const dir of ["cmaps", "standard_fonts"]) {
  const files = {};
  for (const name of readdirSync(join(pdf, dir)).sort()) {
    const path = join(pdf, dir, name);
    if (name.startsWith("LICENSE")) {
      if (!licenses.includes(path)) licenses.push(path);
    } else files[name] = readFileSync(path).toString("base64");
  }
  write(dir + ".json", JSON.stringify(files));
}
for (const input of Object.keys(result.metafile.inputs)) {
  if (!input.startsWith("node_modules/")) continue;
  const pkg = input.match(/^node_modules\/(?:@[^/]+\/)?[^/]+/)[0];
  // The npm tarball omits the MIT notice from github.com/nodable/val-parsers.
  if (pkg === "node_modules/@nodable/entities") {
    if (!licenses.includes("nodable-LICENSE.txt")) licenses.push("nodable-LICENSE.txt");
    continue;
  }
  const license = readdirSync(pkg).find(n => /^licen[cs]e(\.\w+)?$/i.test(n));
  if (!license) throw new Error("Missing license for " + pkg);
  const path = join(pkg, license);
  if (!licenses.includes(path)) licenses.push(path);
}
if (!licenses.some(path => path.startsWith("node_modules/reamkit/"))) throw new Error("Missing Office notices");
write("LICENSES.txt", licenses.map(p => p + "\n" + readFileSync(p, "utf8").trimEnd().replace(/[ \t]+$/gm, "")).join("\n\n") + "\n");
