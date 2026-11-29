import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { access, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { ssBin } from "../../harness.mjs";

const directory = await mkdtemp(path.join(os.tmpdir(), "ss-cli-cache-"));
const home = path.join(directory, "home");
const projectCache = path.join(directory, ".ss-cache/render");
function run(args, expected = 0) {
  const result = spawnSync(ssBin, ["cache", ...args], {
    cwd: directory, env: { ...process.env, HOME: home },
    encoding: "utf8", timeout: 15_000, killSignal: "SIGKILL",
  });
  assert.ifError(result.error);
  assert.equal(result.status, expected, `${args.join(" ")}:\n${result.stdout}\n${result.stderr}`);
  if (expected === 0) assert.equal(result.stderr, "");
  return result.stdout;
}
async function missing(file) {
  await assert.rejects(access(file), { code: "ENOENT" });
}
try {
  await mkdir(home);
  await mkdir(path.join(projectCache, "artifacts/native"), { recursive: true });
  const marker = path.join(projectCache, "artifacts/native/unused.bin");
  await writeFile(marker, Buffer.alloc(2 * 1024 * 1024));
  await writeFile(path.join(directory, "ss.toml"), '[project]\nentry = "slide.ss"\n[cache]\nautomatic_pruning = false\nmax_size_mib = 1\nprune_interval_seconds = 86400\n');
  assert.match(run(["stats"]), /render cache:/);
  assert.equal(run(["stats"]), run(["stats", "--scope=project"]));

  const globalStats = run(["stats", "--scope=global"]);
  const globalCache = globalStats.match(/^global cache: (.+)$/m)?.[1];
  const currentBundle = globalStats.match(/^current bundle: (.+)$/m)?.[1];
  assert(globalCache?.startsWith(home + path.sep), globalStats);
  assert(currentBundle?.startsWith(globalCache + path.sep), globalStats);
  const staleBundle = path.join(globalCache, "bundles/stale");
  const temporaryBundle = path.join(globalCache, "bundles/.building-test");
  for (const dir of [staleBundle, temporaryBundle, path.join(currentBundle, "sources")]) {
    await mkdir(dir, { recursive: true });
    await writeFile(path.join(dir, "unused"), "unused parser files");
  }
  const currentParser = path.join(currentBundle, "parser.so");
  await writeFile(currentParser, "current parser");
  assert.match(run(["prune", "--scope=global"]), /removed bundles: 1/);
  await missing(staleBundle);
  await missing(temporaryBundle);
  await missing(path.join(currentBundle, "sources"));
  assert.equal(await readFile(currentParser, "utf8"), "current parser");
  await access(marker);

  // An explicit prune applies the configured limit even with automatic pruning off.
  assert.match(run(["prune"]), /pruned project render cache:/);
  await missing(marker);
  await access(currentParser);
  await mkdir(path.dirname(marker), { recursive: true });
  await writeFile(marker, "retained until clear");
  run(["clear", "--scope=global"]);
  await missing(globalCache);
  await access(marker);
  run(["clear"]);
  await missing(projectCache);
  console.log("CLI cache scopes isolate project and global caches; explicit pruning honors project limits");
} finally {
  await rm(directory, { recursive: true, force: true });
}
