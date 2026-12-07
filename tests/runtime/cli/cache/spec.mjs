import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { access, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { projectCacheDir, renderCacheDir, ssBin } from "../../harness.mjs";

const directory = await mkdtemp(path.join(os.tmpdir(), "ss-cli-cache-"));
const home = path.join(directory, "home");
const projectCache = renderCacheDir(directory);
// `environment` replaces variables of this process; undefined removes one.
function run(args, expected = 0, environment = {}, cwd = directory) {
  const env = { ...process.env, HOME: home, ...environment };
  for (const [name, value] of Object.entries(env)) if (value === undefined) delete env[name];
  const result = spawnSync(ssBin, ["cache", ...args], {
    cwd, env, encoding: "utf8", timeout: 15_000, killSignal: "SIGKILL",
  });
  assert.ifError(result.error);
  assert.equal(result.status, expected, `${args.join(" ")}:\n${result.stdout}\n${result.stderr}`);
  if (expected === 0) assert.equal(result.stderr, "");
  return expected === 0 ? result.stdout : result.stderr;
}
async function missing(file) {
  await assert.rejects(access(file), { code: "ENOENT" });
}
function partition(stdout) {
  return stdout.match(/^project cache: (.+)$/m)?.[1];
}
let elsewhere;
try {
  await mkdir(home);
  await mkdir(path.join(projectCache, "artifacts/native"), { recursive: true });
  const marker = path.join(projectCache, "artifacts/native/unused.bin");
  await writeFile(marker, Buffer.alloc(2 * 1024 * 1024));
  await writeFile(path.join(directory, "ss.toml"), '[project]\nentry = "slide.ss"\n[cache]\nautomatic_pruning = false\nmax_size_mib = 1\nprune_interval_seconds = 86400\n');
  const stats = run(["stats"]);
  assert.match(stats, new RegExp(`^render cache: ${projectCache.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`, "m"));
  assert.equal(stats, run(["stats", "--scope=project"]));

  // The cache root is $XDG_CACHE_HOME/ss for an absolute XDG_CACHE_HOME and
  // ~/.cache/ss otherwise; each project directory has its own partition.
  assert.equal(partition(stats), projectCacheDir(directory));
  assert(partition(stats).startsWith(path.join(process.env.XDG_CACHE_HOME, "ss", "projects") + path.sep), stats);
  for (const xdg of [undefined, "", "relative/cache"]) {
    const fallback = partition(run(["stats"], 0, { XDG_CACHE_HOME: xdg }));
    assert.equal(fallback, projectCacheDir(directory, { HOME: home }));
    assert(fallback.startsWith(path.join(home, ".cache", "ss", "projects") + path.sep), fallback);
  }
  assert.match(run(["stats"], 1, { XDG_CACHE_HOME: undefined, HOME: undefined }), /UserCacheUnavailable/);
  await missing(path.join(home, ".cache"));

  // --project selects the partition from anywhere; without ss.toml the
  // current directory is the project.
  elsewhere = await mkdtemp(path.join(os.tmpdir(), "ss-cli-cache-elsewhere-"));
  assert.equal(partition(run(["stats", "--project", directory], 0, {}, elsewhere)), projectCacheDir(directory));
  assert.equal(partition(run(["stats", "--project", path.join(directory, "ss.toml")], 0, {}, elsewhere)), projectCacheDir(directory));
  assert.equal(partition(run(["stats"], 0, {}, elsewhere)), projectCacheDir(elsewhere));
  assert.notEqual(projectCacheDir(elsewhere), projectCacheDir(directory));
  assert.match(run(["stats", "--project", path.join(directory, "missing")], 1), /ProjectConfigNotFound/);
  assert.match(run(["stats", "--project", path.join(directory, "missing.toml")], 1), /ProjectConfigNotFound/);
  run(["stats", "--project", directory, "--scope=global"], 2);

  // A deck without ss.toml above it is the project of its directory, for
  // ss cache as for ss render; the directory or the deck selects it.
  const loose = path.join(elsewhere, "loose");
  await mkdir(loose);
  await writeFile(path.join(loose, "deck.ss"), "page main\nend\n");
  const rendered = spawnSync(ssBin, ["render", "--quiet", "loose/deck.ss", "--output", "loose/deck.pdf"], {
    cwd: elsewhere, env: { ...process.env, HOME: home }, encoding: "utf8", timeout: 60_000, killSignal: "SIGKILL",
  });
  assert.equal(rendered.status, 0, rendered.stderr);
  await access(renderCacheDir(loose));
  assert.equal(partition(run(["stats", "--project", loose], 0, {}, elsewhere)), projectCacheDir(loose));
  assert.equal(partition(run(["stats", "--project", "loose/deck.ss"], 0, {}, elsewhere)), projectCacheDir(loose));
  assert.notEqual(projectCacheDir(loose), projectCacheDir(elsewhere));
  run(["clear", "--project", loose], 0, {}, elsewhere);
  await missing(renderCacheDir(loose));
  // A directory below a project belongs to that project.
  const nested = path.join(directory, "nested");
  await mkdir(nested);
  assert.equal(partition(run(["stats", "--project", nested], 0, {}, elsewhere)), projectCacheDir(directory));

  // The global cache, of tree-sitter sources, is tree-sitter/ in the same
  // user cache directory.
  const globalStats = run(["stats", "--scope=global"]);
  const globalCache = globalStats.match(/^global cache: (.+)$/m)?.[1];
  const currentBundle = globalStats.match(/^current bundle: (.+)$/m)?.[1];
  assert.equal(globalCache, path.join(process.env.XDG_CACHE_HOME, "ss", "tree-sitter"), globalStats);
  for (const xdg of [undefined, "relative/cache"]) {
    const fallback = run(["stats", "--scope=global"], 0, { XDG_CACHE_HOME: xdg }).match(/^global cache: (.+)$/m)?.[1];
    assert.equal(fallback, path.join(home, ".cache", "ss", "tree-sitter"));
  }
  assert.match(run(["stats", "--scope=global"], 1, { XDG_CACHE_HOME: undefined, HOME: undefined }), /UserCacheUnavailable/);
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
  // Clearing keeps only the lease lock, inside the cache directory.
  assert.deepEqual(await readdir(globalCache), ["lease.lock"]);
  await missing(`${globalCache}.lock`);
  await access(marker);

  // Clearing removes the render cache and the pages of `ss present`, and
  // keeps fetched packages.
  const page = path.join(projectCacheDir(directory), "present", "deck.html");
  const packages = path.join(projectCacheDir(directory), "packages", "sources");
  await mkdir(path.dirname(page), { recursive: true });
  await writeFile(page, "<html></html>");
  await mkdir(packages, { recursive: true });
  assert.match(run(["clear", "--project", directory], 0, {}, elsewhere), /cleared present pages:/);
  await missing(projectCache);
  await missing(path.dirname(page));
  await access(packages);
  console.log("CLI cache scopes isolate project partitions and global caches; the cache root follows XDG_CACHE_HOME and HOME");
} finally {
  await rm(directory, { recursive: true, force: true });
  await rm(projectCacheDir(directory), { recursive: true, force: true });
  if (elsewhere) {
    await rm(elsewhere, { recursive: true, force: true });
    await rm(projectCacheDir(elsewhere), { recursive: true, force: true });
    await rm(projectCacheDir(path.join(elsewhere, "loose")), { recursive: true, force: true });
  }
}
