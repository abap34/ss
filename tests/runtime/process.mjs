import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { realpathSync, rmSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repository = path.resolve(fileURLToPath(new URL("../..", import.meta.url)));

let isolatedCache;

// Points XDG_CACHE_HOME of this process, and so of every ss it starts, at a
// directory of this run of the spec under .test-tmp, so tests never read or
// write the user's cache. A passing run removes the directory; a failing run
// keeps it for inspection. Zig and Playwright, which also read
// XDG_CACHE_HOME, keep the user's caches (`zig build` does the same).
export function isolateUserCache(spec = process.argv[1]) {
  if (isolatedCache) return isolatedCache;
  const relative = path.relative(repository, path.resolve(spec));
  const name = relative.startsWith("..") || path.isAbsolute(relative) ? path.basename(spec) : relative;
  const base = process.env.XDG_CACHE_HOME || (process.env.HOME && path.join(process.env.HOME, ".cache"));
  if (base) {
    process.env.ZIG_GLOBAL_CACHE_DIR ??= path.join(base, "zig");
    if (process.platform === "linux") process.env.PLAYWRIGHT_BROWSERS_PATH ??= path.join(base, "ms-playwright");
  }
  isolatedCache = path.join(repository, ".test-tmp", "xdg-cache", name, String(process.pid));
  process.env.XDG_CACHE_HOME = isolatedCache;
  process.on("exit", (code) => {
    if (code !== 0) return;
    try { rmSync(isolatedCache, { recursive: true, force: true, maxRetries: 3 }); } catch {}
  });
  return isolatedCache;
}

// The cache partition ss uses for the project in `directory`; mirrors
// src/utils/user_cache.zig.
export function projectCacheDir(directory, env = process.env) {
  const xdg = env.XDG_CACHE_HOME;
  const cacheRoot = xdg && path.isAbsolute(xdg) ? path.join(xdg, "ss") : path.join(env.HOME, ".cache", "ss");
  let canonical = path.resolve(directory);
  try { canonical = realpathSync(canonical); } catch {}
  const bytes = [...Buffer.from(path.basename(canonical))].slice(0, 48)
    .map(byte => /[A-Za-z0-9._-]/.test(String.fromCharCode(byte)) ? String.fromCharCode(byte) : "_").join("");
  const name = bytes === "" || bytes === "." || bytes === ".." ? "project" : bytes;
  const hash = createHash("sha256").update(canonical).digest("hex").slice(0, 16);
  return path.join(cacheRoot, "projects", `${name}-${hash}`);
}

// The render cache of the project in `directory`.
export function renderCacheDir(directory, env = process.env) {
  return path.join(projectCacheDir(directory, env), "render");
}

// Terminate descendants before their parent disappears from the process table.
// External artifact tools may own process groups distinct from the CLI's group.
export function terminateProcessTree(pid) {
  if (!pid) return;
  if (process.platform === "win32") {
    spawnSync("taskkill", ["/pid", String(pid), "/t", "/f"], { timeout: 2_000, stdio: "ignore" });
    return;
  }
  const table = spawnSync("ps", ["-eo", "pid=,ppid="], {
    encoding: "utf8", timeout: 2_000, maxBuffer: 4 * 1024 * 1024,
  });
  const children = new Map();
  for (const line of (table.stdout ?? "").trim().split("\n")) {
    const [child, parent] = line.trim().split(/\s+/).map(Number);
    if (!Number.isInteger(child) || !Number.isInteger(parent) || child <= 0) continue;
    const siblings = children.get(parent) ?? [];
    siblings.push(child);
    children.set(parent, siblings);
  }
  const descendants = [pid];
  for (let index = 0; index < descendants.length; index++) {
    descendants.push(...(children.get(descendants[index]) ?? []));
  }
  for (const child of descendants.reverse()) {
    signal(-child);
    signal(child);
  }
}

function signal(pid) {
  try { process.kill(pid, "SIGKILL"); } catch (error) {
    if (error.code !== "ESRCH") throw error;
  }
}
