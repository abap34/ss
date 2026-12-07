#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const geometrySource = await readFile(
  path.join(root, "editor", "vscode", "media", "editor", "geometry.js"),
  "utf8",
);
const geometry = await import(
  `data:text/javascript;base64,${Buffer.from(geometrySource).toString("base64")}`
);

testHorizontalConstraintGeometry();
testVerticalConstraintGeometry();
await testCompletionDefaults();
await testManualBuildCommand();
await testPresentationCommand();
await testRestartCommand();
await testSettingsOwnership();
await testLineCommentSyntax();
await testCompositionOperatorSyntax();
await testCompoundOperatorSyntax();
await testPairedFunctionKeywordSyntax();
await testValueUpdateKeywordSyntax();
await testTypeDeclarationSyntax();
await testBuiltinTypeSyntax();
await testBlockStringSyntax();
await testNamedArgumentSyntax();
await testFoldingMarkers();

// Every block that `end` closes starts a fold: pages, documents, functions
// with a body, if and show. A function with an expression body has no end.
async function testFoldingMarkers() {
  const config = JSON.parse(await readFile(path.join(root, "editor/vscode/language-configuration.json"), "utf8"));
  const start = new RegExp(config.folding.markers.start);
  const end = new RegExp(config.folding.markers.end);
  for (const line of [
    "page title", "document", "  if ready", "  show stage", "fn label(text_value: String) -> Text",
    'fn/! label(content: String, color: Color = c"#000") -> Text', "fn make(callback: Page -> Text) -> Text",
  ]) assert(start.test(line), `folding does not start at: ${line}`);
  for (const line of [
    "fn double(x: Number) -> Number = x * 2", "fn pick(a: Number = 0) -> Number = a", "  else", "  ifx.size = 1", "  end",
  ]) assert(!start.test(line), `folding starts at: ${line}`);
  assert(end.test("  end") && !end.test("  ending = 1"), "folding ends at end only");
}

// Project behaviour lives in ss.toml and per-user preferences in VS Code
// settings: no setting exists in both places, and each VS Code setting says so.
async function testSettingsOwnership() {
  const manifest = JSON.parse(await readFile(path.join(root, "editor/vscode/package.json"), "utf8"));
  const schema = JSON.parse(await readFile(path.join(root, "src/project/ss-toml.schema.json"), "utf8"));
  const normalize = (key) => key.replaceAll("_", "").toLowerCase();
  const projectKeys = new Set();
  const collect = (prefix, properties) => {
    for (const [name, value] of Object.entries(properties)) {
      const key = `${prefix}.${normalize(name)}`;
      if (value.properties) collect(key, value.properties);
      else projectKeys.add(key);
    }
  };
  collect("ss", schema.properties.editor.properties);
  const settings = manifest.contributes.configuration.properties;
  assert(Object.keys(settings).length > 0, "the extension contributes no settings");
  for (const [key, setting] of Object.entries(settings)) {
    assert(!projectKeys.has(normalize(key)), `${key} duplicates an [editor] setting of ss.toml`);
    const description = setting.markdownDescription ?? "";
    for (const section of ["[editor.lsp]", "[editor.wysiwyg]", "[editor.page_guide]"]) {
      assert(description.includes(section), `${key} does not state that ${section} belongs to ss.toml`);
    }
    assert(/per-(user|machine) preference/.test(description), `${key} does not say whose preference it is`);
  }
}

async function testRestartCommand() {
  const manifest = JSON.parse(await readFile(path.join(root, "editor/vscode/package.json"), "utf8"));
  assert(manifest.contributes.commands.some((command) => command.command === "ss.restartLanguageServer"),
    "restart command was not contributed");
  assert(manifest.activationEvents.includes("onCommand:ss.restartLanguageServer"),
    "restart command cannot activate the extension");
}

async function testValueUpdateKeywordSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const keyword = new RegExp(grammar.repository.keywords.patterns[0].match, "g");
  assert(JSON.stringify("style with { size = 24 }".match(keyword)) === '["with"]', "value updates must highlight with");
  assert("with_spacing".match(keyword) === null, "with must not split longer identifiers");
}

