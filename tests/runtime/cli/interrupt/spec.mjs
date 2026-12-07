import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import { ssBin } from "../../harness.mjs";
import { terminateProcessTree } from "../../process.mjs";

const directory = await mkdtemp(path.join(os.tmpdir(), "ss-cli-interrupt-"));
const bin = path.join(directory, "bin");
const pidsFile = path.join(directory, "children.json");
const pids = [];
const active = new Set();
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
function launch(args, env = {}) {
  const child = spawn(ssBin, args, {
    cwd: directory, detached: true, stdio: ["pipe", "pipe", "pipe"],
    env: { ...process.env, HOME: directory, ...env },
  });
  active.add(child);
  let stderr = "";
  child.stdout.resume();
  child.stderr.on("data", chunk => { stderr += chunk; });
  const exit = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => { active.delete(child); resolve({ code, signal, stderr }); });
  });
  return { child, exit, stderr: () => stderr };
}
async function waitFor(predicate, message) {
  const deadline = Date.now() + 8000;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await delay(20);
  }
  throw new Error(message);
}
async function interrupt(running, signal, expected) {
  // Send only to ss; its own cleanup must stop child process groups.
  running.child.kill(signal);
  let timer;
  try {
    const result = await Promise.race([
      running.exit,
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`${signal} did not finish`)), 8000); }),
    ]);
    assert.equal(result.code, expected, JSON.stringify(result));
    assert.equal(result.signal, null);
  } finally { clearTimeout(timer); }
}
async function alive(pid) {
  try {
    process.kill(pid, 0);
    if (process.platform === "linux") {
      const stat = await readFile(`/proc/${pid}/stat`, "utf8");
      if (/\) Z /.test(stat)) return false;
    }
    return true;
  } catch (error) {
    if (error.code === "ESRCH" || error.code === "ENOENT") return false;
    throw error;
  }
}
try {
  await mkdir(bin);
  const fakeGit = path.join(bin, "git");
  await writeFile(fakeGit, `#!/usr/bin/env python3
import json, os, subprocess, time
child = subprocess.Popen(["sleep", "60"])
with open(os.environ["SS_TEST_CHILD_PIDS"], "w") as stream:
    json.dump([os.getpid(), child.pid], stream)
child.wait()
`);
  await chmod(fakeGit, 0o755);
  const external = launch(["init", "--package", "--user", "owner", "example"], {
    PATH: `${bin}${path.delimiter}${process.env.PATH}`,
    SS_TEST_CHILD_PIDS: pidsFile,
  });
  await waitFor(async () => {
    try { pids.push(...JSON.parse(await readFile(pidsFile, "utf8"))); return true; }
    catch (error) { if (error.code === "ENOENT" || error instanceof SyntaxError) return false; throw error; }
  }, "external process did not start");
  await interrupt(external, "SIGINT", 130);
  await waitFor(async () => !(await Promise.all(pids.map(alive))).some(Boolean), "interrupted CLI left child processes running");

  const prompt = launch(["completion", "bash"]);
  await waitFor(() => prompt.stderr().includes("Proceed?"), "completion did not prompt");
  await interrupt(prompt, "SIGINT", 130);

  const lsp = launch(["lsp"]);
  await delay(150);
  await interrupt(lsp, "SIGTERM", 143);

  // A full pipe must remain cancellable even when its reader stops consuming.
  await promisify(execFile)("python3", ["-c", `
import os, signal, subprocess, sys, time
reader, writer = os.pipe()
os.set_blocking(writer, False)
try:
    while True:
        os.write(writer, b"x" * 4096)
except BlockingIOError:
    pass
os.set_blocking(writer, True)
child = subprocess.Popen([sys.argv[1], "--version"], stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE)
try:
    time.sleep(0.15)
    assert child.poll() is None, "full stdout pipe did not block"
    child.send_signal(signal.SIGINT)
    _, stderr = child.communicate(timeout=5)
    assert child.returncode == 130, (child.returncode, stderr)
finally:
    if child.poll() is None:
        child.kill()
        child.wait(timeout=2)
    os.close(reader)
    os.close(writer)
`, ssBin], { cwd: directory, timeout: 8000 });
  // Cleanup that cannot finish, here a progress line blocked on a full
  // stderr pipe, keeps the first signal waiting; a second one ends ss at once.
  await writeFile(path.join(directory, "slide.ss"), 'page one\ntext!("hello")\nend\n');
  await promisify(execFile)("python3", ["-c", `
import os, signal, subprocess, sys, time
reader, writer = os.pipe()
os.set_blocking(writer, False)
try:
    while True:
        os.write(writer, b"x" * 4096)
except BlockingIOError:
    pass
os.set_blocking(writer, True)
child = subprocess.Popen([sys.argv[1], "render", "slide.ss", "--output", "out.pdf"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=writer)
try:
    time.sleep(0.3)
    assert child.poll() is None, "full stderr pipe did not block"
    child.send_signal(signal.SIGINT)
    time.sleep(0.3)
    child.send_signal(signal.SIGTERM)
    child.wait(timeout=5)
    assert child.returncode in (130, 143), child.returncode
finally:
    if child.poll() is None:
        child.kill()
        child.wait(timeout=2)
    os.close(reader)
    os.close(writer)
`, ssBin], { cwd: directory, timeout: 8000, env: { ...process.env, HOME: directory } });
  console.log("CLI interruption cancels external children, interactive input, LSP input and blocked output; a second signal ends a blocked cleanup");
} finally {
  for (const child of active) terminateProcessTree(child.pid);
  for (const pid of pids) if (await alive(pid)) {
    try { process.kill(pid, "SIGKILL"); } catch (error) { if (error.code !== "ESRCH") throw error; }
  }
  await rm(directory, { recursive: true, force: true });
}
