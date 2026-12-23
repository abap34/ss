#!/usr/bin/env node
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { assert, withLspClient } from "../../harness.mjs";
import {
  applyProtocolEdits,
  assertBounds,
  editingTarget,
  editorSnapshot,
  previewBounds,
  requestEdit,
} from "../support.mjs";

const fixtureRoot = path.resolve("tests/fixtures/runtime/editor/relations");

await testInheritedRelativeEditAddsCallerUpdates();
await testSymbolicRelativeEditKeepsExpressions();
await testSymbolicRelativeEditPreservesComments();
await testRelativeEditsCompleteMovedAxes();
await testMovesOfFillingTextLandWhereDropped();

async function testInheritedRelativeEditAddsCallerUpdates() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-relative-inherited-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = await readFile(path.join(fixtureRoot, "inherited", "slide.ss"), "utf8");
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      let diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "inherited relative fixture produced diagnostics",
      );

      const snapshot = await editorSnapshot(client, uri);
      const target = editingTarget(snapshot, "item");
      const fromBounds = previewBounds(snapshot, target.node_id);
      const toBounds = {
        ...fromBounds,
        x: fromBounds.x + 28,
        y: fromBounds.y + 24,
      };
      const edit = await requestEdit(
        client,
        uri,
        snapshot,
        target,
        fromBounds,
        toBounds,
        "relative",
        target.page_id,
      );
      assert(
        edit.status === "ok",
        `inherited relative edit was rejected: ${JSON.stringify(edit)}`,
      );
      const updated = applyProtocolEdits(
        source,
        edit.workspace_edit?.changes?.[uri] ?? [],
      );
      assert(
        updated.includes("~ result.left == guide.right + left_offset") &&
          updated.includes("~ result.top == guide.bottom - 24"),
        `inherited constraints were modified: ${updated}`,
      );
      assert(
        updated.includes("~!~ item.left == guide.right + 100") &&
          updated.includes("~!~ item.top == guide.bottom - 48"),
        `caller updates were not appended: ${updated}`,
      );

      diagnosticsPromise = client.waitForDiagnostics(uri);
      client.changeDocument({ uri, version: 2, text: updated });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "inherited relative edit produced diagnostics",
      );
      const after = await editorSnapshot(client, uri);
      assertBounds(
        previewBounds(after, editingTarget(after, "item").node_id),
        toBounds.x,
        toBounds.y,
        "inherited relative edit",
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testSymbolicRelativeEditKeepsExpressions() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-relative-symbolic-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = await readFile(path.join(fixtureRoot, "symbolic", "slide.ss"), "utf8");
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      let diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "symbolic relative fixture produced diagnostics",
      );

      const snapshot = await editorSnapshot(client, uri);
      const target = editingTarget(snapshot, "item");
      const fromBounds = previewBounds(snapshot, target.node_id);
      const toBounds = {
        ...fromBounds,
        x: fromBounds.x + 35,
        y: fromBounds.y + 25,
      };
      const firstEdit = await requestEdit(
        client,
        uri,
        snapshot,
        target,
        fromBounds,
        toBounds,
        "relative",
        target.page_id,
      );
      assert(
        firstEdit.status === "ok",
        `symbolic relative edit was rejected: ${JSON.stringify(firstEdit)}`,
      );
      let updated = applyProtocolEdits(
        source,
        firstEdit.workspace_edit?.changes?.[uri] ?? [],
      );
      assert(
        updated.includes("~ item.center_x == guide.right + (horizontal_gap) + 35") &&
          updated.includes("~ item.bottom == guide.top + (-(vertical_gap)) - 25"),
        `symbolic offsets were not preserved: ${updated}`,
      );

      diagnosticsPromise = client.waitForDiagnostics(uri);
      client.changeDocument({ uri, version: 2, text: updated });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "symbolic relative edit produced diagnostics",
      );
      const afterFirst = await editorSnapshot(client, uri);
      const afterFirstTarget = editingTarget(afterFirst, "item");
      const afterFirstBounds = previewBounds(afterFirst, afterFirstTarget.node_id);
      assertBounds(afterFirstBounds, toBounds.x, toBounds.y, "symbolic relative edit");

      const secondBounds = {
        ...afterFirstBounds,
        x: afterFirstBounds.x + 5,
        y: afterFirstBounds.y + 5,
      };
      const secondEdit = await requestEdit(
        client,
        uri,
        afterFirst,
        afterFirstTarget,
        afterFirstBounds,
        secondBounds,
        "relative",
        afterFirstTarget.page_id,
      );
      assert(
        secondEdit.status === "ok",
        `repeated symbolic relative edit was rejected: ${JSON.stringify(secondEdit)}`,
      );
      updated = applyProtocolEdits(
        updated,
        secondEdit.workspace_edit?.changes?.[uri] ?? [],
      );
      assert(
        updated.includes("~ item.center_x == guide.right + (horizontal_gap) + 40") &&
          updated.includes("~ item.bottom == guide.top + (-(vertical_gap)) - 30") &&
          !updated.includes("((horizontal_gap))"),
        `repeated symbolic edit accumulated malformed expressions: ${updated}`,
      );

      diagnosticsPromise = client.waitForDiagnostics(uri);
      client.changeDocument({ uri, version: 3, text: updated });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "repeated symbolic relative edit produced diagnostics",
      );
      const afterSecond = await editorSnapshot(client, uri);
      assertBounds(
        previewBounds(afterSecond, editingTarget(afterSecond, "item").node_id),
        secondBounds.x,
        secondBounds.y,
        "repeated symbolic relative edit",
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testSymbolicRelativeEditPreservesComments() {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-relative-commented-"));
  try {
    const slide = path.join(project, "slide.ss");
    const uri = pathToFileURL(slide).toString();
    const source = await readFile(path.join(fixtureRoot, "commented", "slide.ss"), "utf8");
    await writeFile(slide, source, "utf8");

    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      const diagnosticsPromise = client.waitForDiagnostics(uri);
      client.openDocument({ uri, text: source });
      assert(
        (await diagnosticsPromise).params.diagnostics.length === 0,
        "commented relative fixture produced diagnostics",
      );

      const snapshot = await editorSnapshot(client, uri);
      const target = editingTarget(snapshot, "item");
      const fromBounds = previewBounds(snapshot, target.node_id);
      const toBounds = { ...fromBounds, x: fromBounds.x + 15, y: fromBounds.y + 10 };
      const result = await requestEdit(
        client,
        uri,
        snapshot,
        target,
        fromBounds,
        toBounds,
        "relative",
        target.page_id,
      );
      assert(result.status === "ok", `commented relative edit was rejected: ${JSON.stringify(result)}`);
      const updated = applyProtocolEdits(source, result.workspace_edit?.changes?.[uri] ?? []);
      assert(
        updated.includes("~ item.left == guide.right + (horizontal_gap) + 15 ;; Keep horizontal context.") &&
          updated.includes("~ item.bottom == guide.top + (-(vertical_gap)) - 10 ;; Keep vertical context."),
        `relation comments were not preserved: ${updated}`,
      );
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testRelativeEditsCompleteMovedAxes() {
  const cases = [
    {
      name: "horizontal-only",
      body: '~ item.left == guide.right + 32',
      dx: 25, dy: 0,
      verify: (updated) => {
        assert(updated.includes("~ item.left == guide.right + 57"), updated);
        assert(!updated.includes("~!~"), `unchanged vertical axis was pinned: ${updated}`);
      },
    },
    {
      name: "vertical-only",
      body: '~ item.top == guide.bottom - 32',
      dx: 0, dy: 25,
      verify: (updated) => {
        assert(updated.includes("~ item.top == guide.bottom - 57"), updated);
        assert(!updated.includes("~!~"), `unchanged horizontal axis was pinned: ${updated}`);
      },
    },
    { name: "horizontal-and-automatic", body: '~ item.left == guide.right + 32' },
    { name: "vertical-and-automatic", body: '~ item.top == guide.bottom - 32' },
    { name: "automatic", body: '' },
    {
      name: "anonymous-reference",
      body: '',
      guide: 'text!("Guide", TextStyle {} with { wrap = WrapMode.off })',
      verify: (updated) => assert(updated.includes("~!~ item.top == page.top"), updated),
    },
    ...["||", "|=|", "//", "/=/"].flatMap((operator) => [
      { name: `composition-right-${operator}`, composition: operator, body: '', fixGuide: false },
      { name: `composition-left-${operator}`, composition: operator, reverse: true, body: '', fixGuide: false },
    ]),
    {
      name: "image-reference",
      body: '~ guide.left == page.left + 100\n~ guide.top == page.top - 180\n~ item.left == guide.right + 32\n~ item.top == guide.top',
      item: 'let item = image!("figure.svg", ImageStyle {} with { scale = 0.9 })',
      guide: 'let guide = text!("A sufficiently wide guide for this image", TextStyle {} with { wrap = WrapMode.off })',
      header: 'heading! "Monte Carlo"',
      policy: 'hflow(HorizontalFlow.center)',
      fixGuide: false,
    },
    {
      name: "centered-reference-chain",
      body: 'let bridge = text!("Bridge", TextStyle {} with { wrap = WrapMode.off })\n~ bridge.left == guide.right + 24\n~ bridge.top == guide.top\n~ item.left == bridge.right + 32\n~ item.top == bridge.top',
      policy: 'hflow(HorizontalFlow.center)',
      fixGuide: false,
    },
    {
      name: "center-alignment",
      body: '',
      composition: "||",
      fixGuide: false,
      policy: 'vflow(VerticalFlow.center)',
    },
  ];
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-relative-axes-"));
  try {
    await writeFile(path.join(project, "figure.svg"), '<svg xmlns="http://www.w3.org/2000/svg" width="256" height="256"><circle cx="128" cy="128" r="100"/></svg>');
    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      for (const [index, scenario] of cases.entries()) {
        const slide = path.join(project, `axes-${index}.ss`);
        const uri = pathToFileURL(slide).toString();
        const source = `page demo
${scenario.policy ?? "vflow(VerticalFlow.top)"}
${scenario.header ?? ""}
${scenario.composition ? `let pair = place!(text("${scenario.reverse ? "Move me" : "Guide"}", TextStyle {} with { wrap = WrapMode.off }) ${scenario.composition} text("${scenario.reverse ? "Guide" : "Move me"}", TextStyle {} with { wrap = WrapMode.off }))
let ${scenario.reverse ? "item" : "guide"} = first(select<Text>(pair))
let ${scenario.reverse ? "guide" : "item"} = first(select<Text>(pair) - selection(${scenario.reverse ? "item" : "guide"}))` : `${scenario.guide ?? 'let guide = text!("Guide", TextStyle {} with { wrap = WrapMode.off })'}
${scenario.item ?? 'let item = text!("Move me", TextStyle {} with { wrap = WrapMode.off })'}`}
${scenario.fixGuide === false || scenario.guide ? "" : `~ guide.left == page.left + ${scenario.guideLeft ?? 100}\n~ guide.top == page.top - 100`}
${scenario.body}
end
`;
        await writeFile(slide, source, "utf8");
        let diagnostics = client.waitForDiagnostics(uri);
        client.openDocument({ uri, text: source });
        const initialProblems = (await diagnostics).params.diagnostics;
        assert(initialProblems.length === 0, `${scenario.name}: initial diagnostics ${JSON.stringify(initialProblems)}`);
        let snapshot = await editorSnapshot(client, uri);
        let updated = source;
        const guideBefore = scenario.name === "image-reference" || scenario.name === "centered-reference-chain"
          ? previewBounds(snapshot, editingTarget(snapshot, "guide").node_id)
          : null;
        for (let step = 0; step < 3; step += 1) {
          const target = editingTarget(snapshot, "item");
          const from = previewBounds(snapshot, target.node_id);
          const to = { ...from, x: from.x + (scenario.dx ?? 25), y: from.y + (scenario.dy ?? 20) };
          const edit = await requestEdit(client, uri, snapshot, target, from, to, "relative", target.page_id);
          assert(edit.status === "ok", `${scenario.name}: ${JSON.stringify(edit)}`);
          updated = applyProtocolEdits(updated, edit.workspace_edit?.changes?.[uri] ?? []);
          if (step === 0) scenario.verify?.(updated);
          diagnostics = client.waitForDiagnostics(uri);
          client.changeDocument({ uri, version: step + 2, text: updated });
          const problems = (await diagnostics).params.diagnostics;
          assert(problems.length === 0, `${scenario.name}: ${JSON.stringify(problems)}\n${updated}`);
          snapshot = await editorSnapshot(client, uri);
          assertBounds(previewBounds(snapshot, editingTarget(snapshot, "item").node_id), to.x, to.y, `${scenario.name} step ${step}\n${updated}`);
          if (guideBefore) assertBounds(previewBounds(snapshot, editingTarget(snapshot, "guide").node_id), guideBefore.x, guideBefore.y, `${scenario.name}: reference moved`);
        }
      }
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

// Text without a width fills the space its position leaves inside the margins,
// so a horizontal move changes its width and may wrap it again. It must land
// where it was dropped all the same, with a fixed width where that takes one.
async function testMovesOfFillingTextLandWhereDropped() {
  const long = "A paragraph that is long enough to fill several lines of the page, so that any change of its width moves words between the lines and changes how tall it is. ".repeat(2).trim();
  const topLeft = "~ item.left == page.left + 120\n~ item.top == page.top - 200";
  const both = ["relative", "absolute"];
  // `held`: the modes that fix the width.
  const cases = [
    { name: "left", text: long, body: topLeft, dx: 300, held: [] },
    { name: "left-outward", text: long, body: topLeft, dx: -60, held: [] },
    { name: "left-to-the-edge", text: long, body: topLeft, dx: 900, held: both },
    { name: "left-bottom", text: long, body: "~ item.left == page.left + 120\n~ item.bottom == page.bottom + 200", dx: 300, held: ["relative"] },
    { name: "center", text: long, body: "~ item.center_x == page.center_x\n~ item.center_y == page.center_y", dx: 300, held: ["relative"] },
    { name: "right", text: long, body: "~ item.right == page.right - 120\n~ item.bottom == page.bottom + 100", dx: 40, held: ["relative"] },
    { name: "right-of-neighbor", text: long, body: "~ guide.left == page.left + 200\n~ guide.top == page.top - 600\n~ guide.width == 900\n~ item.right == guide.right\n~ item.bottom == guide.top + 20", dx: -70, held: ["relative"] },
    { name: "automatic-row", text: long, flow: "vflow(VerticalFlow.center)", body: "", dx: 300, dy: 0, held: ["relative"] },
    { name: "vertical", text: long, body: topLeft, dx: 0, held: [] },
    { name: "centered-text", text: "Centered", style: ", TextStyle {} with { align = Align.center }", body: topLeft, dx: 200, held: both },
    { name: "short", text: "Short", body: topLeft, dx: 40, held: [] },
    { name: "short-at-the-edge", text: "Short", body: "~ item.left == page.left + 800\n~ item.top == page.top - 200", dx: 420, held: both },
  ];
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-filling-text-"));
  try {
    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      for (const mode of both) for (const scenario of cases) {
        const label = `${mode} ${scenario.name}`;
        const slide = path.join(project, `${mode}-${scenario.name}.ss`);
        const uri = pathToFileURL(slide).toString();
        const source = `page demo\n${scenario.flow ?? "vflow(VerticalFlow.top)"}\nlet guide = text!("Guide")\nlet item = text!("${scenario.text}"${scenario.style ?? ""})\n${scenario.body}\nend\n`;
        await writeFile(slide, source, "utf8");
        client.openDocument({ uri, text: source });
        let snapshot = await editorSnapshot(client, uri);
        let updated = source;
        const held = scenario.held.includes(mode);
        // The second move starts from what the first one wrote.
        for (const [step, dx] of [scenario.dx, scenario.dx / 10].entries()) {
          const target = editingTarget(snapshot, "item");
          const from = previewBounds(snapshot, target.node_id);
          const to = { ...from, x: from.x + dx, y: from.y + (scenario.dy ?? 15) };
          const edit = await requestEdit(client, uri, snapshot, target, from, to, mode, target.page_id);
          assert(edit.status === "ok", `${label}: ${JSON.stringify(edit)}`);
          updated = applyProtocolEdits(updated, edit.workspace_edit?.changes?.[uri] ?? []);
          client.changeDocument({ uri, version: step + 2, text: updated });
          snapshot = await editorSnapshot(client, uri);
          const moved = previewBounds(snapshot, editingTarget(snapshot, "item").node_id);
          assertBounds(moved, to.x, to.y, `${label} step ${step}\n${updated}`);
          assert(!held || (Math.abs(moved.width - from.width) < 0.1 && Math.abs(moved.height - from.height) < 0.1),
            `${label} step ${step} changed its size\n${updated}`);
        }
        assert(updated.split("~!~ item.width == ").length === (held ? 2 : 1), `${label} wrote unexpected widths\n${updated}`);
      }
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}
