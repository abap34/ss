#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../../../..",
);
const require = createRequire(import.meta.url);
const esbuild = require(
  path.join(root, "editor", "vscode", "node_modules", "esbuild"),
);
const mock = vscodeMock();
globalThis.__ssVscodeMock = mock;
const output = await esbuild.build({
  stdin: {
    contents: `export { EditorController } from './editor/vscode/src/editor/controller';
      export { EditHistory } from './editor/vscode/src/editor/history';
      export { setProjectSettingsProvider } from './editor/vscode/src/projectConfig';`,
    resolveDir: root,
    loader: "ts",
  },
  bundle: true,
  write: false,
  format: "esm",
  platform: "node",
  target: "node20",
  plugins: [{
    name: "mock-vscode",
    setup(build) {
      build.onResolve({ filter: /^vscode$/ }, () => ({
        path: "vscode",
        namespace: "ss-test",
      }));
      build.onLoad({ filter: /.*/, namespace: "ss-test" }, () => ({
        loader: "js",
        contents: `
          const mock = globalThis.__ssVscodeMock;
          export const workspace = mock.workspace;
          export const window = mock.window;
          export const Uri = mock.Uri;
          export const RelativePattern = mock.RelativePattern;
          export const WorkspaceEdit = mock.WorkspaceEdit;
          export const TextEdit = mock.TextEdit;
          export const Range = mock.Range;
          export const Selection = mock.Selection;
          export const CancellationTokenSource = mock.CancellationTokenSource;
          export const ViewColumn = mock.ViewColumn;
          export const TextEditorRevealType = mock.TextEditorRevealType;
          export const TabInputText = mock.TabInputText;
          export const TabInputTextDiff = mock.TabInputTextDiff;
        `,
      }));
    },
  }],
});
const source = output.outputFiles[0].text;
const { EditHistory, EditorController, setProjectSettingsProvider } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString("base64")}`
);

await testOpenResolvesConfiguredEntryWithoutSsDocument();
await testRevealSourceKeepsPreviewVisible();
await testDisposingSessionCancelsSourceEditRequest();
await testPendingOpenDoesNotSurviveDisposal();
await testOpeningManualPreviewBuildsInitialSnapshot();
await testDocumentMetadataDoesNotRebuildPreview();
await testDependencyChangesFollowAutomaticRefresh();
await testPreviewDiagnosticsPreserveEditorState();
await testManualPositionEditRequestsReconciliation();
await testNewSourceEditReschedulesReconciliation();
await testSourceEditsAreSerializedAcrossOperations();
await testSourceEditQueueContinuesAfterRejection();
await testSourceEditFailuresPreserveServerMessages();
await testShapeInsertionAndStyleRequests();
await testLineGeometryEditForwardsOrderedPagePoints();
await testShapeBoundsEditForwardsPageBounds();
await testComponentWidthEditReachesTheWebview();
await testComponentDeletionReachesTheWebview();
await testIconCatalogAndInsertionReachTheWebview();
await testImagePasteSavesAndInsertsImage();
await testResourceAcknowledgementsReachTheServer();
await testPresentationDefersUntilFirstSnapshot();
await testPageCodeLensOpensEntryAndRevealsFirstExpansion();
await testRestartDiscardsUnacknowledgedRequestsAndQueuedEdits();
await testRestartFailureIsVisibleAndRetryCanRebuild();
await testUndoAndRedoReplayCanvasEdits();
await testMoveAndItsCorrectionUndoTogether();
await testChangedDocumentLeavesSourceEditRetryable();
await testProblemSettingReachesTheWebview();
setProjectSettingsProvider(undefined);

async function testRevealSourceKeepsPreviewVisible() {
  await withManualSession(async ({ controller, session }) => {
    const entry = session.document.uri;
    const uri = mock.Uri.file(path.join(path.dirname(entry.fsPath), "chapter.ss"));
    const target = { uri, languageId: "ss-slide", getText: () => "日text", positionAt: character => ({ line: 0, character }) };
    mock.workspace.textDocuments.push(target);
    const tab = uri => Object.assign(new mock.TabInputText(), { uri });
    const group = (viewColumn, ...inputs) => {
      const tabs = inputs.map(input => ({ input }));
      return { viewColumn, tabs, activeTab: tabs[0] };
    };
    const preview = group(2, {}, tab(uri)); // The target can be hidden behind the WYSIWYG.
    const code = group(1, tab(entry));
    const other = group(3, tab(mock.Uri.file("/other.ss")));
    const msg = { type: "revealSource", path: uri.fsPath, start: 3, end: 7 };
    let shown;
    mock.window.showTextDocument = async (doc, options) => {
      assert.equal(doc, target);
      shown = options;
      return { revealRange(range) { assert.deepEqual(range.values.map(p => p.character), [1, 5]); } };
    };
    async function check(groups, visible, expected) {
      mock.window.tabGroups = { activeTabGroup: preview, all: groups };
      mock.window.visibleTextEditors = visible;
      shown = undefined;
      await controller.handleMessage(session, msg);
      assert.equal(shown?.viewColumn, expected);
      assert.equal(shown?.preserveFocus, false);
      assert.equal(shown?.preview, false);
    }
    try {
      session.panel.viewColumn = preview.viewColumn;
      await check([other, preview, code], [], 1);
      await check([code, preview, group(3, {}, tab(uri))], [], 3);
      await check([preview, other], [{ document: { languageId: "ss-slide" }, viewColumn: 3 }], 3);
      await check([preview], [], mock.ViewColumn.Beside);
      session.panel.viewColumn = undefined;
      await check([preview, code], [], 1);
    } finally {
      delete mock.window.showTextDocument;
      delete mock.window.tabGroups;
      delete mock.window.visibleTextEditors;
    }
  });
}

async function testPageCodeLensOpensEntryAndRevealsFirstExpansion() {
  const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-editor-page-reveal-"));
  try {
    const slide = path.join(fixture, "slide.ss");
    const included = path.join(fixture, "pages.ss");
    await writeFile(path.join(fixture, "ss.toml"), '[project]\nentry = "slide.ss"\n');
    await writeFile(slide, 'include "pages.ss"\n');
    await writeFile(included, 'page Demo\nstages s { first second }\nend\n');
    mock.reset();
    configureSettings(slide, true);
    const uri = mock.Uri.file(included);
    const document = { uri, languageId: "ss-slide", version: 7 };
    mock.workspace.textDocuments.push(document);
    let release;
    let stale = false;
    const client = {
      async sendRequest(method) {
        assert.equal(method, "ss/editorSnapshot");
        await new Promise((resolve) => { release = resolve; });
        return {
          ...editorSnapshot("page-reveal"),
          stale,
          source_paths: [slide, included],
          layout: { pages: [
            { id: 90, location: { path: slide, start: 0 } },
            { id: 40, location: { path: included, start: 0 } },
            { id: 12, location: { path: included, start: 0 } },
          ] },
        };
      },
      sendNotification() {},
    };
    const controller = new EditorController(
      { extensionUri: mock.Uri.file(fixture) },
      { appendLine() {} }, () => client, async () => {},
    );
    try {
      const target = { uri: uri.toString(), start: 0, version: 7 };
      await controller.revealPage(target);
      const session = controller.sessions.values().next().value;
      assert.equal(session.document.uri.fsPath, slide, "an included source must open its project entry");
      assert.equal(mock.panels.length, 1);
      assert.equal(mock.panels[0].showOptions.preserveFocus, true);
      assert(!session.panel.messages.some((message) => message.type === "revealPage"));
      await controller.handleMessage(session, { type: "ready" });
      await waitFor(() => release);
      assert(!session.panel.messages.some((message) => message.type === "revealPage"), "ready is earlier than the first snapshot");
      release();
      await waitFor(() => !session.requestRunning && session.snapshotId);
      const revealed = session.panel.messages.find((message) => message.type === "revealPage");
      assert.deepEqual(revealed, {
        type: "revealPage", snapshotId: "page-reveal", revision: session.serial, pageId: 40,
      }, "the first expanded page must win in document order");
      assert(session.panel.messages.findIndex((message) => message.type === "snapshot") <
        session.panel.messages.indexOf(revealed), "navigation must follow the snapshot");

      document.version = 8;
      session.panel.messages.length = 0;
      await controller.revealPage(target);
      assert(mock.warnings.includes("The source changed. Use the updated Jump to slide action."));
      assert(!session.pendingPageReveal, "an obsolete lens must not queue a jump");

      release = undefined;
      await controller.revealPage({ ...target, version: 8 });
      await waitFor(() => release);
      document.version = 9;
      release();
      await waitFor(() => !session.requestRunning);
      assert(!session.panel.messages.some((message) => message.type === "revealPage"), "editing during a build must cancel navigation");

      stale = true;
      release = undefined;
      await controller.revealPage({ ...target, version: 9 });
      await waitFor(() => release);
      release();
      await waitFor(() => !session.requestRunning);
      assert(!session.panel.messages.some((message) => message.type === "revealPage"), "a retained failed preview must not be navigated");
      assert(mock.warnings.includes("This page is not available in the current preview."));
      assert.equal(mock.panels.length, 1, "repeated jumps must reuse the existing preview");
    } finally {
      controller.dispose();
    }
  } finally {
    await rm(fixture, { recursive: true, force: true });
  }
}

async function testOpenResolvesConfiguredEntryWithoutSsDocument() {
  const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-editor-open-entry-"));
  try {
    const deck = path.join(fixture, "deck");
    const slide = path.join(deck, "slides.ss");
    await mkdir(deck);
    await writeFile(path.join(fixture, "ss.toml"), `[project]
