#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: release/tools/pre-release-check.sh [options] vX.Y.Z
       release/tools/pre-release-check.sh [options] vX.Y.Z-patch.N

Run the local checks that should pass before creating and pushing a release tag.

Options:
  --allow-dirty   Allow tracked working tree changes while debugging this script.
  --base COMMIT   With --release-metadata-only, require HEAD to be a release
                  metadata commit directly on COMMIT.
  --release-metadata-only
                  Verify HEAD only changes release metadata, then skip Zig tests and smoke checks.
  -h, --help      Show this help.

Patch releases skip VS Code extension packaging because the Marketplace
publication workflow is limited to normal releases.
EOF
}

fail() {
  echo "pre-release-check: $*" >&2
  exit 1
}

step() {
  echo
  echo "==> $*"
}

run() {
  step "$*"
  "$@"
}

require_command() {
  local name="$1"
  command -v "$name" >/dev/null 2>&1 || fail "required command not found: $name"
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  else
    fail "required command not found: sha256sum or shasum"
  fi
}

is_release_metadata_path() {
  case "$1" in
    release/VERSION | \
      release/CHANGELOG.md | \
      editor/vscode/package.json | \
      editor/vscode/package-lock.json | \
      editor/tree-sitter-ss/package.json | \
      editor/tree-sitter-ss/package-lock.json | \
      editor/tree-sitter-ss/tree-sitter.json | \
      editor/tree-sitter-ss/src/parser.c)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

assert_release_metadata_only_head() {
  local changed_count=0
  local path

  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    changed_count=$((changed_count + 1))
    if ! is_release_metadata_path "$path"; then
      fail "--release-metadata-only requires HEAD to change only release metadata, but HEAD changes: $path"
    fi
  done < <(git diff-tree --no-commit-id --name-only -r HEAD)

  if [[ "$changed_count" -eq 0 ]]; then
    fail "--release-metadata-only requires HEAD to be the release metadata commit"
  fi
}

assert_release_base() {
  local expected="$1"
  local expected_commit
  local actual_parent
  local parent_line
  local -a fields

  expected_commit="$(git rev-parse --verify "${expected}^{commit}")" || fail "release base is not a commit: $expected"
  parent_line="$(git rev-list --parents -n 1 HEAD)"
  read -r -a fields <<< "$parent_line"
  if [[ "${#fields[@]}" -ne 2 ]]; then
    fail "--base requires HEAD to be a single-parent release metadata commit"
  fi

  actual_parent="$(git rev-parse HEAD^)"
  if [[ "$actual_parent" != "$expected_commit" ]]; then
    fail "--base expected HEAD parent $expected_commit, got $actual_parent"
  fi
}

tag=""
allow_dirty=false
release_metadata_only=false
release_base=""

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --allow-dirty)
      allow_dirty=true
      shift
      ;;
    --base)
      if [[ "$#" -lt 2 ]]; then
        fail "--base requires a commit"
      fi
      release_base="$2"
      shift 2
      ;;
    --release-metadata-only)
      release_metadata_only=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      fail "unknown option: $1"
      ;;
    *)
      if [[ -n "$tag" ]]; then
        fail "multiple tags given: $tag and $1"
      fi
      tag="$1"
      shift
      ;;
  esac
done

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

if [[ -z "$tag" ]]; then
  tag="v$(tr -d '[:space:]' < release/VERSION)"
fi
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-patch\.[1-9][0-9]*)?$ ]] || fail "release tag must look like v0.1.0 or v0.1.1-patch.1, got $tag"
if [[ -n "$release_base" && "$release_metadata_only" != true ]]; then
  fail "--base requires --release-metadata-only"
fi

version="${tag#v}"
formula_name="ss"
patch_release=false
if [[ "$version" =~ -patch\.[1-9][0-9]*$ ]]; then
  formula_name="ss@$version"
  patch_release=true
fi
commit="$(git rev-parse HEAD)"
short_commit="$(git rev-parse --short HEAD)"
workspace_dir="$root/.test-tmp/pre-release-check/$tag"
notes_path="$workspace_dir/release-notes.md"
archive_path="$workspace_dir/ss-$version.tar.gz"
formula_path="$workspace_dir/${formula_name}.rb"
vsix_path="$workspace_dir/ss-language-support-$tag.vsix"

mkdir -p "$workspace_dir"

