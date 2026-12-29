// SPDX-License-Identifier: MIT
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { hex } from "../../src/e2e/crypto";
import type { Fixture } from "./fixtures";

export function child(f: Fixture, mode: string, envelope?: unknown) {
  // These children exercise delivery durability, not stable MCP endpoints.
  // Never reclaim an ephemeral port that a stopped child has already released.
  const db = new Database(join(f.dir, "delivery.sqlite"));
  try {
    if (db.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='phone_mcp_config'").get())
      db.exec("UPDATE phone_mcp_config SET port=0");
  } finally { db.close(); }
  const pending: any[] = [];
  const waiters = new Map<string, { resolve: (message: any) => void; reject: (error: Error) => void }>();
  let failure: Error | undefined;
  const fail = (error: Error) => {
    failure = error;
    for (const waiter of waiters.values()) waiter.reject(error);
    waiters.clear();
  };
  const proc = Bun.spawn([process.execPath, "--no-env-file", join(import.meta.dir, "crash.fixture.ts")], {
    cwd: join(import.meta.dir, "../.."), env: { PATH: process.env.PATH!, NO_PROXY: "*" }, stdout: "pipe", stderr: "pipe",
    ipc(message) {
      if (message.kind === "child_failed") { fail(Error(`test_child_failed:${message.code}`)); return; }
      const waiter = waiters.get(message.kind);
      if (waiter) { waiters.delete(message.kind); waiter.resolve(message); }
      else pending.push(message);
    },
  });
  void proc.exited.then(code => fail(Error(`test_child_exited:${code}`)));
  proc.send({ kind: "init", dir: f.dir, key: hex(f.key), mode, envelope });
  return {
    async next(kind: string) {
      const index = pending.findIndex(m => m.kind === kind);
      if (index >= 0) return pending.splice(index, 1)[0];
      if (failure) throw failure;
      if (proc.exitCode !== null) throw Error(`test_child_exited:${proc.exitCode}`);
      if (waiters.has(kind)) throw Error("test_duplicate_boundary_waiter");
      return new Promise<any>((resolve, reject) => {
        // This bound is not the property under test because the child IPC marks the exact crash boundary.
        const timer = setTimeout(() => { waiters.delete(kind); reject(Error(`test_boundary_timeout:${kind}`)); }, 90_000);
        waiters.set(kind, { resolve: value => { clearTimeout(timer); resolve(value); }, reject: error => { clearTimeout(timer); reject(error); } });
      });
    },
    async kill() { if (proc.exitCode === null) proc.kill("SIGKILL"); await proc.exited; },
  };
}

