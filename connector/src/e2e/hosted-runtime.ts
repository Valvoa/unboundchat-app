// SPDX-License-Identifier: MIT
import { ExtensionQuotaRefusal } from './extension-rpc-fence';
import { logProtocolClockSkew } from "./protocol-time";
import { createConnection } from "node:net";
import { startPairingControl } from "./cli-provider";
import { MembershipManager } from "./membership";
import type { PairFrame } from "./bootstrap-mailbox";
import { resolveHermesBinary } from "../core/hermes-binary";
import { AgentCredentials } from "./agent-credentials";
import { HermesHistorySource } from "../core/hermes-history-source";
import { hermesStatePath } from "../core/hermes-state-path";
import { HistoryImports } from "./history-import";
import { HostedMailboxPump } from "./hosted-mailbox-pump";
import { queueAppSnapshot } from "./state-snapshot";
import { hostedGenesis } from "./hosted-registration";
import { encryptedOutboundMedia } from "./outbound-media";
import { SessionImports } from "./session-import";
import { existsSync, lstatSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ConnectorConfig } from "../core/api";
import type { AppPort, AppTransport, OutboundDelivery } from "../core/app-transport";
import type { DeliveryStore } from "../core/store";
import { C, cat, hex, random, sha, sign } from "./crypto";
import { domain, type DeviceList, type Identity, type Envelope } from "./wire";
import { createIdentity, loadIdentity, saveIdentity, PairingSessions } from "./pairing";
import { BootPairingSession, consumeBootInput, bootErrorReason, type BootServer } from "./boot-pairing";
import { E2EStore } from "./store";
import { E2EAppTransport } from "./transport";
import { queuePendingOutbound } from "./pending-outbound";
import { WssMailboxClient, type MailboxClient } from "./mailbox";
import { EncryptedMedia } from "./media";
import { ActionLedger, type ActionIdentity } from "./ledger";
import { HttpLedgerWitness } from "./witness";
import { hostedWitness, witnessStatus } from "./hosted-witness";
import type { ReviewedPrompt } from "./contracts";

export const ENROLLMENT_UNKNOWN_MESSAGE = "Hermes enrollment has an unknown result; re-run the pair command from the app.";
type RuntimeOptions = { env?: NodeJS.ProcessEnv; now?: () => number; spawn?: typeof Bun.spawn; retryNow?: () => number; resolveHermes?: () => string | null };

export const HOSTED_BINDING_REMOVED_MESSAGE = "This server's mailbox was removed (no phone used it for 90 days, or it was deleted). Pair again from the app.";

function reconnectReason(error: unknown): string {
  switch (error instanceof Error ? error.message : "") {
    case "mailbox_receipt_timeout": return "hosted_reconnect_receipt_timeout";
    case "mailbox_receipt_mismatch": return "hosted_reconnect_receipt_mismatch";
    case "mailbox_timeout_unknown": return "hosted_reconnect_mailbox_timeout";
    case "mailbox_closed": return "hosted_reconnect_mailbox_closed";
    case "mailbox_unavailable": return "hosted_reconnect_mailbox_unavailable";
    case "limit_exceeded": return "hosted_reconnect_limit_exceeded";
    case "session_expired": return "hosted_reconnect_session_expired";
    default: return "hosted_reconnect_transport_failed";
  }
}

