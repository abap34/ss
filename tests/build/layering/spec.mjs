#!/usr/bin/env node
// The lower layers import only what they may know. utils is the bottom
// layer; core and layout (one build module) know the model and utils, core
// also the syntax tree, and layout measures text only through render/text.
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");

const layers = [
  {
    directory: "src/utils",
    modules: ["std", "builtin", "syntax_keywords", "profiling_options"],
    relative: ["src/utils/"],
  },
  {
    directory: "src/layout",
    modules: ["std", "builtin", "model", "utils", "language_type"],
    relative: ["src/layout/", "src/core/", "src/render/text/"],
  },
  {
    directory: "src/core",
    modules: [
      "std", "builtin", "model", "ast", "utils", "language_type", "build_options",
      "md4c_abi", "tree_sitter_abi", "fontawesome_assets", "text_native",
    ],
    relative: ["src/core/", "src/layout/", "src/render/text/"],
  },
];

function zigFiles(directory) {
  const files = [];
  for (const entry of readdirSync(path.join(root, directory), { withFileTypes: true })) {
    const relative = path.posix.join(directory, entry.name);
    if (entry.isDirectory()) files.push(...zigFiles(relative));
    else if (entry.name.endsWith(".zig")) files.push(relative);
  }
  return files;
}

const violations = [];
let scanned = 0;
for (const layer of layers) {
  for (const file of zigFiles(layer.directory)) {
    scanned += 1;
    const text = readFileSync(path.join(root, file), "utf8");
    for (const match of text.matchAll(/@import\("([^"]+)"\)/g)) {
      const name = match[1];
      if (!name.endsWith(".zig")) {
        if (!layer.modules.includes(name)) violations.push(`${file}: module ${name}`);
        continue;
      }
      const target = path.posix.normalize(path.posix.join(path.posix.dirname(file), name));
      if (!layer.relative.some((prefix) => target.startsWith(prefix))) violations.push(`${file}: ${target}`);
    }
  }
}

assert.ok(scanned > 0, "no source files were scanned");
assert.deepEqual(violations, [], `imports cross a layer boundary:\n${violations.join("\n")}`);
console.log(`Layering: ${scanned} files in src/utils, src/layout and src/core import only lower layers`);