entry = "deck/slides.ss"
`, "utf8");
    await writeFile(slide, "page demo\nend\n", "utf8");

    mock.reset();
    configureSettings(slide);
    mock.workspace.workspaceFolders.push({ uri: mock.Uri.file(fixture) });
    const controller = new EditorController(
      { extensionUri: mock.Uri.file(fixture) },
      { appendLine() {} },
      () => undefined,
      async () => {},
    );

    await controller.open(undefined);
    await waitFor(() => controller.sessions.size === 1);
    const session = controller.sessions.values().next().value;
    assert.equal(session.document.uri.fsPath, slide);
    assert.deepEqual(mock.openedDocuments, [slide]);
    assert.deepEqual(mock.warnings, []);
    assert.equal(mock.panels.length, 1);
    assert.match(mock.panels[0].title, /slides\.ss$/);
    controller.dispose();
  } finally {
    await rm(fixture, { recursive: true, force: true });
  }
}

async function testPresentationDefersUntilFirstSnapshot() {
  const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-editor-presentation-"));
  try {
    const slide = path.join(fixture, "slide.ss");
    await writeFile(path.join(fixture, "ss.toml"), `[project]
entry = "slide.ss"
`, "utf8");
    await writeFile(slide, "page demo\nend\n", "utf8");

    mock.reset();
    configureSettings(slide);
    const uri = mock.Uri.file(slide);
    const document = { uri, languageId: "ss-slide", version: 1 };
    mock.workspace.textDocuments.push(document);
    const requests = [];
    const client = {
      async sendRequest(method) {
        requests.push(method);
        if (method === "ss/editorSnapshot") return editorSnapshot("s1");
        throw new Error(`unexpected request ${method}`);
      },
      sendNotification() {},
    };
    const controller = new EditorController(
      { extensionUri: mock.Uri.file(fixture) },
      { appendLine() {} },
      () => client,
      async () => {},
    );

    await controller.presentation(document);
    assert.equal(mock.panels.length, 1, "starting a presentation did not open a webview panel");
    const session = controller.sessions.get(uri.toString());
    assert(session, "starting a presentation did not create a session");
    assert.equal(
      session.pendingPresentationStart,
      true,
      "a presentation requested before any snapshot exists should be deferred",
    );

    await controller.handleMessage(session, { type: "ready" });
    assert.equal(
      session.pendingPresentationStart,
      true,
      // "ready" fires well before the first build finishes; flushing here
      // would race an empty snapshot in the webview (the bug this guards).
      "\"ready\" alone must not flush a pending presentation start",
    );
    assert.equal(
      mock.panels[0].messages.some((message) => message.type === "startPresentation"),
      false,
      "startPresentation was sent before any snapshot reached the webview",
    );

    await waitFor(() => requests.includes("ss/editorSnapshot"));
    await waitFor(() =>
      mock.panels[0].messages.some((message) => message.type === "startPresentation")
    );
    assert.equal(session.pendingPresentationStart, false);
    const messages = mock.panels[0].messages;
    const snapshotIndex = messages.findIndex((message) => message.type === "snapshot");
    const startIndex = messages.findIndex((message) => message.type === "startPresentation");
    assert(snapshotIndex >= 0, "no snapshot was ever sent to the webview");
    assert(
      snapshotIndex < startIndex,
      "startPresentation was sent before the snapshot that makes it safe to act on",
    );

    await controller.presentation(document);
    assert.equal(
      mock.panels[0].messages.filter((message) => message.type === "startPresentation").length,
      2,
      "starting a presentation on an already-open session with a snapshot did not send startPresentation immediately",
    );
    controller.dispose();
  } finally {
    await rm(fixture, { recursive: true, force: true });
  }
}

async function testDisposingSessionCancelsSourceEditRequest() {
  const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-editor-dispose-"));
  try {
    const slide = path.join(fixture, "slide.ss");
    await writeFile(path.join(fixture, "ss.toml"), `[project]
