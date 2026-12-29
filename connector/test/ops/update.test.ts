// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { sign } from "node:crypto";
import { chmod, lstat, readFile, readdir, rename, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { SafeUpdateEngine } from "../../src/ops/update";
import { manifestBytes } from "../../src/ops/manifest";
import { cleanup, exerciseRollback, updateFixture } from "./fixtures";
afterEach(cleanup);

test("failed post-check restores binary and data while keeping delivery and dedup", async () => {
  const result = await exerciseRollback();
  expect(result.outcome).toBe("rolled_back");
  expect(result.binary).toBe("old-binary");
  expect(result.data).toBe("old-data");
  expect(result.delivery).toEqual({ ack: 9, actions: ["already-sent", "post-check-action"] });
});

test("disk preflight refuses before draining, snapshotting or changing slots", async () => {
  const f = await updateFixture(); const previous = await f.slots.active();
  const engine = new SafeUpdateEngine({ ...f.options, availableBytes: async () => 1 });
  await expect(engine.apply(f.request)).rejects.toThrow("update_disk_space");
  expect(f.drained()).toBe(false); expect(await f.slots.active()).toEqual(previous);
  expect(f.events).toEqual(["update.blocked"]);
});
test("opt-in, maintenance rights and an exact tested pair are required", async () => {
  const f = await updateFixture();
  await expect(new SafeUpdateEngine(f.options).apply({ ...f.request, ownerOptIn: false })).rejects.toThrow("update_opt_in_required");
  await expect(new SafeUpdateEngine(f.options).apply({ ...f.request, pairId: "missing" })).rejects.toThrow("update_pair_not_tested");
  f.runtime.authorizeMaintenance = async () => false;
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("update_maintenance_rights");
  expect(f.drained()).toBe(false);
});
test("all post-checks must pass before releasing maintenance", async () => {
  const f = await updateFixture("ok");
  expect(await new SafeUpdateEngine(f.options).apply(f.request)).toEqual({ outcome: "updated" });
  expect(f.checks).toEqual(["handshake", "profile_routing", "media", "durable_delivery"]);
  expect((await f.slots.active()).pair.id).toBe("tested-1"); expect(f.resumed()).toBe(true);
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("new-data-PRIVATE_CANARY");
  expect(f.events.join(" ")).not.toContain("PRIVATE_CANARY");
});
test("a probe timeout stays unknown; rollback still runs after stop joins", async () => {
  const f = await updateFixture("unknown");
  expect(await new SafeUpdateEngine(f.options).apply(f.request)).toEqual({ outcome: "rolled_back", reason: "postcheck_unknown" });
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("old-data");
});
test("tampered artifact never becomes the active binary", async () => {
  const f = await updateFixture(); const old = await f.slots.active();
  await writeFile(f.artifact, "BAD-ARTIFACT");
  expect((await new SafeUpdateEngine(f.options).apply(f.request)).outcome).toBe("rolled_back");
  expect(await f.slots.active()).toEqual(old); expect(f.checks).toEqual([]);
});
test("wrong OS and incompatible delivery formats are blocked", async () => {
  const f = await updateFixture();
  await expect(new SafeUpdateEngine({ ...f.options, platform: { os: "other", arch: process.arch } }).apply(f.request)).rejects.toThrow("update_platform");
  f.signed.manifest.pairs[0]!.deliveryFormat = 3;
  // The test signing key is intentionally local and ephemeral.
  const { generateKeyPairSync } = await import("node:crypto"); const keys = generateKeyPairSync("ed25519");
  const signed = { manifest: f.signed.manifest, signature: sign(null, manifestBytes(f.signed.manifest), keys.privateKey).toString("base64url") };
  await expect(new SafeUpdateEngine({ ...f.options, publicKey: keys.publicKey }).apply({ ...f.request, manifest: signed })).rejects.toThrow("update_data_format");
  expect(f.drained()).toBe(false);
});
test("rollback journal survives a failed stop and recovers in a new engine", async () => {
  const f = await updateFixture(); const stop = f.runtime.stop;
  f.runtime.stop = async () => { throw new Error("PRIVATE_CANARY"); };
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("update_recovery_required");
  expect(f.resumed()).toBe(false);
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("new-data-PRIVATE_CANARY");
  f.runtime.stop = stop;
  expect(await new SafeUpdateEngine(f.options).recover()).toBe("rolled_back");
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("old-data");
  expect(f.events.join(" ")).not.toContain("PRIVATE_CANARY");
});
test("a failed snapshot restores service without running the candidate", async () => {
  const f = await updateFixture(); const capture = f.snapshots.capture.bind(f.snapshots);
  f.snapshots.capture = async () => { throw new Error("PRIVATE_CANARY"); };
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("update_blocked");
  expect(f.drained()).toBe(true); expect(f.resumed()).toBe(true); expect(f.checks).toEqual([]);
  expect((await f.slots.active()).pair.id).toBe("tested-old");
  f.snapshots.capture = capture;
});
test("concurrent engines cannot update the same directory", async () => {
  const f = await updateFixture(); let release!: () => void, entered!: () => void;
  const wait = new Promise<void>(r => { release = r; }), ready = new Promise<void>(r => { entered = r; });
  const drain = f.runtime.drain;
  f.runtime.drain = async () => { await drain(); entered(); await wait; };
  const first = new SafeUpdateEngine(f.options).apply(f.request); await ready;
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow();
  release(); await first;
  expect((await readdir(join(f.root, "ops"))).includes("update.lock")).toBe(false);
});
test("recovery finishes a journal whose connector root was swapped before its agent root", async () => {
  const f = await updateFixture();
  await new SafeUpdateEngine(f.options).apply(f.request);
  const journalPath = join(f.root, "ops/update.json");
  const journal = JSON.parse(await readFile(journalPath, "utf8"));
  const agent = journal.swaps.find((swap: { root: string }) => swap.root === "agent");
  // Recreate the exact boundary: first root done; second root still staged.
  await rename(agent.live, agent.stage); await rename(agent.prior, agent.live);
  await f.slots.switchTo(journal.candidate); journal.phase = "rollback";
  await writeFile(journalPath, JSON.stringify(journal));
  expect(await new SafeUpdateEngine(f.options).recover()).toBe("rolled_back");
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("old-data");
  expect(JSON.parse(await readFile(join(f.home, "dedup.json"), "utf8"))).toEqual(["already-sent", "post-check-action"]);
  expect((await f.slots.active()).pair.id).toBe("tested-old");
});
test("the verified manifest revision survives engine restart", async () => {
  const f = await updateFixture(); await new SafeUpdateEngine(f.options).apply(f.request);
  const { generateKeyPairSync } = await import("node:crypto"); const keys = generateKeyPairSync("ed25519");
  const manifest = structuredClone(f.signed.manifest); manifest.revision = 1;
  const signed = { manifest, signature: sign(null, manifestBytes(manifest), keys.privateKey).toString("base64url") };
  await expect(new SafeUpdateEngine({ ...f.options, publicKey: keys.publicKey }).apply({ ...f.request, manifest: signed })).rejects.toThrow("manifest_stale");
});
test("a tampered old binary blocks an update before drain", async () => {
  const f = await updateFixture(); const old = await f.slots.active();
  await writeFile(await f.slots.path(old), "bad-binary");
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("slot_invalid"); expect(f.drained()).toBe(false);
});

for (const result of ["ok", "failed"] as const) test(`regression: failed ${result} release recovers without restarting or restoring checked data`, async () => {
  const f = await updateFixture(result), starts: string[] = [];
  const start = f.runtime.start, resume = f.runtime.resume;
  f.runtime.start = async slot => { starts.push(slot.pair.id); await start(slot); };
  let attempts = 0;
  f.runtime.resume = async () => { attempts++; throw new Error("PRIVATE_RESUME_CANARY"); };
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("update_recovery_required");
  expect(attempts).toBe(1);
  const phase = result === "ok" ? "commit_resume" : "rollback_resume";
  expect(JSON.parse(await readFile(join(f.root, "ops/update.json"), "utf8")).phase).toBe(phase);
  const active = await f.slots.active(), before = await readFile(join(f.home, "state"));
  const startsBefore = [...starts];
  await expect(new SafeUpdateEngine(f.options).recover()).rejects.toThrow("update_recovery_required");
  expect(attempts).toBe(2); expect(starts).toEqual(startsBefore);
  f.runtime.resume = resume;
  expect(await new SafeUpdateEngine(f.options).recover()).toBe(result === "ok" ? "updated" : "rolled_back");
  expect(await f.slots.active()).toEqual(active);
  expect(await readFile(join(f.home, "state"))).toEqual(before);
  expect(starts).toEqual(startsBefore); expect(f.resumed()).toBe(true);
  expect(await new SafeUpdateEngine(f.options).recover()).toBe("none");
  expect(f.events).toContain("update.recovery_required");
  expect(f.events).toContain(result === "ok" ? "update.commit_resume" : "update.rollback_resume");
  expect(f.events.at(-1)).toBe(result === "ok" ? "update.ok" : "update.rolled_back");
  expect(f.events.join(" ")).not.toContain("PRIVATE_RESUME_CANARY");
});

test("regression: update rollback retains executable agent tools", async () => {
  const f = await updateFixture();
  await writeFile(join(f.home, "tool"), "#!/bin/sh\nexit 0\n"); await chmod(join(f.home, "tool"), 0o755);
  expect((await new SafeUpdateEngine(f.options).apply(f.request)).outcome).toBe("rolled_back");
  expect((await lstat(join(f.home, "tool"))).mode & 0o7777).toBe(0o700);
});

test("regression: release recovery is idempotent after a lost resume acknowledgement", async () => {
  const f = await updateFixture("ok"), resume = f.runtime.resume;
  f.runtime.resume = async () => { await resume(); throw new Error("PRIVATE_CANARY"); };
  await expect(new SafeUpdateEngine(f.options).apply(f.request)).rejects.toThrow("update_recovery_required");
  expect(f.resumed()).toBe(true);
  f.runtime.resume = resume;
  expect(await new SafeUpdateEngine(f.options).recover()).toBe("updated");
  expect(f.checks).toHaveLength(4);
  expect(await readFile(join(f.home, "state"), "utf8")).toBe("new-data-PRIVATE_CANARY");
  expect(f.events).toContain("update.recovery_required");
});
