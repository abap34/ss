# Changelog

All notable changes to `ss` are recorded here.

## [Unreleased]

### Added

- The presenter view of `ss present` and the VS Code preview has laser pointer,
  pen, and clear tools on the current slide. Pointer and ink drawn there appear
  live on the projected slide, and the projection's annotations appear in the
  presenter view. `L`, `P`, and `E` toggle the laser pointer, toggle the pen,
  and clear the ink on the slide in both views.
- Added Helix highlight, locals, and fold queries generated from the shared
  tree-sitter queries, and corrected the Helix textobject, rainbow, and indent
  queries and installation steps.
- Command+Z and Shift+Command+Z (or Ctrl+Y) in the WYSIWYG editor undo and
  redo the source edits it applied, while the source has not changed since.
- Clicking an offset among the relations of the selected placement edits that
  offset in place.
- The WYSIWYG editor marks placements with layout problems, such as overflow,
  frames too small for their content, and conflicting constraints, on the
  canvas, in the selection bar, and on the page thumbnails, when ss.toml sets
  `[editor.wysiwyg.problems] enabled = true`; the markers are off by default.
  `ss-layout-conflicts` version 4 reports them in `problems`.
- The WYSIWYG page list adds, duplicates, deletes, and reorders pages from its
  context menu, the + button below it, and by dragging thumbnails.

### Changed

- `as` in an import only names the module, and `using` selects the names an
  import binds unqualified: `import std:graphics as g using { shape,
  close_path as close }` binds `g`, `shape`, and `close`, and `using *` binds
  every exported name. An import without either clause now binds only its
  default alias, so write `using *` where it also opened the module. The
  former `as { ... }` and `as *` forms are syntax errors.
- Unified constraints into one typed model. `~ e` registers any `Constraints`
  expression, and `==` relates anchors to anchors and the new `Dimension`
  members `width` and `height` of placements and pages to dimensions or
  numbers, as in `~ b.width == a.width * 0.5 + 10`. Offsets use ordinary
  left-associative arithmetic: `a.left - 10 + 5` is now `a.left - 5`.
  `~!~` updates a member typed as an anchor or a dimension.
- `page` in an expression denotes the current page unless a parameter, `let`,
  or declaration named `page` is in scope.
- Requiring the current page is a static capability. A call reachable from a
  `document` block or a constant initializer that needs the current page, for
  example `heading!` or `page.left`, is rejected during checking at the call
  written there, instead of failing during evaluation with an internal name.
- `~` registers each constraint on the page of its placements, so helpers
  called from `document` blocks can constrain the pages they place on.
  Endpoints on different pages report `ConstraintAcrossPages`.
- Reduced project editor settings to language support, WYSIWYG, automatic
  preview refresh, and page-guide switches. Scheduling delays are internal;
  automatic refresh follows both source and dependency changes.
- Reduced prelude graphics to basic shapes and solid paint helpers. Import
  advanced shapes, path commands, gradients, and patterns explicitly. Unified
  gradient constructors as `linear_fill` and `radial_fill`; use record updates
  for pattern overlays and `dots_fill` for configurable stippling.
- Split page flow policies into `HorizontalFlow { left center right }` and
  `VerticalFlow { top center }`, including the document defaults. Removed
  `LayoutPolicy` and its synonymous vertical cases.
- Consolidated live rendering into `ss render --watch`, moved document dumps and
  syntax expansion under `ss debug`, and grouped cache operations as
  `ss cache stats|clear|prune --scope project|global` (default: project).
- Reduced `ss --version` to the version number and moved build and native
  dependency details to `ss doctor`. Removed the `version` subcommand,
  `--warnings off` alias, and the redundant `present --format` option.
- Defined CLI arguments, command help, and Bash/Zsh/Fish completion together.
  Reject unsupported, duplicate, and conflicting options before execution;
  support `--name=value`, `--`, and help after input filenames.
- Use exit status 2 for invalid arguments and 1 for processing failures.
  Write command results to stdout and diagnostics to stderr, with automatic
  color and progress updates enabled only on terminals.
- Removed the `note` diagnostic level from `--diagnostic-level` and
  `cli.diagnostic_level`; diagnostics are warnings or errors.
- Renamed the VS Code `ss: Restart WYSIWYG` command to
  `ss: Restart Language Server`, matching what it restarts.
- VS Code pairs only parentheses and braces, and no longer inserts `>>` on the
  line that opens a `<<` block string.
- The WYSIWYG editor's labels and messages speak of placements instead of
  objects and components, such as the `Placement width` field, the
  `Lock placement` button, and the messages after a resize or a deletion.
