// SPDX-License-Identifier: MIT
import { hash } from "../shared/security";
import type { Database } from "bun:sqlite";
import type { DeviceProfile } from './device-profiles';
import { C, parseCanonical, utf8, hex, unhex, sha, random, cat, aesSeal, aesOpen } from "./crypto";
import { buildEnvelope, newHeader, openEnvelope, verifyList, bytes, integer, recipients, type DeviceList, type Envelope, type Identity, type Header } from "./wire";
/** Called by DeliveryStore's migration entrypoint; does not reset its schema version. */
export function migrateE2E(db: Database): void {
  db.transaction(() => {
    db.exec(`CREATE TABLE IF NOT EXISTS e2e_migrations(version INTEGER PRIMARY KEY);
   CREATE TABLE IF NOT EXISTS e2e_state(binding TEXT NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL, revision INTEGER NOT NULL, sealed BLOB NOT NULL, PRIMARY KEY(binding,kind,id));
   CREATE TABLE IF NOT EXISTS e2e_streams(binding TEXT NOT NULL, epoch INTEGER NOT NULL, sender TEXT NOT NULL, through INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(binding,epoch,sender));
   CREATE TABLE IF NOT EXISTS e2e_envelopes(binding TEXT NOT NULL, epoch INTEGER NOT NULL, sender TEXT NOT NULL, seq INTEGER NOT NULL, id TEXT NOT NULL, hash TEXT NOT NULL, wire BLOB NOT NULL, outgoing INTEGER NOT NULL, PRIMARY KEY(binding,epoch,sender,seq), UNIQUE(binding,sender,id));
   CREATE TABLE IF NOT EXISTS e2e_ids(binding TEXT NOT NULL, sender TEXT NOT NULL, id TEXT NOT NULL, epoch INTEGER NOT NULL, seq INTEGER NOT NULL, hash TEXT NOT NULL, PRIMARY KEY(binding,sender,id));
   CREATE TABLE IF NOT EXISTS e2e_acks(binding TEXT NOT NULL, epoch INTEGER NOT NULL, sender TEXT NOT NULL, recipient TEXT NOT NULL, through INTEGER NOT NULL, PRIMARY KEY(binding,epoch,sender,recipient));
   CREATE TABLE IF NOT EXISTS e2e_reservations(binding TEXT NOT NULL,id TEXT NOT NULL,bytes INTEGER NOT NULL,PRIMARY KEY(binding,id));
   INSERT OR IGNORE INTO e2e_migrations(version) VALUES(1);
   INSERT OR IGNORE INTO e2e_migrations(version) VALUES(2);
   INSERT OR IGNORE INTO e2e_migrations(version) VALUES(3);`);
    if (!db.query("SELECT 1 FROM e2e_migrations WHERE version=4").get()) {
      // Arrival order was not recorded before v4. Preserve the old drain order
      // deterministically; never rewrite the encrypted frame or its AAD.
      db.exec(`CREATE TABLE e2e_hosted_pair_inbox(ordinal INTEGER PRIMARY KEY AUTOINCREMENT,binding TEXT NOT NULL,id TEXT NOT NULL,UNIQUE(binding,id));
        INSERT INTO e2e_hosted_pair_inbox(binding,id) SELECT binding,id FROM e2e_state WHERE kind='hosted_pair_inbox' ORDER BY binding,id;
        INSERT INTO e2e_migrations(version) VALUES(4);`);
    }
    if (!db.query("SELECT 1 FROM e2e_migrations WHERE version=5").get()) {
      // No backfill or ciphertext walk: absent cursors mean zero. Keep the
      // legacy stream shape so older binaries can still write after rollback.
      db.exec(`CREATE TABLE e2e_erased(binding TEXT NOT NULL,epoch INTEGER NOT NULL,sender TEXT NOT NULL,through INTEGER NOT NULL,PRIMARY KEY(binding,epoch,sender));
        INSERT INTO e2e_migrations(version) VALUES(5);`);
    }
    if (!db.query("SELECT 1 FROM e2e_migrations WHERE version=6").get()) {
      // Keep local series references for exactly the lifetime of their seals.
      // The hash joins against retained core members after event compaction.
      db.exec(`CREATE TABLE e2e_multipart_seals(binding TEXT NOT NULL,sender TEXT NOT NULL,envelope_id TEXT NOT NULL,head_hash TEXT NOT NULL,
          PRIMARY KEY(binding,sender,envelope_id,head_hash));
        CREATE INDEX e2e_multipart_seals_heads ON e2e_multipart_seals(binding,head_hash);
        CREATE TRIGGER e2e_multipart_seals_retire AFTER DELETE ON e2e_envelopes WHEN OLD.outgoing=1
          BEGIN DELETE FROM e2e_multipart_seals WHERE binding=OLD.binding AND sender=OLD.sender AND envelope_id=OLD.id; END;
        INSERT INTO e2e_migrations(version) VALUES(6);`);
    }
  }).immediate();
}
const MULTIPART_SEAL_REFERENCE_BYTES = 192;
interface StateRow {
  revision: number;
  sealed: Uint8Array;
}
interface EnvelopeRow {
  seq: number;
  id: string;
  hash: string;
  wire: Uint8Array;
}
export interface EraseProgress {
  epoch: number;
  sender: string;
  through: number;
  erasedThrough: number;
}
export interface DeliveryAck {
  kind: "delivery_ack";
  epoch: number;
  sender: string;
  through: number;
  envelope_id: string;
  envelope_hash: string;
}
export function sequenceDecision(currentEpoch: number, through: number, known: {
  epoch: number;
  seq: number;
  hash: string;
} | null, epoch: number, seq: number, id: string, hash: string, retained = false): "new" | "duplicate" {
  integer(seq, 1);
  bytes(id, 16);
  bytes(hash, 32);
  if (epoch !== currentEpoch)
    throw Error("stale_epoch");
  if (known && (known.epoch !== epoch || known.seq !== seq || known.hash !== hash))
    throw Error("idempotency_conflict");
  if (known && (seq === through || retained))
    return "duplicate";
  if (seq <= through)
    throw Error("replay_rejected");
  if (seq !== through + 1)
    throw Error("sequence_gap");
  return "new";
}
export class E2EStore {
  readonly #key: Uint8Array;
  #compacted = false;
  #transactionDepth = 0;
  #quotaUsage: { bytes: number; changes: number } | undefined;
  #compacting = false;
  #ledgerGeneration = 0;
  /** Cached verification is scoped to this key/store instance. Prefix edits,
   * aborted transactions and commits by another connection invalidate it. */
  ledgerGeneration(): string {
    const external = this.db.query<{ data_version: number }, []>("PRAGMA data_version").get()!.data_version;
    return `${this.#ledgerGeneration}_${external}`;
  }
  constructor(readonly db: Database, key: Uint8Array, readonly quota = 64 * 1024 * 1024) {
    if (key.length !== 32)
      throw Error("invalid_key");
    // Buffer.slice shares storage; the caller erases its input after startup.
    this.#key = Uint8Array.from(key);
    // Arm the lock wait first: `synchronous` reads the schema, so it would
    // otherwise meet another connection's lock with SQLite's zero wait.
    db.exec("PRAGMA busy_timeout=5000;");
    db.exec("PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;");
    migrateE2E(db);
  }
  /** Repair only the historical Buffer-alias key, under one atomic transaction.
   * Unknown keys or corrupt records abort without changing any ciphertext.
   * The disk key must already exist and pass the runtime's owner/mode checks.
   */
  recoverLegacyBufferKey(log: (code: string, count?: number) => void): void {
    log("wrapping_key_recovery_started");
    const legacy = new Uint8Array(32);
    try {
      const recovered = this.transaction(() => {
        let count = 0;
        const rows = this.db.query<StateRow & { binding: string; kind: string; id: string }, []>(
          "SELECT binding,kind,id,revision,sealed FROM e2e_state"
        ).all();
        for (const row of rows) {
          const aad = C({ binding: row.binding, kind: row.kind, id: row.id, revision: row.revision });
          let plain: Uint8Array;
          try { plain = aesOpen(this.#key, row.sealed.slice(0, 12), aad, row.sealed.slice(12)); }
          catch (error) {
            // This fixed historical key is the only recovery candidate. It
            // authenticates the original AAD and GCM tag; no plaintext fallback.
            log("wrapping_key_legacy_check_started");
            plain = aesOpen(legacy, row.sealed.slice(0, 12), aad, row.sealed.slice(12));
            try {
              parseCanonical(plain);
              const nonce = random(12), sealed = cat(nonce, aesSeal(this.#key, nonce, aad, plain));
              this.db.query("UPDATE e2e_state SET sealed=? WHERE binding=? AND kind=? AND id=? AND revision=?")
                .run(sealed, row.binding, row.kind, row.id, row.revision);
              count++;
            } finally { plain.fill(0); }
            continue;
          }
          plain.fill(0);
        }
        return count;
      });
      log(recovered ? "wrapping_key_legacy_recovered" : "wrapping_key_recovery_ok", recovered);
    } catch (error) {
      log("wrapping_key_recovery_failed"); log("wrapping_key_error_type_crypto");
      throw Error("wrapping_key_recovery_failed");
    } finally { legacy.fill(0); }
  }
  transaction<T>(fn: () => T): T {
    const nested = this.#transactionDepth++ > 0;
    const ownsTransaction = !nested && !this.db.inTransaction;
    try { return this.db.transaction(() => {
      // Measure before caller code can delete anything behind a raw savepoint.
      // Never seed a cache inside a transaction owned by the shared connection.
      if (!nested) this.#quotaUsage = ownsTransaction
        ? { bytes: this.quotaBytes(), changes: this.totalChanges() } : undefined;
      return fn();
    }).immediate(); }
    catch (error) { this.#ledgerGeneration++; this.#compacted = false; this.#quotaUsage = undefined; throw error; }
    finally { this.#transactionDepth--; if (!nested) this.#quotaUsage = undefined; }
  }
  destroy(): void { this.#key.fill(0); }
  get<T>(binding: string, kind: string, id = "current"): T | null {
    const row = this.db.query<StateRow, [
      string,
      string,
      string
    ]>("SELECT revision,sealed FROM e2e_state WHERE binding=? AND kind=? AND id=?").get(binding, kind, id);
    if (!row)
      return null;
    const aad = C({ binding, kind, id, revision: row.revision });
    const plain = aesOpen(this.#key, row.sealed.slice(0, 12), aad, row.sealed.slice(12));
    try { return parseCanonical(plain) as T; }
    finally { plain.fill(0); }
  }
  put(binding: string, kind: string, id: string, value: unknown): void {
    if (kind === "hosted_pair_inbox") {
      this.transaction(() => {
        const old = this.get(binding, kind, id);
        if (old !== null) {
          if (this.fingerprint(old) !== this.fingerprint(value)) throw Error("idempotency_conflict");
          return;
        }
        const count = this.db.query<{ n: number }, [string]>("SELECT COUNT(*) AS n FROM e2e_hosted_pair_inbox WHERE binding=?").get(binding)!.n;
        if (count >= 128) throw Error("limit_exceeded");
        this.writeState(binding, kind, id, value);
        // AUTOINCREMENT never reuses a drained ordinal, including after reopen.
        this.db.query("INSERT INTO e2e_hosted_pair_inbox(binding,id) VALUES(?,?)").run(binding, id);
      });
      return;
    }
    if (kind === "inbox" && ["complete", "rejected"].includes((value as any)?.state)) {
      this.transaction(() => {
        const row = value as any;
        const receipt = this.db.query<{ hash: string }, [string, number, string, number]>("SELECT hash FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq=? AND outgoing=0").get(binding, row.epoch, row.sender, row.seq) ?? row.receipt;
        this.db.query("DELETE FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq=? AND outgoing=0").run(binding, row.epoch, row.sender, row.seq);
        // Only deliberate compaction retains an exact receipt. Lifetime identity
        // tombstones alone must not authorize replay of expired ciphertext.
        this.writeState(binding, kind, id, { sender: row.sender, epoch: row.epoch, seq: row.seq, state: row.state, payload: { kind: row.payload.kind }, ...(receipt ? { receipt } : {}), ...(row.code ? { code: row.code } : {}) });
      });
      return;
    }
    this.writeState(binding, kind, id, value);
  }
  private writeState(binding: string, kind: string, id: string, value: unknown): void {
    this.ensureCompacted();
    const revision = ((this.db.query("SELECT revision FROM e2e_state WHERE binding=? AND kind=? AND id=?").get(binding, kind, id) as {
      revision: number;
    } | null)?.revision ?? 0) + 1;
    if (kind === "ledger_record" && revision > 1) this.#ledgerGeneration++;
    integer(revision, 1);
    const encoded = C(value);
    try {
      if (encoded.length > 1048576)
        throw Error("limit_exceeded");
      const nonce = random(12), sealed = cat(nonce, aesSeal(this.#key, nonce, C({ binding, kind, id, revision }), encoded));
      const previous = this.db.query<{ n: number }, [string, string, string]>("SELECT length(sealed) AS n FROM e2e_state WHERE binding=? AND kind=? AND id=?").get(binding, kind, id)?.n ?? 0;
      this.admit(Math.max(0, sealed.length - previous));
      this.quotaMutation(() => this.db.query("INSERT INTO e2e_state VALUES(?,?,?,?,?) ON CONFLICT(binding,kind,id) DO UPDATE SET revision=excluded.revision,sealed=excluded.sealed").run(binding, kind, id, revision, sealed));
    } finally { encoded.fill(0); }
  }
  remove(binding: string, kind: string, id: string): void {
    if (kind === "ledger_record" || kind === "ledger_head") this.#ledgerGeneration++;
    const remove = () => {
      this.quotaMutation(() => this.db.query("DELETE FROM e2e_state WHERE binding=? AND kind=? AND id=?").run(binding, kind, id));
      if (kind === "hosted_pair_inbox") this.db.query("DELETE FROM e2e_hosted_pair_inbox WHERE binding=? AND id=?").run(binding, id);
    };
    if (kind === "hosted_pair_inbox") this.transaction(remove);
    else remove();
  }
  entries<T>(binding: string, kind: string): {
    id: string;
    value: T;
    ordinal?: number;
  }[] {
    if (kind === "hosted_pair_inbox") {
      return this.db.query<{ id: string; ordinal: number }, [string]>(
        "SELECT id,ordinal FROM e2e_hosted_pair_inbox WHERE binding=? ORDER BY ordinal"
      ).all(binding).map(r => ({ id: r.id, value: this.get<T>(binding, kind, r.id)!, ordinal: r.ordinal }));
    }
    return this.db.query<{
      id: string;
    }, [
      string,
      string
    ]>("SELECT id FROM e2e_state WHERE binding=? AND kind=? ORDER BY id").all(binding, kind).map(r => ({ id: r.id, value: this.get<T>(binding, kind, r.id)! }));
  }
  /** Reserve terminal/evidence capacity before accepting fresh pairing work. */
  reserve(binding: string, id: string, bytes: number): void {
    integer(bytes, 1);
    this.admit(bytes);
    this.quotaMutation(() => this.db.query("INSERT INTO e2e_reservations VALUES(?,?,?)").run(binding, id, bytes));
  }
  releaseReserve(binding: string, id: string): void {
    this.db.query("DELETE FROM e2e_reservations WHERE binding=? AND id=?").run(binding, id);
  }
  private ensureCompacted(): void {
    if (!this.#compacted) {
      this.#compacted = true;
      this.compactSettled();
    }
  }
  private totalChanges(): number {
    return this.db.query<{ n: number }, []>("SELECT total_changes() AS n").get()!.n;
  }
  private quotaBytes(): number {
    return this.db.query<{ n: number }, [number]>("SELECT (SELECT COALESCE(SUM(length(sealed)),0) FROM e2e_state)+(SELECT COALESCE(SUM(length(wire)),0) FROM e2e_envelopes)+(SELECT COUNT(*)*192 FROM e2e_ids)+(SELECT COALESCE(SUM(bytes),0) FROM e2e_reservations)+(SELECT COUNT(*)*? FROM e2e_multipart_seals) AS n").get(MULTIPART_SEAL_REFERENCE_BYTES)!.n;
  }
  /** Only known, admitted writes and deletions may preserve the usage bound.
   * Unknown writes disable caching until the next store-owned transaction. */
  private quotaMutation(fn: () => unknown): void {
    const tracked = this.#quotaUsage && this.#quotaUsage.changes === this.totalChanges();
    try { fn(); }
    finally {
      if (tracked && this.#quotaUsage) this.#quotaUsage.changes = this.totalChanges();
      else this.#quotaUsage = undefined;
    }
  }
  admit(bytes: number): void {
    this.ensureCompacted();
    const changes = this.totalChanges();
    if (!this.db.inTransaction || this.#quotaUsage?.changes !== changes) this.#quotaUsage = undefined;
    // The bound only grows, even when pressure forces an exact rescan. A raw
    // ROLLBACK TO can restore deleted/shrunken bytes without changing
    // total_changes(), so a reduced scan must never replace this bound.
    let used = this.#quotaUsage?.bytes ?? this.quotaBytes();
    if (used + bytes > this.quota) used = this.quotaBytes();
    // Preserve retained history during normal delivery. Reclaim settled wires
    // only when needed to admit work, including on a full legacy store.
    if (used + bytes > this.quota && !this.#compacting) {
      this.compactSettled(true);
      used = this.quotaBytes();
    }
    if (used + bytes > this.quota)
      throw Error("storage_overflow");
    if (this.#quotaUsage) this.#quotaUsage.bytes += bytes;
  }
  list(binding: string): DeviceList {
    const list = this.get<DeviceList>(binding, "list");
    if (!list)
      throw Error("not_paired");
    return list;
  }
  /** Display-only records share the encrypted, quota-bounded state store.
   * Migration deliberately creates no enrollment dates for existing members. */
  touchDevice(binding: string, sender: string, now = Date.now()): void {
    this.transaction(() => {
      if (!this.list(binding).body.devices.some(d => d.id === sender)) return;
      const profile = this.get<DeviceProfile>(binding, 'device_profile', sender) ?? {};
      if (profile.last_seen_at !== undefined && now - profile.last_seen_at < 60000) return;
      this.put(binding, 'device_profile', sender, { ...profile, last_seen_at: now });
    });
  }
  deviceProfiles(binding: string): (DeviceProfile & { id: string })[] {
    return this.list(binding).body.devices.map(d => {
      const { added_by, added_at, ...profile } = this.get<DeviceProfile>(binding, 'device_profile', d.id) ?? {};
      // Shipped device_profiles_v1 validators reject unknown keys. Provenance
      // stays private until a separately negotiated compatible reader exists.
      // Older releases also stamped list-observation time as enrollment time;
      // only a locally recorded commit can authenticate this projection.
      return { id: d.id, ...profile, ...(added_by && added_at !== undefined ? { added_at } : {}) };
    });
  }
  assertNotRetired(binding: string, endpoint: string): void {
    if (this.get(binding, "retired_device", endpoint))
      throw Error("untrusted_signer");
    const current = this.get<DeviceList>(binding, "list");
    if (current && ![current.body.connector, ...current.body.devices].some(d => d.id === endpoint)) {
      // Older stores already retain the signed list chain for the binding's
      // lifetime. It supplies tombstones for removals made before this check.
      if (this.entries<DeviceList>(binding, "list_epoch").some(r => [r.value.body.connector, ...r.value.body.devices].some(d => d.id === endpoint)))
        throw Error("untrusted_signer");
    }
  }
  install(list: DeviceList, owner: string): void {
    this.transaction(() => {
      const old = this.get<DeviceList>(list.body.binding, "list");
      if (old && hex(sha(C(old))) === hex(sha(C(list))))
        return;
      verifyList(list, owner, old ?? undefined);
      for (const d of [list.body.connector, ...list.body.devices]) this.assertNotRetired(list.body.binding, d.id);
      if (old) for (const d of old.body.devices) {
        if (!list.body.devices.some(next => next.id === d.id)) {
          this.put(list.body.binding, "retired_device", d.id, true);
          this.remove(list.body.binding, 'device_profile', d.id);
          this.remove(list.body.binding, 'device_profiles_capable', d.id);
        }
      }
      // Signed lists contain no authenticated timestamp. Only the transaction
      // performing a new enrollment can establish its commit time/provenance.
      if (old) this.put(list.body.binding, "list_epoch", String(old.body.epoch), old);
      this.put(list.body.binding, "list_epoch", String(list.body.epoch), list);
      this.put(list.body.binding, "list", "current", list);
    });
  }
  through(binding: string, epoch: number, sender: string): number {
    return (this.db.query("SELECT through FROM e2e_streams WHERE binding=? AND epoch=? AND sender=?").get(binding, epoch, sender) as {
      through: number;
    } | null)?.through ?? 0;
  }
  /** Bounded circular scan, including historical epochs but never our sends. */
  pendingErases(binding: string, self: string, after: Pick<EraseProgress, "epoch" | "sender"> | null, limit = 8): EraseProgress[] {
    integer(limit, 1);
    if (limit > 8) throw Error("limit_exceeded");
    const select = "SELECT s.epoch,s.sender,s.through,COALESCE(e.through,0) AS erasedThrough FROM e2e_streams s LEFT JOIN e2e_erased e USING(binding,epoch,sender) WHERE s.binding=? AND s.sender<>? AND s.through>COALESCE(e.through,0)";
    if (!after) return this.db.query<EraseProgress, [string, string, number]>(`${select} ORDER BY s.epoch,s.sender LIMIT ?`).all(binding, self, limit);
    const rows = this.db.query<EraseProgress, [string, string, number, string, number]>(`${select} AND (s.epoch,s.sender)>(?,?) ORDER BY s.epoch,s.sender LIMIT ?`).all(binding, self, after.epoch, after.sender, limit);
    if (rows.length < limit) rows.push(...this.db.query<EraseProgress, [string, string, number, string, number]>(`${select} AND (s.epoch,s.sender)<=(?,?) ORDER BY s.epoch,s.sender LIMIT ?`).all(binding, self, after.epoch, after.sender, limit - rows.length));
    return rows;
  }
  /** Persist only a confirmed relay receipt, fenced by durable receive progress. */
  erased(binding: string, epoch: number, sender: string, through: number): void {
    integer(through, 1);
    const result = this.db.query("INSERT INTO e2e_erased SELECT binding,epoch,sender,? FROM e2e_streams WHERE binding=? AND epoch=? AND sender=? AND through>=? ON CONFLICT(binding,epoch,sender) DO UPDATE SET through=excluded.through WHERE e2e_erased.through<=excluded.through").run(through, binding, epoch, sender, through);
    if (result.changes !== 1) throw Error("invalid_erase_progress");
  }
  private advance(h: Header, digest: string, wire: Uint8Array, outgoing: boolean, multipartHeads: readonly string[] = []): void {
    this.admit(wire.length + 192 + multipartHeads.length * MULTIPART_SEAL_REFERENCE_BYTES);
    this.quotaMutation(() => {
      this.db.query("INSERT INTO e2e_ids VALUES(?,?,?,?,?,?)").run(h.binding, h.sender, h.id, h.epoch, h.seq, digest);
      this.db.query("INSERT INTO e2e_envelopes VALUES(?,?,?,?,?,?,?,?)").run(h.binding, h.epoch, h.sender, h.seq, h.id, digest, wire, outgoing ? 1 : 0);
      for (const head of multipartHeads) this.db.query("INSERT INTO e2e_multipart_seals VALUES(?,?,?,?)").run(h.binding, h.sender, h.id, hash(head));
      this.db.query("INSERT INTO e2e_streams VALUES(?,?,?,?) ON CONFLICT(binding,epoch,sender) DO UPDATE SET through=excluded.through").run(h.binding, h.epoch, h.sender, h.seq);
    });
  }
  enqueue(binding: string, self: Identity, payload: unknown, notify: Header["notify_class"] = "silent", multipartHeads?: readonly string[]): Envelope {
    return this.transaction(() => {
      const list = this.list(binding), member = [list.body.connector, ...list.body.devices].find(d => d.id === self.device.id);
      if (!member || member.key_id !== self.device.key_id || member.sign_key !== self.device.sign_key || member.enc_key !== self.device.enc_key)
        throw Error("stale_epoch");
      const h = newHeader(list, self.device.id, this.through(binding, list.body.epoch, self.device.id) + 1, payload, notify);
      const e = buildEnvelope(h, payload, list, self.signing), wire = C(e);
      this.advance(h, hex(sha(wire)), wire, true, multipartHeads);
      return e;
    });
  }
  receive(envelope: Envelope, self: Identity, commit?: (payload: any) => void): {
    duplicate: boolean;
    payload: any;
    ack: DeliveryAck;
  } {
    return this.transaction(() => {
      const h = envelope.header, list = this.list(h.binding);
      const member = [list.body.connector, ...list.body.devices].find(d => d.id === self.device.id);
      if (!member || member.key_id !== self.device.key_id)
        throw Error("stale_epoch");
      const wire = C(envelope), digest = hex(sha(wire));
      const known = this.db.query<{
        epoch: number;
        seq: number;
        hash: string;
      }, [
        string,
        string,
        string
      ]>("SELECT epoch,seq,hash FROM e2e_ids WHERE binding=? AND sender=? AND id=?").get(h.binding, h.sender, h.id);
      const ack: DeliveryAck = { kind: "delivery_ack", epoch: h.epoch, sender: h.sender, through: h.seq, envelope_id: h.id, envelope_hash: digest };
      const through = this.through(h.binding, h.epoch, h.sender);
      const retained = !!this.db.query("SELECT 1 FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq=?").get(h.binding, h.epoch, h.sender, h.seq);
      const saved = this.get<any>(h.binding, "inbox", `${h.sender}_${h.id}`);
      if (sequenceDecision(list.body.epoch, through, known, h.epoch, h.seq, h.id, digest, retained || saved?.receipt?.hash === digest) === "duplicate") {
        const latest=this.db.query("SELECT id,hash FROM e2e_ids WHERE binding=? AND epoch=? AND sender=? AND seq=?").get(h.binding,h.epoch,h.sender,through) as {id:string;hash:string}|null;
        if(!latest)throw Error("recovery_blocked");
        return { duplicate: true, payload: saved?.payload ?? { kind: "delivery_ack" }, ack:{...ack,through,envelope_id:latest.id,envelope_hash:latest.hash} };
      }
      const payload = openEnvelope(envelope, self.device.id, self.encryption, list);
      if (payload?.kind === "delivery_ack")
        this.applyAck(h.binding, h.sender, payload);
      else {
        this.put(h.binding, "inbox", `${h.sender}_${h.id}`, { sender: h.sender, epoch: h.epoch, seq: h.seq, payload: payload?.kind === "app_v3" && payload.operation === "agent_credentials_v1"
          ? { kind: "app_v3", operation: "agent_credentials_v1", request_id: payload.request_id, scope: null, body: {}, preview: null } : payload,
          credential: payload?.kind === "app_v3" && payload.operation === "agent_credentials_v1", state: "accepted" });
        commit?.(payload);
      }
      this.advance(h, digest, wire, false);
      if (payload?.kind === "delivery_ack") {
        // ACKs have no application work, but their exact receipt must survive
        // ciphertext reclamation so a later retransmission remains idempotent.
        this.put(h.binding, "inbox", `${h.sender}_${h.id}`, { sender: h.sender, epoch: h.epoch, seq: h.seq, state: "complete", payload: { kind: "delivery_ack" } });
      }
      return { duplicate: false, payload, ack };
    });
  }
  /** Keep credential bodies in the original E2E ciphertext, never local plaintext records. */
  credentialPayload(binding: string, sender: string, epoch: number, seq: number, self: Identity): any {
    const row = this.db.query<{ wire: Uint8Array }, [string, string, number, number]>(
      "SELECT wire FROM e2e_envelopes WHERE binding=? AND sender=? AND epoch=? AND seq=? AND outgoing=0"
    ).get(binding, sender, epoch, seq);
    if (!row) throw Error("credentials_outcome_unknown");
    return openEnvelope(parseCanonical(row.wire), self.device.id, self.encryption, this.list(binding));
  }
  applyAck(binding: string, recipient: string, ack: DeliveryAck): void {
    this.transaction(() => this.recordAck(binding, recipient, ack));
  }
  private recordAck(binding: string, recipient: string, ack: DeliveryAck): void {
    const list = this.list(binding);
    const keys = ["kind", "epoch", "sender", "through", "envelope_id", "envelope_hash"];
    if (Object.keys(ack).sort().join() !== keys.sort().join() || ack.kind !== "delivery_ack")
      throw Error("invalid_ack");
    integer(ack.through, 1);
    bytes(ack.envelope_id, 16);
    bytes(ack.envelope_hash, 32);
    if (ack.epoch !== list.body.epoch)
      throw Error("invalid_ack");
    if (ack.sender === list.body.connector.id ? !list.body.devices.some(d => d.id === recipient) : ack.sender !== recipient && recipient !== list.body.connector.id)
      throw Error("invalid_ack");
    const row = this.db.query<EnvelopeRow, [
      string,
      number,
      string,
      number
    ]>("SELECT seq,id,hash,wire FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq=? AND outgoing=1").get(binding, ack.epoch, ack.sender, ack.through);
    const old = (this.db.query("SELECT through FROM e2e_acks WHERE binding=? AND epoch=? AND sender=? AND recipient=?").get(binding, ack.epoch, ack.sender, recipient) as {
      through: number;
    } | null)?.through ?? 0;
    const proof = this.get<DeliveryAck>(binding, "delivery_ack", `${ack.epoch}_${ack.sender}_${recipient}`);
    const exactProof = proof && this.fingerprint(proof) === this.fingerprint(ack);
    if ((!row && !exactProof) || (row && (row.id !== ack.envelope_id || row.hash !== ack.envelope_hash)) || ack.through < old)
      throw Error("invalid_ack");
    this.db.query("INSERT INTO e2e_acks VALUES(?,?,?,?,?) ON CONFLICT(binding,epoch,sender,recipient) DO UPDATE SET through=excluded.through").run(binding, ack.epoch, ack.sender, recipient, ack.through);
    this.put(binding, "delivery_ack", `${ack.epoch}_${ack.sender}_${recipient}`, ack);
    this.compactOutgoing(binding, list, ack.sender);
  }
  /** `members` is passed only for an older epoch: recipients no longer in the
   * current list can never ACK, so only remaining members hold its rows. */
  private compactOutgoing(binding: string, list: DeviceList, sender: string, members?: ReadonlySet<string>): void {
    const delivered = recipients(list, sender).filter(recipient => !members || members.has(recipient.id)).map(recipient => this.db.query<{ through: number }, [string, number, string, string]>(
      "SELECT through FROM e2e_acks WHERE binding=? AND epoch=? AND sender=? AND recipient=?"
    ).get(binding, list.body.epoch, sender, recipient.id)?.through ?? 0);
    if (!delivered.length && !members) return;
    const through = delivered.length ? Math.min(...delivered) : Number.MAX_SAFE_INTEGER;
    // Every epoch recipient must ACK before transport bytes are released.
    // Sender high-water, lifetime IDs and exact ACK receipts remain intact.
    this.db.query("DELETE FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND outgoing=1 AND seq<=?").run(binding, list.body.epoch, sender, through);
    // Remove reclamation markers written by older credential-only compaction.
    for (const row of this.entries<{ epoch: number; sender: string; seq: number }>(binding, "credentials_reply")) {
      if (row.value.epoch === list.body.epoch && row.value.sender === sender && row.value.seq <= through)
        this.remove(binding, "credentials_reply", row.id);
    }
  }
  private compactSettled(reclaimOutgoing = false): void {
    this.#compacting = true;
    try { this.transaction(() => {
      for (const row of this.db.query<{ binding: string; id: string }, []>("SELECT binding,id FROM e2e_state WHERE kind='inbox'").all()) {
        const value = this.get<any>(row.binding, "inbox", row.id);
        if (["complete", "rejected"].includes(value.state)) this.put(row.binding, "inbox", row.id, value);
      }
      const groups = reclaimOutgoing ? this.db.query<{ binding: string; epoch: number; sender: string }, []>("SELECT DISTINCT binding,epoch,sender FROM e2e_envelopes WHERE outgoing=1").all() : [];
      const proofs: { binding: string; id: string; ack: DeliveryAck }[] = [];
      for (const group of groups) {
        const list = this.get<DeviceList>(group.binding, "list_epoch", String(group.epoch));
        if (!list) continue;
        // Upgrade old cursors to exact evidence before deleting their ciphertext.
        for (const recipient of recipients(list, group.sender)) {
          const row = this.db.query<{ through: number; id: string; hash: string }, [string, number, string, string]>("SELECT a.through,i.id,i.hash FROM e2e_acks a JOIN e2e_ids i ON i.binding=a.binding AND i.epoch=a.epoch AND i.sender=a.sender AND i.seq=a.through WHERE a.binding=? AND a.epoch=? AND a.sender=? AND a.recipient=?").get(group.binding, group.epoch, group.sender, recipient.id);
          if (row) proofs.push({ binding: group.binding, id: `${group.epoch}_${group.sender}_${recipient.id}`, ack: { kind: "delivery_ack", epoch: group.epoch, sender: group.sender, through: row.through, envelope_id: row.id, envelope_hash: row.hash } });
        }
        const current = this.get<DeviceList>(group.binding, "list");
        const members = current && group.epoch < current.body.epoch
          ? new Set([current.body.connector, ...current.body.devices].map(d => d.id)) : undefined;
        this.compactOutgoing(group.binding, list, group.sender, members);
      }
      // ACK envelopes have no inbox work to recover; their lifetime IDs suffice.
      this.db.exec("DELETE FROM e2e_envelopes WHERE outgoing=0 AND NOT EXISTS (SELECT 1 FROM e2e_state s WHERE s.binding=e2e_envelopes.binding AND s.kind='inbox' AND s.id=e2e_envelopes.sender||'_'||e2e_envelopes.id)");
      for (const proof of proofs) this.put(proof.binding, "delivery_ack", proof.id, proof.ack);
    }); } finally { this.#compacting = false; }
  }
  pendingOutgoing(binding: string, sender: string, after = 0): Envelope[] {
    const list = this.list(binding), epoch = list.body.epoch;
    // Stored receipts prove relay admission, never endpoint delivery. Retain
    // every envelope until ALL epoch recipients have verified delivery ACKs.
    // Exact ACK evidence and lifetime IDs survive ciphertext reclamation.
    const delivered = recipients(list, sender).map(recipient =>
      (this.db.query<{ through: number }, [string, number, string, string]>(
        "SELECT through FROM e2e_acks WHERE binding=? AND epoch=? AND sender=? AND recipient=?"
      ).get(binding, epoch, sender, recipient.id)?.through ?? 0));
    if (delivered.length) after = Math.max(after, Math.min(...delivered));
    return this.outgoing(binding, sender, after);
  }
  /** Unsettled transport ciphertext; application results have their own owners. */
  outgoing(binding: string, sender: string, after = 0): Envelope[] {
    const epoch = this.list(binding).body.epoch;
    return this.db.query<{
      wire: Uint8Array;
    }, [
      string,
      number,
      string,
      number
    ]>("SELECT wire FROM e2e_envelopes WHERE binding=? AND epoch=? AND sender=? AND seq>? AND outgoing=1 ORDER BY seq").all(binding, epoch, sender, after).map(r => parseCanonical(r.wire));
  }
  fingerprint(value: unknown): string { return hex(sha(C(value))); }
}
/** Binding deletion is explicit. Log pruning/epoch rotation must never call this. */
export function purgeE2EBinding(db: Database, binding: string): void {
  db.transaction(() => {
    for (const table of ["e2e_state", "e2e_hosted_pair_inbox", "e2e_streams", "e2e_erased", "e2e_envelopes", "e2e_ids", "e2e_acks", "e2e_reservations"])
      db.query(`DELETE FROM ${table} WHERE binding=?`).run(binding);
  }).immediate();
}