async function testTypeDeclarationSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  for (const [source, keyword, name] of [
    ["type Card { title: String }", "type", "Card"],
    ["type Box<T> { value: T }", "type", "Box"],
    ["enum Align { left center right }", "enum", "Align"],
  ]) {
    const match = grammar.repository.declarations.patterns
      .map((pattern) => new RegExp(pattern.match).exec(source)).find(Boolean);
    assert(match?.[1] === keyword && match?.[2] === name, `type declaration was not highlighted: ${source}`);
  }
}

async function testBuiltinTypeSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const keyword = new RegExp(grammar.repository.keywords.patterns[0].match, "g");
  assert(JSON.stringify("if true\nelse\nend".match(keyword)) === '["if","else","end"]', "conditional statements must retain their keywords");
  const builtinType = new RegExp(grammar.repository.keywords.patterns[1].match, "g");
  assert(JSON.stringify("Ref<Placed<Text>>".match(builtinType)) === '["Ref","Placed"]', "placement types must highlight");
}

async function testPairedFunctionKeywordSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const keyword = new RegExp(grammar.repository.keywords.patterns[0].match, "g");
  for (const [source, expected] of [
    ["fn/! make()", ["fn/!"]],
    ["fn/!make()", ["fn/!"]],
    ["  fn/! make()", ["fn/!"]],
    ["fn title!()", ["fn"]],
    ["fn_name/!other", []],
  ]) {
    assert(JSON.stringify(source.match(keyword) ?? []) === JSON.stringify(expected), `function keyword tokens differ: ${source}`);
  }
}

async function testNamedArgumentSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const order = grammar.patterns.map((pattern) => pattern.include);
  assert(order.indexOf("#named-arguments") < order.indexOf("#operators"), "named arguments must be matched before '=' as an operator");
  const named = new RegExp(grammar.repository["named-arguments"].patterns[0].match, "g");
  const names = (source) => [...source.matchAll(named)].map((match) => match[1]);
  assert(JSON.stringify(names("rectangle!(width = 160, height=100, style = none)")) === '["width","height","style"]', "named arguments must highlight their names");
  assert(JSON.stringify(names("check(a == b, count <= 2)")) === "[]", "comparisons are not named arguments");
  assert(JSON.stringify(names("let width = 1")) === "[]", "bindings are not named arguments");
}

async function testBlockStringSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const block = grammar.repository["block-string"].patterns[0];
  const begin = new RegExp(block.begin);
  const end = new RegExp(block.end);
  for (const header of ["text <<", "text << ;; header", "text <<\r"]) {
    assert(begin.test(header), `block header not recognized: ${header}`);
  }
  assert(!begin.test("text << content"), "block header accepted inline content");
  assert(!begin.test("text << # header"), "block header accepted a hash comment");
  for (const suffix of ["", " || text(\"B\")", ") |=| other", "//other", "/=/ other", " # comment", " ;; comment", "\r"]) {
    const matched = end.exec(` \t>>${suffix}`);
    assert(matched?.[0] === " \t>>", `block delimiter consumed its suffix: ${suffix}`);
  }
  assert(!end.test("text >> remains content"), "inline chevrons closed the block");
  assert(!end.test(" > remains content"), "a single chevron closed the block");
}

