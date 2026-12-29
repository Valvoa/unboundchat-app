// SPDX-License-Identifier: MIT
import { isAddAutoEventCode } from '../e2e/add-auto-diagnostics';
import { Database, type SQLQueryBindings, type Statement } from "bun:sqlite";
import { E2EStore, migrateE2E } from "../e2e/store";
import { existsSync, statSync } from "node:fs";
import { join } from "node:path";
import type { BindingConfig, HermesBindingConfig } from "./api";
import type { ConversationDescriptor, DurableEvent } from "../../../relay/src/conversation-protocol";
import { CoreError, requireValue } from "../shared/errors";
import { hash, privateDir, privateFile, secret, loopback } from "../shared/security";
import { canonicalMultipartHead, MULTIPART_SERIES_LIMIT, type MultipartMember } from "./multipart";
/** Own every native statement until finalization, including queries beyond
 * Bun's cache limit. SQL comes from the connector's fixed, parameterized query
 * catalog: reusing it avoids retaining a new statement on every request. */
class DeliveryDatabase extends Database {
  private readonly statements = new Set<Statement>();
  private readonly queries = new Map<string, Statement>();
  override prepare<R, P extends SQLQueryBindings | SQLQueryBindings[]>(sql: string, params?: P): Statement<R, P extends any[] ? P : [P]> {
    const statement = super.prepare<R, P>(sql, params);
    const finalize = statement.finalize.bind(statement);
    statement.finalize = () => { finalize(); this.statements.delete(statement); };
    this.statements.add(statement);
    return statement;
  }
  override query<R, P extends SQLQueryBindings | SQLQueryBindings[]>(sql: string): Statement<R, P extends any[] ? P : [P]> {
    let statement = this.queries.get(sql);
    if (!statement || !this.statements.has(statement)) {
      statement = super.query(sql);
      this.queries.set(sql, statement);
    }
    return statement as Statement<R, P extends any[] ? P : [P]>;
  }
  override close(throwOnError = true): void {
    this.queries.clear();
    for (const statement of this.statements) statement.finalize();
    super.close(throwOnError);
  }
}
export interface StorageLimits {
  maxEvents: number;
  maxReceipts: number;
  maxQueue: number;
  maxBytes: number;
  maxConversations: number;
  maxMediaBytes: number;
  maxMediaObjects: number;
}
export const defaultStorageLimits: StorageLimits = {
  maxEvents: 100000, maxReceipts: 100000, maxQueue: 500,
  maxBytes: 64 * 1024 * 1024, maxConversations: 4096,
  maxMediaBytes: 256 * 1024 * 1024, maxMediaObjects: 256,
};
export interface BindingRow {
  id: string;
  profile: string;
  created_at: string;
  enrollment_hash: string | null;
  secret: string | null;
  root_id: string;
  owner_id: string;
  last_seen: string | null;
  wake_url: string | null;
  idle: number;
}
export interface QueueRow {
  sequence: number;
  buffer_id: string;
  binding_id: string;
  conversation_id: string;
  frame: string;
}
interface JsonRow {
  json: string;
}
interface ReceiptRow {
  fingerprint: string;
  json: string;
  status: number;
}
export interface ReceiptView<T> {
  readonly revision: number;
  readonly values: ReadonlyMap<string, T>;
}
export interface MediaRow {
  id: string;
  binding_id: string;
  descriptor: string;
  path: string;
  size: number;
  upload_key: string | null;
  fingerprint: string | null;
}
/** All acceptance data shares a FULL-synchronous transaction. A receipt is never returned from inside it. */
export class DeliveryStore {
  private privateReceipts?: E2EStore;
  private receiptViews = new Map<string, { revision: number; values: Map<string, unknown> }>();
  private receiptDataVersion = -1;
  /** Polling projections only. Exact consent/replay reads remain authoritative.
   * data_version fences changes from other processes without plaintext indexes. */
  receiptView<T>(id: string, scope: string): ReceiptView<T> {
    const version = (this.db.query("PRAGMA data_version").get() as { data_version: number }).data_version;
    if (version !== this.receiptDataVersion) { this.receiptViews.clear(); this.receiptDataVersion = version; }
    const key = JSON.stringify([id, scope]);
    let view = this.receiptViews.get(key);
    if (!view) {
      const rows = this.db.query<{ id: string; json: string }, [string, string]>("SELECT id,json FROM receipts WHERE binding_id=? AND scope=?").all(id, scope);
      view = { revision: 0, values: new Map(rows.map(row => [row.id, this.receiptValue(id, scope, row.id, row.json)])) };
      this.receiptViews.set(key, view);
    }
    return view as ReceiptView<T>;
  }
  forgetReceiptViews(id: string): void {
    for (const key of this.receiptViews.keys()) if (JSON.parse(key)[0] === id) this.receiptViews.delete(key);
  }
  private updateReceiptView(id: string, scope: string, key: string, value: unknown): void {
    const view = this.receiptViews.get(JSON.stringify([id, scope]));
    if (view) { view.values.set(key, structuredClone(value)); view.revision++; }
  }
  /** Migrate before admitting work. Receipt identities stay in the core table. */
  encryptReceipts(store: E2EStore): void {
    requireValue(store.db === this.db, "secure_store_mismatch");
    this.transaction(() => {
      this.privateReceipts = store;
      for (const row of this.db.query<{ binding_id: string; scope: string; id: string; json: string }, []>("SELECT binding_id,scope,id,json FROM receipts").all()) {
        if (row.json !== '{"encrypted":true}') this.writeReceiptValue(row.binding_id, row.scope, row.id, JSON.parse(row.json));
        else requireValue(store.get(row.binding_id, "core_receipt", hash(JSON.stringify([row.scope, row.id]))), "receipt_key_missing");
      }
    });
  }
  receiptValue<T = unknown>(id: string, scope: string, key: string, json: string): T {
    if (json !== '{"encrypted":true}') return JSON.parse(json) as T;
    requireValue(this.privateReceipts, "receipt_key_missing");
    const value = this.privateReceipts.get<{ value: T }>(id, "core_receipt", hash(JSON.stringify([scope, key])));
    requireValue(value, "receipt_key_missing");
    return value.value;
  }
  writeReceiptValue(id: string, scope: string, key: string, value: unknown): void {
    const json = this.encodeReceipt(id, scope, key, value);
    const result = this.db.query("UPDATE receipts SET json=? WHERE binding_id=? AND scope=? AND id=?").run(json, id, scope, key);
    if (result.changes) this.updateReceiptView(id, scope, key, value);
  }
  private encodeReceipt(id: string, scope: string, key: string, value: unknown): string {
    if (!this.privateReceipts) return JSON.stringify(value);
    this.privateReceipts.put(id, "core_receipt", hash(JSON.stringify([scope, key])), { value });
    return '{"encrypted":true}';
  }
  readonly db: Database;
  readonly path: string;
  readonly limits: StorageLimits;
  constructor(readonly dataDir: string, limits: Partial<StorageLimits> = {}) {
    privateDir(dataDir);
    this.path = join(dataDir, "delivery.sqlite");
    privateFile(this.path);
    this.limits = { ...defaultStorageLimits, ...limits };
    this.db = new DeliveryDatabase(this.path, { strict: true });
    // WAL recovery can meet a live lock before migrations reach any table.
    this.db.exec(`PRAGMA busy_timeout=5000; PRAGMA secure_delete=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS bindings(id TEXT PRIMARY KEY, profile TEXT UNIQUE NOT NULL, created_at TEXT NOT NULL, enrollment_hash TEXT UNIQUE, secret TEXT, root_id TEXT NOT NULL, owner_id TEXT NOT NULL, last_seen TEXT, wake_url TEXT, idle INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS binding_engines(binding_id TEXT PRIMARY KEY REFERENCES bindings(id) ON DELETE CASCADE, gateway_url TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS enrollment_grants(binding_id TEXT PRIMARY KEY REFERENCES bindings(id) ON DELETE CASCADE, expires_at INTEGER NOT NULL, identity_hash TEXT);
      CREATE TABLE IF NOT EXISTS conversations(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, id TEXT NOT NULL, thread_id TEXT, root_mode TEXT NOT NULL DEFAULT 'group', initial_name TEXT, title_owned INTEGER NOT NULL DEFAULT 0, json TEXT NOT NULL, PRIMARY KEY(binding_id,id), UNIQUE(binding_id,thread_id));
      CREATE TABLE IF NOT EXISTS counters(binding_id TEXT PRIMARY KEY REFERENCES bindings(id) ON DELETE CASCADE, inbound INTEGER NOT NULL DEFAULT 0, outbound INTEGER NOT NULL DEFAULT 0, feed INTEGER NOT NULL DEFAULT 0, topology INTEGER NOT NULL DEFAULT 0, used_bytes INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS queue(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, sequence INTEGER NOT NULL, buffer_id TEXT UNIQUE NOT NULL, conversation_id TEXT NOT NULL, frame TEXT NOT NULL, PRIMARY KEY(binding_id,sequence));
      CREATE TABLE IF NOT EXISTS events(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, sequence INTEGER NOT NULL, direction_sequence INTEGER NOT NULL, conversation_id TEXT NOT NULL, json TEXT NOT NULL, delivery TEXT, PRIMARY KEY(binding_id,sequence));
      CREATE TABLE IF NOT EXISTS messages(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, id TEXT NOT NULL, conversation_id TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY(binding_id,id));
      CREATE TABLE IF NOT EXISTS receipts(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, scope TEXT NOT NULL, id TEXT NOT NULL, fingerprint TEXT NOT NULL, json TEXT NOT NULL, status INTEGER NOT NULL, PRIMARY KEY(binding_id,scope,id));
      CREATE TABLE IF NOT EXISTS devices(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, id TEXT NOT NULL, generation TEXT NOT NULL, created_at INTEGER NOT NULL, revision INTEGER NOT NULL DEFAULT 0, capabilities TEXT NOT NULL DEFAULT '[]', ack INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(binding_id,id));
      CREATE TABLE IF NOT EXISTS pages(binding_id TEXT NOT NULL, device_id TEXT NOT NULL, start INTEGER NOT NULL, finish INTEGER NOT NULL, kind TEXT NOT NULL DEFAULT 'events', PRIMARY KEY(binding_id,device_id,start,finish), FOREIGN KEY(binding_id,device_id) REFERENCES devices(binding_id,id) ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS media(id TEXT PRIMARY KEY, binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, descriptor TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, upload_key TEXT, fingerprint TEXT, UNIQUE(binding_id,upload_key));
      CREATE TABLE IF NOT EXISTS ops(sequence INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, code TEXT NOT NULL, count INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS events_multipart_head ON events(binding_id,json_extract(delivery,'$.multipart.head'))
        WHERE json_extract(delivery,'$.multipart.head') IS NOT NULL;
      CREATE INDEX IF NOT EXISTS events_conversation ON events(binding_id,conversation_id);
      CREATE INDEX IF NOT EXISTS queue_conversation ON queue(binding_id,conversation_id);
      CREATE INDEX IF NOT EXISTS messages_conversation ON messages(binding_id,conversation_id);
      PRAGMA user_version=1;
      PRAGMA max_page_count=131072;`);
    // SQL triggers keep the byte ledger atomic with every write, including
    // deletes. Admission stays O(1) as the durable log grows.
    for (const [table, expression] of [
      ["events", "length(CAST(ROW.json AS BLOB))+COALESCE(length(CAST(ROW.delivery AS BLOB)),0)"],
      ["queue", "length(CAST(ROW.frame AS BLOB))"],
      ["messages", "length(CAST(ROW.json AS BLOB))"],
      ["receipts", "length(CAST(ROW.json AS BLOB))"],
      ["conversations", "length(CAST(ROW.json AS BLOB))"],
    ] as const) {
      const fresh = expression.replaceAll("ROW.", "NEW."), prior = expression.replaceAll("ROW.", "OLD.");
      this.db.exec(`
        CREATE TRIGGER IF NOT EXISTS meter_${table}_insert AFTER INSERT ON ${table} BEGIN UPDATE counters SET used_bytes=used_bytes+${fresh} WHERE binding_id=NEW.binding_id; END;
        CREATE TRIGGER IF NOT EXISTS meter_${table}_delete AFTER DELETE ON ${table} BEGIN UPDATE counters SET used_bytes=used_bytes-(${prior}) WHERE binding_id=OLD.binding_id; END;
        CREATE TRIGGER IF NOT EXISTS meter_${table}_update AFTER UPDATE ON ${table} BEGIN UPDATE counters SET used_bytes=used_bytes+(${fresh})-(${prior}) WHERE binding_id=NEW.binding_id; END;
      `);
    }
    migrateE2E(this.db);
    this.secureFiles();
  }
  secureFiles(): void {
    for (const suffix of ["", "-wal", "-shm"])
      if (existsSync(this.path + suffix))
        privateFile(this.path + suffix);
  }
  close(): void {
    this.receiptViews.clear();
    this.db.close();
  }
  transaction<T>(fn: () => T): T {
    try {
      return this.db.transaction(fn).immediate();
    }
    catch (error) {
      throw this.rolledBack(error);
    }
  }
  /** One transaction for a batch of outbox publishes, such as the parts of
   * one long answer. With the E2E store on this connection, that store owns
   * it: its quota usage is measured once for the batch and kept across each
   * publish's savepoint, instead of a full scan of the E2E tables per part. */
  publishTransaction<T>(fn: () => T): T {
    const secure = this.privateReceipts;
    if (!secure || this.db.inTransaction) return this.transaction(fn);
    try {
      return secure.transaction(fn);
    }
    catch (error) {
      throw this.rolledBack(error);
    }
  }
  private rolledBack(error: unknown): unknown {
    // Views may have been read or updated inside the rolled-back transaction.
    this.receiptViews.clear();
    return error instanceof Error && /database or disk is full|SQLITE_FULL/.test(error.message) ? new CoreError("storage_overflow", 507) : error;
  }
  binding(id: string): BindingRow {
    const row = this.db.query<BindingRow, [
      string
    ]>("SELECT * FROM bindings WHERE id=?").get(id);
    requireValue(row, "gateway_not_found", 404);
    return row;
  }
  bindings(): BindingConfig[] {
    return this.db.query<BindingRow, [
    ]>("SELECT * FROM bindings ORDER BY created_at,id").all().map(row => {
      const engine = this.db.query<{ gateway_url: string }, [string]>("SELECT gateway_url FROM binding_engines WHERE binding_id=?").get(row.id);
      const base = { id: row.id, profile: row.profile, createdAt: row.created_at };
      return engine ? { ...base, kind: "openclaw", gatewayUrl: engine.gateway_url } : { ...base, kind: "hermes" };
    });
  }
  createBinding(profile: string, requestedId?: string): {
    binding: HermesBindingConfig;
    enrollmentToken: string;
  } {
    requireValue(profile.length > 0 && profile.length <= 120 && !/[\x00-\x1f]/.test(profile), "invalid_profile");
    requireValue(requestedId === undefined || /^gw-[A-Za-z0-9_-]{1,80}$/.test(requestedId), "invalid_binding");
    const id = requestedId ?? `gw-${crypto.randomUUID()}`, root = crypto.randomUUID(), token = secret(), now = new Date().toISOString();
    this.transaction(() => {
      requireValue(!this.db.query("SELECT 1 FROM bindings WHERE profile=?").get(profile), "profile_already_bound", 409);
      requireValue((this.db.query("SELECT COUNT(*) AS n FROM bindings").get() as {
        n: number;
      }).n < 100, "binding_quota_exceeded", 429);
      this.db.query("INSERT INTO bindings(id,profile,created_at,enrollment_hash,root_id,owner_id) VALUES(?,?,?,?,?,?)").run(id, profile, now, hash(token), root, crypto.randomUUID());
      this.db.query("INSERT INTO enrollment_grants(binding_id,expires_at) VALUES(?,?)").run(id, Date.now() + 10 * 60 * 1000);
      this.db.query("INSERT INTO counters(binding_id) VALUES(?)").run(id);
      this.putConversation({
        gatewayId: id, channelId: root, conversationId: root, threadId: null, legacyChannelId: root, parentConversationId: null, title: null, origin: "legacy", jobId: null, lifecycle: "active", createdAt: Date.now(), updatedAt: Date.now(), revision: 1
      });
      this.log("binding_created");
    });
    return {
      binding: {
        id, kind: "hermes", profile, createdAt: now
      }, enrollmentToken: token
    };
  }
  createOpenClawBinding(profile: string, gatewayUrl: string, requestedId?: string) {
    const url = new URL(gatewayUrl);
    requireValue(url.protocol === "ws:" && loopback(url.hostname.replace(/^\[|\]$/g, "")) && !url.username && !url.password && !url.search && !url.hash, "loopback_required");
    gatewayUrl = url.href;
    return this.transaction(() => {
      const { binding } = this.createBinding(profile, requestedId);
      this.db.query("INSERT INTO binding_engines(binding_id,gateway_url) VALUES(?,?)").run(binding.id, gatewayUrl);
      this.db.query("UPDATE bindings SET enrollment_hash=NULL WHERE id=?").run(binding.id);
      this.db.query("DELETE FROM enrollment_grants WHERE binding_id=?").run(binding.id);
      this.log("openclaw_root_advertised");
      return { ...binding, kind: "openclaw" as const, gatewayUrl };
    });
  }
  enrollmentIdentity(id: string, token: string): string {
    return this.transaction(() => {
      const binding = this.binding(id);
      const grant = this.db.query<{ expires_at: number; identity_hash: string | null }, [string]>("SELECT * FROM enrollment_grants WHERE binding_id=?").get(id);
      requireValue(binding.enrollment_hash === hash(token) && grant && grant.expires_at > Date.now() && !grant.identity_hash, "enrollment_invalid", 403);
      const identity = secret();
      this.db.query("UPDATE enrollment_grants SET identity_hash=? WHERE binding_id=?").run(hash(identity), id);
      this.log("enrollment_identity_issued");
      return identity;
    });
  }
  redeem(token: string, gatewayId?: string, identity?: string): {
    secret: string;
    deliveryKey: string;
    tenant: string;
    gatewayId: string;
  } {
    return this.transaction(() => {
      const binding = this.db.query<BindingRow, [
        string
      ]>("SELECT * FROM bindings WHERE enrollment_hash=?").get(hash(token));
      requireValue(binding && (gatewayId === undefined || binding.id === gatewayId), "enrollment_invalid", 403);
      const grant = this.db.query<{ expires_at: number; identity_hash: string | null }, [string]>("SELECT * FROM enrollment_grants WHERE binding_id=?").get(binding.id);
      requireValue(!grant || grant.expires_at > Date.now() && (!grant.identity_hash || typeof identity === "string" && grant.identity_hash === hash(identity)), "enrollment_invalid", 403);
      const key = secret();
      this.db.query("UPDATE bindings SET enrollment_hash=NULL,secret=? WHERE id=?").run(key, binding.id);
      this.db.query("DELETE FROM enrollment_grants WHERE binding_id=?").run(binding.id);
      this.log("enrollment_redeemed");
      return {
        secret: key, deliveryKey: "", tenant: binding.id, gatewayId: binding.id
      };
    });
  }
  log(code: string, count = 1): void {
    // Only compile-time operational codes and numeric counts enter the log.
    requireValue((/^[a-z_]{1,64}$/.test(code) || isAddAutoEventCode(code)) && Number.isSafeInteger(count), "invalid_log_field");
    // Insertion and retention are one durable change. At capacity, separate
    // autocommits both double FULL-sync work and leave an overfull log if
    // pruning fails. Existing callers' grouped transactions use savepoints.
    this.transaction(() => {
      this.db.query("INSERT INTO ops(at,code,count) VALUES(?,?,?)").run(Date.now(), code, count);
      this.db.exec("DELETE FROM ops WHERE sequence <= (SELECT COALESCE(MAX(sequence),0)-1000 FROM ops)");
    });
  }
  logs(limit: number): string[] {
    return this.db.query<{
      at: number;
      code: string;
      count: number;
    }, [
        number
      ]>("SELECT at,code,count FROM ops ORDER BY sequence DESC LIMIT ?").all(Math.max(0, Math.min(1000, Math.floor(limit) || 0))).reverse().map(row => JSON.stringify(row));
  }
  number(id: string, column: "inbound" | "outbound" | "feed" | "topology"): number {
    return (this.db.query(`SELECT ${column} AS n FROM counters WHERE binding_id=?`).get(id) as {
      n: number;
    }).n;
  }
  next(id: string, column: "inbound" | "outbound" | "feed" | "topology"): number {
    this.db.query(`UPDATE counters SET ${column}=${column}+1 WHERE binding_id=?`).run(id);
    return this.number(id, column);
  }
  conversations(id: string): ConversationDescriptor[] {
    return this.db.query<JsonRow, [
      string
    ]>("SELECT json FROM conversations WHERE binding_id=? ORDER BY id").all(id).map(row => JSON.parse(row.json));
  }
  conversation(id: string, conversationId: string, active = true): ConversationDescriptor {
    const row = this.db.query<JsonRow, [
      string,
      string
    ]>("SELECT json FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId);
    requireValue(row, "conversation_not_found", 404);
    const value: ConversationDescriptor = JSON.parse(row.json);
    requireValue(!active || value.lifecycle !== "deleted", "conversation_deleted", 410);
    return value;
  }
  putConversation(value: ConversationDescriptor, rootMode = "group"): void {
    const exists = this.db.query("SELECT 1 FROM conversations WHERE binding_id=? AND id=?").get(value.gatewayId, value.conversationId);
    requireValue(exists || this.count("conversations", value.gatewayId) < this.limits.maxConversations, "conversation_identity_quota_exceeded", 429);
    this.db.query("INSERT INTO conversations(binding_id,id,thread_id,root_mode,initial_name,title_owned,json) VALUES(?,?,?,?,?,?,?) ON CONFLICT(binding_id,id) DO UPDATE SET json=excluded.json").run(value.gatewayId, value.conversationId, value.threadId, rootMode, value.origin === "agent_thread" || value.origin === "cron" ? value.title : null, value.origin === "agent_thread" || value.origin === "cron" ? 1 : 0, JSON.stringify(value));
    this.next(value.gatewayId, "topology");
  }
  rootMode(id: string): "dm" | "group" {
    return (this.db.query("SELECT root_mode FROM conversations WHERE binding_id=? AND thread_id IS NULL").get(id) as {
      root_mode: "dm" | "group";
    }).root_mode;
  }
  route(id: string, chat: string, thread?: unknown): ConversationDescriptor {
    const binding = this.binding(id);
    requireValue(chat === binding.root_id, "unknown_chat", 404);
    if (thread === undefined || thread === null)
      return this.conversation(id, binding.root_id);
    requireValue(typeof thread === "string", "unknown_thread", 404);
    const row = this.db.query<{
      id: string;
    }, [
        string,
        string
      ]>("SELECT id FROM conversations WHERE binding_id=? AND thread_id=?").get(id, thread);
    requireValue(row, "unknown_thread", 404);
    return this.conversation(id, row.id);
  }
  count(table: "events" | "receipts" | "queue" | "conversations" | "messages" | "media" | "devices", id: string): number {
    return (this.db.query(`SELECT COUNT(*) AS n FROM ${table} WHERE binding_id=?`).get(id) as {
      n: number;
    }).n;
  }
  /** `slots` events and messages are about to be written (a split answer
   * writes one per part); all of them must fit, or none is written. */
  admission(id: string, bytes: number, queue = false, slots = 1): void {
    requireValue(this.count("events", id) + slots <= this.limits.maxEvents && this.count("receipts", id) < this.limits.maxReceipts && this.count("messages", id) + slots <= this.limits.maxEvents, "storage_overflow", 507);
    requireValue(!queue || this.count("queue", id) < this.limits.maxQueue, "queue_overflow", 429);
    requireValue(this.hasAdmissionBytes(id, bytes), "storage_overflow", 507);
  }
  hasAdmissionBytes(id: string, bytes: number): boolean {
    const { n } = this.db.query<{ n: number }, [string]>("SELECT used_bytes AS n FROM counters WHERE binding_id=?").get(id)!;
    return n + bytes < this.limits.maxBytes;
  }
  hasMultipartSlot(id: string): boolean {
    const retained = this.db.query<{ head: unknown }, [string]>(`SELECT DISTINCT json_extract(delivery,'$.multipart.head') AS head
      FROM events WHERE binding_id=? AND json_extract(delivery,'$.multipart.head') IS NOT NULL`).all(id);
    const pending = this.db.query<{ head_hash: string }, [string]>(
      "SELECT DISTINCT head_hash FROM e2e_multipart_seals WHERE binding=?"
    ).all(id);
    const heads = new Set(pending.map(row => row.head_hash));
    for (const { head } of retained) {
      if (canonicalMultipartHead(head)) heads.add(hash(head));
    }
    return heads.size < MULTIPART_SERIES_LIMIT;
  }
  multipartMember(id: string, sequence: number): MultipartMember | null {
    const row = this.db.query<{ member: string | null }, [string, number]>(
      "SELECT delivery -> '$.multipart' AS member FROM events WHERE binding_id=? AND sequence=?"
    ).get(id, sequence);
    return row?.member == null ? null : JSON.parse(row.member);
  }
  receipt<T = unknown>(id: string, scope: string, key: string, fingerprint: string): {
    value: T;
    status: number;
  } | null {
    const row = this.db.query<ReceiptRow, [
      string,
      string,
      string
    ]>("SELECT fingerprint,json,status FROM receipts WHERE binding_id=? AND scope=? AND id=?").get(id, scope, key);
    if (!row)
      return null;
    requireValue(row.fingerprint === fingerprint, "idempotency_conflict", 409);
    return { value: this.receiptValue<T>(id, scope, key, row.json), status: row.status };
  }
  saveReceipt(id: string, scope: string, key: string, fingerprint: string, value: unknown, status: number): void {
    requireValue(this.count("receipts", id) < this.limits.maxReceipts, "storage_overflow", 507);
    const json = this.encodeReceipt(id, scope, key, value);
    const bytes = (this.db.query("SELECT used_bytes AS n FROM counters WHERE binding_id=?").get(id) as {
      n: number;
    }).n;
    requireValue(bytes + Buffer.byteLength(json) <= this.limits.maxBytes, "storage_overflow", 507);
    this.db.query("INSERT INTO receipts(binding_id,scope,id,fingerprint,json,status) VALUES(?,?,?,?,?,?)").run(id, scope, key, fingerprint, json, status);
    this.updateReceiptView(id, scope, key, value);
  }
  addEvent(event: DurableEvent, delivery: unknown = null): void {
    const direction = event.direction === "app_to_hermes" ? "inbound" : "outbound";
    this.db.query("INSERT INTO events(binding_id,sequence,direction_sequence,conversation_id,json,delivery) VALUES(?,?,?,?,?,?)").run(event.gatewayId, event.sequence, this.next(event.gatewayId, direction), event.conversationId, JSON.stringify(event), delivery === null ? null : JSON.stringify(delivery));
    this.db.query("INSERT INTO messages(binding_id,id,conversation_id,json) VALUES(?,?,?,?) ON CONFLICT(binding_id,id) DO UPDATE SET json=excluded.json").run(event.gatewayId, event.messageId, event.conversationId, JSON.stringify(event));
  }
  message(id: string, messageId: string, conversationId: string): DurableEvent {
    const row = this.db.query<JsonRow & {
      conversation_id: string;
    }, [
        string,
        string
      ]>("SELECT json,conversation_id FROM messages WHERE binding_id=? AND id=?").get(id, messageId);
    requireValue(row && row.conversation_id === conversationId, "message_not_found", 404);
    return JSON.parse(row.json);
  }
  enqueue(id: string, conversationId: string, bufferId: string, frame: unknown): void {
    this.db.query("INSERT INTO queue(binding_id,sequence,buffer_id,conversation_id,frame) VALUES(?,?,?,?,?)").run(id, this.number(id, "inbound"), bufferId, conversationId, JSON.stringify(frame));
  }
  firstQueued(id: string): QueueRow | null {
    return this.db.query<QueueRow, [
      string
    ]>("SELECT * FROM queue WHERE binding_id=? ORDER BY sequence LIMIT 1").get(id);
  }
  acknowledgeInbound(id: string, bufferId: string): void {
    this.transaction(() => {
      this.db.query("DELETE FROM queue WHERE binding_id=? AND buffer_id=?").run(id, bufferId);
    });
  }
  queuedToApp(id: string): number {
    return (this.db.query(`SELECT COUNT(*) AS n FROM events e WHERE e.binding_id=? AND e.delivery IS NOT NULL AND
      (NOT EXISTS(SELECT 1 FROM devices d WHERE d.binding_id=e.binding_id) OR EXISTS(SELECT 1 FROM devices d WHERE d.binding_id=e.binding_id AND d.ack<e.sequence))`).get(id) as {
      n: number;
    }).n;
  }
  bytes(): number {
    return ["", "-wal", "-shm"].reduce((n, suffix) => n + (existsSync(this.path + suffix) ? statSync(this.path + suffix).size : 0), 0);
  }
}
