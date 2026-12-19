#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import {
  assert,
  assertCompletionHas,
  functionDefinitionLocation,
  isDefinitionLocation,
  positionAfter,
  positionAt,
  root,
  ssBin,
  withLspClient,
} from "../harness.mjs";

const textModule = path.join(root, "stdlib", "text.ss");
const textModuleUri = pathToFileURL(textModule).toString();
const textModuleSource = await readFile(textModule, "utf8");
const textDefinition = functionDefinitionLocation(textModuleUri, textModuleSource, "text");
const baseTheme = path.join(root, "stdlib", "internal", "style.ss");
const baseThemeUri = pathToFileURL(baseTheme).toString();
const baseThemeSource = await readFile(baseTheme, "utf8");
const themeDefinition = typeDefinitionLocation(baseThemeUri, baseThemeSource, "type", "Theme");

await testStdlibDefinitionOutsideWorkspace();
await testDefinitionAfterOpeningUnrelatedFile();
await testLargeDocumentDefinitionUsesSnapshotFallback();
await testLspConfiguration();
await testLspGatesTextFeaturesByTheDocumentsProject();
await testLspDebouncesDocumentChanges();
await testConstraintConflictDiagnosticMatchesCli();
await testDependencyQueryDiagnostic();
await testUserReportDiagnosticCode();
await testDirectUnknownImportDiagnosticLocation();
await testImportedUnknownImportReportsBothFiles();
await testProjectImportUsesEntryDirectory();
await testImportSymlinkLoopDiagnostic();
await testImportedModuleReadFailureReportsBothFiles();
await testImportCycleDiagnosticLocation();
await testBrokenProjectConfigKeepsCompletionAlive();
await testMultipleHoleParseDiagnostics();
await testMixedHoleParseDiagnosticsAfterEdit();
await testHoleAndSemanticDiagnosticsTogether();
await testMultipleTypeDiagnostics();
await testLspFeatureSurface();
await testRandomizedLspOperationsAreStable();

async function testStdlibDefinitionOutsideWorkspace() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-outside-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `import std:text as text_api

page title
text_api::text!("Hello")
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      await diagnosticsPromise;
      const definition = await client.request("textDocument/definition", {
        textDocument: { uri },
        position: positionAt(source, "text!", 2),
      });
      assert(Array.isArray(definition), `expected outside definition array, got ${JSON.stringify(definition)}`);
      assert(
        definition.some((location) => isDefinitionLocation(location, textDefinition)),
        `outside workspace definition did not jump to text module text: ${JSON.stringify(definition)}`,
      );
      const importDefinition = await client.request("textDocument/definition", {
        textDocument: { uri },
        position: positionAt(source, "std:text", 1),
      });
      assert(Array.isArray(importDefinition), `expected import definition array, got ${JSON.stringify(importDefinition)}`);
      assert(
        importDefinition.some((location) =>
          location.uri === textModuleUri &&
          location.range?.start?.line === 0 &&
          location.range?.start?.character === 0
        ),
        `import spec definition did not jump to text module file: ${JSON.stringify(importDefinition)}`,
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDefinitionAfterOpeningUnrelatedFile() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-definition-snapshot-"));
  try {
    const slide = path.join(project, "slide.ss");
    const side = path.join(project, "side.ss");
    const slideUri = pathToFileURL(slide).toString();
    const sideUri = pathToFileURL(side).toString();
    const slideSource = `import std:text as text_api

page title
text_api::text!("Hello")
end
`;
    const sideSource = `page side
end
`;
    await writeFile(slide, slideSource, "utf8");
    await writeFile(side, sideSource, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      let diagnosticsPromise = client.waitForDiagnostics(slideUri);
      client.openDocument({ uri: slideUri, text: slideSource });
      await diagnosticsPromise;

      diagnosticsPromise = client.waitForDiagnostics(sideUri);
      client.openDocument({ uri: sideUri, text: sideSource });
      await diagnosticsPromise;

      const definition = await client.request("textDocument/definition", {
        textDocument: { uri: slideUri },
        position: positionAt(slideSource, "text!", 2),
      });
      assert(Array.isArray(definition), `expected definition array after snapshot switch, got ${JSON.stringify(definition)}`);
      assert(
        definition.some((location) => isDefinitionLocation(location, textDefinition)),
        `definition after snapshot switch did not jump to text module text: ${JSON.stringify(definition)}`,
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testLargeDocumentDefinitionUsesSnapshotFallback() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-large-definition-"));
  try {
    const slide = path.join(project, "slide.ss");
    const theme = path.join(project, "theme.ss");
    const slideUri = pathToFileURL(slide).toString();
    const themeUri = pathToFileURL(theme).toString();
    const themeSource = `import std:text as default

fn/! ultra_big(content: String) -> Text
  return default::text(content, TextStyle {})
end
`;
    const filler = Array.from({ length: 8000 }, (_, index) => `;; filler ${index}`).join("\n");
    const slideSource = `import "./theme" using *

page title
  let t1 = ultra_big! "Title"
  ~ t1.left == page.left
end

