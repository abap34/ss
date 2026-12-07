#!/usr/bin/env node
// NOTICE names every component under third_party/, and every license file it
// names is installed beside ss. The argument is the license tree that
// `zig build install` puts under share/licenses/ss (build/licenses.zig).
import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const installed = process.argv[2];
assert(installed, "usage: spec.mjs <installed license tree>");

const notice = readFileSync(path.join(root, "NOTICE"), "utf8");
const read = (file) => readFileSync(path.join(root, file), "utf8");

// Each `License:` line names a license file; the copyright lines above it,
// up to a blank line or the previous `License:` line, are quoted from it,
// or from the file named in parentheses after them.
const entries = [];
let copyrights = [];
for (const line of notice.split("\n")) {
  if (line.trim() === "") copyrights = [];
  const copyright = line.match(/(Copyright .*?)(?: \(in (\S+)\))?$/);
  if (copyright) copyrights.push({ text: copyright[1], file: copyright[2] });
  const license = line.match(/^\s*License: (\S+)$/);
  if (license) {
    entries.push({ file: license[1], copyrights });
    copyrights = [];
  }
}
assert(entries.length > 10, `NOTICE names only ${entries.length} license files`);
for (const { file, copyrights } of entries) {
  assert(existsSync(path.join(root, file)), `NOTICE names a missing license file: ${file}`);
  assert(copyrights.length > 0, `NOTICE quotes no copyright line for ${file}`);
  for (const copyright of copyrights) {
    const source = copyright.file ?? file;
    assert(read(source).includes(copyright.text), `${source} does not contain: ${copyright.text}`);
  }
}

// Every vendored component has an entry. Perfetto's SDK is downloaded rather
// than tracked, so NOTICE names it without a license file.
const components = readdirSync(path.join(root, "third_party"), { withFileTypes: true })
  .filter((entry) => entry.isDirectory() && entry.name !== "tools")
  .map((entry) => entry.name);
for (const component of components) {
  if (component === "perfetto") {
    const manifest = JSON.parse(read("third_party/perfetto/manifest.json"));
    assert(notice.includes(`Perfetto SDK v${manifest.version}`), "NOTICE does not name the Perfetto SDK version");
    continue;
  }
  assert(entries.some(({ file }) => file.startsWith(`third_party/${component}/`)), `NOTICE has no license for third_party/${component}`);
}
const languages = JSON.parse(read("third_party/tree-sitter-languages/manifest.json"));
assert(notice.includes(`tree-sitter, commit ${languages.runtime.commit}`), "NOTICE does not name the pinned tree-sitter runtime");
assert(entries.some(({ file }) => file === "third_party/tree-sitter-languages/runtime/LICENSE"), "NOTICE has no license for the tree-sitter runtime");
for (const language of languages.languages) {
  const file = `third_party/tree-sitter-languages/${language.name}/LICENSE`;
  assert(entries.some((entry) => entry.file === file), `NOTICE has no license for the ${language.display_name} grammar`);
  assert(notice.includes(`${language.display_name} (${language.repo})`), `NOTICE does not name ${language.repo}`);
}

// The installed tree holds LICENSE, NOTICE and each named license file, at its
// path without third_party/, and nothing else.
const expected = ["LICENSE", "NOTICE", ...entries.map(({ file }) => file.replace(/^third_party\//, ""))].sort();
const list = (directory, prefix = "") => readdirSync(directory, { withFileTypes: true }).flatMap((entry) =>
  entry.isDirectory() ? list(path.join(directory, entry.name), `${prefix}${entry.name}/`) : [`${prefix}${entry.name}`]);
assert.deepEqual(list(installed).sort(), expected, "the installed license tree differs from the files NOTICE names");
for (const file of expected) {
  const source = file === "LICENSE" || file === "NOTICE" ? file : `third_party/${file}`;
  assert.equal(readFileSync(path.join(installed, file), "utf8"), read(source), `installed ${file} differs from ${source}`);
}

console.log(`NOTICE: ${entries.length} license files named and installed`);
