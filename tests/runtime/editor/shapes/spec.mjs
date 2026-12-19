#!/usr/bin/env node
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { assert, withLspClient } from "../../harness.mjs";
import { applyProtocolEdits, previewBounds } from "../support.mjs";

const project = await mkdtemp(path.join(os.tmpdir(), "ss-editor-shapes-"));
try {
  const slide = path.join(project, "slide.ss");
  const uri = pathToFileURL(slide).toString();
  let source = `page shapes
end
`;
  await writeFile(slide, source, "utf8");

  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    let diagnosticsPromise = client.waitForDiagnostics(uri);
    client.openDocument({ uri, text: source });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "empty shape page produced diagnostics",
    );

    const initial = await client.request("ss/editorSnapshot", {
      textDocument: { uri },
    });
    const page = initial.layout.pages.find((candidate) =>
      candidate.name === "shapes"
    );
    assert(page, `shape page was omitted: ${JSON.stringify(initial.layout.pages)}`);
    assert(
      initial.page_editing?.some((target) =>
        target.page_id === page.id && target.insert_shapes
      ),
      `empty page omitted shape insertion capability: ${JSON.stringify(initial.page_editing)}`,
    );

    const ellipse = await client.request("ss/insertShape", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "circle",
      bounds: { x: 10, y: 10, width: 80, height: 70 },
      fill: { enabled: true, color: "#ffffff", opacity: 1 },
      stroke: { enabled: true, color: "#000000", width: 1, style: "solid" },
    });
    assert(ellipse.status === "ok", `ellipse insertion failed: ${JSON.stringify(ellipse)}`);
    const ellipseSource = applyProtocolEdits(
      source,
      ellipse.workspace_edit?.changes?.[uri] ?? [],
    );
    assert(
      ellipseSource.includes("let circle_item = circle!(width = 80, height = 70, style = with {"),
      `circle tool did not emit editable ellipse dimensions: ${ellipseSource}`,
    );

    const invisible = await client.request("ss/insertShape", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "rectangle",
      bounds: { x: 10, y: 10, width: 80, height: 70 },
      fill: { enabled: false, color: "#ffffff", opacity: 1 },
      stroke: { enabled: false, color: "#000000", width: 1, style: "solid" },
    });
    assert(
      invisible.status === "rejected",
      `a shape without fill or stroke was accepted: ${JSON.stringify(invisible)}`,
    );

    const speechBubble = await client.request("ss/insertShape", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "speech_bubble",
      bounds: { x: 80, y: 90, width: 180, height: 120 },
      fill: { enabled: true, color: "#e8f1ff", opacity: 1 },
      stroke: { enabled: true, color: "#2563eb", width: 1.6, style: "solid" },
    });
    assert(
      speechBubble.status === "ok" &&
        speechBubble.selection?.binding === "speech_bubble_item",
      `speech bubble insertion failed: ${JSON.stringify(speechBubble)}`,
    );
    const speechBubbleSource = applyProtocolEdits(
      source,
      speechBubble.workspace_edit?.changes?.[uri] ?? [],
    );
    assert(!speechBubbleSource.includes("import std:graphics"), `the prelude shape constructor gained an import: ${speechBubbleSource}`);
    assert(
      speechBubbleSource.includes(
        "let speech_bubble_item = speech_bubble!(width = 180, height = 120, style = with {",
      ) &&
        speechBubbleSource.includes(
          "~!~ speech_bubble_item.top == page.top - 90",
        ),
      `speech bubble insertion emitted unexpected source: ${speechBubbleSource}`,
    );

    const insertion = await client.request("ss/insertShape", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "rectangle",
      bounds: { x: 120, y: 140, width: 180, height: 110 },
      fill: { enabled: true, color: "#e8f1ff", opacity: 0.75 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "dashed" },
    });
    assert(insertion.status === "ok", `shape insertion failed: ${JSON.stringify(insertion)}`);
    assert(
      insertion.selection?.binding === "rectangle_item",
      `shape insertion omitted its selection key: ${JSON.stringify(insertion)}`,
    );
    source = applyProtocolEdits(
      source,
      insertion.workspace_edit?.changes?.[uri] ?? [],
    );
    assert(
      source.includes("let rectangle_item = rectangle!(width = 180, height = 110, style = with {") &&
        source.includes("fill = solid_fill(c\"#e8f1ff\", 0.75)") &&
        source.includes("stroke = dashed_stroke(c\"#2563eb\", 2)") &&
        source.includes("~!~ rectangle_item.top == page.top - 140"),
      `shape insertion emitted unexpected source: ${source}`,
    );

    diagnosticsPromise = client.waitForDiagnostics(uri);
    client.changeDocument({ uri, version: 2, text: source });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "inserted shape source produced diagnostics",
    );
    const afterInsertion = await client.request("ss/editorSnapshot", {
      textDocument: { uri },
      base_snapshot_id: initial.snapshot_id,
    });
    assert(
      afterInsertion.display?.schema === 2,
      `shape insertion incorrectly returned a translation patch: ${JSON.stringify(afterInsertion.display)}`,
    );
    const shape = afterInsertion.shape_editing?.find((target) =>
      target.binding === "rectangle_item"
    );
    assert(
      shape,
      `inserted rectangle was not style-editable: ${JSON.stringify({
        shape_editing: afterInsertion.shape_editing,
        editing: afterInsertion.editing,
        source,
      })}`,
    );
    assert(shape.resize === true, `inserted rectangle was not resizable: ${JSON.stringify(shape)}`);
    assert(
      shape.stroke.style === "dashed",
      `inserted stroke style was not reflected in the snapshot: ${JSON.stringify(shape.stroke)}`,
    );
    const bounds = previewBounds(afterInsertion, shape.node_id);
    assert(
      Math.abs(bounds.x - 120) < 0.1 && Math.abs(bounds.y - 140) < 0.1 &&
        Math.abs(bounds.width - 180) < 0.1 && Math.abs(bounds.height - 110) < 0.1,
      `inserted rectangle had unexpected bounds: ${JSON.stringify(bounds)}`,
    );

    const staleResize = await client.request("ss/editShapeBounds", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: shape.page_id,
      node_id: shape.node_id,
      bounds: { x: 80, y: 70, width: 240, height: 64 },
    });
    assert(staleResize.status === "stale", `stale shape resize was accepted: ${JSON.stringify(staleResize)}`);

    const outsideResize = await client.request("ss/editShapeBounds", {
      textDocument: { uri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: shape.page_id,
      node_id: shape.node_id,
      bounds: { x: -1, y: 70, width: 240, height: 64 },
    });
    assert(outsideResize.status === "rejected", `out-of-page shape resize was accepted: ${JSON.stringify(outsideResize)}`);

    const resize = await client.request("ss/editShapeBounds", {
      textDocument: { uri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: shape.page_id,
      node_id: shape.node_id,
      bounds: { x: 80, y: 70, width: 240, height: 64 },
    });
    assert(resize.status === "ok", `shape resize failed: ${JSON.stringify(resize)}`);
    const resizedSource = applyProtocolEdits(
      source,
      resize.workspace_edit?.changes?.[uri] ?? [],
    );
    assert(
      resizedSource.includes("rectangle!(width = 240, height = 64, style = with {") &&
        resizedSource.includes("~!~ rectangle_item.left == page.left + 80") &&
        resizedSource.includes("~!~ rectangle_item.top == page.top - 70"),
      `shape resize emitted unexpected source: ${resizedSource}`,
    );

    const style = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: shape.page_id,
      node_id: shape.node_id,
      fill: { enabled: true, color: "#f59e0b", opacity: 0.4 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "dotted" },
    });
    assert(style.status === "ok", `shape style edit failed: ${JSON.stringify(style)}`);
    source = applyProtocolEdits(source, style.workspace_edit?.changes?.[uri] ?? []);
    assert(
      source.includes("fill = solid_fill(c\"#f59e0b\", 0.4)") &&
        source.includes("stroke = dotted_stroke(c\"#2563eb\", 2)"),
      `shape style edit changed unexpected source: ${source}`,
    );

    diagnosticsPromise = client.waitForDiagnostics(uri);
    client.changeDocument({ uri, version: 3, text: source });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "shape style source edit produced diagnostics",
    );
    const afterStyle = await client.request("ss/editorSnapshot", {
      textDocument: { uri },
      base_snapshot_id: afterInsertion.snapshot_id,
    });
    assert(
      afterStyle.display?.schema === 2,
      `shape style edit incorrectly returned a translation patch: ${JSON.stringify(afterStyle.display)}`,
    );
    const styled = afterStyle.shape_editing?.find((target) =>
      target.binding === "rectangle_item"
    );
    assert(
      styled?.fill.color === "#f59e0b" &&
        Math.abs(styled.fill.opacity - 0.4) < 0.001 &&
        styled.stroke.enabled === true &&
        styled.stroke.style === "dotted",
      `updated shape style was not reflected in the snapshot: ${JSON.stringify(styled)}`,
    );

    const stale = await client.request("ss/insertShape", {
      textDocument: { uri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "circle",
      bounds: { x: 40, y: 40, width: 80, height: 80 },
      fill: { enabled: true, color: "#ffffff", opacity: 1 },
      stroke: { enabled: true, color: "#000000", width: 1, style: "solid" },
    });
    assert(stale.status === "stale", `stale shape request was accepted: ${JSON.stringify(stale)}`);

    const canonicalStyle =
      'with { fill = solid_fill(c"#e8f1ff", 1), stroke = solid_stroke(c"#2563eb", 1.6) }';
    const standardShapesSource = "import std:graphics as g\n" + source.replace("end\n", `  let ellipse_item = circle!(140, 80, ${canonicalStyle})
  let arrow_item = g::block_arrow!(170, 90, ${canonicalStyle})
  let bubble_item = speech_bubble!(180, 120, ${canonicalStyle})
  let fixed_circle_item = circle!(80, 80, ${canonicalStyle})
end
`);
    diagnosticsPromise = client.waitForDiagnostics(uri);
    client.changeDocument({ uri, version: 4, text: standardShapesSource });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "standard shape resize fixture produced diagnostics",
    );
    const standardShapes = await client.request("ss/editorSnapshot", {
      textDocument: { uri },
    });
    for (const [binding, kind] of [
      ["rectangle_item", "rectangle"],
      ["ellipse_item", "circle"],
      ["arrow_item", "arrow"],
      ["bubble_item", "speech_bubble"],
    ]) {
      const target = standardShapes.shape_editing?.find((candidate) =>
        candidate.binding === binding
      );
      assert(
        target?.kind === kind && target.resize === true,
        `${binding} did not expose standard shape resizing: ${JSON.stringify(target)}`,
      );
    }
    const fixedCircle = standardShapes.shape_editing?.find((candidate) =>
      candidate.binding === "fixed_circle_item"
    );
    assert(
      fixedCircle?.kind === "circle" && fixedCircle.resize === true,
      `circle did not expose independently editable dimensions: ${JSON.stringify(fixedCircle)}`,
    );
  });

  const lineSlide = path.join(project, "line-slide.ss");
  const lineUri = pathToFileURL(lineSlide).toString();
  let lineSource = `page lines
end
`;
  await writeFile(lineSlide, lineSource, "utf8");

  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    let diagnosticsPromise = client.waitForDiagnostics(lineUri);
    client.openDocument({ uri: lineUri, text: lineSource });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "empty line page produced diagnostics",
    );
    const initial = await client.request("ss/editorSnapshot", {
      textDocument: { uri: lineUri },
    });
    const page = initial.layout.pages.find((candidate) => candidate.name === "lines");
    assert(page, `line page was omitted: ${JSON.stringify(initial.layout.pages)}`);

    const samePoint = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: 40, y: 50 },
      end: { x: 40, y: 50 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "solid" },
    });
    assert(samePoint.status === "rejected", `a zero-length line was accepted: ${JSON.stringify(samePoint)}`);

    const outside = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: -1, y: 50 },
      end: { x: 80, y: 50 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "solid" },
    });
    assert(outside.status === "rejected", `an out-of-page line was accepted: ${JSON.stringify(outside)}`);

    const invisible = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: 40, y: 50 },
      end: { x: 200, y: 50 },
      stroke: { enabled: false, color: "#2563eb", width: 2, style: "solid" },
    });
    assert(invisible.status === "rejected", `a line without a stroke was accepted: ${JSON.stringify(invisible)}`);

    const diagonal = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: 200, y: 150 },
      end: { x: 40, y: 50 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "solid" },
    });
    assert(diagonal.status === "ok", `diagonal line insertion failed: ${JSON.stringify(diagonal)}`);
    const diagonalSource = applyProtocolEdits(
      lineSource,
      diagonal.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      diagonalSource.includes(
        "line!(width = 160, height = 100, start_x = 1, start_y = 1, end_x = 0, end_y = 0, style = with { stroke = solid_stroke(c\"#2563eb\", 2) })",
      ),
      `diagonal line direction was lost: ${diagonalSource}`,
    );

    const vertical = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: 60, y: 40 },
      end: { x: 60, y: 200 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "dotted" },
    });
    assert(vertical.status === "ok", `vertical line insertion failed: ${JSON.stringify(vertical)}`);
    const verticalSource = applyProtocolEdits(
      lineSource,
      vertical.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      verticalSource.includes(
        "line!(width = 1, height = 160, start_x = 0.5, start_y = 0, end_x = 0.5, end_y = 1, style = with { stroke = dotted_stroke(c\"#2563eb\", 2) })",
      ),
      `vertical line coordinates were not preserved: ${verticalSource}`,
    );

    const elbow = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "elbow_line",
      start: { x: 40, y: 50 },
      end: { x: 200, y: 150 },
      arrow_start: true,
      arrow_end: true,
      stroke: { enabled: true, color: "#4b5563", width: 2, style: "solid" },
    });
    assert(elbow.status === "ok", `elbow line insertion failed: ${JSON.stringify(elbow)}`);
    const elbowSource = applyProtocolEdits(
      lineSource,
      elbow.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      elbowSource.includes(
        "elbow_line!(width = 160, height = 100, start_x = 0, start_y = 0, end_x = 1, end_y = 1, style = with { stroke = solid_stroke(c\"#4b5563\", 2) }, start_marker = open_arrow_marker(10, c\"#4b5563\", 2), end_marker = open_arrow_marker(10, c\"#4b5563\", 2))",
      ),
      `elbow line arrows were not preserved: ${elbowSource}`,
    );

    const insertion = await client.request("ss/insertShape", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: page.id,
      kind: "line",
      start: { x: 40, y: 50 },
      end: { x: 200, y: 50 },
      stroke: { enabled: true, color: "#2563eb", width: 2, style: "dashed" },
    });
    assert(insertion.status === "ok", `line insertion failed: ${JSON.stringify(insertion)}`);
    assert(
      insertion.selection?.binding === "line_item",
      `line insertion omitted its selection key: ${JSON.stringify(insertion)}`,
    );
    lineSource = applyProtocolEdits(
      lineSource,
      insertion.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      lineSource.includes(
        "let line_item = line!(width = 160, height = 1, start_x = 0, start_y = 0.5, end_x = 1, end_y = 0.5, style = with { stroke = dashed_stroke(c\"#2563eb\", 2) })",
      ) &&
        lineSource.includes("~!~ line_item.left == page.left + 40") &&
        lineSource.includes("~!~ line_item.top == page.top - 49.5") &&
        !lineSource.includes("fill ="),
      `line insertion emitted unexpected source: ${lineSource}`,
    );

    diagnosticsPromise = client.waitForDiagnostics(lineUri);
    client.changeDocument({ uri: lineUri, version: 2, text: lineSource });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "inserted line source produced diagnostics",
    );
    const afterInsertion = await client.request("ss/editorSnapshot", {
      textDocument: { uri: lineUri },
      base_snapshot_id: initial.snapshot_id,
    });
    assert(
      afterInsertion.display?.schema === 2 &&
        afterInsertion.display.html?.includes("ss-vector-path"),
      `inserted line was not rebuilt as a rendered vector path: ${JSON.stringify(afterInsertion.display)}`,
    );
    const line = afterInsertion.shape_editing?.find((target) =>
      target.binding === "line_item"
    );
    assert(line?.kind === "line", `inserted line was not style-editable: ${JSON.stringify(line)}`);
    assert(afterInsertion.outline.find(item => item.id === line.node_id)?.kind === "object", "line was classified as a group");
    assert(line.route === "straight", `inserted line had the wrong route: ${JSON.stringify(line)}`);
    assert(line.arrow_start === false && line.arrow_end === false,
      `inserted line exposed the wrong arrow state: ${JSON.stringify(line)}`);
    assert(!Object.hasOwn(line, "fill"), `line capability exposed a fill: ${JSON.stringify(line)}`);
    assert(
      line.start?.x === 0 && line.start?.y === 0.5,
      `line start was not normalized: ${JSON.stringify(line.start)}`,
    );
    assert(
      line.end?.x === 1 && line.end?.y === 0.5,
      `line end was not normalized: ${JSON.stringify(line.end)}`,
    );
    const bounds = previewBounds(afterInsertion, line.node_id);
    assert(
      Math.abs(bounds.x - 40) < 0.1 && Math.abs(bounds.y - 49.5) < 0.1 &&
        Math.abs(bounds.width - 160) < 0.1 && Math.abs(bounds.height - 1) < 0.1,
      `inserted line had unexpected bounds: ${JSON.stringify(bounds)}`,
    );

    const staleGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: initial.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: 250, y: 80 },
      end: { x: 70, y: 80 },
    });
    assert(
      staleGeometry.status === "stale",
      `stale line geometry was accepted: ${JSON.stringify(staleGeometry)}`,
    );

    const sameGeometryPoint = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: 80, y: 90 },
      end: { x: 80, y: 90 },
    });
    assert(
      sameGeometryPoint.status === "rejected",
      `zero-length line geometry was accepted: ${JSON.stringify(sameGeometryPoint)}`,
    );

    const outsideGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: -1, y: 90 },
      end: { x: 80, y: 90 },
    });
    assert(
      outsideGeometry.status === "rejected",
      `out-of-page line geometry was accepted: ${JSON.stringify(outsideGeometry)}`,
    );

    const wrongPageGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id + 1,
      node_id: line.node_id,
      start: { x: 250, y: 80 },
      end: { x: 70, y: 80 },
    });
    assert(
      wrongPageGeometry.status === "stale",
      `line geometry for the wrong page was accepted: ${JSON.stringify(wrongPageGeometry)}`,
    );

    const horizontalGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: 250, y: 80 },
      end: { x: 70, y: 80 },
    });
    assert(
      horizontalGeometry.status === "ok",
      `horizontal line geometry edit failed: ${JSON.stringify(horizontalGeometry)}`,
    );
    const horizontalSource = applyProtocolEdits(
      lineSource,
      horizontalGeometry.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      horizontalSource.includes(
        "line!(width = 180, height = 1, start_x = 1, start_y = 0.5, end_x = 0, end_y = 0.5, style = with {",
      ) &&
        horizontalSource.includes("~!~ line_item.left == page.left + 70") &&
        horizontalSource.includes("~!~ line_item.top == page.top - 79.5"),
      `horizontal line geometry lost order or position: ${horizontalSource}`,
    );

    const verticalGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: 60, y: 220 },
      end: { x: 60, y: 40 },
    });
    assert(
      verticalGeometry.status === "ok",
      `vertical line geometry edit failed: ${JSON.stringify(verticalGeometry)}`,
    );
    const editedVerticalSource = applyProtocolEdits(
      lineSource,
      verticalGeometry.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      editedVerticalSource.includes(
        "line!(width = 1, height = 180, start_x = 0.5, start_y = 1, end_x = 0.5, end_y = 0, style = with {",
      ) &&
        editedVerticalSource.includes("~!~ line_item.left == page.left + 59.5") &&
        editedVerticalSource.includes("~!~ line_item.top == page.top - 40"),
      `vertical line geometry lost order or position: ${editedVerticalSource}`,
    );

    const boundaryGeometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: page.width, y: page.height },
      end: { x: 0, y: 0 },
    });
    assert(
      boundaryGeometry.status === "ok",
      `page-boundary line geometry edit failed: ${JSON.stringify(boundaryGeometry)}`,
    );
    const boundarySource = applyProtocolEdits(
      lineSource,
      boundaryGeometry.workspace_edit?.changes?.[lineUri] ?? [],
    );
    assert(
      boundarySource.includes(
        `line!(width = ${page.width}, height = ${page.height}, start_x = 1, start_y = 1, end_x = 0, end_y = 0, style = with {`,
      ) &&
        /~!~ line_item\.left == page\.left\s*\n/.test(boundarySource) &&
        /~!~ line_item\.top == page\.top\s*\n/.test(boundarySource),
      `page-boundary line geometry changed its exact endpoints: ${boundarySource}`,
    );

    const invisibleStyle = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      stroke: { enabled: false, color: "#2563eb", width: 2, style: "solid" },
    });
    assert(
      invisibleStyle.status === "rejected",
      `a line style without a stroke was accepted: ${JSON.stringify(invisibleStyle)}`,
    );

    const style = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri: lineUri },
      snapshot_id: afterInsertion.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      arrow_start: true,
      arrow_end: false,
      stroke: { enabled: true, color: "#dc2626", width: 3, style: "dotted" },
    });
    assert(style.status === "ok", `line style edit failed: ${JSON.stringify(style)}`);
    const styleEdits = style.workspace_edit?.changes?.[lineUri] ?? [];
    assert(styleEdits.length === 2, `line style edit omitted its stroke or start marker: ${JSON.stringify(styleEdits)}`);
    lineSource = applyProtocolEdits(lineSource, styleEdits);
    assert(
      lineSource.includes("stroke = dotted_stroke(c\"#dc2626\", 3)") &&
        lineSource.includes(", start_marker = open_arrow_marker(10, c\"#dc2626\", 3))") &&
        !lineSource.includes("end_marker =") &&
        !lineSource.includes("import ") &&
        !lineSource.includes("fill ="),
      `line style edit changed unexpected source: ${lineSource}`,
    );
    diagnosticsPromise = client.waitForDiagnostics(lineUri);
    client.changeDocument({ uri: lineUri, version: 3, text: lineSource });
    assert((await diagnosticsPromise).params.diagnostics.length === 0, "generated line imports produced diagnostics");
    const styled = await client.request("ss/editorSnapshot", { textDocument: { uri: lineUri } });
    const styledLine = styled.shape_editing.find(item => item.binding === line.binding);
    assert(styledLine, "generated imports lost line editing support");
    const repeatedStyle = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri: lineUri },
      snapshot_id: styled.snapshot_id,
      page_id: styledLine.page_id,
      node_id: styledLine.node_id,
      arrow_start: true,
      arrow_end: false,
      stroke: { enabled: true, color: "#dc2626", width: 3, style: "dotted" },
    });
    assert(repeatedStyle.status === "ok", "repeated line style edit failed");
    const repeatedEdits = repeatedStyle.workspace_edit.changes[lineUri];
    assert(repeatedEdits.length === 0,
      `repeating a line's style rewrote its source: ${JSON.stringify(repeatedEdits)}`);
    const unmarked = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri: lineUri },
      snapshot_id: styled.snapshot_id,
      page_id: styledLine.page_id,
      node_id: styledLine.node_id,
      arrow_start: false,
      arrow_end: false,
      stroke: { enabled: true, color: "#dc2626", width: 3, style: "dotted" },
    });
    assert(unmarked.status === "ok", `line marker removal failed: ${JSON.stringify(unmarked)}`);
    assert(unmarked.workspace_edit.changes[lineUri].length === 1,
      `removing a marker rewrote more than the marker: ${JSON.stringify(unmarked.workspace_edit)}`);
    const unmarkedSource = applyProtocolEdits(lineSource, unmarked.workspace_edit.changes[lineUri]);
    assert(unmarkedSource.includes(", start_marker = none)") && !unmarkedSource.includes("open_arrow_marker"),
      `line marker removal left an arrow: ${unmarkedSource}`);
  });

  const importedSlide = path.join(project, "imported-slide.ss");
  const importedPage = path.join(project, "imported-page.ss");
  const importedUri = pathToFileURL(importedSlide).toString();
  const importedPageUri = pathToFileURL(importedPage).toString();
  const importedSource = `include "imported-page.ss"
`;
  await writeFile(importedSlide, importedSource, "utf8");
  await writeFile(importedPage, `page imported_shapes
  let block_arrow_item = rectangle!(20, 20)
  ~ block_arrow_item.left == page.left + 10
end
`, "utf8");

  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    const diagnosticsPromise = client.waitForDiagnostics(importedUri);
    client.openDocument({ uri: importedUri, text: importedSource });
    assert(
      (await diagnosticsPromise).params.diagnostics.length === 0,
      "imported shape page produced diagnostics",
    );

    const snapshot = await client.request("ss/editorSnapshot", {
      textDocument: { uri: importedUri },
    });
    const page = snapshot.layout.pages.find((candidate) =>
      candidate.name === "imported_shapes"
    );
    assert(page, `imported page was omitted: ${JSON.stringify(snapshot.layout.pages)}`);
    assert(
      snapshot.page_editing?.some((target) =>
        target.page_id === page.id && target.insert_shapes
      ),
      `imported page omitted shape insertion capability: ${JSON.stringify(snapshot.page_editing)}`,
    );

    const insertion = await client.request("ss/insertShape", {
      textDocument: { uri: importedUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: page.id,
      kind: "arrow",
      bounds: { x: 30, y: 50, width: 170, height: 90 },
      fill: { enabled: true, color: "#fef3c7", opacity: 1 },
      stroke: { enabled: true, color: "#92400e", width: 1.5, style: "dash_dot" },
    });
    assert(insertion.status === "ok", `imported page insertion failed: ${JSON.stringify(insertion)}`);
    assert(
      insertion.selection?.binding === "block_arrow_item_2",
      `imported page insertion did not avoid a binding collision: ${JSON.stringify(insertion.selection)}`,
    );
    const edits = insertion.workspace_edit?.changes ?? {};
    assert(
      !Object.hasOwn(edits, importedUri) && Object.hasOwn(edits, importedPageUri),
      `imported page edit targeted the wrong source: ${JSON.stringify(edits)}`,
    );
    const pageSource = await readFile(importedPage, "utf8");
    const edited = applyProtocolEdits(pageSource, edits[importedPageUri]);
    assert(
      edited.includes("let block_arrow_item_2 = block_arrow!(width = 170, height = 90, style = with {"),
      `imported page received unexpected source: ${edited}`,
    );
    assert(
      edited.includes("dash_dot_stroke(c\"#92400e\", 1.5)"),
      `imported page omitted its dash-dot stroke: ${edited}`,
    );
    assert(
      edited.indexOf("let block_arrow_item_2") <
        edited.indexOf("~ block_arrow_item.left == page.left + 10"),
      `shape insertion followed an existing constraint: ${edited}`,
    );

    await writeFile(importedPage, `${pageSource};; changed after snapshot\n`, "utf8");
    const changedDependency = await client.request("ss/insertShape", {
      textDocument: { uri: importedUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: page.id,
      kind: "circle",
      bounds: { x: 220, y: 50, width: 80, height: 80 },
      fill: { enabled: true, color: "#ffffff", opacity: 1 },
      stroke: { enabled: true, color: "#000000", width: 1, style: "solid" },
    });
    assert(
      changedDependency.status === "stale",
      `an externally changed imported source was edited: ${JSON.stringify(changedDependency)}`,
    );
  });

  // Shape editing follows the declaration a call resolves to, not its name:
  // a qualified std:graphics call is editable, and a local function that
  // shadows a graphics name is not.
  const identitySlide = path.join(project, "identity-slide.ss");
  const identityUri = pathToFileURL(identitySlide).toString();
  const identitySource = `import std:graphics as g
type Badge { width: Number height: Number }
fn display(self: Placed<Badge>) -> Shape = g::rectangle(self.value.width, self.value.height)
fn/! circle(width: Number, height: Number) -> Badge = Badge { width = width, height = height }

page identity
  let qualified_item = g::rectangle!(120, 80, with { fill = solid_fill(c"#e8f1ff", 1), stroke = solid_stroke(c"#2563eb", 2) })
  ~ qualified_item.left == page.left + 40
  let shadowed_item = circle!(90, 60)
  ~ shadowed_item.left == page.left + 240
end
`;
  await writeFile(identitySlide, identitySource, "utf8");
  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    const diagnosticsPromise = client.waitForDiagnostics(identityUri);
    client.openDocument({ uri: identityUri, text: identitySource });
    const diagnostics = (await diagnosticsPromise).params.diagnostics;
    assert(diagnostics.length === 0, `declaration identity fixture produced diagnostics: ${JSON.stringify(diagnostics)}`);
    const snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri: identityUri } });
    const qualified = snapshot.shape_editing?.find((target) => target.binding === "qualified_item");
    assert(
      qualified?.kind === "rectangle" && qualified.resize === true && qualified.fill?.color === "#e8f1ff",
      `a qualified std:graphics rectangle was not editable: ${JSON.stringify(snapshot.shape_editing)}`,
    );
    assert(
      !snapshot.shape_editing?.some((target) => target.binding === "shadowed_item"),
      `a local function named circle was treated as a shape: ${JSON.stringify(snapshot.shape_editing)}`,
    );
  });

  // A call may leave arguments to their declared defaults and its style to
  // the theme. The snapshot reports the values the standard library gives,
  // the page theme's shape style for the style, and edits add the arguments
  // they change.
  const defaultsSlide = path.join(project, "defaults-slide.ss");
  const defaultsUri = pathToFileURL(defaultsSlide).toString();
  let defaultsSource = `import std:graphics as g

page defaults
  let round_item = g::circle!(80)
  ~ round_item.left == page.left + 40
  let bare_line = line!(style = with { stroke = solid_stroke() })
  ~ bare_line.left == page.left + 200
  let hollow_item = rectangle!(100, 60, with { fill = no_fill(), stroke = no_stroke() })
  ~ hollow_item.left == page.left + 400
end
`;
  await writeFile(defaultsSlide, defaultsSource, "utf8");
  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    let diagnosticsPromise = client.waitForDiagnostics(defaultsUri);
    client.openDocument({ uri: defaultsUri, text: defaultsSource });
    const diagnostics = (await diagnosticsPromise).params.diagnostics;
    assert(diagnostics.length === 0, `default argument fixture produced diagnostics: ${JSON.stringify(diagnostics)}`);
    const snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri: defaultsUri } });
    const find = (binding) => snapshot.shape_editing?.find((target) => target.binding === binding);
    const themeStroke = { enabled: true, color: "#4b5563", width: 1.6, style: "solid" };
    const sameStroke = (actual, expected) => actual && Object.keys(expected).every((key) => actual[key] === expected[key]);

    const round = find("round_item");
    assert(
      round?.kind === "circle" && round.resize === true &&
        round.fill?.enabled === false && round.fill.color === "#4b5563" &&
        sameStroke(round.stroke, themeStroke),
      `a qualified circle without a style did not take the theme's shape style: ${JSON.stringify(snapshot.shape_editing)}`,
    );
    const line = find("bare_line");
    assert(
      line?.kind === "line" && line.start?.x === 0 && line.start?.y === 0.5 &&
        line.end?.x === 1 && line.end?.y === 0.5 && sameStroke(line.stroke, themeStroke),
      `a line without geometry arguments did not take the declared defaults: ${JSON.stringify(line)}`,
    );
    const hollow = find("hollow_item");
    assert(
      hollow?.fill?.enabled === false && hollow.fill.color === "#4b5563" &&
        sameStroke(hollow.stroke, { ...themeStroke, enabled: false }),
      `disabled paints did not offer the theme's shape colors: ${JSON.stringify(hollow)}`,
    );

    const resize = await client.request("ss/editShapeBounds", {
      textDocument: { uri: defaultsUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: round.page_id,
      node_id: round.node_id,
      bounds: { x: 40, y: 30, width: 90, height: 70 },
    });
    assert(resize.status === "ok", `resizing a circle with a default height failed: ${JSON.stringify(resize)}`);
    const resized = applyProtocolEdits(defaultsSource, resize.workspace_edit?.changes?.[defaultsUri] ?? []);
    assert(
      resized.includes("let round_item = g::circle!(90, height = 70)"),
      `resizing did not add the omitted height: ${resized}`,
    );

    const roundStyle = await client.request("ss/shapeStyleEdit", {
      textDocument: { uri: defaultsUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: round.page_id,
      node_id: round.node_id,
      fill: { enabled: true, color: "#f59e0b", opacity: 1 },
      stroke: { enabled: true, color: "#4b5563", width: 2, style: "solid" },
    });
    assert(roundStyle.status === "ok", `styling a circle without a style failed: ${JSON.stringify(roundStyle)}`);
    const styled = applyProtocolEdits(defaultsSource, roundStyle.workspace_edit?.changes?.[defaultsUri] ?? []);
    assert(
      styled.includes('g::circle!(80, style = with { fill = solid_fill(c"#f59e0b", 1), stroke = solid_stroke(c"#4b5563", 2) })'),
      `styling did not add the omitted style: ${styled}`,
    );

    const geometry = await client.request("ss/editLineGeometry", {
      textDocument: { uri: defaultsUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: line.page_id,
      node_id: line.node_id,
      start: { x: 200, y: 100 },
      end: { x: 320, y: 140 },
    });
    assert(geometry.status === "ok", `editing a line with default geometry failed: ${JSON.stringify(geometry)}`);
    const moved = applyProtocolEdits(defaultsSource, geometry.workspace_edit?.changes?.[defaultsUri] ?? []);
    assert(
      moved.includes("line!(style = with { stroke = solid_stroke() }, width = 120, height = 40, start_x = 0, start_y = 0, end_x = 1, end_y = 1)"),
      `line geometry did not add the omitted arguments: ${moved}`,
    );

    defaultsSource = moved;
    diagnosticsPromise = client.waitForDiagnostics(defaultsUri);
    client.changeDocument({ uri: defaultsUri, version: 2, text: defaultsSource });
    const movedDiagnostics = (await diagnosticsPromise).params.diagnostics;
    assert(movedDiagnostics.length === 0, `added line arguments produced diagnostics: ${JSON.stringify(movedDiagnostics)}`);
    const movedSnapshot = await client.request("ss/editorSnapshot", { textDocument: { uri: defaultsUri } });
    const movedLine = movedSnapshot.shape_editing?.find((target) => target.binding === "bare_line");
    assert(
      movedLine?.start?.y === 0 && movedLine.end?.y === 1,
      `added line arguments were not read back: ${JSON.stringify(movedLine)}`,
    );
  });

  // The page theme gives what a style leaves out: the snapshot shows it, an
  // edit writes only the paint the user changed, and a new shape leaves out
  // the paints the theme already gives. Calls without arguments are
  // editable, and named arguments bind by name in any order.
  const themedSlide = path.join(project, "themed-slide.ss");
  const themedUri = pathToFileURL(themedSlide).toString();
  let themedSource = `page themed
  theme(with { shape.fill = solid_fill(c"#dbeafe"), shape.stroke = solid_stroke(c"#1e3a8a", 3) })
  let plain = rectangle!()
  ~ plain.left == page.left + 40
  let stroked = circle!(80, 80, with { stroke = dashed_stroke(c"#dc2626", 2) })
  ~ stroked.left == page.left + 240
  let named = line!(end_y = 1, start_y = 0, height = 40)
  ~ named.left == page.left + 400
end
`;
  await writeFile(themedSlide, themedSource, "utf8");
  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    const diagnosticsPromise = client.waitForDiagnostics(themedUri);
    client.openDocument({ uri: themedUri, text: themedSource });
    const diagnostics = (await diagnosticsPromise).params.diagnostics;
    assert(diagnostics.length === 0, `themed shape fixture produced diagnostics: ${JSON.stringify(diagnostics)}`);
    const snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri: themedUri } });
    const find = (binding) => snapshot.shape_editing?.find((target) => target.binding === binding);
    const themeFill = { enabled: true, color: "#dbeafe", opacity: 1 };
    const themeStroke = { enabled: true, color: "#1e3a8a", width: 3, style: "solid" };
    const same = (actual, expected) => actual && Object.keys(expected).every((key) => actual[key] === expected[key]);
    const edit = async (request) => {
      const result = await client.request(request.method, {
        textDocument: { uri: themedUri },
        snapshot_id: snapshot.snapshot_id,
        ...request.params,
      });
      assert(result.status === "ok", `${request.method} failed: ${JSON.stringify(result)}`);
      return result.workspace_edit?.changes?.[themedUri] ?? [];
    };
    const lineOf = (text, binding) => text.split("\n").find((line) => line.includes(`let ${binding} =`));

    const plain = find("plain");
    assert(
      plain?.kind === "rectangle" && plain.resize === true &&
        same(plain.fill, themeFill) && same(plain.stroke, themeStroke),
      `a rectangle without arguments did not show the page theme's shape style: ${JSON.stringify(snapshot.shape_editing)}`,
    );
    const plainFill = await edit({
      method: "ss/shapeStyleEdit",
      params: {
        page_id: plain.page_id,
        node_id: plain.node_id,
        fill: { ...themeFill, color: "#f59e0b" },
        stroke: themeStroke,
      },
    });
    assert(
      lineOf(applyProtocolEdits(themedSource, plainFill), "plain") ===
        '  let plain = rectangle!(style = with { fill = solid_fill(c"#f59e0b", 1) })',
      `changing a fill wrote more than the fill: ${applyProtocolEdits(themedSource, plainFill)}`,
    );
    const plainResize = await edit({
      method: "ss/editShapeBounds",
      params: { page_id: plain.page_id, node_id: plain.node_id, bounds: { x: 40, y: 30, width: 90, height: 70 } },
    });
    assert(
      lineOf(applyProtocolEdits(themedSource, plainResize), "plain") === "  let plain = rectangle!(width = 90, height = 70)",
      `resizing a rectangle without arguments wrote unexpected source: ${applyProtocolEdits(themedSource, plainResize)}`,
    );

    const stroked = find("stroked");
    assert(
      same(stroked?.fill, themeFill) && same(stroked.stroke, { enabled: true, color: "#dc2626", width: 2, style: "dashed" }),
      `a style without a fill did not show the page theme's fill: ${JSON.stringify(stroked)}`,
    );
    const recolored = await edit({
      method: "ss/shapeStyleEdit",
      params: {
        page_id: stroked.page_id,
        node_id: stroked.node_id,
        fill: stroked.fill,
        stroke: { ...stroked.stroke, color: "#16a34a" },
      },
    });
    assert(
      recolored.length === 1 &&
        lineOf(applyProtocolEdits(themedSource, recolored), "stroked") ===
          '  let stroked = circle!(80, 80, with { stroke = dashed_stroke(c"#16a34a", 2) })',
      `changing a stroke wrote the theme's fill: ${JSON.stringify(recolored)}`,
    );
    const filled = await edit({
      method: "ss/shapeStyleEdit",
      params: {
        page_id: stroked.page_id,
        node_id: stroked.node_id,
        fill: { enabled: false, color: stroked.fill.color, opacity: 1 },
        stroke: stroked.stroke,
      },
    });
    assert(
      lineOf(applyProtocolEdits(themedSource, filled), "stroked") ===
        '  let stroked = circle!(80, 80, with { stroke = dashed_stroke(c"#dc2626", 2), fill = no_fill() })',
      `changing a fill rewrote the stroke: ${applyProtocolEdits(themedSource, filled)}`,
    );

    const named = find("named");
    assert(
      named?.kind === "line" && named.start?.x === 0 && named.start?.y === 0 &&
        named.end?.x === 1 && named.end?.y === 1 && same(named.stroke, themeStroke),
      `named line arguments were not read by name: ${JSON.stringify(named)}`,
    );
    const arrowed = await edit({
      method: "ss/shapeStyleEdit",
      params: {
        page_id: named.page_id,
        node_id: named.node_id,
        arrow_start: false,
        arrow_end: true,
        stroke: themeStroke,
      },
    });
    assert(
      lineOf(applyProtocolEdits(themedSource, arrowed), "named") ===
        '  let named = line!(end_y = 1, start_y = 0, height = 40, end_marker = open_arrow_marker(10, c"#1e3a8a", 3))',
      `adding an arrow wrote the theme's stroke: ${applyProtocolEdits(themedSource, arrowed)}`,
    );
    const moved = await edit({
      method: "ss/editLineGeometry",
      params: { page_id: named.page_id, node_id: named.node_id, start: { x: 400, y: 100 }, end: { x: 520, y: 40 } },
    });
    assert(
      lineOf(applyProtocolEdits(themedSource, moved), "named") ===
        "  let named = line!(end_y = 0, start_y = 1, height = 60, width = 120, start_x = 0, end_x = 1)",
      `named line geometry was not written by name: ${applyProtocolEdits(themedSource, moved)}`,
    );

    const page = snapshot.layout.pages.find((candidate) => candidate.name === "themed");
    const insert = async (params) => {
      const result = await client.request("ss/insertShape", {
        textDocument: { uri: themedUri },
        snapshot_id: snapshot.snapshot_id,
        page_id: page.id,
        ...params,
      });
      assert(result.status === "ok", `themed insertion failed: ${JSON.stringify(result)}`);
      return applyProtocolEdits(themedSource, result.workspace_edit?.changes?.[themedUri] ?? []);
    };
    const bounds = { x: 600, y: 300, width: 120, height: 80 };
    const themedRectangle = await insert({ kind: "rectangle", bounds, fill: themeFill, stroke: themeStroke });
    assert(
      themedRectangle.includes("let rectangle_item = rectangle!(width = 120, height = 80)\n"),
      `a new shape restated the page theme's paints: ${themedRectangle}`,
    );
    const filledRectangle = await insert({ kind: "rectangle", bounds, fill: { ...themeFill, color: "#fef3c7" }, stroke: themeStroke });
    assert(
      filledRectangle.includes('let rectangle_item = rectangle!(width = 120, height = 80, style = with { fill = solid_fill(c"#fef3c7", 1) })\n'),
      `a new shape restated the page theme's stroke: ${filledRectangle}`,
    );
    const themedLine = await insert({ kind: "line", start: { x: 600, y: 500 }, end: { x: 760, y: 500 }, stroke: themeStroke });
    assert(
      themedLine.includes("let line_item = line!(width = 160, height = 1, start_x = 0, start_y = 0.5, end_x = 1, end_y = 0.5)\n"),
      `a new line restated the page theme's stroke: ${themedLine}`,
    );
  });

  // A theme stroke a std:graphics stroke function draws with its default
  // dashes shows as that style, and a theme gradient or pattern shows as its
  // first color. An edit that leaves the fill alone keeps the theme's; one
  // that changes it writes a solid fill. Dashes of their own lengths are a
  // stroke the editor cannot write, so it does not offer the shape.
  const paintedSlide = path.join(project, "painted-slide.ss");
  const paintedUri = pathToFileURL(paintedSlide).toString();
  const paintedSource = `import std:graphics using *

page gradient
  theme(with { shape.fill = linear_fill(c"#dbeafe", c"#1e3a8a"), shape.stroke = dashed_stroke(c"#dc2626", 2) })
  let banded = rectangle!()
  ~ banded.left == page.left + 40
end

page patterned
  theme(with { shape.fill = pattern_fill(hatch_pattern(c"#0f766e")), shape.stroke = dotted_stroke(c"#334155", 3) })
  let hatched = circle!()
  ~ hatched.left == page.left + 40
  let crossed = line!(start_y = 0, end_y = 1)
  ~ crossed.left == page.left + 240
end

page radial
  theme(with { shape.fill = radial_fill(c"#fef3c7", c"#92400e"), shape.stroke = dash_dot_stroke(c"#1f2937", 1.5) })
  let glowing = rectangle!()
  ~ glowing.left == page.left + 40
end

page custom_dashes
  theme(with { shape.stroke = dashed_stroke(c"#1f2937", 2, 10, 3) })
  let custom = rectangle!()
  ~ custom.left == page.left + 40
end
`;
  await writeFile(paintedSlide, paintedSource, "utf8");
  await withLspClient({ cwd: project }, async (client) => {
    await client.initialize();
    const diagnosticsPromise = client.waitForDiagnostics(paintedUri);
    client.openDocument({ uri: paintedUri, text: paintedSource });
    const diagnostics = (await diagnosticsPromise).params.diagnostics;
    assert(diagnostics.length === 0, `painted theme fixture produced diagnostics: ${JSON.stringify(diagnostics)}`);
    const snapshot = await client.request("ss/editorSnapshot", { textDocument: { uri: paintedUri } });
    const find = (binding) => snapshot.shape_editing?.find((target) => target.binding === binding);
    const same = (actual, expected) => actual && Object.keys(expected).every((key) => actual[key] === expected[key]);
    const lineOf = (text, binding) => text.split("\n").find((line) => line.includes(`let ${binding} =`));
    const styleEdit = async (target, paints) => {
      const result = await client.request("ss/shapeStyleEdit", {
        textDocument: { uri: paintedUri },
        snapshot_id: snapshot.snapshot_id,
        page_id: target.page_id,
        node_id: target.node_id,
        ...paints,
      });
      assert(result.status === "ok", `ss/shapeStyleEdit failed: ${JSON.stringify(result)}`);
      return lineOf(applyProtocolEdits(paintedSource, result.workspace_edit?.changes?.[paintedUri] ?? []), target.binding);
    };

    const banded = find("banded");
    const gradientFill = { enabled: true, color: "#dbeafe", opacity: 1, paint: "linear" };
    const dashedStroke = { enabled: true, color: "#dc2626", width: 2, style: "dashed" };
    assert(
      same(banded?.fill, gradientFill) && same(banded.stroke, dashedStroke),
      `a theme gradient and dashed stroke were not shown: ${JSON.stringify(snapshot.shape_editing)}`,
    );
    assert(
      await styleEdit(banded, { fill: banded.fill, stroke: { ...banded.stroke, color: "#16a34a" } }) ===
        '  let banded = rectangle!(style = with { stroke = dashed_stroke(c"#16a34a", 2) })',
      "changing a stroke over a theme gradient wrote the fill",
    );
    assert(
      await styleEdit(banded, { fill: { ...banded.fill, color: "#f59e0b" }, stroke: banded.stroke }) ===
        '  let banded = rectangle!(style = with { fill = solid_fill(c"#f59e0b", 1) })',
      "changing a theme gradient did not write a solid fill",
    );

    const hatched = find("hatched");
    const dottedStroke = { enabled: true, color: "#334155", width: 3, style: "dotted" };
    assert(
      same(hatched?.fill, { enabled: true, color: "#0f766e", opacity: 1, paint: "pattern" }) &&
        same(hatched.stroke, dottedStroke),
      `a theme pattern and dotted stroke were not shown: ${JSON.stringify(hatched)}`,
    );
    const crossed = find("crossed");
    assert(same(crossed?.stroke, dottedStroke), `a line did not show the theme's dotted stroke: ${JSON.stringify(crossed)}`);
    assert(
      same(find("glowing")?.fill, { enabled: true, color: "#fef3c7", paint: "radial" }) &&
        same(find("glowing").stroke, { enabled: true, color: "#1f2937", width: 1.5, style: "dash_dot" }),
      `a theme radial gradient and dash-dot stroke were not shown: ${JSON.stringify(find("glowing"))}`,
    );
    assert(find("custom") === undefined, `a stroke with its own dash lengths was offered: ${JSON.stringify(find("custom"))}`);

    const page = snapshot.layout.pages.find((candidate) => candidate.name === "gradient");
    const result = await client.request("ss/insertShape", {
      textDocument: { uri: paintedUri },
      snapshot_id: snapshot.snapshot_id,
      page_id: page.id,
      kind: "rectangle",
      bounds: { x: 600, y: 300, width: 120, height: 80 },
      fill: { enabled: true, color: "#dbeafe", opacity: 1 },
      stroke: dashedStroke,
    });
    assert(result.status === "ok", `insertion over a theme gradient failed: ${JSON.stringify(result)}`);
    const inserted = applyProtocolEdits(paintedSource, result.workspace_edit?.changes?.[paintedUri] ?? []);
    assert(
      inserted.includes('let rectangle_item = rectangle!(width = 120, height = 80, style = with { fill = solid_fill(c"#dbeafe", 1) })\n'),
      `a new solid shape took the theme's gradient or restated its dashed stroke: ${inserted}`,
    );
  });
} finally {
  await rm(project, { recursive: true, force: true });
}
