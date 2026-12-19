const assert = require("assert");
const fs = require("fs");
const path = require("path");

const root = path.resolve(__dirname, "..", "..", "..");
const schemaPath = path.join(root, "src", "project", "ss-toml.schema.json");
const schema = JSON.parse(fs.readFileSync(schemaPath, "utf8"));

const properties = schema.properties;
const cli = properties.cli.properties;
const cache = properties.cache.properties;
const editor = properties.editor.properties;
const wysiwyg = editor.wysiwyg.properties;

// $id names the schema, so the draft must be 06 or later.
assert.strictEqual(schema.$schema, "http://json-schema.org/draft-07/schema#");
assert.strictEqual(typeof schema.$id, "string");
assert.strictEqual(schema.id, undefined);
assert.deepStrictEqual(properties.project.required, ["entry"]);
assert.strictEqual(properties.project.properties.entry.type, "string");
assert.deepStrictEqual(cli.diagnostic_level.enum, ["warning", "error", "off"]);
assert.strictEqual(cli.jobs.type, "integer");
assert.strictEqual(cli.jobs.minimum, 1);
assert.strictEqual(cache.automatic_pruning.type, "boolean");
assert.strictEqual(cache.automatic_pruning.default, true);
assert.strictEqual(cache.max_size_mib.type, "integer");
assert.strictEqual(cache.max_size_mib.minimum, 1);
assert.strictEqual(cache.max_size_mib.default, 512);
assert.strictEqual(cache.prune_interval_seconds.type, "integer");
assert.strictEqual(cache.prune_interval_seconds.minimum, 0);
assert.strictEqual(cache.prune_interval_seconds.default, 300);

assert.strictEqual(editor.lsp.properties.enabled.default, true);
assert.strictEqual(wysiwyg.enabled.default, true);
assert.strictEqual(editor.page_guide.properties.enabled.default, true);
assert.strictEqual(wysiwyg.refresh.properties.automatic.type, "boolean");
assert.strictEqual(wysiwyg.refresh.properties.automatic.default, true);
assert.strictEqual(wysiwyg.problems.properties.enabled.type, "boolean");
assert.strictEqual(wysiwyg.problems.properties.enabled.default, false);

assert.deepStrictEqual(schema.anyOf, [{ required: ["project"] }, { required: ["package"] }]);
assert.strictEqual(properties.package.properties.entry.default, "lib.ss");
assert.deepStrictEqual(properties.package.required, ["name"]);

// Package and dependency names are identifiers of the language, so the names
// the schema reserves are the reserved keywords and literals of
// src/syntax/keywords.zig.
const identifierRef = { $ref: "#/definitions/identifier" };
assert.deepStrictEqual(properties.package.properties.name.allOf, [identifierRef]);
assert.deepStrictEqual(properties.dependencies.propertyNames, identifierRef);
const identifier = schema.definitions.identifier;
const keywords = fs.readFileSync(path.join(root, "src", "syntax", "keywords.zig"), "utf8");
const reserved = [...keywords.matchAll(/\.spelling = "([^"]+)", \.kind = \.(?:reserved|literal)/g)]
  .map((match) => match[1])
  .filter((spelling) => /^[A-Za-z_][A-Za-z0-9_]*$/.test(spelling));
assert(reserved.length > 10, `read only ${reserved.length} reserved keywords`);
assert.deepStrictEqual([...identifier.not.enum].sort(), [...reserved].sort());
const identifierPattern = new RegExp(identifier.pattern);
const validIdentifier = (name) => identifierPattern.test(name) && !identifier.not.enum.includes(name);
for (const name of ["seminar_2", "_parts", "showcase", "notes"]) assert(validIdentifier(name), name);
for (const name of ["seminar-tools", "2seminar", "", "with", "show", "and", "stages", "true", "false", "none"]) assert(!validIdentifier(name), name);

const dependency = properties.dependencies.patternProperties["^[A-Za-z_][A-Za-z0-9_]*$"];
assert.deepStrictEqual(dependency.required, ["git"]);
assert.strictEqual(dependency.additionalProperties, false);
assert.strictEqual(dependency.not.anyOf.length, 3);
assert.match(dependency.properties.git.description, /local repository path/);

// package.entry is a relative path to a .ss file without . or .. segments,
// as tests/project/packages/spec_tests.zig checks for the manifest parser.
const entryPattern = new RegExp(properties.package.properties.entry.pattern);
for (const entry of ["lib.ss", "src/lib.ss", "a/b/c.ss", "a\\lib.ss", ".hidden/lib.ss", "v1.2/lib.ss"]) {
  assert(entryPattern.test(entry), `package.entry rejects ${entry}`);
}
for (const entry of ["../lib.ss", "./lib.ss", "a/../lib.ss", "a/./lib.ss", "a//lib.ss", "/lib.ss", "C:\\lib.ss", "lib", "lib.ss/", "a\\..\\lib.ss", "tab\tname.ss"]) {
  assert(!entryPattern.test(entry), `package.entry accepts ${entry}`);
}