${filler}
`;
    await writeFile(theme, themeSource, "utf8");
    await writeFile(slide, slideSource, "utf8");
    const ultraBigDefinition = functionDefinitionLocation(themeUri, themeSource, "ultra_big");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(slideUri);
      client.openDocument({ uri: slideUri, text: slideSource });
      const diagnostics = await diagnosticsPromise;
      assert(diagnostics.params.diagnostics.length === 0, `large definition diagnostics: ${JSON.stringify(diagnostics.params.diagnostics)}`);

      const functionDefinition = await client.request("textDocument/definition", {
        textDocument: { uri: slideUri },
        position: positionAt(slideSource, "ultra_big!", 1),
      });
      assert(Array.isArray(functionDefinition), `expected large function definition array, got ${JSON.stringify(functionDefinition)}`);
      assert(
        functionDefinition.some((location) => isDefinitionLocation(location, ultraBigDefinition)),
        `large function definition did not jump to local theme: ${JSON.stringify(functionDefinition)}`,
      );

      const localDefinition = await client.request("textDocument/definition", {
        textDocument: { uri: slideUri },
        position: positionAt(slideSource, "t1.left", 1),
      });
      assert(Array.isArray(localDefinition), `expected large local definition array, got ${JSON.stringify(localDefinition)}`);
      assert(
        isDefinitionLocation(localDefinition[0], { uri: slideUri, line: 3, character: 6 }),
        `large local definition did not jump to let binding: ${JSON.stringify(localDefinition)}`,
      );

      const hover = await client.request("textDocument/hover", {
        textDocument: { uri: slideUri },
        position: positionAt(slideSource, "ultra_big!", 1),
      });
      assert(
        hover.contents?.value?.includes("ultra_big!(content: String, target: Page = current_page()) -> Placed<Text>"),
        `large hover did not use local theme signature: ${JSON.stringify(hover)}`,
      );

      const completion = await client.request("textDocument/completion", {
        textDocument: { uri: slideUri },
        position: positionAfter(slideSource, "let t1 = "),
      });
      assertCompletionHas(completion, "ultra_big!", "large source completion");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testLspConfiguration() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-config-"));
  try {
    const slide = path.join(project, "slide.ss");

    await writeFile(path.join(project, "ss.toml"), `[project]
entry = "slide.ss"
asset_base_dir = "."

[editor.lsp]
enabled = false
`, "utf8");
    const disabledSource = `import std:prelude using *

pag broken
`;
    await writeFile(slide, disabledSource, "utf8");
    const disabled = await configuredResponses({
      cwd: project,
      fixture: slide,
      source: disabledSource,
      completionPosition: positionAt(disabledSource, "pag", 1),
    });
    assert(disabled.diagnostics.length === 0, `disabled diagnostics still published entries: ${JSON.stringify(disabled.diagnostics)}`);
    assert(disabled.completion.items?.length === 0, `disabled completion still returned entries: ${JSON.stringify(disabled.completion)}`);

    // The server alone applies the setting: every editor feature is empty.
    const featureSource = `fn label() -> String = "x"

page one
  text!(label())
end
`;
    await writeFile(slide, featureSource, "utf8");
    const uri = pathToFileURL(slide).toString();
    const responses = async () => withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnostics = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: featureSource });
      await diagnostics;
      const textDocument = { uri };
      const call = positionAt(featureSource, "label()", 1, 1);
      return {
        hover: await client.request("textDocument/hover", { textDocument, position: call }),
        definition: await client.request("textDocument/definition", { textDocument, position: call }),
        symbols: await client.request("textDocument/documentSymbol", { textDocument }),
        folding: await client.request("textDocument/foldingRange", { textDocument }),
        tokens: await client.request("textDocument/semanticTokens/full", { textDocument }),
        colors: await client.request("textDocument/documentColor", { textDocument }),
      };
    });
    const off = await responses();
    assert(off.hover === null, `disabled hover answered: ${JSON.stringify(off.hover)}`);
    assert(off.definition === null, `disabled definition answered: ${JSON.stringify(off.definition)}`);
    assert(off.symbols.length === 0, `disabled symbols answered: ${JSON.stringify(off.symbols)}`);
    assert(off.folding.length === 0, `disabled folding answered: ${JSON.stringify(off.folding)}`);
    assert(off.tokens.data.length === 0, `disabled semantic tokens answered: ${JSON.stringify(off.tokens)}`);
    assert(off.colors.length === 0, `disabled colors answered: ${JSON.stringify(off.colors)}`);
    await writeFile(path.join(project, "ss.toml"), `[project]
entry = "slide.ss"
asset_base_dir = "."
`, "utf8");
    const on = await responses();
    assert(on.hover !== null, "enabled hover did not answer");
    assert(on.symbols.length > 0, "enabled symbols did not answer");
    assert(on.tokens.data.length > 0, "enabled semantic tokens did not answer");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testLspGatesTextFeaturesByTheDocumentsProject() {
  const workspace = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-gate-projects-"));
  try {
    const source = `const accent: Color = c"#336699"

page one
  text!("x")
end
`;
    const documents = {};
    for (const [name, enabled] of [["off", false], ["on", true]]) {
      const directory = path.join(workspace, name);
      await mkdir(directory);
      await writeFile(path.join(directory, "ss.toml"), `[project]\nentry = "slide.ss"\n\n[editor.lsp]\nenabled = ${enabled}\n`, "utf8");
      await writeFile(path.join(directory, "slide.ss"), source, "utf8");
      documents[name] = pathToFileURL(path.join(directory, "slide.ss")).toString();
    }
    // Whichever project was analysed last, each document follows its own.
    for (const order of [["off", "on"], ["on", "off"]]) {
      await withLspClient({ cwd: workspace }, async (client) => {
        await client.initialize();
        for (const name of order) {
          const diagnostics = client.waitForDiagnostics(documents[name]);
          client.openDocument({ uri: documents[name], text: source });
          await diagnostics;
        }
        for (const name of order) {
          const textDocument = { uri: documents[name] };
          const tokens = await client.request("textDocument/semanticTokens/full", { textDocument });
          const colors = await client.request("textDocument/documentColor", { textDocument });
          const presentations = await client.request("textDocument/colorPresentation", {
            textDocument,
            color: { red: 1, green: 0, blue: 0, alpha: 1 },
            range: { start: { line: 1, character: 0 }, end: { line: 1, character: 1 } },
          });
          const expected = name === "on";
          assert((tokens.data.length > 0) === expected, `${name} project (opened ${order}) semantic tokens: ${JSON.stringify(tokens)}`);
          assert((colors.length > 0) === expected, `${name} project (opened ${order}) colors: ${JSON.stringify(colors)}`);
          assert((presentations.length > 0) === expected, `${name} project (opened ${order}) color presentations: ${JSON.stringify(presentations)}`);
        }
      });
    }
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
}

async function testBrokenProjectConfigKeepsCompletionAlive() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-broken-config-"));
  try {
    const slide = path.join(project, "slide.ss");
    const config = path.join(project, "ss.toml");
    const slideUri = pathToFileURL(slide).toString();
    const configUri = pathToFileURL(config).toString();
    const source = `page alive