entry = "slide.ss"
`, "utf8");
    await writeFile(slide, "page demo\nend\n", "utf8");

    mock.reset();
    configureSettings(slide);
    const uri = mock.Uri.file(slide);
    const document = { uri, languageId: "ss-slide", version: 1 };
    mock.workspace.textDocuments.push(document);
    let releaseRequest;
    let editToken;
    let applied = false;
    const response = new Promise((resolve) => {
      releaseRequest = resolve;
    });
    const client = {
      sendRequest(method, _params, token) {
        assert.equal(method, "ss/layoutEdit");
        editToken = token;
        return response;
      },
      sendNotification() {},
    };
    mock.workspace.applyEdit = async () => {
      applied = true;
      return true;
    };
    const controller = new EditorController(
      { extensionUri: mock.Uri.file(fixture) },
      { appendLine() {} },
      () => client,
      async () => {},
    );
    await controller.open(document);
    const session = controller.sessions.get(uri.toString());
    assert(session, "opening the editor did not create a disposable session");

    const edit = controller.handleMessage(session, translationMessage(50));
    await waitFor(() => editToken != null);
    session.panel.dispose();
    assert.equal(
      editToken.isCancellationRequested,
      true,
      "disposing the editor did not cancel its in-flight source edit",
    );
    releaseRequest(sourceEditResult(uri, "ignored after dispose"));
    await edit;
    assert.equal(applied, false, "a canceled source edit reached workspace.applyEdit");
    controller.dispose();
  } finally {
    await rm(fixture, { recursive: true, force: true });
  }
}

async function testOpeningManualPreviewBuildsInitialSnapshot() {
  await withManualSession(async ({ controller, session, requests, messages, change }) => {
    session.ready = false;
    session.snapshotId = undefined;
    await controller.handleMessage(session, { type: "ready" });
    await waitFor(() => requests.some((request) =>
      request.method === "ss/editorSnapshot"
    ));
    await waitFor(() => messages.some((message) => message.type === "snapshot"));
    assert.equal(
      messages.some((message) =>
        message.type === "buildStatus" && message.status === "manual"
      ),
      false,
      "opening a manual-refresh preview waited for a separate build command",
    );

    const initialBuildCount = requests.filter((request) =>
      request.method === "ss/editorSnapshot"
    ).length;
    change();
    await waitFor(() => messages.some((message) =>
      message.type === "buildStatus" && message.status === "manual"
    ));
    assert.equal(
      requests.filter((request) => request.method === "ss/editorSnapshot").length,
      initialBuildCount,
      "a later source edit ignored the manual-refresh setting",
    );
  });
}

async function testProblemSettingReachesTheWebview() {
  await withManualSession(async ({ controller, session, messages }) => {
    const settingsMessages = () => messages.filter((message) => message.type === "settings");
    session.ready = false;
    await controller.handleMessage(session, { type: "ready" });
    assert.deepEqual(settingsMessages(), [{ type: "settings", showProblems: false }],
      "the webview did not learn on ready that problem markers are off");

    const slide = session.document.uri.fsPath;
    setProjectSettingsProvider(async () => settingsResponse(slide, true, true));
    await controller.refreshAll(0);
    await waitFor(() => settingsMessages().length >= 2);
    assert.deepEqual(settingsMessages().at(-1), { type: "settings", showProblems: true },
      "a changed ss.toml did not turn problem markers on in an open editor");
  });
}

async function testDocumentMetadataDoesNotRebuildPreview() {
  await withManualSession(async ({ session, requests, messages, change }) => {
    for (const automatic of [false, true]) {
      session.settings = {
        ...session.settings,
        refresh_automatically: automatic,
      };
      const serial = session.serial;
      const messageCount = messages.length;
      mock.change(session.document, []);
      assert.equal(session.serial, serial, "a metadata event invalidated the preview");
      assert.equal(messages.length, messageCount, "a metadata event changed build status");
      assert.equal(session.timer, undefined, "a metadata event scheduled a build");
    }
    change();
    await waitFor(() => requests.some((request) => request.method === "ss/editorSnapshot"));
    await waitFor(() => messages.some((message) => message.type === "snapshot"));
    assert.equal(requests.length, 1, "a source edit did not build exactly once");
  });
}

async function testDependencyChangesFollowAutomaticRefresh() {
  for (const automatic of [false, true]) {
    await withManualSession(async ({ session, requests, messages }) => {
      session.settings = { ...session.settings, refresh_automatically: automatic };
      const dependency = {
        uri: mock.Uri.file(path.join(path.dirname(session.document.uri.fsPath), "part.ss")),
        languageId: "ss-slide",
        version: 1,
      };
      session.dependencyPaths.add(dependency.uri.fsPath);
      mock.change(dependency);
      if (automatic) {
        await waitFor(() => messages.some((message) => message.type === "snapshot"));
        assert.equal(requests.filter((request) => request.method === "ss/editorSnapshot").length, 1);
      } else {
        await waitFor(() => messages.some((message) =>
          message.type === "buildStatus" && message.status === "manual"
        ));
        assert.equal(requests.length, 0, "a dependency edit ignored the manual-refresh setting");
        assert.equal(session.timer, undefined, "a dependency edit scheduled an automatic build");
      }
    });
  }
}

async function testPreviewDiagnosticsPreserveEditorState() {
  await withManualSession(async ({ controller, session, requests, messages, outputLines }) => {
    const serial = session.serial;
    const sourceEditQueue = session.sourceEditQueue;
    const message = {
      type: "pdfPreviewError", snapshotId: "initial", message: "missing PDF display layer",
      diagnostics: { thumbnail: false, beforeMount: [{ annotationLayers: 1 }], atError: [{ annotationLayers: 0 }] },
    };
    await controller.handleMessage(session, message);
    assert.equal(session.serial, serial, "preview diagnostics invalidated the snapshot");
    assert.equal(session.sourceEditQueue, sourceEditQueue, "preview diagnostics entered the source edit queue");
    assert.equal(requests.length, 0, "preview diagnostics requested another build");
    assert.equal(messages.length, 0, "preview diagnostics changed the webview");
    assert.equal(outputLines.length, 1, "preview diagnostics were not logged exactly once");
    assert.deepEqual(JSON.parse(outputLines[0].slice(outputLines[0].indexOf("{"))), message,
      "preview diagnostics lost the original and failing PDF structures");
  });
}

async function testUndoAndRedoReplayCanvasEdits() {
  await withManualSession(async ({ controller, session, messages }) => {
    const original = "page demo\nend\n";
    const placed = "page demo\n~!~ item.left == page.left + 30\nend\n";
    let text = original;
    const document = session.document;
    document.getText = () => text;
    document.positionAt = (offset) => ({ offset });
    let edits = 0;
    mock.workspace.applyEdit = async (edit) => {
      edits += 1;
      if (edits === 1) {
        text = placed;
      } else {
        const [{ range, newText }] = edit.edits;
        const [start, end] = range.values;
        text = text.slice(0, start.offset) + newText + text.slice(end.offset);
      }
      document.version += 1;
      mock.change(document);
      return true;
    };
    const lastHistoryResult = () =>
      messages.filter((message) => message.type === "historyResult").at(-1);

    await controller.applyTranslation(session, translationMessage(1));
    assert.equal(text, placed);
    await controller.handleMessage(session, { type: "undo" });
    assert.equal(text, original, "undo did not restore the source");
    assert.deepEqual(lastHistoryResult(), { type: "historyResult", direction: "undo", status: "applied" });
    await controller.handleMessage(session, { type: "undo" });
    assert.deepEqual(lastHistoryResult(), { type: "historyResult", direction: "undo", status: "empty" });
    await controller.handleMessage(session, { type: "redo" });
    assert.equal(text, placed, "redo did not reapply the edit");

    // A change typed in the source ends the history instead of being undone.
    text = "page demo\ntyped\nend\n";
    await controller.handleMessage(session, { type: "undo" });
    assert.equal(text, "page demo\ntyped\nend\n", "undo overwrote a source change");
    assert.deepEqual(lastHistoryResult(), { type: "historyResult", direction: "undo", status: "diverged" });
  });
}

async function testMoveAndItsCorrectionUndoTogether() {
  await withManualSession(async ({ controller, session }) => {
    const original = "page demo\nend\n";
    let text = original;
    const document = session.document;
    document.getText = () => text;
    document.positionAt = (offset) => ({ offset });
    const revisions = ["page demo\n~ item.left == 30\nend\n", "page demo\n~ item.left == 45\nend\n"];
    mock.workspace.applyEdit = async (edit) => {
      if (revisions.length > 0) {
        text = revisions.shift();
      } else {
        const [{ range, newText }] = edit.edits;
        const [start, end] = range.values;
        text = text.slice(0, start.offset) + newText + text.slice(end.offset);
      }
      document.version += 1;
      mock.change(document);
      return true;
    };
    await controller.applyTranslation(session, { ...translationMessage(1), mode: "relative" });
    await controller.applyTranslation(session, { ...translationMessage(2), mode: "absolute" });
    await controller.handleMessage(session, { type: "undo" });
    assert.equal(text, original, "undo kept the first half of a corrected move");
  });
}

async function testChangedDocumentLeavesSourceEditRetryable() {
  await withManualSession(async ({ controller, session, messages }) => {
    session.sourceEditResponse = () => {
      throw Object.assign(new Error("content modified"), { code: -32801 });
    };
    await controller.applyTranslation(session, translationMessage(1));
    const result = messages.find((message) => message.type === "editResult" && message.requestId === 1);
    assert.equal(result?.status, "stale", "a superseded edit request was reported as a failure");
    assert.doesNotMatch(result.message, /content modified/);
  });
}

async function testManualPositionEditRequestsReconciliation() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.applyTranslation(session, translationMessage(1));
    await waitFor(() => requests.some((request) =>
      request.method === "ss/editorSnapshot"
    ));
    await waitFor(() => messages.some((message) => message.type === "snapshot"));
    assert.equal(
      requests.filter((request) => request.method === "ss/editorSnapshot").length,
      1,
      "a manual position edit did not request one authoritative snapshot",
    );
    assert.equal(
      session.editorReconciliationPending,
      false,
      "an accepted snapshot left position reconciliation pending",
    );
  });
}

async function testNewSourceEditReschedulesReconciliation() {
  let rejectFirstSnapshot;
  let snapshotCount = 0;
  await withManualSession(async ({ controller, session, requests, messages, change }) => {
    session.snapshotResponse = () => {
      snapshotCount += 1;
      if (snapshotCount === 1) {
        return new Promise((_resolve, reject) => {
          rejectFirstSnapshot = reject;
        });
      }
      return editorSnapshot(`snapshot-${snapshotCount}`);
    };

    await controller.applyTranslation(session, translationMessage(2));
    await waitFor(() => snapshotCount === 1);
    const manualCount = messages.filter((message) =>
      message.type === "buildStatus" && message.status === "manual"
    ).length;

    change();
    const firstSnapshotRequest = requests.find((request) =>
      request.method === "ss/editorSnapshot"
    );
    assert.equal(
      firstSnapshotRequest?.token?.isCancellationRequested,
      true,
      "a superseded position reconciliation was not canceled",
    );
    rejectFirstSnapshot({ code: -32800 });
    await waitFor(() => snapshotCount === 2);
    await waitFor(() => messages.some((message) =>
      message.type === "snapshot" && message.documentVersion === 3
    ));

    assert.equal(
      messages.filter((message) =>
        message.type === "buildStatus" && message.status === "manual"
      ).length,
      manualCount,
      "a newer source edit discarded an in-flight position reconciliation",
    );
    assert.equal(
      requests.filter((request) => request.method === "ss/editorSnapshot").length,
      2,
      "a canceled position reconciliation was not retried for the latest source",
    );
    assert.equal(session.editorReconciliationPending, false);
  });
}

async function testSourceEditsAreSerializedAcrossOperations() {
  await withManualSession(async ({
    controller,
    session,
    requests,
    messages,
  }) => {
    let releaseTranslation;
    const translationResponse = new Promise((resolve) => {
      releaseTranslation = resolve;
    });
    session.sourceEditResponse = (method) => {
      if (method === "ss/layoutEdit") return translationResponse;
      if (method === "ss/editShapeBounds") {
        return sourceEditResult(
          session.document.uri,
          "shape edit",
        );
      }
      return undefined;
    };
    const applied = [];
    mock.workspace.applyEdit = async (edit) => {
      applied.push(edit.edits[0].newText);
      session.document.version += 1;
      mock.change(session.document);
      return true;
    };

    const translation = controller.handleMessage(
      session,
      translationMessage(41),
    );
    await waitFor(() => requests.some((request) =>
      request.method === "ss/layoutEdit"
    ));
    const shape = controller.handleMessage(session, {
      type: "editShapeBounds",
      requestId: 42,
      snapshotId: "initial",
      nodeId: 8,
      pageId: 1,
      kind: "rectangle",
      bounds: { x: 60, y: 80, width: 220, height: 140 },
    });
    await Promise.resolve();
    assert.equal(
      requests.some((request) => request.method === "ss/editShapeBounds"),
      false,
      "a shape edit overtook an in-flight translation",
    );

    releaseTranslation(sourceEditResult(
      session.document.uri,
      "translation edit",
    ));
    await Promise.all([translation, shape]);

    assert.deepEqual(
      requests.filter((request) =>
        request.method === "ss/layoutEdit" ||
        request.method === "ss/editShapeBounds"
      ).map((request) => request.method),
      ["ss/layoutEdit", "ss/editShapeBounds"],
      "different source edit operations were requested out of order",
    );
    assert.deepEqual(
      applied,
      ["translation edit", "shape edit"],
      "different source edits were applied out of order",
    );
    assert.deepEqual(
      messages.filter((message) =>
        message.type === "editResult" ||
        message.type === "shapeEditResult"
      ).map((message) => message.requestId),
      [41, 42],
      "source edit results reached the webview out of order",
    );
    await waitFor(() => requests.some((request) =>
      request.method === "ss/editorSnapshot"
    ));
    await waitFor(() => messages.some((message) =>
      message.type === "snapshot"
    ));
  });
}

async function testSourceEditQueueContinuesAfterRejection() {
  await withManualSession(async ({
    controller,
    session,
    requests,
    messages,
  }) => {
    session.sourceEditResponse = (method) => {
      if (method === "ss/layoutEdit") {
        return {
          schema: 2,
          status: "rejected",
          message: "The first edit was rejected.",
        };
      }
      if (method === "ss/editShapeBounds") {
        return sourceEditResult(session.document.uri, "shape after rejection");
      }
      return undefined;
    };

    const first = controller.handleMessage(session, translationMessage(51));
    const second = controller.handleMessage(session, {
      type: "editShapeBounds",
      requestId: 52,
      snapshotId: "initial",
      nodeId: 8,
      pageId: 1,
      kind: "rectangle",
      bounds: { x: 80, y: 90, width: 240, height: 160 },
    });
    await Promise.all([first, second]);

    assert.deepEqual(
      requests.filter((request) =>
        request.method === "ss/layoutEdit" ||
        request.method === "ss/editShapeBounds"
      ).map((request) => request.method),
      ["ss/layoutEdit", "ss/editShapeBounds"],
      "a rejected edit stopped or reordered the source edit queue",
    );
    assert.deepEqual(
      messages.filter((message) =>
        message.type === "editResult" ||
        message.type === "shapeEditResult"
      ).map((message) => [message.requestId, message.status]),
      [[51, "rejected"], [52, "applied"]],
      "the edit after a rejection did not reach the webview",
    );
  });
}

async function testLineGeometryEditForwardsOrderedPagePoints() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.applyShapeEdit(session, {
      type: "editLineGeometry",
      requestId: 9,
      snapshotId: "initial",
      nodeId: 7,
      pageId: 1,
      start: { x: 410, y: 120 },
      end: { x: 90, y: 360 },
    });
    const request = requests.find((candidate) =>
      candidate.method === "ss/editLineGeometry"
    );
    assert.deepEqual(request?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      page_id: 1,
      node_id: 7,
      start: { x: 410, y: 120 },
      end: { x: 90, y: 360 },
    });
    assert(messages.some((message) =>
      message.type === "shapeEditResult" &&
      message.operation === "geometry" &&
      message.status === "applied"
    ), "an applied line geometry edit did not reach the webview");
  });
}

async function testShapeInsertionAndStyleRequests() {
  await withManualSession(async ({ controller, session, requests }) => {
    await controller.applyShapeEdit(session, {
      type: "insertShape",
      requestId: 7,
      snapshotId: "initial",
      pageId: 1,
      kind: "rectangle",
      bounds: { x: 40, y: 50, width: 180, height: 90 },
      fill: { enabled: true, color: "#334455", opacity: 0.8 },
      stroke: { enabled: true, color: "#112233", width: 2, style: "solid" },
    });
    await controller.applyShapeEdit(session, {
      type: "insertShape",
      requestId: 8,
      snapshotId: "initial",
      pageId: 1,
      kind: "elbow_line",
      start: { x: 80, y: 90 },
      end: { x: 260, y: 210 },
      arrowStart: false,
      arrowEnd: true,
      stroke: { enabled: true, color: "#556677", width: 3, style: "dashed" },
    });
    await controller.applyShapeEdit(session, {
      type: "editShapeStyle",
      requestId: 9,
      snapshotId: "initial",
      pageId: 1,
      nodeId: 5,
      kind: "circle",
      fill: { enabled: false, color: "#778899", opacity: 1 },
      stroke: { enabled: true, color: "#223344", width: 1, style: "dotted" },
    });
    await controller.applyShapeEdit(session, {
      type: "editShapeStyle",
      requestId: 10,
      snapshotId: "initial",
      pageId: 1,
      nodeId: 6,
      kind: "line",
      arrowStart: true,
      arrowEnd: false,
      stroke: { enabled: true, color: "#445566", width: 4, style: "solid" },
    });

    const shapeRequests = requests.filter((candidate) =>
      candidate.method === "ss/insertShape"
    );
    assert.deepEqual(shapeRequests.map((candidate) => candidate.params), [
      {
        textDocument: { uri: session.document.uri.toString() },
        snapshot_id: "initial",
        page_id: 1,
        kind: "rectangle",
        bounds: { x: 40, y: 50, width: 180, height: 90 },
        fill: { enabled: true, color: "#334455", opacity: 0.8 },
        stroke: { enabled: true, color: "#112233", width: 2, style: "solid" },
      },
      {
        textDocument: { uri: session.document.uri.toString() },
        snapshot_id: "initial",
        page_id: 1,
        kind: "elbow_line",
        start: { x: 80, y: 90 },
        end: { x: 260, y: 210 },
        arrow_start: false,
        arrow_end: true,
        stroke: { enabled: true, color: "#556677", width: 3, style: "dashed" },
      },
    ]);
    const styleRequests = requests.filter((candidate) =>
      candidate.method === "ss/shapeStyleEdit"
    );
    assert.deepEqual(styleRequests.map((candidate) => candidate.params), [
      {
        textDocument: { uri: session.document.uri.toString() },
        snapshot_id: "initial",
        page_id: 1,
        node_id: 5,
        fill: { enabled: false, color: "#778899", opacity: 1 },
        stroke: { enabled: true, color: "#223344", width: 1, style: "dotted" },
      },
      {
        textDocument: { uri: session.document.uri.toString() },
        snapshot_id: "initial",
        page_id: 1,
        node_id: 6,
        arrow_start: true,
        arrow_end: false,
        stroke: { enabled: true, color: "#445566", width: 4, style: "solid" },
      },
    ]);
  });
}

async function testSourceEditFailuresPreserveServerMessages() {
  await withManualSession(async ({ controller, session, messages }) => {
    session.sourceEditResponse = (method) => ({
      schema: 2,
      status: "rejected",
      message: `precise failure from ${method}`,
    });
    await controller.applyComponentDelete(session, {
      type: "deleteComponent",
      requestId: 31,
      snapshotId: "initial",
      nodeId: 5,
      pageId: 1,
    });
    await controller.applyComponentWidth(session, {
      type: "resizeComponentWidth",
      requestId: 32,
      snapshotId: "initial",
      nodeId: 5,
      pageId: 1,
      fromBounds: { x: 20, y: 30, width: 100, height: 40 },
      toBounds: { x: 20, y: 30, width: 120, height: 40 },
    });
    await controller.applyShapeEdit(session, {
      type: "editShapeBounds",
      requestId: 33,
      snapshotId: "initial",
      nodeId: 5,
      pageId: 1,
      kind: "rectangle",
      bounds: { x: 20, y: 30, width: 120, height: 40 },
    });
    await controller.applyIconInsert(session, {
      type: "insertIcon",
      requestId: 34,
      snapshotId: "initial",
      pageId: 1,
      source: "fa-solid:star",
      bounds: { x: 20, y: 30, width: 40, height: 40 },
      color: "#374151",
    });

    for (const [type, requestId, method] of [
      ["componentDeleteResult", 31, "ss/deleteComponent"],
      ["componentWidthEditResult", 32, "ss/layoutEdit"],
      ["shapeEditResult", 33, "ss/editShapeBounds"],
      ["iconEditResult", 34, "ss/insertIcon"],
    ]) {
      const result = messages.find((message) =>
        message.type === type && message.requestId === requestId
      );
      assert.equal(result?.status, "rejected");
      assert.equal(result?.message, `precise failure from ${method}`);
    }
  });
}

async function testShapeBoundsEditForwardsPageBounds() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.applyShapeEdit(session, {
      type: "editShapeBounds",
      requestId: 10,
      snapshotId: "initial",
      nodeId: 8,
      pageId: 1,
      kind: "speech_bubble",
      bounds: { x: 60, y: 80, width: 220, height: 140 },
    });
    const request = requests.find((candidate) =>
      candidate.method === "ss/editShapeBounds"
    );
    assert.deepEqual(request?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      page_id: 1,
      node_id: 8,
      bounds: { x: 60, y: 80, width: 220, height: 140 },
    });
    assert(messages.some((message) =>
      message.type === "shapeEditResult" &&
      message.operation === "resize" &&
      message.status === "applied"
    ), "an applied shape resize did not reach the webview");
  });
}

async function testComponentDeletionReachesTheWebview() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.applyComponentDelete(session, {
      type: "deleteComponent",
      requestId: 11,
      snapshotId: "initial",
      nodeId: 9,
      pageId: 1,
    });
    const request = requests.find((candidate) =>
      candidate.method === "ss/deleteComponent"
    );
    assert.deepEqual(request?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      node_id: 9,
      page_id: 1,
    });
    assert(messages.some((message) =>
      message.type === "componentDeleteResult" &&
      message.requestId === 11 && message.status === "applied"
    ), "an applied component deletion did not reach the webview");
    await waitFor(() => requests.some((candidate) =>
      candidate.method === "ss/editorSnapshot"
    ));
    await waitFor(() => messages.some((message) =>
      message.type === "snapshot"
    ));
    assert.equal(
      requests.filter((candidate) =>
        candidate.method === "ss/editorSnapshot"
      ).length,
      1,
      "a component deletion did not request one authoritative snapshot",
    );
  });
}

async function testComponentWidthEditReachesTheWebview() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.applyComponentWidth(session, {
      type: "resizeComponentWidth",
      requestId: 12,
      snapshotId: "initial",
      nodeId: 9,
      pageId: 1,
      fromBounds: { x: 80, y: 90, width: 180, height: 60 },
      toBounds: { x: 80, y: 90, width: 260, height: 60 },
    });
    const request = requests.find((candidate) =>
      candidate.method === "ss/layoutEdit" && candidate.params.mode === "width"
    );
    assert.deepEqual(request?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      node_id: 9,
      page_id: 1,
      mode: "width",
      from_bounds: { x: 80, y: 90, width: 180, height: 60 },
      to_bounds: { x: 80, y: 90, width: 260, height: 60 },
    });
    assert(messages.some((message) =>
      message.type === "componentWidthEditResult" &&
      message.requestId === 12 && message.status === "applied"
    ), "an applied component width edit did not reach the webview");
    await waitFor(() => requests.some((candidate) =>
      candidate.method === "ss/editorSnapshot"
    ));
    await waitFor(() => messages.some((message) =>
      message.type === "snapshot"
    ));
    assert.equal(
      requests.filter((candidate) =>
        candidate.method === "ss/editorSnapshot"
      ).length,
      1,
      "a component width edit did not request one authoritative snapshot",
    );
    assert.equal(
      session.editorReconciliationPending,
      false,
      "an accepted snapshot left component width reconciliation pending",
    );
  });
}

async function testIconCatalogAndInsertionReachTheWebview() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    await controller.queryIcons(session, {
      type: "queryIcons",
      requestId: 20,
      query: "star",
      style: "solid",
      category: "all",
      offset: 0,
    });
    const catalogRequest = requests.find((candidate) =>
      candidate.method === "ss/iconCatalog"
    );
    assert.deepEqual(catalogRequest?.params, {
      query: "star",
      style: "solid",
      category: "all",
      offset: 0,
    });
    assert(messages.some((message) =>
      message.type === "iconCatalog" && message.requestId === 20
    ), "the icon catalog did not reach the webview");

    await controller.applyIconInsert(session, {
      type: "insertIcon",
      requestId: 21,
      snapshotId: "initial",
      pageId: 1,
      source: "fa-solid:star",
      bounds: { x: 120, y: 140, width: 72, height: 72 },
      color: "#2563eb",
    });
    const insertion = requests.find((candidate) =>
      candidate.method === "ss/insertIcon"
    );
    assert.deepEqual(insertion?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      page_id: 1,
      source: "fa-solid:star",
      bounds: { x: 120, y: 140, width: 72, height: 72 },
      color: "#2563eb",
    });
    assert(messages.some((message) =>
      message.type === "iconEditResult" &&
      message.requestId === 21 && message.status === "applied"
    ), "the applied icon insertion did not reach the webview");
  });
}

async function testImagePasteSavesAndInsertsImage() {
  await withManualSession(async ({ fixture, controller, session, requests, messages }) => {
    const bytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);
    const paste = (requestId, mimeType = "image/png") => controller.savePastedImage(session, {
      type: "pasteImage",
      requestId,
      mimeType,
      data: bytes.toString("base64"),
    });
    const result = (requestId) => messages.find((message) =>
      message.type === "imagePasteResult" && message.requestId === requestId
    );

    await paste(40, "application/pdf");
    assert.equal(result(40)?.status, "failed");
    assert.equal(mock.inputBoxes.length, 0, "an unsupported type opened the path prompt");

    mock.inputBoxAnswer = undefined;
    await paste(41);
    assert.equal(result(41)?.status, "cancelled");
    const prompt = mock.inputBoxes.at(-1);
    assert.match(prompt.value, /^images\/slide-\d{8}-\d{6}\.png$/);
    assert.match(prompt.prompt, new RegExp(fixture.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")));
    assert.equal(await prompt.validateInput(""), "Enter a file path.");
    assert.match(await prompt.validateInput("/tmp/a.png"), /relative/);
    assert.match(await prompt.validateInput('a"b.png'), /quotes/);
    assert.match(await prompt.validateInput("images/"), /file name/);
    assert.equal(await prompt.validateInput("images/new"), undefined);

    mock.inputBoxAnswer = " images/pasted ";
    await paste(42);
    assert.deepEqual(result(42), {
      type: "imagePasteResult",
      requestId: 42,
      status: "saved",
      source: "images/pasted.png",
    });
    const saved = path.join(fixture, "images", "pasted.png");
    assert.deepEqual(await readFile(saved), bytes);
    assert.match(await mock.inputBoxes.at(-1).validateInput("images/pasted.png"), /already exists/);
    assert.match(await mock.inputBoxes.at(-1).validateInput("images/pasted"), /already exists/);

    await controller.applyImageInsert(session, {
      type: "insertImage",
      requestId: 43,
      snapshotId: "initial",
      pageId: 1,
      source: "images/pasted.png",
      bounds: { x: 256, y: 144, width: 768, height: 432 },
    });
    const insertion = requests.find((candidate) => candidate.method === "ss/insertImage");
    assert.deepEqual(insertion?.params, {
      textDocument: { uri: session.document.uri.toString() },
      snapshot_id: "initial",
      page_id: 1,
      source: "images/pasted.png",
      bounds: { x: 256, y: 144, width: 768, height: 432 },
    });
    const applied = messages.find((message) =>
      message.type === "imageEditResult" && message.requestId === 43
    );
    assert.equal(applied?.status, "applied");
    assert.equal(applied?.selection?.binding, "image_item");
    await stat(saved);

    // [editor.paste_image].path from ss.toml replaces the default suggestion.
    const slide = session.document.uri.fsPath;
    setProjectSettingsProvider(async () => {
      const response = settingsResponse(slide, true);
      return { ...response, settings: { ...response.settings, paste_image: { path: "assets/{datetime}/{stem}.{ext}" } } };
    });
    mock.inputBoxAnswer = undefined;
    await paste(44, "image/jpeg");
    assert.equal(result(44)?.status, "cancelled");
    const configured = mock.inputBoxes.at(-1);
    assert.match(configured.value, /^assets\/\d{8}-\d{6}\/slide\.jpg$/);
    assert.deepEqual(configured.valueSelection, [configured.value.lastIndexOf("/") + 1, configured.value.length - ".jpg".length]);
    configureSettings(slide, true);
  });
}

async function testRestartDiscardsUnacknowledgedRequestsAndQueuedEdits() {
  await withManualSession(async ({ controller, session, requests, messages }) => {
    let releaseSnapshot;
    await controller.handleMessage(session, { type: "restart" });
    assert.equal(session.restartCalls, 1);
    session.snapshotResponse = () => new Promise((resolve) => { releaseSnapshot = resolve; });
    const oldRefresh = controller.refresh(session, session.serial);
    await waitFor(() => session.requestRunning && releaseSnapshot != null);
    session.sourceEditResponse = () => new Promise(() => {});
    const oldEdit = controller.handleMessage(session, translationMessage(1));
    const queuedEdit = controller.handleMessage(session, translationMessage(2));
    await waitFor(() => requests.some((request) => request.method === "ss/layoutEdit"));
    const version = session.document.version;

    controller.serverRestarting();
    await Promise.all([oldRefresh, oldEdit, queuedEdit]);
    assert.equal(session.document.version, version, "restart applied an obsolete source edit");
    assert.equal(requests.filter((request) => request.method === "ss/layoutEdit").length, 1,
      "restart sent an edit queued for the old server");
    assert.equal(session.snapshotId, undefined);
    assert(messages.some((message) => message.type === "serverRestarting"));
    await controller.build(session.document);
    assert.equal(session.timer, undefined, "build ran while the server was restarting");

    session.sourceEditResponse = undefined;
    session.snapshotResponse = () => editorSnapshot("fresh");
    controller.serverRestarted();
    await waitFor(() => session.snapshotId === "fresh");
    const freshRequest = requests.filter((request) => request.method === "ss/editorSnapshot").at(-1);
    assert.equal(freshRequest.params.base_snapshot_id, "", "restart reused an old server snapshot");
    releaseSnapshot(editorSnapshot("obsolete"));
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(session.snapshotId, "fresh");
    assert(!messages.some((message) => message.snapshot?.snapshot_id === "obsolete"));
  });
}

async function testRestartFailureIsVisibleAndRetryCanRebuild() {
  await withManualSession(async ({ controller, session, messages }) => {
    controller.serverRestarting();
    controller.serverRestartFailed(new Error("spawn failed"));
    assert(messages.some((message) => message.type === "error" && /spawn failed/.test(message.message)));
    controller.serverRestarting();
    controller.serverRestarted();
    await waitFor(() => session.snapshotId === "reconciled");
  });
}

async function withManualSession(run) {
  const fixture = await mkdtemp(path.join(os.tmpdir(), "ss-editor-controller-"));
  try {
    const slide = path.join(fixture, "slide.ss");
    await writeFile(path.join(fixture, "ss.toml"), `[project]
