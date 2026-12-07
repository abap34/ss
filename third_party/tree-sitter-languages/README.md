# Bundled tree-sitter languages

These pinned tree-sitter languages let `ss` highlight common code blocks
without per-project parser libraries.

The repository keeps lightweight highlight queries, upstream licenses, and the
manifest below. Parser C sources committed by the upstream grammar repositories
are materialized under the shared `$XDG_CACHE_HOME/ss/tree-sitter` build cache
(`~/.cache/ss/tree-sitter` without XDG_CACHE_HOME) so they do not inflate git
history or repeat across project checkouts.

Run this command to refresh tracked queries and licenses from the pinned
commits:

```sh
node third_party/tree-sitter-languages/tools/update.mjs
```

Run this command to advance every bundled parser to the current upstream HEAD:

```sh
node third_party/tree-sitter-languages/tools/update.mjs --latest
```

The `--latest` form also synchronizes the Nix flake inputs and lock file. It
therefore requires Nix. The scheduled GitHub Actions workflow runs this form and
opens a pull request when upstream commits change tracked queries, licenses, or
Nix inputs.

All listed parsers are MIT licensed. Each language directory keeps the upstream
`LICENSE` file.

The tree-sitter runtime is built from https://github.com/tree-sitter/tree-sitter at commit
da6fe9beb4f7f67beb75914ca8e0d48ae48d6406, and `runtime/LICENSE` keeps its upstream license.
Parser source ABI compatibility is checked against that runtime during
`zig build`.

Default highlighting is enabled for these code block language names:
`ss`, `bash`, `sh`, `shell`, `c`, `cpp`, `c++`, `cc`, `css`, `diff`, `go`, `golang`, `html`, `java`, `javascript`, `js`, `json`, `julia`, `jl`, `python`, `py`, `rust`, `rs`, `scheme`, `scm`, `toml`, `typescript`, `ts`, `tsx`, `yaml`, `yml`, `zig`.

| Language | Upstream | Commit |
| --- | --- | --- |
| Bash | https://github.com/tree-sitter/tree-sitter-bash | a06c2e4415e9bc0346c6b86d401879ffb44058f7 |
| C | https://github.com/tree-sitter/tree-sitter-c | b780e47fc780ddc8da13afa35a3f4ed5c157823d |
| C++ | https://github.com/tree-sitter/tree-sitter-cpp | c009222808634c1014f82438d4883753516a2c24 |
| CSS | https://github.com/tree-sitter/tree-sitter-css | dda5cfc5722c429eaba1c910ca32c2c0c5bb1a3f |
| Diff | https://github.com/tree-sitter-grammars/tree-sitter-diff | ada384ac7bfc1307f32de474620120add29998fb |
| Go | https://github.com/tree-sitter/tree-sitter-go | 2346a3ab1bb3857b48b29d779a1ef9799a248cd7 |
| HTML | https://github.com/tree-sitter/tree-sitter-html | 73a3947324f6efddf9e17c0ea58d454843590cc0 |
| Java | https://github.com/tree-sitter/tree-sitter-java | e10607b45ff745f5f876bfa3e94fbcc6b44bdc11 |
| JavaScript | https://github.com/tree-sitter/tree-sitter-javascript | 58404d8cf191d69f2674a8fd507bd5776f46cb11 |
| JSON | https://github.com/tree-sitter/tree-sitter-json | 254c42a6476413b776221e03982ac8ae159eeb72 |
| Julia | https://github.com/tree-sitter/tree-sitter-julia | e0f9dcd180fdcfcfa8d79a3531e11d99e79321d3 |
| Python | https://github.com/tree-sitter/tree-sitter-python | 26855eabccb19c6abf499fbc5b8dc7cc9ab8bc64 |
| Rust | https://github.com/tree-sitter/tree-sitter-rust | 77a3747266f4d621d0757825e6b11edcbf991ca5 |
| Scheme | https://github.com/6cdh/tree-sitter-scheme | 45c72463ac4260ef6e07d1c0642ed43d4e9957b4 |
| TOML | https://github.com/tree-sitter-grammars/tree-sitter-toml | 64b56832c2cffe41758f28e05c756a3a98d16f41 |
| TypeScript | https://github.com/tree-sitter/tree-sitter-typescript | 75b3874edb2dc714fb1fd77a32013d0f8699989f |
| YAML | https://github.com/tree-sitter-grammars/tree-sitter-yaml | a1c4812a73ec5e089de8e441fdea3a921e8d5079 |
| Zig | https://github.com/tree-sitter-grammars/tree-sitter-zig | 6479aa13f32f701c383083d8b28360ebd682fb7d |
