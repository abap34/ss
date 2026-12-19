#!/usr/bin/env node
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { assert, ssBin } from "../harness.mjs";
import { singlePagePdfAsset } from "../../support/assets/pdf.mjs";

await testWrappedTextUsesConstrainedWidthForDiagnostics();
await testMarkdownTableUsesConstrainedWidthForDiagnostics();
await testChromeStrokeStaysInsideFrameForDiagnostics();
await testTooSmallFixedFrameReportsConstraints();
await testTooSmallDisplayFrameReportsPlacementConstraints();
await testPdfShrinksIntoFixedFrame();

async function testWrappedTextUsesConstrainedWidthForDiagnostics() {
  const project = await mkdtempProject("ss-frame-too-small-wrapped-text-");
  try {
    await writeSlide(
      project,
      `page wrapped_ok
  let body = text!("This is a deliberately long paragraph that should wrap inside the fixed width frame without reporting frame too small.", TextStyle {} with {
    size = 22
    line_height = 30
  })
  ~ body.left == page.left + 100
  ~ body.right == body.left + 260
  ~ body.top == page.top - 120
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "wrapped-ok.pdf", diagnosticsPath);
    assertCleanFrameDiagnostics(result, diagnosticsPath, "wrapped text should not be compared against its unwrapped natural width");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testMarkdownTableUsesConstrainedWidthForDiagnostics() {
  const project = await mkdtempProject("ss-frame-too-small-table-");
  try {
    await writeSlide(
      project,
      `page table_ok
  let body_content = <<
**Observed \`kernel_seidel_2d\` updates**

| Applications | Metric 1 | Metric 2 | Metric 3 |
| ---: | ---: | ---: | ---: |
| 630 | 475 | 472 | 335 |

Repeated updates continue along the same edge after the older state is processed.
>>
  let body = text!(body_content, TextStyle {} with {
    size = 16
    line_height = 22
    markdown.table.cell_padding_x = 7
    markdown.table.cell_padding_y = 5
    markdown.table.grid.width = 0.8
  })

  ~ body.left == page.left + 642
  ~ body.right == page.right - 96
  ~ body.top == page.top - 160
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "table-ok.pdf", diagnosticsPath);
    assertCleanFrameDiagnostics(result, diagnosticsPath, "markdown table borders and ink overhang should not create false frame warnings");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testChromeStrokeStaysInsideFrameForDiagnostics() {
  const project = await mkdtempProject("ss-frame-too-small-chrome-");
  try {
    await writeSlide(
      project,
      `page chrome_ok
  let panel = code!("", "plain", CodeStyle {} with {
    box.fill = solid_fill(c"0.97,0.98,1")
    box.stroke = solid_stroke(c"0.80,0.84,0.90", 2)
    box.radius = 12
  })
  ~ panel.left == page.left + 52
  ~ panel.right == page.right - 52
  ~ panel.top == page.top - 160
  ~ panel.bottom == panel.top - 120
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "chrome-ok.pdf", diagnosticsPath);
    assertCleanFrameDiagnostics(result, diagnosticsPath, "chrome stroke should be drawn inside the fixed frame");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testTooSmallFixedFrameReportsConstraints() {
  const project = await mkdtempProject("ss-frame-too-small-fixed-");
  try {
    await writeSlide(
      project,
      `page too_small
  let body = text!("SupercalifragilisticexpialidociousSupercalifragilisticexpialidocious", TextStyle {} with {
    size = 24
    line_height = 30
  })
  ~ body.left == page.left + 100
  ~ body.right == body.left + 120
  ~ body.top == page.top - 120
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "too-small.pdf", diagnosticsPath);
    const output = combinedOutput(result);
    assert(result.code === 0, `render should succeed with a layout warning:\n${output}`);
    assert(output.includes("FrameTooSmall"), `fixed undersized frame should report FrameTooSmall:\n${output}`);
    assert(!/\breason\b/.test(output), `FrameTooSmall output should not include a fixed reason field:\n${output}`);
    assert(output.includes("horizontal frame fixed by"), `diagnostic should explain which horizontal constraints fixed the frame:\n${output}`);
    assert(output.includes("~ body.left == page.left + 100"), `diagnostic should cite the left constraint source:\n${output}`);
    assert(output.includes("~ body.right == body.left + 120"), `diagnostic should cite the right constraint source:\n${output}`);

    const payload = JSON.parse(await readFile(diagnosticsPath, "utf8"));
    const frameTooSmall = payload.diagnostics.find((diagnostic) => diagnostic.code === "FrameTooSmall");
    assert(frameTooSmall, `diagnostics JSON should contain FrameTooSmall: ${JSON.stringify(payload)}`);
    assert(frameTooSmall.severity === "warning", `FrameTooSmall should be a warning: ${JSON.stringify(frameTooSmall)}`);
    assert(
      /^the constraints fix the frame at 120 by [\d.]+, but its content needs [\d.]+ by [\d.]+$/.test(frameTooSmall.message),
      `FrameTooSmall message should state the frame and the content size without its code: ${frameTooSmall.message}`,
    );
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

// A placement whose type has a display function lays the displayed value out
// in its own frame, so the author's constraints on the placement fix the frame
// that the displayed content must fit.
async function testTooSmallDisplayFrameReportsPlacementConstraints() {
  const project = await mkdtempProject("ss-frame-too-small-display-");
  try {
    await writeSlide(
      project,
      `type Note {
  body: String
}

fn display(self: Placed<Note>) -> Text
  return text(self.value.body, TextStyle {} with { size = 24, line_height = 30 })
end

fn/! note(body: String) -> Note
  return Note { body = body }
end

page too_small
  let card = note!("SupercalifragilisticexpialidociousSupercalifragilisticexpialidocious")
  ~ card.left == page.left + 100
  ~ card.right == card.left + 120
  ~ card.top == page.top - 120
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "display-frame.pdf", diagnosticsPath);
    const output = combinedOutput(result);
    assert(result.code === 0, `render should succeed with a layout warning:\n${output}`);
    assert(output.includes("horizontal frame fixed by"), `diagnostic should explain the horizontal constraints:\n${output}`);
    assert(output.includes("~ card.right == card.left + 120"), `diagnostic should cite the constraint on the placement:\n${output}`);

    const payload = JSON.parse(await readFile(diagnosticsPath, "utf8"));
    const frameTooSmall = payload.diagnostics.filter((diagnostic) => diagnostic.code === "FrameTooSmall");
    assert(frameTooSmall.length === 1, `the displayed text should report FrameTooSmall once: ${JSON.stringify(payload.diagnostics)}`);
    assert(
      /^the constraints fix the frame at 120 by 30, but its content needs [\d.]+ by 30$/.test(frameTooSmall[0].message),
      `FrameTooSmall should compare the placement frame with the displayed text: ${frameTooSmall[0].message}`,
    );
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

// An image or PDF page is drawn at the largest size up to its scale that fits
// its frame, so a fixed frame smaller than the page does not overflow.
async function testPdfShrinksIntoFixedFrame() {
  const project = await mkdtempProject("ss-frame-too-small-pdf-");
  try {
    await writeFile(path.join(project, "asset.pdf"), singlePagePdfAsset(200, 100));
    await writeSlide(
      project,
      `import std:assets using { ImageStyle }

page shrunk
  let asset = pdf!("asset.pdf", style = ImageStyle {} with { scale = 1 })
  ~ asset.left == page.left + 100
  ~ asset.right == asset.left + 80
  ~ asset.top == page.top - 120
  ~ asset.bottom == asset.top - 40
end
`,
    );

    const diagnosticsPath = path.join(project, "diagnostics.json");
    const result = await render(project, "pdf-frame.pdf", diagnosticsPath);
    await assertCleanFrameDiagnostics(result, diagnosticsPath, "a PDF page should shrink into its fixed frame");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function assertCleanFrameDiagnostics(result, diagnosticsPath, label) {
  const output = combinedOutput(result);
  assert(result.code === 0, `render failed while checking ${label}:\n${output}`);
  assert(!output.includes("FrameTooSmall"), `${label}:\n${output}`);
  assert(!output.includes("PageOverflow"), `${label}:\n${output}`);

  const payload = JSON.parse(await readFile(diagnosticsPath, "utf8"));
  const unexpected = payload.diagnostics.filter((diagnostic) =>
    diagnostic.code === "FrameTooSmall" ||
    diagnostic.code === "PageOverflow");
  assert(unexpected.length === 0, `${label}: unexpected diagnostics ${JSON.stringify(unexpected)}`);
}

async function render(project, outputName, diagnosticsPath) {
  return await spawnCollect(ssBin, [
    "render",
    "slide.ss",
    outputName,
    "--diagnostics-json",
    diagnosticsPath,
  ], project);
}

async function writeSlide(project, source) {
  await writeFile(path.join(project, "slide.ss"), source, "utf8");
}

function combinedOutput(result) {
  return `${result.stdout}\n${result.stderr}`;
}

async function spawnCollect(command, args, cwd) {
  return await new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", reject);
    child.on("close", (code) => resolve({ code: code ?? -1, stdout, stderr }));
  });
}

async function mkdtempProject(prefix) {
  return mkdtemp(path.join(os.tmpdir(), prefix));
}