end
`;
    await writeFile(config, `[project]
asset_base_dir = "."
`, "utf8");
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const configDiagnosticsPromise = client.waitForDiagnostics(
        configUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "MissingProjectEntry"),
        "MissingProjectEntry diagnostic for broken ss.toml",
      );
      const slideDiagnosticsPromise = client.waitForDiagnostics(slideUri);
      client.openDocument({ uri: slideUri, text: source });

      const configDiagnostics = (await configDiagnosticsPromise).params.diagnostics;
      const missingEntry = configDiagnostics.find((diagnostic) => diagnostic.code === "MissingProjectEntry");
      assert(missingEntry, `MissingProjectEntry diagnostic missing: ${JSON.stringify(configDiagnostics)}`);
      assert(!missingEntry.message.includes("MissingProjectEntry"), `project diagnostic repeated its code in the message: ${JSON.stringify(missingEntry)}`);
      assert(/^[a-z]/.test(missingEntry.message), `project diagnostic message should start in lower case: ${JSON.stringify(missingEntry)}`);
      assert(missingEntry.message.includes("entry ="), `project diagnostic omitted corrective guidance: ${JSON.stringify(missingEntry)}`);
      assert(missingEntry.range.start.line === 0, `project diagnostic pointed at the wrong line: ${JSON.stringify(missingEntry)}`);
      assert(missingEntry.range.start.character === 0, `project diagnostic pointed at the wrong character: ${JSON.stringify(missingEntry)}`);

      const slideDiagnostics = (await slideDiagnosticsPromise).params.diagnostics;
      assert(slideDiagnostics.length === 0, `broken ss.toml produced a spurious slide diagnostic: ${JSON.stringify(slideDiagnostics)}`);
      const completion = await client.request("textDocument/completion", {
        textDocument: { uri: slideUri },
        position: { line: 0, character: 0 },
      });
      assertCompletionHas(completion, "page", "broken ss.toml completion");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testMultipleHoleParseDiagnostics() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-hole-diagnostics-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `page broken
let first =
let second =
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (diagnostics) => diagnostics.filter((diagnostic) => diagnostic.code === "ExpectedExpression").length >= 2,
        "multiple hole parse diagnostics",
      );
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const expressionDiagnostics = diagnostics.filter((diagnostic) => diagnostic.code === "ExpectedExpression");
      assert(expressionDiagnostics.length >= 2, `expected multiple hole diagnostics: ${JSON.stringify(diagnostics)}`);
      assert(
        expressionDiagnostics.some((diagnostic) => diagnostic.range.start.line === 1),
        `missing first expression hole diagnostic: ${JSON.stringify(expressionDiagnostics)}`,
      );
      assert(
        expressionDiagnostics.some((diagnostic) => diagnostic.range.start.line === 2),
        `missing second expression hole diagnostic: ${JSON.stringify(expressionDiagnostics)}`,
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testMixedHoleParseDiagnosticsAfterEdit() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-mixed-hole-diagnostics-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const valid = `page stable
let first = "ok"
end
`;
    const broken = mixedHoleSource();
    await writeFile(slide, valid, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      let diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: valid });
      let diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(diagnostics.length === 0, `mixed-hole initial diagnostics were not empty: ${JSON.stringify(diagnostics)}`);

      diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (items) =>
          items.some((diagnostic) => diagnostic.code === "InvalidImportSpec") &&
          items.some((diagnostic) => diagnostic.code === "ExpectedMemberName") &&
          items.filter((diagnostic) => diagnostic.code === "ExpectedExpression").length >= 3,
        "mixed hole diagnostics after full edit",
      );
      client.changeDocument({ uri, version: 2, text: broken });
      diagnostics = (await diagnosticsPromise).params.diagnostics;
      assertUniqueDiagnosticLocations(diagnostics, "mixed hole diagnostics");
      assertDiagnosticAt(diagnostics, "InvalidImportSpec", 0, "mixed import hole");
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 3, "mixed expression hole");
      assertDiagnosticAt(diagnostics, "ExpectedMemberName", 4, "mixed member-name hole");
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 5, "mixed leading call-argument hole");
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 6, "mixed trailing call-argument hole");

      const rangeFixed = broken.replace("let first =", 'let first = "fixed"');
      diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (items) =>
          !items.some((diagnostic) => diagnostic.range.start.line === 3) &&
          items.some((diagnostic) => diagnostic.code === "ExpectedMemberName") &&
          items.filter((diagnostic) => diagnostic.code === "ExpectedExpression").length >= 2,
        "mixed hole diagnostics after range fix",
      );
      client.changeDocumentRange({
        uri,
        version: 3,
        range: {
          start: positionAfter(broken, "let first ="),
          end: positionAfter(broken, "let first ="),
        },
        text: ' "fixed"',
      });
      diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(!diagnostics.some((diagnostic) => diagnostic.range.start.line === 3), `range fix left stale line 4 diagnostic: ${JSON.stringify(diagnostics)}`);
      assertDiagnosticAt(diagnostics, "ExpectedMemberName", 4, "mixed member-name hole after range fix");
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 5, "mixed leading call-argument hole after range fix");
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 6, "mixed trailing call-argument hole after range fix");
      assert(rangeFixed.includes('let first = "fixed"'), "range-fixed fixture construction failed");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testHoleAndSemanticDiagnosticsTogether() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-hole-semantic-diagnostics-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `page broken
let x =
let y: Missing = 1
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (items) =>
          items.some((diagnostic) => diagnostic.code === "ExpectedExpression") &&
          items.some((diagnostic) => diagnostic.code === "UnknownType"),
        "hole and semantic diagnostics together",
      );
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      assertDiagnosticAt(diagnostics, "ExpectedExpression", 1, "hole and semantic expression hole");
      assertDiagnosticAt(diagnostics, "UnknownType", 2, "hole and semantic unknown type");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testMultipleTypeDiagnostics() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-multiple-type-diagnostics-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `page typed
