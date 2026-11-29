import { spawn } from "node:child_process";
import { readFile } from "node:fs/promises";
import { ssBin } from "../harness.mjs";
import { terminateProcessTree } from "../process.mjs";

export const settle = () => new Promise((resolve) => setTimeout(resolve, 300));

export class WatchProcess {
  log = "";

  constructor(cwd, args) {
    this.child = spawn(ssBin, [...args, "--watch", "--interval-ms", "50"], {
      cwd, detached: true, stdio: ["ignore", "pipe", "pipe"],
    });
    for (const stream of [this.child.stdout, this.child.stderr]) {
      stream.setEncoding("utf8");
      stream.on("data", (chunk) => { this.log += chunk; });
    }
    this.exit = new Promise((resolve, reject) => {
      this.child.on("error", reject);
      this.child.on("close", (code, signal) => resolve({ code, signal }));
    });
    this.exit.catch(() => {});
    this.deadline = setTimeout(() => this.kill(), 30_000);
  }

  occurrences(text) {
    return this.log.split(text).length - 1;
  }

  async waitForOutput(file, predicate, description) {
    await this.waitFor(async () => {
      try { return predicate(await readFile(file)); } catch (error) {
        if (error.code === "ENOENT") return false;
        throw error;
      }
    }, description);
  }

  async waitFor(predicate, description) {
    const limit = Date.now() + 5_000;
    while (Date.now() < limit) {
      if (await predicate()) return;
      if (this.child.exitCode !== null || this.child.signalCode !== null) break;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    throw new Error(`Timed out waiting for ${description}:\n${this.log}`);
  }

  kill() {
    terminateProcessTree(this.child.pid);
  }

  async close() {
    clearTimeout(this.deadline);
    this.kill();
    await this.exit;
  }
}