- Dragging a placement in the WYSIWYG editor keeps its relations and rewrites
  their offsets; hold Option to place it from the page instead. Arrow keys
  move the selection by 1pt, or 10pt with Shift, in the same way, and a
  readout beside a drag says what it writes.
- The WYSIWYG selection bar leads with Open in Editor, then the style controls
  of a shape or line, then the constraints, the lock, and the layout problems.

### Fixed

- Dragging text without a width in the WYSIWYG editor lands it where it was
  dropped. The edit fixes the width where the automatic one would shift the
  text's centered or right-aligned contents, or leave it no room near the edge
  of the page. A drag that meets a source change is sent again instead of
  failing.
- The WYSIWYG inspector offers the shapes of a page whose theme gives a
  dashed, dotted or dash-dot stroke, or a gradient or pattern fill. A gradient
  or a pattern shows as its first color with a note; a style edit that leaves
  the fill alone keeps it, and one that changes the fill writes a solid color.
- A placement drawn through a `display` function, such as one of a type with
  `fn display(self: Placed<T>)`, reports `FrameTooSmall` when the constraints
  on it fix a frame too small for the displayed content, and the report cites
  those constraints.
- Code highlighting applies the text predicates of tree-sitter highlight
  queries (`#eq?`, `#match?`, `#lua-match?`, `#any-of?`, `#contains?`,
  `#has-ancestor?`, `#has-parent?`, and their `not-` and `any-` forms), so a
  capture guarded by a predicate no longer colors every node of its type. A
  pattern with an unsupported predicate is disabled instead of matching
  unconditionally. TypeScript and TSX also use the JavaScript patterns that
  their query extends, and `keyword.operator` captures such as `in` are
  colored as keywords.
- `let _ = e` only discards the binding; placements created by `e` remain.
- Numbers are always finite. Division by zero reports `DivisionByZero` and
  overflowing arithmetic reports `NonFiniteNumber` at the operator, number
  literals must be finite, and JSON output refuses non-finite numbers instead
  of writing invalid JSON.
- Documented the actual `ss.toml` editor settings and the `#:schema` directive
  in the VS Code extension README.
- Failures that a command already explains, such as invalid `ss init`
  options or a missing `HOME` for `ss completion`, no longer add a generic
  failure line. Cancelling the `ss init` owner prompt exits successfully, like
  declining `ss completion`.
- Update shell completion files atomically while preserving existing symlinks
  and permissions.
- Cancel command I/O and clean up external child processes on interruption,
  including interactive input and language-server shutdown.

### Removed

- Removed the `p ~ rules` registration form and the `constrain_on!`
  primitive; the page is inferred from the constrained placements.
- Removed Zed editor support.

## [0.9.2] - 2026-11-20

### Added

- Added document and page themes through `theme!()`. Standard components use
  their page's theme by default.
- Added `note!()` to set the current page's speaker notes.
- Added numeric stage ranges such as `stages i { 1:3 }`, with support for
  custom steps and descending order.
- Added `with` settings to placed composition expressions, such as
  `(left |=| right) with { gap = 48 }`.

### Changed

- Reorganized `Theme` around `page`, `text`, `image`, and `path_shape`, and
  simplified the shared style types.
- Updated `ss init` with a short sample deck, separating slide content,
  themes, and reusable components into `slide.ss`, `theme.ss`, and `components.ss`.