async function testCompositionOperatorSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const operator = new RegExp(grammar.repository.operators.patterns[0].match, "g");
  for (const [source, expected] of [
    ["a || (b // c)", ["||", "//"]],
    ["a || b || c", ["||", "||"]],
    ["a // b // c", ["//", "//"]],
    ["a|=|b|=|c", ["|=|", "|=|"]],
    ["a/=/b/=/c", ["/=/", "/=/"]],
    ["a |=| (b // c)", ["|=|", "//"]],
    ["a / 2", ["/"]],
    ["a|b&c-d", ["|", "&", "-"]],
    ["a?.field ?? fallback", ["?.", "??"]],
    ["(a: Placed<Text>) |-> a", [":", "<", ">", "|->"]],
  ]) {
    assert(JSON.stringify(source.match(operator)) === JSON.stringify(expected), `operator tokens differ: ${source}`);
  }

  const includes = grammar.patterns.map((pattern) => pattern.include);
  for (const literal of ["#block-string", "#double-string"]) {
    assert(includes.indexOf(literal) < includes.indexOf("#operators"), `${literal} must protect composition characters`);
  }

  const queryPath = "editor/tree-sitter-ss/queries/highlights.scm";
  const query = await readFile(path.join(root, queryPath), "utf8");
  assert(query.includes('"||"') && query.includes('"//"'), `composition highlighting is missing: ${queryPath}`);
  assert(query.includes('"|=|"') && query.includes('"/=/"'), `equal composition highlighting is missing: ${queryPath}`);
  assert(query.includes('"|"') && query.includes('"&"'), `selection highlighting is missing: ${queryPath}`);
}

async function testCompoundOperatorSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const manifest = JSON.parse(await readFile(path.join(root, "editor/vscode/package.json"), "utf8"));
  const config = JSON.parse(await readFile(path.join(root, "editor/vscode/language-configuration.json"), "utf8"));
  const pattern = grammar.repository.operators.patterns[0];
  const operator = new RegExp(pattern.match, "g");
  const words = new RegExp(config.wordPattern, "g");
  // Angle brackets double as comparison operators, and the language has no
  // square brackets, so only parentheses and braces are paired.
  assert(JSON.stringify(config.brackets) === '[["(",")"],["{","}"]]',
    "brackets must contain only parentheses and braces");
  const autoClosing = config.autoClosingPairs.map((pair) => Array.isArray(pair) ? pair[0] : pair.open);
  assert(JSON.stringify(autoClosing) === '["(","{","\\""]',
    "auto-closing must not insert square brackets or same-line block string delimiters");
  assert(!("unbalancedBracketScopes" in manifest.contributes.grammars[0]),
    "operators no longer contain bracket characters, so no scope needs exclusion");
  for (const token of [">=", "<=", "==", "!=", "->", "|->", "||", "//", "|=|", "/=/", "~!~", "?.", "??", "++", "::"]) {
    for (const source of [`left${token}right`, `left ${token} right`]) {
      const matches = [...source.matchAll(operator)];
      assert(matches.length === 1 && matches[0][0] === token && matches[0][1] === token,
        `compound operator must have one complete span: ${source}`);
      assert(JSON.stringify(source.match(words)) === JSON.stringify(["left", token, "right"]),
        `word selection must preserve the complete operator: ${source}`);
    }
  }
  assert(JSON.stringify("s.second item_2 12.5".match(words)) === '["s","second","item_2","12.5"]',
    "operator word selection must preserve identifiers and decimal numbers");
}

async function testLineCommentSyntax() {
  const grammar = JSON.parse(await readFile(path.join(root, "editor/vscode/syntaxes/ss.tmLanguage.json"), "utf8"));
  const comments = grammar.repository.comments.patterns.map((pattern) => new RegExp(pattern.match));
  for (const line of [";; comment", "value ;; comment"]) {
    assert(comments.some((pattern) => pattern.test(line)), `comment was not highlighted: ${line}`);
  }
  for (const line of ["# code", "value # code", "#include(\"parts\")", "// code", "a // b", "https://example.com"]) {
    assert(comments.every((pattern) => !pattern.test(line)), `code was highlighted as a comment: ${line}`);
  }
}

function testHorizontalConstraintGeometry() {
  const source = geometry.anchorSegment(
    { x: 0, y: 0, width: 640, height: 360 },
    "left",
  );
  const target = geometry.anchorSegment(
    { x: 180, y: 80, width: 120, height: 40 },
    "right",
  );
  const result = geometry.constraintGeometry(source, target, "horizontal");

  assertVertical(result.source, "horizontal source edge");
  assertVertical(result.target, "horizontal target edge");
  assertHorizontal(result.connector, "horizontal connector");
  assert(
    result.connector.y1 >= 80 && result.connector.y1 <= 120,
    `horizontal connector missed the target edge: ${JSON.stringify(result)}`,
  );
}

