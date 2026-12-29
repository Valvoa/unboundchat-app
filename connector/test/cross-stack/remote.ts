// SPDX-License-Identifier: MIT
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import type { AppPort, AppTransport, OutboundDelivery } from "../../src/core/app-transport";
import type { DeliveryStore } from "../../src/core/store";
import { C, hex, random } from "../../src/e2e/crypto";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, saveIdentity, loadIdentity, PairingSessions } from "../../src/e2e/pairing";
import { WssMailboxClient, type MailboxClient } from "../../src/e2e/mailbox";
import { E2EAppTransport } from "../../src/e2e/transport";
import { EncryptedMedia } from "../../src/e2e/media";
import { ActionLedger, type ActionIdentity } from "../../src/e2e/ledger";
import { HttpLedgerWitness } from "../../src/e2e/witness";
import { MembershipManager } from "../../src/e2e/membership";
import type { ReviewedPrompt } from "../../src/e2e/contracts";

/** Harness-only composition at CoreOptions.transport, using production stores,
 * pairing, crypto, admission, media, ledger and Hermes dispatch. No dev mode. */
export class RemoteEndpoint implements AppTransport {
  readonly store: E2EStore;
  readonly self;
  readonly pairing;
  private port?: AppPort;
  private transport: E2EAppTransport | undefined;
  private timer?: ReturnType<typeof setInterval>;
  private chain = Promise.resolve();
  private stopped = false;
  private pairs = new Set<string>();
  private seen = new Set<string>();
  private client: WssMailboxClient | undefined;
  private barrier = false;
  private held = false;
  private registered: boolean;
  private registeredEpoch = 0;
  readonly privateOffers = new Map<string, any>();
  lastCode = "none";
  phase = "start";
  constructor(readonly core: DeliveryStore, readonly binding: string, readonly root: string, readonly url: string, readonly cert: string, readonly witness: { url: string; publicKey: string }) {
    const keyPath = join(root, "wrapping.key");
    if (!existsSync(keyPath)) writeFileSync(keyPath, random(32), { mode: 0o600, flag: "wx" });
    this.store = new E2EStore(core.db, readFileSync(keyPath));
    core.encryptReceipts(this.store);
    if (!this.store.get(binding, "identity")) saveIdentity(this.store, binding, createIdentity());
    this.self = loadIdentity(this.store, binding);
    this.pairing = new PairingSessions(this.store, binding, this.self);
    this.registered = !!this.store.get(binding, "harness_registered");
    this.registeredEpoch = this.store.get<number>(binding, "harness_registered_epoch") ?? 0;
  }
  secureLedger(binding: string) { return binding === this.binding ? this.transport?.services.ledger : undefined; }
  async relay(path: string, body?: unknown): Promise<any> {
    const response = await fetch(this.url.replace("wss:", "https:").replace(/\/e2e\/v1$/, path), { method: body ? "POST" : "GET", ...(body ? { body: C(body) } : {}), tls: { ca: this.cert }, signal: AbortSignal.timeout(5000) });
    if (!response.ok) throw Error("harness_relay_refused");
    return response.json();
  }
  async offer() {
    const qr = this.pairing.offer(this.url, true);
    if (!this.registered) await this.relay("/__harness/provision", { binding: this.binding, connector: this.self.device, expires: qr.expires });
    this.pairs.add(qr.pair_id);
    return qr;
  }
  async confirm(id: string, sas: string) {
    const end = Date.now() + 10000;
    while (["offered", "challenged"].includes(this.pairing.status(id).state)) {
      if (Date.now() >= end) throw Error("pair_confirmation_timeout_unknown");
      await Bun.sleep(25);
    }
    if (sas !== this.pairing.sas(id)) throw Error("sas_mismatch");
    const envelope = this.pairing.confirmConsole(id, true);
    if (envelope) await this.relay("/__harness/pair", { type: "pair", pair_id: id, envelope });
  }
  attach(port: AppPort): void {
    this.port = port;
    this.timer = setInterval(() => {
      this.chain = this.chain.then(() => this.tick()).catch(error => {
        this.lastCode = error instanceof Error && /^[a-z_]{1,64}$/.test(error.message) ? error.message : "harness_endpoint_pending";
        this.core.log("harness_endpoint_pending");
        if (this.client) { void this.client.close(); this.client = undefined; }
        this.transport = undefined;
      });
    }, 100);
  }
  private async tick() {
    if (this.stopped || !this.port) return;
    this.phase = "pair_spool";
    for (const id of this.pairs) {
      const { frames } = await this.relay(`/__harness/pair?pair=${id}&endpoint=${this.self.device.id}`);
      for (const frame of frames) {
        if (this.seen.has(frame.envelope.header.id)) continue;
        const envelope = this.pairing.receive(id, frame.envelope);
        if (envelope) await this.relay("/__harness/pair", { type: "pair", pair_id: id, envelope });
        this.seen.add(frame.envelope.header.id);
      }
    }
    const list = this.store.get<any>(this.binding, "list");
    if (!list) return;
    this.phase = "pair_results";
    for (const row of this.store.entries<any>(this.binding, "pair_result")) {
      await this.relay("/__harness/pair", { type: "pair", pair_id: row.id, envelope: row.value });
      this.store.remove(this.binding, "pair_result", row.id);
    }
    if (!this.registered || this.registeredEpoch !== list.body.epoch) {
      await this.transport?.close(); this.transport = undefined; this.client = undefined;
      const fresh = loadIdentity(this.store, this.binding);
      this.self.encryption.fill(0); this.self.encryption = fresh.encryption; this.self.device = fresh.device;
      this.phase = "register_connect";
      const registration = await WssMailboxClient.connect(this.url, this.binding, this.self, undefined, this.cert);
      try {
        this.phase = "register_send";
        await registration.send({ type: "register", list });
        try { await registration.receive(); throw Error("registration_did_not_fence"); }
        catch (error) { if (!(error instanceof Error) || error.message !== "mailbox_closed") throw error; }
      } finally { await registration.close(); }
      this.store.put(this.binding, "harness_registered", "current", true);
      this.registered = true;
      this.registeredEpoch = list.body.epoch;
      this.store.put(this.binding, "harness_registered_epoch", "current", list.body.epoch);
    }
    if (!this.transport) {
      this.phase = "mailbox_connect";
      const client = this.client = await WssMailboxClient.connect(this.url, this.binding, this.self, undefined, this.cert);
      client.pinEpoch(list.body.epoch);
      const replies: any[] = [];
      const mailbox: MailboxClient = {
        send: async frame => {
          await client.send(frame);
          const reply = await client.receive();
          if (reply.type === "error") throw Error(reply.code);
          if (frame.type === "fetch") replies.push(reply);
        },
        receive: async () => { if (!replies.length) throw Error("missing_mailbox_reply"); return replies.shift(); },
        close: () => client.close(), blob: (method, file, index, bytes) => client.blob(method, file, index, bytes),
      };
      const ledger = new ActionLedger(this.store, this.binding, new HttpLedgerWitness(this.witness.url, this.self), this.witness.publicKey);
      this.transport = new E2EAppTransport(this.store, this.binding, this.self, mailbox, code => this.core.log(code), { ledger, requireWitness: true,
        pairing: this.pairing, membership: new MembershipManager(this.store, this.binding, this.self, this.pairing),
        pairOffers: { url: this.url, deliver: (qr, envelope) => {
          this.pairs.add(qr.pair_id);
          this.privateOffers.set(envelope.header.recipients[0]!.id, { type: "pair", pair_id: qr.pair_id, envelope });
        } }, media: new EncryptedMedia(this.store, this.binding), ownerId: this.core.binding(this.binding).owner_id });
      this.transport.attach(this.port);
      if (this.store.get<number>(this.binding, "harness_scoped_epoch") !== list.body.epoch) {
        if (this.store.through(this.binding, list.body.epoch, this.self.device.id) === 0)
          this.store.enqueue(this.binding, this.self, { kind: "app_v3", operation: "membership_result", request_id: hex(random(16)), scope: null, body: { list }, preview: null });
        this.phase = "reconcile_scopes";
        this.transport.reconcileScopes();
        for (const device of list.body.devices) {
          const mapping = this.store.get<any>(this.binding, "scope", device.id)!;
          const scope = { protocolVersion: 3 as const, ...mapping.scope, accept: mapping.accept };
          this.store.enqueue(this.binding, this.self, { kind: "app_v3", operation: "device_scope", request_id: hex(random(16)), scope: null, body: { endpoint: device.id, scope: mapping.scope }, preview: null });
          this.store.enqueue(this.binding, this.self, { kind: "app_v3", operation: "conversations_result", request_id: hex(random(16)), scope: null, body: this.port.conversations(this.binding, scope, 0, 100), preview: null });
        }
        this.store.put(this.binding, "harness_scoped_epoch", "current", list.body.epoch);
      }
    }
    this.phase = "drain";
    await this.transport.drain();
    this.phase = "fetch";
    if (!this.held) for (const device of list.body.devices) {
      if (this.barrier) {
        // Stop after mailbox storage but before endpoint receive commit.
        await this.client!.send({ type: "fetch", epoch: 1, sender: device.id, after: this.store.through(this.binding, 1, device.id), limit: 1 });
        const batch = await this.client!.receive();
        if (batch.envelopes?.length) { this.held = true; writeFileSync(join(this.root, "barrier"), "held\n", { mode: 0o600 }); return; }
      } else {
        await this.client!.send({ type: "fetch", epoch: list.body.epoch, sender: device.id, after: this.store.through(this.binding, list.body.epoch, device.id), limit: 100 });
        const batch = await this.client!.receive();
        if (batch.type !== "batch") throw Error("invalid_batch");
        for (const envelope of batch.envelopes) await this.transport.receiveLive(envelope);
      }
    }
    this.phase = "flush";
    await this.transport.flush();
  }
  armBarrier() { this.barrier = true; }
  diskFull() {
    const db = this.core.db, before = this.store.through(this.binding, 1, this.self.device.id);
    const pages = (db.query("PRAGMA page_count").get() as any).page_count;
    db.exec(`PRAGMA max_page_count=${pages}`);
    let code = "not_full";
    try { this.store.enqueue(this.binding, this.self, { kind: "app_v3", padding: "x".repeat(180000) }); }
    catch (error) { if (!(error instanceof Error) || !/full/i.test(error.message)) throw error; code = "SQLITE_FULL"; }
    finally { db.exec("PRAGMA max_page_count=1073741823"); }
    return { code, unchanged: before === this.store.through(this.binding, 1, this.self.device.id) };
  }
  publish(delivery: OutboundDelivery) { this.transport?.publish(delivery); }
  transient(binding: string, event: unknown) { this.transport?.transient(binding, event); }
  reviewPrompt(review: ReviewedPrompt) { if (!this.transport) throw Error("not_paired"); return this.transport.reviewPrompt(review); }
  outboundMedia(binding: string, id: string) {
    const row = this.core.db.query<any, [string, string]>("SELECT descriptor,path FROM media WHERE binding_id=? AND id=?").get(binding, id);
    if (!row || !this.transport?.services.media) throw Error("media_not_found");
    const prepared = this.transport.services.media.prepare(readFileSync(row.path), JSON.parse(row.descriptor).filename, JSON.parse(row.descriptor).mime);
    const secure = { ...JSON.parse(row.descriptor), mediaId: prepared.manifest.file_id };
    this.core.db.query("INSERT INTO media SELECT ?,binding_id,?,path,size,NULL,NULL FROM media WHERE id=?").run(secure.mediaId, JSON.stringify(secure), id);
    return secure;
  }
  async dispatchSecure(binding: string, id: string, send: () => void) {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", id), ledger = this.transport?.services.ledger;
    if (!identity || !ledger) throw Error("witness_required");
    if (!await ledger.beginDispatch(identity)) { this.core.acknowledgeInbound(binding, id); return false; }
    send(); return true;
  }
  async acknowledgeSecure(binding: string, id: string) {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", id), ledger = this.transport?.services.ledger;
    if (!identity || !ledger) throw Error("witness_required");
    this.store.transaction(() => { ledger.transition(identity, "acknowledged"); this.core.acknowledgeInbound(binding, id); });
    await ledger.mirror();
  }
  async close() {
    this.stopped = true; clearInterval(this.timer); await this.chain;
    await this.transport?.close(); this.store.destroy();
    this.self.signing.fill(0); this.self.encryption.fill(0);
  }
}
