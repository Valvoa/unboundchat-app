// SPDX-License-Identifier: MIT
import type { MailboxAccountAuthority } from "./account-authority";
import type { MailboxStorage } from "./storage";
import { checkProvisioning, endpointKey, registry, type AuthProvider, type Provisioning, type Session } from "./auth";
import { C, DAY, RETENTION, ZERO, MailboxError, canonical, checkEnvelope, checkList, digest, exact, hex, hexField, members, randomHex, recipients, requireThat, uint, unhex, verify, type AuthFrame, type BlobProof, type Device, type Envelope, type RecoveryHint, type SignedList } from "./wire";
import { CloudBindingPlan, CLOUD_FREE_BYTES, cloudLog } from "../grants/cloud-plan";
import { parseWebPushTarget } from "../webpush-endpoint";
import type { CloudBudget } from "../grants/cloud-budget";
export interface MailboxWake { v: 1; binding: string; device: string; epoch: number; cursor: number }
export type MailboxPushTarget = { provider: "fcm"; fid: string } | { provider: "apns"; token: string; environment: "sandbox" | "production"; topic: string } | { provider: "unifiedpush"; token: string };
export interface WakeJob { payload: MailboxWake; due: number; expires: number; notify: "answer" | "attention"; attempt: number }
/** Raised only after a validated publish reaches the durable stream fence. */
export class PublishStreamConflict extends MailboxError {
  constructor(readonly id: string, readonly hash: string) { super("idempotency_conflict", 409); }
}
interface Stored { type: "stored"; id: string; hash: string; expires: number }
interface Receipt { epoch: number; seq: number; hash: string; stored: Stored; created?: number; expires?: number; counted?: true; drain?: boolean }
interface FileReceipt { created?: number; expires: number; counted: true }
interface ReceiptMigration { phase: number; after: string; started: number }
interface MembershipCleanup { hash: string; after: string; done: boolean }
interface Delivery { envelope: string; seq: number; expires: number }
interface RecordEnvelope { envelope: Envelope; remaining: string[]; bytes: number; expires: number; created?: number; drain?: boolean }
interface Reservation { file_id: string; uploader: string; epoch: number; chunks: number; recipients: string[]; expires: number; created?: number; uploaded?: number }
interface Usage { bytes: number; envelopes: number; receipts: number; reserved: number; files: number; fileReceipts: number }
const numberKey = (n: number) => String(n).padStart(16, "0");
const deliveryPrefix = (endpoint: string, epoch: number, sender: string) => `delivery:${endpoint}:${numberKey(epoch)}:${sender}:`;
const streamKey = (epoch: number, sender: string) => `stream:${numberKey(epoch)}:${sender}`;
const usageDefault = (): Usage => ({ bytes: 0, envelopes: 0, receipts: 0, reserved: 0, files: 0, fileReceipts: 0 });
export const IDLE_BINDING_REAP_MS = 90 * DAY;
const PHONE_ACTIVITY_COALESCE_MS = 3600000;
// Ciphertext hides ACKs. A refused write may use a bounded per-sender drain
// reserve: ordinary `drain: true` records charged to `drain-usage:<sender>`,
// outside the shared pool. Three routes qualify, all on that one counter:
// - `reply`: a recipient with live ordinary incoming work sends silent replies
//   (32 envelopes / 1 MiB). A non-admin's silent writes alone cannot unlock it.
// - `admin_request`: a device the owner-signed list marks admin sends silent
//   envelopes to the connector alone, with no backing, so it can still start a
//   revoke while another device pins the pool (same 32 / 1 MiB).
// - `admin_reply`: while any admin → connector envelope is undrained (a request,
//   chat or ACK alike), the connector writes any notify class, so its ordered
//   stream reaches the plan behind queued events (128 / 2 MiB in total). With no
//   admin envelope waiting it falls back to `reply` and its 32 / 1 MiB.
// Bounded because each cap is fixed per sender and only erase, fetch prune,
// membership reclaim, expiry or `deleteBinding` lowers envelopes and bytes.
// Drain receipts refill only when they expire. A device that never erases pins
// its copies for the history window (7 days free, 365 days paid) or until a
// revoke reclaims them.
// The admin routes open when this mailbox refuses (its envelope or receipt cap,
// or its byte cap, the binding plan's byte limit included), and also when the
// account's storage budget refuses: the shared-pool fallback then retries the
// write against the same reserve. Either way the reserve's own caps above stay
// hard, so one binding goes past the account budget by at most those caps.
// Route sizes are provisional — frozen after measurement.
interface DrainUsage { envelopes: number; bytes: number; receipts: number }
type DrainRoute = "admin_reply" | "reply" | "admin_request";
interface DrainLimit { envelopes: number; bytes: number; route: DrainRoute }
const DRAIN_ENVELOPES = 32, DRAIN_BYTES = 1048576, DRAIN_RECEIPTS = 4096;
const ADMIN_REPLY_ENVELOPES = 128, ADMIN_REPLY_BYTES = 2097152;
/** An account-budget refusal also unlocks the admin routes, within their own
 * caps. Revisit if it proves a problem. */
const ADMIN_RESERVE_ALLOWS_ACCOUNT_OVERFLOW = true;
const ADMIN_SCAN_PAGE = 64;
const UPLOAD_SLOTS = 128, PAID_ARCHIVE_FILES = 100000;

