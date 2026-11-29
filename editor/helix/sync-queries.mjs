#!/usr/bin/env node
// Writes the Helix copies of the shared tree-sitter queries in
// editor/tree-sitter-ss/queries/. Helix themes use their own scope names, so a
// few captures are renamed; everything else is copied verbatim. Run this after
// changing a shared query:
//
//   node editor/helix/sync-queries.mjs
//
// tests/editor/helix/spec.mjs fails while the committed copies are stale.
import { readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
export const sharedQueryDirectory = path.resolve(here, "../tree-sitter-ss/queries");
export const helixQueryDirectory = path.join(here, "queries/ss");

// Capture renames per shared query file.
export const sharedQueries = {
  "highlights.scm": new Map([
    ["number", "constant.numeric"],
    ["property", "variable.other.member"],
    ["module", "namespace"],
  ]),
  "locals.scm": new Map([
    ["local.definition.parameter", "local.definition.variable.parameter"],
    ["local.definition.var", "local.definition.variable"],
  ]),
  "folds.scm": new Map(),
};

export async function helixQuery(name) {
  const renames = sharedQueries[name];
  const source = await readFile(path.join(sharedQueryDirectory, name), "utf8");
  const body = source.replace(/@([A-Za-z_][\w.]*)/g, (match, capture) =>
    renames.has(capture) ? `@${renames.get(capture)}` : match);
  return `;; Generated from editor/tree-sitter-ss/queries/${name} by editor/helix/sync-queries.mjs.\n` +
    ";; Edit the shared query and rerun the script instead of editing this file.\n\n" + body;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  for (const name of Object.keys(sharedQueries)) {
    await writeFile(path.join(helixQueryDirectory, name), await helixQuery(name));
  }
}
