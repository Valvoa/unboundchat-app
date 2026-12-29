// SPDX-License-Identifier: MIT
import { budgetSql } from "./sql-budget";
import type { ConversationDescriptor } from "./conversation-protocol";
import { MAX_LIVE_CONVERSATIONS_PER_GATEWAY, MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY } from "./conversation-protocol";

interface ConversationRow extends Record<string, SqlStorageValue> {
  conversation_id: string;
  root_channel_id: string;
  thread_id: string | null;
  legacy_channel_id: string | null;
  parent_conversation_id: string | null;
  title: string | null;
  origin: "legacy" | "user" | "agent_thread" | "cron";
  job_id: string | null;
  connector_initial_title: string | null;
  connector_title_owned: number;
  created_at: number;
  updated_at: number;
  revision: number;
  deleted_at: number | null;
}

export interface AutoTitleClaim {
  id: string;
  root: string;
  revision: number;
  owned: number;
  userId: string;
  replyId: string;
}
interface AutoTitleReceipt { attempts: number; state: "waiting" | "pending" | "ok" | "skipped" | "failed" | "timedOut"; userId?: string; }
const autoTitlePrefix = "conversation-auto-title:v1:";

/** All methods run synchronously in their caller's admission transaction. */
export class ConversationStore {
  private readonly sql: Pick<SqlStorage,"exec">;
  constructor(sql: SqlStorage, private readonly kv?: SyncKvStorage) { this.sql=budgetSql(sql); }
  topologyRevision(): number { return this.kv?.get<number>("conversation-topology:v3") ?? 0; }
  private changed(): void {
    const revision=this.topologyRevision()+1;
    if (!Number.isSafeInteger(revision)) throw new Error("revision_conflict");
    this.kv?.put("conversation-topology:v3",revision);
  }
  purgeMetadata(): void {
    if (this.kv === undefined) return;
    this.kv.delete("conversation-topology:v3");
    const titles = [...this.kv.list({prefix:autoTitlePrefix,limit:MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY+1})];
    if (titles.length > MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY) throw new Error("conversation_metadata_unavailable");
    for (const [key] of titles) this.kv.delete(key);
    const rows=[...this.kv.list({prefix:"conversation-counts-incomplete:v3:",limit:101})];
    if (rows.length > 100) throw new Error("conversation_metadata_unavailable");
    for (const [key] of rows) this.kv.delete(key);
  }
  metadataAbsent(): boolean {
    return this.kv === undefined || [...this.kv.list({prefix:autoTitlePrefix,limit:1})].length === 0 && this.kv.get("conversation-topology:v3") === undefined && [...this.kv.list({prefix:"conversation-counts-incomplete:v3:",limit:1})].length === 0;
  }
  page(after: number, limit: number): ConversationRow[] {
    return this.sql.exec<ConversationRow>("SELECT * FROM relay_conversations ORDER BY created_at,conversation_id LIMIT ? OFFSET ?",limit,after).toArray();
  }

