// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { chmod, link, readFile, rename, writeFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { runtimeFixture } from "./update-runtime-fixture";

test("ek4f3: process death releases exclusion while live updaters remain excluded", async () => {
  const f = await runtimeFixture({ hosted: true });
  const child = Bun.spawn([process.execPath, "-e", `
    const { updateInstalled } = await import(${JSON.stringify(join(import.meta.dir, "../../src/cli/update.ts"))});
    await updateInstalled({target:${JSON.stringify(f.target)}, config:${JSON.stringify(f.config)}, unit:${JSON.stringify(f.unit)}, system:false,
      run: async argv => ({code:0, stdout:argv.includes('--property=FragmentPath') ? ${JSON.stringify(f.unit)} : argv.includes('--property=NeedDaemonReload') ? 'no' : ''}),
      out: line => { if(line.includes('"connector_update_lock_ok"')) { process.stdout.write('locked\\n'); Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0); } }
    });
  `], { stdout: "pipe", stderr: "ignore" });
  try {
    const reader = child.stdout.getReader();
    try {
      const ready = await Promise.race([reader.read(), Bun.sleep(3000).then(() => { throw Error("lock_worker_not_ready"); })]);
      expect(new TextDecoder().decode(ready.value)).toBe("locked\n");
    } finally { reader.releaseLock(); }
    await expect(f.update()).rejects.toHaveProperty("errorCode", "update_lock_failed");
    expect(f.lines.join()).toContain("connector_update_lock_failed");
    expect(f.restarts()).toBe(0);
    child.kill("SIGKILL"); await child.exited;
    await f.update();
    expect(f.lines.join()).toContain("connector_update_operation_ok");
    await f.preserved();
  } finally { if (child.exitCode === null) child.kill("SIGKILL"); await child.exited; await f.close(); }
}, 30000);

for (const boundary of ["prepared", "linked", "replaced", "stopped", "rollback"] as const) test(`w68dl: reconcile interruption at ${boundary} before normal health checks`, async () => {
  const f = await runtimeFixture({ hosted: true });
  try {
    const pointer = { version: "0.2.20", issuedAt: "2026-10-29T00:00:00.000Z" };
    const hash = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");
    await writeFile(f.target + ".release-latest.pending", JSON.stringify(pointer), { mode: 0o644 });
    await writeFile(f.target + ".update-pending.json", JSON.stringify({ version: pointer.version, sha256: hash(f.newBinary), previousSha256: hash(f.oldBinary), pointer }), { mode: 0o600 });
    if (boundary !== "prepared") await link(f.target, f.target + ".update-previous");
    if (["replaced", "stopped", "rollback"].includes(boundary)) {
      const staged = f.target + ".test-stage";
      await writeFile(staged, f.newBinary); await chmod(staged, 0o755); await rename(staged, f.target);
    }
    if (boundary === "stopped") await f.stop();
    if (boundary === "rollback") {
      await f.start();
      await rename(f.target + ".update-previous", f.target);
    }
    await f.update();
    expect(f.lines.join()).toContain("connector_update_resume_ok");
    expect(f.lines.join()).not.toContain("connector_update_health_before_failed");
    expect(existsSync(f.target + ".update-pending.json")).toBe(false);
    expect(existsSync(f.target + ".update-previous")).toBe(false);
    expect(await readFile(f.target)).toEqual(f.newBinary);
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

test("recovery refreshes an older mixed-binding unit while retaining its boot command", async () => {
  const f = await runtimeFixture({ hosted: true });
  try {
    const original = await readFile(f.unit, "utf8");
    await writeFile(f.unit, original.replace(/^EnvironmentFile=.*\n/m, ""));
    await f.update();
    const refreshed = await readFile(f.unit, "utf8");
    expect(refreshed).toContain(`EnvironmentFile=-${f.root}/openclaw.env\n`);
    expect(refreshed.match(/^ExecStart=.*$/m)?.[0]).toBe(original.match(/^ExecStart=.*$/m)?.[0]);
    expect(f.lines.join()).toContain("connector_update_unit_ok");
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

test("stopped-daemon recovery enforces journal authority and retains unconfirmed rollback material", async () => {
  const f = await runtimeFixture({ hosted: true });
  try {
    const pointer = { version: "0.2.20", issuedAt: "2026-10-29T00:00:00.000Z" };
    const hash = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");
    const state = await f.status();
    const authority = state.bindings.map((b: { id: string; pairing: { state: string; devices: string[] } }) => ({ id: b.id, pairing: { state: b.pairing.state, devices: [...b.pairing.devices, "synthetic-authority-canary"] } }));
    await writeFile(f.target + ".release-latest.pending", JSON.stringify(pointer), { mode: 0o644 });
    await writeFile(f.target + ".update-pending.json", JSON.stringify({ version: pointer.version, sha256: hash(f.newBinary), previousSha256: hash(f.oldBinary), pointer, authority }), { mode: 0o600 });
    await link(f.target, f.target + ".update-previous");
    const staged = f.target + ".test-stage";
    await writeFile(staged, f.newBinary); await chmod(staged, 0o755); await rename(staged, f.target);
    await f.stop();
    await expect(f.update()).rejects.toHaveProperty("errorCode", "update_health_unavailable");
    expect(f.lines.join()).toContain("connector_update_rollback_failed");
    expect(f.lines.join()).toContain("connector_update_resume_failed");
    expect(f.lines.join()).not.toContain("synthetic-authority-canary");
    expect(existsSync(f.target + ".update-pending.json")).toBe(true);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    await f.preserved();
  } finally { await f.close(); }
}, 30000);
