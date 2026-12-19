#!/usr/bin/env node
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../..");
const require = createRequire(import.meta.url);
const ts = require(path.join(root, "editor", "vscode", "node_modules", "typescript"));
const source = await readFile(
  path.join(root, "editor", "vscode", "src", "editor", "history.ts"),
  "utf8",
);
const compiled = ts.transpileModule(source, {
  compilerOptions: {
    module: ts.ModuleKind.ES2020,
    target: ts.ScriptTarget.ES2022,
  },
}).outputText;
const { EditHistory, textChange } = await import(
  `data:text/javascript;base64,${Buffer.from(compiled).toString("base64")}`
);

function apply(text, change) {
  return text.slice(0, change.start) + change.text + text.slice(change.end);
}

// The smallest replacement keeps the unchanged prefix and suffix.
assert.equal(textChange("same", "same"), null);
assert.deepEqual(textChange("left == 10\n", "left == 24\n"), { start: 8, end: 10, text: "24" });
assert.deepEqual(textChange("abc", "abXc"), { start: 2, end: 2, text: "X" });
assert.deepEqual(textChange("abXc", "abc"), { start: 2, end: 3, text: "" });
for (const [from, to] of [["", "page"], ["page", ""], ["aaaa", "aa"], ["x😀y", "x😃y"]]) {
  assert.equal(apply(from, textChange(from, to)), to, `${from} -> ${to}`);
}
// A change between two emoji that share a high surrogate never splits one.
const emoji = textChange("😀", "😃");
assert.equal(emoji.start, 0, "the change starts at the high surrogate");

const uri = "file:///deck.ss";
const texts = new Map([[uri, "v0"]]);
const read = (key) => texts.get(key);
const history = new EditHistory(100, 800);

function edit(next, key, time) {
  const before = texts.get(uri);
  texts.set(uri, next);
  history.record([{ uri, before, after: next }], key, time);
}

function step(result) {
  assert.equal(result.status, "ready");
  for (const { uri: target, change } of result.changes) {
    texts.set(target, apply(texts.get(target), change));
  }
}

// Undo and redo walk the recorded edits in order.
edit("v1", "translate:1", 0);
edit("v2", "translate:2", 10);
assert.deepEqual(history.nextUris("undo"), [uri]);
step(history.undo(read));
assert.equal(texts.get(uri), "v1");
step(history.undo(read));
assert.equal(texts.get(uri), "v0");
assert.deepEqual(history.undo(read), { status: "empty" });
step(history.redo(read));
assert.equal(texts.get(uri), "v1");

// A new edit drops what was undone.
edit("v3", "translate:1", 2_000);
assert.equal(history.canRedo, false);

// A burst of the same edit forms one entry; another key or a pause does not.
edit("v4", "relative:7", 3_000);
edit("v5", "relative:7", 3_300);
edit("v6", "relative:7", 3_900);
step(history.undo(read));
assert.equal(texts.get(uri), "v3", "the nudges undo together");
edit("v7", "relative:7", 5_000);
edit("v8", "relative:7", 7_000);
step(history.undo(read));
assert.equal(texts.get(uri), "v7", "a pause starts a new entry");
edit("v9", "relative:7", 8_000);
edit("v10", "relative:8", 8_100);
step(history.undo(read));
assert.equal(texts.get(uri), "v9", "another placement starts a new entry");

// An edit made elsewhere ends the history instead of being overwritten.
texts.set(uri, "typed");
assert.deepEqual(history.undo(read), { status: "diverged" });
assert.equal(texts.get(uri), "typed");
assert.equal(history.canUndo, false);
assert.equal(history.canRedo, false);

// An edit that changed nothing leaves no entry.
history.record([{ uri, before: "same", after: "same" }], "noop", 9_000);
assert.equal(history.canUndo, false);

// The history keeps at most its limit of entries.
const bounded = new EditHistory(2, 0);
let text = "0";
for (let index = 1; index <= 3; index += 1) {
  bounded.record([{ uri, before: text, after: String(index) }], `k${index}`, index * 1_000);
  text = String(index);
}
const boundedTexts = new Map([[uri, text]]);
const readBounded = (key) => boundedTexts.get(key);
for (const expected of ["2", "1"]) {
  const result = bounded.undo(readBounded);
  assert.equal(result.status, "ready");
  const [{ change }] = result.changes;
  boundedTexts.set(uri, apply(boundedTexts.get(uri), change));
  assert.equal(boundedTexts.get(uri), expected);
}
assert.deepEqual(bounded.undo(readBounded), { status: "empty" });

console.log("editor history: ok");