/** BYOC's outbound transport. Local Hermes still dials only the loopback port. */
export class HostedE2ERuntime implements AppTransport {
  readonly supportsMultipartPreview = true;
  private readonly store: E2EStore;
  private readonly self: Identity;
  private readonly session: BootPairingSession;
  private readonly pairing: PairingSessions;
  private control?: () => Promise<void>;
  private readonly binding: string;
  private readonly url: string;
  private port?: AppPort;
  private transport?: E2EAppTransport;
  private mailbox?: MailboxClient;
  private readonly lifetime = new AbortController();
  private outboundReady = false;
  private credentials?: AgentCredentials;
  private timer?: ReturnType<typeof setInterval>;
  private chain: Promise<void> = Promise.resolve();
  private stopped = false;
  private closing?: Promise<void>;
  private queued = false;
  private rerun = false;
  private quotaTimer?: ReturnType<typeof setTimeout>;
  private quotaRetryAt = 0;
  private quotaDelay = 1000;
  private readonly mailboxPump: HostedMailboxPump;
  private hermesConnected = false;
  private renewAt = 0;
  private activeEpoch = 0;
  private codeInitializationPending = false;
  private pairPassPending = false;
  private pairDrain?: Promise<void>;
  private pairDrainError?: { error: unknown };
  private pairForegroundPending = false;
  private readonly retryNow: () => number;
  private readonly hermesBinary: () => string | null;
  private enrollmentRetryAt = 0;
  private enrollmentDelay = 1000;
  private enrollmentUnknownLogged = false;
  private enrollmentRunning = false;
  private readonly childSpawn: typeof Bun.spawn;
  private readonly environment: NodeJS.ProcessEnv;
  private constructor(readonly config: ConnectorConfig, readonly core: DeliveryStore, options: RuntimeOptions) {
    this.environment = { ...(options.env ?? process.env) };
    this.childSpawn = options.spawn ?? Bun.spawn;
    this.retryNow = options.retryNow ?? (() => performance.now());
    const binaryRejections = new Set<string>();
    this.hermesBinary = options.resolveHermes ?? (() => resolveHermesBinary({ log: code => {
      if (!binaryRejections.has(code)) { binaryRejections.add(code); core.log(code); }
    } }));
    this.mailboxPump = new HostedMailboxPump(() => this.schedule(), (code, count) => core.log(code, count));
    const hosted = config.e2e?.hosted; if (!hosted) throw Error("hosted_required");
    this.binding = hosted.binding; this.url = hosted.url;
    const keyPath = join(config.dataDir, "e2e-wrapping.key");
    if (!existsSync(keyPath)) {
      if (core.db.query("SELECT 1 FROM e2e_state LIMIT 1").get()) throw Error("wrapping_key_missing");
      writeFileSync(keyPath, random(32), { flag: "wx", mode: 0o600 });
    }
    const st = lstatSync(keyPath);
    if (!st.isFile() || st.isSymbolicLink() || st.mode & 0o077 || st.uid !== process.getuid?.()) throw Error("unsafe_wrapping_key");
    const key = readFileSync(keyPath);
    try { this.store = new E2EStore(core.db, key); } finally { key.fill(0); }
    try { this.store.recoverLegacyBufferKey((code, count) => core.log(code, count)); }
    catch (error) { this.store.destroy(); throw error; }
    core.encryptReceipts(this.store);
    this.self = this.store.get(this.binding, "identity") ? loadIdentity(this.store, this.binding) : createIdentity();
    if (!this.store.get(this.binding, "identity")) saveIdentity(this.store, this.binding, this.self);
    this.pairing = new PairingSessions(this.store, this.binding, this.self, Date.now, (code, count) => core.log(code, count));
    this.session = new BootPairingSession(this.store, this.self, this.binding, (code, count) => core.log(code, count), options.now ?? Date.now);
  }
  static async start(config: ConnectorConfig, core: DeliveryStore, options: RuntimeOptions = {}): Promise<HostedE2ERuntime> {
    let runtime: HostedE2ERuntime | undefined;
    core.log("boot_hosted_routing_enabled");
    core.log(config.engine?.kind === "openclaw" ? "boot_engine_openclaw" : "boot_engine_hermes");
    core.log(config.e2e?.witness ? "boot_witness_configured" : hostedWitness(config) ? "boot_witness_hosted" : "boot_witness_required");
    try {
      const owned = runtime = new HostedE2ERuntime(config, core, options);
      if (config.bootPairFile && existsSync(config.bootPairFile) || process.env.UNBOUND_BOOT_PAIR) {
        consumeBootInput(config.bootPairFile, input => {
          try {
            if (input.setup.url.replace(/^https:/, "wss:") !== owned.url) throw Error("wrong_origin");
            core.log(input.setup.provider === "manual" ? "boot_manual_trust_enabled" : "boot_provider_trust_enabled");
            if (!input.candidate_token) throw Error("invalid_shape");
            owned.session.import(input);
          } finally { input.secret = ""; delete input.candidate_token; }
        });
      }
      const pending = owned.session.state();
      if (pending.state === "expired") throw Error("pair_expired");
      if (pending.state === "cancelled") throw Error("pair_used");
      if (pending.state !== "paired" && !pending.candidate_token) throw Error("invalid_shape");
      owned.ensureBinding();
      if (owned.store.get(owned.binding, "hosted_binding_removed")) {
        owned.stopped = true; core.log("hosted_binding_removed"); return owned;
      }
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
      owned.control = await startPairingControl({ dataDir: config.dataDir, url: owned.url, allowStart: false,
        sessions: () => { owned.store.list(owned.binding); return owned.pairing; },
        emit: (pair_id, envelope) => owned.sendPair(pair_id, envelope), onError: code => core.log(code) });
      // Pool recovery is local and must not wait for pairing or relay access.
      owned.credentials = new AgentCredentials(core, owned.store, owned.binding);
      // No network work blocks starting the loopback enrollment listener.
      owned.timer = setInterval(() => owned.schedule(), 1000); owned.timer.unref();
      return owned;
    } catch (error) {
      core.log("boot_pairing_start_failed"); core.log(`boot_error_${bootErrorReason(error)}`);
      // Construction can fail before consumeBootInput owns the raw source.
      delete process.env.UNBOUND_BOOT_PAIR;
      try { if (config.bootPairFile && existsSync(config.bootPairFile)) unlinkSync(config.bootPairFile); }
      catch (cleanupError) { core.log("boot_input_cleanup_failed"); core.log(`boot_error_${bootErrorReason(cleanupError)}`); }
      await runtime?.close(); throw error;
    }
  }
  private ensureBinding(): void {
    const core = this.core, hosted = this.config.e2e!.hosted!;
    if (!core.bindings().some(b => b.id === this.binding)) {
      core.transaction(() => {
        if (this.store.get(this.binding, "boot_enrollment") || this.store.get(this.binding, "list")) throw Error("enrollment_unknown");
        if (this.config.engine?.kind === "openclaw") {
          core.createOpenClawBinding(hosted.profile, this.config.engine.gatewayUrl, this.binding);
          return;
        }
        const created = core.createBinding(hosted.profile, this.binding);
        this.store.put(this.binding, "boot_enrollment", "current", { state: "pending", token: created.enrollmentToken });
      });
    }
    if (core.binding(this.binding).profile !== hosted.profile) throw Error("invalid_profile");
    const binding = core.bindings().find(b => b.id === this.binding)!;
    if (binding.kind !== (this.config.engine?.kind ?? "hermes") || binding.kind === "openclaw" && this.config.engine?.kind === "openclaw" && binding.gatewayUrl !== this.config.engine.gatewayUrl) throw Error("invalid_binding");
  }
  private async request(operation: string, body: unknown): Promise<any> {
    const u = new URL(this.url); u.protocol = "https:"; u.searchParams.set("binding", this.binding);
    const response = await fetch(u, { method: "POST", redirect: "error", signal: AbortSignal.any([this.lifetime.signal, AbortSignal.timeout(15000)]), headers: { "content-type": "application/json" }, body: C({ extension: "boot_pairing_v1", operation, body }) });
    if (!response.ok) { this.core.log("boot_mailbox_http_rejected", response.status); await response.body?.cancel(); throw Error("boot_mailbox_rejected"); }
    if (!response.body) throw Error("invalid_shape");
    const reader = response.body.getReader(), parts: Uint8Array[] = []; let length = 0;
    try {
      for (;;) { const next = await reader.read(); if (next.done) break; length += next.value.length; if (length > 1500000) { await reader.cancel(); throw Error("limit_exceeded"); } parts.push(next.value); }
    } finally { reader.releaseLock(); }
    return JSON.parse(new TextDecoder().decode(Buffer.concat(parts)));
  }
  private schedule(): void {
    if (this.stopped || performance.now() < (this.quotaRetryAt ?? 0)) return;
    if (this.queued) { this.rerun = true; return; }
    this.rerun = false;
    this.queued = true;
    this.chain = this.chain.then(async () => {
      if (!this.stopped) { await this.pump(); this.quotaDelay = 1000; }
    }).catch(async error => {
      if (this.stopped) { this.core.log("hosted_shutdown_work_cancelled"); await this.transport?.close(); delete this.transport; return; }
      if (error instanceof ExtensionQuotaRefusal) {
        const delay = this.quotaDelay ?? 1000;
        this.quotaRetryAt = performance.now() + delay;
        this.quotaDelay = Math.min(30000, delay * 2);
        this.core.log("hosted_error_quota_exceeded");
        this.core.log("hosted_quota_backoff_scheduled", delay);
        clearTimeout(this.quotaTimer);
        this.quotaTimer = setTimeout(() => { delete this.quotaTimer; this.schedule(); }, delay);
        this.quotaTimer.unref();
        return;
      }
      if (error instanceof Error && error.message === "mailbox_deleted") {
        this.store.put(this.binding, "hosted_binding_removed", "current", true);
        this.stopped = true; clearInterval(this.timer); clearTimeout(this.quotaTimer); this.mailboxPump.close();
        this.core.log("hosted_binding_removed");
        await this.transport?.close(); delete this.transport;
        return;
      }
      if (error instanceof Error && ["work_budget_exhausted", "work_busy"].includes(error.message)) {
        this.core.log(error.message === "work_busy" ? "hosted_work_busy" : "hosted_work_budget_exhausted");
        return;
      }
      this.core.log(error instanceof Error && /timeout/i.test(error.name + error.message) ? "boot_pairing_timed_out" : "boot_pairing_transport_failed");
      this.core.log("boot_pairing_error_type_native"); this.core.log(`boot_error_${bootErrorReason(error)}`);
      this.core.log(reconnectReason(error));
      await this.transport?.close(); delete this.transport;
    }).finally(() => { this.queued = false; if (this.rerun) this.schedule(); });
  }
  private async pump(): Promise<void> {
    this.session.expire(); this.pairing.expire(); this.expirePairResults(); const s = this.session.state();
    if (!this.store.get(this.binding, "list") && !s.secret) return;
    if (!(await this.enroll())) return;
    if (!this.store.get(this.binding, "list")) {
      let announcement = s.announcement;
      if (!announcement) {
        const challenge = { connector: this.self.device, setup_hash: hex(sha(C(s.setup))) };
        const reply = await this.request("challenge", { connector: this.self.device, signature: hex(sign(this.self.signing, cat(domain("boot-challenge"), C(challenge)))) });
        if (hex(sha(C(reply.setup))) !== challenge.setup_hash) throw Error("invalid_signature");
        if (!reply.server) return;
        announcement = this.session.announce(reply.server as BootServer);
      }
      // An acknowledged immutable announcement survives relay/process restart.
      // Reposting it every tick would exhaust the hosted pre-auth IP quota.
      if (!this.store.get(this.binding, "boot_announced")) {
        if (!s.candidate_token) throw Error("invalid_shape");
        await this.request("announce", { connector: this.self.device, envelope: announcement, candidate_token: s.candidate_token });
        this.store.put(this.binding, "boot_announced", "current", true);
      }
      const poll = { endpoint: this.self.device.id, expires: Math.min(s.setup.expires, Date.now() + 60000) };
      const state = await this.request("poll", { ...poll, signature: hex(sign(this.self.signing, cat(domain("boot-poll"), C(poll)))) });
      if (!state.commit) return;
      this.session.receive(state.commit);
    }
    if (!this.port) return;
    // The relay can end an idle socket after its last reply, with no pending
    // request to reject. Fail the current transport through the usual handler.
    const ended = this.transport?.mailbox.ended;
    if (ended) throw ended;
    if (!this.transport || this.activeEpoch !== this.store.list(this.binding).body.epoch || Date.now() >= this.renewAt) await this.activate();
    if (this.stopped) return;
    if (this.codeInitializationPending) {
      await this.transport!.initializeTrustedAddCode(); this.codeInitializationPending = false;
    }
    if (await this.drainPairs()) {
      // A verified hello changes Context; acceptance creates authorization.
      // Mirror those live changes before an unrelated ordinary catch-up RPC.
      // flush retains the same admission ACKs, reader and historical fairness.
      this.core.log('trusted_add_bootstrap_foreground_flush');
      await this.transport!.flush();
    }
    const current = this.session.state();
    if ((this.config.engine?.kind === "openclaw" || this.hermesConnected) && current.receipt && !this.store.get(this.binding, "boot_published")) {
      await this.request("result", { envelope: current.receipt }); this.store.put(this.binding, "boot_published", "current", true);
    }
    await this.mailboxPump.run(this.store.list(this.binding).body.devices.map(d => d.id), async (sender, profile) => {
      this.pendingMailboxSenders.delete(sender);
      try {
        const more = await this.transport!.poll(sender, profile);
        if (more) this.pendingMailboxSenders.add(sender);
        await this.transport!.drain();
        if (this.activeEpoch !== this.store.list(this.binding).body.epoch) await this.activate();
        // Dispatch already enforces public plan admission. Publish its immutable
        // ordinary replies before the pump's next fetch can hold them behind an
        // unrelated network wait; extension recovery keeps its own fair lane.
        if (this.pairForegroundPending) {
          // A Pair pass may have completed during the pure fetch wait. Join its
          // existing fairness-bounded owner and mirror Context/authorization
          // before an unrelated follow-up fetch can delay that live progress.
          await this.joinPairDrain();
          this.pairForegroundPending = false;
          this.core.log('trusted_add_bootstrap_foreground_flush');
          await this.transport!.flushForeground();
        } else if (this.transport!.foregroundRepliesPending) {
          this.core.log('trusted_add_foreground_reply_flush');
          await this.transport!.flushForeground();
        }
        return more;
      } catch (error) { this.pendingMailboxSenders.add(sender); throw error; }
    }, profile => this.transport!.workRetryDelay(profile));
    await this.transport!.drain(); await this.transport!.flush();
  }
  private async enroll(): Promise<boolean> {
    if (this.config.engine?.kind === "openclaw") return true;
    const saved = this.store.get<{ state: string; token: string | null }>(this.binding, "boot_enrollment");
    if (!saved || saved.state === "ok") return true;
    if (saved.state !== "pending" || !saved.token) {
      if (!this.enrollmentUnknownLogged) { this.core.log("boot_error_enrollment_unknown"); this.enrollmentUnknownLogged = true; }
      return false;
    }
    if (this.retryNow() < this.enrollmentRetryAt) return false;
    const binary = this.hermesBinary();
    if (!binary) { this.enrollmentSpawnFailed(saved, "hermes_not_found"); return false; }
    // Persist admission before spawning. A crash here is unknown, never a new
    // binding or a repeated one-use grant. Operator reconciliation is required.
    this.store.put(this.binding, "boot_enrollment", "current", { ...saved, state: "started" });
    const base = `http://${this.config.listen.host === "::1" ? "[::1]" : this.config.listen.host}:${this.config.listen.port}`;
    let child: Bun.Subprocess<"ignore", "ignore", "ignore">;
    try {
      child = this.childSpawn([binary, "--profile", this.config.e2e!.hosted!.profile, "gateway", "enroll", "--connector-url", base, "--gateway-id", this.binding], {
        env: { ...process.env, GATEWAY_RELAY_ENROLL_TOKEN: saved.token, GATEWAY_RELAY_IDP_CLIENT_ID: "", GATEWAY_RELAY_IDP_CLIENT_SECRET: "", GATEWAY_RELAY_IDP_TOKEN_URL: `${base}/relay/idp/${this.binding}/${saved.token}` },
        stdin: "ignore", stdout: "ignore", stderr: "ignore",
        signal: this.lifetime.signal, killSignal: "SIGKILL",
      });
    } catch (error) {
      // No child exists, so the one-use grant cannot have been consumed. Only
      // this synchronous spawn boundary may roll admission back to pending.
      const code = (error as NodeJS.ErrnoException).code;
      this.enrollmentSpawnFailed(saved, code === "ENOENT" ? "hermes_not_found" : "hermes_not_executable");
      return false;
    }
    this.enrollmentRunning = true;
    this.core.log("boot_enrollment_started");
    let timedOut = false;
    const timer = setTimeout(() => { timedOut = true; child.kill(); }, 30000);
    let code: number;
    try { code = await child.exited; } finally { clearTimeout(timer); this.enrollmentRunning = false; }
    this.store.put(this.binding, "boot_enrollment", "current", { state: code === 0 && !timedOut ? "ok" : "unknown", token: null });
    this.core.log(timedOut ? "boot_enrollment_timed_out" : code === 0 ? "boot_enrollment_ok" : "boot_enrollment_failed");
    return code === 0 && !timedOut;
  }
  private enrollmentSpawnFailed(saved: { state: string; token: string | null }, reason: "hermes_not_found" | "hermes_not_executable"): void {
    this.store.transaction(() => this.store.put(this.binding, "boot_enrollment", "current", { ...saved, state: "pending" }));
    // Ops records allow only a fixed code and count. Encode the fixed reason in
    // the code so one retry produces exactly one failure record, without paths.
    this.core.log(reason === "hermes_not_found" ? "boot_enrollment_spawn_failed_hermes_not_found" : "boot_enrollment_spawn_failed_hermes_not_executable", this.enrollmentDelay / 1000);
    this.enrollmentRetryAt = this.retryNow() + this.enrollmentDelay;
    this.enrollmentDelay = Math.min(this.enrollmentDelay * 2, 60000);
  }
  private foregroundPending(): boolean {
    return this.pairPassPending || this.pairForegroundPending || this.mailboxPump.foregroundPending;
  }
  private pendingMailboxSenders = new Set<string>();
  private async activate(): Promise<void> {
    await this.joinPairDrain();
    this.outboundReady = false; this.codeInitializationPending = false;
    if (this.transport) this.core.log(this.activeEpoch !== this.store.list(this.binding).body.epoch ? "hosted_reconnect_epoch_changed" : "hosted_reconnect_session_renewal");
    await this.transport?.close(); delete this.transport;
    const list = this.store.list(this.binding), fresh = loadIdentity(this.store, this.binding);
    this.self.encryption.fill(0); this.self.encryption = fresh.encryption; this.self.device = fresh.device;
    const connect = async (ordinary = false) => {
      if (this.stopped) throw Error("transport_closed");
      return this.mailbox = await WssMailboxClient.connect(this.url, this.binding, this.self, this.lifetime.signal, undefined, "hosted", ordinary);
    };
    let client: MailboxClient | undefined;
    try {
      client = await hostedGenesis(connect, list, code => this.core.log(code), this.store.get<number>(this.binding, "hosted_registered_epoch") === list.body.epoch || list.body.epoch === 1 && !!this.store.get(this.binding, "boot_registered"));
      this.store.put(this.binding, "boot_registered", "current", true);
      this.store.put(this.binding, "hosted_registered_epoch", "current", list.body.epoch);
    } catch (error) {
      await client?.close();
      this.store.remove(this.binding, "boot_registered", "current"); throw error;
    }
    try {
      if (hex(sha(C(this.store.list(this.binding)))) !== hex(sha(C(list)))) throw Error("stale_epoch");
      const negotiated = await client.subscribeWakes?.(sender => {
        if (list.body.devices.some(device => device.id === sender)) {
          this.pendingMailboxSenders.add(sender); this.transport?.foregroundActivity();
        }
        this.mailboxPump.wake(sender);
      }) ?? false;
      if (this.stopped) throw Error("transport_closed");
      this.pendingMailboxSenders = new Set(list.body.devices.map(d => d.id));
      this.mailboxPump.reset(negotiated, list.body.devices.map(d => d.id));
      await client.negotiateTrustedAddCode?.((code, count) => this.core.log(code, count));
      await client.subscribeAddCodeWork?.(() => this.schedule());
      const autoEnabled = process.env.UNBOUND_TRUSTED_ADD_AUTO_ENABLED === 'true';
      const autoPending = this.store.entries(this.binding, 'auto_group').length > 0;
      if (autoEnabled || autoPending) await client.negotiateTrustedAddAuto?.(autoEnabled, () => this.schedule(), (code, count) => this.core.log(code, count));
      const witness = hostedWitness(this.config);
      const ledger = witness ? new ActionLedger(this.store, this.binding, new HttpLedgerWitness(witness.url, this.self), witness.publicKey) : undefined;
      const transport = this.transport = new E2EAppTransport(this.store, this.binding, this.self, client, (code, count) => this.core.log(code, count), {
        ownerId: this.core.binding(this.binding).owner_id, pairing: this.pairing,
        maintenanceAllowed: () => this.pendingMailboxSenders.size === 0,
        ...(client.trustedAddCode ? { trustedAddCode: client.trustedAddCode } : {}),
        trustedAddAutoEnabled: autoEnabled,
        foregroundPending: () => this.foregroundPending(),
        drainBootstrap: () => this.drainForegroundPairs(),
        ...(client.trustedAddAuto ? { trustedAddAuto: client.trustedAddAuto } : {}),
        pairOffers: { url: this.url, deliver: async (qr, envelope) => { await client!.send({ type: "pair", pair_id: qr.pair_id, envelope }); this.core.log("trusted_add_offer_sent"); } },
        membership: new MembershipManager(this.store, this.binding, this.self, this.pairing), media: new EncryptedMedia(this.store, this.binding), requireWitness: true, ...(ledger ? { ledger } : {}),
      });
      if (this.stopped) transport.cancelMaintenance();
      client.subscribePairs?.(frame => this.queuePair(frame));
      this.expirePairResults();
      for (const row of this.store.entries<Envelope>(this.binding, "pair_result")) {
        await client.send({ type: "pair", pair_id: row.id, envelope: row.value });
        // Socket send only queues bytes. Keep the exact seal for reconnects;
        // frozen bootstrap has no result acknowledgement, so expiry owns erasure.
        this.core.log("trusted_add_result_republished");
      }
      this.credentials ??= new AgentCredentials(this.core, this.store, this.binding);
      transport.services.credentials = this.credentials;
      transport.services.history = new HistoryImports(this.core, this.store, this.binding, () => {
        const binding = this.core.bindings().find(b => b.id === this.binding);
        if (binding?.kind !== "hermes") throw Error("unsupported_operation");
        return new HermesHistorySource(hermesStatePath(binding.profile, this.environment));
      });
      transport.services.imports = new SessionImports(this.core, this.store, this.binding, transport, ledger);
      transport.hermesConnection(this.binding, this.hermesConnected);
      transport.attach(this.port!); this.activeEpoch = list.body.epoch; this.renewAt = Date.now() + 9 * 60000;
      this.store.transaction(() => {
        const list = this.store.list(this.binding);
        const firstSnapshot = this.store.through(this.binding, list.body.epoch, this.self.device.id) === 0;
        transport.reconcileScopes();
        queueAppSnapshot(this.store, this.binding, this.self, transport, this.port!);
        if (firstSnapshot) this.store.enqueue(this.binding, this.self, { kind: "app_v3", operation: "membership_result", request_id: hex(random(16)), scope: null, body: { list }, preview: null });
      });
      const outboundFlushed = queuePendingOutbound(this.core, this.binding, transport);
      this.outboundReady = true;
      await transport.flushBootstrapSnapshot();
      outboundFlushed();
      // Publish the ordinary sealed scope before independent add-code replay
      // and recovery RPCs. A verified terminal receipt can finish consent while
      // both new-epoch runtimes still need this scope to send their first chat.
      transport.initializeTrustedAddAuto();
      this.codeInitializationPending = true;
      await transport.initializeTrustedAddCode(); this.codeInitializationPending = false;
    } catch (error) {
      // A refused startup replay uses the same retained socket/backoff as a
      // normal drain. pump retries its idempotent initialization before work.
      if (!(error instanceof ExtensionQuotaRefusal) || !this.codeInitializationPending) await client.close();
      throw error;
    }
  }
  hermesConnection(binding: string, connected: boolean): void { if (binding === this.binding) { this.hermesConnected = connected; this.transport?.hermesConnection(binding, connected); this.core.log(connected ? "boot_agent_connected" : "boot_agent_disconnected"); this.schedule(); } }
  attach(port: AppPort): void { this.port = port; this.schedule(); }
  publish(delivery: OutboundDelivery): void { if (this.outboundReady) this.transport?.publish(delivery); this.schedule(); }
  outboundMedia(binding: string, mediaId: string) { return encryptedOutboundMedia(this.store, this.core, binding, mediaId); }
  transient(binding: string, event: unknown): void { if (binding === this.binding) this.transport?.transient(binding, event); }
  reviewPrompt(review: ReviewedPrompt): string { if (!this.transport?.services.ledger) throw Error("witness_required"); return this.transport.reviewPrompt(review); }
  secureLedger(binding: string) { return binding === this.binding ? this.transport?.services.ledger : undefined; }
  async dispatchSecure(binding: string, buffer: string, send: () => void): Promise<boolean> {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", buffer), ledger = this.secureLedger(binding);
    if (!identity || !ledger) throw Error("witness_required");
    if (!await ledger.beginDispatch(identity)) { this.core.acknowledgeInbound(binding, buffer); return false; }
    send(); return true;
  }
  async acknowledgeSecure(binding: string, buffer: string): Promise<void> {
    const identity = this.store.get<ActionIdentity>(binding, "dispatch", buffer), ledger = this.secureLedger(binding);
    if (!identity || !ledger) throw Error("witness_required");
    this.store.transaction(() => { ledger.transition(identity, "acknowledged"); this.core.acknowledgeInbound(binding, buffer); }); await ledger.mirror();
  }
  private enrollmentUnknown(): boolean {
    const saved = this.store.get<{ state: string; token: string | null }>(this.binding, "boot_enrollment");
    return !!saved && saved.state !== "ok" && (saved.state !== "pending" || !saved.token) && !this.enrollmentRunning;
  }
  private expirePairResults(): void {
    for (const row of this.store.entries<Envelope>(this.binding, "pair_result")) {
      const pair = this.store.get<{ qr: { expires: number } }>(this.binding, "pair", row.id);
      if (pair && pair.qr.expires > Date.now()) continue;
      this.store.remove(this.binding, "pair_result", row.id);
      this.core.log("trusted_add_result_expired");
    }
  }
  private async sendPair(pair_id: string, envelope: Envelope): Promise<void> {
    if (!this.transport) throw Error("mailbox_unavailable");
    await this.transport.mailbox.send({ type: "pair", pair_id, envelope });
  }
  private queuePair(frame: PairFrame): void {
    if (this.stopped) return;
    try {
      this.store.put(this.binding, "hosted_pair_inbox", frame.envelope.header.id, frame);
      this.core.log("trusted_add_bootstrap_queued", this.store.entries(this.binding, "hosted_pair_inbox").length);
    } catch (error) {
      this.core.log(error instanceof Error && error.message === "limit_exceeded" ? "trusted_add_bootstrap_quota_exceeded" : error instanceof Error && error.message === "idempotency_conflict" ? "trusted_add_bootstrap_inbox_conflict" : "trusted_add_bootstrap_inbox_failed");
      this.core.log(`boot_error_${bootErrorReason(error)}`);
      throw error;
    }
    this.pairPassPending = true; this.schedule();
    if ((this.transport?.services.trustedAddAuto?.readingHistory || this.transport?.waitingForFetch || this.transport?.waitingForReceipt) && this.pairing.auto.isR7(frame.pair_id) && !this.pairDrain) {
      this.core.log(this.transport?.waitingForFetch ? 'trusted_add_bootstrap_fetch_overlap' : this.transport?.waitingForReceipt ? 'trusted_add_bootstrap_receipt_overlap' : 'trusted_add_bootstrap_history_overlap');
      this.startPairDrain(true);
    }
  }
  private async drainPairs(): Promise<boolean> {
    this.startPairDrain();
    await this.joinPairDrain();
    const foreground = this.pairForegroundPending;
    this.pairForegroundPending = false;
    return foreground;
  }
  private async drainForegroundPairs(): Promise<void> {
    if (!this.pairPassPending && !this.pairDrain) return;
    // Negative work has finished under the transport's sole mailbox owner.
    // Join the existing bounded pass here rather than holding a queued chain
    // behind unrelated publications and the pump's next ordinary fetch.
    this.core.log('trusted_add_bootstrap_boundary_drain');
    if (await this.drainPairs()) this.core.log('trusted_add_bootstrap_foreground_flush');
  }
  private startPairDrain(historyOnly = false): void {
    if (this.pairDrain) return;
    // One bounded Pair pass may overlap a pure network read, never a second
    // reader/RPC. Keep the settled pass until the main pump joins it, so packet
    // bursts cannot reset the two-request fairness bound during that RPC.
    this.pairDrain = this.performPairDrain(historyOnly).catch(error => {
      this.pairDrainError = { error };
      this.core.log('boot_pairing_error_type_native');
      this.core.log('trusted_add_bootstrap_delivery_unknown');
      this.core.log(`boot_error_${bootErrorReason(error)}`);
      this.schedule();
    });
  }
  private async joinPairDrain(): Promise<void> {
    if (!this.pairDrain) return;
    await this.pairDrain; delete this.pairDrain;
    const error = this.pairDrainError; delete this.pairDrainError;
    if (error !== undefined) {
      if (!this.stopped) throw error.error;
      this.core.log('hosted_shutdown_work_cancelled');
    }
  }
  private async performPairDrain(historyOnly: boolean): Promise<void> {
    this.pairPassPending = false;
    let grouped = 0;
    for (const row of this.store.entries<PairFrame>(this.binding, "hosted_pair_inbox")) {
      if (historyOnly && !this.pairing.auto.isR7(row.value.pair_id)) { this.pairPassPending = true; this.schedule(); continue; }
      if (this.pairing.auto.isR7(row.value.pair_id) && grouped++ >= 2) { this.pairPassPending = true; this.schedule(); break; }
      this.core.log("trusted_add_bootstrap_started", row.ordinal);
      let response: Envelope | null;
      try {
        const r7 = this.pairing.auto.isR7(row.value.pair_id);
        const before = r7 ? this.pairing.auto.groupForPair(row.value.pair_id).state : null;
        response = this.pairing.receive(row.value.pair_id, row.value.envelope);
        const after = r7 ? this.pairing.auto.groupForPair(row.value.pair_id).state : null;
        if (after !== before && (after === 'challenged' || after === 'auto_accepted')) this.pairForegroundPending = true;
      } catch (error) {
        // Revision 6 uses invalid_proof specifically for ready/comparison whose
        // prerequisites have not arrived. A bad proof instead commits a failed
        // terminal state. Keep only the former; expiry and the 128-frame inbox
        // bound retention. Continue so a later prerequisite/another pair can run.
        const state = error instanceof Error && error.message === "invalid_proof"
          ? this.store.get<{ state: string; proof: unknown; readiness: unknown }>(this.binding, "code_pair", row.value.pair_id) : null;
        if (state && ["joining", "comparing"].includes(state.state) && (!state.proof || !state.readiness)) {
          this.core.log("trusted_add_bootstrap_prerequisite_missing", row.ordinal);
          continue;
        }
        this.core.log("trusted_add_bootstrap_failed", row.ordinal); this.core.log(`boot_error_${bootErrorReason(error)}`);
        logProtocolClockSkew(error, (code, count) => this.core.log(code, count));
        this.store.remove(this.binding, "hosted_pair_inbox", row.id);
        continue;
      }
      if (response) await this.sendPair(row.value.pair_id, response);
      this.store.remove(this.binding, "hosted_pair_inbox", row.id);
      this.core.log("trusted_add_bootstrap_ok", row.ordinal);
    }
  }
  pairingStatus(binding: string) {
    const boot = this.store.get<{ state: string; setup: { expires: number } }>(binding, "boot_pair");
    return { active: this.pairing.active() || !!boot && ["pending", "announced"].includes(boot.state) && boot.setup.expires > Date.now(), ...(this.config.engine?.kind === "openclaw" ? {} : { enrollment: this.store.get<{ state: string }>(binding, "boot_enrollment")?.state ?? "pending" }), state: this.store.get(binding, "hosted_binding_removed") ? "removed" : this.store.get(binding, "list") ? "paired" : this.enrollmentUnknown() ? "enrollment_unknown" : this.session.state().state, devices: this.store.get<DeviceList>(binding, "list")?.body.devices.map(d => `SHA256:${hex(sha(Buffer.from(d.sign_key, "hex")))}`) ?? [], mailboxUrl: this.url, witness: witnessStatus(this.config) }; }
  close(): Promise<void> { return this.closing ??= this.shutdown(); }
  private async shutdown(): Promise<void> {
    const started = performance.now();
    this.core.log("hosted_shutdown_started");
    this.stopped = true; clearInterval(this.timer); clearTimeout(this.quotaTimer); this.mailboxPump.close();
    this.transport?.cancelMaintenance();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const drained = await Promise.race([this.chain.then(() => true), new Promise<false>(resolve => {
        timer = setTimeout(() => resolve(false), 250);
      })]);
      if (!drained) this.core.log("hosted_shutdown_drain_timed_out");
    } finally { clearTimeout(timer); }
    // The pump can be awaiting an RPC on this socket, including negotiation
    // before transport exists. Cancel its I/O before joining it; durable seals
    // and unknown mutations remain in SQLite for restart reconciliation.
    this.lifetime.abort();
    // Credentials can hold transport handlers and startup recovery independently
    // of this socket. Cancel both owners before joining either serial chain.
    await Promise.all([this.mailbox?.close(), this.credentials?.close()]);
    await this.chain;
    await this.joinPairDrain();
    await this.control?.(); await this.transport?.close();
    this.self.signing.fill(0); this.self.encryption.fill(0); this.store.destroy();
    this.core.log("hosted_shutdown_ok", Math.round(performance.now() - started));
  }
}
