// SPDX-License-Identifier: MIT
/** Focused workerd runner with no sockets or external services. */
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const output = resolve(root, "../build/hermes-alarm-evidence/alarm-test.mjs");
const disk = mkdtempSync(resolve(tmpdir(), "w22-alarm-runtime-"));
function run(program: string, args: string[]): void {
  const result = spawnSync(program, args, { cwd: root, stdio: "inherit" });
  if (result.error || result.status !== 0) throw new Error("alarm_test_command_failed");
}
try {
  mkdirSync(dirname(output), { recursive: true });
  run(resolve(root, "node_modules/.bin/esbuild"), [
    "test/gateway-alarm-evidence.workerd.ts", "--bundle", "--format=esm", "--platform=neutral",
    "--external:cloudflare:workers", "--external:node:*", `--outfile=${output}`,
  ]);
  run(resolve(root, "node_modules/.bin/workerd"), ["test",
    `--directory-path=alarm-test-storage=${disk}`, "test/gateway-alarm-evidence.workerd.capnp"]);
} finally { rmSync(disk, { recursive: true, force: true }); }
