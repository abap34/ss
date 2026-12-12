# ss-lang for VS Code

VS Code language support for `ss` slide source files.

## Requirements

This extension does not bundle the `ss` CLI. Install `ss` first, then keep it on
`PATH` or set `ss.cli.path`.

See the
[installation guide](https://github.com/abap34/ss#installation)
in the project README.

## Project Files

Editor features use the same project discovery as the CLI. Put `ss.toml` at your
workspace or deck root:

```toml
[project]
entry = "slide.ss"
asset_base_dir = "."
```

`entry` is required. `asset_base_dir` defaults to the entry file's parent
directory when omitted.

Editor behavior can also be configured in `ss.toml`. Every key is optional and
defaults to `true`:

```toml
[editor.lsp]
enabled = true

[editor.wysiwyg]
enabled = true

[editor.wysiwyg.refresh]
automatic = true

[editor.page_guide]
enabled = true

[editor.paste_image]
path = "images/{stem}-{datetime}.{ext}"
```

- `[editor.lsp].enabled` turns diagnostics, completion, hover, go to
  definition, document symbols, folding ranges, semantic tokens, and color
  decorations on or off.
- `[editor.wysiwyg].enabled` allows opening the WYSIWYG editor.
- `[editor.wysiwyg.refresh].automatic` rebuilds the WYSIWYG preview after
  source edits.
- `[editor.page_guide].enabled` shows page boundaries and page colors in the
  source editor.
- `[editor.paste_image].path` is the save path suggested when an image is
  pasted into the text editor or the preview, relative to the asset base
  directory. `{stem}` is the .ss file name without its extension, `{datetime}`
  the paste time (`YYYYMMDD-hhmmss`), and `{ext}` the extension of the pasted
  image type (`png`, `jpg`, ...). Other `{...}` placeholders, absolute paths,
  quotes, and backslashes are configuration errors.

Unknown keys are reported as configuration errors.

Page guides use the original four colors by default. In VS Code settings, set
`ss.pageGuide.palette` to `lilac-ember`, `teal-peach`, `sage-rose`,
or `meadow` to use one of the alternative palettes. Set it to `classic` to
return to the original four colors. Changes apply to open slide editors without
restarting the extension.

A JSON Schema for `ss.toml` is published with the project. TOML language
servers such as Taplo (used by Even Better TOML) can use it for completion and
validation when the file starts with a schema directive:

```toml
#:schema https://raw.githubusercontent.com/abap34/ss/main/src/project/ss-toml.schema.json

[project]
entry = "slide.ss"
```

## If `.ss` Opens As Scheme

Some VS Code setups already associate `.ss` with Scheme.

Add this to your workspace settings:

```json
{
  "files.associations": {
    "*.ss": "ss-slide"
  }
}
```

## WYSIWYG Editor

Run `ss: Open WYSIWYG Editor` from the command palette or the editor title
button. The editor uses the open VS Code buffers through the language server, so
unsaved source edits are reflected shortly after you stop typing.

The editor always builds its initial preview when opened. Set
`[editor.wysiwyg.refresh].automatic = false` to keep that preview after later
source edits until an explicit build. Run `ss: Build WYSIWYG Preview` or press
`Ctrl+Shift+B` (`Cmd+Shift+B` on macOS) to rebuild it.

The editor displays the shared HTML document used by the PDF and HTML renderers
together with the compiler's page structure and anchor relations. The activity
rail opens the page list and the document outline, starts a presentation, and
switches between the light and dark editor themes. The toolbar holds the zoom
control, selection and pan modes, and the shape and icon tools. Selecting an
object opens its bounds and constraints in the bottom sheet. Open in Editor
reveals the existing source tab when one is already open.

Objects backed by a binding in the current page can be dragged. A normal drag
replaces the page-local position constraints with page-relative `left` and
`top` constraints. Shift-drag keeps existing horizontal and vertical anchor
relations and changes their offsets. The language server recompiles the proposed
source before returning the workspace edit.

## Commands

- `ss: Open WYSIWYG Editor` opens the WYSIWYG editor for the active slide file,
  or for the project entry when no slide file is active.
- `ss: Build WYSIWYG Preview` rebuilds the active WYSIWYG preview, opening the
  editor first when needed.
- `ss: Start Presentation` opens the WYSIWYG editor and starts presenting from
  the first page.
- `ss: Restart Language Server` stops and restarts `ss lsp`. Open WYSIWYG
  editors rebuild their previews after the restart.

## Settings

- `ss.cli.path`: path to the `ss` executable used to launch `ss lsp`
  (default `ss`). Changing it restarts the language server.
- `ss.lsp.trace.server`: trace communication with the language server in the
  `ss` output channel (`off`, `messages`, or `verbose`).
- `ss.pageGuide.palette`: page guide color palette.