/** Portable admission/store-and-forward state. No content keys or plaintext hooks. */
export class Mailbox {
  readonly plan: CloudBindingPlan;
  /** Fixed per instance. Production never passes the option; only a test
   * sets it, to prove both sides of this choice. */
  private readonly adminReserveAllowsAccountOverflow: boolean;
  constructor(readonly storage: MailboxStorage, private readonly now: () => number = Date.now, plan?: CloudBindingPlan, private readonly budget?: () => CloudBudget, options: { adminReserveAllowsAccountOverflow?: boolean } = {}, private readonly authority?: MailboxAccountAuthority) {
    this.plan = plan ?? new CloudBindingPlan(storage, now);
    this.adminReserveAllowsAccountOverflow = options.adminReserveAllowsAccountOverflow ?? ADMIN_RESERVE_ALLOWS_ACCOUNT_OVERFLOW;
  }
  /** The shared-pool fallback's preflight. Today's `reply` rule unless the
   * admin routes may pass an account refusal; the commit rechecks either way. */
  drainEligible(value: unknown): boolean {
    return this.drainLimit(value, this.adminReserveAllowsAccountOverflow) !== null;
  }
  /** The largest cap that qualifies: `admin_reply` is tried before `reply`. */
  private drainLimit(value: unknown, admin: boolean): DrainLimit | null {
    const envelope = value as Partial<Envelope> | null;
    const h = envelope?.header, list = this.currentList();
    if (!h || !list || h.epoch !== list.body.epoch || C(value).length > 600000) return null;
    const connector = list.body.connector.id;
    if (admin && h.sender === connector && this.adminInboundPending(list)) return { envelopes: ADMIN_REPLY_ENVELOPES, bytes: ADMIN_REPLY_BYTES, route: "admin_reply" };
    if (h.notify_class !== "silent") return null;
    if (this.replyBacked(h, list)) return { envelopes: DRAIN_ENVELOPES, bytes: DRAIN_BYTES, route: "reply" };
    // The wire already forces app envelopes to be silent and connector-only
    // (`checkEnvelope`); this route's safety depends on both, so check again.
    // The unchecked preflight may see any shape: refuse it, never throw.
    const only = Array.isArray(h.recipients) && h.recipients.length === 1 ? h.recipients[0] as { id?: unknown } | null : null;
    if (admin && list.body.devices.some(d => d.id === h.sender && d.admin) && only?.id === connector) {
      return { envelopes: DRAIN_ENVELOPES, bytes: DRAIN_BYTES, route: "admin_request" };
    }
    return null;
  }
  private replyBacked(h: Envelope["header"], list: SignedList): boolean {
    return members(list).some(sender => {
      if (sender.id === h.sender || !recipients(list, sender.id).some(d => d.id === h.sender)) return false;
      const rows = this.storage.scan<Delivery>(deliveryPrefix(h.sender, h.epoch, sender.id), 4096 + DRAIN_ENVELOPES);
      return rows.some(row => {
        const record = this.storage.get<RecordEnvelope>(row.value.envelope);
        // Reserved replies cannot recursively mint reserve for another writer.
        return record && !record.drain && record.remaining.includes(h.sender) &&
          this.plan.retainedExpiry(record.created ?? record.expires - RETENTION, record.expires) > this.now();
      });
    });
  }
  /** Any live admin → connector envelope, reserved ones included: an admin's
   * own route needs no backing, so excluding them would close the reply.
   * Runs only after the pool refused; pages stop at the first live row. */
  private adminInboundPending(list: SignedList): boolean {
    const connector = list.body.connector.id;
    return list.body.devices.some(device => {
      if (!device.admin) return false;
      const prefix = deliveryPrefix(connector, list.body.epoch, device.id);
      for (let after = "", read = 0; read < 4096 + DRAIN_ENVELOPES;) {
        const rows = this.storage.scan<Delivery>(prefix, Math.min(ADMIN_SCAN_PAGE, 4096 + DRAIN_ENVELOPES - read), after);
        for (const row of rows) {
          const record = this.storage.get<RecordEnvelope>(row.value.envelope);
          if (record && record.remaining.includes(connector) &&
            this.plan.retainedExpiry(record.created ?? record.expires - RETENTION, record.expires) > this.now()) return true;
        }
        if (rows.length < ADMIN_SCAN_PAGE) return false;
        read += rows.length; after = rows.at(-1)!.key;
      }
      return false;
    });
  }
  private quota(reason: string, count: number, code = "quota_exceeded", route?: DrainRoute): never {
    cloudLog("mailbox_write", "blocked", { errorType: "MailboxError", errorCode: code, reason, count, ...(route ? { route } : {}) });
    throw new MailboxError(code, 429);
  }
  // Shared plan credit accounts for ordinary storage. The fixed per-member
  // drain reserve is independent, so a full pool cannot prevent its release.
  storedBytes(): number { const u = this.usage(); return u.bytes + u.reserved; }
  /** Missing legacy clocks start when observed, never at an inferred past date. */
  idleDeadline(): number | null {
    const current = this.storage.get<import("./auth").Registry>("registry");
    if (this.storage.get("deleted") || !current?.list) return null;
    let last = this.storage.get<number>("last_phone_activity");
    if (last === undefined) {
      last = this.now(); this.storage.put("last_phone_activity", last);
      console.log(JSON.stringify({ code: "mailbox_phone_activity_initialized", count: 1 }));
    }
    return last + IDLE_BINDING_REAP_MS;
  }
  idleDue(): boolean { const at = this.idleDeadline(); return at !== null && at <= this.now(); }
  /** Call only for authenticated peer work, never session inspection by alarms. */
  phoneActivity(session: Session): void {
    const current = registry(this.storage);
    if (!current.list?.body.devices.some(d => d.id === session.endpoint)) return;
    const last = this.storage.get<number>("last_phone_activity");
    // Persist an upper bound for the coalesced hour. A crash/hibernation after
    // a skipped write must never shorten the promised 90 days of inactivity.
    if (last === undefined || this.now() >= last) {
      this.storage.put("last_phone_activity", this.now() + PHONE_ACTIVITY_COALESCE_MS);
      console.log(JSON.stringify({ code: "mailbox_phone_activity_updated", count: 1 }));
    }
  }
  cloudIdentity(): { binding: string; owner: string } {
    const current = registry(this.storage);
    return { binding: current.provisional.binding, owner: current.provisional.accountId ?? this.storage.get<string>("cloud:owner:v1") ?? current.list?.body.owner_key ?? current.provisional.connector.sign_key };
  }
  async registrationDevices(value: unknown): Promise<string[]> {
    checkList(value);
    await verify(value.body.owner_key, "device-list", { body: value.body, signer: value.signer }, value.signature);
    const before = registry(this.storage);
    if (before.list) requireThat(before.list.body.owner_key === value.body.owner_key, "untrusted_signer");
    this.storage.put("cloud:owner:v1", value.body.owner_key);
    return value.body.devices.map(d => d.id);
  }
  provision(input: Provisioning, windowMs?: number): void {
    checkProvisioning(input, this.now(), windowMs);
    this.storage.transaction(() => {
      const old = this.storage.get("registry"); requireThat(!this.storage.get("deleted") && !old, "downgrade_refused", 409);
      this.storage.put("registry", { provisional: input });
      this.storage.put("receipt-retention:v1", { phase: 3, after: "", started: this.now() } satisfies ReceiptMigration);
      this.storage.put("upload-slots:v1", { after: "", done: true });
    });
  }
  currentList(): SignedList | undefined { return registry(this.storage).list; }
  private usage(): Usage { return this.storage.get<Usage>("usage") ?? usageDefault(); }
  async authenticate(frame: AuthFrame, connection: string, origin: string, provider: AuthProvider): Promise<Session> {
    requireThat(frame.challenge.origin === origin, "unauthenticated", 401);
    const principal = await provider.verify(frame, this.now());
    const current = registry(this.storage);
    requireThat(await provider.authorize(principal, current.list ? "fetch" : "register", current.provisional.binding), "forbidden", 403);
    const { accountProof, ...identity } = principal;
    const signKey = endpointKey(current, principal.endpoint, this.now());
    // Keep the new session invisible until SQL orders issuance against Auth
    // revocation. An admitted socket checks liveness again before using it.
    const pinned = await this.authority?.admit(current, principal.endpoint, signKey, accountProof);
    const keyOnly = accountProof !== undefined && pinned === false;
    const session: Session = { ...identity, subject: keyOnly ? identity.endpoint : identity.subject,
      id: randomHex(32), connection, origin, epoch: current.list?.body.epoch ?? 0,
      listHash: current.hash ?? ZERO, provider: keyOnly ? "device-key" : frame.provider };

    return this.storage.transaction(() => {
      const latest = registry(this.storage);
      requireThat(latest.hash === current.hash && endpointKey(latest, principal.endpoint, this.now()) === signKey, "stale_epoch");
      requireThat(frame.challenge.expires > this.now() && session.expires > this.now(), "unauthenticated", 401);
      requireThat(this.storage.scan("session:", 65).length < 64, "quota_exceeded", 429);
      this.storage.put(`session:${session.id}`, session, session.expires); this.phoneActivity(session); return session;
    });
  }
  session(id: string, app = true): Session {
    hexField(id, 32); const session = this.storage.get<Session>(`session:${id}`), current = registry(this.storage);
    requireThat(session && session.expires > this.now() && session.binding === current.provisional.binding && session.listHash === (current.hash ?? ZERO), "unauthenticated", 401);
    endpointKey(current, session.endpoint, this.now()); requireThat(!app || current.list, "forbidden", 403); return session;
  }
  close(id: string): void {
    this.storage.transaction(() => {
      const session = this.storage.get<Session>(`session:${id}`);
      if (session?.id === id) this.authority?.retainHistoricalSession(session);
      this.storage.delete(`session:${id}`);
    });
  }
  private fence(id: string, hash: string): Session {
    const session = this.session(id); requireThat(session.listHash === hash, "stale_epoch"); return session;
  }
  async register(id: string, value: unknown): Promise<{ type: "registered" }> {
    const session = this.session(id, false), before = registry(this.storage);
    requireThat(session.endpoint === before.provisional.connector.id, "forbidden", 403);
    checkList(value); const list = value;
    const hash = await digest(C(list));
    if (hash === before.hash) return { type: "registered" };
    requireThat(list.body.binding === before.provisional.binding, "forbidden", 403);
    if (!before.list) {
      const boot = this.storage.get<{ setup: { owner_key: string; device: Device }; connector?: Device; selected?: string; cancelled?: boolean }>("boot:route");
      if (boot) requireThat(!boot.cancelled && boot.selected &&
        list.body.owner_key === boot.setup.owner_key &&
        canonical(list.body.devices) === canonical([boot.setup.device]) &&
        canonical(list.body.connector) === canonical(boot.connector), "untrusted_signer");
      requireThat(list.body.epoch === 1 && list.body.previous === ZERO && canonical(list.body.connector) === canonical(before.provisional.connector), "list_rollback");
    } else {
      const previous = before.list.body;
      requireThat(list.body.owner_key === previous.owner_key, "untrusted_signer");
      requireThat(list.body.epoch === previous.epoch + 1 && list.body.previous === before.hash, "list_rollback");
      requireThat(list.body.connector.id === previous.connector.id && list.body.connector.sign_key === previous.connector.sign_key, "untrusted_signer");
      for (const old of members(before.list)) {
        const next = members(list).find(d => d.id === old.id);
        if (next) {
          requireThat(next.sign_key === old.sign_key, "untrusted_signer");
          requireThat(next.key_id !== old.key_id && next.enc_key !== old.enc_key, "rotation_required");
        }
      }
    }
    await verify(list.body.owner_key, "device-list", { body: list.body, signer: list.signer }, list.signature);
    if (list.body.devices.length > this.plan.limits().devices && list.body.devices.length > (before.list?.body.devices.length ?? 0)) this.plan.check("cloud_device_quota_exceeded", list.body.devices.length);
    const commit = async () => {
      this.session(id, false);
      requireThat(registry(this.storage).hash === before.hash, "revision_conflict", 409);
      if (this.budget) await this.budget().devices(list.body.devices.map(d => d.id), before.list?.body.devices.map(d => d.id));
      if (!before.list) await this.authority?.finalizeGenesis(before, session.endpoint, list.body.owner_key);
      else if (this.authority) await this.authority.requireCurrent(before, session.endpoint);
    this.storage.transaction(() => {
      this.session(id, false); const current = registry(this.storage);
      requireThat(current.hash === before.hash, "revision_conflict", 409);
      requireThat(list.body.epoch <= 4096, "quota_exceeded", 429);
      for (const d of members(list)) {
        requireThat(!this.storage.get(`retired:${d.id}`), "untrusted_signer");
        // A removed identity/key cannot be recycled to evade stream receipts.
        if (!before.list || !members(before.list).some(old => old.id === d.id)) {
          requireThat(!this.storage.get(`signing:${d.sign_key}`), "untrusted_signer");
          this.storage.put(`signing:${d.sign_key}`, d.id);
        }
        requireThat(!this.storage.get(`encryption:${d.enc_key}`) && !this.storage.get(`keyid:${d.key_id}`), "rotation_required");
        this.storage.put(`encryption:${d.enc_key}`, true); this.storage.put(`keyid:${d.key_id}`, true);
      }
      if (before.list) for (const old of members(before.list)) {
        if (!members(list).some(d => d.id === old.id)) {
          this.storage.put(`retired:${old.id}`, true); this.storage.delete(`target:${old.id}`); this.storage.delete(`target-rate:${old.id}`);
          cloudLog("mailbox_push_cleared", "ok", { reason: "device_revoked" });
        }
      }
      // A committed boot genesis may outlive its setup window before the
      // connector republishes its sealed receipt after a crash.
      const bootRoute = this.storage.get("boot:route");
      if (bootRoute) this.storage.put("boot:route", bootRoute);
      const sessions = this.storage.scan<Session>("session:", 64);
      for (const { key, value } of sessions) {
        if (key === `session:${value.id}`) this.authority?.retainHistoricalSession(value);
      }
      this.storage.put("registry", { ...current, list, hash });
      this.idleDeadline();
      this.storage.put(`list:${numberKey(list.body.epoch)}`, list);
      // Sessions (including pending blob proofs) are invalid on every list change.
      for (const row of sessions) this.storage.delete(row.key);
      for (const row of this.storage.scan("wake:", 32)) this.storage.delete(row.key);
    });
    };
    if (this.budget) await this.budget().deviceMutation(commit); else await commit();
    this.reclaimRemovedDeliveries();
    return { type: "registered" };
  }
  lists(id: string, after: number, limit: number): { type: "list_batch"; lists: SignedList[]; more: boolean } {
    this.session(id); uint(after); uint(limit, 1); requireThat(limit <= 32);
    const rows = this.storage.scan<SignedList>("list:", limit + 1, `list:${numberKey(after)}`);
    const output: SignedList[] = []; let bytes = 0;
    for (const row of rows.slice(0, limit)) { const n = C(row.value).length; if (bytes + n > 1_048_000) break; output.push(row.value); bytes += n; }
    return { type: "list_batch", lists: output, more: rows.length > output.length };
  }
  async publish(id: string, value: unknown): Promise<Stored> {
    return (await this.publishWithStatus(id, value)).stored;
  }
  /** Insertion status comes from the receipt transaction, never a racy preflight. */
  async publishWithStatus(id: string, value: unknown, forceDrain = false): Promise<{ stored: Stored; inserted: boolean; sender: string; recipients: string[] }> {
    const session = this.session(id), list = this.currentList()!;
    const envelope = await checkEnvelope(value, list, session.endpoint), hash = await digest(C(envelope)), h = envelope.header;
    // Reclamation commits even if allocation is still refused at the quota.
    this.reclaimRemovedDeliveries();
    // Commit migration progress independently of a refused/rolled-back write.
    const ready = this.storage.transaction(() => this.migrateReceiptRetention());
    if (this.authority) await this.authority.requireCurrent(registry(this.storage), session.endpoint);
    return this.storage.transaction(() => {
      this.fence(id, session.listHash);
      const receiptKey = `receipt:${h.sender}:${h.id}`, known = this.storage.get<Receipt>(receiptKey);
      if (known && this.receiptExpiry(known, receiptKey) > this.now()) {
        requireThat(known.epoch === h.epoch && known.seq === h.seq && known.hash === hash, "idempotency_conflict", 409);
        return { stored: known.stored, inserted: false, sender: h.sender, recipients: [] };
      }
      const stream = streamKey(h.epoch, h.sender), through = this.storage.get<number>(stream) ?? 0;
      if (h.seq <= through) throw new PublishStreamConflict(h.id, hash);
      requireThat(h.seq === through + 1, "sequence_gap", 409);
      this.requireReceiptMigration(ready);
      const bytes = C(envelope).length, usage = this.usage();
      const reason = usage.bytes + usage.reserved + bytes > (this.plan.enforcement === "on" ? this.plan.limits().bytes : CLOUD_FREE_BYTES) ? "bytes" :
        usage.envelopes >= 4096 ? "envelopes" : usage.receipts >= 100000 ? "receipts" : null;
      // Admin routes open on this mailbox's own refusal, and on an account
      // refusal (`forceDrain`) only while the switch allows it; otherwise that
      // keeps today's `reply` rule even when the pool is full too.
      const admin = forceDrain ? this.adminReserveAllowsAccountOverflow : reason !== null;
      const limit = forceDrain || reason !== null ? this.drainLimit(envelope, admin) : null, drain = limit !== null;
      // A shared-pool fallback must recheck eligibility after async admission;
      // a concurrent durable erase may have removed its last backing delivery.
      if (forceDrain && !drain) this.quota("drain_backlog", 0, this.plan.enforcement === "on" ? "cloud_storage_quota_exceeded" : "quota_exceeded");
      if (limit) {
        const key = `drain-usage:${h.sender}`, used = this.storage.get<DrainUsage>(key) ?? { envelopes: 0, bytes: 0, receipts: 0 };
        if (used.envelopes >= limit.envelopes) this.quota("drain_envelopes", used.envelopes, "mailbox_drain_limit", limit.route);
        if (used.bytes + bytes > limit.bytes) this.quota("drain_bytes", used.bytes + bytes, "mailbox_drain_limit", limit.route);
        if (used.receipts >= DRAIN_RECEIPTS) this.quota("drain_receipts", used.receipts, "mailbox_drain_limit", limit.route);
        this.storage.put(key, { envelopes: used.envelopes + 1, bytes: used.bytes + bytes, receipts: used.receipts + 1 });
        cloudLog("mailbox_drain", "ok", { reason: reason ?? "shared_storage", route: limit.route, count: used.envelopes + 1, bytes });
      } else if (reason) {
        if (reason === "bytes" && this.plan.enforcement === "on") this.plan.check("cloud_storage_quota_exceeded", usage.bytes + usage.reserved + bytes);
        this.quota(reason, reason === "bytes" ? usage.bytes + usage.reserved : reason === "envelopes" ? usage.envelopes : usage.receipts);
      }
      const created = this.now(), expires = this.plan.historyExpiry(created), stored: Stored = { type: "stored", id: h.id, hash, expires };
      const key = `envelope:${h.sender}:${h.id}`;
      this.storage.put(key, { envelope, remaining: h.recipients.map(d => d.id), bytes, expires, created, ...(drain ? { drain: true } : {}) } satisfies RecordEnvelope, expires);
      for (const target of h.recipients) this.storage.put(`${deliveryPrefix(target.id, h.epoch, h.sender)}${numberKey(h.seq)}`, { envelope: key, seq: h.seq, expires } satisfies Delivery, expires);
      this.storage.put(receiptKey, { epoch: h.epoch, seq: h.seq, hash, stored, created, expires, counted: true, ...(drain ? { drain: true } : {}) } satisfies Receipt, expires);
      this.storage.put(stream, h.seq);
      if (!drain) {
        this.storage.put("usage", { ...usage, bytes: usage.bytes + bytes, envelopes: usage.envelopes + 1, receipts: usage.receipts + 1 });
        this.budget?.().assertGrowth(usage.bytes + usage.reserved);
      }
      if (h.notify_class !== "silent") {
        for (const target of h.recipients) {
          const key = `wake:${target.id}`, old = this.storage.get<WakeJob>(key), attention = h.notify_class === "attention" || old?.notify === "attention";
          this.storage.put(key, { payload: { v: 1, binding: h.binding, device: target.id, epoch: h.epoch, cursor: h.seq }, due: attention ? Math.min(old?.due ?? this.now(), this.now()) : (old?.due ?? this.now() + 6000), expires: this.now() + DAY, notify: attention ? "attention" : "answer", attempt: 0 } satisfies WakeJob, this.now() + DAY);
        }
      }
      return { stored, inserted: true, sender: h.sender, recipients: h.recipients.map(d => d.id) };
    });
  }
  fetch(id: string, epoch: number, sender: string, after: number, limit: number): { type: "batch"; envelopes: Envelope[]; more: boolean } {
    const session = this.session(id); uint(epoch, 1); hexField(sender, 16); uint(after); uint(limit, 1); requireThat(limit <= 100);
    // Pagination is not durable receipt. Current members keep their copies
    // until explicit Erase or retention expiry, including after a restart.
    const prefix = deliveryPrefix(session.endpoint, epoch, sender), rows = this.storage.scan<Delivery>(prefix, limit + 1, prefix + numberKey(after));
    const envelopes: Envelope[] = []; let bytes = 0, consumed = 0;
    for (const row of rows.slice(0, limit)) {
      const record = this.storage.get<RecordEnvelope>(row.value.envelope);
      if (record && this.plan.retainedExpiry(record.created ?? record.expires - RETENTION, record.expires) > this.now()) {
        const length = C(record.envelope).length; if (bytes + length > 1_048_000) break;
        envelopes.push(record.envelope); bytes += length;
      }
      else this.storage.transaction(() => this.removeDelivery(row.key, row.value, session.endpoint));
      consumed++;
    }
    const pruned = consumed - envelopes.length;
    if (pruned) cloudLog("mailbox_fetch_prune", "ok", { count: pruned });
    return { type: "batch", envelopes, more: rows.length > consumed };
  }
  erase(id: string, epoch: number, sender: string, through: number): { type: "erased" } {
    const session = this.session(id); uint(epoch, 1); hexField(sender, 16); uint(through);
    const list = this.storage.get<SignedList>(`list:${numberKey(epoch)}`); requireThat(list && recipients(list, sender).some(d => d.id === session.endpoint), "forbidden", 403);
    const key = `erase:${session.endpoint}:${numberKey(epoch)}:${sender}`, old = this.storage.get<number>(key) ?? 0;
    requireThat(through >= old && through <= (this.storage.get<number>(streamKey(epoch, sender)) ?? 0), "replay_rejected");
    this.storage.transaction(() => {
      const prefix = deliveryPrefix(session.endpoint, epoch, sender);
      // Expired delivery indexes can outnumber the live envelope quota. Page
      // through them too before committing a cursor that promises deletion.
      let more = true;
      while (more) {
        const rows = this.storage.scan<Delivery>(prefix, 4096 + DRAIN_ENVELOPES);
        for (const row of rows) {
          if (row.value.seq > through) break;
          this.removeDelivery(row.key, row.value, session.endpoint);
        }
        more = rows.length === 4096 + DRAIN_ENVELOPES && rows.at(-1)!.value.seq < through;
      }
      this.storage.put(key, through);
    }); return { type: "erased" };
  }
  /** The delivery, remaining set and usage must change in one transaction. */
  private removeDelivery(key: string, delivery: Delivery, endpoint: string): boolean {
    this.storage.delete(key);
    const record = this.storage.get<RecordEnvelope>(delivery.envelope);
    if (!record || !record.remaining.includes(endpoint)) return false;
    record.remaining = record.remaining.filter(d => d !== endpoint);
    if (record.remaining.length === 0) { this.removeEnvelope(delivery.envelope, record); return true; }
    this.storage.put(delivery.envelope, record, record.expires);
    return false;
  }
  /** One bounded pass per list, including a one-time repair of legacy state.
   * New publications only target current members, so they cannot add stale
   * deliveries behind the cursor. A new list hash restarts the pass to catch
   * newly removed endpoints, even if their keys precede the saved cursor.
   * There is no recount or allocation gate; existing quota checks still apply.
   */
  reclaimRemovedDeliveries(): number {
    return this.storage.transaction(() => {
      const current = this.storage.get<import("./auth").Registry>("registry");
      if (!current?.list || !current.hash || this.storage.get("deleted")) return 0;
      const saved = this.storage.get<MembershipCleanup>("membership-cleanup:v1");
      const state: MembershipCleanup = saved?.hash === current.hash ? saved : { hash: current.hash, after: "", done: false };
      if (state.done) return 0;
      if (state !== saved) cloudLog("mailbox_membership_cleanup", "started");
      const active = new Set(members(current.list).map(d => d.id));
      const rows = this.storage.scan<Delivery>("delivery:", 128, state.after);
      let droppedDeliveries = 0, releasedEnvelopes = 0;
      for (const row of rows) {
        const endpoint = row.key.split(":")[1]!;
        if (active.has(endpoint)) continue;
        if (this.removeDelivery(row.key, row.value, endpoint)) releasedEnvelopes++;
        droppedDeliveries++;
      }
      state.after = rows.at(-1)?.key ?? state.after;
      state.done = rows.length < 128;
      this.storage.put("membership-cleanup:v1", state);
      cloudLog("mailbox_membership_cleanup", state.done ? "ok" : "progress", { count: rows.length, droppedDeliveries, releasedEnvelopes });
      return rows.length;
    });
  }
  /** Old epochs cannot authenticate blob access. Drain chunks before releasing
   * reservation credit, so repeated rotations cannot admit uncharged storage.
   * Keep file-ID receipts. Current writes cannot add stale work behind a cursor.
   */
  reclaimOldFiles(): number {
    try {
      return this.storage.transaction(() => {
        const current = this.storage.get<import("./auth").Registry>("registry");
        if (!current?.list || !current.hash || this.storage.get("deleted")) return 0;
        const saved = this.storage.get<MembershipCleanup & { phase: number }>("file-cleanup:v1");
        const state = saved?.hash === current.hash ? saved : { hash: current.hash, phase: 0, after: "", done: false };
        if (state.done) return 0;
        // Legacy file receipts borrow their creation/expiry clocks from the
        // reservation during recount. Preserve that evidence until copied.
        if (state.phase === 1 && this.storage.get<ReceiptMigration>("receipt-retention:v1")?.phase !== 3) {
          cloudLog("mailbox_file_cleanup", "deferred", { reason: "receipt_migration", count: 0 });
          return 0;
        }
        if (state !== saved) cloudLog("mailbox_file_cleanup", "started");
        const rows = this.storage.scan<Reservation | string>(state.phase === 0 ? "blob:" : "reservation:", 128, state.after);
        let releasedFiles = 0, droppedChunks = 0;
        for (const row of rows) {
          if (state.phase === 1) {
            const reservation = row.value as Reservation;
            if (reservation.epoch === current.list.body.epoch) continue;
            const usage = this.usage();
            this.storage.put("usage", { ...usage, files: usage.files - 1, reserved: usage.reserved - reservation.chunks * 65552 });
            this.storage.delete(row.key); this.storage.delete(`upload:${reservation.file_id}`); releasedFiles++;
          } else {
            const reservation = this.storage.get<Reservation>(`reservation:${row.key.split(":")[1]}`);
            if (!reservation || reservation.epoch !== current.list.body.epoch) { this.storage.delete(row.key); droppedChunks++; }
          }
        }
        state.after = rows.at(-1)?.key ?? state.after;
        if (rows.length < 128) { state.phase++; state.after = ""; state.done = state.phase === 2; }
        this.storage.put("file-cleanup:v1", state);
        cloudLog("mailbox_file_cleanup", state.done ? "ok" : "progress", { count: rows.length, releasedFiles, droppedChunks });
        return rows.length;
      });
    } catch (error) {
      cloudLog("mailbox_file_cleanup", "failed", { errorType: "StorageError", errorCode: "temporarily_unavailable" });
      throw error;
    }
  }
  retireExpiredBoot(): void {
    const current = this.storage.get<import("./auth").Registry>("registry");
    const retirement = this.storage.get<{ expires: number }>("boot:retirement");
    const route = this.storage.get<{ setup: { expires: number } }>("boot:route");
    const expires = retirement?.expires ?? route?.setup.expires ?? current?.provisional.expires;
    if (!this.storage.get("deleted") && !current?.list && expires !== undefined && expires <= this.now()) {
      this.deleteBinding(); cloudLog("mailbox_boot_retirement", "started", { count: 1 });
    }
  }
  private removeEnvelope(key: string, record: RecordEnvelope): void {
    this.storage.delete(key);
    if (record.drain) {
      const key = `drain-usage:${record.envelope.header.sender}`, used = this.storage.get<DrainUsage>(key)!;
      this.storage.put(key, { ...used, envelopes: used.envelopes - 1, bytes: used.bytes - record.bytes });
    } else {
      const usage = this.usage();
      this.storage.put("usage", { ...usage, bytes: usage.bytes - record.bytes, envelopes: usage.envelopes - 1 });
    }
  }
  /** Legacy reservations were capped at 128. Conservatively hold a slot for
   * each recent one until its original one-day upload window ends. Persist the
   * bounded cursor so eviction cannot skip old admissions or restart a lease.
   * Missing legacy creation clocks receive at most one day from observation.
   */
  private migrateUploadSlots(): boolean {
    if (!this.storage.get<import("./auth").Registry>("registry")?.list) return true;
    const state = this.storage.get<{ after: string; done: boolean }>("upload-slots:v1") ?? { after: "", done: false };
    if (state.done) return true;
    const rows = this.storage.scan<Reservation>("reservation:", 128, state.after);
    for (const row of rows) {
      const r = row.value, until = Math.min(r.expires, (r.created ?? this.now()) + DAY);
      if (until > this.now() && r.uploaded !== r.chunks) this.storage.put(`upload:${r.file_id}`, until, until);
    }
    state.after = rows.at(-1)?.key ?? state.after; state.done = rows.length < 128;
    this.storage.put("upload-slots:v1", state);
    cloudLog("mailbox_upload_migration", state.done ? "ok" : "progress", { count: rows.length });
    return state.done;
  }
  private admitUpload(file: string, expires: number): void {
    if ((this.storage.get<number>(`upload:${file}`) ?? 0) > this.now()) return;
    const slots = this.storage.scan<number>("upload:", UPLOAD_SLOTS);
    let active = 0;
    for (const row of slots) {
      if (row.value <= this.now()) this.storage.delete(row.key);
      else active++;
    }
    if (active >= UPLOAD_SLOTS) this.quota("upload_slots", active);
    const until = Math.min(expires, this.now() + DAY);
    this.storage.put(`upload:${file}`, until, until);
    cloudLog("mailbox_upload", "started", { count: 1 });
  }
  private requireUploadMigration(ready: boolean): void {
    if (ready) return;
    cloudLog("mailbox_upload_migration", "blocked", { errorType: "MailboxError", errorCode: "temporarily_unavailable" });
    throw new MailboxError("temporarily_unavailable", 503);
  }
  reserve(id: string, file: string, chunks: number, targets: string[]): { type: "blob_reserved" } {
    const session = this.session(id), list = this.currentList()!; hexField(file, 16); uint(chunks, 1); requireThat(chunks <= 1600);
    requireThat(canonical(targets) === canonical(recipients(list, session.endpoint).map(d => d.id)), "recipient_mismatch");
    const ready = this.storage.transaction(() => this.migrateReceiptRetention());
    const uploadsReady = this.storage.transaction(() => this.migrateUploadSlots());
    this.storage.transaction(() => {
      const key = `reservation:${file}`, old = this.storage.get<Reservation>(key);
      if (old) {
        requireThat(this.plan.retainedExpiry(old.created ?? old.expires - DAY, old.expires) > this.now() && old.uploader === session.endpoint && old.epoch === session.epoch && old.chunks === chunks && canonical(old.recipients) === canonical(targets), "idempotency_conflict", 409); return;
      }
      requireThat(!this.storage.get(`file:${file}`), "idempotency_conflict", 409);
      this.requireReceiptMigration(ready);
      const usage = this.usage();
      if (usage.bytes + usage.reserved + chunks * 65552 > this.plan.limits().bytes) this.plan.check("cloud_storage_quota_exceeded", usage.bytes + usage.reserved + chunks * 65552);
      if (this.plan.enforcement !== "on") requireThat(usage.bytes + usage.reserved + chunks * 65552 <= CLOUD_FREE_BYTES, "quota_exceeded", 429);
      this.requireUploadMigration(uploadsReady);
      const archiveLimit = this.plan.enforcement === "on" && this.plan.limits().paid ? PAID_ARCHIVE_FILES : 128;
      if (usage.files >= archiveLimit || usage.fileReceipts >= PAID_ARCHIVE_FILES) this.quota("archive_files", usage.files);
      this.admitUpload(file, this.plan.historyExpiry(this.now(), DAY));
      const created = this.now(), expires = this.plan.historyExpiry(created, DAY);
      this.storage.put(key, { file_id: file, uploader: session.endpoint, epoch: session.epoch, chunks, recipients: targets, expires, created, uploaded: 0 } satisfies Reservation, expires);
      this.storage.put(`file:${file}`, { created, expires, counted: true } satisfies FileReceipt, expires);
      this.storage.put("usage", { ...usage, reserved: usage.reserved + chunks * 65552, files: usage.files + 1, fileReceipts: usage.fileReceipts + 1 });
      this.budget?.().assertGrowth(usage.bytes + usage.reserved);
    }); return { type: "blob_reserved" };
  }
  async blob(proof: BlobProof, method: string, origin: string, binding: string, file: string, index: number, bytes?: Uint8Array): Promise<Uint8Array | null> {
    exact(proof, ["body", "signature"]); exact(proof.body, ["v", "session", "origin", "binding", "endpoint", "epoch", "method", "file_id", "index", "digest", "nonce", "expires"]);
    const b = proof.body; hexField(b.session, 32); hexField(b.endpoint, 16); hexField(b.file_id, 16); hexField(b.digest, 32); hexField(b.nonce, 32); uint(b.epoch, 1); uint(b.index); uint(b.expires);
    const session = this.session(b.session), now = this.now();
    requireThat(b.v === 1 && b.method === method && b.origin === origin && b.binding === binding && b.endpoint === session.endpoint && b.epoch === session.epoch && b.file_id === file && b.index === index && index < 1600 && b.expires > now && b.expires <= now + 60000 && b.expires <= session.expires && origin === session.origin, "forbidden", 403);
    requireThat(method === "PUT" ? bytes?.length === 65552 && b.digest === await digest(bytes) : method === "GET" && b.digest === ZERO && !bytes, "invalid_envelope");
    await verify(endpointKey(registry(this.storage), session.endpoint, this.now()), "blob-auth", b, proof.signature);
    // Check after proof validation and write-budget admission. The authority
    // RPC orders this authorization against revocation, then storage is fenced
    // synchronously against session and roster changes.
    if (this.authority) await this.authority.requireCurrent(registry(this.storage), session.endpoint);
    this.fence(session.id, session.listHash);
    requireThat(b.expires > this.now(), "unauthenticated", 401);
    const uploadsReady = method === "PUT" ? this.storage.transaction(() => this.migrateUploadSlots()) : true;
    const result = this.storage.transaction(() => {
      this.fence(session.id, session.listHash);
      requireThat(b.expires > this.now(), "unauthenticated", 401);
      const reservation = this.storage.get<Reservation>(`reservation:${file}`);
      requireThat(reservation && this.plan.retainedExpiry(reservation.created ?? reservation.expires - DAY, reservation.expires) > this.now() && reservation.epoch === session.epoch && index < reservation.chunks, "forbidden", 403);
      const devices = this.currentList()!.body.devices;
      // App uploads are echoed with their encrypted manifest to the owner's
      // devices. Their immutable reservation still names only the connector.
      const ownerUpload = devices.some(d => d.id === reservation.uploader) && devices.some(d => d.id === session.endpoint);
      requireThat(method === "PUT" ? reservation.uploader === session.endpoint : reservation.recipients.includes(session.endpoint) || ownerUpload, "forbidden", 403);
      const nonce = `nonce:${session.id}:${b.nonce}`;
      requireThat(!this.storage.get(nonce), "replay_rejected");
      requireThat(this.storage.scan(`nonce:${session.id}:`, 4097).length < 4096, "quota_exceeded", 429);
      this.storage.put(nonce, true, session.expires);
      const key = `blob:${file}:${numberKey(index)}`, old = this.storage.get<string>(key);
      if (method === "GET") return old ? unhex(old) : { code: "not_found", status: 404 };
      const encoded = hex(bytes!); if (old !== undefined && old !== encoded) return { code: "idempotency_conflict", status: 409 };
      if (old === undefined) {
        this.requireUploadMigration(uploadsReady);
        this.admitUpload(file, reservation.expires);
        // Old reservations lack a chunk count. Count once on their first new
        // chunk, bounded by the protocol's immutable 1600-chunk file limit.
        const uploaded = (reservation.uploaded ?? this.storage.scan(`blob:${file}:`, reservation.chunks).length) + 1;
        this.storage.put(`reservation:${file}`, { ...reservation, uploaded }, reservation.expires);
        if (uploaded === reservation.chunks) {
          this.storage.delete(`upload:${file}`);
          cloudLog("mailbox_upload", "ok", { count: uploaded });
        }
      }
      this.storage.put(key, encoded, reservation.expires); return null;
    });
    if (result && !(result instanceof Uint8Array)) throw new MailboxError(result.code, result.status);
    return result;
  }
  async recovery(id: string, value: unknown): Promise<RecoveryHint> {
    const session = this.session(id), list = this.currentList()!;
    requireThat(session.endpoint === list.body.connector.id, "forbidden", 403);
    exact(value, ["body", "signature"]); exact(value.body, ["v", "binding", "epoch", "list_hash", "sender", "id", "code"]);
    const b = value.body; hexField(b.sender, 16); hexField(b.id, 16);
    requireThat(C(value).length <= 1024, "limit_exceeded");
    requireThat(b.v === 1 && b.binding === session.binding && b.epoch === session.epoch && b.list_hash === session.listHash && b.code === "stream_reset_required" && members(list).some(d => d.id === b.sender));
    await verify(list.body.connector.sign_key, "recovery", b, value.signature as string);
    this.fence(id, session.listHash); return value as unknown as RecoveryHint;
  }
  /** Session scope supplies the device: clients cannot name another target. */
  setPushTarget(sessionId: string, value: unknown): void {
    const session = this.session(sessionId);
    requireThat(session.provider === "device-key" && this.currentList()!.body.devices.some(d => d.id === session.endpoint), "forbidden", 403);
    requireThat(C(value).length <= 12288, "limit_exceeded");
    if (value !== null) {
      requireThat(value && typeof value === "object" && !Array.isArray(value));
      const target = value as Record<string, unknown>;
      if (target.provider === "fcm") {
        exact(target, ["provider", "fid"]); requireThat(typeof target.fid === "string" && /^[cdef][A-Za-z0-9_-]{21}$/.test(target.fid));
      } else if (target.provider === "unifiedpush") {
        exact(target, ["provider", "token"]);
        requireThat(typeof target.token === "string" && target.token.length <= 8192);
        try { parseWebPushTarget(target.token); }
        catch (error) { throw new MailboxError("invalid_shape"); }
      } else {
        exact(target, ["provider", "token", "environment", "topic"]);
        requireThat(target.provider === "apns" && typeof target.environment === "string" && ["sandbox", "production"].includes(target.environment));
        requireThat(typeof target.token === "string" && /^[0-9a-f]{16,4096}$/.test(target.token) && target.token.length % 2 === 0);
        requireThat(typeof target.topic === "string" && /^[A-Za-z0-9][A-Za-z0-9.-]{0,254}$/.test(target.topic));
      }
    }
    this.storage.transaction(() => {
      const key = `target:${session.endpoint}`, rateKey = `target-rate:${session.endpoint}`;
      if (canonical(this.storage.get(key) ?? null) === canonical(value)) return;
      const now = this.now(), old = this.storage.get<{ until: number; count: number }>(rateKey);
      const rate = old && old.until > now ? old : { until: now + 60000, count: 0 };
      requireThat(rate.count < 10, "rate_limited", 429);
      this.storage.put(rateKey, { ...rate, count: rate.count + 1 }, rate.until);
      if (value === null) this.storage.delete(key);
      else this.storage.put(key, value);
    });
  }
  pushTarget(endpoint: string): MailboxPushTarget | undefined { return this.storage.get(`target:${endpoint}`); }
  dropPushTarget(endpoint: string, expected: MailboxPushTarget): void {
    if (canonical(this.pushTarget(endpoint) ?? null) === canonical(expected)) this.storage.delete(`target:${endpoint}`);
  }
  dueWakes(): { key: string; job: WakeJob; payload: MailboxWake }[] {
    if (this.storage.get("deleted")) return [];
    return this.storage.scan<WakeJob>("wake:", 32).filter(row => row.value.due <= this.now() && row.value.expires > this.now()).map(row => ({ key: row.key, job: row.value, payload: row.value.payload }));
  }
  settleWake(key: string, job: WakeJob, delivered: boolean, notBefore = 0, quota = false): void {
    const current = this.storage.get<WakeJob>(key); if (canonical(current ?? null) !== canonical(job)) return;
    if (delivered) this.storage.delete(key);
    else this.storage.put(key, { ...job, attempt: job.attempt + 1, due: Math.max(notBefore, this.now() + Math.min(300000, (quota ? 60000 : 1000) * 2 ** Math.min(8, job.attempt))) }, job.expires);
  }
  /** Owner/operator deletion removes authority now; bounded alarms drain bytes. */
  deleteBinding(): void {
    this.storage.transaction(() => {
      this.storage.put("deleted", true);
      // At most 32 enrolled devices; credentials must not await a byte sweep.
      for (const row of this.storage.scan("target:", 32)) this.storage.delete(row.key);
      for (const row of this.storage.scan("target-rate:", 32)) this.storage.delete(row.key);
      cloudLog("mailbox_push_cleared", "ok", { reason: "binding_deleted" });
    });
  }
  private receiptExpiry(receipt: Receipt, key: string): number {
    const expires = receipt.expires ?? receipt.stored.expires;
    // An erased legacy envelope has lost its creation clock. Its original
    // stored deadline is authoritative; guessing an age could extend it.
    const proposed = receipt.created === undefined ? expires : this.plan.retainedExpiry(receipt.created, expires);
    const parent = this.storage.get<RecordEnvelope>(key.replace(/^receipt:/, "envelope:"));
    const parentExpiry = parent ? this.plan.retainedExpiry(parent.created ?? parent.expires - RETENTION, parent.expires) : 0;
    return Math.max(proposed, parentExpiry > this.now() ? parentExpiry : 0);
  }
  private requireReceiptMigration(ready: boolean): void {
    if (ready) return;
    cloudLog("mailbox_receipt_migration", "blocked", { errorType: "MailboxError", errorCode: "temporarily_unavailable" });
    throw new MailboxError("temporarily_unavailable", 503);
  }
  /** Recount once, without trusting lifetime counters or scanning unbounded pages.
   * New allocations wait for the recount; reads and exact live retries work.
   * Per-entry counted bits let alarms release scanned rows exactly once while
   * unscanned legacy rows expire. Cursor and increments commit atomically.
   */
  private migrateReceiptRetention(): boolean {
    if (!this.storage.get<import("./auth").Registry>("registry")?.list) return true;
    let state = this.storage.get<ReceiptMigration>("receipt-retention:v1");
    if (state?.phase === 3) return true;
    if (!state) {
      state = { phase: 0, after: "", started: this.now() };
      const usage = this.usage();
      this.storage.put("usage", { ...usage, receipts: 0, fileReceipts: 0 });
      cloudLog("mailbox_receipt_migration", "started");
    }
    let remaining = 128;
    while (state.phase < 3 && remaining > 0) {
      const prefix = ["drain-usage:", "receipt:", "file:"][state.phase]!;
      const rows = this.storage.scan<DrainUsage | Receipt | FileReceipt | true>(prefix, remaining, state.after);
      for (const row of rows) {
        if (state.phase === 0) {
          this.storage.put(row.key, { ...row.value as DrainUsage, receipts: 0 });
        } else if (state.phase === 1) {
          const receipt = row.value as Receipt;
          const envelope = this.storage.get<RecordEnvelope>(row.key.replace(/^receipt:/, "envelope:"));
          const value: Receipt = { ...receipt, created: receipt.created ?? envelope?.created, counted: true,
            // Old erased drain receipts have no remaining ownership evidence.
            // Conservatively charge them to ordinary live receipt capacity.
            ...(envelope?.drain ? { drain: true } : {}) };
          const expires = this.receiptExpiry(value, row.key);
          if (expires <= this.now()) this.storage.delete(row.key);
          else {
            this.storage.put(row.key, { ...value, expires }, expires);
            if (value.drain) {
              const key = `drain-usage:${row.key.split(":")[1]}`, used = this.storage.get<DrainUsage>(key)!;
              this.storage.put(key, { ...used, receipts: used.receipts + 1 });
            } else {
              const usage = this.usage(); this.storage.put("usage", { ...usage, receipts: usage.receipts + 1 });
            }
          }
        } else {
          const reservation = this.storage.get<Reservation>(row.key.replace(/^file:/, "reservation:"));
          // A legacy boolean without its reservation has lost its clock. Give
          // it one reservation window from migration start, never per retry.
          const value: FileReceipt = row.value === true
            ? { created: reservation?.created, expires: reservation?.expires ?? state.started + DAY, counted: true }
            : row.value as FileReceipt;
          const expires = this.fileReceiptExpiry(row.key, value);
          if (expires <= this.now()) this.storage.delete(row.key);
          else {
            this.storage.put(row.key, { ...value, expires }, expires);
            const usage = this.usage(); this.storage.put("usage", { ...usage, fileReceipts: usage.fileReceipts + 1 });
          }
        }
      }
      state.after = rows.at(-1)?.key ?? state.after;
      if (rows.length < remaining) { state.phase++; state.after = ""; }
      remaining -= rows.length;
    }
    this.storage.put("receipt-retention:v1", state);
    cloudLog("mailbox_receipt_migration", state.phase === 3 ? "ok" : "progress", { count: 128 - remaining, phase: state.phase, receipts: this.usage().receipts, fileReceipts: this.usage().fileReceipts });
    return state.phase === 3;
  }
  private fileReceiptExpiry(key: string, receipt: FileReceipt, deleting = new Set<string>()): number {
    const expires = receipt.created === undefined ? receipt.expires : this.plan.retainedExpiry(receipt.created, receipt.expires);
    if (expires > this.now()) return expires;
    const file = key.slice("file:".length), reservation = `reservation:${file}`;
    // A policy reconciliation can shorten the reservation before its blob
    // pages run. Do not recycle a file ID over old chunks still on disk.
    if ((!deleting.has(reservation) && this.storage.get(reservation)) || this.storage.scan(`blob:${file}:`, 1).length) return this.now() + 60000;
    return expires;
  }
  private removeReceipt(key: string, receipt: Receipt): void {
    if (receipt.counted) {
      if (receipt.drain) {
        const usageKey = `drain-usage:${key.split(":")[1]}`, used = this.storage.get<DrainUsage>(usageKey)!;
        this.storage.put(usageKey, { ...used, receipts: used.receipts - 1 });
      } else {
        const usage = this.usage(); this.storage.put("usage", { ...usage, receipts: usage.receipts - 1 });
      }
    }
    this.storage.delete(key);
  }
  private reconcileHistory(): void {
    if (!this.storage.get("registry") || this.plan.enforcement === "off") return;
    const key = this.plan.enforcement === "shadow" ? "cloud:shadow-history:v1" : "cloud:history:v1";
    const policy = this.plan.retentionState();
    const saved = this.storage.get<{ policy: string; prefix: number; after: string }>(key);
    const state = saved?.policy === policy ? saved : { policy, prefix: 0, after: "" };
    const prefix = ["envelope:", "reservation:", "delivery:", "blob:", "receipt:", "file:"][state.prefix];
    if (!prefix) return;
    const rows = this.storage.scan<RecordEnvelope | Reservation | Delivery | Receipt | FileReceipt | string>(prefix, 128, state.after);
    for (const row of rows) {
      let expires: number | undefined;
      if (prefix === "envelope:" || prefix === "reservation:") {
        const value = row.value as RecordEnvelope | Reservation;
        expires = this.plan.retainedExpiry(value.created ?? value.expires - (prefix === "envelope:" ? RETENTION : DAY), value.expires);
        if (this.plan.enforcement === "on") this.storage.put(row.key, { ...value, expires }, expires);
      } else if (prefix === "receipt:" || prefix === "file:") {
        const value = row.value as Receipt | FileReceipt;
        // Unmigrated permanent rows are owned by the bounded recount.
        if (!value.counted) continue;
        expires = prefix === "receipt:" ? this.receiptExpiry(value as Receipt, row.key) : this.fileReceiptExpiry(row.key, value as FileReceipt);
        if (this.plan.enforcement === "on") this.storage.put(row.key, { ...value, expires }, expires);
      } else if (this.plan.enforcement === "shadow") continue;
      else if (prefix === "delivery:") {
        const value = row.value as Delivery;
        expires = this.storage.get<RecordEnvelope>(value.envelope)?.expires;
        if (expires !== undefined) this.storage.put(row.key, { ...value, expires }, expires);
        else this.storage.delete(row.key);
      } else {
        const file = row.key.split(":")[1];
        expires = this.storage.get<Reservation>(`reservation:${file}`)?.expires;
        if (expires !== undefined) this.storage.put(row.key, row.value, expires);
        else this.storage.delete(row.key);
      }
    }
    state.after = rows.at(-1)?.key ?? state.after;
    if (rows.length < 128) { state.prefix++; state.after = ""; }
    this.storage.put(key, state);
  }
  sweep(): number {
    this.retireExpiredBoot();
    if (this.storage.get("deleted")) {
      const rows = this.storage.scan("", 129).filter(row => row.key !== "deleted").slice(0, 128);
      this.storage.transaction(() => { for (const row of rows) this.storage.delete(row.key); }); return rows.length;
    }
    this.storage.transaction(() => this.migrateReceiptRetention());
    this.storage.transaction(() => this.migrateUploadSlots());
    this.reclaimRemovedDeliveries();
    this.reclaimOldFiles();
    this.storage.transaction(() => this.reconcileHistory());
    const keys = this.storage.expired(this.now(), 128), deleting = new Set(keys);
    this.storage.transaction(() => {
      let receipts = 0, fileReceipts = 0;
      for (const key of keys) {
        if (key.startsWith("envelope:")) this.removeEnvelope(key, this.storage.get<RecordEnvelope>(key)!);
        else if (key.startsWith("reservation:")) {
          const row = this.storage.get<Reservation>(key)!, usage = this.usage();
          this.storage.put("usage", { ...usage, files: usage.files - 1, reserved: usage.reserved - row.chunks * 65552 }); this.storage.delete(key); this.storage.delete(`upload:${row.file_id}`);
        } else if (key.startsWith("receipt:")) {
          const receipt = this.storage.get<Receipt>(key)!, expires = this.receiptExpiry(receipt, key);
          if (expires > this.now()) this.storage.put(key, { ...receipt, expires }, expires);
          else { this.removeReceipt(key, receipt); receipts++; }
        } else if (key.startsWith("file:")) {
          const receipt = this.storage.get<FileReceipt>(key)!;
          const expires = this.fileReceiptExpiry(key, receipt, deleting);
          if (expires > this.now()) {
            this.storage.put(key, { ...receipt, expires }, expires); continue;
          }
          if (receipt.counted) {
            const usage = this.usage(); this.storage.put("usage", { ...usage, fileReceipts: usage.fileReceipts - 1 });
          }
          this.storage.delete(key); fileReceipts++;
        } else if (key.startsWith("delivery:") || key.startsWith("blob:")) {
          // Reconciliation is paged. A parent extended before its deadline is
          // authoritative even while the child's old expiry index is due.
          const delivery = key.startsWith("delivery:") ? this.storage.get<Delivery>(key) : undefined;
          const parent = delivery ? this.storage.get<RecordEnvelope>(delivery.envelope)
            : this.storage.get<Reservation>(`reservation:${key.split(":")[1]}`);
          if (parent && parent.expires > this.now()) {
            this.storage.put(key, delivery ? { ...delivery, expires: parent.expires } : this.storage.get(key), parent.expires);
          } else this.storage.delete(key);
        } else this.storage.delete(key);
      }
      if (keys.length) cloudLog("mailbox_expiry", "ok", { count: keys.length, receipts, fileReceipts });
    }); return keys.length;
  }
  nextAlarm(deliveryEnabled = true): number | null {
    if (this.storage.get("deleted")) return this.storage.scan("", 2).length > 1 ? this.now() + 1 : null;
    // An unused boot route has no permanent registry. Once its bounded rows
    // drain, only the mode pins outside this store remain; they need no timer.
    if (!this.storage.get("registry") && this.storage.expired(Number.MAX_SAFE_INTEGER, 1).length === 0) return null;
    const current = this.storage.get<import("./auth").Registry>("registry");
    const files = this.storage.get<MembershipCleanup>("file-cleanup:v1");
    if (current?.list && (files?.hash !== current.hash || !files?.done)) return this.now() + 1;
    const cleanup = this.storage.get<MembershipCleanup>("membership-cleanup:v1");
    if (current?.list && (cleanup?.hash !== current.hash || !cleanup?.done)) return this.now() + 1;
    if (this.storage.get<import("./auth").Registry>("registry")?.list && this.storage.get<ReceiptMigration>("receipt-retention:v1")?.phase !== 3) return this.now() + 1;
    if (this.storage.get("registry") && !this.storage.get<{ done: boolean }>("upload-slots:v1")?.done) return this.now() + 1;
    if (this.storage.expired(this.now(), 1).length > 0) return this.now() + 1;
    const wakes = this.storage.scan<WakeJob>("wake:", 32);
    return Math.min(this.now() + 60000, deliveryEnabled ? this.idleDeadline() ?? Infinity : Infinity, ...wakes.map(row => Math.max(this.now() + 1, Math.min(row.value.expires, deliveryEnabled ? row.value.due : Infinity))));
  }
}
