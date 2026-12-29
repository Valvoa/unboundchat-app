// SPDX-License-Identifier: MIT
import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { Database } from "bun:sqlite";
import { LocalBackupStore } from "../../src/ops/backup-store";
import { TestBackupCipher } from "../../src/ops/cipher";
import { manifestBytes, type VersionManifest, type TestedPair } from "../../src/ops/manifest";
import { LocalSnapshots } from "../../src/ops/snapshots";
import { LocalSlots } from "../../src/ops/slots";
import { SafeUpdateEngine, type CheckResult, type UpdatePlan, type UpdateRuntime } from "../../src/ops/update";
import type { OpsEvent } from "../../src/ops/common";

const roots: string[] = [];
export async function cleanup() { for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true }); }
export async function temp() { const root = await mkdtemp(join(import.meta.dir, ".tmp-")); roots.push(root); return root; }
export function signedManifest(now = Date.now()) {
  const keys = generateKeyPairSync("ed25519");
  const manifest: VersionManifest = { schema: 1, revision: 2, issuedAt: now - 1000, expiresAt: now + 60000,
    pairs: [{ id: "tested-1", connectorVersion: "1.1.0", agentKind: "hermes", agentVersion: "2.0.0", os: process.platform,
      arch: process.arch, fromDataFormats: [1], dataFormat: 2, deliveryFormat: 1, artifactBytes: 7, artifactSha256: "a".repeat(64) }] };
  const signed = { manifest, signature: sign(null, manifestBytes(manifest), keys.privateKey).toString("base64url") };
  return { keys, manifest, signed };
}
export async function updateFixture(result: CheckResult = "failed") {
  const root = await temp(), connector = join(root, "connector"), home = join(root, "agent");
  await mkdir(connector); await mkdir(home);
  await writeFile(join(home, "state"), "old-data");
  await writeFile(join(home, "dedup.json"), JSON.stringify(["already-sent"]));
  const dbPath = join(connector, "delivery.sqlite");
  const db = new Database(dbPath); db.exec("CREATE TABLE device(ack INTEGER); INSERT INTO device VALUES(3)"); db.close();
  const events: OpsEvent[] = [], snapshots = new LocalSnapshots(new LocalBackupStore(join(root, "backups")), new TestBackupCipher(randomBytes(32)), code => events.push(code));
  const f = signedManifest();
  const pair = f.manifest.pairs[0]!;
  const oldArtifact = join(root, "old"), artifact = join(root, "candidate");
  await writeFile(oldArtifact, "old-binary"); await writeFile(artifact, "new-binary");
  const old: TestedPair = { ...pair, id: "tested-old", dataFormat: 1, connectorVersion: "1.0.0", agentVersion: "1.0.0", artifactBytes: 10,
    artifactSha256: createHash("sha256").update("old-binary").digest("hex") };
  pair.artifactBytes = 10; pair.artifactSha256 = createHash("sha256").update("new-binary").digest("hex");
  const signed = { manifest: f.manifest, signature: sign(null, manifestBytes(f.manifest), f.keys.privateKey).toString("base64url") };
  const slots = new LocalSlots(join(root, "slots")); await slots.switchTo(await slots.install(old, oldArtifact));
  const plan: UpdatePlan = { scope: { bindingId: "b1", dataFormat: 1, purpose: "rollback", connectorState: connector, agentHomes: [{ id: "agent", path: home }] },
    affectedBindings: ["b1"], safetyFiles: [{ root: "connector", path: "delivery.sqlite" }, { root: "agent", path: "dedup.json" }] };
  let drained = false, paused = false, resumed = false;
  const checks: string[] = [];
  const runtime: UpdateRuntime = {
    async authorizeMaintenance(bindings) { return bindings.length === 1 && bindings[0] === "b1"; },
    async drain() { drained = true; paused = true; },
    async start(slot) {
      if (!paused) throw new Error("admission_not_paused");
      if (slot.pair.id !== old.id) {
        await writeFile(join(home, "state"), "new-data-PRIVATE_CANARY");
        await writeFile(join(home, "dedup.json"), JSON.stringify(["already-sent", "post-check-action"]));
        const db = new Database(dbPath); db.exec("UPDATE device SET ack=9"); db.close();
      }
    },
    async check(check) { checks.push(check); return check === "durable_delivery" ? result : "ok"; },
    async stop() { paused = true; },
    async resume() { paused = false; resumed = true; },
  };
  const options = { directory: join(root, "ops"), slots, snapshots, runtime, publicKey: f.keys.publicKey, plan,
    availableBytes: async () => 1024 ** 3, log: (code: OpsEvent) => events.push(code) };
  return { root, home, connector, slots, snapshots, plan, runtime, options, signed, artifact, events, checks,
    request: { ownerOptIn: true, manifest: signed, pairId: pair.id, artifact },
    drained: () => drained, resumed: () => resumed };
}
export async function exerciseRollback() {
  const f = await updateFixture();
  const result = await new SafeUpdateEngine(f.options).apply(f.request);
  const db = new Database(join(f.connector, "delivery.sqlite"), { readonly: true });
  const ack = (db.query("SELECT ack FROM device").get() as { ack: number }).ack; db.close();
  return { outcome: result.outcome, binary: await readFile(await f.slots.path(await f.slots.active()), "utf8"),
    data: await readFile(join(f.home, "state"), "utf8"), delivery: { ack, actions: JSON.parse(await readFile(join(f.home, "dedup.json"), "utf8")) } };
}