if [[ "$allow_dirty" != true ]]; then
  git update-index -q --refresh
  git diff-index --quiet HEAD -- || fail "tracked working tree has unstaged changes"
  git diff --cached --quiet || fail "tracked working tree has staged changes"
fi

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  fail "local tag already exists: $tag"
fi

remote_tag_status=0
git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1 || remote_tag_status="$?"
case "$remote_tag_status" in
  0) fail "remote tag already exists on origin: $tag" ;;
  2) ;;
  *) fail "could not check origin for existing tag $tag" ;;
esac

release_version="$(tr -d '[:space:]' < release/VERSION)"
[[ "$release_version" == "$version" ]] || fail "release/VERSION is $release_version but tag is $tag"

if [[ "$release_metadata_only" == true ]]; then
  assert_release_metadata_only_head
  if [[ -n "$release_base" ]]; then
    assert_release_base "$release_base"
  fi
fi

require_command git
require_command zig
require_command node
require_command npm
require_command pkg-config
require_command qpdf
require_command ruby

run pkg-config --exists cairo pangocairo librsvg-2.0

step "release metadata"
release/tools/preflight.py "$tag"
run python3 tests/release/release_tools_spec.py
run python3 tests/release/notes_spec.py
run python3 tests/release/vscode/spec.py
release/tools/changelog-section.py "$tag" > "$notes_path"
test -s "$notes_path"

if [[ "$release_metadata_only" == true ]]; then
  echo
  echo "pre-release-check: release metadata-only HEAD; skipped Zig tests and smoke checks"
else
  run zig build test
fi

run zig build -Doptimize=ReleaseFast -Dversion="$version" -Dcommit="$commit"

step "built ss version"
version_output="$(zig-out/bin/ss --version)"
echo "$version_output"
[[ "$version_output" == "ss $version" ]] || fail "unexpected ss --version output for $tag"
build_details="$(zig-out/bin/ss doctor --project tests/fixtures/project-basic)"
grep -Fqx "commit: $commit" <<< "$build_details" || fail "unexpected ss doctor build commit for $tag"

if [[ "$release_metadata_only" != true ]]; then
  run tests/smoke/project.sh
  run node tests/smoke/lsp.mjs
fi

step "tree-sitter grammar"
(
  cd editor/tree-sitter-ss
  npm ci
  npm test
)

if [[ "$patch_release" == true ]]; then
  echo
  echo "pre-release-check: patch release; skipped VS Code extension packaging"
else
  step "VS Code extension"
  (
    cd editor/vscode
    npm ci
    npm run package -- --out "$vsix_path" --allow-missing-repository --skip-license
  )
  test -s "$vsix_path"
  run python3 release/tools/check-vscode-package.py "$vsix_path" --version "$version"
fi

step "source archive and Homebrew formula"
git archive --format=tar --prefix="ss-$version/" "$commit" | gzip -n > "$archive_path"
source_sha256="$(sha256_file "$archive_path")"
release/tools/render-homebrew-formula.py \
  --version "$version" \
  --source-url "https://github.com/abap34/ss/releases/download/$tag/ss-$version.tar.gz" \
  --source-sha256 "$source_sha256" \
  --formula-name "$formula_name" \
  --output "$formula_path"
ruby -c "$formula_path"

step "release binary CLI"
render_workspace="$workspace_dir/render-workspace"
rm -rf "$render_workspace"
mkdir -p "$render_workspace/slides" "$render_workspace/output"
cat > "$render_workspace/slides/release-check.ss" <<'SS'
import std:themes/default as *

page release_check
heading!("Release check")
text!("release binary CLI")
text!("local", default_theme().text with { size = 16 })
pageno!()
end
SS

(cd "$render_workspace" && "$root/zig-out/bin/ss" render \
  "$render_workspace/slides/release-check.ss" \
  "$render_workspace/output/direct-render.pdf")

test -s "$render_workspace/output/direct-render.pdf"
qpdf --check "$render_workspace/output/direct-render.pdf" >/dev/null

(cd "$render_workspace" && "$root/zig-out/bin/ss" debug dump \
  "$render_workspace/slides/release-check.ss" \
  "$render_workspace/output/direct-render.json")

test -s "$render_workspace/output/direct-render.json"

if [[ "$allow_dirty" != true ]]; then
  git diff --quiet -- . ':(exclude).ss-cache' || fail "tracked files changed while running pre-release check"
fi

echo
echo "pre-release-check: ok $tag at $short_commit"