entry = "slide.ss"

[editor.wysiwyg.refresh]
automatic = false
`, "utf8");
    await writeFile(slide, "page demo\nend\n", "utf8");

    mock.reset();
    configureSettings(slide, true);
    const uri = mock.Uri.file(slide);
    const document = { uri, languageId: "ss-slide", version: 1 };
    mock.workspace.textDocuments.push(document);
    const requests = [];
    const notifications = [];
    const messages = [];
    const outputLines = [];
    const session = {
      document,
      settings: settingsResponse(slide, true).settings.wysiwyg,
      panel: {
        active: true,
        webview: {
          options: {},
          asWebviewUri: (value) => value,
          postMessage: async (message) => {
            messages.push(structuredClone(message));
            return true;
          },
        },
        dispose() {},
      },
      ready: true,
      sourceEditQueue: Promise.resolve(),
      serial: 0,
      epoch: 0,
      requestRunning: false,
      refreshPending: false,
      editorReconciliationPending: false,
      disposed: false,
      dependencyPaths: new Set([path.resolve(slide)]),
      history: new EditHistory(),
      snapshotId: "initial",
      snapshotResponse: () => editorSnapshot("reconciled"),
    };
    const client = {
      async sendRequest(method, params, token) {
        requests.push({ method, params, token });
        const sourceEditResponse = session.sourceEditResponse?.(method, params);
        if (sourceEditResponse) return sourceEditResponse;
        if (method === "ss/layoutEdit" || method === "ss/insertShape" ||
            method === "ss/shapeStyleEdit" ||
            method === "ss/editLineGeometry" ||
            method === "ss/editShapeBounds" || method === "ss/deleteComponent") {
          return {
            schema: 2,
            status: "ok",
            workspace_edit: {
              changes: {
                [uri.toString()]: [{
                  range: {
                    start: { line: 0, character: 0 },
                    end: { line: 0, character: 0 },
                  },
                  newText: "",
                }],
              },
            },
          };
        }
        if (method === "ss/iconCatalog") {
          return {
            schema: 1,
            collection: "fontawesome-free",
            version: "7.2.0",
            query: params.query,
            style: params.style,
            category: params.category,
            offset: params.offset,
            total_available: 2141,
            total_matches: 1,
            has_more: false,
            categories: [{ id: "shapes", label: "Shapes" }],
            icons: [{
              id: "fa-solid:star",
              name: "star",
              style: "solid",
              svg: "<svg></svg>",
            }],
          };
        }
        if (method === "ss/insertIcon" || method === "ss/insertImage") {
          return {
            schema: 2,
            status: "ok",
            workspace_edit: {
              changes: {
                [uri.toString()]: [{
                  range: {
                    start: { line: 0, character: 0 },
                    end: { line: 0, character: 0 },
                  },
                  newText: "",
                }],
              },
            },
            selection: {
              path: slide,
              page_id: params.page_id,
              binding: method === "ss/insertImage" ? "image_item" : "icon_item",
            },
          };
        }
        if (method === "ss/editorSnapshot") return session.snapshotResponse();
        throw new Error(`unexpected request ${method}`);
      },
      sendNotification(method, params) { notifications.push({ method, params }); },
    };
    const controller = new EditorController(
      { extensionUri: mock.Uri.file(fixture) },
      { appendLine(line) { outputLines.push(line); } },
      () => client,
      async () => { session.restartCalls = (session.restartCalls ?? 0) + 1; },
    );
    controller.sessions.set(uri.toString(), session);
    mock.workspace.applyEdit = async () => {
      document.version += 1;
      mock.change(document);
      return true;
    };

    await run({
      fixture,
      controller,
      session,
      requests,
      messages,
      notifications,
      outputLines,
      change() {
        document.version += 1;
        mock.change(document);
      },
    });
    controller.dispose();
  } finally {
    await rm(fixture, { recursive: true, force: true });
  }
}

async function testResourceAcknowledgementsReachTheServer() {
  await withManualSession(async ({ controller, session, requests, notifications }) => {
    const message = {
      type: "snapshotResources",
      observedSnapshotId: "deferred",
      retainedSnapshotIds: ["initial", "deferred"],
    };
    await controller.handleMessage(session, message);
    assert.deepEqual(notifications, [{
      method: "ss/editorResources",
      params: {
        textDocument: { uri: session.document.uri.toString() },
        observed_snapshot_id: "deferred",
        retained_snapshot_ids: ["initial", "deferred"],
      },
    }]);
    assert.equal(requests.length, 0);
    session.disposed = true;
    await controller.handleMessage(session, message);
    assert.equal(notifications.length, 1);
  });
}

function translationMessage(requestId) {
  return {
    type: "translate",
    requestId,
    snapshotId: "initial",
    nodeId: 7,
    pageId: 1,
    mode: "absolute",
    fromBounds: { x: 10, y: 10, width: 20, height: 20 },
    toBounds: { x: 30, y: 40, width: 20, height: 20 },
  };
}

function sourceEditResult(uri, newText) {
  return {
    schema: 2,
    status: "ok",
    workspace_edit: {
      changes: {
        [uri.toString()]: [{
          range: {
            start: { line: 0, character: 0 },
            end: { line: 0, character: 0 },
          },
          newText,
        }],
      },
    },
  };
}

function editorSnapshot(snapshotId) {
  return {
    snapshot_id: snapshotId,
    source_paths: [],
    display: {
      schema: 3,
      kind: "translation_patch",
      base_snapshot_id: "initial",
      translations: [],
    },
  };
}

async function waitFor(predicate) {
  const deadline = Date.now() + 2_000;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error("timed out waiting for controller state");
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

function vscodeMock() {
  const changeListeners = [];
  const workspaceListeners = new Set();
  const disposables = [];
  const openedDocuments = [];
  const panels = [];
  const warnings = [];
  class Uri {
    constructor(value) {
      this.scheme = "file";
      this.fsPath = path.resolve(value);
    }
    static file(value) {
      return new Uri(value);
    }
    static parse(value) {
      return new Uri(fileURLToPath(value));
    }
    static joinPath(base, ...parts) {
      return new Uri(path.join(base.fsPath, ...parts));
    }
    toString() {
      return pathToFileURL(this.fsPath).toString();
    }
  }
  class WorkspaceEdit {
    set(uri, edits) {
      this.uri = uri;
      this.edits = edits;
    }
  }
  class Range {
    constructor(...values) {
      this.values = values;
    }
  }
  class CancellationTokenSource {
    constructor() {
      this.listeners = new Set();
      this.token = {
        isCancellationRequested: false,
        onCancellationRequested: (listener) => {
          this.listeners.add(listener);
          return { dispose: () => this.listeners.delete(listener) };
        },
      };
    }
    cancel() {
      this.token.isCancellationRequested = true;
      for (const listener of this.listeners) listener();
    }
    dispose() {}
  }
  class TabInputText {}
  class TabInputTextDiff {}
  const disposable = () => {
    const value = { dispose() {} };
    disposables.push(value);
    return value;
  };
  const watcher = () => ({
    dispose() {},
    onDidChange: () => disposable(),
    onDidCreate: () => disposable(),
    onDidDelete: () => disposable(),
  });
  const workspace = {
    textDocuments: [],
    workspaceFolders: [],
    applyEdit: async () => true,
    async openTextDocument(uri) {
      openedDocuments.push(uri.fsPath);
      const existing = this.textDocuments.find((document) => document.uri.toString() === uri.toString());
      if (existing) return existing;
      const document = {
        uri,
        languageId: path.extname(uri.fsPath) === ".ss" ? "ss-slide" : "plaintext",
        version: 1,
      };
      this.textDocuments.push(document);
      return document;
    },
    onDidChangeTextDocument(listener) {
      changeListeners.push(listener);
      return disposable();
    },
    onDidChangeWorkspaceFolders(listener) {
      workspaceListeners.add(listener);
      return { dispose: () => workspaceListeners.delete(listener) };
    },
    createFileSystemWatcher: watcher,
    getWorkspaceFolder: () => undefined,
  };
  const inputBoxes = [];
  const fsApi = {
    async stat(uri) { return stat(uri.fsPath); },
    async createDirectory(uri) { await mkdir(uri.fsPath, { recursive: true }); },
    async writeFile(uri, data) { await writeFile(uri.fsPath, data); },
  };
  workspace.fs = fsApi;
  const window = {
    async showInputBox(options) {
      inputBoxes.push(options);
      const answer = mockApi.inputBoxAnswer;
      return typeof answer === "function" ? answer(options) : answer;
    },
    async showWarningMessage(message) {
      warnings.push(message);
      return undefined;
    },
    createWebviewPanel(_viewType, title, showOptions) {
      let disposeListener = null;
      const panel = {
        title,
        showOptions,
        active: true,
        messages: [],
        webview: {
          options: {},
          cspSource: "test-webview",
          html: "",
          asWebviewUri: (value) => value,
          postMessage: async (message) => {
            panel.messages.push(message);
            return true;
          },
          onDidReceiveMessage: () => disposable(),
        },
        onDidDispose: (listener) => {
          disposeListener = listener;
          return disposable();
        },
        reveal() {},
        dispose() {
          const listener = disposeListener;
          disposeListener = null;
          listener?.();
        },
      };
      panels.push(panel);
      return panel;
    },
  };
  const mockApi = {
    inputBoxes,
    inputBoxAnswer: undefined,
    workspace,
    window,
    Uri,
    RelativePattern: class {
      constructor(baseUri, pattern) { this.baseUri = baseUri; this.pattern = pattern; }
    },
    WorkspaceEdit,
    TextEdit: { replace: (range, newText) => ({ range, newText }) },
    Range,
    Selection: class {},
    CancellationTokenSource,
    ViewColumn: { Beside: -2 },
    TextEditorRevealType: { InCenterIfOutsideViewport: 0 },
    TabInputText,
    TabInputTextDiff,
    openedDocuments,
    panels,
    warnings,
    change(document, contentChanges = [{ text: "updated" }]) {
      for (const listener of changeListeners) listener({ document, contentChanges });
    },
    reset() {
      workspace.textDocuments.length = 0;
      workspace.workspaceFolders.length = 0;
      changeListeners.length = 0;
      disposables.length = 0;
      openedDocuments.length = 0;
      panels.length = 0;
      warnings.length = 0;
      inputBoxes.length = 0;
      mockApi.inputBoxAnswer = undefined;
      for (const listener of [...workspaceListeners]) listener({ added: [], removed: [] });
    },
  };
  return mockApi;
}

function configureSettings(entryPath, manual = false) {
  setProjectSettingsProvider(async () => settingsResponse(entryPath, manual));
}

function settingsResponse(entryPath, manual = false, showProblems = false) {
  return {
    schema: 2,
    kind: "ss-project-settings",
    entry_path: entryPath,
    settings: {
      lsp: { enabled: true },
      wysiwyg: { enabled: true, refresh_automatically: !manual, show_problems: showProblems },
      page_guide: { enabled: true },
    },
  };
}

async function testPendingOpenDoesNotSurviveDisposal() {
  mock.reset();
  let release;
  const entryPath = path.join(os.tmpdir(), "ss-pending-settings", "slide.ss");
  setProjectSettingsProvider(() => new Promise((resolve) => { release = resolve; }));
  const controller = new EditorController(
    { extensionUri: mock.Uri.file(os.tmpdir()) },
    { appendLine() {} },
    () => undefined,
    async () => {},
  );
  const pending = controller.open({ uri: mock.Uri.file(entryPath), languageId: "ss-slide", version: 1 });
  controller.dispose();
  release(settingsResponse(entryPath));
  await pending;
  assert.equal(controller.sessions.size, 0);
  assert.equal(mock.panels.length, 0, "late settings created a panel after controller disposal");
  setProjectSettingsProvider(undefined);
}