  migrate(): void {
    this.sql.exec(`CREATE TABLE relay_conversations (
      conversation_id TEXT PRIMARY KEY, root_channel_id TEXT NOT NULL,
      thread_id TEXT, legacy_channel_id TEXT UNIQUE, parent_conversation_id TEXT,
      title TEXT, origin TEXT NOT NULL, job_id TEXT, connector_initial_title TEXT,
      connector_title_owned INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL, revision INTEGER NOT NULL, deleted_at INTEGER)`);
    this.sql.exec(`CREATE UNIQUE INDEX conversation_thread_route ON relay_conversations(root_channel_id,thread_id) WHERE thread_id IS NOT NULL`);
    this.sql.exec(`CREATE UNIQUE INDEX conversation_root_route ON relay_conversations(root_channel_id) WHERE thread_id IS NULL`);
    this.sql.exec(`CREATE INDEX conversation_root ON relay_conversations(root_channel_id,conversation_id)`);
    this.sql.exec(`INSERT INTO relay_conversations SELECT channel_id,
      COALESCE(parent_channel_id,channel_id), CASE WHEN parent_channel_id IS NULL THEN NULL ELSE channel_id END,
      channel_id,parent_channel_id,display_name,'legacy',NULL,connector_initial_name,
      connector_title_owned,created_at,created_at,revision,NULL FROM channels`);
    this.sql.exec(`CREATE TABLE conversation_bucket_usage (
      channel_id TEXT PRIMARY KEY, active_slots INTEGER NOT NULL,
      active_bytes INTEGER NOT NULL, queued INTEGER NOT NULL,
      missed_count_rows INTEGER NOT NULL CHECK(missed_count_rows BETWEEN 0 AND 3200),
      live_conversations INTEGER NOT NULL CHECK(live_conversations BETWEEN 0 AND 256),
      known_conversations INTEGER NOT NULL CHECK(known_conversations BETWEEN 0 AND 4096))`);
    this.sql.exec(`CREATE TABLE conversation_dispatch_cursors (
      channel_id TEXT PRIMARY KEY, last_conversation_id TEXT)`);
    this.sql.exec(`INSERT INTO conversation_bucket_usage SELECT c.channel_id,
      COALESCE(u.active_slots,0),COALESCE(u.active_bytes,0),COALESCE(u.queued,0),0,0,0
      FROM channels c LEFT JOIN retained_usage u ON u.channel_id=c.channel_id`);
    this.sql.exec(`INSERT INTO conversation_dispatch_cursors SELECT channel_id,NULL FROM channels`);
    let missed=0,cursor=0;
    for (;;) {
      const page=this.sql.exec<{rowid:number}>("SELECT rowid FROM history_gap_counts WHERE rowid>? ORDER BY rowid LIMIT 80",cursor).toArray();
      missed+=page.length;
      if (missed>3200) throw new Error("conversation_metadata_unavailable");
      if (page.length<80) break;
      cursor=page.at(-1)!.rowid;
    }
    const legacy=this.sql.exec<{count:number}>("SELECT COUNT(*) AS count FROM channels").one().count;
    this.sql.exec("INSERT INTO conversation_bucket_usage VALUES('',0,0,0,?,?,?)",missed,legacy,legacy);
    this.sql.exec(`CREATE TRIGGER conversation_identity_insert AFTER INSERT ON relay_conversations BEGIN
      UPDATE conversation_bucket_usage SET known_conversations=known_conversations+1,live_conversations=live_conversations+(NEW.deleted_at IS NULL) WHERE channel_id=''; END`);
    this.sql.exec(`CREATE TRIGGER conversation_identity_delete AFTER DELETE ON relay_conversations BEGIN
      UPDATE conversation_bucket_usage SET known_conversations=known_conversations-1,live_conversations=live_conversations-(OLD.deleted_at IS NULL) WHERE channel_id=''; END`);
    this.sql.exec(`CREATE TRIGGER conversation_identity_lifecycle AFTER UPDATE OF deleted_at ON relay_conversations BEGIN
      UPDATE conversation_bucket_usage SET live_conversations=live_conversations+(NEW.deleted_at IS NULL)-(OLD.deleted_at IS NULL) WHERE channel_id=''; END`);
    this.installGapCountMeter();
    // A legacy child's bucket stays physical. Virtual threads share their root.
    const bucket = (prefix: string) => `COALESCE((SELECT COALESCE(legacy_channel_id,root_channel_id) FROM relay_conversations WHERE conversation_id=${prefix}channel_id),${prefix}channel_id)`;
    for (const [action, prefix, sign] of [["insert", "NEW.", 1], ["delete", "OLD.", -1]] as const) {
      this.sql.exec(`CREATE TRIGGER conversation_bucket_${action} AFTER ${action.toUpperCase()} ON retained_usage WHEN ${prefix}channel_id!='' AND EXISTS(SELECT 1 FROM channels WHERE channel_id=${bucket(prefix)}) BEGIN
        INSERT INTO conversation_bucket_usage VALUES(${bucket(prefix)},${sign}*${prefix}active_slots,${sign}*${prefix}active_bytes,${sign}*${prefix}queued,0,0,0)
        ON CONFLICT(channel_id) DO UPDATE SET active_slots=active_slots+excluded.active_slots,active_bytes=active_bytes+excluded.active_bytes,queued=queued+excluded.queued; END`);
    }
    this.sql.exec(`CREATE TRIGGER conversation_bucket_update AFTER UPDATE ON retained_usage WHEN (NEW.active_slots!=OLD.active_slots OR NEW.active_bytes!=OLD.active_bytes OR NEW.queued!=OLD.queued) AND NEW.channel_id!='' AND EXISTS(SELECT 1 FROM channels WHERE channel_id=${bucket("NEW.")}) BEGIN
      INSERT INTO conversation_bucket_usage VALUES(${bucket("NEW.")},NEW.active_slots-OLD.active_slots,NEW.active_bytes-OLD.active_bytes,NEW.queued-OLD.queued,0,0,0)
      ON CONFLICT(channel_id) DO UPDATE SET active_slots=active_slots+excluded.active_slots,active_bytes=active_bytes+excluded.active_bytes,queued=queued+excluded.queued; END`);
    this.sql.exec(`CREATE TRIGGER conversation_channel_bucket AFTER INSERT ON channels BEGIN
      INSERT INTO conversation_bucket_usage VALUES(NEW.channel_id,0,0,0,0,0,0);
      INSERT INTO conversation_dispatch_cursors VALUES(NEW.channel_id,NULL); END`);
    // Internal only. Public legacy topology continues to read physical channels.
    this.sql.exec(`CREATE VIEW conversation_scopes AS SELECT
      r.conversation_id AS channel_id,r.root_channel_id AS conversation_root_channel_id,
      r.thread_id AS conversation_thread_id,r.legacy_channel_id AS conversation_legacy_channel_id,
      CASE WHEN r.legacy_channel_id IS NULL THEN COALESCE(r.title,'') ELSE c.display_name END AS display_name,
      c.ordinal,c.archived,CASE WHEN r.legacy_channel_id IS NULL THEN 0 ELSE c.home END AS home,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.created_at ELSE c.created_at END AS created_at,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.revision ELSE c.revision END AS revision,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.root_channel_id ELSE c.parent_channel_id END AS parent_channel_id,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.connector_initial_title ELSE c.connector_initial_name END AS connector_initial_name,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.connector_title_owned ELSE c.connector_title_owned END AS connector_title_owned,
      c.root_routing_mode
      FROM relay_conversations r JOIN channels c ON c.channel_id=COALESCE(r.legacy_channel_id,r.root_channel_id)
      WHERE r.deleted_at IS NULL`);
  }
  installGapCountMeter(reset = false): void {
    if (reset) this.sql.exec("UPDATE conversation_bucket_usage SET missed_count_rows=0 WHERE channel_id=''");
    this.sql.exec(`CREATE TRIGGER IF NOT EXISTS conversation_gap_insert AFTER INSERT ON history_gap_counts BEGIN
      UPDATE conversation_bucket_usage SET missed_count_rows=missed_count_rows+1 WHERE channel_id=''; END`);
    this.sql.exec(`CREATE TRIGGER IF NOT EXISTS conversation_gap_delete AFTER DELETE ON history_gap_counts BEGIN
      UPDATE conversation_bucket_usage SET missed_count_rows=missed_count_rows-1 WHERE channel_id=''; END`);
  }

