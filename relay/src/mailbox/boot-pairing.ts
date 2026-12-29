// SPDX-License-Identifier: MIT
import type { MailboxAccountAuthority, VerifiedAccountProof } from "./account-authority";
import { BOOT_PAIRING_WINDOW_MS, type DevicePrincipal } from "./boot-grants";
import { PEER_CLOCK_SKEW_TOLERANCE_MS } from "./clock";
import type { MailboxStorage } from "./storage";
import { Mailbox } from "./mailbox";
import { C, canonical, checkDevice, checkList, digest, exact, gateway, hexField, MailboxError, requireThat, uint, unhex, verify, type Device, type Envelope } from "./wire";
// Cleanup grace does not authorize enrollment after the signed setup expires.
const BOOT_ROUTE_CLEANUP_GRACE_MS = 10 * 60_000;
interface Setup { extension: string; mode: string; url: string; operation_id: string; binding: string; pair_id: string; issued: number; expires: number; owner_key: string; device: Device; device_nonce: string; provider: string }
interface PendingGrant { setup: Setup; proof?: VerifiedAccountProof; cancelled?: boolean }
interface Route { setup: Setup; setup_signature: string; account?: string; principal?: DevicePrincipal; serviceAdmitted?: boolean; candidate_hash: string; admitted?: boolean; server?: { setup_hash: string; server_id: string; signature: string }; selected?: string; connector?: Device; commit?: Envelope; receipt?: Envelope; cancelled?: boolean }
export interface BootAdmission { account?: string; principal?: DevicePrincipal; serviceAdmitted?: boolean; proof?: VerifiedAccountProof; candidateHash: string; grant?: string; candidate_token?: string; commit?: () => Promise<void> }
/** Bounded bootstrap state. No boot secret, HMAC proof or content plaintext is admitted. */
export class BootPairingMailbox {
  constructor(readonly store: MailboxStorage, readonly now = Date.now, private readonly authority?: MailboxAccountAuthority,
    private readonly beforePollResponse?: () => Promise<void>) {}
  async request(value: unknown, origin: string, admission: (scope: { binding: string; setup_hash: string; expires: number; principal?: DevicePrincipal }, grant: string | undefined, setup: Setup) => Promise<BootAdmission | null>, principal?: DevicePrincipal): Promise<unknown> {
    exact(value, ["extension", "operation", "body"]); requireThat(value.extension === "boot_pairing_v1", "downgrade_refused");
    requireThat(C(value).length <= 160000, "limit_exceeded");
    const b = value.body;
    if (value.operation === "reserve" || value.operation === "grant") {
      const mint = value.operation === "grant";
      if (!mint) requireThat(b && typeof b === "object" && "grant" in b, "unauthenticated", 401);
      exact(b, ["setup", "setup_signature", ...mint ? [] : ["grant"]]); const s = b.setup as Setup;
      if (!mint) hexField(b.grant, 32);
      exact(s, ["extension", "mode", "url", "operation_id", "binding", "pair_id", "issued", "expires", "owner_key", "device", "device_nonce", "provider"]);
      gateway(s.binding); hexField(s.operation_id, 16); hexField(s.pair_id, 16); hexField(s.owner_key, 32); hexField(s.device_nonce, 32); checkDevice(s.device);
      requireThat(typeof s.url === "string" && s.url.length <= 2048);
      if (s.provider === "manual") requireThat(s.binding === `gw-byoc-${s.operation_id}`);
      let u: URL;
      try { u = new URL(s.url); }
      catch (error) { throw new MailboxError("invalid_shape"); }
      requireThat(s.extension === "boot_pairing_v1" && s.mode === "e2e_v1" && ["hetzner", "digitalOcean", "manual"].includes(s.provider) && s.device.admin && ["https:", "wss:"].includes(u.protocol) && u.href === s.url && u.origin.replace(/^wss:/, "https:") === origin && u.pathname === "/e2e/v1" && !u.search && !u.hash && !u.username && !u.password);
      const now = this.now();
      requireThat(Number.isSafeInteger(s.issued) && Number.isSafeInteger(s.expires) && s.issued <= now + PEER_CLOCK_SKEW_TOLERANCE_MS && s.expires > now && s.expires > s.issued && s.expires - s.issued <= BOOT_PAIRING_WINDOW_MS, "pair_expired");
      hexField(b.setup_signature, 64);
      const setupSignature = b.setup_signature;
      await verify(s.device.sign_key, "boot-setup", s, setupSignature);
      requireThat(!this.store.get("registry") && !this.store.get("deleted"), "pair_used");
      // BYOC gets its own random operation namespace. A grant cannot squat on
      // a manually provisioned ID chosen outside that namespace.
      if (mint) requireThat(s.binding === `gw-byoc-${s.operation_id}`, "unauthenticated", 401);
      // Reject a completed cancellation before admission can publish mode pins.
      requireThat(!this.store.get<PendingGrant>("boot:grant")?.cancelled, "pair_used");
      const admitted = await admission({ binding: s.binding, setup_hash: await digest(C(s)), expires: s.expires, ...principal ? { principal } : {} }, mint ? undefined : b.grant as string, s);
      requireThat(admitted, "unauthenticated", 401);
      if (mint) {
        this.store.transaction(() => {
          const pending = this.store.get<PendingGrant>("boot:grant");
          requireThat(!pending || !pending.cancelled && canonical(pending.setup) === canonical(s), "pair_used");
          if (this.authority?.enforcing && pending?.proof) {
            requireThat(canonical(pending.proof) === canonical(admitted.proof ?? null), "unauthenticated", 401);
          }
          // Public verification metadata only, no grant or candidate capability.
          // Keep the issuer's temporary quota hold until its original expiry:
          // cancellation must not let a client cycle around admission budgets.
          const proof = pending?.proof ?? admitted.proof;
          this.store.put("boot:grant", { setup: s, ...proof ? { proof } : {} }, s.expires + BOOT_ROUTE_CLEANUP_GRACE_MS);
        });
        return { type: "boot_grant", grant: admitted.grant, candidate_token: admitted.candidate_token };
      }
      const { account, candidateHash } = admitted;
      this.store.transaction(() => {
        requireThat(s.expires > this.now(), "pair_expired");
        requireThat(!this.store.get("registry") && !this.store.get("deleted"), "pair_used");
        requireThat(!this.store.get<PendingGrant>("boot:grant")?.cancelled, "pair_used");
        const old = this.store.get<Route>("boot:route");
        if (old) {
          requireThat(old.account === account && canonical(old.principal ?? null) === canonical(admitted.principal ?? null) &&
            canonical(old.setup) === canonical(s) && !old.cancelled, "pair_used");
          if (old.serviceAdmitted !== undefined) requireThat(old.serviceAdmitted === admitted.serviceAdmitted, "pair_used");
          return;
        }
        this.store.put("boot:route", { setup: s, setup_signature: setupSignature, account, ...admitted.principal ? { principal: admitted.principal } : {}, ...admitted.serviceAdmitted !== undefined ? { serviceAdmitted: admitted.serviceAdmitted } : {}, candidate_hash: candidateHash, admitted: false }, s.expires + BOOT_ROUTE_CLEANUP_GRACE_MS);
      });
      // Persist the cleanup owner before the cross-object commit: its reply
      // may be lost after the issuer has consumed the slot.
      this.store.put("boot:retirement", { binding: s.binding, account, principal: admitted.principal, expires: s.expires });
      // Commit the live-slot charge only after route creation. An interrupted
      // cross-object acknowledgement is completed by the exact reserve retry.
      await admitted.commit?.();
      const pending = this.store.get<Route>("boot:route");
      if (pending) await this.authority?.requireBoot(pending);
      this.store.transaction(() => {
        const route = this.store.get<Route>("boot:route");
        requireThat(route && canonical(route.setup) === canonical(s) && !route.cancelled && !this.store.get("deleted"), "pair_used");
        route.admitted = true; this.save(route);
      });
      return { type: "reserved" };
    }
    const route = this.store.get<Route>("boot:route");
    if (value.operation === "cancel" && !route) {
      const pending = this.store.get<PendingGrant>("boot:grant");
      requireThat(pending && !this.store.get("registry") && !this.store.get("deleted"), "pair_used");
      exact(b, ["signature"]); hexField(b.signature, 64);
      await verify(pending.setup.device.sign_key, "boot-cancel", { pair_id: pending.setup.pair_id }, b.signature);
      // Reserve may have completed while signature verification was awaiting.
      if (this.store.get("boot:route")) return this.request(value, origin, admission, principal);
      this.store.transaction(() => {
        const current = this.store.get<PendingGrant>("boot:grant");
        requireThat(current && canonical(current.setup) === canonical(pending.setup), "pair_used");
        current.cancelled = true;
        this.store.put("boot:grant", current, current.setup.expires + BOOT_ROUTE_CLEANUP_GRACE_MS);
      });
      return { type: "cancelled" };
    }
    requireThat(route && !route.cancelled && !this.store.get("deleted"), "pair_used");
    requireThat(route.admitted !== false, "temporarily_unavailable", 503);
    const s = route.setup;
    const receiptRecovery = ((value.operation === "poll" || value.operation === "result") && (route.receipt || route.selected && this.store.get<{ list?: unknown }>("registry")?.list));
    requireThat(s.expires > this.now() || receiptRecovery, "pair_expired");
    if (value.operation === "server") {
      exact(b, ["setup_hash", "server_id", "signature"]);
      requireThat(b.setup_hash === await digest(C(s)) && typeof b.server_id === "string" && /^[A-Za-z0-9_-]{1,80}$/.test(b.server_id));
      if (s.provider === "manual") requireThat(b.server_id === `manual-${s.operation_id}`);
      hexField(b.setup_hash, 32); hexField(b.signature, 64);
      const server = { setup_hash: b.setup_hash, server_id: b.server_id as string, signature: b.signature };
      await verify(s.device.sign_key, "boot-server", { setup_hash: server.setup_hash, server_id: server.server_id }, server.signature);
      await this.authority?.requireBoot(route);
      this.store.transaction(() => { const r = this.current(route); requireThat(!r.server || canonical(r.server) === canonical(b), "pair_used"); r.server = server; this.save(r); });
      return { type: "server_bound" };
    }
    if (value.operation === "announce") {
      exact(b, ["connector", "envelope", "candidate_token"]); hexField(b.candidate_token, 32);
      requireThat(await digest(unhex(b.candidate_token)) === route.candidate_hash, "unauthenticated", 401);
      checkDevice(b.connector); requireThat(!b.connector.admin);
      const connector = b.connector, envelope = await this.envelope(b.envelope, connector, s.device, s.binding);
      const candidate = { connector, envelope }, hash = await digest(C(candidate));
      await this.authority?.requireBoot(route);
      this.store.transaction(() => {
        const r = this.current(route); requireThat(!r.selected || r.connector?.id === connector.id, "pair_used");
        requireThat(!this.store.get(`boot:rejected:${hash}`), "candidate_rejected");
        const key = `boot:candidate:${connector.id}`, old = this.store.get(key);
        if (old) { requireThat(canonical(old) === canonical(candidate), "idempotency_conflict"); return; }
        requireThat(this.store.scan("boot:candidate:", 9).length < 8, "quota_exceeded", 429);
        this.store.put(key, candidate, s.expires);
      });
      return { type: "announced" };
    }
    if (value.operation === "reject") {
      exact(b, ["candidate_hash", "signature"]); hexField(b.candidate_hash, 32); hexField(b.signature, 64);
      await verify(s.device.sign_key, "boot-reject", { candidate_hash: b.candidate_hash }, b.signature);
      const rows = this.store.scan<{ connector: Device; envelope: Envelope }>("boot:candidate:", 8);
      let matched: typeof rows[number] | undefined;
      for (const row of rows) if (await digest(C(row.value)) === b.candidate_hash) matched = row;
      await this.authority?.requireBoot(route);
      this.store.transaction(() => {
        const r = this.current(route); requireThat(!r.selected, "pair_used");
        const rejected = `boot:rejected:${b.candidate_hash}`;
        if (this.store.get(rejected)) return;
        const current = matched && this.store.get(matched.key);
        requireThat(matched && current && canonical(current) === canonical(matched.value), "candidate_rejected");
        requireThat(this.store.scan("boot:rejected:", 65).length < 64, "quota_exceeded", 429);
        this.store.delete(matched.key); this.store.put(rejected, true, s.expires);
      });
      return { type: "rejected" };
    }
    if (value.operation === "poll") {
      exact(b, ["endpoint", "expires", "signature"]); hexField(b.endpoint, 16);
      const candidate = this.store.get<{ connector: Device }>(`boot:candidate:${b.endpoint}`);
      const key = b.endpoint === s.device.id ? s.device.sign_key : candidate?.connector.sign_key;
      // A VM can fetch its signed phone challenge before announcing, using its
      // self-signed endpoint descriptor in the separate challenge request.
      uint(b.expires); hexField(b.signature, 64);
      const now = this.now();
      // Poll expiry is peer-issued, with an implicit one-minute lifetime.
      requireThat(key && Number.isSafeInteger(b.expires) && b.expires > now && b.expires <= now + 60000 + PEER_CLOCK_SKEW_TOLERANCE_MS, "unauthenticated", 401);
      await verify(key, "boot-poll", { endpoint: b.endpoint, expires: b.expires }, b.signature);
      await this.beforePollResponse?.();
      await this.authority?.requireBoot(route);
      const current = this.store.get<Route>("boot:route");
      const canRecover = current?.receipt || current?.selected && this.store.get<{ list?: unknown }>("registry")?.list;
      const fresh = this.current(route, !!canRecover);
      requireThat(b.expires > this.now() && (b.endpoint === s.device.id ||
        this.store.get<{ connector: Device }>(`boot:candidate:${b.endpoint}`)?.connector.sign_key === key), "unauthenticated", 401);
      if (b.endpoint === s.device.id) return { type: "boot_state", candidates: this.store.scan("boot:candidate:", 8).map(r => r.value), receipt: fresh.receipt ?? null };
      return { type: "boot_state", server: fresh.server ?? null, commit: fresh.connector?.id === b.endpoint ? fresh.commit ?? null : null };
    }
    if (value.operation === "challenge") {
      exact(b, ["connector", "signature"]); checkDevice(b.connector);
      hexField(b.signature, 64);
      await verify(b.connector.sign_key, "boot-challenge", { connector: b.connector, setup_hash: await digest(C(s)) }, b.signature);
      await this.authority?.requireBoot(route);
      const fresh = this.current(route);
      return { type: "boot_challenge", setup: s, setup_signature: fresh.setup_signature, server: fresh.server ?? null };
    }
    if (value.operation === "select") {
      exact(b, ["connector", "transcript_hash", "envelope", "signature"]); checkDevice(b.connector); hexField(b.transcript_hash, 32);
      hexField(b.signature, 64);
      const connector = b.connector, transcriptHash = b.transcript_hash;
      const body = { connector, transcript_hash: transcriptHash, envelope: b.envelope };
      await verify(s.device.sign_key, "boot-select", body, b.signature);
      const envelope = await this.envelope(b.envelope, s.device, connector, s.binding);
      await this.authority?.requireBoot(route);
      this.store.transaction(() => {
        const r = this.current(route);
        requireThat(!r.selected || r.selected === transcriptHash && canonical(r.commit) === canonical(envelope), "pair_used");
        requireThat(this.store.get(`boot:candidate:${connector.id}`), "unauthenticated", 401);
        if (!r.selected) {
          requireThat(!this.store.get("registry"), "pair_used");
          // The provisional expiry is the signed setup's, which the boot window bounds (not the 10-minute pairing code).
          // Guest provisioning has no accountId key; exact shape validation
          // distinguishes an absent property from one set to undefined.
          new Mailbox(this.store, this.now).provision({ binding: s.binding, connector, expires: s.expires, ...r.account === undefined ? {} : { accountId: r.account } }, BOOT_PAIRING_WINDOW_MS);
        }
        r.selected = transcriptHash; r.connector = connector; r.commit = envelope; this.save(r);
      });
      return { type: "selected" };
    }
    if (value.operation === "result") {
      exact(b, ["envelope"]); requireThat(route.connector && route.selected, "pair_used");
      const envelope = await this.envelope(b.envelope, route.connector, s.device, s.binding);
      // Only a registered owner-signed genesis unlocks the result route.
      const list = new Mailbox(this.store, this.now).currentList(); requireThat(list, "pair_used"); checkList(list);
      requireThat(list.body.owner_key === s.owner_key && canonical(list.body.devices) === canonical([s.device]) && canonical(list.body.connector) === canonical(route.connector), "untrusted_signer");
      await this.authority?.requireBoot(route);
      this.store.transaction(() => { const r = this.current(route, true); requireThat(!r.receipt || canonical(r.receipt) === canonical(b.envelope), "idempotency_conflict"); r.receipt = envelope; this.save(r); });
      return { type: "completed" };
    }
    if (value.operation === "cancel") {
      exact(b, ["signature"]); hexField(b.signature, 64); await verify(s.device.sign_key, "boot-cancel", { pair_id: s.pair_id }, b.signature);
      await this.authority?.requireBoot(route);
      this.store.transaction(() => { const r = this.current(route); requireThat(!r.receipt, "pair_used"); r.cancelled = true; if (this.store.get("registry")) new Mailbox(this.store, this.now).deleteBinding(); delete r.commit; this.save(r); for (const row of this.store.scan("boot:candidate:", 8)) this.store.delete(row.key); });
      return { type: "cancelled" };
    }
    requireThat(false, "downgrade_refused");
  }
  private current(old: Route, receipt = false): Route {
    const r = this.store.get<Route>("boot:route"); requireThat(r && !r.cancelled && !this.store.get("deleted") && canonical(r.setup) === canonical(old.setup) && (receipt || r.setup.expires > this.now()), "pair_used"); return r;
  }
  private save(r: Route): void {
    // An exact selection retry must not restore the pending TTL after genesis.
    const registered = this.store.get<{ list?: unknown }>("registry")?.list;
    this.store.put("boot:route", r, r.receipt || registered ? undefined : r.setup.expires + BOOT_ROUTE_CLEANUP_GRACE_MS);
  }
  private async envelope(value: unknown, sender: Device, target: Device, binding: string): Promise<Envelope> {
    exact(value, ["header", "wraps", "ciphertext", "signature"]);
    const e = value as unknown as Envelope;
    const h = e.header;
    exact(h, ["v", "mode", "binding", "epoch", "sender", "seq", "id", "time", "notify_class", "bucket", "nonce", "recipients"]);
    requireThat(C(e).length <= 150000 && h.v === 1 && h.mode === "e2e_v1" && h.binding === binding && h.epoch === 1 && h.seq === 1 && h.sender === sender.id && h.notify_class === "silent" && [1024, 2048, 4096, 8192, 16384, 32768, 65536].includes(h.bucket) && canonical(h.recipients) === canonical([{ id: target.id, key_id: target.key_id }]), "invalid_shape");
    hexField(h.id, 16); hexField(h.nonce, 12); requireThat(Number.isSafeInteger(h.time) && h.time >= 0);
    requireThat(Array.isArray(e.wraps) && e.wraps.length === 1); exact(e.wraps[0], ["id", "enc", "ct"]);
    requireThat(e.wraps[0]!.id === target.id); hexField(e.wraps[0]!.enc, 32); hexField(e.wraps[0]!.ct, 48); hexField(e.ciphertext, h.bucket + 16);
    const { signature, ...unsigned } = e; await verify(sender.sign_key, "envelope", unsigned, signature); return e;
  }
}
