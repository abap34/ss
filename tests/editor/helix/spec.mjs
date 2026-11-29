import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readdir, readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { helixQuery, helixQueryDirectory, sharedQueries } from "../../../editor/helix/sync-queries.mjs";

const exec = promisify(execFile);
const grammar = fileURLToPath(new URL("../../../editor/tree-sitter-ss/", import.meta.url));
const cli = path.join(grammar, "node_modules/.bin/tree-sitter");
const sample = path.join(grammar, "test/highlight.ss");

// Top-level Helix theme scopes. Captures outside these are never highlighted.
const helixScopes = new Set([
  "attribute", "comment", "constant", "constructor", "diff", "function", "keyword", "label",
  "markup", "namespace", "operator", "punctuation", "special", "string", "tag", "type", "variable",
]);

function captures(query) {
  return [...new Set([...query.matchAll(/@([A-Za-z_][\w.]*)/g)].map((match) => match[1]))];
}

for (const name of Object.keys(sharedQueries)) {
  const committed = await readFile(path.join(helixQueryDirectory, name), "utf8");
  assert.equal(committed, await helixQuery(name),
    `editor/helix/queries/ss/${name} is stale; run node editor/helix/sync-queries.mjs`);
}

const highlights = await readFile(path.join(helixQueryDirectory, "highlights.scm"), "utf8");
for (const capture of captures(highlights)) {
  assert(helixScopes.has(capture.split(".")[0]), `Helix has no theme scope for @${capture}`);
}
const locals = await readFile(path.join(helixQueryDirectory, "locals.scm"), "utf8");
for (const capture of captures(locals)) {
  const highlight = capture.match(/^local\.definition\.(.+)$/)?.[1];
  if (highlight) assert(helixScopes.has(highlight.split(".")[0]), `Helix has no theme scope for @${capture}`);
  else assert(["local.definition", "local.reference", "local.scope"].includes(capture), `unknown locals capture @${capture}`);
}

const files = (await readdir(helixQueryDirectory)).filter((file) => file.endsWith(".scm")).sort();
assert.deepEqual(files, ["folds.scm", "highlights.scm", "indents.scm", "locals.scm", "rainbows.scm", "tags.scm", "textobjects.scm"]);
for (const file of files) {
  await exec(cli, ["query", path.join(helixQueryDirectory, file), sample, "--quiet"], {
    cwd: grammar, timeout: 30000, killSignal: "SIGKILL", maxBuffer: 1024 * 1024,
  });
}

const readme = await readFile(new URL("../../../editor/helix/README.md", import.meta.url), "utf8");
for (const file of files) {
  assert(readme.includes(`\`${file}\``), `editor/helix/README.md does not describe ${file}`);
}
console.log(`Helix queries: ${Object.keys(sharedQueries).length} generated copies current and ${files.length} queries valid`);
