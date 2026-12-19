import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, writeFile, readFile, rm } from 'node:fs/promises';
import path from 'node:path';
import { root, ssBin } from '../harness.mjs';

const scratch = path.join(root, '.test-tmp/stdlib');
await mkdir(scratch, { recursive: true });
const project = await mkdtemp(path.join(scratch, 'api-'));
async function dump(source) {
  await writeFile(path.join(project, 'slide.ss'), source);
  const result = spawnSync(ssBin, ['debug', 'dump', '--quiet', 'slide.ss', 'dump.json'], { cwd: project, encoding: 'utf8', timeout: 30000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(await readFile(path.join(project, 'dump.json'), 'utf8'));
}
try {
  const lines = await dump(`import std:text as text_api
page first
text!("A" ++ newline ++ "B", markup = TextMarkup.plain)
text!("C" ++ text_api::newline ++ "D", markup = TextMarkup.plain)
text!(join(pages(), newline, (p: Page) |-> to_string(page_index(p))), markup = TextMarkup.plain)
text!("A\\nB", markup = TextMarkup.plain)
end
page second
end
`);
  for (const content of ['A\nB', 'C\nD', '1\n2', 'A\\nB']) {
    assert(lines.nodes.some(n => n.content === content), `Missing literal string content: ${JSON.stringify(content)}`);
  }

  const literal = await dump(`page text
text!("**Literal**", markup = TextMarkup.plain)
text!("**Formatted**")
text("Unplaced")
heading!("Third level", 3, TextStyle {})
end
`);
  const raw = literal.nodes.find(n => n.content === '**Literal**');
  const formatted = literal.nodes.find(n => n.content === '**Formatted**');
  assert(raw && formatted);
  assert(raw.width > 20 && raw.height > 10, "Literal text must have rendered dimensions");
  assert.equal(raw.placement.input.type.name, 'Text');
  assert.equal(raw.placement.input.fields.find(f => f.name === 'content').value.fields.find(f => f.name === 'markup').value.case, 'plain');
  assert.deepEqual(formatted.placement.input.fields.find(f => f.name === 'style').value.entries, []);
  assert(formatted.blocks?.length, "the default display style parses Markdown");
  assert(!literal.nodes.some(n => n.content === 'Unplaced'));
  const headingInput = literal.nodes.find(n => n.placement?.input.type?.name === 'Heading').placement.input;
  assert.equal(headingInput.fields.find(f => f.name === 'level').value.value, 3);

  const nested = await dump(`page nested
place!(text("**Styled**", TextStyle {} with {
  markdown.table.cell_padding_x = 13
  markdown.quote.box.padding_y = 11
  markdown.quote.indent = 9
  markdown.table.alternate_row_fill = solid_fill(c"#ff0000")
  markdown.highlight = Fill {}
  math.scale = 1.4
  box.padding_x = 5
  box.bottom_rule.offset = -3
}) with { code = with {
  size = 17
  box.padding_x = 21
  colors.keyword = c"#123456"
} })
text!("Default")
end
`);
  const customPaint = nested.nodes.find(n => n.content === '**Styled**').render.text;
  assert.equal(customPaint.code.size, 17);
  assert.equal(customPaint.code.box.padding_x, 21);
  assert.deepEqual(customPaint.code.colors.keyword, [18 / 255, 52 / 255, 86 / 255].map(v => Math.round(v * 10000) / 10000));
  assert.equal(customPaint.markdown.table.cell_padding_x, 13);
  assert.equal(customPaint.markdown.quote.box.padding_y, 11);
  assert.equal(customPaint.math.scale, 1.4);
  assert.equal(customPaint.markdown.quote.indent, 9);
  assert.deepEqual(customPaint.markdown.table.alternate_row_fill.color, [1, 0, 0]);
  assert.equal(customPaint.markdown.highlight, null);
  // The box behind the text is `render.box`, as `TextStyle.box` is.
  const customBox = nested.nodes.find(n => n.content === '**Styled**').render.box;
  assert.equal(customBox.padding_x, 5);
  assert.equal(customBox.bottom_rule.offset, -3);
  assert.equal(nested.nodes.find(n => n.content === 'Default').render.text.code.box.padding_x, 12);

  const parts = await dump(`import std:text as text_api
type Illustration { body: Shape caption: String }
fn display(self: Placed<Illustration>) -> Group<Shape, text_api::Text>
  return (self.value.body // text_api::text(self.value.caption)) with { gap = 12 }
end
page diagram
let drawing = rectangle(200, 80)
let illustration = place!(Illustration { body = drawing, caption = "Caption" })
~ illustration.left == page.left + 180
~ illustration.top == page.top - 180
end
`);
  assert.equal(parts.nodes.filter(n => n.content === 'Caption').length, 1);
  assert.equal(parts.nodes.filter(n => n.placement?.input.type?.name === 'Illustration').length, 1);
  const caption = parts.nodes.find(n => n.content === 'Caption');
  const shape = parts.nodes.find(n => n.placement?.display.kind === 'shape');
  assert(shape);
  assert.equal(shape.placement.page, caption.placement.page);

  const contents = await dump(`page contents
toc!("Contents")
end
page section
heading!("Section")
end
`);
  assert(contents.nodes.some(n => n.content === 'Contents'));

  const sharedStyles = await dump(`const theme: Theme = Theme {}
page title
 text!("Document title", theme.text with { size = 33 })
 text!("Document author", theme.text with { size = 17 })
end
page heading
 heading!("Slide title", 1, theme.text with { size = 29 })
end
page contents
 toc!("Contents title", with { entry = theme.text })
end
page references
 text!("[1] Reference", theme.text with { size = 11 })
end
`);
  for (const [content, size] of [
    ['Document title', 33],
    ['Document author', 17],
    ['Slide title', 29],
    ['Contents title', 44],
    ['[1] Reference', 11],
  ]) {
    const node = sharedStyles.nodes.find(n => n.content === content);
    assert(node, `Missing styled text: ${content}`);
    assert.equal(node.render.text.size, size, content);
  }

  const localPageNumbers = await dump(`page first
text!("First")
page_number!()
end
page second
text!("Second")
page_number!()
end
`);
  const documentPageNumbers = await dump(`document
foreach(pages(), (p: Page) |-> place!(page_number(), target = p))
end
page first
text!("First")
end
page second
text!("Second")
end
`);
  for (const document of [localPageNumbers, documentPageNumbers]) {
    const numbers = document.nodes.filter(n => n.placement?.input.type.name === 'PageNumber');
    assert.equal(numbers.length, 2);
    assert.deepEqual(numbers.map(n => document.nodes.find(child => child.id === n.placement.children[0]).content), ['1/2', '2/2']);
  }

  const notes = await dump(`import std:document as document_api
page first
  speaker_notes "First speaker note"
  text!("First slide")
end
page second
  document_api::speaker_notes <<
Second speaker note
Another line
>>
  text!("Second slide")
end
page third
  text!("Third slide")
end
`);
  const pageNotes = notes.page_order.map(id => notes.nodes.find(node => node.id === id).fields.speaker_notes ?? '');
  assert.deepEqual(pageNotes, ['First speaker note', 'Second speaker note\nAnother line', '']);
  assert(!notes.nodes.some(node => node.content?.includes('speaker note')), 'speaker notes must not become visible text');

  const themed = await dump(`const theme: Theme = Theme {} with { text.size = 27 }
page theme
 text!("Default style", theme.text)
 text!("Local style", theme.text with { size = 19 })
end
`);
  assert.equal(themed.nodes.find(n => n.content === 'Default style').render.text.size, 27);
  assert.equal(themed.nodes.find(n => n.content === 'Local style').render.text.size, 19);

  // In std:graphics `width` is a line thickness, as in Stroke; patterns
  // name the size of their cell `cell_width` and `cell_height`.
  const patterns = await dump(`import std:graphics using { brick_pattern, wave_pattern, Pattern }
fn describe(pattern: Pattern) -> String
  return to_string(pattern.cell_width) ++ "x" ++ to_string(pattern.cell_height) ++ "/" ++ to_string(pattern.stroke.width)
end
page patterns
text!(describe(brick_pattern(cell_width = 20, cell_height = 6, width = 2)), markup = TextMarkup.plain)
text!(describe(wave_pattern(cell_width = 18, cell_height = 7, width = 3)), markup = TextMarkup.plain)
end
`);
  for (const content of ['20x12/2', '18x7/3']) {
    assert(patterns.nodes.some(n => n.content === content), `Missing pattern description: ${content}`);
  }

  // The flow settings take the flow by its own name.
  const flows = await dump(`page flows
hflow(flow = HorizontalFlow.right)
vflow(flow = VerticalFlow.center)
text!("Flowed")
end
`);
  const flowedPage = flows.nodes.find(n => n.id === flows.page_order[0]);
  assert.equal(flowedPage.fields.horizontal_flow, 'right');
  assert.equal(flowedPage.fields.vertical_flow, 'center');
} finally {
  await rm(project, { recursive: true, force: true });
}
