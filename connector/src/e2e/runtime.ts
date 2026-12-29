// SPDX-License-Identifier: MIT
import { queueAppSnapshot } from "./state-snapshot";
import { encryptedOutboundMedia } from "./outbound-media";
import { desktopHelpRequests } from "../desktop/help-store";
import { DesktopLiveEndpoint } from "../desktop/live-endpoint";
import { connectStockDisplay } from "../desktop/stock";
import type { PhoneAppPort, PhoneRequestEvent } from "../mcp/transport";
import { monotonicClock } from "../shared/clock";
import { Database } from "bun:sqlite";
import { existsSync, readFileSync, writeFileSync, lstatSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import { createConnection } from "node:net";
import type { ConnectorConfig } from "../core/api";
import type { AppPort, AppTransport, OutboundDelivery } from "../core/app-transport";
import type { DeliveryStore } from "../core/store";
import { privateFile } from "../shared/security";
import { CoreError } from "../shared/errors";
import { C, hex, random, sha, unhex, parseCanonical } from "./crypto";
import { E2EStore } from "./store";
import { createIdentity, loadIdentity, PairingSessions, saveIdentity } from "./pairing";
import { LocalMailbox, type MailboxClient } from "./mailbox";
import { BootstrapMailbox } from "./bootstrap-mailbox";
import { startLocalMailbox } from "./local-server";
import { startPairingControl } from "./cli-provider";
import { E2EAppTransport } from "./transport";
import { queuePendingOutbound } from "./pending-outbound";
import { EncryptedMedia } from "./media";
import { MembershipManager } from "./membership";
import { RecoveryManager, recoveryExchange, recoveryHint, WorkBudget, type ReviewedPrompt } from "./contracts";
import { ActionLedger, type ActionIdentity } from "./ledger";
import { HttpLedgerWitness } from "./witness";
import type { DeviceList, Identity, QR } from "./wire";
import { AgentCredentials } from "./agent-credentials";
import { HistoryImports } from "./history-import";
import { SessionImports } from "./session-import";

interface Entry { self: Identity; pairing: PairingSessions; transport?: E2EAppTransport; outboundReady?: boolean; credentials?: AgentCredentials; desktop?: DesktopLiveEndpoint; unsubscribe?: () => void; epoch: number; reconnectAt: number; }

/** One private endpoint store and a separate ciphertext-only embedded mailbox. */
export class E2ERuntime implements AppTransport {
  readonly supportsMultipartPreview = true;
  readonly store: E2EStore;
  readonly mailboxDb: Database;
  mailbox: LocalMailbox;
  readonly bootstrap: BootstrapMailbox;
  readonly entries = new Map<string, Entry>();
  readonly server: ReturnType<typeof startLocalMailbox>;
  readonly url: string;
  private port?: AppPort;
  private readonly hermesConnections = new Map<string, boolean>();
  private readonly phones = new Map<string, PhoneAppPort>();
  private readonly phonePresence = new Map<string, Set<string>>();
  private control?: () => Promise<void>;
  private timer?: ReturnType<typeof setInterval>;
  private chain: Promise<void> = Promise.resolve();
  private stopped = false;
  private readinessReported = false;
  private readonly subscriptions: (() => void)[] = [];
  private readonly offered = new Set<string>();
  private constructor(readonly config: ConnectorConfig, readonly core: DeliveryStore) {
    const settings = config.e2e;
    if (!settings || settings.hosted) throw Error("e2e_tls_required");
    const tls = { key: readFileSync(settings.tlsKey, "utf8"), cert: readFileSync(settings.tlsCert, "utf8") };
    const keyPath = join(config.dataDir, "e2e-wrapping.key");
    if (!existsSync(keyPath)) {
      if (core.db.query("SELECT 1 FROM e2e_state LIMIT 1").get()) throw Error("wrapping_key_missing");
      writeFileSync(keyPath, random(32), { flag: "wx", mode: 0o600 });
    }
    const info = lstatSync(keyPath);
    if (!info.isFile() || info.isSymbolicLink() || info.mode & 0o077 || info.uid !== process.getuid?.()) throw Error("unsafe_wrapping_key");
    const key = readFileSync(keyPath);
    try { this.store = new E2EStore(core.db, key, 384 * 1024 * 1024); } finally { key.fill(0); }
    try { this.store.recoverLegacyBufferKey((code, count) => core.log(code, count)); }
    catch (error) { this.store.destroy(); throw error; }
    core.encryptReceipts(this.store);
    const mailboxPath = join(config.dataDir, "mailbox.sqlite"); privateFile(mailboxPath);
    this.mailboxDb = new Database(mailboxPath, { strict: true });
    this.mailbox = new LocalMailbox(this.mailboxDb, "https://127.0.0.1", Date.now, 384 * 1024 * 1024);
    this.bootstrap = new BootstrapMailbox(this.mailboxDb);
    const options = { mailbox: this.mailbox, bootstrap: this.bootstrap, port: settings.port, tls,
      // Public routing context is an explicit AuthProvider adapter, not a credential.
      route: (request: Request) => {
        const encoded = request.headers.get("unbound-route");
        if (!encoded || encoded.length > 1024 || !/^[A-Za-z0-9_-]+$/.test(encoded)) throw Error("route_required");
        const peer = parseCanonical(Buffer.from(encoded, "base64url"));
        const keys = Object.keys(peer).sort().join(",");
        if (!["binding,endpoint", "binding,endpoint,pair_id"].includes(keys) || typeof peer.binding !== "string" || !/^[0-9a-f]{32}$/.test(peer.endpoint) || peer.pair_id !== undefined && !/^[0-9a-f]{32}$/.test(peer.pair_id)) throw Error("invalid_route");
        return peer;
      } };
    try { this.server = startLocalMailbox(options); }
    catch (error) { this.mailboxDb.close(); this.store.destroy(); throw error; }
    this.mailbox = options.mailbox = new LocalMailbox(this.mailboxDb, `https://127.0.0.1:${this.server.port}`, Date.now, 384 * 1024 * 1024);
    this.url = `wss://127.0.0.1:${this.server.port}/e2e/v1`;
  }
  static async start(config: ConnectorConfig, core: DeliveryStore): Promise<E2ERuntime> {
    const runtime = new E2ERuntime(config, core);
    try {
      runtime.syncBindings();
      const path = join(config.dataDir, "pairing.sock");
      if (existsSync(path)) {
        const info = lstatSync(path);
        if (!info.isSocket() || info.uid !== process.getuid?.()) throw Error("unsafe_control_socket");
        const live = await new Promise<boolean>((resolve, reject) => {
          const socket = createConnection(path);
          socket.on("connect", () => { socket.destroy(); resolve(true); });
          socket.on("error", (error: NodeJS.ErrnoException) => { socket.destroy(); if (["ENOENT", "ECONNREFUSED"].includes(error.code ?? "")) resolve(false); else reject(Error("pair_control_unavailable")); });
          socket.setTimeout(2000, () => { socket.destroy(); reject(Error("pair_control_timeout_unknown")); });
        });
        if (live) throw Error("connector_already_running");
        unlinkSync(path);
      }
      runtime.control = await startPairingControl({ dataDir: config.dataDir, url: runtime.url,
        sessions: () => {
          runtime.syncBindings();
          const candidates = [...runtime.entries].filter(([id]) => !config.e2e?.binding || id === config.e2e.binding);
          if (candidates.length !== 1) throw Error("pair_binding_required");
          return candidates[0]![1].pairing;
        },
        offered: (qr, pairing) => runtime.offer(qr, pairing),
        emit: async (pair_id, envelope) => { runtime.bootstrap.publish({ type: "pair", pair_id, envelope }); },
        onError: code => core.log(code),
      });
      // Recover local pool state at connector start, even before a phone pairs.
      for (const [binding, entry] of runtime.entries) entry.credentials = new AgentCredentials(core, runtime.store, binding);
      runtime.timer = setInterval(() => runtime.schedule(() => runtime.pump()), 1000); runtime.timer.unref();
      return runtime;
    } catch (error) { await runtime.close(); throw error; }
  }
  private schedule(work: () => Promise<void>): void {
    this.chain = this.chain.then(async () => { if (!this.stopped) await work(); }).catch(error => { this.core.log("encrypted_work_blocked"); });
  }
  private syncBindings(): void {
    for (const binding of this.core.bindings()) if (!this.entries.has(binding.id)) {
      let self: Identity;
      if (this.store.get(binding.id, "identity")) self = loadIdentity(this.store, binding.id);
      else { self = createIdentity(); saveIdentity(this.store, binding.id, self); }
      this.entries.set(binding.id, { self, pairing: new PairingSessions(this.store, binding.id, self, Date.now, (code, count) => this.core.log(code, count)), epoch: 0, reconnectAt: 0 });
      // The sealed pair state and public route survive a process restart.
      for (const row of this.store.entries<{ qr: Omit<QR, "secret">; secret: string | null }>(binding.id, "pair")) {
        if (row.value.secret) this.offer({ ...row.value.qr, secret: row.value.secret }, this.entries.get(binding.id)!.pairing);
      }
    }
  }
  private offer(qr: QR, pairing: PairingSessions): void {
    if (this.offered.has(qr.pair_id)) return;
    if (!this.mailbox.list(qr.binding)) {
      this.mailboxDb.query("DELETE FROM mb_provisional WHERE binding=?").run(qr.binding);
      this.mailbox.provision({ binding: qr.binding, connector: pairing.identity.device, expires: qr.expires });
    }
    this.bootstrap.provision({ binding: qr.binding, pair_id: qr.pair_id, connector: pairing.identity.device, expires: qr.expires });
    this.offered.add(qr.pair_id);
    const receive = (frame: import("./bootstrap-mailbox").PairFrame) => {
      this.schedule(async () => {
        const response = pairing.receive(qr.pair_id, frame.envelope);
        if (response) this.bootstrap.publish({ type: "pair", pair_id: qr.pair_id, envelope: response });
        if (this.store.get(qr.binding, "list")) await this.activate(qr.binding);
      });
    };
    this.subscriptions.push(this.bootstrap.subscribe(qr.pair_id, pairing.identity.device.id, receive));
    for (const frame of this.bootstrap.pending(qr.pair_id, pairing.identity.device.id)) receive(frame);
  }
  hermesConnection(binding: string, connected: boolean): void {
    this.hermesConnections.set(binding, connected);
    this.entries.get(binding)?.transport?.hermesConnection(binding, connected);
    this.schedule(() => this.pump());
  }
  attach(port: AppPort): void { this.port = port; this.schedule(() => this.pump()); }
  private async activate(binding: string): Promise<void> {
    const entry = this.entries.get(binding)!, list = this.store.list(binding);
    if (!this.port || entry.epoch === list.body.epoch && entry.reconnectAt > monotonicClock.now()) return;
    if (entry.epoch !== list.body.epoch) for (const row of this.store.entries(binding, "sync_needed")) this.store.remove(binding, "sync_needed", row.id);
    const renewing = entry.epoch === list.body.epoch;
    if (renewing) this.core.log("desktop_mailbox_renewal_started");
    entry.outboundReady = false;
    try {
      entry.unsubscribe?.();
      // Stock owns viewer IDs on its control socket. Mailbox token renewal must
      // not discard that socket or its phone-bound Hand back handle.
      if (!renewing) { await entry.desktop?.close(); delete entry.desktop; }
      await entry.transport?.close();
      const oldList = this.mailbox.list(binding);
      if (!oldList || oldList.body.epoch !== list.body.epoch) {
        const registration = await this.mailbox.connect(binding, entry.self);
        try { await registration.send({ type: "register", list }); await registration.receive(); } finally { await registration.close(); }
      }
      for (const row of this.store.entries<import("./wire").Envelope>(binding, "pair_result")) {
        this.bootstrap.publish({ type: "pair", pair_id: row.id, envelope: row.value });
        this.store.remove(binding, "pair_result", row.id);
      }
      const fresh = loadIdentity(this.store, binding); entry.self.encryption.fill(0); entry.self.encryption = fresh.encryption; entry.self.device = fresh.device;
      const client = await this.mailbox.connect(binding, entry.self);
      const mailbox: MailboxClient = { send: async frame => { await client.send(frame); if (frame.type === "publish") await client.receive(); }, receive: () => client.receive(), close: () => client.close(), blob: (method, file, index, sealed) => client.blob!(method, file, index, sealed) };
      const witness = this.config.e2e?.witness;
      const ledger = witness ? new ActionLedger(this.store, binding, new HttpLedgerWitness(witness.url, entry.self), witness.publicKey) : undefined;
      const transport = entry.transport = new E2EAppTransport(this.store, binding, entry.self, mailbox, code => this.core.log(code), {
        maintenanceAllowed: () => this.store.entries(binding, "sync_needed").length === 0,
        ownerId: this.core.binding(binding).owner_id, pairing: entry.pairing, media: new EncryptedMedia(this.store, binding),
        pairOffers: { url: this.url, deliver: (qr, envelope) => { this.offer(qr, entry.pairing); this.mailbox.deliverPairOffer({ type: "pair", pair_id: qr.pair_id, envelope }); } },
        membership: new MembershipManager(this.store, binding, entry.self, entry.pairing), recovery: new RecoveryManager(this.store, list, entry.self), requireWitness: true,
        ...(ledger ? { ledger } : {}),
      });
      // An admitted activation can finish after close starts joining the pump.
      if (this.stopped) transport.cancelMaintenance();
      await transport.initializeTrustedAddCode();
      transport.hermesConnection(binding, this.hermesConnections.get(binding) === true);
      transport.attach(this.port);
      const liveClient = await this.mailbox.connect(binding, entry.self);
      if (entry.desktop) await entry.desktop.renewMailbox(liveClient);
      else {
        entry.desktop = new DesktopLiveEndpoint({ binding, self: entry.self, store: this.store, mailbox: liveClient,
          help: phone => desktopHelpRequests(this.core, binding, phone),
          current: () => { if (this.stopped || this.store.list(binding).body.epoch !== list.body.epoch || entry.epoch !== list.body.epoch) throw Error("desktop_retired"); },
          stock: () => connectStockDisplay(process.env.UNBOUND_DESKTOP_ORIGIN ?? "", this.core.binding(binding).profile, process.env.UNBOUND_DESKTOP_TOKEN ?? ""),
          log: (code, count) => this.core.log(code, count),
        });
        entry.epoch = list.body.epoch;
        await entry.desktop.start();
      }
      entry.credentials ??= new AgentCredentials(this.core, this.store, binding);
      transport.services.credentials = entry.credentials;
      transport.services.history = new HistoryImports(this.core, this.store, binding);
      transport.services.imports = new SessionImports(this.core, this.store, binding, transport, ledger);
      entry.reconnectAt = monotonicClock.now() + 9 * 60000;
      this.store.transaction(() => {
        if (this.store.through(binding, list.body.epoch, entry.self.device.id) === 0) this.store.enqueue(binding, entry.self, { kind: "app_v3", operation: "membership_result", request_id: hex(random(16)), scope: null, body: { list }, preview: null });
        // Retired legacy rows have no endpoint authority. Their pages must not hold ACKs open.
        const active = new Set(this.store.entries<any>(binding, "scope").filter(r => list.body.devices.some(d => d.id === r.id)).map(r => r.value.scope.deviceId));
        for (const row of this.core.db.query<{ id: string }, [string]>("SELECT id FROM devices WHERE binding_id=?").all(binding)) if (!active.has(row.id)) this.port!.retireDevice?.(binding, row.id);
        transport.reconcileScopes();
        queueAppSnapshot(this.store, binding, entry.self, transport, this.port!);
      });
      entry.unsubscribe = this.mailbox.subscribe(binding, entry.self.device.id, envelope => {
        transport.foregroundActivity();
        this.schedule(async () => {
          const pending = this.store.get<number>(binding, "sync_needed", envelope.header.sender);
          if (pending) { this.store.put(binding, "sync_needed", envelope.header.sender, Math.max(pending, envelope.header.seq)); return; }
          try { await transport.receiveLive(envelope); }
          catch (error) {
            if (error instanceof Error && error.message === "work_budget_exhausted") this.store.put(binding, "sync_needed", envelope.header.sender, envelope.header.seq);
            if (error instanceof Error && ["sequence_gap", "stale_epoch", "recipient_mismatch"].includes(error.message)) await this.startRecovery(binding);
            throw error;
          }
          await this.activate(binding); await entry.transport?.flush();
        });
      });
      const outboundFlushed = queuePendingOutbound(this.core, binding, transport);
      entry.outboundReady = true;
      // Publish the bootstrap snapshot without erasing ahead of inbox replay.
      await transport.flushBootstrapSnapshot();
      outboundFlushed();
      // Recover committed inbox work and missed live delivery on process reopen.
      await transport.drain();
      for (const device of list.body.devices) {
        const latest = (this.mailboxDb.query<{ seq: number }, [string, number, string]>("SELECT MAX(seq) AS seq FROM mb_envelopes WHERE binding=? AND epoch=? AND sender=?").get(binding, list.body.epoch, device.id)?.seq ?? 0);
        if (latest <= this.store.through(binding, list.body.epoch, device.id)) continue;
        this.store.put(binding, "sync_needed", device.id, latest);
        try { await transport.poll(device.id); }
        catch (error) { if (error instanceof Error && error.message === "work_budget_exhausted") break; throw error; }
      }
      await transport.flush();
      if (renewing) this.core.log("desktop_mailbox_renewal_ok");
    } catch (error) {
      if (renewing) {
        this.core.log(error instanceof Error && error.message.includes("timeout") ? "desktop_mailbox_renewal_unknown" : "desktop_mailbox_renewal_failed");
        this.core.log("desktop_error_type_native");
      }
      throw error;
    }
  }
  private async pump(): Promise<void> {
    this.syncBindings();
    for (const [binding, entry] of this.entries) {
      entry.pairing.expire();
      if (!this.core.bindings().some(b => b.id === binding)) { entry.unsubscribe?.(); await entry.desktop?.close(); await entry.transport?.close(); await entry.credentials?.close(); this.bootstrap.eraseBinding(binding); this.mailbox.eraseBinding(binding); entry.self.signing.fill(0); entry.self.encryption.fill(0); this.entries.delete(binding); this.hermesConnections.delete(binding); continue; }
      if (!this.store.get(binding, "list")) continue;
      await this.activate(binding);
      for (const pending of this.store.entries<number>(binding, "sync_needed")) {
        if (!this.store.list(binding).body.devices.some(d => d.id === pending.id) || this.store.through(binding, entry.epoch, pending.id) >= pending.value) { this.store.remove(binding, "sync_needed", pending.id); continue; }
        try { await entry.transport!.poll(pending.id); }
        catch (error) {
          if (error instanceof Error && error.message === "sequence_gap") { this.store.remove(binding, "sync_needed", pending.id); await this.startRecovery(binding); }
          else if (!(error instanceof Error && error.message === "work_budget_exhausted")) throw error;
        }
      }
      const phonePort = this.phones.get(binding);
      if (phonePort) {
        const before = this.phonePresence.get(binding) ?? new Set<string>();
        const online = new Set(this.mailbox.activeEndpoints(binding));
        for (const phone of new Set([...before, ...online])) if (before.has(phone) !== online.has(phone)) phonePort.setOnline(binding, phone, online.has(phone));
        this.phonePresence.set(binding, online);
      }
      // Desktop requests can wake a phone whose volatile socket is asleep.
      // Publishing the encrypted hint is delivery, never viewing permission.
      if (this.phones.has(binding)) {
        const list = this.store.list(binding);
        const rows = this.core.db.query<{ event: string; request_id: string }, [string, string, number]>("SELECT event,request_id FROM phone_requests WHERE binding_id=? AND tool='desktop_request_help' AND sent=0 AND EXISTS (SELECT 1 FROM phone_mcp_tools WHERE phone_mcp_tools.binding_id=phone_requests.binding_id AND name='desktop_request_help' AND enabled=1) AND json_extract(receipt,'$.state') NOT IN ('succeeded','denied','cancelled','expired','outcome_unknown') AND phone_id IN (SELECT json_extract(value,'$.id') FROM json_each(?)) AND json_extract(event,'$.expires_at_ms')>? ORDER BY sequence LIMIT 32").all(binding, JSON.stringify(list.body.devices), Date.now());
        for (const row of rows) {
          const event = JSON.parse(row.event) as PhoneRequestEvent;
          if (event.expires_at_ms <= Date.now() || !list.body.devices.some(d => d.id === event.phone_id)) continue;
          this.store.transaction(() => {
            this.publishPhone(event);
            this.core.db.query("UPDATE phone_requests SET sent=1 WHERE binding_id=? AND request_id=?").run(binding, row.request_id);
          });
        }
      }
      await this.recovery(binding);
      try { await entry.transport?.flush(); }
      catch (error) { entry.reconnectAt = 0; throw error; }
    }
    // The listener can open before activation/replay finishes. Report readiness
    // only after the first attached pump has recovered and flushed every entry.
    if (this.port && !this.stopped && !this.readinessReported) {
      this.core.log("encrypted_runtime_ready", this.entries.size);
      this.readinessReported = true;
    }
  }
  private async startRecovery(binding: string): Promise<void> {
    const entry = this.entries.get(binding)!, manager = entry.transport?.services.recovery;
    if (!manager || manager.state.plan && !manager.state.cancelled) return;
    const list = manager.list, previous = manager.predecessor;
    const common = { v: 1, binding, epoch: list.body.epoch, list_hash: previous, sender: entry.self.device.id };
    const hint = recoveryHint({ ...common, id: hex(random(16)), code: "stream_reset_required" }, entry.self.signing);
    const frame = recoveryExchange({ ...common, id: hex(random(16)), plan_id: hex(random(16)), kind: "plan", payload: { clientActionId: hex(random(16)), next_epoch: list.body.epoch + 1, previous, remove: [], added: null } }, entry.self.signing);
    manager.accept(frame);
    const proposal = manager.stageKey();
    const client = await this.mailbox.connect(binding, entry.self);
    try { await client.send({ type: "recovery", hint }); await client.send({ type: "recovery_exchange", exchange: frame }); await client.send({ type: "recovery_exchange", exchange: proposal }); }
    finally { await client.close(); }
  }
  private async recovery(binding: string): Promise<void> {
    const entry = this.entries.get(binding)!, manager = entry.transport?.services.recovery;
    if (!manager?.state.plan || manager.state.committed || manager.state.cancelled) return;
    const budget = new WorkBudget(this.store, binding);
    if (!budget.take(hex(random(16)), 1, 0, 0)) return;
    const client = await this.mailbox.connect(binding, entry.self);
    try {
      await client.send({ type: "recovery_fetch", epoch: manager.list.body.epoch, plan_id: manager.state.plan.plan_id });
      const batch = await client.receive();
      if (batch.type !== "recovery_batch" || !Array.isArray(batch.exchanges) || batch.exchanges.length > 35) throw Error("invalid_shape");
      for (const exchange of batch.exchanges) {
        if (!budget.take(hex(random(16)), 0, ["proposal", "commit"].includes(exchange.body.kind) ? 2 : 1, 0)) break;
        manager.accept(exchange);
      }
    } finally { await client.close(); }
    if (manager.state.committed) await this.activate(binding);
  }
  attachPhone(binding: string, port: PhoneAppPort): void { this.phones.set(binding, port); this.phonePresence.delete(binding); }
  detachPhone(binding: string): void { this.phones.delete(binding); this.phonePresence.delete(binding); }
  publishPhone(event: PhoneRequestEvent): void {
    if (event.tool !== "desktop_request_help") { this.core.log("desktop_phone_tool_blocked"); throw Error("unsupported_operation"); }
    const entry = this.entries.get(event.binding_id);
    if (!entry) throw Error("desktop_help_unavailable");
    this.store.enqueue(event.binding_id, entry.self, { kind: "app_v3", operation: "live", request_id: hex(random(16)), scope: null, body: { type: "live", event: { version: 2, type: "transient_status_reset" } }, preview: null }, "attention");
    this.core.log("desktop_attention_published");
  }
  publish(delivery: OutboundDelivery): void {
    const entry = this.entries.get(delivery.event.gatewayId);
    if (entry?.outboundReady) entry.transport?.publish(delivery);
  }
  outboundMedia(binding: string, mediaId: string) {
    return encryptedOutboundMedia(this.store, this.core, binding, mediaId);
  }
  transient(binding: string, event: unknown): void { this.entries.get(binding)?.transport?.transient(binding, event); }
  reviewPrompt(review: ReviewedPrompt): string {
    const transport = this.entries.get(review.binding)?.transport;
    if (!transport) throw new CoreError("not_paired", 503);
    return transport.reviewPrompt(review);
  }
  async dispatchSecure(binding: string, bufferId: string, send: () => void): Promise<boolean> {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", bufferId), ledger = this.entries.get(binding)?.transport?.services.ledger;
    if (!identity || !ledger) throw Error("witness_required");
    if (!await ledger.beginDispatch(identity)) {
      this.core.acknowledgeInbound(binding, bufferId);
      // Frozen App v3 admits reset hints, not action_outcome. The ledger is
      // authoritative; this hint only clears stale working indicators.
      this.core.log("secure_dispatch_outcome_unknown");
      this.entries.get(binding)?.transport?.transient(binding, { version: 2, type: "transient_status_reset" });
      return false;
    }
    send(); return true;
  }
  async acknowledgeSecure(binding: string, bufferId: string): Promise<void> {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", bufferId), ledger = this.entries.get(binding)?.transport?.services.ledger;
    if (!identity || !ledger) throw Error("witness_required");
    this.store.transaction(() => { ledger.transition(identity, "acknowledged"); this.core.acknowledgeInbound(binding, bufferId); });
    await ledger.mirror();
  }
  pairingStatus(binding: string) {
    const list = this.store.get<DeviceList>(binding, "list");
    const pending = this.store.entries<any>(binding, "pair").map(row => row.value).filter(p => p.qr.expires > Date.now() && ["offered", "challenged", "comparing", "authorizing"].includes(p.state)).sort((a, b) => b.qr.issued - a.qr.issued)[0];
    return { state: pending?.state ?? (list ? "paired" : "unpaired"), devices: list?.body.devices.map(d => `SHA256:${hex(sha(unhex(d.sign_key)))}`) ?? [], mailboxUrl: this.url, witness: this.config.e2e?.witness ? "configured" : "required" };
  }
  async close(): Promise<void> {
    this.stopped = true; clearInterval(this.timer);
    for (const entry of this.entries.values()) entry.transport?.cancelMaintenance();
    await this.chain;
    await this.control?.(); for (const unsubscribe of this.subscriptions) unsubscribe();
    for (const entry of this.entries.values()) { entry.unsubscribe?.(); await entry.desktop?.close(); await entry.transport?.close(); await entry.credentials?.close(); entry.self.signing.fill(0); entry.self.encryption.fill(0); }
    await this.server.stop(true); this.mailboxDb.close(); this.store.destroy();
  }
}
