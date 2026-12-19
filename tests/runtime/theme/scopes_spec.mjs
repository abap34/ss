import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import path from "node:path";
import { root, ssBin } from "../harness.mjs";
import { inputField } from "../../support/display.mjs";

const scratch = path.join(root, ".test-tmp/scoped-theme");
await mkdir(scratch, { recursive: true });
const cwd = await mkdtemp(path.join(scratch, "scopes-"));
const fixture = path.join(root, "tests/fixtures/runtime/theme/scopes/slide.ss");
function run(args, error) {
  const r = spawnSync(ssBin, args, { cwd, encoding: "utf8", timeout: 45000, killSignal: "SIGKILL" });
  assert.ifError(r.error);
  if (error) {
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, new RegExp(error));
    assert.doesNotMatch(r.stderr, /EvaluationFailed|UnscheduledPlacementReference/);
  } else assert.equal(r.status, 0, r.stderr);
}
async function source(text) {
  await writeFile(path.join(cwd, "input.ss"), text);
  return "input.ss";
}
async function json(args) {
  run([...args, "--output", "result.json"]);
  return JSON.parse(await readFile(path.join(cwd, "result.json"), "utf8"));
}
function parent(graph, prefix, ordinal = 0) {
  const units = graph.units.filter(u => u.kind.endsWith("statement") && u.source.startsWith(prefix));
  assert(units[ordinal], prefix);
  return units[ordinal].id;
}
const display = (g, p) => g.units.find(u => u.kind === "display" && u.producer === p && u.display_step === 0).id;
const edge = (g, from, to) => g.edges.some(e => e.from === from && e.to === to);
const text = dump => dump.nodes.filter(n => n.placement?.display.kind === "text");
try {
  const dump = await json(["debug", "dump", "--quiet", fixture]);
  assert.deepEqual(dump.diagnostics, []);
  const sizes = label => text(dump).filter(n => n.content === label)
    .sort((a, b) => dump.page_order.indexOf(a.placement.page) - dump.page_order.indexOf(b.placement.page))
    .map(n => n.render[n.render.kind].size);
  assert.deepEqual(sizes("Shared"), [21, 35, 21]);
  assert.deepEqual(sizes("Badge"), [13, 19]);
  assert.deepEqual(sizes("Subsection"), [27, 39]);
  assert.deepEqual(sizes("Same unit"), [35]);
  assert.deepEqual(sizes("return 1"), [22]);
  assert.deepEqual(sizes("Explicit"), [12]);
  const shared = text(dump).filter(n => n.content === "Shared");
  // An omitted style is the empty patch, which display resolves against the theme.
  assert(shared.every(n => {
    const style = inputField(n.placement.input, "style");
    return style.kind === "patch" && style.entries.length === 0;
  }));
  assert.deepEqual(shared[0].placement.input, shared[1].placement.input);
  assert(inputField(text(dump).find(n => n.content === "Explicit").placement.input, "style").kind === "record");
  const g = await json(["debug", "schedule", fixture]);
  const doc = parent(g, "appearance::theme(");
  const page = parent(g, "ui::setup!");
  assert(edge(g, doc, parent(g, "let large")));
  for (const [i, writer] of [doc, page, doc].entries()) {
    const construct = parent(g, "place!(shared)", i);
    assert(!edge(g, doc, construct) && !edge(g, page, construct));
    assert(edge(g, writer, display(g, construct)));
    assert(!edge(g, writer === doc ? page : doc, display(g, construct)));
  }
  // Display resolves every style against the theme in scope, so even a whole
  // style is displayed after the page's theme writer.
  const explicit = display(g, parent(g, 'text!("Explicit"'));
  assert(edge(g, page, explicit) && !edge(g, doc, explicit));
  run(["render", "--quiet", fixture, "--output", "scopes.pdf"]);
  assert.equal((await readFile(path.join(cwd, "scopes.pdf"))).subarray(0, 5).toString(), "%PDF-");

  // The footnote reads the page theme when its statement runs, so the
  // statement itself depends on the theme writers that reach it.
  await writeFile(path.join(cwd, "components.ss"), `import "./theme" as deck

fn footnote!(content: String) -> Placed<Text>
  let note = text!(content, deck::footnote_style(current_page().theme))
  ~ note.left == page.left + 80
  ~ note.bottom == page.bottom + 32
  return note
end
`);
  await writeFile(path.join(cwd, "theme.ss"), "fn footnote_style(t: Theme) -> TextStyle = t.text\n");
  const components = 'import "./components" using { footnote! }\n';
  const nested = await source(components + `fn setup!(t: Theme) -> Void
  theme(t)
  footnote!("Inside")
end
page local
  footnote!("Earlier in source")
  setup!(current_document().theme with { text.size = 13 })
end
document
  theme(Theme {} with { text.size = 9 })
end`);
  const nestedGraph = await json(["debug", "schedule", nested]);
  const chain = ["theme(", "setup!(", "footnote!("].map(prefix => parent(nestedGraph, prefix));
  assert(edge(nestedGraph, chain[0], chain[1]) && edge(nestedGraph, chain[1], chain[2]));
  assert(!edge(nestedGraph, chain[1], chain[1]));
  assert.deepEqual(nestedGraph.execution_order.filter(id => chain.includes(id)), chain);
  const notes = text(await json(["debug", "dump", "--quiet", nested]));
  assert.deepEqual(notes.map(n => [n.content, n.render.text.size]).sort(),
    [["Earlier in source", 13], ["Inside", 13]]);

  // Only paths reaching the footnote need the definition. Callers must
  // include early returns when deciding whether the page overrides the document.
  for (const [otherwise, fallback] of [["return", true], ["theme(Theme {} with { text.size = 17 })", false]]) {
    const input = await source(components + `fn choose!(flag: Bool) -> Void
  if flag
    theme(Theme {} with { text.size = 13 })
  else
    ${otherwise}
  end
  footnote!("Inside")
end
page first
  choose!(page_index(current_page()) == 1)
  footnote!("Outside first")
end
page second
  choose!(page_index(current_page()) == 1)
  footnote!("Outside second")
end
document
  theme(Theme {} with { text.size = 9 })
end`);
    const graph = await json(["debug", "schedule", input]);
    const writer = parent(graph, "theme(");
    for (const i of [0, 1]) {
      const set = parent(graph, "choose!(", i), outside = parent(graph, "footnote!(", i);
      // theme() patches the effective theme, which falls back to the document's.
      assert(edge(graph, writer, set));
      assert(edge(graph, set, outside));
      assert(!edge(graph, parent(graph, "choose!(", 1 - i), outside));
      assert.equal(edge(graph, writer, outside), fallback);
    }
    const placed = text(await json(["debug", "dump", "--quiet", input]));
    assert.deepEqual(placed.filter(n => n.content === "Inside").map(n => n.render.text.size).sort(),
      fallback ? [13] : [13, 17]);
    assert.equal(placed.find(n => n.content === "Outside first").render.text.size, 13);
    assert.equal(placed.find(n => n.content === "Outside second").render.text.size, fallback ? 9 : 17);
  }

  // Cached constant closures retain captures, but resolve page settings when called.
  for (const [module, enabled, type, payload] of [
    ["alpha", "true", "Number", "1"], ["beta", "false", "String", '"B"'],
  ]) {
    await writeFile(path.join(cwd, `${module}.ss`), `
      type Flags<T> { enabled: Bool item: T }
      fn capture<T>(value: T) -> () -> T = () |-> value
      const choice: () -> Flags<${type}> = capture(Flags<${type}> { enabled = ${enabled}, item = ${payload} })
      const current: () -> Theme = () |-> current_page().theme
      fn/! label(content: String) -> Text
        let options = choice()
        if options.enabled
          return text(content ++ " enabled", current().text)
        end
        return text(content ++ " disabled", current().text)
      end
    `);
  }
  const constantClosures = await source(`
    import "./alpha" as alpha
    import "./beta" as beta
    page first
      alpha::label!("Alpha")
      beta::label!("Beta")
      theme(Theme {} with { text.size = 18 })
    end
    page second
      alpha::label!("Alpha")
      beta::label!("Beta")
      theme(Theme {} with { text.size = 29 })
    end
  `);
  const constantOutput = await json(["debug", "dump", "--quiet", constantClosures]);
  for (const [index, size] of [18, 29].entries()) {
    const pageText = text(constantOutput).filter(n => n.placement.page === constantOutput.page_order[index]);
    assert.deepEqual(pageText.map(n => [n.content, n.render.text.size]),
      [["Alpha enabled", size], ["Beta disabled", size]]);
  }
  const constantGraph = await json(["debug", "schedule", constantClosures]);
  for (const index of [0, 1]) {
    const writer = parent(constantGraph, "theme(", index);
    for (const module of ["alpha", "beta"]) {
      const reader = parent(constantGraph, `${module}::label!`, index);
      assert(edge(constantGraph, writer, reader));
      assert(!edge(constantGraph, parent(constantGraph, "theme(", 1 - index), reader));
    }
  }

  const documentRead = await source(`fn apply(t: Theme) -> Void
  theme(t)
  current_document().horizontal_center_offset = current_document().theme.text.size
end
document
  apply(Theme {} with { text.size = 26 })
end
page first
  text!(to_string(current_document().horizontal_center_offset))
end`);
  assert.equal(text(await json(["debug", "dump", "--quiet", documentRead]))[0].content, "26");

  // Arguments run before omitted defaults and the callee's body. An earlier
  // argument reads the theme before a later argument defines it.
  const callOrder = `fn define() -> Number
  theme(Theme {} with { text.size = 27 })
  return 0
end
fn label!(n: Number, size: Number = current_page().theme.text.size) -> Placed<Text>
  return text!(to_string(size), current_page().theme.text)
end
page first
  label!(define())
end`;
  const [called] = text(await json(["debug", "dump", "--quiet", await source(callOrder)]));
  assert.deepEqual([called.content, called.render.text.size], ["27", 27]);
  const shown = callOrder.replace("text!(to_string(size)", "text!(to_string(n) ++ \" \" ++ to_string(size)");
  const [after] = text(await json(["debug", "dump", "--quiet", await source(shown.replace("label!(define())", "label!(define(), current_page().theme.text.size)"))]));
  assert.deepEqual([after.content, after.render.text.size], ["0 27", 27]);
  const [before] = text(await json(["debug", "dump", "--quiet", await source(shown.replace("label!(define())", "label!(current_page().theme.text.size, define())"))]));
  const [initial, defined] = before.content.split(" ");
  assert.notEqual(initial, "27");
  assert.deepEqual([defined, before.render.text.size], ["0", 27]);

  // The original cross-page reproducer had opposite directions for two
  // settings. These are separate graphs even if all the reads precede writes.
  const separate = await source(`page first
  text!(to_string(current_page().vertical_center_offset))
  current_page().vertical_center_offset = current_page().horizontal_center_offset
  current_page().horizontal_center_offset = 18
end
page second
  text!(to_string(current_page().horizontal_center_offset))
  current_page().horizontal_center_offset = current_page().vertical_center_offset
  current_page().vertical_center_offset = 42
end`);
  assert.deepEqual(text(await json(["debug", "dump", "--quiet", separate])).map(n => n.content).sort(), ["18", "42"]);

  // A conditional writer preceding a read is not a reason to wait for the
  // current unit. On the unwritten path the read sees the earlier writers
  // only: the document's theme, not a later theme() on the same page.
  for (const external of [false, true]) {
    const local = await source(components + `fn accent(enabled: Bool) -> Void
  if enabled
    theme(Theme {} with { text.size = 17 })
  end
end
fn panel!(enabled: Bool) -> Void
  accent(enabled)
  footnote!("Reference")
end
page first
  panel!(page_index(current_page()) == 2)
  ${external ? "theme(Theme {} with { text.size = 23 })" : ""}
end
page second
  panel!(page_index(current_page()) == 2)
end
document
  theme(Theme {} with { text.size = 12 })
end`);
    const graph = await json(["debug", "schedule", local]);
    const panel = parent(graph, "panel!(");
    const doc = graph.units.find(u => u.kind === "document_statement").id;
    assert(!edge(graph, panel, panel));
    assert(edge(graph, doc, panel));
    if (external) {
      const later = parent(graph, "theme(");
      assert(edge(graph, panel, later) && !edge(graph, later, panel));
    }
    const output = await json(["debug", "dump", "--quiet", local]);
    for (const [i, expected] of [12, 17].entries()) {
      const note = text(output).find(n => n.content === "Reference" && n.placement.page === output.page_order[i]);
      assert.equal(note.render.text.size, expected);
    }
  }

  const exclusive = await source(components + `fn panel!(emphasis: Bool) -> Void
  if not emphasis
    footnote!("Reference")
    return
  end
  theme(Theme {} with { text.size = 17 })
  footnote!("Reference")
end
page first
  panel!(page_index(current_page()) == 2)
end
page second
  panel!(page_index(current_page()) == 2)
end
document
  theme(Theme {} with { text.size = 12 })
end`);
  const branches = await json(["debug", "dump", "--quiet", exclusive]);
  for (const [i, expected] of [12, 17].entries()) {
    const only = text(branches).filter(n => n.placement.page === branches.page_order[i]);
    assert.deepEqual(only.map(n => n.render.text.size), [expected]);
  }

  const ordinary = await source(`fn position!(compact: Bool) -> Void
  if compact
    current_page().horizontal_center_offset = 18
  end
  let offset = current_page().horizontal_center_offset
  text!(to_string(offset))
end
page first
  position!(page_index(current_page()) == 2)
  current_page().horizontal_center_offset = 24
end
page second
  position!(page_index(current_page()) == 2)
end`);
  // position! may write the setting, so it reads only the earlier writers:
  // the later assignment on the first page does not reach it.
  const positioned = await json(["debug", "dump", "--quiet", ordinary]);
  for (const [i, expected] of ["0", "18"].entries()) {
    assert.deepEqual(text(positioned).filter(n => n.placement.page === positioned.page_order[i]).map(n => n.content), [expected]);
  }

  // Producing the callback can read a setting even when its selection is
  // empty. That read sees the theme before the unit's own theme() call.
  const reducer = `fn reducer(size: Number) -> (Number, Page) -> Number
  return (total: Number, p: Page) |-> total + size
end
fn setup() -> Void
  let empty = filter(pages(), (p: Page) |-> false)
  let f = fold(empty, 0, reducer(current_page().theme.text.size))
  theme(Theme {})
end
page first
  setup()
end`;
  run(["debug", "dump", "--quiet", await source(reducer)]);

  // A unit that reads the theme and then sets it sees the earlier theme, and
  // later units see the one it set.
  for (const [body, expected] of [
    ['footnote!("Too early")\n  theme(Theme {})', [["Too early", 12], ["24", 24]]],
    ['footnote!("Too early")\n  if page_index(current_page()) == 1\n    theme(Theme {})\n  end', [["Too early", 12], ["24", 24]]],
    ['if page_index(current_page()) == 1\n    theme(Theme {})\n  end\n  footnote!("Middle")\n  theme(Theme {})', [["Middle", 24], ["24", 24]]],
    ['theme(current_page().theme with { text.size = 18 })', [["18", 18]]],
    ['if page_index(current_page()) == 1\n    theme(current_page().theme with { text.size = 18 })\n  end', [["18", 18]]],
    ['let parent = current_page().theme\n  theme(parent)', [["12", 12]]],
  ]) {
    const name = body.includes("!(") ? "setup!" : "setup";
    const input = await source(components + `fn ${name}() -> Void\n  ${body}\nend\npage first\n  ${name}()\n  text!(to_string(current_page().theme.text.size))\nend\ndocument\n  theme(Theme {} with { text.size = 12 })\nend`);
    const placed = text(await json(["debug", "dump", "--quiet", input]));
    assert.deepEqual(placed.map(n => [n.content, n.render.text.size]), expected, body);
  }

  // An unknown condition may leave the page theme unset. Keep the parent
  // provider even when the conditional writer is present in the same graph.
  for (const [comparison, size] of [["== 1", 42], ["== 2", 23]]) {
    const input = await source(`fn maybe(flag: Bool) -> Void
  if not flag
    return
  end
  theme(Theme {} with { text.size = 42 })
end
page local
  text!("Conditional")
  maybe(page_index(current_page()) ${comparison})
end
document
  theme(Theme {} with { text.size = 23 })
end`);
    const graph = await json(["debug", "schedule", input]);
    const target = display(graph, parent(graph, 'text!("Conditional")'));
    assert(edge(graph, parent(graph, "maybe("), target));
    assert(edge(graph, parent(graph, "theme("), target));
    assert.equal(text(await json(["debug", "dump", "--quiet", input]))[0].render.text.size, size);
  }

  // An ordinary page query has a dynamic destination. A resolved placement
  // reference additionally rules out a dependency on the caller's page theme.
  for (const [destination, exact] of [
    ["first(filter(pages(), (p: Page) |-> page_index(p) == 2))", false],
    ["(*&destination::anchor).page", true],
  ]) {
    const cross = await source(`type Marker { label: String }
fn display(self: Placed<Marker>) -> Text = text(self.value.label, current_page().theme.text)
page caller
  place!(Marker { label = "Moved" }, target = ${destination})
  theme(Theme {} with { text.size = 16 })
end
page destination
  let anchor = text!("Anchor")
  theme(Theme {} with { text.size = 37 })
end`);
    const moved = text(await json(["debug", "dump", "--quiet", cross])).find(n => n.content === "Moved");
    assert.equal(moved.render.text.size, 37);

    const routes = await json(["debug", "schedule", cross]);
    const target = display(routes, parent(routes, "place!("));
    assert(edge(routes, parent(routes, "theme(", 1), target));
    if (exact) assert(!edge(routes, parent(routes, "theme("), target));
  }

  // A page that writes a setting reads its own value, not the document's;
  // reading the document's value explicitly depends on the document write.
  for (const [reader, fallback] of [["current_page().background", false], ["current_document().background", true]]) {
    const input = await source(`fn choose() -> Void
  current_page().background = solid_fill(c"#445566")
  let color = ${reader}
end
page local
  choose()
end
document
  current_document().background = solid_fill(c"#123456")
end`);
    const graph = await json(["debug", "schedule", input]);
    assert.equal(edge(graph, parent(graph, "current_document().background"), parent(graph, "choose(")), fallback);
  }

  // A document default is redundant only if every possible arm defines the
  // same page setting.
  for (const [last, fallback] of [['current_page().background = solid_fill(c"#445566")', false], ["current_page().horizontal_center_offset = 1", true]]) {
    const input = await source(`fn choose(flag: Bool) -> Void
  if flag
    current_page().background = solid_fill(c"#112233")
  else
    ${last}
  end
end
page first
  let color = current_page().background
  choose(page_index(current_page()) == 1)
end
document
  current_document().background = solid_fill(c"#123456")
end`);
    const graph = await json(["debug", "schedule", input]);
    const read = parent(graph, "let color");
    assert(edge(graph, parent(graph, "choose("), read));
    assert.equal(edge(graph, parent(graph, "current_document().background"), read), fallback);
  }

  // Repeated writes apply in source order; a patch applies to the theme so
  // far, and only the taken branch writes.
  for (const [test, size] of [["== 1", 40], ["== 2", 30]]) {
    const input = await source(`fn extra(flag: Bool) -> Void
  if flag
    theme(with { text.size = 40 })
  end
end
page first
  text!("Sized")
  theme(Theme {} with { text.size = 30 })
  extra(page_index(current_page()) ${test})
end`);
    await json(["debug", "schedule", input]);
    const result = await json(["debug", "dump", "--quiet", input]);
    assert.deepEqual(result.diagnostics, []);
    const sized = text(result).find(n => n.content === "Sized");
    assert.equal(sized.render[sized.render.kind].size, size);
  }
  const ordered = await source(`page a
  text!("Ordered")
  theme(with { text.size = 30 })
  theme(with { text.size = current_page().theme.text.size + 5 })
end
document
  theme(with { text.size = 20 })
  theme(with { text.line_height = 50 })
end`);
  const orderedDump = await json(["debug", "dump", "--quiet", ordered]);
  assert.deepEqual(orderedDump.diagnostics, []);
  const orderedText = text(orderedDump).find(n => n.content === "Ordered");
  assert.equal(orderedText.render[orderedText.render.kind].size, 35);
  assert.equal(orderedText.render[orderedText.render.kind].line_height, 50);

  for (const src of [
    'page a\n theme(current_page().theme)\nend',
    'document\n theme(current_document().theme)\nend',
    'page a\n theme(Theme {})\n theme(Theme {})\nend',
    'document\n theme(Theme {})\n theme(Theme {})\nend',
  ]) run(["debug", "dump", "--quiet", await source(src)]);

  for (const [src, diagnostic] of [
    ['page a\n theme(4)\nend', "TypeMismatch"],
    ['type Local { size: Number }\nfn display(self: Placed<Local>) -> Text\n theme(Theme {})\n return text("X")\nend\npage a\n place!(Local { size = 1 })\nend', "ImpureDisplayFunction"],
  ]) run(["debug", "dump", "--quiet", await source(src)], diagnostic);
} finally {
  await rm(cwd, { recursive: true, force: true });
}
