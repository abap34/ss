#!/usr/bin/env node
// Every diagnostic code a report names in the compiler's source is a code of
// the catalog in src/core/diagnostic_catalog.zig. Sites that name a code
// through the catalog (`catalog.name(.BuildFailed)`) are checked by the
// compiler; this check covers codes written as string literals, which the
// compiler cannot check. Syntax errors carry the parser's error name and are
// not named by literals.
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const catalogFile = "src/core/diagnostic_catalog.zig";

function zigFiles(directory) {
  const files = [];
  for (const entry of readdirSync(path.join(root, directory), { withFileTypes: true })) {
    const relative = path.posix.join(directory, entry.name);
    if (entry.isDirectory()) files.push(...zigFiles(relative));
    else if (entry.name.endsWith(".zig")) files.push(relative);
  }
  return files;
}

const catalog = readFileSync(path.join(root, catalogFile), "utf8");
const codes = new Set([...catalog.matchAll(/^\s+\.([A-Z][A-Za-z0-9]*) = Entry\{/gm)].map((match) => match[1]));
assert(codes.size > 100, `read only ${codes.size} codes from ${catalogFile}`);
for (const code of [
  "BuildFailed", "UnknownImport", "ImportFailed", "ImportCycle", "ImportReadFailed",
  "ScheduleBuildFailed", "DiagnosticResolutionFailed", "LayoutFailed",
]) assert(codes.has(code), `${code} is not in the catalog`);

// A code given as text: a report's `.code = "..."` or a field default, and a
// diagnostic added with its severity followed by its code.
const literalCodes = [
  /\.code = "([^"]*)"/g,
  /\bcode: (?:\?)?\[\]const u8 = "([^"]*)"/g,
  /\.(?:@"error"|warning|information|hint),\s*"([^"]*)"/g,
];
const catalogNames = /catalog\.(?:name\(\.|Code\.)([A-Z][A-Za-z0-9]*)/g;

const violations = [];
let literals = 0;
let named = 0;
for (const file of zigFiles("src")) {
  if (file === catalogFile) continue;
  const text = readFileSync(path.join(root, file), "utf8");
  for (const pattern of literalCodes) {
    for (const match of text.matchAll(pattern)) {
      literals += 1;
      if (!codes.has(match[1])) violations.push(`${file}: "${match[1]}"`);
    }
  }
  for (const match of text.matchAll(catalogNames)) {
    named += 1;
    if (!codes.has(match[1])) violations.push(`${file}: catalog.${match[1]}`);
  }
}

assert.deepEqual(violations, [], `diagnostic codes outside the catalog:\n${violations.join("\n")}`);
assert(named > 10, `found only ${named} codes named through the catalog; the source patterns may be stale`);
console.log(`Diagnostic codes: ${named} catalog names and ${literals} literal codes checked against ${codes.size} catalog entries`);
