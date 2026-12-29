// SPDX-License-Identifier: MIT
import type { MonotonicClock } from "../shared/clock";
import { TrustedAddCodeSessions } from "./trusted-add-code";
import { TrustedAddAutoSessions } from "./trusted-add-auto";
import { C, canonical, hex, unhex, random, publicKey, sign, verify, cat, equal, hpkeOpen } from "./crypto";
import { domain, exact, bytes, device, pairing, bootstrapEnvelope, openBootstrap, validateHeader, unpad, verifyList, type Device, type Identity, type QR, type PairTranscript, type DeviceList, type Envelope } from "./wire";
import { E2EStore } from "./store";
import { trustedInvitation, trustedChainPage, type TrustedInvitation } from "./trusted-add";
export function createIdentity(admin = false): Identity {
  const signing = random(32), encryption = random(32);
  return { signing, encryption, device: { id: hex(random(16)), key_id: hex(random(16)), sign_key: hex(publicKey("Ed25519", signing)), enc_key: hex(publicKey("X25519", encryption)), admin } };
}
export function saveIdentity(store: E2EStore, binding: string, identity: Identity): void {
  store.put(binding, "identity", "current", { device: identity.device, signing: hex(identity.signing), encryption: hex(identity.encryption) });
}
export function loadIdentity(store: E2EStore, binding: string): Identity {
  const saved = store.get<{
    device: Device;
    signing: string;
    encryption: string;
  }>(binding, "identity");
  if (!saved)
    throw Error("identity_missing");
  const identity = { device: saved.device, signing: unhex(saved.signing), encryption: unhex(saved.encryption) };
  if (hex(publicKey("Ed25519", identity.signing)) !== identity.device.sign_key || hex(publicKey("X25519", identity.encryption)) !== identity.device.enc_key)
    throw Error("invalid_key");
  return identity;
}
interface PairState {
  qr: Omit<QR, "secret">;
  secret: string | null;
  admin: boolean;
  state: string;
  transcript: PairTranscript | null;
  proof: any;
  consoleConfirmed: boolean;
  deviceConfirmed: boolean;
  receipt: DeviceList | null;
  invitation?: TrustedInvitation;
  joining?: Device;
  chainThrough?: number;
  packets: {
    id: string;
    hash: string;
    response: Envelope | null;
  }[];
}
/** Console consent is a local call. No mailbox frame can set it. */
export class PairingSessions {
  readonly code: TrustedAddCodeSessions;
  readonly auto: TrustedAddAutoSessions;
  constructor(readonly store: E2EStore, readonly binding: string, readonly identity: Identity, readonly now = () => Date.now(), log: (code: string, count?: number) => void = () => {}, clock?: MonotonicClock) {
    this.code = new TrustedAddCodeSessions(store, binding, identity, log, now, clock);
    this.auto = new TrustedAddAutoSessions(store, binding, identity, this.code, log, now, clock);
    this.expire();
  }
  expire(): void {
    this.code.sweep();
    this.store.transaction(() => {
      for (const { id, value } of this.store.entries<PairState>(this.binding, "pair"))
        if (value.secret !== null && this.now() >= value.qr.expires) {
          value.secret = null;
          delete value.invitation;
          value.state = "expired";
          this.store.put(this.binding, "pair", id, value);
        }
    });
  }
  offer(url: string, admin = false, lifetime = 600000): QR {
    this.expire();
    if (lifetime < 1 || lifetime > 600000 || !Number.isSafeInteger(lifetime))
      throw Error("pair_expired");
    const parsed = new URL(url);
    if (!["https:", "wss:"].includes(parsed.protocol) || parsed.href !== url || parsed.username || parsed.password || parsed.search || parsed.hash || url.length > 2048)
      throw Error("invalid_shape");
    const pair_id = hex(random(16)), secret = hex(random(32)), issued = this.now(), d = this.identity.device;
    const qr: QR = { v: 1, url, binding: this.binding, mode: "e2e_v1", pair_id, secret, issued, expires: issued + lifetime, connector_id: d.id, connector_key_id: d.key_id, connector_sign: d.sign_key, connector_enc: d.enc_key };
    if (C(qr).length > 8192)
      throw Error("limit_exceeded");
    const { secret: _, ...publicQr } = qr;
    this.store.put(this.binding, "pair", pair_id, { qr: publicQr, secret, admin, state: "offered", transcript: null, proof: null, consoleConfirmed: false, deviceConfirmed: false, receipt: null, packets: [] });
    return qr;
  }
  requestOffer(sender: string, request: { clientActionId: string; admin: boolean }, url: string): { qr: QR; envelope: Envelope } {
    // Expiry erasure must commit even when the retry itself is rejected.
    this.expire();
    return this.store.transaction(() => {
      exact(request, ["clientActionId", "admin"]);
      bytes(request.clientActionId, 16);
      if (typeof request.admin !== "boolean") throw Error("invalid_shape");
      const requester = this.store.list(this.binding).body.devices.find(d => d.id === sender);
      if (!requester?.admin) throw Error("forbidden");
      const old = this.store.get<{ pair_id: string; requester: string; admin: boolean; envelope: Envelope }>(this.binding, "pair_offer", request.clientActionId);
      if (old) {
        if (old.requester !== sender) throw Error("forbidden");
        if (old.admin !== request.admin) throw Error("idempotency_conflict");
        // expire() has already committed outside this transaction. Do not
        // resample expiry here and roll back its erasure with the rejection.
        const pair = this.store.get<PairState>(this.binding, "pair", old.pair_id);
        if (!pair?.secret) throw Error(pair?.state === "expired" ? "pair_expired" : "pair_used");
        return { qr: { ...pair.qr, secret: pair.secret }, envelope: old.envelope };
      }
      if (this.store.get(this.binding, "membership_plan", request.clientActionId)) throw Error("idempotency_conflict");
      const qr = this.offer(url, request.admin);
      const invitation = trustedInvitation(qr, this.store.list(this.binding), request.admin, this.identity);
      const pair = this.store.get<PairState>(this.binding, "pair", qr.pair_id)!;
      pair.invitation = invitation;
      this.store.put(this.binding, "pair", qr.pair_id, pair);
      const envelope = bootstrapEnvelope(this.binding, { kind: "pair", operation: "offer", body: invitation }, this.identity, requester);
      // Retain the sealed response, never a second plaintext copy of the QR secret.
      this.store.put(this.binding, "pair_offer", request.clientActionId, { pair_id: qr.pair_id, requester: sender, admin: request.admin, envelope });
      this.store.put(this.binding, "pair_cancel_handle", request.clientActionId, { pair_id: qr.pair_id, clientActionId: request.clientActionId, requester: sender, predecessor: this.store.list(this.binding) });
      return { qr, envelope };
    });
  }
  /** Authenticated app cancellation is scoped to the admin's exact offer. */
  cancelOffer(sender: string, request: { pair_id: string; clientActionId: string }): { pair_id: string; clientActionId: string; state: "cancelled" } {
    this.expire();
    return this.store.transaction(() => {
      exact(request, ["pair_id", "clientActionId"]);
      bytes(request.pair_id, 16); bytes(request.clientActionId, 16);
      const requester = this.store.list(this.binding).body.devices.find(d => d.id === sender);
      const offer = this.store.get<{ pair_id: string; requester: string }>(this.binding, "pair_offer", request.clientActionId);
      if (!requester?.admin || !offer || offer.requester !== sender || offer.pair_id !== request.pair_id) throw Error("forbidden");
      this.cancel(request.pair_id);
      const pair = this.store.get<PairState>(this.binding, "pair", request.pair_id)!;
      // Cancellation is a lifetime receipt even when expiry won the race.
      pair.state = "cancelled";
      this.store.put(this.binding, "pair", request.pair_id, pair);
      return { ...request, state: "cancelled" };
    });
  }
  retireOffers(): void {
    this.code.sweep();
    for (const row of this.store.entries<PairState>(this.binding, "pair")) {
      if (row.value.secret !== null) this.cancel(row.id);
    }
  }
  private state(id: string): PairState {
    this.expire();
    bytes(id, 16);
    const s = this.store.get<PairState>(this.binding, "pair", id);
    if (!s)
      throw Error("pair_used");
    if (s.state === "expired")
      throw Error("pair_expired");
    return s;
  }
  active(): boolean {
    // Hosted status defers updates for both standalone and grouped offers;
    // creation rollback cannot remove a selected enrollment's restart fence.
    return this.auto.active() || this.code.routes().length > 0 || this.store.entries<PairState>(this.binding, "pair").some(({ value }) =>
      value.qr.expires > this.now() && ["offered", "challenged", "comparing", "authorizing"].includes(value.state));
  }
  cancel(id: string): void {
    if (this.code.has(id)) throw Error("downgrade_refused");
    this.expire();
    const s = this.store.get<PairState>(this.binding, "pair", id);
    if (!s)
      throw Error("pair_used");
    if (s.state === "paired")
      throw Error("pair_used");
    if (s.state === "expired" || s.state === "cancelled")
      return;
    s.secret = null;
    delete s.invitation;
    s.state = "cancelled";
    this.store.put(this.binding, "pair", id, s);
  }
  sas(id: string): string {
    if (this.code.has(id)) throw Error("downgrade_refused");
    const s = this.state(id);
    if (s.state !== "comparing" || !s.secret || !s.transcript)
      throw Error("pair_used");
    return pairing(s.transcript, unhex(s.secret), this.now()).sas;
  }
  status(id: string): {
    state: string;
    sas: string | null;
    consoleConfirmed: boolean;
  } {
    this.expire();
    const s = this.store.get<PairState>(this.binding, "pair", id);
    if (!s)
      throw Error("pair_used");
    return { state: s.state, sas: s.state === "comparing" ? this.sas(id) : null, consoleConfirmed: s.consoleConfirmed };
  }
  confirmConsole(id: string, confirmed: boolean): Envelope | null {
    if (this.code.has(id)) throw Error("downgrade_refused");
    this.expire();
    if (!confirmed) {
      this.cancel(id);
      return null;
    }
    return this.store.transaction(() => {
      const s = this.state(id);
      if (s.state !== "comparing")
        throw Error("pair_used");
      s.consoleConfirmed = true;
      const response = this.candidate(s);
      this.store.put(this.binding, "pair", id, s);
      return response;
    });
  }
  private candidate(s: PairState): Envelope | null {
    if (!s.consoleConfirmed || !s.deviceConfirmed || !s.transcript)
      return null;
    s.state = "authorizing";
    const t = s.transcript;
    if (this.store.get(this.binding, "list"))
      return null;
    const body: DeviceList["body"] = { v: 1, binding: this.binding, epoch: 1, previous: "00".repeat(32), owner_key: t.owner_key, connector: this.identity.device, devices: [t.device] };
    return this.response(s, "candidate", { pair_id: t.pair_id, transcript_hash: s.proof.hash, body });
  }
  completedPair(id: string, predecessor = hex(cryptoHelpers.sha(C(this.store.list(this.binding))))): Device {
    const s = this.state(id);
    if (s.state !== "authorizing" || !s.deviceConfirmed || !s.consoleConfirmed || !s.secret || !s.transcript)
      throw Error("pair_used");
    if (s.transcript.owner_key !== this.store.list(this.binding).body.owner_key)
      throw Error("untrusted_signer");
    if (s.invitation && (s.invitation.body.list_hash !== predecessor || s.transcript.device.admin !== s.invitation.body.admin))
      throw Error("revision_conflict");
    return s.transcript.device;
  }
  finishAdd(id: string, list: DeviceList): Envelope {
    const proposed = this.completedPair(id, list.body.previous), s = this.state(id);
    if (!list.body.devices.some(d => canonical(d) === canonical(proposed)))
      throw Error("untrusted_signer");
    s.state = "paired";
    s.secret = null;
    delete s.invitation;
    s.receipt = list;
    this.store.put(this.binding, "pair", id, s);
    return this.response(s, "result", list);
  }
  private response(s: PairState, operation: string, body: unknown): Envelope {
    if (!s.transcript)
      throw Error("pair_used");
    return bootstrapEnvelope(this.binding, { kind: "pair", operation, body }, this.identity, s.transcript.device);
  }
  /** Extension consent and chain fetch precede frozen hello. Each page is sealed. */
  private receiveChain(pairId: string, envelope: Envelope): Envelope | undefined {
    return this.store.transaction(() => {
      const s = this.state(pairId);
      if (!s.secret || s.state !== "offered") throw Error("pair_used");
      const fingerprint = this.store.fingerprint(envelope), old = s.packets.find(p => p.id === envelope.header.id);
      if (old) {
        if (old.hash !== fingerprint) throw Error("idempotency_conflict");
        return old.response!;
      }
      if (s.packets.length >= 16) throw Error("limit_exceeded");
      const wrap = envelope.wraps.find(w => w.id === this.identity.device.id);
      if (!wrap) throw Error("recipient_mismatch");
      const key = hpkeOpen(this.identity.encryption, unhex(wrap.enc), cat(domain("wrap"), cryptoHelpers.sha(C(envelope.header))), C({ header: envelope.header, recipient: this.identity.device.id }), unhex(wrap.ct));
      let p: any;
      try { p = unpad(cryptoHelpers.aesOpen(key, unhex(envelope.header.nonce), C(envelope.header), unhex(envelope.ciphertext))); }
      finally { key.fill(0); }
      if (p.kind !== "trusted_add_v1") return undefined;
      exact(p, ["kind", "operation", "body"]);
      if (p.operation !== "chain_request") throw Error("unsupported_operation");
      exact(p.body, ["device", "invitation_hash", "after_epoch"]);
      const b = p.body, invite = s.invitation!;
      device(b.device); bytes(b.invitation_hash, 32);
      openBootstrap(envelope, this.binding, this.identity, b.device);
      this.store.assertNotRetired(this.binding, b.device.id);
      if (b.invitation_hash !== hex(cryptoHelpers.sha(C(invite))) || b.device.admin !== s.admin || s.joining && canonical(s.joining) !== canonical(b.device)) throw Error("forbidden");
      if (!Number.isSafeInteger(b.after_epoch) || b.after_epoch < 0 || b.after_epoch >= invite.body.epoch || b.after_epoch > (s.chainThrough ?? 0)) throw Error("list_rollback");
      if (hex(cryptoHelpers.sha(C(this.store.list(this.binding)))) !== invite.body.list_hash) throw Error("revision_conflict");
      const chain = Array.from({ length: invite.body.epoch }, (_, i) => this.store.get<DeviceList>(this.binding, "list_epoch", String(i + 1))!);
      if (chain.some(list => !list)) throw Error("list_rollback");
      const page = trustedChainPage(invite, chain, b.after_epoch);
      const response = bootstrapEnvelope(this.binding, { kind: "trusted_add_v1", operation: "chain_result", body: page }, this.identity, b.device);
      s.joining = b.device;
      s.chainThrough = Math.max(s.chainThrough ?? 0, b.after_epoch + page.lists.length);
      s.packets.push({ id: envelope.header.id, hash: fingerprint, response });
      this.store.put(this.binding, "pair", pairId, s);
      return response;
    });
  }
  receive(pairId: string, envelope: Envelope): Envelope | null {
    if (this.auto.isR7(pairId)) return this.auto.receive(pairId, envelope);
    if (this.code.has(pairId)) return this.code.receive(pairId, envelope);
    this.expire();
    if (C(envelope).length > 150000 || envelope.header.bucket > 65536)
      throw Error("limit_exceeded");
    validateHeader(envelope.header);
    const offered = this.store.get<PairState>(this.binding, "pair", pairId);
    if (offered?.invitation && !offered.transcript) {
      const response = this.receiveChain(pairId, envelope);
      if (response !== undefined) return response;
    }
    let failure: unknown;
    const result = this.store.transaction(() => {
      const s = this.state(pairId), hash = this.store.fingerprint(envelope), old = s.packets.find(p => p.id === envelope.header.id);
      if (["cancelled", "expired"].includes(s.state)) throw Error("pair_used");
      if (old) {
        if (old.hash !== hash)
          throw Error("idempotency_conflict");
        return old.response;
      }
      if (["paired", "cancelled", "expired"].includes(s.state) && s.state !== "paired")
        throw Error("pair_used");
      try {
        if (s.packets.length >= 16)
          throw Error("limit_exceeded");
        let payload: any;
        if (!s.transcript) {
          // Hello's self-signing key is inside HPKE. It is not trusted until the MAC and SAS pass.
          validateHeader(envelope.header);
          const wrap = envelope.wraps.find(w => w.id === this.identity.device.id);
          if (!wrap)
            throw Error("recipient_mismatch");
          const { sha, aesOpen } = cryptoHelpers;
          const key = hpkeOpen(this.identity.encryption, unhex(wrap.enc), cat(domain("wrap"), sha(C(envelope.header))), C({ header: envelope.header, recipient: this.identity.device.id }), unhex(wrap.ct));
          try {
            payload = unpad(aesOpen(key, unhex(envelope.header.nonce), C(envelope.header), unhex(envelope.ciphertext)));
          }
          finally {
            key.fill(0);
          }
          exact(payload, ["kind", "operation", "body"]);
          if (payload.kind !== "pair" || payload.operation !== "hello")
            throw Error("invalid_shape");
          exact(payload.body, ["device", "device_nonce", "owner_key"]);
          device(payload.body.device);
          bytes(payload.body.device_nonce, 32);
          bytes(payload.body.owner_key, 32);
          if (payload.body.device.admin !== s.admin)
            throw Error("forbidden");
          const existing = this.store.get<DeviceList>(this.binding, "list");
          if (existing && payload.body.owner_key !== existing.body.owner_key)
            throw Error("untrusted_signer");
          if (s.invitation && (s.chainThrough !== s.invitation.body.epoch || canonical(s.joining) !== canonical(payload.body.device)))
            throw Error("list_rollback");
          openBootstrap(envelope, this.binding, this.identity, payload.body.device);
          this.store.assertNotRetired(this.binding, payload.body.device.id);
        }
        else
          payload = openBootstrap(envelope, this.binding, this.identity, s.transcript.device);
        exact(payload, ["kind", "operation", "body"]);
        if (payload.kind !== "pair")
          throw Error("invalid_shape");
        let response: Envelope | null = null;
        if (payload.operation === "hello" && s.state === "offered") {
          const t: PairTranscript = { ...s.qr, owner_key: payload.body.owner_key, device: payload.body.device, device_nonce: payload.body.device_nonce, connector_nonce: hex(random(32)) };
          const proof = pairing(t, unhex(s.secret!), this.now());
          s.transcript = t;
          s.proof = proof;
          s.state = "challenged";
          response = this.response(s, "challenge", { transcript: t, connector_proof: proof.connector_proof, connector_signature: hex(sign(this.identity.signing, cat(domain("pair-transcript"), C(t)))) });
        }
        else if (payload.operation === "proof" && s.state === "challenged") {
          const p = payload.body;
          exact(p, ["transcript", "device_proof", "connector_proof", "device_signature", "connector_signature"]);
          if (canonical(p.transcript) !== canonical(s.transcript))
            throw Error("pair_used");
          const proof = pairing(s.transcript!, unhex(s.secret!), this.now());
          bytes(p.device_proof, 32);
          bytes(p.connector_proof, 32);
          bytes(p.device_signature, 64);
          bytes(p.connector_signature, 64);
          if (!equal(unhex(p.device_proof), unhex(proof.device_proof)) || !equal(unhex(p.connector_proof), unhex(proof.connector_proof)) || !verify(unhex(s.transcript!.device.sign_key), cat(domain("pair-transcript"), C(s.transcript)), unhex(p.device_signature)) || !verify(unhex(s.qr.connector_sign), cat(domain("pair-transcript"), C(s.transcript)), unhex(p.connector_signature)))
            throw Error("invalid_signature");
          s.state = "comparing";
        }
        else if (payload.operation === "confirm" && s.state === "comparing") {
          exact(payload.body, ["pair_id", "transcript_hash", "confirmed"]);
          if (payload.body.pair_id !== pairId || payload.body.transcript_hash !== s.proof.hash || payload.body.confirmed !== true)
            throw Error("pair_used");
          s.deviceConfirmed = true;
          response = this.candidate(s);
        }
        else if (payload.operation === "commit") {
          exact(payload.body, ["pair_id", "transcript_hash", "list"]);
          if (payload.body.pair_id !== pairId || payload.body.transcript_hash !== s.proof.hash)
            throw Error("pair_used");
          if (s.state === "paired") {
            if (canonical(payload.body.list) !== canonical(s.receipt))
              throw Error("pair_used");
            response = this.response(s, "result", s.receipt);
          }
          else {
            if (s.state !== "authorizing" || !s.deviceConfirmed || !s.consoleConfirmed || !s.secret)
              throw Error("pair_used");
            pairing(s.transcript!, unhex(s.secret), this.now());
            const list = payload.body.list as DeviceList;
            verifyList(list, s.transcript!.owner_key);
            const expected = { v: 1, binding: this.binding, epoch: 1, previous: "00".repeat(32), owner_key: s.transcript!.owner_key, connector: this.identity.device, devices: [s.transcript!.device] };
            if (canonical(list.body) !== canonical(expected))
              throw Error("untrusted_signer");
            this.store.install(list, s.transcript!.owner_key);
            s.receipt = list;
            s.secret = null;
            delete s.invitation;
            s.state = "paired";
            response = this.response(s, "result", list);
          }
        }
        else
          throw Error("pair_used");
        s.packets.push({ id: envelope.header.id, hash, response });
        this.store.put(this.binding, "pair", pairId, s);
        return response;
      }
      catch (error) {
        s.secret = null;
        delete s.invitation;
        if (s.state !== "paired")
          s.state = "cancelled";
        this.store.put(this.binding, "pair", pairId, s);
        failure = error;
        return null;
      }
    });
    if (failure)
      throw failure;
    return result;
  }
}
import * as cryptoHelpers from "./crypto";
/** The CLI supplies a trusted prompt and its QR renderer; this class never logs the QR. */
export class E2EPairingProvider {
  #pairId: string | undefined;
  constructor(readonly sessions: PairingSessions, readonly url: string) { }
  async payload(_dataDir: string): Promise<Readonly<Record<string, string | number>>> {
    const qr = this.sessions.offer(this.url);
    this.#pairId = qr.pair_id;
    return { ...qr };
  }
  async confirm(confirm: (question: string) => Promise<boolean>): Promise<Envelope | null> {
    if (!this.#pairId)
      throw Error("pair_used");
    const sas = this.sessions.sas(this.#pairId);
    try {
      return this.sessions.confirmConsole(this.#pairId, await confirm(`Compare all groups on the app: ${sas}. Do they match?`));
    }
    catch (error) {
      this.sessions.cancel(this.#pairId);
      throw error;
    }
  }
  cancel(): void {
    if (this.#pairId)
      this.sessions.cancel(this.#pairId);
  }
}