  queueHead<Row extends Record<string,SqlStorageValue>>(now: number): Row | null {
    return this.sql.exec<Row>(`SELECT q.buffer_id,q.channel_id,q.client_message_id,q.aad_version,q.direction,q.key_version,
      q.nonce,q.ciphertext,q.expires_at,q.created_at,q.revision,
      CASE WHEN r.legacy_channel_id IS NULL THEN COALESCE(r.title,'') ELSE bucket.display_name END AS display_name,
      CASE WHEN r.legacy_channel_id IS NULL THEN r.revision ELSE bucket.revision END AS channel_revision
      FROM retained_usage ready INDEXED BY retained_queued_channels
      CROSS JOIN relay_conversations r ON r.conversation_id=ready.channel_id
      JOIN channels root ON root.channel_id=r.root_channel_id
      JOIN channels bucket ON bucket.channel_id=COALESCE(r.legacy_channel_id,r.root_channel_id)
      JOIN inbound_queue q ON q.sequence=(SELECT MIN(head.sequence) FROM inbound_queue head WHERE head.channel_id=r.conversation_id)
      WHERE ready.queued>0 AND r.deleted_at IS NULL AND q.expires_at>? AND root.archived=0 AND bucket.archived=0
      ORDER BY CASE WHEN (SELECT last_channel_id FROM dispatch_fairness WHERE singleton=1) IS NULL THEN q.sequence ELSE 0 END,
        CASE WHEN bucket.ordinal>COALESCE((SELECT ordinal FROM channels WHERE channel_id=(SELECT last_channel_id FROM dispatch_fairness WHERE singleton=1)),-1) THEN 0 ELSE 1 END,
        bucket.ordinal,
        CASE WHEN r.conversation_id>COALESCE((SELECT last_conversation_id FROM conversation_dispatch_cursors WHERE channel_id=bucket.channel_id),'') THEN 0 ELSE 1 END,
        r.conversation_id,q.sequence LIMIT 1`,now).toArray()[0] ?? null;
  }

