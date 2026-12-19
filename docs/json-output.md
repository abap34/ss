# JSON output

`ss` writes JSON documents for inspection and tooling. They share the
conventions below.

| Command | `kind` | `schema` |
| --- | --- | --- |
| `ss debug dump input.ss --output dump.json` | `ss-dump` | 6 |
| `ss render input.ss out.pdf --diagnostics-json diagnostics.json` | `ss-diagnostics` | 3 |
| `ss debug schedule input.ss --output schedule.json` | `ss-schedule-trace` | 1 |
| `ss debug layout conflicts input.ss --output conflicts.json` | `ss-layout-conflicts` | 4 |
| `ss debug layout trace input.ss --output trace.json` | `ss-layout-trace` | 2 |

The `debug` commands write their JSON to stdout when `--output` is omitted.

The results of the language server's own `ss/…` requests follow the same
conventions:

| Request | `kind` | `schema` |
| --- | --- | --- |
| `ss/editorSnapshot` | `ss-editor-snapshot` | 1 |
| `ss/iconCatalog` | `ss-icon-catalog` | 1 |
| `ss/layoutEdit`, `ss/deleteComponent`, `ss/insertShape`, `ss/insertIcon`, `ss/insertImage`, `ss/editLineGeometry`, `ss/editShapeBounds`, `ss/shapeStyleEdit` | `ss-edit-result` | 2 |
| `ss/layoutConflicts` | `ss-layout-conflicts` | 4 |
| `ss/pageRanges` | `ss-page-ranges` | 1 |
| `ss/projectSettings` | `ss-project-settings` | 2 |
| `ss/projectInfo` | `ss-project-info` | 1 |
| `ss/profile` | `ss-profile` | 1 |

## Header

Every document is an object whose first two members are `schema`, an integer
version of the format, and `kind`, the name of the format. A change that
removes, renames or reinterprets a member increases `schema`.

## Keys

Keys are `snake_case`. Members that hold node ids end in `_id` or are named
after the node they refer to (`parent`, `page`, `target_node`). Objects whose
keys are data, such as a node's `fields`, use the names from the program.

The parameters of the `ss/…` requests and notifications are `snake_case` too,
such as `snapshot_id` and `page_id`. Objects that the Language Server Protocol
defines keep the names it gives them, wherever they occur: `textDocument`
parameters, positions and ranges, diagnostics, and the `workspace_edit` member
of an `ss-edit-result`, which is a `WorkspaceEdit` whose text edits carry
`newText`.

## Diagnostic codes

A diagnostic's `code` is a code of the diagnostic catalog in
`src/core/diagnostic_catalog.zig`, except that a syntax error carries the
parser's error name. A render failure's `cause_code` is the catalog code of
the failure that stopped drawing; an internal error without a catalog code is
named in `cause` instead, for bug reports.

## Coordinates

Lengths are in points. Positions use the page's coordinate system: the origin
is the bottom-left corner of the page and y increases upwards. A frame's `x`
and `y` are its bottom-left corner.

In a dump, `measurement.logical_bounds` and `measurement.ink_bounds` are
relative to the bottom-left corner of the measured box, and
`measurement.first_baseline` is the height of the first baseline above that
corner.

The editor snapshot declares its own coordinate space in `coordinate_space`.

## Indices

Page numbers are one-based, as `page_index()` is in the language: a page
node's `page_index` in a dump and `pages[].index` in a conflict report count
pages from 1. Other indices are positions in an array of the same document
and count from 0, such as `constraint_index` in a conflict report or a
schedule unit's `id`.

`source_order`, in a schedule's `units` and in a dump's `placement.order`, is
a sort key rather than an index. It numbers document statements, pages and
page statements together in source order, from 0, and a page takes a number
of its own before its statements. A deck that begins with a page therefore
gives its first statement `source_order` 1, and the numbers of the statements
skip the numbers of the pages. Units that come from one statement, such as a
statement and the display it starts, share its number.

## Render paint in a dump

A node's `render` is the paint the renderer draws it with, after the page
theme and the node's style patches are applied. Its members use the names of
the language's style records in `std:internal/style`, nested the same way:

- `kind`: `text`, `code`, `latex`, `vector_asset`, `raster_asset`,
  `vector_path`, or `box` for a placement that draws only its box.
- `text`, or null: the `TextStyle` of text. `font`, `size`, `line_height`,
  `color`, `align`, `emoji_spacing` and `wrap`; `headings.h1` to
  `headings.h6`, each with the `font`, `size`, `line_height`, `color`, `align`
  and `emoji_spacing` of that level; `markdown` (`bold`, `italic`, `link`,
  `inline_code`, `highlight`, `underline`, `block_gap`, `quote`, `list`,
  `table`); `math` (`scale`, `inline_spacing`, `display_gap`, `display_fit`,
  `align`); and `code`, the `CodeStyle` of fenced code blocks (`font`,
  `size`, `line_height`, `colors`, `line_highlight` and `box`).
- `code`, or null: the `CodeStyle` of a code block, with its `language` and
  `highlight_lines`: `font`, `size`, `line_height`, `colors`,
  `line_highlight` and `wrap`.
- `latex`, or null: `min_height`, `scale` and `align` of standalone LaTeX.
- `box`: the `BoxStyle` behind the content: `fill`, `stroke`, `radius`,
  `padding_x`, `padding_y` and `bottom_rule` (`stroke` and `offset`).

`colors` has a member for every member of `SyntaxColors`; a role without a
color of its own holds the color it falls back to. Sizes are resolved: a
`line_height` is never null. A fill or stroke that paints nothing is null;
otherwise a fill has `kind`, `color`, `end_color`, `opacity` and `pattern`,
and a stroke `color`, `width`, `opacity`, `cap`, `join` and `dash`. The
stroke of a Markdown underline has a null `color` or `width` when it takes
them from the text.

## Numbers

Numbers are rounded to four decimal places, finer than the layout tolerance of
0.01pt, and written without trailing zeros (`72`, `12.5`, `0.3333`).

## Order

Arrays keep document order: pages in page order, nodes in creation order,
constraints in registration order. Collections without an order of their own
are sorted: `contains` by parent id, `placement_roots` by page id, and
user-defined `functions` and `constants` by module, then name.
