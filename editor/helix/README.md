# Helix support for `ss`

This directory contains the Helix integration for `ss`:

- `languages.toml`: the `ss` language, its tree-sitter grammar, and the
  compiler-backed language server (`ss lsp`)
- `queries/ss/`: highlight, locals, fold, indent, textobject, tag, and rainbow
  queries

## Installation

1. Install the `ss` CLI and clone this repository; Helix builds the grammar
   from `editor/tree-sitter-ss/` in the clone.
2. Merge the tables from `languages.toml` into `~/.config/helix/languages.toml`.
   Set `[[grammar]].source.path` to the absolute path of
   `editor/tree-sitter-ss` in your clone, and set
   `[language-server.ss].command` to the `ss` binary Helix should run if it is
   not on `PATH`.
3. Copy the query files into your Helix runtime:

   ```sh
   mkdir -p ~/.config/helix/runtime/queries/ss
   cp editor/helix/queries/ss/*.scm ~/.config/helix/runtime/queries/ss/
   ```

4. Build the grammar and check the result:

   ```sh
   hx --grammar build
   hx --health ss
   ```

Repeat steps 3 and 4 after updating the clone.

## Query files

`highlights.scm`, `locals.scm`, and `folds.scm` are generated from the shared
queries in `editor/tree-sitter-ss/queries/`. Helix themes use their own scope
names, so the generator renames a few captures (for example `@number` becomes
`@constant.numeric`). After changing a shared query, regenerate the copies:

```sh
node editor/helix/sync-queries.mjs
```

`indents.scm`, `textobjects.scm`, `tags.scm`, and `rainbows.scm` are specific
to Helix and are edited directly. The tree-sitter grammar tests
(`npm test` in `editor/tree-sitter-ss`) check that the generated copies are up
to date and run every Helix query against the grammar.