let first: String = 1
let second: Number = "wrong"
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (items) => items.filter((diagnostic) => diagnostic.code === "TypeMismatch").length >= 2,
        "multiple type diagnostics",
      );
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      assertDiagnosticAt(diagnostics, "TypeMismatch", 1, "first type mismatch");
      assertDiagnosticAt(diagnostics, "TypeMismatch", 2, "second type mismatch");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testLspFeatureSurface() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-feature-surface-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = featureSource("Title", "0.2,0.4,0.6");
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      const initialize = await client.initialize();
      assert(initialize.capabilities?.completionProvider, `initialize missing completion capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.hoverProvider === true, `initialize missing hover capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.definitionProvider === true, `initialize missing definition capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.documentSymbolProvider === true, `initialize missing document symbol capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.foldingRangeProvider === true, `initialize missing folding capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.semanticTokensProvider?.full === true, `initialize missing semantic tokens capability: ${JSON.stringify(initialize)}`);
      assert(initialize.capabilities?.colorProvider === true, `initialize missing color capability: ${JSON.stringify(initialize)}`);

      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(diagnostics.length === 0, `feature surface diagnostics: ${JSON.stringify(diagnostics)}`);

      const completion = await client.request("textDocument/completion", {
        textDocument: { uri },
        position: positionAfter(source, "let heading = "),
      });
      assertCompletionHas(completion, "text!", "feature surface completion");

      const hover = await client.request("textDocument/hover", {
        textDocument: { uri },
        position: positionAt(source, "text!", 1),
      });
      assert(hover?.contents?.value?.includes("text"), `feature surface hover missing text signature: ${JSON.stringify(hover)}`);

      const definition = await client.request("textDocument/definition", {
        textDocument: { uri },
        position: positionAt(source, "text!", 1),
      });
      assert(Array.isArray(definition) && definition.length > 0, `feature surface definition missing: ${JSON.stringify(definition)}`);

      const themeDefinitionResult = await client.request("textDocument/definition", {
        textDocument: { uri },
        position: positionAt(source, "Theme", 0),
      });
      assert(Array.isArray(themeDefinitionResult), `feature surface type definition was not an array: ${JSON.stringify(themeDefinitionResult)}`);
      assert(
        themeDefinitionResult.some((location) => isDefinitionLocation(location, themeDefinition)),
        `feature surface Theme definition did not jump to stdlib base: ${JSON.stringify(themeDefinitionResult)}`,
      );

      const symbols = await client.request("textDocument/documentSymbol", { textDocument: { uri } });
      assert(
        Array.isArray(symbols) &&
          symbols.some((symbol) => symbol.name === "feature") &&
          symbols.some((symbol) => symbol.name === "LocalStyle") &&
          symbols.some((symbol) => symbol.name === "Badge"),
        `feature surface document symbols missing parsed declarations: ${JSON.stringify(symbols)}`,
      );

      const foldingRanges = await client.request("textDocument/foldingRange", { textDocument: { uri } });
      assert(Array.isArray(foldingRanges) && foldingRanges.length >= 3, `feature surface folding ranges missing parsed blocks: ${JSON.stringify(foldingRanges)}`);

      const semanticTokens = await client.request("textDocument/semanticTokens/full", { textDocument: { uri } });
      assert(Array.isArray(semanticTokens.data) && semanticTokens.data.length > 0, `feature surface semantic tokens missing: ${JSON.stringify(semanticTokens)}`);

      const colors = await client.request("textDocument/documentColor", { textDocument: { uri } });
      assert(Array.isArray(colors) && colors.length >= 2, `feature surface document colors missing: ${JSON.stringify(colors)}`);

      const presentations = await client.request("textDocument/colorPresentation", {
        textDocument: { uri },
        color: { red: 0.2, green: 0.4, blue: 0.6, alpha: 1 },
        range: colors[0].range,
      });
      assert(
        Array.isArray(presentations) && presentations.some((item) => item.label === 'c"#336699"'),
        `feature surface color presentation missing hex label: ${JSON.stringify(presentations)}`,
      );

      const projectInfo = await client.request("ss/projectInfo", { textDocument: { uri } });
      assert(projectInfo.schema === 1 && projectInfo.kind === "ss-project-info", `feature surface projectInfo header mismatch: ${JSON.stringify(projectInfo)}`);
      assert(projectInfo.entry_path === slide, `feature surface projectInfo entry mismatch: ${JSON.stringify(projectInfo)}`);
      assert(projectInfo.settings?.lsp?.enabled === true, `feature surface projectInfo missing LSP settings: ${JSON.stringify(projectInfo)}`);
      assert(projectInfo.settings?.wysiwyg?.enabled === true, `feature surface projectInfo missing WYSIWYG switch: ${JSON.stringify(projectInfo)}`);
      assert(projectInfo.settings?.wysiwyg?.refresh_automatically === true, `feature surface projectInfo missing WYSIWYG automatic refresh: ${JSON.stringify(projectInfo)}`);
      assert(projectInfo.settings?.paste_image?.path === "images/{stem}-{datetime}.{ext}", `feature surface projectInfo missing the paste image path: ${JSON.stringify(projectInfo)}`);

      const conflicts = await client.request("ss/layoutConflicts", { textDocument: { uri } });
      assert(conflicts.kind === "ss-layout-conflicts", `feature surface layout conflict response kind mismatch: ${JSON.stringify(conflicts)}`);
      assert(Array.isArray(conflicts.failures), `feature surface layout conflict failures missing: ${JSON.stringify(conflicts)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testRandomizedLspOperationsAreStable() {
  const seed = 0x5eed2026;
  const random = makePrng(seed);
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-random-"));
  try {
    const slide = path.join(project, "slide.ss");
    const lib = path.join(project, "lib.ss");
    const slideUri = pathToFileURL(slide).toString();
    const libUri = pathToFileURL(lib).toString();
    await writeFile(path.join(project, "ss.toml"), `[project]
entry = "slide.ss"
asset_base_dir = "."
`, "utf8");
    const libSource = `import std:prelude using *

fn label!(value: String) -> Placed<Text>
  return text!(value)
end
`;
    let slideSource = randomizedSource("Main", "0.1,0.2,0.3");
    await writeFile(slide, slideSource, "utf8");
    await writeFile(lib, libSource, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      let diagnosticsPromise = client.waitForDiagnostics(slideUri);
      client.openDocument({ uri: slideUri, text: slideSource });
      let diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(diagnostics.length === 0, `random initial diagnostics: ${JSON.stringify(diagnostics)}`);

      diagnosticsPromise = client.waitForDiagnostics(slideUri);
      client.openDocument({ uri: libUri, text: libSource, version: 1 });
      diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(diagnostics.length === 0, `random library open changed project diagnostics: ${JSON.stringify(diagnostics)}`);

      let version = 1;
      for (let step = 0; step < 32; step += 1) {
        const op = Math.floor(random() * 9);
        if (op === 0) {
          slideSource = randomizedSource(`Main ${step}`, "0.1,0.2,0.3");
          version += 1;
          const wait = client.waitForDiagnostics(slideUri);
          client.changeDocument({ uri: slideUri, version, text: slideSource });
          await wait;
        } else if (op === 1) {
          slideSource = `import "./lib" using *

page random
let title = label!("after hole")
let broken =
end
`;
          version += 1;
          const wait = client.waitForDiagnostics(
            slideUri,
            (items) => items.some((diagnostic) => diagnostic.code === "ExpectedExpression"),
            `random hole diagnostics at step ${step}`,
          );
          client.changeDocument({ uri: slideUri, version, text: slideSource });
          await wait;
        } else if (op === 2) {
          if (!slideSource.includes("Main")) {
            slideSource = randomizedSource(`Main ${step}`, "0.1,0.2,0.3");
            version += 1;
            const wait = client.waitForDiagnostics(slideUri);
            client.changeDocument({ uri: slideUri, version, text: slideSource });
            await wait;
            continue;
          }
          const next = slideSource.replace(/Main(?: \d+)?/, `Main ${step}`);
          version += 1;
          const wait = client.waitForDiagnostics(slideUri);
          client.changeDocumentRange({
            uri: slideUri,
            version,
            range: {
              start: positionAt(slideSource, "Main", 0),
              end: positionAt(slideSource, "Main", "Main".length),
            },
            text: `Main ${step}`,
          });
          slideSource = next;
          await wait;
        } else if (op === 3) {
          const completion = await client.request("textDocument/completion", {
            textDocument: { uri: slideUri },
            position: completionPositionFor(slideSource),
          });
          assert(Array.isArray(completion.items), `random completion did not return items at step ${step}: ${JSON.stringify(completion)}`);
        } else if (op === 4) {
          const hover = await client.request("textDocument/hover", {
            textDocument: { uri: slideUri },
            position: positionAt(slideSource, "label!", 1),
          });
          assert(hover === null || typeof hover === "object", `random hover returned invalid value at step ${step}: ${JSON.stringify(hover)}`);
        } else if (op === 5) {
          const definition = await client.request("textDocument/definition", {
            textDocument: { uri: slideUri },
            position: positionAt(slideSource, "label!", 1),
          });
          assert(definition === null || Array.isArray(definition), `random definition returned invalid value at step ${step}: ${JSON.stringify(definition)}`);
        } else if (op === 6) {
          const symbols = await client.request("textDocument/documentSymbol", { textDocument: { uri: slideUri } });
          assert(Array.isArray(symbols), `random symbols did not return an array at step ${step}: ${JSON.stringify(symbols)}`);
          const foldingRanges = await client.request("textDocument/foldingRange", { textDocument: { uri: slideUri } });
          assert(Array.isArray(foldingRanges), `random folding did not return an array at step ${step}: ${JSON.stringify(foldingRanges)}`);
        } else if (op === 7) {
          const semanticTokens = await client.request("textDocument/semanticTokens/full", { textDocument: { uri: slideUri } });
          assert(Array.isArray(semanticTokens.data), `random semantic tokens did not return data at step ${step}: ${JSON.stringify(semanticTokens)}`);
          const colors = await client.request("textDocument/documentColor", { textDocument: { uri: slideUri } });
          assert(Array.isArray(colors), `random document colors did not return an array at step ${step}: ${JSON.stringify(colors)}`);
        } else {
          const projectInfo = await client.request("ss/projectInfo", { textDocument: { uri: slideUri } });
          assert(projectInfo.entry_path === slide, `random projectInfo entry mismatch at step ${step}: ${JSON.stringify(projectInfo)}`);
          const conflicts = await client.request("ss/layoutConflicts", { textDocument: { uri: slideUri } });
          assert(conflicts.kind === "ss-layout-conflicts", `random layout conflicts response mismatch at step ${step}: ${JSON.stringify(conflicts)}`);
        }
      }
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testLspDebouncesDocumentChanges() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-debounce-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    await writeFile(path.join(project, "ss.toml"), `[project]
entry = "slide.ss"
asset_base_dir = "."

`, "utf8");
    const initial = `page initial
end
`;
    const invalid = `pag broken
`;
    const fixed = `page fixed
end
`;
    await writeFile(slide, initial, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const initialDiagnostics = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: initial });
      await initialDiagnostics;

      const clearedLatest = client.waitForDiagnostics(
        uri,
        (diagnostics, message) => diagnostics.length === 0 && message.params.version === 3,
        "cleared diagnostics for latest source",
      );
      client.changeDocument({ uri, version: 2, text: invalid });
      client.changeDocument({ uri, version: 3, text: fixed });
      await clearedLatest;

      const rebuiltLatest = client.waitForDiagnostics(
        uri,
        (diagnostics, message) => diagnostics.length === 0 && message.params.version === 3,
        "rebuilt diagnostics for latest source",
      );
      const message = await rebuiltLatest;
      assert(
        message.params.diagnostics.length === 0,
        `debounced diagnostics used an intermediate source: ${JSON.stringify(message.params.diagnostics)}`,
      );
      assert(message.params.version === 3, `debounced diagnostics used version ${message.params.version} instead of 3`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testConstraintConflictDiagnosticMatchesCli() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-constraint-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `import std:prelude using *

page broken
let a = text!("A")
~ a.left == page.left + 10
~ a.left == page.left + 20
let b = text!("B")
~ b.width == 100
~ b.width == 200
end
`;
    await writeFile(slide, source, "utf8");
    const cli = spawnSync(ssBin, ["render", "slide.ss", "out.pdf", "--color", "never"], { cwd: project, encoding: "utf8", timeout: 60000 });
    assert(cli.status !== 0, `CLI should reject conflicting constraints: ${cli.stdout}\n${cli.stderr}`);
    const cliOutput = `${cli.stdout}\n${cli.stderr}`;

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const conflicts = diagnostics.filter((diagnostic) => diagnostic.code === "ConstraintConflict");
      assert(conflicts.length === 2, `every constraint failure should be reported: ${JSON.stringify(diagnostics)}`);
      for (const conflict of conflicts) {
        const headline = conflict.message.split("\n")[0];
        assert(cliOutput.includes(headline), `CLI did not report the LSP diagnostic ${JSON.stringify(headline)}:\n${cliOutput}`);
      }
      const conflict = conflicts.find((diagnostic) => diagnostic.range.start.line === 5);
      assert(conflict, `constraint diagnostic pointed at the wrong line: ${JSON.stringify(conflicts)}`);
      assert(
        conflict.message.includes("`a.left = page.left + 20` conflicts with an earlier constraint"),
        `constraint conflict message did not name the constraint: ${JSON.stringify(conflict)}`,
      );
      assert(conflict.message.includes("incoming value"), `incoming propagation missing from LSP diagnostic: ${JSON.stringify(conflict)}`);
      assert(conflict.message.includes("→"), `propagation arrow missing from LSP diagnostic: ${JSON.stringify(conflict)}`);
      assert(
        conflict.relatedInformation?.some((item) => item.message === "earlier constraint" && item.location.range.start.line === 4),
        `earlier constraint missing from LSP diagnostic: ${JSON.stringify(conflict)}`,
      );
      assert(
        conflicts.some((item) => item.range.start.line === 8 && item.message.includes("sets a width that other constraints already fix")),
        `width conflict missing from LSP diagnostics: ${JSON.stringify(conflicts)}`,
      );

      const unsaved = source.replace("page.left + 20", "page.left + 30");
      client.changeDocument({ uri, version: 2, text: unsaved });
      const report = await client.request("ss/layoutConflicts", { textDocument: { uri } });
      assert(report.kind === "ss-layout-conflicts", `unexpected conflict report kind: ${JSON.stringify(report)}`);
      assert(report.failures?.length > 0, `conflict report missing failures: ${JSON.stringify(report)}`);
      assert(
        report.failures.some((failure) => failure.reason === "anchor_value_conflict" && Math.abs((failure.expected ?? 0) - 30) < 0.1),
        `conflict report did not reflect unsaved source: ${JSON.stringify(report.failures)}`,
      );
      assert(
        report.failures.every((failure) => !("difference" in failure)),
        `conflict report should not expose difference: ${JSON.stringify(report.failures)}`,
      );

      client.changeDocument({ uri, version: 3, text: "page broken\nlet x =\nend\n" });
      const staleReport = await client.request("ss/layoutConflicts", { textDocument: { uri } });
      assert(staleReport.kind === "ss-layout-conflicts", `stale conflict report kind mismatch: ${JSON.stringify(staleReport)}`);
      assert(
        staleReport.failures?.some((failure) => failure.reason === "anchor_value_conflict" && Math.abs((failure.expected ?? 0) - 30) < 0.1),
        `layout conflict fallback did not return the last successful report: ${JSON.stringify(staleReport.failures)}`,
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDependencyQueryDiagnostic() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-dep-query-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `import std:prelude using *

page sample
let t = text!("A")
;; ^dep?
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const query = diagnostics.find((diagnostic) => diagnostic.code === "DependencyQuery");
      assert(query, `dependency query diagnostic missing: ${JSON.stringify(diagnostics)}`);
      assert(!query.message.startsWith("DependencyQuery"), `dependency query message should not repeat its code: ${JSON.stringify(query)}`);
      assert(query.message.includes("write Variable(scope=page:sample, name=t)"), `dependency query message missing variable write: ${JSON.stringify(query)}`);
      assert(query.range.start.line === 4, `dependency query diagnostic pointed at wrong line: ${JSON.stringify(query)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testUserReportDiagnosticCode() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-user-report-code-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `page bad
let x = "a"
let x = "b"
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const duplicate = diagnostics.find((diagnostic) => diagnostic.code === "DuplicateBinding");
      assert(duplicate, `DuplicateBinding diagnostic code missing: ${JSON.stringify(diagnostics)}`);
      assert(duplicate.range.start.line === 2, `DuplicateBinding diagnostic pointed at wrong line: ${JSON.stringify(duplicate)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDirectUnknownImportDiagnosticLocation() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-unknown-import-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `import "./missing" using *

page main
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const missing = diagnostics.find((diagnostic) => diagnostic.code === "UnknownImport");
      assert(missing, `UnknownImport diagnostic missing: ${JSON.stringify(diagnostics)}`);
      assert(missing.message.startsWith("module file was not found:"), `UnknownImport message should state the missing file without its code: ${JSON.stringify(missing)}`);
      assert(missing.range.start.line === 0, `UnknownImport diagnostic pointed at wrong line: ${JSON.stringify(missing)}`);
      assert(missing.range.start.character === 0, `UnknownImport diagnostic pointed at wrong character: ${JSON.stringify(missing)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testImportedUnknownImportReportsBothFiles() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-imported-unknown-import-"));
  try {
    const slide = path.join(project, "slide.ss");
    const imported = path.join(project, "a.ss");
    const slideUri = pathToFileURL(slide).toString();
    const importedUri = pathToFileURL(imported).toString();
    const slideSource = `import "./a" using *

page main
end
`;
    await writeFile(slide, slideSource, "utf8");
    await writeFile(imported, `import "./missing" using *\n`, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const importedDiagnosticsPromise = client.waitForDiagnostics(
        importedUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "UnknownImport"),
        "UnknownImport diagnostic for imported module",
      );
      const sourceDiagnosticsPromise = client.waitForDiagnostics(
        slideUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "ImportFailed"),
        "ImportFailed diagnostic for importing module",
      );
      client.openDocument({ uri: slideUri, text: slideSource });
      const importedDiagnostics = (await importedDiagnosticsPromise).params.diagnostics;
      const unknown = importedDiagnostics.find((diagnostic) => diagnostic.code === "UnknownImport");
      assert(unknown, `UnknownImport diagnostic missing: ${JSON.stringify(importedDiagnostics)}`);
      assert(unknown.range.start.line === 0, `UnknownImport diagnostic pointed at wrong line: ${JSON.stringify(unknown)}`);
      assert(unknown.range.start.character === 0, `UnknownImport diagnostic pointed at wrong character: ${JSON.stringify(unknown)}`);

      const sourceDiagnostics = (await sourceDiagnosticsPromise).params.diagnostics;
      const failed = sourceDiagnostics.find((diagnostic) => diagnostic.code === "ImportFailed");
      assert(failed, `ImportFailed diagnostic missing: ${JSON.stringify(sourceDiagnostics)}`);
      assert(failed.range.start.line === 0, `ImportFailed diagnostic pointed at wrong line: ${JSON.stringify(failed)}`);
      assert(failed.range.start.character === 0, `ImportFailed diagnostic pointed at wrong character: ${JSON.stringify(failed)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testProjectImportUsesEntryDirectory() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-project-entry-import-"));
  try {
    const slides = path.join(project, "slides");
    const assets = path.join(project, "assets");
    await mkdir(slides);
    await mkdir(assets);
    await writeFile(
      path.join(project, "ss.toml"),
      `[project]
entry = "slides/slide.ss"
asset_base_dir = "assets"
`,
      "utf8",
    );
    await writeFile(path.join(slides, "parts.ss"), "fn helper() -> String\n  return \"loaded\"\nend\n", "utf8");
    const slide = path.join(slides, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = `import "./parts" using *

page main
end
`;
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      assert(diagnostics.length === 0, `project import resolved from asset_base_dir instead of the entry directory: ${JSON.stringify(diagnostics)}`);
      const completion = await client.request("textDocument/completion", {
        textDocument: { uri },
        position: positionAt(source, "page main", 0),
      });
      assertCompletionHas(completion, "helper", "entry-relative import completion");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testImportSymlinkLoopDiagnostic() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-import-symlink-loop-"));
  try {
    const slide = path.join(project, "slide.ss");
    const loop = path.join(project, "loop.ss");
    const uri = pathToFileURL(slide).toString();
    const loopUri = pathToFileURL(loop).toString();
    const source = `import "./loop" using *

page main
end
`;
    await symlink(loop, loop);
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(
        uri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "ImportReadFailed"),
        "ImportReadFailed diagnostic for a symbolic-link cycle",
      );
      client.openDocument({ uri, text: source });
      const diagnostics = (await diagnosticsPromise).params.diagnostics;
      const failure = diagnostics.find((diagnostic) => diagnostic.code === "ImportReadFailed");
      assert(failure, `ImportReadFailed diagnostic missing: ${JSON.stringify(diagnostics)}`);
      assert(failure.range.start.line === 0, `ImportReadFailed diagnostic pointed at the wrong line: ${JSON.stringify(failure)}`);
      assert(failure.range.start.character === 0, `ImportReadFailed diagnostic pointed at the wrong character: ${JSON.stringify(failure)}`);
      assert(failure.message.includes(loop), `ImportReadFailed diagnostic omitted the resolved path: ${JSON.stringify(failure)}`);
      assert(failure.message.includes("symbolic-link cycle"), `ImportReadFailed diagnostic omitted the cause: ${JSON.stringify(failure)}`);
      assert(!diagnostics.some((diagnostic) => diagnostic.code === "ProjectLoadFailed"), `internal project-load diagnostic leaked: ${JSON.stringify(diagnostics)}`);

      const failedCompletion = await client.request("textDocument/completion", {
        textDocument: { uri },
        position: positionAt(source, "page main", 0),
      });
      assertCompletionHas(failedCompletion, "page", "completion after import read failure");

      await rm(loop, { force: true });
      await writeFile(loop, "fn helper() -> String\n  return \"loaded\"\nend\n", "utf8");
      const recoveredDiagnosticsPromise = client.waitForDiagnostics(
        uri,
        (items) => items.length === 0,
        "cleared diagnostics after repairing an imported module",
      );
      client.notify("workspace/didChangeWatchedFiles", {
        changes: [{ uri: loopUri, type: 2 }],
      });
      const recoveredDiagnostics = (await recoveredDiagnosticsPromise).params.diagnostics;
      assert(recoveredDiagnostics.length === 0, `import diagnostics remained after repair: ${JSON.stringify(recoveredDiagnostics)}`);

      const recoveredCompletion = await client.request("textDocument/completion", {
        textDocument: { uri },
        position: positionAt(source, "page main", 0),
      });
      assertCompletionHas(recoveredCompletion, "helper", "completion after repairing an imported module");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testImportedModuleReadFailureReportsBothFiles() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-imported-read-failure-"));
  try {
    const slide = path.join(project, "slide.ss");
    const imported = path.join(project, "a.ss");
    const loop = path.join(project, "loop.ss");
    const slideUri = pathToFileURL(slide).toString();
    const importedUri = pathToFileURL(imported).toString();
    const slideSource = `import "./a" using *

page main
end
`;
    await writeFile(slide, slideSource, "utf8");
    await writeFile(imported, `import "./loop" using *\n`, "utf8");
    await symlink(loop, loop);

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const importedDiagnosticsPromise = client.waitForDiagnostics(
        importedUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "ImportReadFailed"),
        "ImportReadFailed diagnostic for an indirectly imported module",
      );
      const sourceDiagnosticsPromise = client.waitForDiagnostics(
        slideUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "ImportFailed"),
        "ImportFailed diagnostic for the entry module",
      );
      client.openDocument({ uri: slideUri, text: slideSource });

      const importedDiagnostics = (await importedDiagnosticsPromise).params.diagnostics;
      const readFailure = importedDiagnostics.find((diagnostic) => diagnostic.code === "ImportReadFailed");
      assert(readFailure, `indirect ImportReadFailed diagnostic missing: ${JSON.stringify(importedDiagnostics)}`);
      assert(readFailure.range.start.line === 0, `indirect ImportReadFailed diagnostic pointed at the wrong line: ${JSON.stringify(readFailure)}`);
      assert(readFailure.range.start.character === 0, `indirect ImportReadFailed diagnostic pointed at the wrong character: ${JSON.stringify(readFailure)}`);
      assert(readFailure.message.includes(loop), `indirect ImportReadFailed diagnostic omitted the resolved path: ${JSON.stringify(readFailure)}`);
      assert(readFailure.message.includes("symbolic-link cycle"), `indirect ImportReadFailed diagnostic omitted the cause: ${JSON.stringify(readFailure)}`);

      const sourceDiagnostics = (await sourceDiagnosticsPromise).params.diagnostics;
      const importFailure = sourceDiagnostics.find((diagnostic) => diagnostic.code === "ImportFailed");
      assert(importFailure, `entry ImportFailed diagnostic missing: ${JSON.stringify(sourceDiagnostics)}`);
      assert(importFailure.range.start.line === 0, `entry ImportFailed diagnostic pointed at the wrong line: ${JSON.stringify(importFailure)}`);
      assert(importFailure.range.start.character === 0, `entry ImportFailed diagnostic pointed at the wrong character: ${JSON.stringify(importFailure)}`);

      const completion = await client.request("textDocument/completion", {
        textDocument: { uri: slideUri },
        position: positionAt(slideSource, "page main", 0),
      });
      assertCompletionHas(completion, "page", "completion after indirect import read failure");
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testImportCycleDiagnosticLocation() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-import-cycle-"));
  try {
    const slide = path.join(project, "slide.ss");
    const a = path.join(project, "a.ss");
    const b = path.join(project, "b.ss");
    const slideUri = pathToFileURL(slide).toString();
    const bUri = pathToFileURL(b).toString();
    const slideSource = `import "./a" using *

page main
end
`;
    await writeFile(slide, slideSource, "utf8");
    await writeFile(a, `import "./b" using *\n`, "utf8");
    await writeFile(b, `import "./a" using *\n`, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const cycleDiagnosticsPromise = client.waitForDiagnostics(
        bUri,
        (diagnostics) => diagnostics.some((diagnostic) => diagnostic.code === "ImportCycle"),
        "ImportCycle diagnostic for imported module",
      );
      client.openDocument({ uri: slideUri, text: slideSource });
      const diagnostics = (await cycleDiagnosticsPromise).params.diagnostics;
      const cycle = diagnostics.find((diagnostic) => diagnostic.code === "ImportCycle");
      assert(cycle, `ImportCycle diagnostic missing: ${JSON.stringify(diagnostics)}`);
      assert(cycle.range.start.line === 0, `ImportCycle diagnostic pointed at wrong line: ${JSON.stringify(cycle)}`);
      assert(cycle.range.start.character === 0, `ImportCycle diagnostic pointed at wrong character: ${JSON.stringify(cycle)}`);
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

function featureSource(title, color) {
  return `import std:prelude using *

fn themed!(theme: Theme) -> Placed<Text>
  return text!("typed", theme.text)
end

type LocalStyle {
  color: Color = c"${color}"
}

type Badge {
  label: String = "badge"
}

page feature
let heading = text!("${title}", TextStyle {} with {
  color = c"${color}"
})
end
`;
}

function typeDefinitionLocation(uri, text, keyword, name) {
  const needle = `${keyword} ${name}`;
  const lines = text.split("\n");
  const line = lines.findIndex((lineText) => lineText.trim() === `${needle} {`);
  assert(line >= 0, `fixture did not contain ${needle}`);
  const character = lines[line].indexOf(name);
  assert(character >= 0, `fixture did not contain ${name} on ${needle} line`);
  return { uri, line, character };
}

function randomizedSource(title, color) {
  return `import "./lib" using *

page random
let title = label!("${title}")
let colored = label!("colored")
let accent = c"${color}"
end
`;
}

function mixedHoleSource() {
  return `import

page mixed
let first =
let member = text!("body").
let call = text!(,)
let trailing = text!("body",)
end
`;
}

function assertDiagnosticAt(diagnostics, code, line, context) {
  assert(
    diagnostics.some((diagnostic) => diagnostic.code === code && diagnostic.range?.start?.line === line),
    `${context} did not include ${code} at line ${line}: ${JSON.stringify(diagnostics)}`,
  );
}

function assertUniqueDiagnosticLocations(diagnostics, context) {
  const seen = new Set();
  for (const diagnostic of diagnostics) {
    const key = `${diagnostic.code}:${diagnostic.range?.start?.line}:${diagnostic.range?.start?.character}`;
    assert(!seen.has(key), `${context} contained duplicate diagnostic ${key}: ${JSON.stringify(diagnostics)}`);
    seen.add(key);
  }
}

function completionPositionFor(source) {
  if (source.includes("let title = ")) return positionAfter(source, "let title = ");
  if (source.includes("let title =")) return positionAfter(source, "let title =");
  return { line: 0, character: 0 };
}

function makePrng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 0x100000000;
  };
}

async function configuredResponses({ cwd, fixture, source, completionPosition }) {
  const uri = pathToFileURL(fixture).toString();
  return withLspClient({ cwd }, async (client) => {
    await client.initialize();
    const diagnosticsPromise = client.waitForDiagnostics(uri);
    client.openDocument({ uri, text: source });
    const diagnostics = await diagnosticsPromise;
    const completion = await client.request("textDocument/completion", {
      textDocument: { uri },
      position: completionPosition,
    });
    return { diagnostics: diagnostics.params.diagnostics, completion };
  });
}