  queueItem<Row extends Record<string,SqlStorageValue>>(id: string, now: number): Row | null {
    return this.sql.exec<Row>(`SELECT q.buffer_id, q.channel_id, q.client_message_id,
              q.aad_version, q.direction, q.key_version, q.nonce,
              q.ciphertext, q.expires_at, q.created_at, q.revision,
              c.display_name, c.revision AS channel_revision
       FROM inbound_queue q
       JOIN conversation_scopes c ON c.channel_id = q.channel_id
       WHERE q.buffer_id = ? AND q.expires_at > ?`,id,now).toArray()[0] ?? null;
  }
  physicalRows<Row extends Record<string,SqlStorageValue>>(): Row[] {
    return this.sql.exec<Row>("SELECT *,NULL AS conversation_root_channel_id,NULL AS conversation_thread_id,NULL AS conversation_legacy_channel_id FROM channels ORDER BY ordinal").toArray();
  }
  physicalScope<Row extends Record<string,SqlStorageValue>>(id: string): Row | null {
    return this.sql.exec<Row>("SELECT *,NULL AS conversation_root_channel_id,NULL AS conversation_thread_id,NULL AS conversation_legacy_channel_id FROM channels WHERE channel_id=?",id).toArray()[0] ?? null;
  }
  scope<Row extends Record<string,SqlStorageValue>>(id: string): Row | null {
    return this.sql.exec<Row>("SELECT * FROM conversation_scopes WHERE channel_id=?",id).toArray()[0] ?? null;
  }
  get(id: string): ConversationRow | null {
    return this.sql.exec<ConversationRow>("SELECT * FROM relay_conversations WHERE conversation_id=?", id).toArray()[0] ?? null;
  }
  route(root: string, thread: string | null): ConversationRow | null {
    return this.sql.exec<ConversationRow>("SELECT * FROM relay_conversations WHERE root_channel_id=? AND thread_id IS ?", root, thread).toArray()[0] ?? null;
  }
  physical(id: string): ConversationRow | null {
    return this.sql.exec<ConversationRow>("SELECT * FROM relay_conversations WHERE legacy_channel_id=?", id).toArray()[0] ?? null;
  }
  require(root: string, id: string, allowDeleted = false): ConversationRow {
    const row = this.get(id);
    if (row === null || row.root_channel_id !== root) throw new Error("conversation_not_found");
    if (row.deleted_at !== null && !allowDeleted) throw new Error("conversation_deleted");
    return row;
  }
  bucket(id: string): string {
    const row = this.get(id);
    return row?.legacy_channel_id ?? row?.root_channel_id ?? id;
  }
  hasCreationRoom(): boolean {
    const counts=this.sql.exec<{live:number;identities:number}>("SELECT known_conversations AS identities,live_conversations AS live FROM conversation_bucket_usage WHERE channel_id=''").one();
    return counts.live < MAX_LIVE_CONVERSATIONS_PER_GATEWAY && counts.identities < MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY;
  }
  private assertCreationRoom(): void {
    const counts=this.sql.exec<{live:number;identities:number}>("SELECT known_conversations AS identities,live_conversations AS live FROM conversation_bucket_usage WHERE channel_id=''").one();
    if (counts.identities >= MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY) throw new Error("conversation_identity_quota_exceeded");
    if (counts.live >= MAX_LIVE_CONVERSATIONS_PER_GATEWAY) throw new Error("conversation_quota_exceeded");
  }
  create(input: { id: string; root: string; origin: ConversationRow["origin"]; now: number; title?: string | null; jobId?: string | null }): ConversationRow {
    const old = this.get(input.id);
    if (old !== null) throw new Error(old.deleted_at !== null ? "conversation_deleted" : "idempotency_conflict");
    this.assertCreationRoom();
    const title = validateConversationTitle(input.title ?? null);
    this.sql.exec(`INSERT INTO relay_conversations VALUES(?,?,?,NULL,?,?,?,?,?,?,?,?,?,NULL)`,
      input.id,input.root,input.id,input.origin === "agent_thread" ? input.root : null,title,input.origin,input.jobId ?? null,
      input.origin === "user" ? null : title,input.origin === "user" ? 0 : 1,input.now,input.now,1);
    this.changed();
    return this.get(input.id)!;
  }
  attributeFirstCronDelivery(id: string, jobId: string, now: number): void {
    const row=this.get(id);
    if (row === null || row.deleted_at !== null || row.origin !== "agent_thread" || row.revision >= Number.MAX_SAFE_INTEGER) return;
    // Vanilla stock attaches job_id to the first send, after thread_create.
    // An existing origin session or user conversation keeps its identity.
    if (this.sql.exec("SELECT 1 FROM messages WHERE channel_id=? LIMIT 1",id).toArray().length !== 0) return;
    this.sql.exec(`UPDATE relay_conversations SET origin='cron',job_id=?,parent_conversation_id=NULL,
      updated_at=?,revision=revision+1 WHERE conversation_id=?`,jobId,Math.max(now,row.created_at,row.updated_at),id);
    this.changed();
  }
  createPhysical(input: {id:string;title:string;ordinal:number;home:boolean;createdAt:number;routing:"dm"|"group"}): void {
    this.assertCreationRoom();
    this.sql.exec(`INSERT INTO channels(channel_id,display_name,ordinal,archived,home,created_at,revision,parent_channel_id,connector_initial_name,connector_title_owned,root_routing_mode)
      VALUES(?,?,?,0,?,?,1,NULL,NULL,0,?)`,input.id,input.title,input.ordinal,input.home ? 1 : 0,input.createdAt,input.routing);
    this.backfillPhysical(input.id);
  }
  patchPhysical(input: {id:string;title:string;archived:boolean;home:boolean;connectorOwned:number}): void {
    this.sql.exec(`UPDATE channels SET display_name=?,archived=?,home=?,connector_title_owned=?,revision=revision+1 WHERE channel_id=?`,
      input.title,input.archived ? 1 : 0,input.home ? 1 : 0,input.connectorOwned,input.id);
    this.syncPhysical(input.id);
  }
  backfillPhysical(id: string): void {
    this.sql.exec(`INSERT INTO relay_conversations SELECT channel_id,COALESCE(parent_channel_id,channel_id),
      CASE WHEN parent_channel_id IS NULL THEN NULL ELSE channel_id END,channel_id,parent_channel_id,
      display_name,'legacy',NULL,connector_initial_name,connector_title_owned,created_at,created_at,revision,NULL
      FROM channels WHERE channel_id=?`,id);
    this.changed();
  }
  syncPhysical(id: string): void {
    this.sql.exec(`UPDATE relay_conversations SET
      title=(SELECT display_name FROM channels WHERE channel_id=?),
      connector_title_owned=(SELECT connector_title_owned FROM channels WHERE channel_id=?),
      revision=(SELECT revision FROM channels WHERE channel_id=?),updated_at=? WHERE legacy_channel_id=? AND deleted_at IS NULL`,id,id,id,Date.now(),id);
    this.changed();
  }
  rememberAutoTitleUser(id: string, userId: string, enabled = true): void {
    if (this.kv && this.kv.get(autoTitlePrefix+id) === undefined) {
      this.kv.put(autoTitlePrefix+id,{attempts:0,state:enabled ? "waiting" : "skipped",userId} satisfies AutoTitleReceipt);
    }
  }
  autoTitleUserId(id: string): string | undefined {
    const receipt = this.kv?.get<AutoTitleReceipt>(autoTitlePrefix+id);
    return receipt?.state === "waiting" ? receipt.userId : undefined;
  }
  claimAutoTitle(id: string, replyId: string): AutoTitleClaim | null {
    const row = this.get(id);
    const receipt = this.kv?.get<AutoTitleReceipt>(autoTitlePrefix+id);
    // Revision one also fences a user who renamed and then cleared the title.
    if (!this.kv || row === null || row.deleted_at !== null || row.legacy_channel_id !== null ||
        row.thread_id !== id || row.origin !== "user" || row.revision !== 1 ||
        row.connector_title_owned !== 0 || row.title !== null && row.title !== "" ||
        receipt?.state !== "waiting") return null;
    const first = (direction: string) => this.sql.exec<{message_id:string}>(
      "SELECT message_id FROM messages WHERE channel_id=? AND direction=? ORDER BY rowid LIMIT 1",id,direction).toArray()[0]?.message_id;
    const userId = receipt.userId;
    if (userId === undefined || first("hermes") !== replyId) return null;
    const claim = { id,root:row.root_channel_id,revision:row.revision,owned:row.connector_title_owned,userId,replyId };
    this.kv.put(autoTitlePrefix+id,{attempts:0,state:"pending",userId} satisfies AutoTitleReceipt);
    return claim;
  }
  autoTitleIsCurrent(claim: AutoTitleClaim): boolean {
    const row = this.get(claim.id);
    return row !== null && row.deleted_at === null && row.root_channel_id === claim.root &&
      row.revision === claim.revision && row.connector_title_owned === claim.owned &&
      (row.title === null || row.title === "");
  }
  chargeAutoTitle(claim: AutoTitleClaim, attempt: number): boolean {
    const receipt = this.kv?.get<AutoTitleReceipt>(autoTitlePrefix+claim.id);
    if (!receipt || receipt.state !== "pending" || receipt.attempts !== attempt-1 || attempt > 2) return false;
    this.kv!.put(autoTitlePrefix+claim.id,{...receipt,attempts:attempt,state:"pending"} satisfies AutoTitleReceipt);
    return true;
  }
  finishAutoTitle(claim: AutoTitleClaim, state: AutoTitleReceipt["state"]): void {
    const receipt = this.kv?.get<AutoTitleReceipt>(autoTitlePrefix+claim.id);
    // Terminal erasure must not be undone by an in-flight model call.
    if (receipt?.state === "pending") this.kv!.put(autoTitlePrefix+claim.id,{...receipt,state});
  }

