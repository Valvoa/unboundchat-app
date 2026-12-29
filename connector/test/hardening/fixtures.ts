// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { HermesActions } from "../../src/core/hermes-actions";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { LocalMailbox, type MailboxClient } from "../../src/e2e/mailbox";
import { ActionLedger, type Checkpoint, type LedgerWitness } from "../../src/e2e/ledger";
import { C, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { buildEnvelope, domain, newHeader, openEnvelope, signList } from "../../src/e2e/wire";
import type { MonotonicClock } from "../../src/shared/clock";

// Share the existing cross-stack privacy needles. Endpoint plaintext is allowed;
// hosted state and the frames handed to the mailbox must contain neither.
export const CANARIES = ["cross-stack-private-message-canary", "cross-stack-private-file-canary"] as const;

// Schema DDL autocommits dominated multi-endpoint fixtures under gate load.
// Capture only empty schemas, before any identity/binding is installed. Each
// endpoint still opens its own real FULL-synchronous databases through the
// production constructors; restarts and crash boundaries keep their commits.
let deliverySchema: Uint8Array | undefined, mailboxSchema: Uint8Array | undefined;

export async function fixture(options: { peers?: number; clock?: MonotonicClock } = {}) {
  const parent = join(import.meta.dir, ".scratch");
  mkdirSync(parent, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(parent, "endpoint-")), key = random(32);
  const self = createIdentity(), phone = createIdentity(true), owner = random(32), witnessSeed = random(32);
  const phones = [phone, ...Array.from({ length: (options.peers ?? 1) - 1 }, () => createIdentity())];
  if (deliverySchema) writeFileSync(join(dir, "delivery.sqlite"), deliverySchema, { mode: 0o600, flag: "wx" });
  let core = new DeliveryStore(dir), store = new E2EStore(core.db, key);
  deliverySchema ??= core.db.serialize();
  const created = core.createBinding("hardening"), binding = created.binding.id, channel = core.binding(binding).root_id;
  const credentials = core.redeem(created.enrollmentToken, binding);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: phones.map(p => p.device).sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self); core.encryptReceipts(store);
  const mailboxPath = join(dir, "mailbox.sqlite");
  if (mailboxSchema) writeFileSync(mailboxPath, mailboxSchema, { mode: 0o600, flag: "wx" });
  const mailboxDb = new Database(mailboxPath), mailbox = new LocalMailbox(mailboxDb);
  mailboxSchema ??= mailboxDb.serialize();
  mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  const registration = await mailbox.connect(binding, self);
  await registration.send({ type: "register", list }); await registration.receive(); await registration.close();
  const frames: Record<string, unknown>[] = [], codes: string[] = [];
  let checkpoint: Checkpoint;
  const witness: LedgerWitness = {
    async mirror(record, _previous, hash) {
      const current = store.list(binding);
      const body = { v: 1 as const, binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(current))), epoch: current.body.epoch };
      checkpoint = { body, signature: hex(sign(witnessSeed, cat(domain("ledger-checkpoint"), C(body)))) };
      return checkpoint;
    },
    async latest() { return checkpoint; },
  };
  let client: MailboxClient, transport: E2EAppTransport, app: Application, ledger: ActionLedger;
  async function attach() {
    const connected = await mailbox.connect(binding, self);
    client = {
      async send(frame) { frames.push(structuredClone(frame)); await connected.send(frame); if (frame.type === "publish") await connected.receive(); },
      receive: () => connected.receive(), close: () => connected.close(),
    };
    ledger = new ActionLedger(store, binding, witness, hex(publicKey("Ed25519", witnessSeed)));
    transport = new E2EAppTransport(store, binding, self, client, code => codes.push(code), { ledger, requireWitness: true, ownerId: core.binding(binding).owner_id, ...(options.clock ? { clock: options.clock } : {}) });
    app = new Application(core, transport, new MediaService(core), () => {});
    transport.attach(app);
  }
  await attach();
  const scope = transport!.enrollScope(phone.device.id);
  const queryScope = { protocolVersion: 3 as const, ...scope, accept: app!.profile(binding, scope.deviceId, scope.deviceGeneration).capabilities.join(",") };
  let sequence = 0, endpointOpen = true;
  const envelope = (operation: string, body: unknown, seq = ++sequence) => {
    const payload = { kind: "app_v3", operation, request_id: hex(random(16)), scope, body, preview: null };
    return buildEnvelope(newHeader(store.list(binding), phone.device.id, seq, payload), payload, store.list(binding), phone.signing);
  };
  const result = (requestId: string, after = 0) => {
    for (const e of store.outgoing(binding, self.device.id, after)) {
      const payload = openEnvelope(e, phone.device.id, phone.encryption, store.list(binding));
      if (payload.request_id === requestId) return payload;
    }
  };
  const privacy = () => {
    mailboxDb.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    const records = core.logs(1000).map(line => JSON.parse(line));
    for (const record of records) {
      expect(Object.keys(record).sort()).toEqual(["at", "code", "count"]);
      expect(record.code).toMatch(/^[a-z_]{1,64}$/);
      expect(Number.isSafeInteger(record.at)).toBe(true); expect(Number.isSafeInteger(record.count)).toBe(true);
    }
    for (const frame of frames) {
      if (frame.type === "erase") {
        expect(Object.keys(frame).sort()).toEqual(["epoch", "sender", "through", "type"]);
        expect(Number.isSafeInteger(frame.epoch) && Number(frame.epoch) > 0).toBe(true);
        expect(frame.sender).toMatch(/^[0-9a-f]{32}$/);
        expect(Number.isSafeInteger(frame.through) && Number(frame.through) > 0).toBe(true);
        expect(Number(frame.through)).toBeLessThanOrEqual(store.through(binding, Number(frame.epoch), String(frame.sender)));
      } else {
        expect(frame.type).toBe("publish");
        expect(Object.keys(frame).sort()).toEqual(["envelope", "type"]);
      }
    }
    const hosted = readFileSync(mailboxPath), wire = JSON.stringify(frames), logs = JSON.stringify([...codes, ...records]);
    for (const needle of [...CANARIES, credentials.secret, hex(self.signing), hex(phone.signing), hex(self.encryption), hex(phone.encryption), hex(key)]) {
      expect(hosted.includes(Buffer.from(needle))).toBe(false);
      expect(wire).not.toContain(needle); expect(logs).not.toContain(needle);
    }
    for (const code of codes) expect(code).toMatch(/^[a-z][a-z0-9_]{0,63}$/);
  };
  return {
    dir, key, self, phone, phones, owner, binding, channel, credentials, list, scope, queryScope, mailbox, mailboxDb, frames, codes, envelope, result, privacy,
    get core() { return core; }, get store() { return store; }, get app() { return app!; }, get transport() { return transport!; }, get ledger() { return ledger!; },
    hermes() { return new HermesActions(core, new MediaService(core), transport!); },
    rotate() {
      const current = store.list(binding), connectorEncryption = random(32), phoneEncryption = random(32);
      const connector = { ...self.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", connectorEncryption)) };
      const device = { ...phone.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", phoneEncryption)) };
      const next = signList({ ...current.body, epoch: current.body.epoch + 1, previous: hex(sha(C(current))), connector, devices: [device] }, "owner", owner);
      store.install(next, next.body.owner_key);
      self.encryption.fill(0); phone.encryption.fill(0);
      self.encryption = connectorEncryption; self.device = connector; phone.encryption = phoneEncryption; phone.device = device;
      saveIdentity(store, binding, self); sequence = 0;
      return next;
    },
    async send(operation: string, body: unknown) {
      // Inspect only this request's responses, rather than decrypting the
      // entire retained transcript again on every protocol negotiation.
      const after = store.through(binding, store.list(binding).body.epoch, self.device.id);
      const e = envelope(operation, body), payload = openEnvelope(e, self.device.id, self.encryption, store.list(binding));
      await transport!.receive(e); return result(payload.request_id, after);
    },
    async closeEndpoint() { if (endpointOpen) { await transport!.close(); store.destroy(); core.close(); endpointOpen = false; } },
    async reopen() {
      if (endpointOpen) { await transport!.close(); store.destroy(); core.close(); }
      core = new DeliveryStore(dir); store = new E2EStore(core.db, key); core.encryptReceipts(store); endpointOpen = true; await attach();
    },
    async close() {
      if (endpointOpen) { await transport!.close(); store.destroy(); core.close(); }
      mailboxDb.close(); key.fill(0); rmSync(dir, { recursive: true, force: true });
    },
  };
}

export type Fixture = Awaited<ReturnType<typeof fixture>>;