function testVerticalConstraintGeometry() {
  const source = geometry.anchorSegment(
    { x: 40, y: 30, width: 80, height: 40 },
    "bottom",
  );
  const target = geometry.anchorSegment(
    { x: 220, y: 180, width: 100, height: 60 },
    "top",
  );
  const result = geometry.constraintGeometry(source, target, "vertical");

  assertHorizontal(result.source, "vertical source edge");
  assertHorizontal(result.target, "vertical target edge");
  assertVertical(result.connector, "vertical connector");
  assert(
    result.connector.x1 > 120 && result.connector.x1 < 220,
    `vertical connector did not extend both disjoint edges: ${JSON.stringify(result)}`,
  );
}

async function testCompletionDefaults() {
  const manifest = JSON.parse(
    await readFile(path.join(root, "editor", "vscode", "package.json"), "utf8"),
  );
  const defaults = manifest.contributes?.configurationDefaults?.["[ss-slide]"];
  assert(
    defaults?.["editor.wordBasedSuggestions"] === "off",
    "VS Code word suggestions would be mixed into ss field completion",
  );
}

async function testManualBuildCommand() {
  const manifest = JSON.parse(
    await readFile(path.join(root, "editor", "vscode", "package.json"), "utf8"),
  );
  const command = manifest.contributes?.commands?.find(
    (item) => item.command === "ss.editor.build",
  );
  assert(command?.title === "ss: Build WYSIWYG Preview", "manual build command is missing");
  assert(
    manifest.activationEvents?.includes("onCommand:ss.editor.build"),
    "manual build command does not activate the extension",
  );
  const keybindings = manifest.contributes?.keybindings?.filter(
    (item) => item.command === "ss.editor.build",
  ) || [];
  assert(keybindings.length === 2, "manual build shortcuts are missing");
  for (const keybinding of keybindings) {
    assert(keybinding.key === "ctrl+shift+b", "manual build shortcut differs by context");
    assert(keybinding.mac === "cmd+shift+b", "macOS manual build shortcut is missing");
  }
  assert(
    keybindings.some((item) => item.when === "editorFocus && editorLangId == ss-slide"),
    "manual build shortcut is unavailable in ss source editors",
  );
  assert(
    keybindings.some((item) => item.when === "activeWebviewPanelId == ss.wysiwyg"),
    "manual build shortcut is unavailable in the WYSIWYG editor",
  );
}

async function testPresentationCommand() {
  const manifest = JSON.parse(
    await readFile(path.join(root, "editor", "vscode", "package.json"), "utf8"),
  );
  const command = manifest.contributes?.commands?.find(
    (item) => item.command === "ss.editor.presentation",
  );
  assert(command?.title === "ss: Start Presentation", "presentation command is missing");
  assert(
    manifest.activationEvents?.includes("onCommand:ss.editor.presentation"),
    "presentation command does not activate the extension",
  );
  const menu = manifest.contributes?.menus?.["editor/title"]?.find(
    (item) => item.command === "ss.editor.presentation",
  );
  assert(
    menu?.when === "resourceLangId == ss-slide",
    "presentation button is missing from the editor title bar",
  );
  assert(
    manifest.contributes?.menus?.commandPalette?.some(
      (item) => item.command === "ss.editor.presentation",
    ),
    "presentation command is missing from the command palette",
  );
}

function assertHorizontal(segment, label) {
  assert(segment.y1 === segment.y2, `${label} is diagonal: ${JSON.stringify(segment)}`);
}

function assertVertical(segment, label) {
  assert(segment.x1 === segment.x2, `${label} is diagonal: ${JSON.stringify(segment)}`);
}

function assert(condition, message) {
  if (!condition) throw new Error(message);
}
