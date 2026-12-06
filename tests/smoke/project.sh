#!/usr/bin/env sh
set -eu

ROOT="$(CDPATH= cd "$(dirname "$0")/../.." && pwd)"
SS_BIN="${SS_BIN:-$ROOT/zig-out/bin/ss}"
SOURCE_FIXTURE="$ROOT/tests/fixtures/project-basic"
CACHE="$ROOT/.test-tmp/project-smoke"

rm -rf "$CACHE"
mkdir -p "$CACHE"
# Keep ss's user cache inside the smoke directory.
XDG_CACHE_HOME="$CACHE/xdg-cache"
export XDG_CACHE_HOME
FIXTURE="$CACHE/project"
mkdir -p "$FIXTURE"
cp "$SOURCE_FIXTURE"/*.ss "$SOURCE_FIXTURE/ss.toml" "$FIXTURE/"
cd "$CACHE"

"$SS_BIN" --version >"$CACHE/version.out" 2>"$CACHE/version.err"
test -s "$CACHE/version.out"
test ! -s "$CACHE/version.err"

NO_PROJECT="$ROOT/.test-tmp/no-project-smoke"
rm -rf "$NO_PROJECT"
mkdir -p "$NO_PROJECT"
if (cd "$NO_PROJECT" && "$SS_BIN" debug dump >/dev/null 2>"$CACHE/no-input.err"); then
  echo "ss debug dump without input or project unexpectedly passed" >&2
  exit 1
fi
grep -F "missing input path or --project" "$CACHE/no-input.err" >/dev/null

if "$SS_BIN" nope >/dev/null 2>"$CACHE/unknown-command.err"; then
  echo "unknown command unexpectedly passed" >&2
  exit 1
fi

"$SS_BIN" debug dump "$FIXTURE/slide.ss" "$CACHE/explicit.json"
"$SS_BIN" debug dump --project "$FIXTURE" --output "$CACHE/project-dir.json"
"$SS_BIN" debug dump --project "$FIXTURE/ss.toml" --output "$CACHE/project-file.json"
(cd "$FIXTURE" && "$SS_BIN" debug dump --output "$CACHE/discovered.json")

cmp "$CACHE/explicit.json" "$CACHE/project-dir.json"
cmp "$CACHE/explicit.json" "$CACHE/project-file.json"
cmp "$CACHE/explicit.json" "$CACHE/discovered.json"
test -s "$CACHE/explicit.json"

echo "project-smoke: ok"
