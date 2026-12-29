// SPDX-License-Identifier: MIT
import { ExtensionRpcFence } from './extension-rpc-fence';
import { AckPublications } from './ack-publications';
import { MailboxTrustedAddCodeChannel } from "./trusted-add-code-channel";
import { MailboxTrustedAddAutoChannel } from './trusted-add-auto-channel';
import type { TrustedAddCodeChannel } from "./trusted-add-code";
import { LivePeerOfflineError, VolatileLiveLane } from "../../../relay/src/mailbox/live";
import { Database } from "bun:sqlite";
import { C, parseCanonical, utf8, hex, unhex, sha, random, cat, sign, verify, canonical } from "./crypto";
import { exact, bytes, integer, domain, authorizeHeader, validateHeader, verifyList, recipients, type Device, type DeviceList, type Envelope, type Identity } from "./wire";
import type { PairFrame } from "./bootstrap-mailbox";
import { checkBlob, blobProof } from "./contracts";
import { checkMailboxChallengeTime, MailboxAuthClock } from "./mailbox-clock";
export interface MailboxClient {
  readonly trustedAddAuto?: MailboxTrustedAddAutoChannel;
  negotiateTrustedAddAuto?(enabled: boolean, wake: () => void, log: (code: string, count?: number) => void): Promise<boolean>;
  readonly trustedAddCode?: TrustedAddCodeChannel;
  negotiateTrustedAddCode?(log: (code: string, count?: number) => void): Promise<boolean>;
  subscribeAddCodeWork?(wake: () => void): Promise<boolean>;
  /** Raw socket publications leave a stored response for the transport reader.
   * Embedded wrappers already consume it as part of send(). */
  readonly publishReceipts?: boolean;
  /** This socket's `authenticated` frame acknowledged mailbox_publish_refusal_v1.
   * Only then may a `publish_refused` frame name a refused submission. */
  readonly publishRefusal?: boolean;
  /** Only locally generated DeliveryAck envelopes may use this bounded lane. */
  sendBufferedAcknowledgement?(envelope: Envelope, log: (code: string, count?: number) => void, within?: number): Promise<void>;
  joinBufferedAcknowledgements?(): Promise<void>;
  /** Hosted relays reply to blob_reserve; the embedded mailbox does not. */
  readonly blobReservationReceipts?: boolean;
  /** Network blob clients pin only an already verified binding list epoch. */
  pinEpoch?(epoch: number): void;
  subscribePairs?(receive: (frame: PairFrame) => void): void;
  subscribeWakes?(receive: (sender: string) => void): Promise<boolean>;
  send(frame: Record<string, unknown>): Promise<void>;
  receive(): Promise<any>;
  close(): Promise<void>;
  /** Set once the network peer ended this socket without a local close. */
  readonly ended?: Error | undefined;
  blob?(method: "PUT" | "GET", file: string, index: number, sealed?: Uint8Array): Promise<Uint8Array | null>;
}
interface Session {
  id: string;
  origin: string;
  binding: string;
  endpoint: string;
  epoch: number;
  expires: number;
  active: boolean;
  grants: any[];
  live?: boolean;
}
interface Challenge {
  v: 1;
  origin: string;
  binding: string;
  endpoint: string;
  nonce: string;
  issued: number;
  expires: number;
}
/** A refused blob request. Only a 429 carries the relay's wait, when valid. */
export class BlobTransportRefused extends Error {
  constructor(readonly retryAfterMs: number | null) { super("blob_transport_refused"); }
}
/** Delta-seconds only: an HTTP-date would need the calendar clock. */
function retryAfterMs(value: string | null): number | null {
  if (value === null || !/^[0-9]+$/.test(value)) return null;
  const wait = Number(value) * 1000;
  return Number.isSafeInteger(wait) ? wait : null;
}
export function transportProof(challenge: Challenge, identity: Identity, url: string, binding: string, now = Date.now()) {
  exact(challenge, ["v", "origin", "binding", "endpoint", "nonce", "issued", "expires"]);
  bytes(challenge.nonce, 32);
  integer(challenge.issued);
  integer(challenge.expires);
  const origin = new URL(url).origin.replace(/^wss:/, "https:");
  if (challenge.v !== 1 || challenge.origin !== origin || challenge.binding !== binding || challenge.endpoint !== identity.device.id)
    throw Error("unauthenticated");
  checkMailboxChallengeTime(challenge.issued, challenge.expires, now);
  return { type: "auth", provider: "device-key", challenge, signature: hex(sign(identity.signing, cat(domain("transport-auth"), C(challenge)))), token: null };
}
/** Only WSS is admitted. A connection's server-supplied challenge is checked against local pins. */
export class WssMailboxClient implements MailboxClient {
  readonly #ackPublications = new AckPublications(frame => this.send(frame), error => this.fail(error));
  trustedAddAuto?: MailboxTrustedAddAutoChannel;
  trustedAddCode?: MailboxTrustedAddCodeChannel;
  readonly #extensionFence = new ExtensionRpcFence();
  #codeReply: { resolve: (supported: boolean) => void; reject: (error: Error) => void; log: (code: string, count?: number) => void } | undefined;
  readonly publishReceipts = true;
  publishRefusal = false;
  readonly blobReservationReceipts: boolean;
  readonly #messages: any[] = [];
  #onPair?: (frame: PairFrame) => void;
  readonly #pairs: PairFrame[] = [];
  readonly #waiters: {
    resolve: (v: any) => void;
    reject: (e: Error) => void;
  }[] = [];
  #wakeNegotiated = false;
  #onWake: ((sender: string) => void) | undefined;
  #wakeReply: { resolve: (supported: boolean) => void; reject: (error: Error) => void } | undefined;
  #socket: WebSocket;
  #closed = false;
  #error: Error | undefined;
  #auth: {
    session: string;
    expires: number;
    binding: string;
    identity: Identity;
    origin: string;
    clock: MailboxAuthClock;
  } | undefined;
  private constructor(url: string, readonly ca?: string, route?: { binding: string; endpoint: string }, routing = "embedded", offerPublishRefusal = false) {
    this.blobReservationReceipts = routing === "hosted";
    const parsed = new URL(url);
    if (parsed.protocol !== "wss:" || parsed.pathname !== "/e2e/v1" || parsed.search || parsed.hash || parsed.username || parsed.password)
      throw Error("invalid_mailbox_url");
    if (routing === "hosted" && route) { parsed.searchParams.set("binding", route.binding); parsed.searchParams.set("endpoint", route.endpoint); }
    // mailbox_publish_refusal_v1 is offered on the hosted upgrade only; older relays ignore the header.
    const headers = routing === "hosted" ? (offerPublishRefusal ? { "Unbound-Publish-Refusal": "1" } : undefined) : route ? { "unbound-route": Buffer.from(C(route)).toString("base64url") } : undefined;
    this.#socket = new WebSocket(parsed.href, { ...(ca ? { tls: { ca } } : {}), ...(headers ? { headers } : {}) });
    this.#socket.onmessage = e => {
      if (this.#closed) return;
      try {
        if (typeof e.data !== "string")
          throw Error("invalid_encoding");
        const frame = parseCanonical(utf8(e.data));
        if (this.trustedAddAuto?.receive(frame)) return;
        if (this.#codeReply && frame.type === "add_code_ready") {
          exact(frame, ["type", "revision", "channels"]);
          if (frame.revision !== 6 || canonical(frame.channels) !== canonical(["ticket", "status", "survivor_evidence"])) throw Error("unsupported_version");
          const reply = this.#codeReply; this.#codeReply = undefined;
          this.trustedAddCode = new MailboxTrustedAddCodeChannel(f => this.send(f), reply.log, error => this.fail(error), this.#extensionFence);
          reply.resolve(true); return;
        }
        if (this.#codeReply && frame.type === "error" && ["unknown_operation", "unsupported_operation", "not_found"].includes(frame.code)) {
          exact(frame, ["code", "type"]);
          const reply = this.#codeReply; this.#codeReply = undefined; reply.resolve(false); return;
        }
        if (this.trustedAddCode?.receive(frame)) return;
        if (frame.type === "pair") {
          exact(frame, ["type", "pair_id", "envelope"]); bytes(frame.pair_id, 16);
          if (this.#onPair) this.#onPair(frame);
          else {
            if (this.#pairs.length >= 128) throw Error("limit_exceeded");
            this.#pairs.push(frame);
          }
          return;
        }
        if (frame.type === "wake") {
          exact(frame, ["extension", "sender", "type"]);
          if (!this.#wakeNegotiated || frame.extension !== "mailbox_wake_v1" || typeof frame.sender !== "string" || !/^[0-9a-f]{32}$/.test(frame.sender)) throw Error("invalid_shape");
          this.#onWake!(frame.sender);
          return;
        }
        if (this.#wakeReply && frame.type === "wake_ready") {
          exact(frame, ["extension", "type"]);
          if (frame.extension !== "mailbox_wake_v1") throw Error("invalid_shape");
          // Latch at arrival: a wake in the very next native event is negotiated.
          this.#wakeNegotiated = true;
          const reply = this.#wakeReply; this.#wakeReply = undefined; reply.resolve(true);
          return;
        }
        if (this.#wakeReply && frame.type === "error" && frame.code === "unknown_operation") {
          exact(frame, ["code", "type"]);
          const reply = this.#wakeReply; this.#wakeReply = undefined; reply.resolve(false);
          return;
        }
        if (frame.type === "error" && frame.code === "mailbox_deleted") { this.fail(Error("mailbox_deleted")); return; }
        if (this.#ackPublications.receive(frame)) return;
        if (this.#messages.length >= 128)
          throw Error("limit_exceeded");
        const next = this.#waiters.shift();
        if (next)
          next.resolve(frame);
        else
          this.#messages.push(frame);
      }
      catch (error) {
        this.fail(error instanceof Error ? error : Error("invalid_frame"));
      }
    };
    this.#socket.onerror = () => this.end(Error("mailbox_unavailable"));
    this.#socket.onclose = () => this.end(Error("mailbox_closed"));
  }
  /** The socket ended without a local close or failure. Its owner can be idle
   * with no pending request to reject, so it reads this on its own schedule. */
  get ended(): Error | undefined { return this.#ended; }
  #ended: Error | undefined;
  private end(error: Error): void {
    if (!this.#closed) this.#ended = error;
    this.fail(error);
  }
  private fail(error: Error): void {
    this.#error ??= error;
    this.#closed = true;
    this.#ackPublications.close(this.#error);
    this.#messages.length = 0; this.#pairs.length = 0;
    this.#wakeNegotiated = false; this.#onWake = undefined;
    this.trustedAddCode?.close();
    this.trustedAddAuto?.close();
    this.#codeReply?.reject(this.#error); this.#codeReply = undefined;
    this.#wakeReply?.reject(this.#error); this.#wakeReply = undefined;
    for (const waiter of this.#waiters.splice(0))
      waiter.reject(this.#error);
    this.#socket.close();
  }
  /** Offer publish refusal only for an ordinary publication socket on an
   * established binding. Every connection needs its own offer and acknowledgement. */
  static async connect(url: string, binding: string, identity: Identity, signal?: AbortSignal, ca?: string, routing = "embedded", offerPublishRefusal = false): Promise<WssMailboxClient> {
    const offered = routing === "hosted" && offerPublishRefusal;
    const client = new WssMailboxClient(url, ca, { binding, endpoint: identity.device.id }, routing, offered), timeout = setTimeout(() => client.fail(Error("mailbox_timeout_unknown")), 15000);
    const abort = () => client.fail(Error("mailbox_cancelled"));
    signal?.addEventListener("abort", abort, { once: true });
    try {
      if (signal?.aborted)
        throw Error("mailbox_cancelled");
      const challenge = await client.receive();
      exact(challenge, ["type", "body"]);
      if (challenge.type !== "challenge")
        throw Error("unauthenticated");
      const proof = transportProof(challenge.body, identity, url, binding);
      const clock = new MailboxAuthClock(challenge.body.issued, challenge.body.expires);
      await client.send(proof);
      const auth = await client.receive();
      // An acknowledgement nobody offered is an invalid frame, never a grant.
      const acknowledged = offered && !!auth && Object.hasOwn(auth, "publish_refusal");
      exact(auth, acknowledged ? ["type", "session", "expires", "publish_refusal"] : ["type", "session", "expires"]);
      bytes(auth.session, 32);
      integer(auth.expires);
      if (auth.type !== "authenticated")
        throw Error("unauthenticated");
      if (acknowledged && auth.publish_refusal !== 1) throw Error("invalid_shape");
      client.publishRefusal = acknowledged;
      client.#auth = { session: auth.session, expires: clock.sessionDeadline(auth.expires), clock, binding, identity, origin: new URL(url).origin.replace(/^wss:/, "https:") };
      return client;
    }
    catch (error) {
      await client.close();
      // Bun does not retain the HTTP upgrade status on ErrorEvent. A bounded
      // read to the same pinned TLS route distinguishes a tombstone from an
      // ordinary socket/auth failure without parsing native error prose.
      if (routing === "hosted" && error instanceof Error && ["mailbox_unavailable", "mailbox_closed"].includes(error.message)) {
        const target = new URL(url); target.protocol = "https:";
        target.searchParams.set("binding", binding); target.searchParams.set("endpoint", identity.device.id);
        let response: Response;
        try { response = await fetch(target, { redirect: "error", signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(15000)]) : AbortSignal.timeout(15000), ...(ca ? { tls: { ca } } : {}) }); }
        catch (probeError) { throw error; }
        await response.body?.cancel();
        if (response.status === 410) throw Error("mailbox_deleted");
      }
      throw error;
    }
    finally {
      clearTimeout(timeout);
      signal?.removeEventListener("abort", abort);
    }
  }
  subscribePairs(receive: (frame: PairFrame) => void): void {
    this.#onPair = receive;
    for (const frame of this.#pairs.splice(0)) receive(frame);
  }
  /** Negotiate before creating the ordinary single receipt reader. */
  async subscribeWakes(receive: (sender: string) => void): Promise<boolean> {
    if (this.#wakeReply || this.#wakeNegotiated) throw Error("work_busy");
    this.#onWake = receive;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const reply = new Promise<boolean>((resolve, reject) => {
        this.#wakeReply = { resolve, reject };
        timer = setTimeout(() => this.fail(Error("mailbox_timeout_unknown")), 15000);
      });
      // Keep rejection observed even when send itself fails synchronously.
      const sent = this.send({ extension: "mailbox_wake_v1", type: "wake_subscribe" });
      const [, supported] = await Promise.all([sent, reply]);
      if (!supported) this.#onWake = undefined;
      return supported;
    } catch (error) { this.fail(error instanceof Error ? error : Error("invalid_frame")); throw error; }
    finally { clearTimeout(timer); }
  }
  /** Complete before the ordinary single receipt reader is installed. */
  async negotiateTrustedAddCode(log: (code: string, count?: number) => void): Promise<boolean> {
    if (this.#codeReply || this.trustedAddCode) throw Error("work_busy");
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const reply = new Promise<boolean>((resolve, reject) => {
        this.#codeReply = { resolve, reject, log };
        timer = setTimeout(() => this.fail(Error("mailbox_timeout_unknown")), 15000);
      });
      const [, supported] = await Promise.all([this.send({ type: "add_code_subscribe", revision: 6 }), reply]);
      log(supported ? "trusted_add_code_relay_enabled" : "trusted_add_code_relay_disabled");
      return supported;
    } catch (error) { log("trusted_add_code_negotiation_failed"); this.fail(Error("mailbox_unavailable")); throw error; }
    finally { clearTimeout(timer); }
  }
  async negotiateTrustedAddAuto(enabled: boolean, wake: () => void, log: (code: string, count?: number) => void): Promise<boolean> {
    if (this.trustedAddAuto) throw Error('work_busy');
    const channel = this.trustedAddAuto = new MailboxTrustedAddAutoChannel(frame => this.send(frame), log, error => this.fail(error), 15000, this.#extensionFence);
    return channel.initialize(enabled, wake);
  }
  async subscribeAddCodeWork(wake: () => void): Promise<boolean> {
    return await this.trustedAddCode?.subscribeWork(wake) ?? false;
  }
  async send(frame: Record<string, unknown>): Promise<void> {
    if (this.#closed || this.#socket.readyState !== WebSocket.OPEN)
      throw this.#error ?? Error("mailbox_closed");
    if (this.#auth && this.#auth.expires <= this.#auth.clock.now()) throw Error("session_expired");
    const data = C(frame);
    if (data.length > 1048576)
      throw Error("limit_exceeded");
    this.#socket.send(canonical(frame));
  }
  receive(): Promise<any> {
    if (this.#closed)
      return Promise.reject(this.#error);
    if (this.#messages.length)
      return Promise.resolve(this.#messages.shift());
    return new Promise((resolve, reject) => this.#waiters.push({ resolve, reject }));
  }
  async close(): Promise<void> {
    if (!this.#closed)
      this.fail(Error("mailbox_closed"));
  }
  sendBufferedAcknowledgement(envelope: Envelope, log: (code: string, count?: number) => void, within?: number): Promise<void> {
    return this.#ackPublications.publish(envelope, log, within);
  }
  joinBufferedAcknowledgements(): Promise<void> { return this.#ackPublications.join(); }
  async blob(method: "PUT" | "GET", file: string, index: number, sealed?: Uint8Array): Promise<Uint8Array | null> {
    const auth = this.#auth;
    if (!auth || this.#closed || auth.expires <= auth.clock.now())
      throw Error("unauthenticated");
    bytes(file, 16);
    integer(index);
    if (index > 1599 || method === "PUT" && sealed?.length !== 65552 || method === "GET" && sealed !== undefined)
      throw Error("invalid_shape");
    const epoch = this.#epoch;
    if (epoch === null)
      throw Error("stale_epoch");
    const proof = blobProof({ v: 1, session: auth.session, origin: auth.origin, binding: auth.binding, endpoint: auth.identity.device.id, epoch, method, file_id: file, index, digest: method === "PUT" ? hex(sha(sealed!)) : "00".repeat(32), nonce: hex(random(32)), expires: auth.clock.blobDeadline(auth.expires) }, auth.identity.signing);
    const response = await fetch(`${auth.origin}/e2e/v1/blobs/${auth.binding}/${file}/${index}`, { method, headers: { authorization: `UnboundBlob ${Buffer.from(C(proof)).toString("base64url")}` }, ...(sealed ? { body: new Uint8Array(sealed) } : {}), ...(this.ca ? { tls: { ca: this.ca } } : {}), redirect: "error", signal: AbortSignal.timeout(15000) });
    if (!response.ok)
      throw new BlobTransportRefused(response.status === 429 ? retryAfterMs(response.headers.get("retry-after")) : null);
    if (method === "PUT")
      return null;
    return await readChunk(response.body);
  }
  #epoch: number | null = null;
  pinEpoch(epoch: number): void { integer(epoch, 1); this.#epoch = epoch; }
}
/** Local mailbox has no endpoint keys or content store. It handles only public metadata and sealed bytes. */
export class LocalMailbox {
  readonly live = new VolatileLiveLane();
  readonly #pairOffers = new Map<string, Set<(frame: PairFrame) => void>>();
  /** Offers travel only to the requesting admin's authenticated connection. */
  subscribePairOffers(session: Session, receive: (frame: PairFrame) => void): () => void {
    this.session(session);
    const key = `${session.binding}:${session.endpoint}`, listeners = this.#pairOffers.get(key) ?? new Set();
    const deliver = (frame: PairFrame) => {
      if (session.active && session.expires > this.now() && this.list(session.binding)?.body.epoch === session.epoch) receive(frame);
    };
    listeners.add(deliver); this.#pairOffers.set(key, listeners);
    return () => { listeners.delete(deliver); if (!listeners.size) this.#pairOffers.delete(key); };
  }
  deliverPairOffer(frame: PairFrame): void {
    exact(frame, ["type", "pair_id", "envelope"]);
    bytes(frame.pair_id, 16);
    const e = frame.envelope;
    exact(e, ["header", "wraps", "ciphertext", "signature"]);
    validateHeader(e.header);
    const list = this.list(e.header.binding), recipient = e.header.recipients[0];
    const admin = list?.body.devices.find(d => d.id === recipient?.id && d.key_id === recipient.key_id && d.admin);
    if (frame.type !== "pair" || !list || !admin || e.header.sender !== list.body.connector.id || e.header.epoch !== 1 || e.header.seq !== 1 || e.header.notify_class !== "silent" || e.header.recipients.length !== 1 || e.header.bucket > 65536 || C(frame).length > 150000 || e.wraps.length !== 1)
      throw Error("forbidden");
    const wrap = e.wraps[0]!;
    exact(wrap, ["id", "enc", "ct"]);
    bytes(wrap.enc, 32); bytes(wrap.ct, 48); bytes(e.signature, 64); bytes(e.ciphertext, e.header.bucket + 16);
    if (wrap.id !== admin.id) throw Error("recipient_mismatch");
    const { signature, ...unsigned } = e;
    if (!verify(unhex(list.body.connector.sign_key), cat(domain("envelope"), C(unsigned)), unhex(signature))) throw Error("invalid_signature");
    for (const listener of this.#pairOffers.get(`${e.header.binding}:${admin.id}`) ?? []) listener(structuredClone(frame));
  }
  readonly listeners = new Map<string, Set<(envelope: Envelope) => void>>();
  subscribe(binding: string, endpoint: string, receive: (envelope: Envelope) => void): () => void {
    const key = `${binding}:${endpoint}`, listeners = this.listeners.get(key) ?? new Set();
    listeners.add(receive); this.listeners.set(key, listeners);
    return () => { listeners.delete(receive); if (!listeners.size) this.listeners.delete(key); };
  }
  readonly #sessions = new Map<string, Session>();
  readonly #challenges = new Map<string, Challenge>();
  constructor(readonly db: Database, readonly origin = "https://127.0.0.1", readonly now = () => Date.now(), readonly quota = 64 * 1024 * 1024) {
    const parsed = new URL(origin);
    if (parsed.protocol !== "https:" || !["127.0.0.1", "[::1]"].includes(parsed.hostname) || parsed.origin !== origin)
      throw Error("loopback_required");
    db.exec(`PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;
   CREATE TABLE IF NOT EXISTS mb_lists(binding TEXT NOT NULL,epoch INTEGER NOT NULL,wire BLOB NOT NULL,PRIMARY KEY(binding,epoch));
   CREATE TABLE IF NOT EXISTS mb_provisional(binding TEXT PRIMARY KEY,wire BLOB NOT NULL);
   CREATE TABLE IF NOT EXISTS mb_envelopes(binding TEXT NOT NULL,sender TEXT NOT NULL,id TEXT NOT NULL,epoch INTEGER NOT NULL,seq INTEGER NOT NULL,hash TEXT NOT NULL,wire BLOB NOT NULL,expires INTEGER NOT NULL,PRIMARY KEY(binding,sender,id),UNIQUE(binding,epoch,sender,seq));
   CREATE TABLE IF NOT EXISTS mb_erased(binding TEXT NOT NULL,endpoint TEXT NOT NULL,epoch INTEGER NOT NULL,sender TEXT NOT NULL,through INTEGER NOT NULL,PRIMARY KEY(binding,endpoint,epoch,sender));
   CREATE TABLE IF NOT EXISTS mb_blobs(binding TEXT NOT NULL,file_id TEXT NOT NULL,reservation BLOB NOT NULL,PRIMARY KEY(binding,file_id));
   CREATE TABLE IF NOT EXISTS mb_chunks(binding TEXT NOT NULL,file_id TEXT NOT NULL,idx INTEGER NOT NULL,sealed BLOB NOT NULL,PRIMARY KEY(binding,file_id,idx));
   CREATE TABLE IF NOT EXISTS mb_recovery(binding TEXT NOT NULL,id TEXT NOT NULL,wire BLOB NOT NULL,PRIMARY KEY(binding,id));`);
    // Receipts outlive ciphertext, just as they do in the hosted mailbox.
    // Backfill before sweeping so an upgrade also retains expired receipts.
    db.exec(`CREATE TABLE IF NOT EXISTS mb_receipts(binding TEXT NOT NULL,sender TEXT NOT NULL,id TEXT NOT NULL,epoch INTEGER NOT NULL,seq INTEGER NOT NULL,hash TEXT NOT NULL,expires INTEGER NOT NULL,PRIMARY KEY(binding,sender,id),UNIQUE(binding,epoch,sender,seq));
      INSERT OR IGNORE INTO mb_receipts SELECT binding,sender,id,epoch,seq,hash,expires FROM mb_envelopes;`);
    this.sweep();
  }
  provision(record: {
    binding: string;
    connector: Device;
    expires: number;
  }): void {
    exact(record, ["binding", "connector", "expires"]);
    if (record.expires <= this.now() || record.expires > this.now() + 600000 || this.list(record.binding))
      throw Error("invalid_shape");
    this.db.query("INSERT INTO mb_provisional VALUES(?,?)").run(record.binding, C(record));
  }
  list(binding: string): DeviceList | null {
    const row = this.db.query("SELECT wire FROM mb_lists WHERE binding=? ORDER BY epoch DESC LIMIT 1").get(binding) as {
      wire: Uint8Array;
    } | null;
    return row ? parseCanonical(row.wire) : null;
  }
  private reclaimStream(latest: DeviceList, epochList: DeviceList, sender: string): void {
    const { binding, epoch, connector } = epochList.body;
    const activeDevices = new Set(latest.body.devices.map(d => d.id));
    const targets = recipients(epochList, sender).filter(d => d.id === connector.id || activeDevices.has(d.id));
    if (targets.length === 0) {
      // When all original device recipients are removed, the connector's
      // stream has nobody left to acknowledge its envelopes.
      this.db.query("DELETE FROM mb_envelopes WHERE binding=? AND epoch=? AND sender=?").run(binding, epoch, sender);
      return;
    }
    const cursor = this.db.query<{ through: number }, [string, string, number, string]>(
      "SELECT through FROM mb_erased WHERE binding=? AND endpoint=? AND epoch=? AND sender=?",
    );
    const through = Math.min(...targets.map(d => cursor.get(binding, d.id, epoch, sender)?.through ?? 0));
    this.db.query("DELETE FROM mb_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq<=?").run(binding, epoch, sender, through);
  }
  private key(binding: string, endpoint: string): Device {
    const list = this.list(binding);
    if (list) {
      const d = [list.body.connector, ...list.body.devices].find(d => d.id === endpoint);
      if (!d)
        throw Error("unauthenticated");
      return d;
    }
    const row = this.db.query("SELECT wire FROM mb_provisional WHERE binding=?").get(binding) as {
      wire: Uint8Array;
    } | null;
    const p = row ? parseCanonical(row.wire) : null;
    if (!p || p.expires <= this.now() || p.connector.id !== endpoint)
      throw Error("unauthenticated");
    return p.connector;
  }
  challenge(binding: string, endpoint: string): Challenge {
    this.sweep();
    if (this.#challenges.size >= 1024)
      throw Error("work_budget_exhausted");
    this.key(binding, endpoint);
    // One clock sample keeps a millisecond tick from exceeding the strict TTL.
    const issued = this.now();
    const body: Challenge = { v: 1, origin: this.origin, binding, endpoint, nonce: hex(random(32)), issued, expires: issued + 60000 };
    this.#challenges.set(body.nonce, body);
    return body;
  }
  authenticate(frame: any, challenge: Challenge): Session {
    this.sweep();
    if (this.#sessions.size >= 512)
      throw Error("work_budget_exhausted");
    exact(frame, ["type", "provider", "challenge", "signature", "token"]);
    bytes(frame.signature, 64);
    const saved = this.#challenges.get(challenge.nonce), now = this.now();
    this.#challenges.delete(challenge.nonce);
    if (frame.type !== "auth" || frame.provider !== "device-key" || frame.token !== null || !saved || canonical(saved) !== canonical(frame.challenge) || saved.issued > now || saved.expires <= now || saved.expires - saved.issued > 60000 || !verify(unhex(this.key(saved.binding, saved.endpoint).sign_key), cat(domain("transport-auth"), C(saved)), unhex(frame.signature)))
      throw Error("unauthenticated");
    const session: Session = { id: hex(random(32)), origin: this.origin, binding: saved.binding, endpoint: saved.endpoint, epoch: this.list(saved.binding)?.body.epoch ?? 0, expires: this.now() + 600000, active: true, grants: [] };
    this.#sessions.set(session.id, session);
    return session;
  }
  private session(session: Session, bootstrap = false): DeviceList | null {
    const current = this.#sessions.get(session.id), list = this.list(session.binding);
    if (current !== session || !session.active || session.expires <= this.now() || (!bootstrap && (!list || session.epoch !== list.body.epoch)))
      throw Error("unauthenticated");
    this.key(session.binding, session.endpoint);
    return list;
  }
  activeEndpoints(binding: string): string[] {
    const list = this.list(binding);
    if (!list) return [];
    return [...new Set([...this.#sessions.values()].filter(s => s.binding === binding && s.active && s.expires > this.now() && s.epoch === list.body.epoch && list.body.devices.some(d => d.id === s.endpoint)).map(s => s.endpoint))];
  }
  disconnect(session: Session): void { this.live.close(session.id); session.active = false; this.#sessions.delete(session.id); this.#nonces.delete(session.id); }
  eraseBinding(binding: string): void {
    this.db.transaction(() => {
      for (const table of ["mb_lists", "mb_provisional", "mb_envelopes", "mb_receipts", "mb_erased", "mb_blobs", "mb_chunks", "mb_recovery"]) this.db.query(`DELETE FROM ${table} WHERE binding=?`).run(binding);
    }).immediate();
    for (const session of this.#sessions.values()) if (session.binding === binding) this.disconnect(session);
    for (const challenge of this.#challenges.values()) if (challenge.binding === binding) this.#challenges.delete(challenge.nonce);
  }
  private admit(n: number): void {
    const used = this.db.query("SELECT (SELECT COALESCE(SUM(length(wire)),0) FROM mb_envelopes)+(SELECT COALESCE(SUM(length(wire)),0) FROM mb_recovery) AS n").get() as {
      n: number;
    };
    const reserved = this.db.query<{
      reservation: Uint8Array;
    }, [
    ]>("SELECT reservation FROM mb_blobs").all().reduce((total, row) => total + parseCanonical(row.reservation).chunks * 65552, 0);
    if (used.n + reserved + n > this.quota)
      throw Error("storage_overflow");
  }
  frame(session: Session, frame: any): any {
    if (C(frame).length > 1048576)
      throw Error("limit_exceeded");
    if (frame.type === "live_open" || this.live.has(session.id)) {
      const list = this.session(session)!;
      if (frame.type === "live_open") {
        exact(frame, ["type", "extension"]);
        if (frame.extension !== "desktop_stream_v1") throw Error("downgrade_refused");
        this.live.open(session.id, session.binding, session.endpoint);
        session.live = true;
        return { type: "live_ready", extension: "desktop_stream_v1" };
      }
      try {
        if (frame.type === "live_send") {
          exact(frame, ["type", "recipient", "packet"]);
          const targets = session.endpoint === list.body.connector.id ? list.body.devices.map(d => d.id) : [list.body.connector.id];
          if (!targets.includes(frame.recipient)) throw Error("forbidden");
          this.live.send(session.id, frame.recipient, frame.packet);
          return { type: "live_sent" };
        }
        if (frame.type !== "live_pull") throw Error("downgrade_refused");
        exact(frame, ["type"]);
        return { type: "live_packet", packet: this.live.pull(session.id) };
      } catch (error) {
        const offline = error instanceof LivePeerOfflineError;
        console.log(JSON.stringify({ code: "desktop_live_io_blocked", errorType: offline ? "LivePeerOfflineError" : "Error", errorCode: offline ? "live_offline" : "live_io_rejected" }));
        // The connector route is shared. A departed recipient cannot retire it.
        if (offline) return { type: "error", code: "live_offline" };
        this.live.close(session.id);
        throw error;
      }
    }
    if (session.live) throw Error("unauthenticated");
    return this.db.transaction(() => {
      const list = this.session(session, frame.type === "register" || frame.type === "lists");
      if (frame.type === "register") {
        exact(frame, ["type", "list"]);
        if (C(frame).length > 40960 || frame.list.body.binding !== session.binding)
          throw Error("invalid_shape");
        if (list && canonical(list) === canonical(frame.list))
          return { type: "list_batch", lists: [list], more: false };
        verifyList(frame.list, list?.body.owner_key ?? frame.list.body.owner_key, list ?? undefined);
        if (frame.list.body.connector.sign_key !== this.key(session.binding, session.endpoint).sign_key && !list)
          throw Error("untrusted_signer");
        // Signed lists survive for the binding lifetime, so old membership is
        // a durable tombstone even after restart or later encryption rotations.
        if (list) for (const d of frame.list.body.devices as Device[]) {
          if (!list.body.devices.some(old => old.id === d.id) && this.db.query(`SELECT 1 FROM mb_lists,
            json_each(CAST(mb_lists.wire AS TEXT), '$.body.devices') AS device
            WHERE binding=? AND json_extract(device.value, '$.id')=? LIMIT 1`).get(session.binding, d.id))
            throw Error("untrusted_signer");
        }
        this.db.query("INSERT INTO mb_lists VALUES(?,?,?)").run(session.binding, frame.list.body.epoch, C(frame.list));
        const streams = this.db.query<{ sender: string; wire: Uint8Array }, [string]>(`
          SELECT streams.sender, mb_lists.wire
          FROM (SELECT DISTINCT binding, epoch, sender FROM mb_envelopes WHERE binding=?) AS streams
          JOIN mb_lists ON mb_lists.binding=streams.binding AND mb_lists.epoch=streams.epoch
        `).all(session.binding);
        for (const { sender, wire } of streams)
          this.reclaimStream(frame.list, parseCanonical(wire), sender);
        for (const other of this.#sessions.values())
          if (other.binding === session.binding)
            other.active = false;
        return { type: "list_batch", lists: [frame.list], more: false };
      }
      if (!list)
        throw Error("unauthenticated");
      if (frame.type === "publish") {
        exact(frame, ["type", "envelope"]);
        const e = frame.envelope as Envelope;
        authorizeHeader(e.header, list);
        if (e.header.sender !== session.endpoint)
          throw Error("forbidden");
        exact(e, ["header", "wraps", "ciphertext", "signature"]);
        if (C(e).length > 600000 || e.wraps.length !== e.header.recipients.length)
          throw Error("invalid_shape");
        bytes(e.ciphertext, e.header.bucket + 16);
        bytes(e.signature, 64);
        e.wraps.forEach((w, i) => {
          exact(w, ["id", "enc", "ct"]);
          bytes(w.enc, 32);
          bytes(w.ct, 48);
          if (w.id !== e.header.recipients[i]!.id)
            throw Error("recipient_mismatch");
        });
        const { signature, ...unsigned } = e;
        if (!verify(unhex(this.key(session.binding, session.endpoint).sign_key), cat(domain("envelope"), C(unsigned)), unhex(signature)))
          throw Error("invalid_signature");
        const wire = C(e), hash = hex(sha(wire)), old = this.db.query("SELECT epoch,seq,hash,expires FROM mb_receipts WHERE binding=? AND sender=? AND id=?").get(session.binding, session.endpoint, e.header.id) as {
          epoch: number;
          seq: number;
          hash: string;
          expires: number;
        } | null;
        if (old) {
          if (old.epoch !== e.header.epoch || old.seq !== e.header.seq || old.hash !== hash)
            throw Error("idempotency_conflict");
          return { type: "stored", id: e.header.id, hash, expires: old.expires };
        }
        const through = (this.db.query("SELECT COALESCE(MAX(seq),0) AS n FROM mb_receipts WHERE binding=? AND epoch=? AND sender=?").get(session.binding, e.header.epoch, session.endpoint) as { n: number }).n;
        if (e.header.seq <= through)
          throw Error("idempotency_conflict");
        if (e.header.seq !== through + 1)
          throw Error("sequence_gap");
        const counts = this.db.query("SELECT (SELECT COUNT(*) FROM mb_receipts WHERE binding=?) AS receipts,(SELECT COUNT(*) FROM mb_envelopes WHERE binding=?) AS envelopes").get(session.binding, session.binding) as { receipts: number; envelopes: number };
        if (counts.receipts >= 100000 || counts.envelopes >= 4096)
          throw Error("quota_exceeded");
        this.admit(wire.length);
        const expires = this.now() + 28 * 86400000;
        this.db.query("INSERT INTO mb_receipts VALUES(?,?,?,?,?,?,?)").run(session.binding, session.endpoint, e.header.id, e.header.epoch, e.header.seq, hash, expires);
        this.db.query("INSERT INTO mb_envelopes VALUES(?,?,?,?,?,?,?,?)").run(session.binding, session.endpoint, e.header.id, e.header.epoch, e.header.seq, hash, wire, expires);
        // Queue after the transaction commits. Live sockets need no hint-driven fetch.
        queueMicrotask(() => { for (const recipient of e.header.recipients) for (const listener of this.listeners.get(`${session.binding}:${recipient.id}`) ?? []) listener(parseCanonical(wire)); });
        return { type: "stored", id: e.header.id, hash, expires };
      }
      if (frame.type === "fetch") {
        exact(frame, ["type", "epoch", "sender", "after", "limit"]);
        integer(frame.epoch, 1);
        bytes(frame.sender, 16);
        integer(frame.after);
        integer(frame.limit, 1);
        if (frame.limit > 100)
          throw Error("invalid_shape");
        const erased = (this.db.query("SELECT through FROM mb_erased WHERE binding=? AND endpoint=? AND epoch=? AND sender=?").get(session.binding, session.endpoint, frame.epoch, frame.sender) as { through: number } | null)?.through ?? 0;
        const rows = this.db.query<{
          wire: Uint8Array;
        }, [
          string,
          number,
          string,
          number,
          number,
          string,
          number
        ]>(`SELECT wire FROM mb_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq>? AND expires>?
          AND EXISTS(SELECT 1 FROM json_each(json_extract(CAST(wire AS TEXT),'$.header.recipients')) WHERE json_extract(value,'$.id')=?)
          ORDER BY seq LIMIT ?`).all(session.binding, frame.epoch, frame.sender, Math.max(frame.after, erased), this.now(), session.endpoint, frame.limit + 1);
        const envelopes: Envelope[] = [];
        let size = 0;
        for (const row of rows) {
          const e = parseCanonical(row.wire);
          if (envelopes.length === frame.limit || size + row.wire.length > 1048000)
            break;
          envelopes.push(e);
          size += row.wire.length;
        }
        return { type: "batch", envelopes, more: envelopes.length < rows.length };
      }
      if (frame.type === "lists") {
        exact(frame, ["type", "after_epoch", "limit"]);
        integer(frame.after_epoch);
        integer(frame.limit, 1);
        if (frame.limit > 32)
          throw Error("limit_exceeded");
        const rows = this.db.query<{
          wire: Uint8Array;
        }, [
          string,
          number,
          number
        ]>("SELECT wire FROM mb_lists WHERE binding=? AND epoch>? ORDER BY epoch LIMIT ?").all(session.binding, frame.after_epoch, frame.limit + 1);
        const lists = rows.slice(0, frame.limit).map(r => parseCanonical(r.wire));
        return { type: "list_batch", lists, more: rows.length > lists.length };
      }
      if (frame.type === "erase") {
        exact(frame, ["type", "epoch", "sender", "through"]);
        integer(frame.epoch, 1);
        bytes(frame.sender, 16);
        integer(frame.through);
        const historical = this.db.query("SELECT wire FROM mb_lists WHERE binding=? AND epoch=?").get(session.binding, frame.epoch) as { wire: Uint8Array } | null;
        const epochList: DeviceList | null = historical ? parseCanonical(historical.wire) : null;
        if (!epochList || ![epochList.body.connector, ...epochList.body.devices].some(d => d.id === frame.sender) || !recipients(epochList, frame.sender).some(d => d.id === session.endpoint))
          throw Error("forbidden");
        const old = (this.db.query("SELECT through FROM mb_erased WHERE binding=? AND endpoint=? AND epoch=? AND sender=?").get(session.binding, session.endpoint, frame.epoch, frame.sender) as { through: number } | null)?.through ?? 0;
        const published = (this.db.query("SELECT COALESCE(MAX(seq),0) AS n FROM mb_receipts WHERE binding=? AND epoch=? AND sender=?").get(session.binding, frame.epoch, frame.sender) as { n: number }).n;
        if (frame.through < old || frame.through > published)
          throw Error("replay_rejected");
        this.db.query("INSERT INTO mb_erased VALUES(?,?,?,?,?) ON CONFLICT(binding,endpoint,epoch,sender) DO UPDATE SET through=excluded.through").run(session.binding, session.endpoint, frame.epoch, frame.sender, frame.through);
        this.reclaimStream(list, epochList, frame.sender);
        return { type: "erased" };
      }
      if (frame.type === "blob_reserve") {
        exact(frame, ["type", "file_id", "chunks", "recipients"]);
        bytes(frame.file_id, 16);
        integer(frame.chunks, 1);
        if (frame.chunks > 1600 || canonical(frame.recipients) !== canonical(recipients(list, session.endpoint).map(d => d.id)))
          throw Error("forbidden");
        const reservation = { uploader: session.endpoint, epoch: list.body.epoch, chunks: frame.chunks, recipients: frame.recipients, expires: this.now() + 86400000 };
        const old = this.db.query("SELECT reservation FROM mb_blobs WHERE binding=? AND file_id=?").get(session.binding, frame.file_id) as {
          reservation: Uint8Array;
        } | null;
        if (old) {
          const p = parseCanonical(old.reservation);
          if (p.uploader !== reservation.uploader || p.epoch !== reservation.epoch || p.chunks !== reservation.chunks || canonical(p.recipients) !== canonical(reservation.recipients))
            throw Error("idempotency_conflict");
        }
        else {
          this.admit(frame.chunks * 65552);
          this.db.query("INSERT INTO mb_blobs VALUES(?,?,?)").run(session.binding, frame.file_id, C(reservation));
        }
        return null;
      }
      if (["recovery", "recovery_exchange"].includes(frame.type)) {
        exact(frame, frame.type === "recovery" ? ["type", "hint"] : ["type", "exchange"]);
        const signed = frame.hint ?? frame.exchange;
        if (C(frame).length > (frame.type === "recovery" ? 1100 : 67584))
          throw Error("limit_exceeded");
        const retained = typeof signed?.body?.id === "string" ? this.db.query<{ wire: Uint8Array }, [string, string]>("SELECT wire FROM mb_recovery WHERE binding=? AND id=?").get(session.binding, signed.body.id) : null;
        if (retained) {
          if (canonical(parseCanonical(retained.wire)) !== canonical(frame)) throw Error("idempotency_conflict");
          return null;
        }
        validatePublicRecovery(frame, list);
        if (signed.body.binding !== session.binding || signed.body.epoch !== list.body.epoch || ![session.endpoint, "owner"].includes(signed.body.sender))
          throw Error("forbidden");
        const old = this.db.query("SELECT wire FROM mb_recovery WHERE binding=? AND id=?").get(session.binding, signed.body.id) as {
          wire: Uint8Array;
        } | null;
        if (old && canonical(parseCanonical(old.wire)) !== canonical(frame))
          throw Error("idempotency_conflict");
        this.admit(C(frame).length);
        this.db.query("INSERT OR IGNORE INTO mb_recovery VALUES(?,?,?)").run(session.binding, signed.body.id, C(frame));
        return null;
      }
      if (frame.type === "recovery_fetch") {
        exact(frame, ["type", "epoch", "plan_id"]);
        integer(frame.epoch, 1);
        if (frame.epoch > list.body.epoch || frame.plan_id === null && frame.epoch !== list.body.epoch)
          throw Error("stale_epoch");
        if (frame.plan_id !== null) bytes(frame.plan_id, 16);
        let planId = frame.plan_id;
        if (planId === null) {
          const active = this.db.query<{ wire: Uint8Array }, [string, number]>(`SELECT p.wire FROM mb_recovery p
            WHERE p.binding=? AND json_extract(CAST(p.wire AS TEXT),'$.exchange.body.epoch')=?
            AND json_extract(CAST(p.wire AS TEXT),'$.exchange.body.kind')='plan'
            AND NOT EXISTS(SELECT 1 FROM mb_recovery t WHERE t.binding=p.binding
              AND json_extract(CAST(t.wire AS TEXT),'$.exchange.body.plan_id')=json_extract(CAST(p.wire AS TEXT),'$.exchange.body.plan_id')
              AND json_extract(CAST(t.wire AS TEXT),'$.exchange.body.kind') IN ('commit','cancel'))
            ORDER BY p.rowid DESC LIMIT 1`).get(session.binding, frame.epoch);
          if (!active) return { type: "recovery_batch", exchanges: [] };
          planId = parseCanonical(active.wire).exchange.body.plan_id;
        }
        const frames = this.db.query<{
          wire: Uint8Array;
        }, [
          string, number, string
        ]>(`SELECT wire FROM mb_recovery WHERE binding=?
          AND json_extract(CAST(wire AS TEXT),'$.exchange.body.epoch')=?
          AND json_extract(CAST(wire AS TEXT),'$.exchange.body.plan_id')=?
          ORDER BY CASE json_extract(CAST(wire AS TEXT),'$.exchange.body.kind') WHEN 'plan' THEN 0 WHEN 'proposal' THEN 1 ELSE 2 END,rowid LIMIT 36`).all(session.binding, frame.epoch, planId).map(r => parseCanonical(r.wire));
        const exchanges = frames.map(f => f.exchange);
        if (exchanges.length > 35 || C(exchanges).length > 1000000)
          throw Error("limit_exceeded");
        return { type: "recovery_batch", exchanges };
      }
      throw Error("unsupported_operation");
    }).immediate();
  }
  blob(session: Session, proof: any, method: "PUT" | "GET", file: string, index: number, sealed?: Uint8Array): Uint8Array | null {
    return this.db.transaction(() => {
      this.session(session);
      const row = this.db.query("SELECT reservation FROM mb_blobs WHERE binding=? AND file_id=?").get(session.binding, file) as {
        reservation: Uint8Array;
      } | null;
      if (!row)
        throw Error("forbidden");
      const r = parseCanonical(row.reservation);
      if (r.epoch !== session.epoch || r.expires <= this.now())
        throw Error("forbidden");
      // The connector echoes app-upload manifests to all owner devices in this
      // epoch; the original reservation and uploader-only write grant stay fixed.
      const devices = this.list(session.binding)!.body.devices;
      const ownerUpload = devices.some(d => d.id === r.uploader) && devices.some(d => d.id === session.endpoint);
      if (method === "GET" && !r.recipients.includes(session.endpoint) && !ownerUpload || method === "PUT" && r.uploader !== session.endpoint)
        throw Error("forbidden");
      session.grants = [{ file_id: file, chunks: r.chunks, method }];
      if (method === "PUT" && sealed?.length !== 65552 || method === "GET" && sealed !== undefined)
        throw Error("invalid_shape");
      const used = this.#nonces.get(session.id) ?? new Set<string>();
      checkBlob(proof, session, { method, file_id: file, index, digest: method === "PUT" ? hex(sha(sealed!)) : "00".repeat(32) }, this.key(session.binding, session.endpoint).sign_key, used, this.now());
      this.#nonces.set(session.id, used);
      if (method === "GET") {
        const chunk = this.db.query("SELECT sealed FROM mb_chunks WHERE binding=? AND file_id=? AND idx=?").get(session.binding, file, index) as {
          sealed: Uint8Array;
        } | null;
        if (!chunk)
          throw Error("media_incomplete");
        return chunk.sealed;
      }
      const old = this.db.query("SELECT sealed FROM mb_chunks WHERE binding=? AND file_id=? AND idx=?").get(session.binding, file, index) as {
        sealed: Uint8Array;
      } | null;
      if (old && hex(sha(old.sealed)) !== hex(sha(sealed!)))
        throw Error("idempotency_conflict");
      this.db.query("INSERT OR IGNORE INTO mb_chunks VALUES(?,?,?,?)").run(session.binding, file, index, sealed!);
      return null;
    }).immediate();
  }
  readonly #nonces = new Map<string, Set<string>>();
  async connect(binding: string, identity: Identity): Promise<MailboxClient> {
    const challenge = this.challenge(binding, identity.device.id), session = this.authenticate(transportProof(challenge, identity, this.origin, binding, this.now()), challenge);
    return new LocalMailboxConnection(this, session, identity);
  }
  async fetchBlob(request: Request): Promise<Response> {
    const url = new URL(request.url), route = /^\/e2e\/v1\/blobs\/(gw-[A-Za-z0-9_-]{1,80})\/([0-9a-f]{32})\/(0|[1-9][0-9]{0,3})$/.exec(url.pathname);
    if (!route || url.origin !== this.origin || url.search || url.hash || !["PUT", "GET"].includes(request.method))
      throw Error("unauthenticated");
    const header = request.headers.get("authorization") ?? "";
    if (header.length > 4096 || !/^UnboundBlob [A-Za-z0-9_-]+$/.test(header))
      throw Error("unauthenticated");
    const encoded = header.slice(12), decoded = Buffer.from(encoded, "base64url");
    if (decoded.toString("base64url") !== encoded)
      throw Error("unauthenticated");
    const proof = parseCanonical(decoded, 4096), session = this.#sessions.get(proof.body?.session);
    if (!session || session.binding !== route[1])
      throw Error("unauthenticated");
    const method = request.method as "PUT" | "GET", sealed = method === "PUT" ? await readChunk(request.body) : undefined;
    if (method === "GET" && request.body !== null)
      throw Error("invalid_shape");
    const result = this.blob(session, proof, method, route[2]!, Number(route[3]), sealed);
    return new Response(result === null ? null : new Uint8Array(result), { status: method === "PUT" ? 204 : 200 });
  }
  sweep(): void {
    const now = this.now();
    this.db.transaction(() => {
      this.db.query("DELETE FROM mb_envelopes WHERE expires<=?").run(now);
      for (const row of this.db.query<{
        binding: string;
        file_id: string;
        reservation: Uint8Array;
      }, [
      ]>("SELECT binding,file_id,reservation FROM mb_blobs").all())
        if (parseCanonical(row.reservation).expires <= now) {
          this.db.query("DELETE FROM mb_chunks WHERE binding=? AND file_id=?").run(row.binding, row.file_id);
          this.db.query("DELETE FROM mb_blobs WHERE binding=? AND file_id=?").run(row.binding, row.file_id);
        }
    }).immediate();
    for (const challenge of this.#challenges.values())
      if (challenge.expires <= now)
        this.#challenges.delete(challenge.nonce);
    for (const session of this.#sessions.values())
      if (!session.active || session.expires <= now)
        this.disconnect(session);
  }
}
class LocalMailboxConnection implements MailboxClient {
  readonly messages: any[] = [];
  readonly unsubscribe: () => void;
  constructor(readonly mailbox: LocalMailbox, readonly session: Session, readonly identity: Identity) {
    // A provisional genesis connection has no current list yet.
    this.unsubscribe = mailbox.list(session.binding) ? mailbox.subscribePairOffers(session, frame => this.messages.push(frame)) : () => {};
  }
  async send(frame: Record<string, unknown>): Promise<void> {
    const response = this.mailbox.frame(this.session, parseCanonical(C(frame)));
    if (frame.type === "live_open") this.unsubscribe();
    if (response)
      this.messages.push(parseCanonical(C(response)));
  }
  async receive(): Promise<any> {
    if (!this.messages.length)
      throw Error("mailbox_no_frame");
    return this.messages.shift();
  }
  async close(): Promise<void> { this.unsubscribe(); this.mailbox.disconnect(this.session); }
  async blob(method: "PUT" | "GET", file: string, index: number, sealed?: Uint8Array): Promise<Uint8Array | null> { const s = this.session, proof = blobProof({ v: 1, session: s.id, origin: s.origin, binding: s.binding, endpoint: s.endpoint, epoch: s.epoch, method, file_id: file, index, digest: method === "PUT" ? hex(sha(sealed!)) : "00".repeat(32), nonce: hex(random(32)), expires: Math.min(s.expires, this.mailbox.now() + 60000) }, this.identity.signing); return this.mailbox.blob(s, proof, method, file, index, sealed); }
}
export { blobProof };
async function readChunk(stream: ReadableStream<Uint8Array> | null): Promise<Uint8Array> {
  if (!stream)
    throw Error("invalid_shape");
  const reader = stream.getReader(), parts: Uint8Array[] = [];
  let length = 0;
  try {
    for (;;) {
      const next = await reader.read();
      if (next.done)
        break;
      length += next.value.length;
      if (length > 65552) {
        await reader.cancel();
        throw Error("limit_exceeded");
      }
      parts.push(next.value);
    }
  }
  finally {
    reader.releaseLock();
  }
  if (length !== 65552)
    throw Error("invalid_shape");
  return new Uint8Array(Buffer.concat(parts));
}
function validatePublicRecovery(frame: any, list: DeviceList): void {
  const signed = frame.hint ?? frame.exchange;
  exact(signed, ["body", "signature"]);
  bytes(signed.signature, 64);
  const b = signed.body;
  if (frame.type === "recovery") {
    exact(b, ["v", "binding", "epoch", "list_hash", "sender", "id", "code"]);
    if (b.sender !== list.body.connector.id || b.code !== "stream_reset_required")
      throw Error("invalid_shape");
  }
  else {
    exact(b, ["v", "binding", "epoch", "list_hash", "sender", "id", "plan_id", "kind", "payload"]);
    bytes(b.plan_id, 16);
    if (b.kind === "plan") {
      const p = b.payload;
      exact(p, ["clientActionId", "next_epoch", "previous", "remove", "added"]);
      bytes(p.clientActionId, 16);
      bytes(p.previous, 32);
      if (b.sender !== list.body.connector.id || p.next_epoch !== list.body.epoch + 1 || p.previous !== b.list_hash || p.added !== null || !Array.isArray(p.remove) || p.remove.length > 32)
        throw Error("invalid_shape");
      p.remove.forEach((id: unknown) => bytes(id, 16));
    }
    else if (b.kind === "proposal") {
      exact(b.payload, ["body", "signature"]);
      bytes(b.payload.signature, 64);
      const p = b.payload.body;
      exact(p, ["plan_id", "binding", "next_epoch", "previous", "endpoint_id", "key_id", "enc_key"]);
      bytes(p.plan_id, 16);
      bytes(p.previous, 32);
      bytes(p.endpoint_id, 16);
      bytes(p.key_id, 16);
      bytes(p.enc_key, 32);
      if (p.binding !== b.binding || p.next_epoch !== list.body.epoch + 1 || p.endpoint_id !== b.sender || p.plan_id !== b.plan_id || p.previous !== b.list_hash)
        throw Error("invalid_shape");
    }
    else if (b.kind === "commit") {
      if (b.sender !== "owner")
        throw Error("untrusted_signer");
      verifyList(b.payload, list.body.owner_key, list);
    }
    else if (b.kind === "cancel") {
      if (b.sender !== "owner")
        throw Error("untrusted_signer");
      exact(b.payload, []);
    }
    else
      throw Error("invalid_shape");
  }
  bytes(b.id, 16);
  bytes(b.list_hash, 32);
  if (b.v !== 1 || b.binding !== list.body.binding || b.epoch !== list.body.epoch || b.list_hash !== hex(sha(C(list))))
    throw Error("invalid_shape");
  const pk = b.sender === "owner" ? list.body.owner_key : [list.body.connector, ...list.body.devices].find(d => d.id === b.sender)?.sign_key;
  if (!pk || !verify(unhex(pk), cat(domain(frame.type === "recovery" ? "recovery" : "recovery-exchange"), C(b)), unhex(signed.signature)))
    throw Error("invalid_signature");
}
