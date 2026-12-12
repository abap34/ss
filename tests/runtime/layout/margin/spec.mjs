#!/usr/bin/env node
// Page settings the kernel reads: margins bound flowed objects, the
// background paints the page, and the overflow policy decides whether
// objects that leave the page are reported.
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { assert, ssBin } from "../../harness.mjs";

const pageWidth = 1280;
const pageHeight = 720;

await testMarginsBoundFlowedObjects();
await testCenteredFlowStaysBetweenVerticalMargins();
await testOverflowPolicyAndBackground();

async function testMarginsBoundFlowedObjects() {
  const dump = await dumpSource(`document
  margin(with { left = 40 })
end
page inherited
  text!("Inherited text that is long enough to wrap between the margins of the page and more words here")
end
page local
  margin(with { left = 200, right = 160, top = 100 })
  vflow(VerticalFlow.top)
  text!("Local text")
end
page right
  margin(with { right = 64 })
  hflow(HorizontalFlow.right)
  text!("Right")
end
`);
  const inherited = node(dump, "Inherited text that is long enough to wrap between the margins of the page and more words here");
  near(inherited.x, 40, "document margin sets the left edge");
  // The right margin keeps its default.
  near(inherited.x + inherited.width, pageWidth - 80, "wrapped text grows to the right margin");

  const local = node(dump, "Local text");
  near(local.x, 200, "page margin overrides the document's");
  near(local.width, pageWidth - 200 - 160, "flow width lies between both margins");
  near(local.y + local.height, pageHeight - 100, "top flow starts below the top margin");

  const right = node(dump, "Right");
  near(right.x + right.width, pageWidth - 64, "right flow ends at the right margin");
}

async function testCenteredFlowStaysBetweenVerticalMargins() {
  const dump = await dumpSource(`page centered
  margin(with { top = 40, bottom = 200 })
  text!("Centered")
end
`);
  const centered = node(dump, "Centered");
  // The stack centers between the bottom margin (200) and the top one (680).
  near(centered.y + centered.height / 2, (200 + pageHeight - 40) / 2, "centered stack lies midway between the margins");
}

async function testOverflowPolicyAndBackground() {
  const source = `page warned
  let label = rectangle!(100, 40)
  ~ label.left == page.right + 10
end
page ignored
  overflow(OverflowPolicy.ignore)
  background(solid_fill(c"#123456"))
  let label = rectangle!(100, 40)
  ~ label.left == page.right + 10
end
`;
  const dump = await dumpSource(source);
  const ignored = pageByName(dump, "ignored");
  assert(ignored.fields.overflow === "ignore", `overflow writes the page setting: ${JSON.stringify(ignored.fields)}`);
  const warned = pageByName(dump, "warned");
  const overflowing = (dump.diagnostics ?? []).filter(item => item.code === "PageOverflow");
  assert(overflowing.some(item => item.page_id === warned.id), `the default policy reports objects outside the page: ${JSON.stringify(dump.diagnostics)}`);
  assert(overflowing.every(item => item.page_id !== ignored.id), `the ignore policy reports nothing: ${JSON.stringify(overflowing)}`);
  assert(ignored.fields.background !== undefined, `background writes the page setting: ${JSON.stringify(ignored.fields)}`);
}

function node(dump, content) {
  const found = dump.nodes.find(item => item.content === content);
  assert(found, `missing node ${content}`);
  return found;
}

function pageByName(dump, name) {
  const found = dump.nodes.find(item => item.kind === "page" && item.name === name);
  assert(found, `missing page ${name}`);
  return found;
}

function near(actual, expected, message) {
  assert(Math.abs(actual - expected) <= 0.5, `${message}: expected ${expected}, got ${actual}`);
}

async function dumpSource(source) {
  const project = await mkdtemp(path.join(os.tmpdir(), "ss-layout-margin-"));
  try {
    await writeFile(path.join(project, "slide.ss"), source, "utf8");
    const result = await run(ssBin, ["debug", "dump", "--quiet", "slide.ss", "dump.json"], project);
    assert(result.code === 0 || result.code === 1, `dump failed:\n${result.stdout}${result.stderr}`);
    return JSON.parse(await readFile(path.join(project, "dump.json"), "utf8"));
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

function run(command, args, cwd) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", chunk => { stdout += chunk; });
    child.stderr.on("data", chunk => { stderr += chunk; });
    child.on("error", reject);
    child.on("close", code => resolve({ code, stdout, stderr }));
  });
}
