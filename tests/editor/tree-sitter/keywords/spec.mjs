#!/usr/bin/env node
// Editor grammars must agree with the compiler's keyword and built-in type
// tables. The check reads source files only, so it needs no generated parser.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../..");
const read = (relative) => readFile(path.join(root, relative), "utf8");

const keywordTable = await read("src/syntax/keywords.zig");
const keywords = [...keywordTable.matchAll(/\.\{ \.spelling = "([^"]+)", \.kind = \.(reserved|contextual) \}/g)]
  .map(([, spelling, kind]) => ({ spelling, kind }));
assert(keywords.length > 0, "no keywords were read from src/syntax/keywords.zig");
const spellings = keywords.map(({ spelling }) => spelling).sort();

const typeTable = await read("src/language/builtin_types.zig");
const annotationBlock = typeTable.match(/pub const annotations = \[_\]BuiltinType\{([\s\S]*?)\n\};/);
assert(annotationBlock, "no built-in annotation table in src/language/builtin_types.zig");
const builtinTypes = [...annotationBlock[1].matchAll(/\.name = "([^"]+)"/g)].map(([, name]) => name).sort();
assert(builtinTypes.length > 0, "no built-in types were read");

const highlights = await read("editor/tree-sitter-ss/queries/highlights.scm");
const keywordBlock = highlights.match(/\[([^\]]*)\]\s*@keyword\b/);
assert(keywordBlock, "highlights.scm has no keyword list");
const highlighted = [...keywordBlock[1].matchAll(/"([^"]+)"/g)].map(([, word]) => word).sort();
assert.deepEqual(highlighted, spellings, "tree-sitter keyword highlights differ from src/syntax/keywords.zig");

const grammar = await read("editor/tree-sitter-ss/grammar.js");
for (const spelling of spellings) {
  assert(grammar.includes(`"${spelling}"`), `tree-sitter grammar has no token for keyword '${spelling}'`);
}

const textMate = JSON.parse(await read("editor/vscode/syntaxes/ss.tmLanguage.json"));
const [keywordPattern, typePattern] = textMate.repository.keywords.patterns;
const alternatives = (pattern) => pattern
  .split("|")
  .map((part) => part.replace(/\\b|\(\?:|\)/g, ""))
  .filter((word) => word.length > 0)
  .sort();
assert.deepEqual(alternatives(keywordPattern.match), spellings, "VS Code keyword pattern differs from src/syntax/keywords.zig");
assert.deepEqual(alternatives(typePattern.match), builtinTypes, "VS Code built-in type pattern differs from src/language/builtin_types.zig");

// Literals are constants, not keywords, in every editor grammar. `none` is a
// literal only where an expression starts: enum cases and fields may be
// named none, as in `FillKind.none`.
const literals = [...keywordTable.matchAll(/\.\{ \.spelling = "([^"]+)", \.kind = \.literal \}/g)].map(([, spelling]) => spelling).sort();
assert.deepEqual(literals, ["false", "none", "true"], "unexpected literals in src/syntax/keywords.zig");
for (const literal of literals) assert(grammar.includes(`"${literal}"`), `tree-sitter grammar has no token for literal '${literal}'`);
assert.match(highlights, /^\(boolean\) @constant\.builtin$/m, "tree-sitter highlights booleans as constants");
assert.match(highlights, /^\(none\) @constant\.builtin$/m, "tree-sitter highlights none as a constant");
const constants = Object.fromEntries(textMate.repository.keywords.patterns.filter(({ name }) => name?.startsWith("constant.language.")).map(({ name, match }) => [name, match]));
assert.deepEqual(alternatives(constants["constant.language.boolean.ss"]), literals.filter((literal) => literal !== "none"), "VS Code boolean pattern differs from the Bool literals");
const none = new RegExp(constants["constant.language.none.ss"], "g");
const noneSample = "let x: Number? = none\nf(none, x == none)\nFillKind.none ?? nones\ntype Flags { none: Number }\nwith { none = 1 }\n";
assert.deepEqual(noneSample.match(none), ["none", "none", "none"], "VS Code highlights the none literal but not a case or field named none");

console.log("Editor keyword and built-in type tables match the compiler tables");
