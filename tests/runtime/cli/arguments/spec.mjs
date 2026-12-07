import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { openSync, closeSync } from "node:fs";
import { access, chmod, lstat, mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { ssBin } from "../../harness.mjs";

const directory = await mkdtemp(path.join(os.tmpdir(), "ss-cli-arguments-"));
const source = 'page example\ntext!("Example")\nend\n';
const environment = { ...process.env, HOME: directory, XDG_DATA_HOME: path.join(directory, "data") };
delete environment.NO_COLOR;
delete environment.CLICOLOR;
function run(args, expected = 0, options = {}) {
  const result = spawnSync(ssBin, args, {
    cwd: directory, env: environment, encoding: "utf8", timeout: 15_000,
    killSignal: "SIGKILL", ...options,
  });
  assert.ifError(result.error);
  assert.equal(result.status, expected, `${args.join(" ")}:\n${result.stdout}\n${result.stderr}`);
  return result;
}
async function exists(file) {
  try { await access(path.join(directory, file)); return true; }
  catch (error) { if (error.code === "ENOENT") return false; throw error; }
}
try {
  await writeFile(path.join(directory, "slide.ss"), source);
  await writeFile(path.join(directory, "--input.ss"), source);
  const invalid = [
    ["debug", "dump", "slide.ss", "--format", "html"],
    ["debug", "dump", "slide.ss", "--diagnostics-json", "diagnostics.json"],
    ["debug", "dump", "slide.ss", "--interval-ms", "1"],
    ["debug", "dump", "--output", "--quiet", "slide.ss"],
    ["debug", "dump", "--jobs", "1", "--jobs=2", "slide.ss"],
    ["debug", "dump", "-q"], ["lsp", "--unknown"], ["--version", "extra"],
    ["render", "--interval-ms", "100"],
    ["render", "slide.ss", "--watch", "--interval-ms", "10"],
    ["cache", "clear", "--scope=global", "--force"],
    ["help", "render", "extra"], ["help", "unknown"],
    ["debug", "layout", "unknown", "--output", "unexpected.json"],
    ["init", "unexpected", "--package", "--no-git", "--user", "owner"],
    ["debug", "dump", "slide.ss", "--profile", "unexpected-profile", "--unknown"],
  ];
  for (const args of invalid) {
    const result = run(args, 2);
    assert.equal(result.stdout, "");
    assert.match(result.stderr, /Usage: ss/);
  }
  for (const file of ["--quiet", "diagnostics.json", "unexpected.json", "unexpected", "unexpected-profile"]) {
    assert.equal(await exists(file), false, `invalid arguments wrote ${file}`);
  }
  for (const args of [
    ["render", "slide.ss", "--help"], ["help", "debug", "layout", "trace"],
    ["debug", "layout", "trace", "--help"], ["package", "add", "-h"],
    ["completion", "--help"], ["--color=never", "help", "render", "--watch"],
    ["debug", "dump", "slide.ss", "--profile", "help-profile", "--help"],
  ]) {
    const result = run(args);
    assert.match(result.stdout, /Usage: ss/);
    assert.equal(result.stderr, "");
  }
  assert.equal(await exists("help-profile"), false);
  // Help shows examples of its own command and only options this build has.
  const layoutHelp = run(["debug", "layout", "--help"]).stdout;
  assert.match(layoutHelp, /ss debug layout conflicts /);
  assert.doesNotMatch(layoutHelp, /ss debug schedule /);
  const lspHelp = run(["lsp", "--help"]).stdout;
  const recording = /\n  --profile\b/.test(lspHelp);
  assert.equal(/--profile records/.test(lspHelp), recording, `lsp help describes --profile only when it offers it:\n${lspHelp}`);
  const dump = run(["debug", "dump", "slide.ss", "--color", "never"]);
  assert.equal(JSON.parse(dump.stdout).page_order.length, 1);
  assert.doesNotMatch(dump.stderr, /[\x1b\r]/);
  const quiet = run(["debug", "dump", "--quiet", "--", "--input.ss"]);
  assert.equal(JSON.parse(quiet.stdout).page_order.length, 1);
  assert.equal(quiet.stderr, "");
  run(["debug", "dump", "slide.ss", "--output=--quiet", "--quiet"]);
  assert.equal(JSON.parse(await readFile(path.join(directory, "--quiet"), "utf8")).page_order.length, 1);
  assert.equal(run(["debug", "dump", "missing.ss"], 1).stdout, "");
  await writeFile(path.join(directory, "broken.ss"), "page broken\nlet value =\nend\n");
  assert.doesNotMatch(run(["debug", "dump", "broken.ss"], 1).stderr, /\x1b/);
  assert.match(run(["debug", "dump", "broken.ss", "--color=always"], 1).stderr, /\x1b/);
  const stats = run(["cache", "stats"]);
  assert.match(stats.stdout, /render cache:/);
  assert.equal(stats.stderr, "");
  const doctor = run(["doctor", "slide.ss"]);
  assert.match(doctor.stdout, /ss doctor/);
  for (const detail of ["commit:", "native PDF:", "profiling:"]) assert(doctor.stdout.includes(detail), detail);
  const version = run(["--version"]);
  assert.match(version.stdout, /^ss \S+\n$/);
  assert.equal(version.stderr, "");
  assert.equal(run(["-V"]).stdout, version.stdout);
  assert.equal(doctor.stderr, "");
  if (process.platform === "linux") {
    const full = openSync("/dev/full", "w");
    try {
      for (const args of [["--help"], ["--version"], ["completion", "bash", "--print"]]) {
        run(args, 1, { stdio: ["ignore", full, "pipe"] });
      }
    } finally { closeSync(full); }
  }
  const settings = path.join(directory, "shell-settings");
  const zshrc = path.join(directory, ".zshrc");
  await writeFile(settings, "export EDITOR=vim\n");
  await chmod(settings, 0o600);
  await symlink(settings, zshrc);
  run(["completion", "zsh", "--yes"]);
  assert((await lstat(zshrc)).isSymbolicLink(), "completion replaced the user's config symlink");
  assert.equal((await stat(settings)).mode & 0o777, 0o600);
  assert.match(await readFile(settings, "utf8"), /^export EDITOR=vim\n/);
  assert.match(await readFile(settings, "utf8"), /# >>> ss completion >>>/);
  // A failed write must preserve an existing user completion script.
  const completionFile = path.join(directory, "data/bash-completion/completions/ss");
  await mkdir(path.dirname(completionFile), { recursive: true });
  await writeFile(completionFile, "original completion\n");
  const failure = spawnSync("python3", ["-c", `
import os, resource, signal, sys
resource.setrlimit(resource.RLIMIT_FSIZE, (256, 256))
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
os.execv(sys.argv[1], [sys.argv[1], "completion", "bash", "--yes"])
`, ssBin], { cwd: directory, env: environment, encoding: "utf8", timeout: 15_000, killSignal: "SIGKILL" });
  assert.ifError(failure.error);
  assert.equal(failure.status, 1, failure.stderr);
  assert.equal(await readFile(completionFile, "utf8"), "original completion\n");
  console.log("CLI argument validation, help, exit status, output streams and atomic completion updates passed");
} finally {
  await rm(directory, { recursive: true, force: true });
}
