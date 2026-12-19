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
await testAlignEditsWriteSnapsAsRelations();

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

async function testAlignEditsWriteSnapsAsRelations() {
  const guide = 'let guide = text!("Guide", TextStyle {} with { wrap = WrapMode.off })';
  const item = 'let item = text!("Move me", TextStyle {} with { wrap = WrapMode.off })';
  const fixed = "~ guide.left == page.left + 100\n~ guide.top == page.top - 100";
  const cases = [
    {
      name: "object-edge",
      body: `${fixed}\n~ item.left == page.left + 300\n~ item.top == page.top - 200`,
      alignment: { horizontal: { anchor: "left", source: "guide", source_anchor: "left" } },
      to: (from, frames) => ({ ...from, x: frames.guide.x, y: from.y + 30 }),
      verify: (updated) => {
        assert(updated.includes("~!~ item.left == guide.left\n"), updated);
        assert(updated.includes("~ item.top == page.top - 230"), `the free axis did not keep its relation: ${updated}`);
      },
      // The aligned placement follows the placement it is aligned to.
      follow: { from: "guide.left == page.left + 100", to: "guide.left == page.left + 160", x: 160 },
    },
    {
      name: "existing-update",
      body: `${fixed}\n~!~ item.left == page.left + 300 ;; placed\n~ item.top == page.top - 200`,
      alignment: { horizontal: { anchor: "left", source: "guide", source_anchor: "right" } },
      to: (from, frames) => ({ ...from, x: frames.guide.x + frames.guide.width }),
      verify: (updated) => {
        assert(updated.includes("~!~ item.left == guide.right ;; placed"), updated);
        assert(!updated.includes("page.left + 300"), `the replaced update stayed: ${updated}`);
        assert(updated.split("~!~").length === 2, `the alignment was written twice: ${updated}`);
      },
    },
    {
      name: "page-center",
      body: `${fixed}\n~ item.left == page.left + 300\n~ item.top == page.top - 200`,
      alignment: { horizontal: { anchor: "center_x", source: "page", source_anchor: "center_x" } },
      to: (from, frames) => ({ ...from, x: frames.page.width / 2 - from.width / 2 }),
      verify: (updated) => assert(updated.includes("~!~ item.center_x == page.center_x\n"), updated),
    },
    {
      name: "dependent-source",
      body: "~ item.left == page.left + 300\n~ item.top == page.top - 200\n~ guide.left == item.right + 20\n~ guide.top == page.top - 100",
      alignment: { horizontal: { anchor: "left", source: "guide", source_anchor: "left" } },
      to: (from, frames) => ({ ...from, x: frames.guide.x }),
      rejected: /placed from this one/,
    },
  ];
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-lsp-align-"));
  try {
    await withLspClient({ cwd: project }, async (client) => {
      await client.initialize();
      for (const [index, scenario] of cases.entries()) {
        const slide = path.join(project, `align-${index}.ss`);
        const uri = pathToFileURL(slide).toString();
        const source = `page demo\nvflow(VerticalFlow.top)\n${guide}\n${item}\n${scenario.body}\nend\n`;
        await writeFile(slide, source, "utf8");
        let diagnostics = client.waitForDiagnostics(uri);
        client.openDocument({ uri, text: source });
        const initialProblems = (await diagnostics).params.diagnostics;
        assert(initialProblems.length === 0, `${scenario.name}: initial diagnostics ${JSON.stringify(initialProblems)}`);
        let snapshot = await editorSnapshot(client, uri);
        const target = editingTarget(snapshot, "item");
        const guideTarget = editingTarget(snapshot, "guide");
        const from = previewBounds(snapshot, target.node_id);
        const page = snapshot.layout.pages.find((candidate) => candidate.id === target.page_id);
        const to = scenario.to(from, { guide: previewBounds(snapshot, guideTarget.node_id), page });
        const alignment = Object.fromEntries(Object.entries(scenario.alignment).map(([axis, value]) => [axis, {
          anchor: value.anchor,
          source_anchor: value.source_anchor,
          ...(value.source === "page" ? {} : { source_node_id: editingTarget(snapshot, value.source).node_id }),
        }]));
        const edit = await requestEdit(client, uri, snapshot, target, from, to, "align", target.page_id, { alignment });
        if (scenario.rejected) {
          assert(edit.status === "rejected" && scenario.rejected.test(edit.message), `${scenario.name}: ${JSON.stringify(edit)}`);
          continue;
        }
        assert(edit.status === "ok", `${scenario.name}: ${JSON.stringify(edit)}`);
        let updated = applyProtocolEdits(source, edit.workspace_edit?.changes?.[uri] ?? []);
        scenario.verify(updated);
        diagnostics = client.waitForDiagnostics(uri);
        client.changeDocument({ uri, version: 2, text: updated });
        let problems = (await diagnostics).params.diagnostics;
        assert(problems.length === 0, `${scenario.name}: ${JSON.stringify(problems)}\n${updated}`);
        snapshot = await editorSnapshot(client, uri);
        assertBounds(previewBounds(snapshot, editingTarget(snapshot, "item").node_id), to.x, to.y, `${scenario.name}\n${updated}`);
        if (!scenario.follow) continue;
        updated = updated.replace(scenario.follow.from, scenario.follow.to);
        diagnostics = client.waitForDiagnostics(uri);
        client.changeDocument({ uri, version: 3, text: updated });
        problems = (await diagnostics).params.diagnostics;
        assert(problems.length === 0, `${scenario.name}: ${JSON.stringify(problems)}\n${updated}`);
        snapshot = await editorSnapshot(client, uri);
        assertBounds(previewBounds(snapshot, editingTarget(snapshot, "item").node_id), scenario.follow.x, to.y, `${scenario.name}: did not follow\n${updated}`);
      }
    });
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}
