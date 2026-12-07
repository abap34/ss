#!/usr/bin/env node
// Exit statuses and output streams of the CLI: a misuse of the command line
// (an invalid argument, or an output path the command must not write) exits
// with 2, other failures with 1, and a closed stdout ends the command quietly
// with 141; results go to stdout, and failures go to stderr with the same
// `ERROR:` prefix and `Code: message` form as diagnostics.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { ssBin } from "../../harness.mjs";

// Outside the checkout, so that no ss.toml above the directory is found.
const directory = await mkdtemp(path.join(os.tmpdir(), "ss-cli-exit-"));
const environment = { ...process.env, HOME: directory, NO_COLOR: "1" };
const source = "page main\nend\n";

function run(args, expected, cwd = directory) {
  const result = spawnSync(ssBin, args, {
    cwd, env: environment, encoding: "utf8", timeout: 30_000, killSignal: "SIGKILL",
  });
  assert.ifError(result.error);
  assert.equal(result.status, expected, `ss ${args.join(" ")}:\n${result.stdout}\n${result.stderr}`);
  return result;
}

function assertFailure(result, code) {
  assert.equal(result.stdout, "", "a failure printed to stdout");
  const line = result.stderr.split("\n").find((text) => text.startsWith("ERROR: "));
  assert(line, `the failure did not start with ERROR:\n${result.stderr}`);
  if (code) {
    assert(line.includes(`${code}: `), `the failure omitted ${code}:\n${result.stderr}`);
    const message = line.slice(line.indexOf(`${code}: `) + code.length + 2);
    assert.match(message, /^[a-z-]/, `the message should start in lower case:\n${line}`);
    assert(!message.includes(`${code}:`), `the message repeated its code:\n${line}`);
  }
  assert.doesNotMatch(result.stderr, /^(?:init|watch|completion): /m, `a command-specific prefix remained:\n${result.stderr}`);
}

try {
  const slide = path.join(directory, "slide.ss");
  await writeFile(slide, source);

  // Invalid arguments.
  const unknown = run(["render", "slide.ss", "--unknown"], 2);
  assertFailure(unknown);
  assert.match(unknown.stderr, /Usage: ss render/);
  const empty = path.join(directory, "empty");
  await mkdir(empty);
  assertFailure(run(["debug", "dump"], 2, empty));
  assertFailure(run(["debug", "dump", directory], 2), "InputIsDirectory");

  // Recording options exist only in builds with profiling.
  const doctor = run(["doctor", "slide.ss"], 0);
  if (!doctor.stdout.includes("profiling: Perfetto")) {
    assertFailure(run(["debug", "dump", "slide.ss", "--profile", "recording"], 2));
    assertFailure(run(["lsp", "--profile-buffer-kb", "64", "--profile", "recording"], 2));
    const help = run(["debug", "dump", "--help"], 0).stdout;
    assert(!help.includes("--profile ") && !help.includes("--profile-buffer-kb"), `help offered a recording option:\n${help}`);
    assert(help.includes("--measure-profile"), "help omitted --measure-profile, which every build supports");
    const offered = run(["completion", "bash", "--print"], 0).stdout.split("\n").find((line) => line.includes("'debug dump') printf") && line.includes("--output"));
    assert(offered && !offered.includes("--profile"), `completion offered a recording option:\n${offered}`);
    for (const shell of ["zsh", "fish"]) {
      const script = run(["completion", shell, "--print"], 0).stdout;
      // Option lists start with --help; fish also writes one rule per option.
      const recording = script.split("\n").filter((line) =>
        (line.includes("--help") && /\s--profile(?:-buffer-kb)?\s/.test(line)) || /-l profile(?:-buffer-kb)?\s/.test(line));
      assert.deepEqual(recording, [], `${shell} completion offered a recording option`);
    }
  }

  // Output paths the command must not write.
  assertFailure(run(["debug", "dump", "slide.ss", "--output", "slide.ss"], 2), "OutputPathConflictsWithInput");
  assertFailure(run(["render", "slide.ss", "--output", directory], 2), "OutputPathIsDirectory");
  assertFailure(run(["render", "slide.ss", "--output", "missing/out.pdf"], 2), "OutputParentNotFound");
  assertFailure(run(["render", "slide.ss", "--output", "out.pdf", "--diagnostics-json", "out.pdf"], 2), "OutputPathsConflict");
  assert.equal(await readFile(slide, "utf8"), source, "a rejected output modified the input");

  // Other failures.
  assertFailure(run(["debug", "dump", "missing.ss"], 1), "InputNotFound");
  await writeFile(path.join(directory, "broken.ss"), "page broken\nlet value =\nend\n");
  assertFailure(run(["debug", "dump", "broken.ss"], 1));

  // A reader that stops early closes stdout: the command ends quietly with
  // 141, the status a shell reports for a command SIGPIPE stops. The reader
  // exits before ss starts, so every write finds the pipe closed.
  for (const args of [["cache", "stats"], ["debug", "dump", "--quiet", "slide.ss"]]) {
    const piped = spawnSync("bash", ["-c", '{ sleep 0.3; "$@"; } | true; echo "status=${PIPESTATUS[0]}"', "bash", ssBin, ...args], {
      cwd: directory, env: environment, encoding: "utf8", timeout: 30_000, killSignal: "SIGKILL",
    });
    assert.ifError(piped.error);
    assert.equal(piped.stdout, "status=141\n", `ss ${args.join(" ")} into a closed pipe:\n${piped.stdout}\n${piped.stderr}`);
    assert.equal(piped.stderr, "", `ss ${args.join(" ")} reported a closed pipe:\n${piped.stderr}`);
  }

  // Results go to stdout.
  const dump = run(["debug", "dump", "--quiet", "slide.ss"], 0);
  assert.equal(JSON.parse(dump.stdout).page_order.length, 1);
  assert.equal(dump.stderr, "");

  // A browser that does not open is reported in words, not by an error name.
  const opener = path.join(directory, "bin");
  await mkdir(opener);
  await writeFile(path.join(opener, process.platform === "darwin" ? "open" : "xdg-open"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  const unopened = spawnSync(ssBin, ["present", "slide.ss", "--quiet"], {
    cwd: directory, env: { ...environment, PATH: `${opener}:${process.env.PATH}` },
    encoding: "utf8", timeout: 60_000, killSignal: "SIGKILL",
  });
  assert.ifError(unopened.error);
  assert.equal(unopened.status, 1, unopened.stderr);
  assert.match(unopened.stderr, /^ERROR: could not open the browser \(the browser opener exited with an error\); open the URL above/m);

  const deck = path.join(directory, "deck");
  const created = run(["init", deck], 0);
  assert.match(created.stdout, /^created ss project: /);
  assert.match(created.stdout, /\nnext:\n {2}ss render --project /);
  assert.equal(created.stderr, "", "init printed its result on stderr");
  assertFailure(run(["init", deck], 1));
  assertFailure(run(["init", path.join(directory, "other"), "--entry", "../outside.ss"], 2));
} finally {
  await rm(directory, { recursive: true, force: true });
}
console.log("CLI exit statuses: usage errors, rejected outputs, failures and result streams passed");
