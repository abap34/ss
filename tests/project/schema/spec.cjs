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

assert.deepStrictEqual(schema.anyOf, [{ required: ["project"] }, { required: ["package"] }]);
assert.strictEqual(properties.package.properties.entry.default, "lib.ss");
assert.deepStrictEqual(properties.package.required, ["name"]);
const namePattern = new RegExp(properties.package.properties.name.pattern);
assert(namePattern.test("seminar_2"));
assert(!namePattern.test("seminar-tools"));
assert(!namePattern.test("2seminar"));
const dependency = properties.dependencies.patternProperties["^[A-Za-z_][A-Za-z0-9_]*$"];
assert.deepStrictEqual(dependency.required, ["git"]);
assert.strictEqual(dependency.additionalProperties, false);
assert.strictEqual(dependency.not.anyOf.length, 3);
