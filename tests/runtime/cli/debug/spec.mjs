#!/usr/bin/env node
import { spawn } from "node:child_process";
import { deepEqual, equal } from "node:assert/strict";
import { access, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { assert, ssBin } from "../../harness.mjs";

await testDebugDumpFormat();
await testDebugScheduleJson();
await testDebugLayoutTraceJson();
await testDebugLayoutTraceJsonAfterLayoutFailure();
await testDebugLayoutTraceStdoutAfterLayoutFailure();
await testDebugLayoutTracePreservesPreambleReadFailure();
await testDebugOutputWriteFailures();
await testDebugLayoutConflictsJson();
await testDebugLayoutConflictsDerivedCurrentPath();
await testDebugLayoutConflictsReportPlacementProblems();
await testDebugCommandsWriteStdoutWithoutOutput();

async function testDebugDumpFormat() {
  const project = await mkdtempProject("ss-debug-dump-format-");
  try {
    await writeFile(
      path.join(project, "slide.ss"),
      `fn shout(content: String) -> String = content ++ "!"
fn quiet(content: String) -> String = content
const title_text: String = "HH"
const closing: String = "end"
page one
let pair = place!(group(text("a"), text("b")))
text!(title_text)
end
page two
text!(shout(quiet(closing)))
end
`,
      "utf8",
    );
    const output = path.join(project, "dump.json");
    await runSs(["debug", "dump", "slide.ss", output], project);
    const dump = JSON.parse(await readFile(output, "utf8"));

    deepEqual(Object.keys(dump).slice(0, 2), ["schema", "kind"]);
    equal(dump.schema, 6);
    equal(dump.kind, "ss-dump");
    visitJson(dump, (key) => assert(/^[a-z][a-z0-9_]*$/.test(key), `dump key is not snake_case: ${key}`),
      (number) => assert(Math.abs(number * 1e4 - Math.round(number * 1e4)) < 1e-3, `dump number has more than four decimals: ${number}`));
    assert(dump.nodes.every((node) => !("payload_kind" in node)), "dump nodes still carry payload_kind");

    const pages = dump.page_order.map((id) => dump.nodes.find((node) => node.id === id));
    deepEqual(pages.map((page) => page.page_index), [1, 2], "page_index is one-based in page order");
    const parents = dump.contains.map((entry) => entry.parent);
    deepEqual(parents, [...parents].sort((a, b) => a - b), `contains is not sorted by parent: ${parents}`);
    assert(parents.length > 2, `expected containment under several parents: ${parents}`);
    const rootPages = dump.placement_roots.map((entry) => entry.page);
    deepEqual(rootPages, [...rootPages].sort((a, b) => a - b), `placement_roots is not sorted by page: ${rootPages}`);
    const user = dump.functions.filter((item) => item.module_id === dump.project_module_id).map((item) => item.name);
    deepEqual(user, ["quiet", "shout"], "user functions are sorted by name");
    deepEqual(dump.constants.filter((item) => item.module_id === dump.project_module_id).map((item) => item.name), ["closing", "title_text"]);

    // Measurements use the page's convention: y grows upwards from the
    // bottom of the measured box. "HH" has no descenders, so its ink starts
    // at the baseline.
    const heading = dump.nodes.find((node) => node.content === "HH");
    const measurement = heading.measurement;
    assert(measurement.first_baseline > 0 && measurement.first_baseline < measurement.logical_bounds.height,
      `baseline outside the measured box: ${JSON.stringify(measurement)}`);
    assert(Math.abs(measurement.ink_bounds.y - measurement.first_baseline) < 1,
      `ink bounds are not measured upwards from the bottom: ${JSON.stringify(measurement)}`);
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

function visitJson(value, onKey, onNumber) {
  if (typeof value === "number") onNumber(value);
  if (Array.isArray(value)) {
    for (const item of value) visitJson(item, onKey, onNumber);
  } else if (value !== null && typeof value === "object") {
    for (const [key, item] of Object.entries(value)) {
      onKey(key);
      visitJson(item, onKey, onNumber);
    }
  }
}

async function testDebugScheduleJson() {
  const project = await mkdtempProject("ss-debug-schedule-");
  try {
    await writeDeck(project);
    const output = path.join(project, "execution.json");
    await runSs(["debug", "schedule", "slide.ss", "--output", output], project);

    const payload = JSON.parse(await readFile(output, "utf8"));
    assert(payload.schema === 1, `unexpected schedule schema: ${JSON.stringify(payload)}`);
    assert(payload.kind === "ss-schedule-trace", `unexpected schedule kind: ${JSON.stringify(payload)}`);
    assert(Array.isArray(payload.units), "schedule trace should include units");
    assert(Array.isArray(payload.edges), "schedule trace should include edges");
    assert(Array.isArray(payload.execution_order), "schedule trace should include execution_order");
    assert(payload.units.length > 0, "schedule trace should include at least one scheduled unit");
    assert(payload.execution_order.length === payload.units.length, "execution order should cover all units");
    assert(payload.units.some((unit) => unit.source.includes("text!")), "schedule trace should include source text");
    const edgeKinds = new Set(payload.edges.map((edge) => edge.kind));
    assert(edgeKinds.has("dependency"), `schedule trace should include dependency edges: ${JSON.stringify(payload.edges)}`);
    for (const kind of edgeKinds) {
      assert(kind === "dependency", `unexpected schedule edge kind: ${kind}`);
    }
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutTraceJson() {
  const project = await mkdtempProject("ss-debug-layout-trace-");
  try {
    await writeDeck(project);
    const output = path.join(project, "layout-trace.json");
    await runSs(["debug", "layout", "trace", "slide.ss", "--output", output], project);

    const payload = JSON.parse(await readFile(output, "utf8"));
    assert(payload.schema === 2, `unexpected layout trace schema: ${JSON.stringify(payload)}`);
    assert(payload.kind === "ss-layout-trace", `unexpected layout trace kind: ${JSON.stringify(payload)}`);
    assert(Array.isArray(payload.events), "layout trace should include events");
    assert(payload.events.length > 0, "layout trace should include at least one event");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutTraceJsonAfterLayoutFailure() {
  const project = await mkdtempProject("ss-debug-layout-trace-failure-");
  try {
    await writeConflictDeck(project);
    const output = path.join(project, "layout-trace.json");
    const result = await spawnCollect(ssBin, ["debug", "layout", "trace", "slide.ss", "--output", output], project);
    const diagnostic = `${result.stdout}\n${result.stderr}`;
    assert(result.code !== 0, "layout trace should preserve the layout failure");
    assert(diagnostic.includes("ConstraintConflict:"), `layout failure omitted its primary diagnostic:\n${diagnostic}`);

    const payload = JSON.parse(await readFile(output, "utf8"));
    assert(payload.schema === 2, `unexpected failed layout trace schema: ${JSON.stringify(payload)}`);
    assert(payload.kind === "ss-layout-trace", `unexpected failed layout trace kind: ${JSON.stringify(payload)}`);
    assert(Array.isArray(payload.events), "failed layout trace should include an events array");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutTraceStdoutAfterLayoutFailure() {
  const project = await mkdtempProject("ss-debug-layout-trace-stdout-failure-");
  try {
    await writeConflictDeck(project);
    const result = await spawnCollect(ssBin, ["debug", "layout", "trace", "--quiet", "slide.ss"], project);
    assert(result.code !== 0, "layout trace should preserve the layout failure");
    assert(result.stderr.includes("ConstraintConflict:"), `layout failure omitted its primary diagnostic:\n${result.stderr}`);
    // The failed layout is solved again for its explanation; stdout still
    // holds exactly one JSON document.
    const payload = JSON.parse(result.stdout);
    assert(payload.kind === "ss-layout-trace", `unexpected failed layout trace kind: ${JSON.stringify(payload.kind)}`);
    assert(Array.isArray(payload.events) && payload.events.length > 0, "failed layout trace on stdout should include events");
    equal(result.stdout.split('"kind":"ss-layout-trace"').length - 1, 1, "stdout holds more than one layout trace");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutTracePreservesPreambleReadFailure() {
  const project = await mkdtempProject("ss-debug-layout-trace-preamble-failure-");
  try {
    const preamblePath = path.join(project, "preamble.tex");
    const outputPath = path.join(project, "layout-trace.json");
    await mkdir(preamblePath);
    await writeFile(
      path.join(project, "slide.ss"),
      `import std:assets using { read_text }

page formula
text!("Inline $\\ArchiveMacro$ fallback", TextStyle {}, latex_config = LatexConfig { preamble = read_text("preamble.tex") })
end

`,
      "utf8",
    );

    const result = await spawnCollect(
      ssBin,
      ["debug", "layout", "trace", "slide.ss", "--output", outputPath],
      project,
    );
    const output = `${result.stdout}\n${result.stderr}`;
    assert(result.code !== 0, "layout trace should fail when its LaTeX preamble path is a directory");
    assert(output.includes("ReadTextFailed:"), `preamble failure did not produce a source diagnostic:\n${output}`);
    assert(output.includes("could not read preamble.tex"), `preamble failure omitted its operation:\n${output}`);
    assert(output.includes(preamblePath), `preamble failure omitted the resolved path:\n${output}`);
    assert(output.includes("file was expected"), `preamble failure omitted the actual cause:\n${output}`);
    assert(!output.includes("LayoutTraceWriteFailed:"), `preamble input failure was mislabeled as trace output failure:\n${output}`);
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugOutputWriteFailures() {
  try {
    await access("/dev/full");
  } catch {
    return;
  }

  const project = await mkdtempProject("ss-debug-output-failure-");
  try {
    await writeDeck(project);
    for (const testCase of [
      {
        label: "schedule trace",
        args: ["debug", "schedule", "slide.ss", "--output", "/dev/full"],
        code: "ScheduleTraceWriteFailed:",
      },
      {
        label: "layout trace",
        args: ["debug", "layout", "trace", "slide.ss", "--output", "/dev/full"],
        code: "LayoutTraceWriteFailed:",
      },
    ]) {
      const result = await spawnCollect(ssBin, testCase.args, project);
      const output = `${result.stdout}\n${result.stderr}`;
      assert(result.code !== 0, `${testCase.label} should fail when the destination cannot accept data`);
      assert(output.includes(testCase.code), `${testCase.label} failure omitted its operation:\n${output}`);
      assert(output.includes("/dev/full"), `${testCase.label} failure omitted the output path:\n${output}`);
      assert(
        output.includes("no free space") || output.includes("permission denied"),
        `${testCase.label} failure omitted the operating-system reason:\n${output}`,
      );
      assert(!/\bTraceWriteFailed\b/.test(output), `${testCase.label} leaked the old internal error name:\n${output}`);
    }
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutConflictsJson() {
  const project = await mkdtempProject("ss-debug-layout-conflicts-json-");
  try {
    await writeConflictDeck(project);
    const output = path.join(project, "layout-conflicts.json");
    await runSs(["debug", "layout", "conflicts", "slide.ss", "--output", output], project);

    const payload = JSON.parse(await readFile(output, "utf8"));
    assert(payload.schema === 4, `unexpected conflict schema: ${JSON.stringify(payload)}`);
    assert(payload.kind === "ss-layout-conflicts", `unexpected conflict kind: ${JSON.stringify(payload)}`);
    assert(Array.isArray(payload.pages), "conflict report should include pages");
    assert(payload.pages.every((page) => typeof page.speaker_notes === "string" && !("notes" in page)), `pages should name their notes speaker_notes: ${JSON.stringify(payload.pages)}`);
    visitJson(payload, (key) => assert(/^[a-z][a-z0-9_]*$/.test(key), `conflict report key is not snake_case: ${key}`), () => {});
    assert(Array.isArray(payload.objects), "conflict report should include objects");
    assert(!("anchors" in payload), "conflict report should omit redundant anchor expansions");
    assert(Array.isArray(payload.relations), "conflict report should include relations");
    assert(Array.isArray(payload.failures), "conflict report should include failures");
    assert(payload.failures.length > 0, "conflict report should include at least one failure");
    assert(payload.failures.some((failure) => failure.reason === "anchor_value_conflict"), `expected anchor conflict: ${JSON.stringify(payload.failures)}`);
    assert(payload.failures.some((failure) => failure.propagation?.paths?.some((path) => path.lines?.some((line) => line.includes("→")))), `expected propagation path: ${JSON.stringify(payload.failures)}`);
    assert(payload.failures.every((failure) => !("difference" in failure)), `difference should not be exposed in conflict reports: ${JSON.stringify(payload.failures)}`);
    assert(payload.failures.some((failure) => failure.propagation?.paths?.some((path) => path.sources?.some((source) => typeof source === "string" && source.length > 0))), `expected propagation source: ${JSON.stringify(payload.failures)}`);
    assert(payload.failures.every((failure) => failure.propagation?.paths?.every((path) => path.lines?.every((line) => !line.includes("[source:"))) ?? true), `source markup leaked into propagation lines: ${JSON.stringify(payload.failures)}`);
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function testDebugLayoutConflictsDerivedCurrentPath() {
  const project = await mkdtempProject("ss-debug-layout-conflicts-derived-");
  try {
    await writeFile(
      path.join(project, "slide.ss"),
      `page broken
let a = text!("A")
~ a.left == page.left + 72
~ a.width == 300
~ a.right == page.right - 72
end
`,
      "utf8",
    );
    const output = path.join(project, "layout-conflicts.json");
    await runSs(["debug", "layout", "conflicts", "slide.ss", "--output", output], project);

    const payload = JSON.parse(await readFile(output, "utf8"));
    assert(payload.failures.length === 1, `derived current conflict should be merged: ${JSON.stringify(payload.failures)}`);
    const current = payload.failures[0].propagation?.paths?.find((path) => path.title === "current value");
    assert(current, `current value propagation missing: ${JSON.stringify(payload.failures[0])}`);
    assert(current.lines.some((line) => line === "page.left = 0"), `current propagation should start from page.left: ${JSON.stringify(current)}`);
    const leftIndex = current.lines.findIndex((line) => line.includes(".left = page.left + 72 = 72"));
    const rightIndex = current.lines.findIndex((line) => line.includes("a.right = a.left + 300 = 372"));
    assert(leftIndex >= 0 && typeof current.sources?.[leftIndex] === "string", `current propagation should include left constraint source: ${JSON.stringify(current)}`);
    assert(rightIndex >= 0 && typeof current.sources?.[rightIndex] === "string", `current propagation should include width-derived right source: ${JSON.stringify(current)}`);
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function writeDeck(project) {
  await writeFile(
    path.join(project, "slide.ss"),
    `page one
text!("hello")
text!("world")
let item = text!("old")
text!(item.value.content.source)
end
`,
    "utf8",
  );
}

async function testDebugLayoutConflictsReportPlacementProblems() {
  const project = await mkdtempProject("ss-debug-layout-problems-json-");
  try {
    // Text overflow is measured from glyph ink, which varies with the
    // installed fonts; a filled shape without a stroke draws exactly its frame.
    await writeFile(
      path.join(project, "slide.ss"),
      `import std:graphics using { rectangle, solid_fill, no_stroke }
page one
let item = rectangle!(style = with { fill = solid_fill(c"#2563eb"), stroke = no_stroke() })
~ item.left == page.left - 40
end
`,
      "utf8",
    );
    const output = path.join(project, "layout-conflicts.json");
    await runSs(["debug", "layout", "conflicts", "slide.ss", "--output", output], project);
    const payload = JSON.parse(await readFile(output, "utf8"));
    const item = payload.objects.find((object) => object.location?.line === 3);
    assert(item, `the report omitted the placement: ${JSON.stringify(payload.objects)}`);
    const overflow = payload.problems.find((problem) => problem.code === "PageOverflow");
    assert(overflow, `the report omitted the page overflow: ${JSON.stringify(payload.problems)}`);
    equal(overflow.node_id, item.id);
    equal(overflow.page_id, item.page_id);
    equal(overflow.severity, "warning");
    assert(Math.abs(overflow.overflow_left - 40) < 0.01, `unexpected overflow: ${JSON.stringify(overflow)}`);
    equal(overflow.overflow_right, 0);
    assert(payload.failures.length === 0, "a page overflow is not a constraint failure");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function writeConflictDeck(project) {
  await writeFile(
    path.join(project, "slide.ss"),
    `page one
let item = text!("conflict")
~ item.left == page.left + 80
~ item.left == page.left + 120
end
`,
    "utf8",
  );
}

async function testDebugCommandsWriteStdoutWithoutOutput() {
  const project = await mkdtempProject("ss-debug-stdout-");
  try {
    await writeDeck(project);
    for (const [command, kind] of [
      [["debug", "dump"], "ss-dump"],
      [["debug", "schedule"], "ss-schedule-trace"],
      [["debug", "layout", "trace"], "ss-layout-trace"],
      [["debug", "layout", "conflicts"], "ss-layout-conflicts"],
    ]) {
      const result = await runSs([...command, "--quiet", "slide.ss"], project);
      const payload = JSON.parse(result.stdout);
      assert(payload.kind === kind, `${command.join(" ")} wrote ${payload.kind} to stdout`);
      assert(result.stderr === "", `${command.join(" ")} --quiet wrote to stderr:\n${result.stderr}`);
    }
    const files = (await readdir(project)).filter((name) => name !== "slide.ss");
    deepEqual(files, [], "a debug command without --output wrote a file");
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}

async function mkdtempProject(prefix) {
  return mkdtemp(path.join(os.tmpdir(), prefix));
}

async function runSs(args, cwd) {
  const result = await spawnCollect(ssBin, args, cwd);
  if (result.code !== 0) {
    throw new Error(`ss ${args.join(" ")} failed with ${result.code}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}`);
  }
  return result;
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