  setTitle(root: string, id: string, revision: number, title: string | null, now: number, connectorOwned = false): ConversationRow {
    const row = this.require(root,id);
    if (row.revision !== revision || revision >= Number.MAX_SAFE_INTEGER) throw new Error("revision_conflict");
    title = validateConversationTitle(title);
    this.sql.exec(`UPDATE relay_conversations SET title=?,connector_title_owned=?,updated_at=?,revision=revision+1 WHERE conversation_id=?`,title,connectorOwned ? 1 : 0,Math.max(now,row.created_at,row.updated_at),id);
    if (row.legacy_channel_id !== null) this.sql.exec(`UPDATE channels SET display_name=?,connector_title_owned=?,revision=revision+1 WHERE channel_id=?`,title ?? "",connectorOwned ? 1 : 0,id);
    this.changed();
    return this.get(id)!;
  }
  tombstone(root: string, id: string, revision: number, now: number): ConversationRow {
    const row = this.require(root,id);
    if (row.revision !== revision || revision >= Number.MAX_SAFE_INTEGER) throw new Error("revision_conflict");
    this.sql.exec(`UPDATE relay_conversations SET title=NULL,job_id=NULL,connector_initial_title=NULL,
      connector_title_owned=0,updated_at=?,deleted_at=?,revision=revision+1 WHERE conversation_id=?`,Math.max(now,row.created_at,row.updated_at),now,id);
    if (row.legacy_channel_id !== null) this.sql.exec("UPDATE channels SET display_name='',connector_initial_name=NULL,connector_title_owned=0 WHERE channel_id=?",id);
    this.changed();
    return this.get(id)!;
  }
  assertRootMessageIdentityAvailable(root: string, conversation: string, message: string): void {
    for (const table of ["app_prompt_answers","app_control_actions"]) {
      if (this.sql.exec(`SELECT 1 FROM ${table} WHERE control_message_id=? LIMIT 1`,message).toArray().length > 0) throw new Error("idempotency_conflict");
    }
    for (const [table, identity, index] of [["user_submissions", "client_message_id", "retention_submissions_identity"], ["inbound_queue", "client_message_id", "retention_queue_identity"], ["messages", "message_id", "retention_messages_identity"]]) {
      const conflict = this.sql.exec<{ present: number }>(`SELECT 1 AS present FROM ${table} m INDEXED BY ${index}
        CROSS JOIN relay_conversations c ON c.conversation_id=m.channel_id
        WHERE m.${identity}=? AND c.root_channel_id=? AND m.channel_id!=? LIMIT 1`,message,root,conversation).toArray()[0];
      if (conflict !== undefined) throw new Error("idempotency_conflict");
    }
  }
  descriptor(gatewayId: string, row: ConversationRow): ConversationDescriptor {
    return { gatewayId,channelId:row.root_channel_id,conversationId:row.conversation_id,
      threadId:row.thread_id,legacyChannelId:row.legacy_channel_id,parentConversationId:row.parent_conversation_id,
      title:row.deleted_at === null ? row.title : null,origin:row.origin,jobId:row.deleted_at === null ? row.job_id : null,
      lifecycle:row.deleted_at === null ? "active" : "deleted",createdAt:row.created_at,updatedAt:row.updated_at,revision:row.revision };
  }
}

export function validateConversationTitle(title: unknown): string | null {
  if (title === null) return null;
  if (typeof title !== "string" || [...title].length === 0 || [...title].length > 120 ||
      [...title].some(c => { const n = c.codePointAt(0)!; return n >= 0xd800 && n <= 0xdfff; })) throw new Error("invalid_display_name");
  return title;
}