- Updated nixpkgs ([#25](https://github.com/abap34/ss/pull/25)). Contributed by @natsukagami.

### Fixed

- Limited field completion inside `with { ... }` to record properties.
- Improved recovery from syntax errors in included sources, with diagnostics
  pointing to the original file locations.
- Fixed PDF preview failures caused by mismatched versions of the editor
  and PDF runtime.
- Preserved selection controls and input focus when the preview is unchanged,
  and fixed synchronization during continuous source editing.
- Kept the WYSIWYG preview visible when opening source.
- Updated Zed's pinned grammar to support `include`, `stages`, `show`, and
  numeric stage ranges.

### Removed

- Removed `ss check` and `ss watch check`; rendering and dumping already
  perform the required evaluation.
- Removed `GroupLayout` and mutable placement composition settings.
  Composition settings are now specified directly with `with`.

### Thanks

Thanks to @natsukagami for contributing to this release!

## [0.9.1] - 2026-11-09

### Added

- Added left, center, and right alignment within text components through
  `TextStyle.align`.
- Added speaker notes through `PageSettings.notes`, preserved in HTML output
  and editor snapshots.
- Added a presenter view with synchronized presentation windows, current and
  next slide previews, speaker notes, elapsed and current time, timer controls,
  and light and dark themes. The VS Code preview supports an inline presenter view.
- Added page CodeLens actions to jump from source declarations to their slides
  in the VS Code preview.
- Added selectable VS Code page guide color palettes through
  `ss.pageGuide.palette` ([#24](https://github.com/abap34/ss/pull/24)). Contributed by @noya2ruler.

### Fixed

- Fixed PDF display positions inside placed compositions.
- Fixed clearing WYSIWYG object selection when clicking empty slide or workspace
  space.

### Thanks

Thanks to @noya2ruler for contributing to this release!

## [0.9.0] - 2026-11-05

### Added

- Added immutable `type` values, explicit `enum` declarations, and generic
  records and functions with type arguments and defaults.
- Added type-directed `display` functions, `Placed<T>` references, and typed
  placement queries with `select<T>`, child queries, and selection union,
  intersection, and difference operators, plus predicate-based `filter`.
- Added typed group composition from immutable values and existing placements,
  with child and descendant queries.
- Added qualified constant and function values such as `styles::defaults` and
  `actions::format`, including references to bang-marked functions.
- Added `stages` and `show` for incremental page reveals, preserving shared
  layout and source edits across stage copies ([#23](https://github.com/abap34/ss/pull/23)). Contributed by @abap34.
- Added `include "path.ss"` to insert another source file into the same module,
  with nested relative paths, shared declarations, and original file locations
  in diagnostics, definition navigation, and editor edits.
- Added `ss expand` to inspect source after syntax expansion ([#23](https://github.com/abap34/ss/pull/23)). Contributed by @abap34.
- Added the `ss: Restart WYSIWYG` command to restart the language server and
  rebuild open previews.
- Added optional Perfetto profiling for CLI and language-server operations,
  including trace export and analysis tools ([#21](https://github.com/abap34/ss/pull/21)). Contributed by @abap34.

### Changed

- Replaced mutable object construction and presentation settings with typed
  immutable values, explicit placement through `place!` and `fn/!`, and
  structured theme, page, and document settings.
- Unified native rendering around text, image, and path displays. Code, PDF,
  icon, Math, and LaTeX values expand through these displays and standard-library
  components, with typed inputs for page numbers, headings, and tables of contents.
- Removed obsolete `object`, `extend`, representation, connector, and object
  identity APIs. Reorganized standard-library modules around typed values
  and explicit configuration.
- Replaced legacy title and heading wrappers with `Text` and `Heading` values,
  explicit styles, and ordinary immutable theme values.
- Replaced `prev_page()` with `previous_page(page) -> Page?`, returning `none`
  when the page has no predecessor.
- Changed dump JSON to include complete generic types, typed placement inputs,
  placement hierarchy, display state, and per-stage drawing visibility.
- Removed triple-quoted strings; use `<<` / `>>` block strings. Added the
  `NEWLINE` standard-library constant.
- Improved dependency analysis, evaluation reuse, font and LaTeX caching,
  nearby-page rendering, and PDF preview caching in the WYSIWYG editor.
- Simplified WYSIWYG selection controls, object detail panels, and page
  navigation; added editor syntax support for qualified values and `with` updates.
- Updated bundled syntax-highlighting grammars ([#20](https://github.com/abap34/ss/pull/20)).
- Required Zig 0.17 for builds and CI, and switched distributed CLI builds to
  ReleaseFast.

### Fixed

- Restored clickable links and pointer cursors in HTML and presentation mode,
  including wrapped links and local file URLs.
- Preserved text selection across shaped text runs in HTML and presentation
  mode while keeping the rendered slide appearance unchanged.
- Allocated composition widths before text wrapping and preserved frames
  through nested display expansion, including equal columns, positioned
  groups, and repeated child movement.
- Preserved anonymous composition edits and repeated relative edits, and
  restored language-server operation after process exits and canceled work.
- Restored bounded fallback completion, hover, and definition results after a
  shared LSP query deadline expires.
- Preserved heading and accessibility semantics through typed text displays,
  and corrected cycle diagnostics for display expansion dependencies.
- Corrected page-guide boundaries, keyword and compound-operator highlighting,
  and source targets for typed placements.
- Corrected published Zed grammar references and added verification of the
  pinned grammar ([#22](https://github.com/abap34/ss/pull/22)). Contributed by @abap34.
- Validated VS Code release packages before publication and allowed recovery
  of Marketplace publication from an existing release tag.
- Updated completion and staged-preview regression tests for included sources
  and selectable HTML text, and made concurrent analysis and trace-processor
  setup more reliable.

## [0.8.4] - 2026-10-16

### Added

- Added explicit optional member access with `?.` for records and objects,
  including chained access and fallback values with `??`.
- Added Markdown `==highlight==` syntax and fenced-code line highlights such
  as `{2-3,5}`, with configurable highlight colors in PDF and HTML output.
- Added Markdown table column widths with `{100pt}`, `{1fr}`, and `{auto}`
  annotations.
- Added typed semantic roles and heading levels for slide objects, including
  custom object classes and HTML output.
- Added alignment snapping with visual guides in the VS Code WYSIWYG editor.

### Changed

- Removed `#` line comments; use `;;` for comments.
- Unified function evaluation across direct calls, function values, callbacks,
  and statement and expression positions. `Void` is restricted to function
  results; its calls execute as statements, and `Void` functions use bare
  `return` without an expression.
- Made constraint registration explicit through `constrain!` and
  `constrain_on!`. Returning a `Constraints` value or using it as a statement
  no longer registers it. `~` statements continue to register constraints in
  the current page context.
- Changed `page_anchor` to require both a page and an anchor name, such as
  `page_anchor(pagectx(), "left")`. Constraint registration checks that page
  anchors refer to the page receiving the constraints.
- Separated object creation from page placement. Unplaced objects and groups
  are valid values and are excluded from document object queries; placement
  includes only explicitly grouped descendants and rejects repeated placement.
  `page_of` now returns `Page?`, and framed components return groups containing
  their content and decoration.
- Restricted stored properties to types without functions or unconstrained
  `Any`, including fields nested in records and optional values. Local records
  can still contain functions, and display callbacks are registered with
  `set_repr`.
- Enforced read-only display evaluation: display callbacks cannot modify
  properties, create objects or pages, register displays, or read external
  files, including through helpers and callbacks.
- Made continuous page display the only WYSIWYG editor mode, with sidebar
  selection scrolling to the selected page. Removed the single-page mode
  selector and per-page presentation buttons, and required five CSS pixels
  of pointer movement before starting an object drag.
- Separated layout results from evaluated document state, keeping solved
  geometry out of source objects. Made analysis, evaluation, page preparation,
  layout solving, rendering, preview reuse, and cache ownership explicit across
  the CLI and editor pipelines.
- Managed the bundled MD4C fork with Git subtree and retained its upstream
  regression suites ([#19](https://github.com/abap34/ss/pull/19)). Contributed by @abap34.
- Added PR links, inline author credits, and deduplicated acknowledgments to
  locally prepared release notes. Acknowledgments exclude `abap34` and omit
  the `Thanks` section when no other authors remain.

### Fixed

- Corrected type checking for required record fields, function parameter
  variance, callbacks, optional members, property access, and selections.
  Complete property paths now reject duplicate and overlapping definitions
  while preserving independently defined sibling fields.
- Unified lexical name resolution across static analysis, evaluation, hover,
  and definition, including local shadowing, qualified calls, lambda
  parameters, and incomplete import aliases.
- Corrected static fact joins across return paths and selection operations so
  unknown or conflicting results do not recover unjustified literal values,
  object classes, or property identities.
- Corrected static recursion detection for cross-module lambdas, captured
  records, optional function values, and display functions, preserving the
  defining module and captured environment through higher-order calls.
- Corrected dependency analysis for captured environments, function values,
  omitted arguments, object aliases, nested anchors, and display functions.
  Dependency scheduling preserves authored composition order and reports the
  resources involved in actual cycles.
- Shared semantic analysis across bounded LSP queries, preserved diagnostics
  for independent documents and failed imports, and rescheduled canceled
  rebuilds. Excluded strings and comments from semantic queries, ended folding
  ranges on closing lines, and improved completion and recovery without
  cascading diagnostics from failed bindings.
- Preserved direct and nested object references and explicitly absent optional
  properties in `dump`. Kept empty editor snapshots and layout reports
  consistent with the populated JSON response structure.
- Corrected Markdown block spacing, split-group sizing after width allocation,
  and theme colors for Markdown code blocks.
- Corrected ownership and allocation-failure handling in analysis and document
  state, and bounded evaluator call frames, recursion, and execution resources.

## [0.8.3] - 2026-10-06

### Added

- Added `ss present` and fullscreen presentation mode in the VS Code WYSIWYG
  editor, with shared navigation, drawing, and auto-hiding controls.
- Added `csv_map` for validated CSV cell callbacks and `std:data/csv` with
  `show_table` / `show_table!` and `to_markdown`. CSV tables preserve numeric
  text, escape Markdown syntax, and track file changes through `readlines`.

### Changed

- Added support for building with Zig 0.16 and 0.17.
- Expanded incremental compilation for position edits and updated bundled
  tree-sitter languages.
- Made relative constraint adjustment clearer in the WYSIWYG editor.
- Made inline and display math share the surrounding text size through
  `text.math_scale`, with a 1.05 multiplier in the default theme. Multiline
  formulas now grow in height without shrinking their base letters.
  Replaced the math height factors with `math_scale`,
  `display_math_gap`, and opt-in `display_math_fit = MathFit.shrink`.
  Display formulas preserve their size by default and report constrained-frame
  overflow through the existing layout diagnostics.

### Fixed

- Corrected page-wide horizontal split layouts and allowed relative dragging
  when position relations constrain only part of an object's position.
- Highlighted `fn/!` as a single keyword.

## [0.8.2] - 2026-09-17

### Added

- Added `||` and `//` for horizontal and vertical layout composition, plus
  `|=|` and `/=/` for equal-width columns and equal-height rows.
- Added `hflow` and `hflow_doc` policies for horizontal alignment.
- Added numeric comparison operators `==`, `!=`, `<`, `<=`, `>`, and `>=`.
- Added built-in Scheme syntax highlighting with `scheme` and `scm` aliases.

### Changed

- Made centered layout the default and inferred page flow from explicit
  position constraints. Vertical equal-split groups use the available page width.
- Removed `//` line comments; use `#` or `;;` for comments.

### Fixed

- Preserved block strings and multiline layout compositions across formatting,
  and recovered from stray expression delimiters and incomplete comparisons.
- Added a lightweight fallback for LSP completion, hover, and definition when
  full analysis times out, and retained layout overflow diagnostics in the editor.
- Corrected text wrapping at measured width boundaries and Unicode PDF links.

## [0.8.1] - 2026-09-11

### Changed

- Moved the project schema, layout trace viewer, and maintenance scripts
  alongside the components they support, and updated their references.

### Fixed

- Added the missing `qpdf` command to VS Code extension release validation,
  fixing the dependency failure that blocked v0.8.0 extension publication.
- Made cache pruning tests independent of installed font sizes, fixing
  environment-dependent CI failures.

## [0.8.0] - 2026-09-10

### Added

- Added a VS Code WYSIWYG editor with source-backed dragging, resizing,
  deletion, object locking, page navigation, and shape, line, and icon insertion.
- Added standalone HTML slide output with page navigation and shared PDF/HTML
  rendering semantics.
- Added manual WYSIWYG build controls, cancellation, build duration reporting,
  and diagnostics while retaining editor state across rebuilds.
- Added extensible vector shapes, line endpoint markers and elbow routes,
  styled Markdown block quotes, and configurable Markdown underlines.
- Added shell completion installation for Bash, Zsh, and Fish, configurable
  parallel jobs, render cache pruning settings, and measurement profiling.
- Added `ss cache project clear --force` to wait for active rendering and clear
  disk resources retained by WYSIWYG without resetting in-memory caches.
- Added Nix packaging for supported macOS and Linux architectures.

### Changed

- Unified mathematical and raw TeX rendering through local LaTeX. Replace
  `math`, `mathtex`, and `tex` constructors with `latex`, `MathStyle` with
  `LatexStyle`, and `tex_engine` / `tex_preamble` helpers with their `latex_*`
  equivalents, including page-level helpers. The configured `pdflatex` or
  `lualatex` executable must be available for LaTeX content.
- Simplified theme customization with `ThemeOptions` and structured overrides.
- Added typed object fields and nested property assignment, and separated
  overlay placement from page flow.
- Reused compiler analysis, prepared pages, shaped text, rendering resources,
  and unchanged PDF pages to reduce repeated work during editing and rendering.
- Reloaded project configuration and tracked observed source, asset, and TeX
  inputs in watch mode and rendering caches.
- Moved PDF composition into libqpdf and native asset rendering. Builds now
  require GdkPixbuf, a C++20 compiler, and libqpdf 11.2 or newer and earlier than
  13.0. MD4C sources are bundled in source releases.

### Fixed

- Updated VS Code runtime and packaging dependencies to address reported
  security advisories, including brace-expansion denial of service.
- Preserved WYSIWYG source edits, selection, navigation, and resource lifetimes
  across asynchronous requests, failed builds, and incremental updates.
- Corrected wrapped text height, ink bounds, baselines, attributed paragraphs,
  Markdown tables, and layout constraint propagation and exhaustion reporting.
- Preserved PDF text selection, links, named destinations, and annotations
  during composition and page cache reuse.
- Improved CLI and editor diagnostics with explicit codes, structured source
  origins, and actionable filesystem, project, rendering, and external-tool
  errors.
- Preserved module and object type identity across analysis and evaluation,
  rejected cyclic object inheritance, and improved completion recovery.
- Fixed HTML variable-font face handling and synthetic font fallback reporting.
- Protected active render and editor resources during cache clearing and
  pruning, and bounded retained cache storage by resource lifetimes.

### Removed

- Removed LSP inlay hints and the previous structured math renderer.
- Stopped publishing new Docker render images and removed the Docker-backed
  render GitHub Action.

## [0.7.3] - 2026-07-01

### Fixed

- Fixed LSP document requests after opening unrelated `.ss` files in VS Code.

## [0.7.2] - 2026-07-01

### Added

- Added shape line rendering, callout annotation components, and Markdown
  underline rendering.
- Added qualified module references for type annotations, record literals,
  enum cases, and editor-visible function lookup.

### Changed

- Refined property value handling and enum value parsing.
- Replaced stdlib open imports with explicit module aliases and prelude
  wrappers.

### Fixed

- Fixed render-based layout measurement.
- Fixed LSP go-to-definition resolution for imported functions, constants,
  types, and import specs.

## [0.7.1] - 2026-06-29

### Fixed

- Fixed a horizontal layout constraint cycle case that could fail to terminate
  while building conflict diagnostics.

## [0.7.0] - 2026-06-29

### Added

- Added expression-bodied functions and record update expressions.
- Added bundled Tree-sitter highlighters built from pinned parser sources.
- Added debug trace commands and native dependency version reporting in the
  CLI.

### Changed

- Reworked PDF text measurement around recording surfaces and removed the old
  unresolved-frame overflow diagnostics.
- Refined layout solving, fallback placement, and stdlib layout helpers.
- Optimized dependency analysis, scheduling, text measurement, assembled render
  output caching, and layout solving.
- Updated code highlighting defaults and parser update automation.
- Organized Zig and runtime tests into subsystem and topic directories.

### Fixed

- Reported render artifact failures, page render failures, and render
  diagnostics from source spans.
- Recovered member completion from broken access expressions.
- Stopped tinting math output with surrounding text color.
- Fixed source locations for CLI, LSP, project config, import, function body,
  and render diagnostics.
- Removed stale VS Code preview snapshot handling and fixed
  environment-sensitive CI checks.

## [0.6.1] - 2026-06-27

### Fixed

- Improved layout constraint diagnostics without changing slide language syntax,
  standard library APIs, or default rendering behavior.

## [0.6.0] - 2026-06-18

### Added

- Added a layout trace viewer for inspecting solver output.
- Added Tree-sitter-backed code highlighting and code file components.
- Added structured style records, structured font face properties, standard
  numbering helpers, and `foreach_enumerate`.
- Added dependency query diagnostics and LSP type-name completion coverage.

### Changed

- Refined dependency scheduling around precise resources, literal role names,
  duplicate bindings, constant value bindings, and chained member assignment.
- Improved text measurement and layout solving with measured text widths,
  stronger group constraint handling, and more reliable centered fallback
  placement.
- Removed metadata language support and split compiler progress reporting into
  clearer phases.
- Tuned the default theme and refreshed README guidance.

### Fixed

- Fixed constrained group layout solving, centered vertical flow rows, unwrapped
  text width measurement, and centered layout fallback.
- Fixed dependency scheduling for placed objects.
- Fixed an LSP diagnostic wait race.

## [0.5.4] - 2026-06-15

### Changed

- Split TeX rendering so `tex` accepts raw LaTeX blocks while `math` keeps the
  math-array rendering path.
- Removed implicit chrome from themed TeX components.
- Refined layout fallback and cache behavior for more stable render output.
- Debounced LSP project rebuilds after editor changes.

### Fixed

- Fixed LSP constraint diagnostics.

## [0.5.3] - 2026-06-14

### Changed

- Refined the default theme with presentation-scale typography, clearer
  code/math/media framing, additional theme helpers, and tuned heading spacing.

## [0.5.2] - 2026-06-14

### Added

- Added TeX preamble support for document-level render configuration.
- Added focused LSP runtime tests for completion, editor configuration,
  definitions, semantic tokens, and broken-source completion regressions.

### Changed

- Moved completion analysis into the compiler analysis layer so LSP completion
  reuses shared module, scope, environment, and type information.
- Removed VS Code snippets from the extension package.
- Derived text line height from the effective text size and tuned the automatic
  line-height factor.

### Fixed

- Fixed member completion across entry and library files, including `.` property
  completion, `mod::` module completion, duplicate filtering, cold start, and
  multiline broken-source edits.
- Preserved Markdown bold color through render policy, dumps, and PDF rendering.

## [0.5.1] - 2026-06-14

### Changed

- Changed repeated open imports to resolve bare names by the latest import so
  later themes can override earlier imported components.
- Tightened member completion so `.` completion shows object properties while
  `::` completion shows module members.
- Sent editor document changes to the language server immediately instead of
  applying an extra extension-side delay.

### Fixed

- Preserved object class information through calls such as `text!` and
  qualified theme constructors so member completion can infer the resulting
  object properties.
- Fixed stdlib theme `toc` components so default, academic, and pop table of
  contents pages build without layout conflicts.

## [0.5.0] - 2026-06-13

### Added

- Added Zed editor support for `ss` files.
- Added a JSON Schema for `ss.toml` editor and project configuration.
- Added Markdown strikethrough rendering.
- Added an implicit core prelude so core layout and placement helpers are
  available without explicit imports.

### Changed

- Reworked import semantics around alias imports, open imports with `as *`,
  qualified calls with `::`, extensionless path imports, and module-scoped
  function resolution.
- Reworked the VS Code PDF preview around a local preview server, smoother
  refreshes, a simpler control bar, fit-width padding, and stable page sizing.
- Moved editor feature controls such as preview debounce, diagnostics, inlay
  hints, and page guides into `ss.toml`.
- Updated LSP, tree-sitter, Helix, Zed, VS Code grammar, snippets, completions,
  definitions, semantic tokens, and diagnostics for the new import model.

### Fixed

- Kept watch mode and editor services responsive when project configuration or
  source parsing fails.
- Published imported module diagnostics through the LSP so import sites and
  imported files report the relevant errors.
- Fixed VS Code preview flicker, stale reloads, and over-zoomed page stretching.

## [0.4.3] - 2026-06-10

### Fixed

- Rejected unsatisfied hard layout constraints after solving, including
  nonzero same-anchor constraints produced by aliased objects.

### Changed

- Expanded layout constraint regression tests for self constraints, explicit
  conflicts, cycles, and group width propagation.

## [0.4.2] - 2026-06-10

### Added

- Added PDF link annotations for Markdown links, including URI links and
  internal destinations from object `link_id` properties.

### Changed

- Moved remaining Zig regression tests out of `src/` and into `tests/`.

## [0.4.1] - 2026-06-09

### Changed

- Installed stdlib `.ss` sources under `share/ss/stdlib` so editor features can
  open stdlib definitions from installed binaries.

### Fixed

- Improved the bare-name parse diagnostic so it points at the full identifier
  and explains how to call or place the value.
- Fixed LSP go-to-definition for stdlib functions such as `cover!` when the
  language server is started outside the `ss` repository.

## [0.4.0] - 2026-06-09

### Added

- Added explicit object placement APIs with `place_on!` and `place!`, while
  making `new` and `group` generate objects without placing them.
- Added `fn/!` syntax for defining paired generating and placing functions.
- Added unplaced object warnings across `check`, `dump`, `render`, and LSP
  diagnostics, with `let _ = ...` as an explicit discard form.

### Changed

- Refactored stdlib components and themes to expose paired generating and
  placing functions through `fn/!`.
- Updated demos, fixtures, starter templates, tree-sitter grammar, Helix
  queries, and VS Code grammar for `!`-marked placing calls.

### Fixed

- Fixed LSP go-to-definition for `!`-marked functions across imported files and
  stdlib modules.

## [0.3.1] - 2026-06-08

### Changed

- Resolved enum cases during static analysis so enum values are checked before
  elaboration and dump output carries the resolved case information.
- Moved value-domain contract checks into elaboration, keeping runtime value
  validation at the stage boundary.
- Preserved document block source order during parsing, source dumps, and
  document evaluation.
- Validated page-only primitive use through primitive descriptors.
- Refreshed README guidance for the current command surface.

## [0.3.0] - 2026-06-05

### Added

- Added math alignment controls for individual objects and document-wide
  defaults.

### Changed

- Simplified static type handling around a unified `Type` model, enum values,
  optional values, and typed object properties.
- Removed the standalone render smoke test and its GitHub Actions workflow.
- Clarified README installation dependency guidance.

## [0.2.0] - 2026-06-01

### Added

- Added object class annotation coverage for ordinary values, selections,
  default arguments, and unknown type diagnostics.

### Changed

- Renamed internal and dump value-kind terminology from semantic sort to value
  tag.
- Removed the residual `Code`, `Fragment`, and `List` type/value constructs
  from the core type system and elaboration pipeline.

### Fixed

- Fixed enlarged text layout metrics so scaled text contributes its actual
  bounds during layout.

## [0.1.10] - 2026-06-01

### Changed

- Simplified the default theme and increased the default vertical spacing used
  by flow, body, code, math, figures, and framed components.
- Centered Markdown display math blocks and made their layout and rendering use
  the same font-size-based height target.

### Fixed

- Accounted for chrome padding when computing group bounds.
- Clipped rendered PDF object contents to their frames.
- Preserved code block indentation and aligned code block drawing with its
  measured frame.
- Fixed Markdown table block placement so header rows are not clipped and
  following paragraphs start below the table.

## [0.1.9] - 2026-05-31

### Changed

- Switched surface type notation to uppercase constructors, including parser
  acceptance, type formatting labels, stdlib signatures, fixtures, tests, and
  README examples.
- Reserved grammar keywords as invalid identifiers in the surface parser and
  added a syntax regression test for the restriction.

## [0.1.8] - 2026-05-29

### Changed

- Simplified the native PDF backend dependency setup by using the bundled
  Cairo/Pango/librsvg shim package configuration.

### Fixed

- Preserved imported source locations in diagnostics so errors from imported
  files point back to their original source spans.

## [0.1.7] - 2026-05-28

### Changed

- Made the render Docker image expose the normal `ss` CLI directly.
- Installed Debian's complete `texlive-full` package in the render Docker
  image.
- Removed the Docker-specific batch renderer and the generated `index.html` and
  `manifest.json` files.

## [0.1.6] - 2026-05-24

### Changed

- Scheduled document statements independently so document-level computations can be evaluated without relying on source order.
- Refreshed README release and usage notes.

### Fixed

- Fixed native PDF emoji spacing so emoji glyphs no longer overlap the following text in paragraphs, tables, or code blocks.
- Fixed Font Awesome icon runs so parsed `fa` sources render as SVG-backed icons instead of fallback placeholder text.

## [0.1.5] - 2026-05-24

### Added

- Added dependency-based document-wide computation so helpers such as page numbering can be expressed in ss itself.
- Added first-class function values, void-returning functions, and multiline lambda expressions.
- Added a local pre-release check script that validates release metadata, editor packages, Homebrew formula rendering, smoke tests, and the render Docker image before tagging.

### Changed

- Replaced pass execution with dependency scheduling for document computations.
- Shortened stdlib API and object class names, and updated stdlib code to use member property syntax.
- Replaced unmarked layout equality statements with `~`-marked constraint statements.
- Cleaned up builtin registry definitions and made generated policies explicit.
- Refreshed README examples, VS Code language support, LSP keyword handling, and tree-sitter grammar for the current syntax.

## [0.1.4] - 2026-05-24

### Changed

- Use the ssbird logo as the VS Code extension icon.

## [0.1.3] - 2026-05-23

### Added

- Metadata facts for staged markers, including stdlib selector helpers for document/page markers.
- Compiler semantics regression tests outside the smoke-test suite.

### Changed

- Tightened staged component ownership, callback effects, default-argument checking, and runtime value cloning.
- Refreshed editor grammar, LSP preview/watch behavior, project path handling, and CLI diagnostics.
- Improved layout dependency solving, bounds diagnostics, render numeric handling, and render cache recovery.

### Fixed

- Rejected invalid project paths, constraints, and duplicate declarations more consistently.
- Removed hidden one-pixel object reliance for marker metadata now that metadata facts are available.

## [0.1.2] - 2026-05-22

### Added

- `ss init` for creating a new `ss.toml` project and starter slide deck.
- `ss doctor` for checking project discovery and render tool availability.

## [0.1.1] - 2026-05-21

### Added

- `ss cache stats` for inspecting the managed render cache file count, directory count, and total size.

### Changed

- `ss cache clear` now succeeds when the managed render cache does not exist.
- Documented the release checklist so version bumps, release notes, tagging, and workflow verification are kept together.

## [0.1.0] - 2026-05-21

### Added

- Project contracts through `ss.toml`, shared by `ss check`, `ss dump`, `ss render`, and `ss lsp`.
- Compiler-backed stdio LSP server with diagnostics, completion, hover, definition, inlay hints, document symbols, semantic tokens, folding ranges, and color support.
- TypeScript VS Code language client that launches `ss lsp` and keeps live PDF preview in the extension.
- Standalone `tree-sitter-ss` grammar package with highlight, locals, folds, and corpus/query smoke tests.
- Helix language configuration, tree-sitter queries, and install script.
- Release workflows for validation, VSIX packaging, Marketplace publish, and GitHub Release upload.

### Changed

- Replaced `;; !root` editor discovery with `ss.toml`.
- Centralized release version metadata in `release/VERSION`.

### Known Limitations

- The VS Code extension does not bundle the `ss` binary in v1; configure `ss.cli.path` or put `ss` on `PATH`.
- Formatter, rename, code actions, and tree-sitter-powered VS Code runtime features are out of scope for v1.
- LSP rebuilds are full-project rebuilds.
