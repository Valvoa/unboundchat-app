// SPDX-License-Identifier: MIT
import { retentionExpiryPage, type ExpiryTable } from "./retention-expiry-page";
import { AsyncLocalStorage } from "node:async_hooks";
import { CLEANUP_BATCH_ROWS, DEVICE_RETENTION_MS, INACTIVE_DEVICE_MS } from "./limits";
import { MAX_CHANNEL_INBOUND_QUEUE, MAX_RETAINED_BYTES, retainedLimits, type RetainedLimits, CHANNEL_RANK_RESERVE, GATEWAY_RANK_RESERVE, CHANNEL_RANK_BYTE_RESERVE, GATEWAY_RANK_BYTE_RESERVE, RANK_PAGE_ROWS } from "./retained-limits";
import { budgetSql, sqlBudgetLabel } from "./sql-budget";
import { RetentionPressure, belowLowWater, type RetentionUsage } from "./retention-pressure";
import { RetentionGapIndex } from "./retention-gap-index";

interface ReceiptIdentity extends Record<string, SqlStorageValue> {
  rowid: number;
  expires_at: number;
  identity: string;
}
type CleanupBudget = {
  remaining: number;
  dispatchRemaining: number;
  probesRemaining: number;
  reserved: number;
  refreshed: Set<string>;
  scanRemaining: number;
  scanLimit: number;
  dispatchScanned: boolean;
};
const budgets = new AsyncLocalStorage<CleanupBudget>();
const admission = new AsyncLocalStorage<boolean>();
export function withCleanupBudget<T>(work: () => T): T {
  return budgets.getStore() === undefined
    ? budgets.run({ remaining: CLEANUP_BATCH_ROWS, dispatchRemaining: CLEANUP_BATCH_ROWS, probesRemaining: CLEANUP_BATCH_ROWS, reserved: 0, refreshed: new Set(), scanRemaining: CLEANUP_BATCH_ROWS, scanLimit: CLEANUP_BATCH_ROWS, dispatchScanned: false }, work) : work();
}
/** SQL rollback must also roll back the memo for dispatch demotions. Otherwise
 * the retry sees live guards whose deletion only happened in the aborted write. */
export function withCleanupTransaction<T>(work: () => T): T {
  const budget = budgets.getStore();
  const scanned = budget?.dispatchScanned, remaining = budget?.dispatchRemaining;
  try { return work(); }
  catch (error) {
    if (budget !== undefined) { budget.dispatchScanned = scanned!; budget.dispatchRemaining = remaining!; }
    throw error;
  }
}
export function cleanupRemaining(): number {
  const budget = budgets.getStore();
  return budget === undefined ? CLEANUP_BATCH_ROWS : Math.max(0, budget.remaining-(admission.getStore() ? 0 : budget.reserved));
}
export function reserveCleanupForWrite(): void {
  const budget = budgets.getStore();
  if (budget === undefined) throw new Error("cleanup_budget_missing");
  // General housekeeping gets at most one channel's queue allowance. The
  // target can also use any of that allowance which remains unspent.
  if (budget.reserved===0) {
    const spent = budget.scanLimit-budget.scanRemaining;
    budget.scanLimit=RANK_PAGE_ROWS;
    budget.scanRemaining=Math.max(0,RANK_PAGE_ROWS-spent);
  }
  budget.reserved = CLEANUP_BATCH_ROWS-MAX_CHANNEL_INBOUND_QUEUE;
}
export function withCleanupAdmission<T>(work: () => T): T {
  return admission.run(true, work);
}
export function spendCleanupRow(cost = 1): boolean {
  const budget = budgets.getStore();
  if (budget === undefined) throw new Error("cleanup_budget_missing");
  if (cleanupRemaining() < cost) return false;
  budget.remaining-=cost;
  return true;
}

export interface CleanupEvent extends Record<string, SqlStorageValue> {
  sequence: number;
  event_id: string;
  channel_id: string;
  message_id: string;
  snapshot_count: number;
}

// Retiring an event also updates each device's receipt and loss index. A
// three-device snapshot keeps the 200-event batch; larger snapshots spend
// more of the same work budget, so ten-device alarms remain bounded too.
export function eventCleanupCost(event: CleanupEvent): number {
  return Math.max(1,Math.ceil(((event.snapshot_count ?? 3)-1)/2));
}

// Blank recipient generations are the shipped legacy/first-registration shape.
// They keep the existing device-ID ownership rule; explicit old generations do not.
/** Expiry doubles as last-seen: all admitted device traffic refreshes its
 * registration horizon. This needs no content inspection or per-frame write. */
export const activeDeviceSql = `d.revoked_at IS NULL AND d.expires_at > ?
  AND d.expires_at > ?-${INACTIVE_DEVICE_MS}+${DEVICE_RETENTION_MS}
  AND (r.device_generation='' OR d.device_generation=r.device_generation)`;
const protectedPromptSql = `NOT EXISTS (SELECT 1 FROM app_prompts p
  WHERE p.channel_id=e.channel_id AND p.prompt_message_id=e.message_id
    AND p.snapshot_expires_at>? AND p.key_version IS NOT NULL)
  AND NOT EXISTS (SELECT 1 FROM app_prompt_answers a
    WHERE a.channel_id=e.channel_id AND a.prompt_message_id=e.message_id
      AND a.expires_at>? AND a.state!='acknowledged')`;
const protectedContentSql = `${protectedPromptSql}
  AND NOT EXISTS (SELECT 1 FROM inbound_queue q
    WHERE q.channel_id=e.channel_id AND q.client_message_id=e.message_id AND q.expires_at>?)`;
// Stock download proves custody through this submission even after its event
// and queue row are gone. Probe the indexed action sequence before its links.
const liveSubmissionMediaSql = `EXISTS (SELECT 1 FROM media_actions a JOIN media_links l ON l.media_id=a.media_id
  WHERE a.submission_event_sequence=r.event_sequence AND l.link_kind IN ('inbound_queue','stock_safety')
    AND l.link_id=r.buffer_id AND l.expires_at>?)`;
const supersededPushSql = `e.channel_id=? AND e.sequence<? AND p.lease_id IS NULL
  AND e.direction='hermes_to_app' AND e.event_type='message_created'
  AND NOT EXISTS (SELECT 1 FROM app_prompts a WHERE a.channel_id=e.channel_id AND a.prompt_message_id=e.message_id)`;


export class RetentionCleanup {
  private readonly sql: Pick<SqlStorage, "exec">;
  constructor(sql: SqlStorage, private readonly remove: (event: CleanupEvent, now: number, countMissed?: boolean) => void,
    private readonly removeQueue: (bufferId: string, now: number) => void,
    private readonly failedThreadResult: string, private readonly kv: SyncKvStorage, private readonly limits: RetainedLimits = retainedLimits) {
    this.sql = budgetSql(sql);
  }
  private pressure(): RetentionPressure { return new RetentionPressure(this.kv); }
  /** A fixed scan page also bounds reads when none of the history is done.
   * Its durable cursor resumes after object eviction or an interrupted alarm. */
  compact(now: number): void {
    sqlBudgetLabel("retentionCompact", () => {
      const state = this.sql.exec<{ cursor: number; due: number }>("SELECT cursor,due FROM retention_cleanup WHERE singleton=1").one();
      if (state.due > now || cleanupRemaining() === 0) return;
      let scan = this.kv.get<{ end: number; pending: boolean }>("retention-scan:v1");
      if (scan === undefined) {
        scan = { end: this.sql.exec<{ sequence: number }>("SELECT sequence FROM app_events ORDER BY sequence DESC LIMIT 1").toArray()[0]?.sequence ?? 0, pending: false };
        this.kv.put("retention-scan:v1", scan);
      }
      const rows = this.sql.exec<CleanupEvent & { done: number }>(`SELECT e.sequence,e.event_id,e.channel_id,e.message_id,e.snapshot_count,
        (e.expires_at<=? OR (e.snapshot_count>0 AND (${protectedPromptSql} OR NOT EXISTS (SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
          WHERE r.event_sequence=e.sequence AND r.acknowledged=0 AND d.last_ack_cursor<e.sequence
            AND d.revoked_at IS NULL AND d.expires_at>? AND (r.device_generation='' OR d.device_generation=r.device_generation)))
          AND NOT EXISTS (SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
            WHERE r.event_sequence=e.sequence AND r.acknowledged=0 AND d.last_ack_cursor<e.sequence AND ${activeDeviceSql}))) AS done
        FROM app_events e WHERE e.sequence>? AND e.sequence<=? ORDER BY e.sequence LIMIT ?`,
        now, now, now, now, now, now, state.cursor, scan.end, cleanupRemaining()).toArray();
      let cursor=state.cursor;
      for (const row of rows) {
        if (row.done) {
          if (!spendCleanupRow(eventCleanupCost(row))) break;
          this.remove(row,now);
        }
        cursor=row.sequence;
      }
      const more = this.sql.exec("SELECT 1 FROM app_events WHERE sequence>? AND sequence<=? LIMIT 1", cursor, scan.end).toArray().length > 0;
      if (!more) this.kv.delete("retention-scan:v1");
      this.sql.exec("UPDATE retention_cleanup SET cursor=?,due=? WHERE singleton=1", more ? cursor : 0,
        more || scan.pending ? now + 1000 : this.nextInactiveAt(now));
    });
  }
  compactAcknowledged(now: number, after: number, through: number): void {
    sqlBudgetLabel("retentionAck", () => {
      const rows = this.sql.exec<CleanupEvent & { done: number }>(`SELECT e.sequence,e.event_id,e.channel_id,e.message_id,e.snapshot_count,
        (e.snapshot_count>0 AND (${protectedPromptSql} OR NOT EXISTS (SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
          WHERE r.event_sequence=e.sequence AND r.acknowledged=0 AND d.last_ack_cursor<e.sequence
            AND d.revoked_at IS NULL AND d.expires_at>? AND (r.device_generation='' OR d.device_generation=r.device_generation))) AND NOT EXISTS (SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
          WHERE r.event_sequence=e.sequence AND r.acknowledged=0 AND d.last_ack_cursor<e.sequence AND ${activeDeviceSql})) AS done
        FROM app_events e WHERE e.sequence>? AND e.sequence<=? ORDER BY e.sequence LIMIT ?`,
        now, now, now, now, now, after, through, cleanupRemaining()).toArray();
      let cursor=after;
      for (const row of rows) {
        if (row.done) {
          if (!spendCleanupRow(eventCleanupCost(row))) break;
          this.remove(row,now);
        }
        cursor=row.sequence;
      }
      if (this.sql.exec("SELECT 1 FROM app_events WHERE sequence>? AND sequence<=? LIMIT 1", cursor, through).toArray().length > 0) {
        this.wake(now + 1000);
        this.refreshPressure(now);
      }
    });
  }
  releaseInactiveDispatch(now: number, channelId?: string): void {
    sqlBudgetLabel("retentionDispatch", () => {
      const budget = budgets.getStore();
      if (budget?.dispatchScanned) return;
      if (budget !== undefined) budget.dispatchScanned = true;
      let remaining = budget?.dispatchRemaining ?? CLEANUP_BATCH_ROWS;
      let demoted = false;
      for (const channel of channelId === undefined ? [null] : [channelId, null]) {
        if (remaining === 0) break;
        const key = `retention-dispatch:v1:${channel ?? ""}`;
        const cursor = this.kv.get<number>(key) ?? 0;
        const page = this.sql.exec<{ sequence: number; channel_id: string }>(`SELECT sequence,channel_id FROM active_event_refs
          WHERE ${channel===null ? "" : "channel_id=? AND "}sequence>? ORDER BY sequence LIMIT ?`,
          ...(channel===null ? [] : [channel]), cursor, remaining).toArray();
        this.kv.put(key,page.length<remaining ? 0 : page.at(-1)?.sequence ?? 0);
        remaining -= page.length;
        const candidates = channel===null && channelId!==undefined ? page.filter(row=>row.channel_id!==channelId) : page;
        if (candidates.length===0) continue;
        const released = this.sql.exec(`DELETE FROM active_event_refs WHERE sequence IN (
          SELECT a.sequence FROM active_event_refs a JOIN app_events e ON e.sequence=a.sequence
          WHERE a.sequence IN (SELECT value FROM json_each(?)) AND (? IS NULL OR a.channel_id!=?)
            AND (NOT EXISTS (SELECT 1 FROM conversation_scopes c WHERE c.channel_id=e.channel_id) OR (e.snapshot_count>0
            AND NOT EXISTS (SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
              WHERE r.event_sequence=a.sequence AND r.acknowledged=0 AND d.last_ack_cursor<a.sequence AND ${activeDeviceSql}))))`,
          JSON.stringify(candidates.map(row=>row.sequence)), channel === null ? channelId ?? null : null,
          channel === null ? channelId ?? null : null, now, now);
        demoted = released.rowsWritten > 0 || demoted;
      }
      // Rankings exclude dispatch refs. Releasing one can make an older
      // event eligible behind an already completed ranking's watermark.
      // The global pass can demote other channels too. Expire existing ranks
      // transactionally; rebuild each scope only when it is next visited.
      // Eagerly resetting every scope spends a hot write's read budget on
      // unrelated channel rankings and their garbage queues.
      if (demoted) {
        const pressure = this.pressure();
        for (const { channel } of pressure.channels()) {
          pressure.markDeadline(channel, now);
          pressure.markRanked(channel, now, 0);
          pressure.defer(channel, now+1000);
        }
      }
      if (budget !== undefined) budget.dispatchRemaining = remaining;
    });
  }
  private eventEligibility(now: number, protectedMessageId: string | null, protectedChannelId: string | null = null) {
    const owed = `SELECT 1 FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
      WHERE r.event_sequence=e.sequence AND r.acknowledged=0 AND d.last_ack_cursor<e.sequence
        AND d.revoked_at IS NULL AND d.expires_at>? AND (r.device_generation='' OR d.device_generation=r.device_generation)`;
    const activeOwed = `${owed} AND d.expires_at>?-${INACTIVE_DEVICE_MS}+${DEVICE_RETENTION_MS}`;
    const guard = `(? IS NULL OR e.message_id!=? OR (? IS NOT NULL AND e.channel_id!=?)) AND (e.expires_at<=? OR (${protectedContentSql}
      AND NOT EXISTS (SELECT 1 FROM active_event_refs a WHERE a.sequence=e.sequence)))`;
    const bindings = [protectedMessageId, protectedMessageId, protectedChannelId, protectedChannelId, now, now, now, now];
    return { owed, activeOwed, guard, bindings };
  }
  private usage(channel: string): RetentionUsage | undefined {
    return this.sql.exec<RetentionUsage>(channel === "" ? "SELECT bytes,events,receipts FROM retained_totals WHERE singleton=1"
      : "SELECT bytes,events,receipts FROM retained_usage WHERE channel_id=?", ...(channel === "" ? [] : [channel])).toArray()[0];
  }
  private prepareEvents(channelId: string, now: number, protectedMessageId: string | null = null, protectedChannelId: string | null = null): void {
    const pressure = this.pressure();
    if (pressure.has(channelId,"events")) this.resetRanking(channelId);
    if (pressure.rankedUntil(channelId)>now) return;
    if (pressure.rankedUntil(channelId)!==0) this.resetRanking(channelId);
    const key=`retention-refresh:v2:${channelId}`;
    if (this.kv.get(key)===undefined) this.kv.put(key,{kind:0,cursor:0,expiry:0,message:"",end:null});
    this.catchUpEvents(channelId,now);
    this.refreshPage(channelId, now);
  }
  private resetRanking(channel: string): void {
    this.pressure().reset(channel,true);
    this.kv.delete(`retention-refresh:v2:${channel}`);
    this.kv.delete(`retention-sleep:v1:${channel}`);
    if (this.pressure().active(channel)) this.pressure().defer(channel, Date.now()+1000);
  }
  private reserveRankingAdmission(channel: string, now: number): boolean {
    const budget = budgets.getStore();
    if (budget === undefined) return false;
    const position = this.kv.get<{ kind: number }>(`retention-refresh:v2:${channel}`);
    if (position === undefined || position.kind > this.receiptTables.length) return false;
    const usage = this.usage(channel);
    const global = channel === "";
    const slots = global ? GATEWAY_RANK_RESERVE : CHANNEL_RANK_RESERVE;
    const bytes = global ? GATEWAY_RANK_BYTE_RESERVE : CHANNEL_RANK_BYTE_RESERVE;
    if (usage !== undefined && (usage.events >= (global ? this.limits.events : this.limits.channelEvents)+slots ||
        usage.receipts >= (global ? this.limits.receipts : this.limits.channelReceipts)+slots ||
        usage.bytes >= (global ? this.limits.bytes : this.limits.channelBytes)+bytes)) return false;
    if (this.sql.exec(`INSERT INTO retention_admission VALUES(?,?,?,?) ON CONFLICT(channel_id) DO UPDATE
      SET events=MAX(events,excluded.events),receipts=MAX(receipts,excluded.receipts),bytes=MAX(bytes,excluded.bytes)
      WHERE events<excluded.events OR receipts<excluded.receipts OR bytes<excluded.bytes RETURNING channel_id`, channel, slots, slots, bytes).toArray().length===0) return false;
    this.retainPressure(channel, now);
    return true;
  }

  invalidatePressure(channelId?: string): void {
    for (const channel of channelId === undefined ? this.pressure().channels().map(row=>row.channel) : [channelId, ""]) this.resetRanking(channel);
  }
  invalidateAcknowledged(after: number, through = Infinity, demoted: number[] = []): void {
    const pressure=this.pressure();
    const scopes=pressure.channels().map(({channel})=> {
      const page=this.kv.get<{kind:number;cursor:number}>(`retention-refresh:v2:${channel}`);
      return {channel,boundary:Math.max(pressure.rankedThrough(channel),page?.kind===0 ? page.cursor : 0)};
    }).filter(row=>row.boundary>after);
    if (scopes.length===0) return;
    const end=Math.min(through,Math.max(...scopes.map(row=>row.boundary)));
    const now=Date.now(), {guard,bindings,activeOwed}=this.eventEligibility(Date.now(),null);
    const rows=this.sql.exec<{sequence:number;channel_id:string;safe:number}>(`WITH page AS MATERIALIZED (
      SELECT sequence FROM app_events WHERE sequence>? AND sequence<=? ORDER BY sequence LIMIT 201)
      SELECT e.sequence,e.channel_id,(${guard} AND NOT EXISTS (${activeOwed})) AS safe
      FROM page CROSS JOIN app_events e ON e.sequence=page.sequence`,after,end,...bindings,now,now).toArray();
    const released=new Set(demoted);
    // Compaction has already retired newly safe ACK rows. An ACK which leaves
    // only the same active-device debt cannot change the saved order. Large
    // remaining ranges still invalidate, without charging this request a scan.
    for (const {channel,boundary} of scopes) if (rows.length>200 || rows.some(row=>row.sequence<=boundary &&
      (channel==="" || row.channel_id===channel) && (row.safe || released.has(row.sequence)))) this.resetRanking(channel);
  }
  /** Device changes invalidate ranks; alarms rebuild in pages instead of
   * charging an ACK the full history scan. The next cap admission can rank once. */
  refreshPressure(now: number): void {
    for (const { channel } of this.pressure().channels()) {
      this.resetRanking(channel);
      this.pressure().defer(channel, now+1000);
    }
  }
  evictOne(channelId: string, now: number, protectedMessageId: string | null = null, background = false, cause: "events" | "receipts" | "bytes" | "channel" = "channel", protectedChannelId: string | null = null): boolean {
    return sqlBudgetLabel("retentionEvict", () => {
      if (cleanupRemaining() === 0) return false;
      const pressure = this.pressure(), budget = budgets.getStore();
      if (budget === undefined) throw new Error("cleanup_budget_missing");
      pressure.start(channelId, now);
      if (!background) this.releaseInactiveDispatch(now, channelId === "" ? undefined : channelId);
      const usage = this.usage(channelId), receiptCap = channelId === "" ? this.limits.receipts : this.limits.channelReceipts;
      const eventPressure = !background && (cause === "events" || cause !== "receipts" && usage !== undefined && usage.events >= (channelId === "" ? this.limits.events : this.limits.channelEvents));
      if (!background) {
        const eventDone=(this.kv.get<{kind:number}>(`retention-refresh:v2:${channelId}`)?.kind ?? 0)>0;
        const eventsReady=pressure.pending(channelId,"events0") || eventDone && ["events1","events2"].some(kind=>pressure.pending(channelId,kind));
        const receiptsReady=this.receiptTables.some(table=>pressure.pending(channelId,table) || pressure.pending(channelId,"fresh:"+table));
        const until=pressure.rankedUntil(channelId);
        if (pressure.has(channelId,"events") || until!==0 && until<=now || !(eventsReady || !eventPressure && receiptsReady)) {
          this.growByteScan(channelId,usage);
          this.prepareEvents(channelId, now, protectedMessageId, protectedChannelId);
        }
      }
      if (!eventPressure && usage !== undefined && (cause === "receipts" || usage.receipts >= receiptCap-1) && this.evictReceipt(channelId, now, background)) return true;
      const { guard, bindings, activeOwed } = this.eventEligibility(now, protectedMessageId, protectedChannelId);
      while (budget.probesRemaining > 0) {
        const eventDone = (this.kv.get<{ kind: number }>(`retention-refresh:v2:${channelId}`)?.kind ?? 0)>0;
        const kinds = background ? eventDone ? ["safeEvents0","safeEvents1"] : ["safeEvents0"] : eventDone ? ["events0","events1","events2"] : ["events0"];
        let sequence: number | undefined, kind = kinds[0]!;
        for (const candidate of kinds) {
          kind=candidate;
          sequence=pressure.shift<number>(channelId,kind);
          if (sequence!==undefined) break;
        }
        if (sequence === undefined) break;
        budget.probesRemaining--;
        const row = this.sql.exec<CleanupEvent>(`SELECT e.sequence,e.event_id,e.channel_id,e.message_id,e.snapshot_count
          FROM app_events e WHERE e.sequence=? ${channelId === "" ? "" : "AND e.channel_id=?"} AND ${guard}
          ${background ? `AND NOT EXISTS (${activeOwed})` : ""}`,
          sequence, ...(channelId === "" ? [] : [channelId]), ...bindings, ...(background ? [now, now] : [])).toArray()[0];
        if (row !== undefined) {
          if (!spendCleanupRow(eventCleanupCost(row))) {
            pressure.unshift(channelId,kind,sequence);
            break;
          }
          this.remove(row, now);
          this.wake(now);
          return true;
        }
      }
      if (!eventPressure && this.evictReceipt(channelId, now, background)) return true;
      if (!background && this.reserveRankingAdmission(channelId, now)) return true;
      if (!background && !budget.refreshed.has(channelId) && pressure.rankedUntil(channelId)>now) {
        budget.refreshed.add(channelId);
        const last = this.sql.exec<{ sequence: number }>(`SELECT sequence FROM app_events ${channelId === "" ? "" : "WHERE channel_id=?"} ORDER BY sequence DESC LIMIT 1`, ...(channelId === "" ? [] : [channelId])).toArray()[0]?.sequence ?? 0;
        if (last>pressure.rankedThrough(channelId)) {
          this.resetRanking(channelId);
          this.prepareEvents(channelId,now);
          return this.evictOne(channelId,now,protectedMessageId,false,cause,protectedChannelId);
        }
      }
      return false;
    });
  }
  /** One keyset page per alarm catches rows whose protection ended after the
   * snapshot. Empty lists remain resumable, including after object eviction. */
  private refreshPage(channelId: string, now: number): boolean {
    const budget = budgets.getStore();
    if (budget === undefined || budget.scanRemaining === 0) return false;
    const ranking=this.pressure();
    if (ranking.rankDeadline(channelId)!==0 && ranking.rankDeadline(channelId)<=now) this.resetRanking(channelId);
    if (ranking.rankDeadline(channelId)===0) ranking.markDeadline(channelId,this.nextPressureTransition(now));
    const key = `retention-refresh:v2:${channelId}`;
    const position = this.kv.get<{ kind: number; cursor: number; expiry: number; message: string; end?: { rowid:number; expires_at:number; message_id:string } | null }>(key) ?? { kind: 0, cursor: 0, expiry: 0, message: "", end:null };
    const kinds = ["app_events", ...this.receiptTables];
    for (let visited=0;visited<kinds.length && budget.scanRemaining>0;visited++) {
      if (position.kind === kinds.length) break;
      const table = kinds[position.kind]!;
      const event = table === "app_events", id = event ? "sequence" : "rowid";
      const { owed, activeOwed, guard, bindings } = this.eventEligibility(now, null);
      const alias = event ? "e" : "r";
      // Use the shipped covering order. A channel/expiry index cannot seek
      // by rowid alone; sorting that suffix would reread the entire table.
      const globalReceipt = table === "outbound_requests" || table === "user_submissions";
      const scopedPage = channelId!=="" && !globalReceipt;
      const expiryOrder = !event && (channelId === "" || globalReceipt);
      const messageOrder = channelId !== "" && table === "messages";
      const seek = expiryOrder ? "(expires_at,rowid)>(?,?)" : messageOrder ? "message_id>?" : `${id}>?`;
      const order = expiryOrder ? "expires_at,rowid" : messageOrder ? "message_id" : id;
      if (position.end==null) {
        position.end=this.sql.exec<{ rowid:number; expires_at:number; message_id:string }>(`SELECT ${id} AS rowid${expiryOrder ? ",expires_at" : messageOrder ? ",message_id" : ""} FROM ${table}
          ${scopedPage ? "WHERE channel_id=?" : ""} ORDER BY ${order.split(",").map(column=>column+" DESC").join(",")} LIMIT 1`, ...(scopedPage ? [channelId] : [])).toArray()[0]
          ?? {rowid:0,expires_at:0,message_id:""};
      }
      const endSeek=expiryOrder ? "(expires_at,rowid)<=(?,?)" : messageOrder ? "message_id<=?" : `${id}<=?`;
      const endBindings=expiryOrder ? [position.end.expires_at,position.end.rowid] : messageOrder ? [position.end.message_id] : [position.end.rowid];
      const pageQuery = `SELECT ${id} AS rowid${expiryOrder ? ",expires_at" : messageOrder ? ",message_id" : ""} FROM ${table}
        WHERE ${scopedPage ? "channel_id=? AND " : ""}${seek} AND ${endSeek} ORDER BY ${order} LIMIT ?`;
      const pageLimit = budget.scanRemaining;
      const pageBindings = [...(scopedPage ? [channelId] : []),
        ...(expiryOrder ? [position.expiry, position.cursor] : messageOrder ? [position.message] : [position.cursor]), ...endBindings, budget.scanRemaining];
      const physical = expiryOrder ? retentionExpiryPage(this.sql,table as ExpiryTable,position.expiry,position.cursor,budget.scanRemaining,position.end.expires_at)
        : this.sql.exec<{ rowid:number;expires_at:number;message_id:string }>(pageQuery,...pageBindings).toArray();
      budget.scanRemaining-=physical.length;
      const page=physical.filter(row=>!expiryOrder || row.expires_at<position.end!.expires_at ||
        row.expires_at===position.end!.expires_at && row.rowid<=position.end!.rowid);
      const rows = this.sql.exec<ReceiptIdentity & { sequence: number; rank: number }>(`WITH page AS MATERIALIZED (
        SELECT CAST(value AS INTEGER) AS rowid FROM json_each(?))
        SELECT ${alias}.${id} AS rowid,${event ? `e.sequence,CASE WHEN NOT EXISTS (${owed}) THEN 0 WHEN NOT EXISTS (${activeOwed}) THEN 1 ELSE 2 END AS rank` : `r.expires_at,r.${this.receiptIdentity(table)} AS identity`}
        FROM page CROSS JOIN ${table} ${alias} ON ${alias}.${id}=page.rowid
        WHERE (${event ? guard : this.receiptGuard(table)}) ${globalReceipt && channelId!=="" ? "AND r.channel_id=?" : ""}`,
        JSON.stringify(page.map(row=>row.rowid)), ...(event ? [now, now, now, ...bindings] : globalReceipt ? [now] : []), ...(globalReceipt && channelId!=="" ? [channelId] : [])).toArray();
      const pressure = this.pressure();
      if (event) {
        this.saveEventPage(channelId,rows);
      } else {
        if (!pressure.has(channelId, table)) pressure.save(channelId, table, []);
        pressure.append(channelId, table, rows);
      }
      if (page.length < pageLimit) {
        if (event) this.pressure().markThrough(channelId,position.end.rowid);
        position.kind++; position.cursor=0; position.expiry=0; position.message=""; position.end=null; }
      else { position.cursor = page.at(-1)!.rowid; position.expiry = page.at(-1)!.expires_at ?? 0; position.message = String(page.at(-1)?.message_id ?? ""); break; }
    }
    this.kv.put(key, position);
    if (position.kind === kinds.length) {
      this.pressure().markRanked(channelId, ranking.rankDeadline(channelId), this.pressure().rankedThrough(channelId));
    }
    return position.kind === kinds.length;
  }
  private saveEventPage(channel: string, rows: {sequence:number;rank:number}[]): void {
    const pressure=this.pressure();
    for (const rank of [0,1,2]) {
      for (const kind of rank<2 ? ["events"+rank,"safeEvents"+rank] : ["events"+rank]) {
        if (!pressure.has(channel,kind)) pressure.save(channel,kind,[]);
        pressure.append(channel,kind,rows.filter(row=>row.rank===rank).map(row=>row.sequence));
      }
    }
  }
  private catchUpEvents(channel: string, now: number): void {
    const budget=budgets.getStore(), position=this.kv.get<{kind:number}>(`retention-refresh:v2:${channel}`);
    if (budget===undefined || budget.scanRemaining===0 || position===undefined || position.kind===0) return;
    const pressure=this.pressure(), {owed,activeOwed,guard,bindings}=this.eventEligibility(now,null);
    const query=`SELECT sequence FROM app_events WHERE ${channel==="" ? "" : "channel_id=? AND "}sequence>? ORDER BY sequence LIMIT ?`;
    const pageBindings=[...(channel==="" ? [] : [channel]),pressure.rankedThrough(channel),Math.min(16,budget.scanRemaining)];
    const page=this.sql.exec<{sequence:number}>(query,...pageBindings).toArray();
    budget.scanRemaining-=page.length;
    if (page.length===0) return;
    const rows=this.sql.exec<{sequence:number;rank:number}>(`WITH page AS MATERIALIZED (${query})
      SELECT e.sequence,CASE WHEN NOT EXISTS (${owed}) THEN 0 WHEN NOT EXISTS (${activeOwed}) THEN 1 ELSE 2 END AS rank
      FROM page CROSS JOIN app_events e ON e.sequence=page.sequence WHERE ${guard}`, ...pageBindings,now,now,now,...bindings).toArray();
    this.saveEventPage(channel,rows);
    pressure.markThrough(channel,page.at(-1)!.sequence);
  }
  /** A terminal prompt edit releases its snapshot inside the transaction.
   * Make room there, so its old now-safe events need not survive a rollback
   * merely to publish the event that says the prompt has closed. */
  admitEvent(channelId: string, now: number): void {
    for (;;) {
      const channel = this.usage(channelId), gateway = this.usage("");
      const scope = (channel?.events ?? 0) >= this.limits.channelEvents ? channelId
        : (gateway?.events ?? 0) >= this.limits.events ? "" : null;
      if (scope === null) return;
      if (this.sql.exec("SELECT 1 FROM retention_admission WHERE channel_id=?", scope).toArray().length>0) return;
      if (!withCleanupAdmission(() => this.evictOne(scope, now, null, false, "events"))) {
        throw new Error(scope === "" ? "retained_event_quota_exceeded" : "channel_retention_quota_exceeded");
      }
    }
  }
  private readonly receiptTables = ["outbound_requests", "user_submissions", "app_prompt_answers", "app_prompts", "app_control_actions", "messages"] as const;
  private receiptIdentity(table: string): string {
    return table === "outbound_requests" ? "request_id" : table === "user_submissions" ? "client_message_id"
      : table === "app_prompt_answers" ? "answer_id" : table === "app_prompts" ? "prompt_id"
      : table === "app_control_actions" ? "client_action_id" : "message_id";
  }
  private receiptGuard(table: string): string {
    return table === "user_submissions"
      ? `NOT EXISTS (SELECT 1 FROM inbound_queue q WHERE q.channel_id=r.channel_id AND q.client_message_id=r.client_message_id)
        AND NOT EXISTS (SELECT 1 FROM app_events e WHERE e.channel_id=r.channel_id AND e.message_id=r.client_message_id)
        AND NOT ${liveSubmissionMediaSql}`
      : table === "outbound_requests"
      ? `NOT EXISTS (SELECT 1 FROM app_prompts p WHERE p.channel_id=r.channel_id AND p.snapshot_expires_at>?
          AND p.key_version IS NOT NULL
          AND p.prompt_message_id=CASE WHEN json_valid(r.result_json) THEN json_extract(r.result_json,'$.message_id') END)`
      : table === "app_prompt_answers"
      ? `r.state='acknowledged' AND NOT EXISTS (SELECT 1 FROM inbound_queue q WHERE q.buffer_id=r.buffer_id)
        AND NOT EXISTS (SELECT 1 FROM app_events e WHERE e.channel_id=r.channel_id AND e.message_id=r.prompt_message_id)`
      : table === "app_prompts"
      ? `r.key_version IS NULL AND r.state IN ('acknowledged','response_window_closed','outdated')
        AND NOT EXISTS (SELECT 1 FROM app_events e WHERE e.channel_id=r.channel_id AND e.message_id=r.prompt_message_id)
        AND NOT EXISTS (SELECT 1 FROM app_prompt_answers a WHERE a.prompt_id=r.prompt_id AND a.state!='acknowledged')`
      : table === "app_control_actions" ? `r.state!='reserved' AND r.result_json IS NOT NULL`
      : `r.key_version IS NULL AND NOT EXISTS (SELECT 1 FROM app_events e WHERE e.channel_id=r.channel_id AND e.message_id=r.message_id)
        AND NOT EXISTS (SELECT 1 FROM inbound_queue q WHERE q.channel_id=r.channel_id AND q.client_message_id=r.message_id)
        AND NOT EXISTS (SELECT 1 FROM app_prompts p WHERE p.channel_id=r.channel_id AND p.prompt_message_id=r.message_id AND p.key_version IS NOT NULL)`;
  }
  recordOutbound(channel: string, requestId: string, now: number): void {
    const pressure=this.pressure(), scopes=[channel, ""].filter((scope,index,all)=>all.indexOf(scope)===index && pressure.active(scope));
    if (scopes.length===0) return;
    const rows=this.sql.exec<ReceiptIdentity>(`SELECT r.rowid,r.expires_at,r.request_id AS identity FROM outbound_requests r
      WHERE r.request_id=? AND ${this.receiptGuard("outbound_requests")}`,requestId,now).toArray();
    for (const scope of scopes) {
      const kind="fresh:outbound_requests";
      if (!pressure.has(scope,kind)) pressure.save(scope,kind,[]);
      pressure.append(scope,kind,rows);
    }
  }
  private evictReceipt(channelId: string, now: number, background = false): boolean {
    const pressure = this.pressure(), budget = budgets.getStore();
    if (budget === undefined) throw new Error("cleanup_budget_missing");
    for (const table of this.receiptTables) {
      const guard = this.receiptGuard(table), identity = this.receiptIdentity(table);
      const guardBindings = table === "outbound_requests" || table === "user_submissions" ? [now] : [];

      while (budget.probesRemaining > 0 && cleanupRemaining() > 0) {
        const row = pressure.shift<ReceiptIdentity>(channelId, table) ?? pressure.shift<ReceiptIdentity>(channelId,"fresh:"+table);
        if (row === undefined) break;
        budget.probesRemaining--;
        // Row IDs can be reused. Check the captured identity and expiry too.
        if (this.sql.exec(`SELECT 1 FROM ${table} r WHERE r.rowid=? ${channelId === "" ? "" : "AND r.channel_id=?"}
            AND r.${identity}=? AND r.expires_at=? AND ${guard}`,
            row.rowid, ...(channelId === "" ? [] : [channelId]), row.identity, row.expires_at, ...guardBindings).toArray().length === 0) continue;
        if (spendCleanupRow()) {
          this.sql.exec(`DELETE FROM ${table} WHERE rowid=?`, row.rowid);
          this.wake(now);
          return true;
        }
      }
    }
    return false;
  }
  private growByteScan(channel: string, usage: RetentionUsage | undefined): void {
    const budget=budgets.getStore();
    if (budget===undefined || budget.scanLimit>=256 || usage===undefined ||
        usage.bytes<(channel==="" ? this.limits.bytes : this.limits.channelBytes)-256*1024) return;
    const spent=budget.scanLimit-budget.scanRemaining;
    budget.scanLimit=256;
    budget.scanRemaining=Math.max(0,256-spent);
  }
  private freezeAdmission(scope: string, now: number): void {
    if (this.pressure().rankedUntil(scope)<=now) return;
    const usage = this.usage(scope);
    if (usage === undefined) return;
    // Once discovery finishes, only the space already used remains reserved.
    // Later writes must evict again. ACKs reduce the debt; it never grows.
    const events = Math.max(0, usage.events-(scope === "" ? this.limits.events : this.limits.channelEvents));
    const receipts = Math.max(0, usage.receipts-(scope === "" ? this.limits.receipts : this.limits.channelReceipts));
    const bytes = Math.max(0, usage.bytes-(scope === "" ? this.limits.bytes-65536 : this.limits.channelBytes));
    this.sql.exec("UPDATE retention_admission SET events=MIN(events,?),receipts=MIN(receipts,?),bytes=MIN(bytes,?) WHERE channel_id=?", events, receipts, bytes, scope);
    if (events===0 && receipts===0 && bytes===0) this.sql.exec("DELETE FROM retention_admission WHERE channel_id=?",scope);
  }
  hasPressure(channel: string): boolean { return this.pressure().active(channel) || this.pressure().active(""); }
  advanceAdmission(channel: string, now: number): void {
    for (const scope of [channel, ""]) {
      if (!this.pressure().active(scope)) continue;
      const pressure = this.pressure();
      const reserved = this.sql.exec("SELECT 1 FROM retention_admission WHERE channel_id=?",scope).toArray().length>0;
      if (!reserved && ["events0", ...this.receiptTables].some(kind=>pressure.pending(scope,kind))) continue;
      this.growByteScan(scope,this.usage(scope));
      this.prepareEvents(scope, now);
      this.freezeAdmission(scope, now);
    }
  }
  retainPressure(channel: string, now: number): void {
    this.pressure().start(channel, now);
    this.pressure().defer(channel, now+1000);
    this.wake(now+1000);
  }
  pressureDue(): number | null { return this.pressure().due(); }
  clearPressure(channelId?: string): void {
    if (channelId === undefined) {
      this.pressure().clear();
      this.kv.delete("retention-scan:v1");
      for (const [key] of this.kv.list({prefix:"retention-dispatch:v1:"})) this.kv.delete(key);
    } else this.pressure().stop(channelId);
  }
  drainPressure(now: number): void {
    sqlBudgetLabel("retentionPressureDrain", () => {
      for (const { channel, due } of this.pressure().channels()) {
        if (this.pressure().has(channel,"events")) this.resetRanking(channel);
        if (this.kv.get<boolean>(`retention-sleep:v1:${channel}`)) {
          if (due>now) continue;
          this.resetRanking(channel);
        }
        const complete = this.pressure().rankedUntil(channel)>now || this.refreshPage(channel, now);
        this.freezeAdmission(channel, now);
        let progress = false;
        while (cleanupRemaining() > 0) {
          const usage = this.usage(channel);
          if (usage === undefined || belowLowWater(usage, this.limits, channel === "")) { this.sql.exec("DELETE FROM retention_admission WHERE channel_id=?",channel); this.pressure().stop(channel); break; }
          // Receipt pressure can remain after its events have been freed.
          const freed = (usage.receipts > Math.floor((channel === "" ? this.limits.receipts : this.limits.channelReceipts)*0.85)
            && this.evictReceipt(channel, now, true)) || this.evictOne(channel, now, null, true);
          if (!freed) break;
          progress = true;
        }
        if (this.pressure().active(channel)) {
          if (complete && !progress && (budgets.getStore()?.probesRemaining ?? 0)>0 && cleanupRemaining()>=5) {
            this.kv.put(`retention-sleep:v1:${channel}`, true);
            this.pressure().defer(channel, this.nextPressureTransition(now));
          } else this.pressure().defer(channel, now+1000);
        }
        if (cleanupRemaining() === 0 || budgets.getStore()?.scanRemaining === 0) break;
      }
    });
  }
  supersessionDue(): number | null {
    return this.sql.exec<{ next_at: number }>("SELECT next_at FROM retention_push_supersessions ORDER BY next_at LIMIT 1").toArray()[0]?.next_at ?? null;
  }
  queuePushSupersession(channelId: string, before: number, now: number): void {
    sqlBudgetLabel("retentionPushSupersede", () => {
      // Most offline gateways have no push jobs at all. One physical-row
      // probe keeps that hot send independent of retained history depth.
      if(this.sql.exec("SELECT 1 FROM push_deliveries LIMIT 1").toArray().length===0) return;
      // The channel index proves an empty channel without walking other jobs.
      // Eligibility is checked only inside saved, bounded alarm pages.
      if (this.sql.exec("SELECT 1 FROM app_events WHERE channel_id=? AND sequence<? LIMIT 1", channelId, before).toArray().length === 0) return;
      this.sql.exec(`INSERT INTO retention_push_supersessions VALUES(?,?,?) ON CONFLICT(channel_id)
        DO UPDATE SET before_sequence=MAX(before_sequence,excluded.before_sequence),next_at=excluded.next_at`, channelId, before, now+1000);
    });
  }
  /** Preserve prompt wakes and unknown provider leases. A durable fence also
   * prevents backfill or dispatch from resurrecting the cancelled old jobs. */
  drainSupersededPushes(now: number, channelId?: string): void {
    sqlBudgetLabel("retentionPushSupersedeDrain", () => {
      while (cleanupRemaining() > 0) {
        const marker = this.sql.exec<{ channel_id: string; before_sequence: number }>(
          `SELECT channel_id,before_sequence FROM retention_push_supersessions ${channelId === undefined ? "" : "WHERE channel_id=?"}
           ORDER BY next_at LIMIT 1`, ...(channelId === undefined ? [] : [channelId])).toArray()[0];
        if (marker === undefined) return;
        const key = `retention-push-scan:v1:${marker.channel_id}`;
        const saved=this.kv.get<number|{cursor:number;heldUntil?:number}>(key);
        const cursor=typeof saved==="number" ? saved : saved?.cursor ?? 0;
        let heldUntil=typeof saved==="object" ? saved.heldUntil : undefined;
        const page = this.sql.exec<{ sequence: number }>(`SELECT sequence FROM app_events
          WHERE channel_id=? AND sequence>? AND sequence<? ORDER BY sequence LIMIT ?`,
          marker.channel_id, cursor, marker.before_sequence, Math.min(CLEANUP_BATCH_ROWS,cleanupRemaining())).toArray();
        let through = cursor;
        for (const event of page) {
          // A lease can settle after this saved page has passed it. Keep the
          // fence until a later pass sees no held jobs; otherwise that newly
          // unleased job could escape cancellation behind the saved cursor.
          const held=this.sql.exec<{lease_until:number}>(`SELECT p.lease_until FROM push_deliveries p
            JOIN app_events e ON e.sequence=p.event_sequence WHERE p.event_sequence=? AND
            ${supersededPushSql.replace("p.lease_id IS NULL","p.lease_id IS NOT NULL")} LIMIT 1`,
            event.sequence,marker.channel_id,marker.before_sequence).toArray()[0];
          if(held!==undefined) heldUntil=Math.min(heldUntil ?? Infinity,Math.max(now+1000,held.lease_until));
          // At most ten targets per event. Looking up an event before its jobs
          // bounds pages even when every job is leased or belongs to a prompt.
          const rows = this.sql.exec<{ rowid:number }>(`SELECT p.rowid FROM push_deliveries p
            JOIN app_events e ON e.sequence=p.event_sequence
            WHERE p.event_sequence=? AND ${supersededPushSql} LIMIT ?`,
            event.sequence,marker.channel_id,marker.before_sequence,cleanupRemaining()).toArray();
          for (const row of rows) if (spendCleanupRow()) this.sql.exec("DELETE FROM push_deliveries WHERE rowid=?",row.rowid);
          if (rows.length>0 && cleanupRemaining()===0) break;
          this.sql.exec(`DELETE FROM push_dispatches WHERE sequence=? AND NOT EXISTS
            (SELECT 1 FROM push_deliveries WHERE event_sequence=?)`,event.sequence,event.sequence);
          through=event.sequence;
        }
        const more = this.sql.exec(`SELECT 1 FROM app_events WHERE channel_id=? AND sequence>? AND sequence<? LIMIT 1`,
          marker.channel_id,through,marker.before_sequence).toArray().length>0;
        const backfilling = this.sql.exec("SELECT 1 FROM retention_push_backfills LIMIT 1").toArray().length > 0;
        if (!more && !backfilling && heldUntil===undefined && spendCleanupRow()) {
          this.sql.exec("DELETE FROM retention_push_supersessions WHERE channel_id=?", marker.channel_id);
          this.kv.delete(key);
        } else {
          this.kv.put(key,more ? {cursor:through,...(heldUntil===undefined ? {} : {heldUntil})} : {cursor:0});
          this.sql.exec("UPDATE retention_push_supersessions SET next_at=? WHERE channel_id=?", more || backfilling ? now+1000 : heldUntil ?? now+1000, marker.channel_id);
          return;
        }
        if (channelId !== undefined) return;
      }
    });
  }
  backfillDue(): number | null {
    return this.sql.exec<{ next_at: number }>("SELECT next_at FROM retention_push_backfills ORDER BY next_at LIMIT 1").toArray()[0]?.next_at ?? null;
  }
  drainBackfills(now: number): void {
    sqlBudgetLabel("retentionPushBackfill", () => {
      while (cleanupRemaining() > 0) {
        const marker = this.sql.exec<{ device_id: string; device_generation: string; target_revision: number; cursor: number; through_cursor: number }>(
          "SELECT * FROM retention_push_backfills ORDER BY next_at LIMIT 1").toArray()[0];
        if (marker === undefined) return;
        const current = this.sql.exec<{ last_ack_cursor: number }>(`SELECT d.last_ack_cursor FROM devices d JOIN device_push_registrations p ON p.device_id=d.device_id
          WHERE d.device_id=? AND d.device_generation=? AND d.push_revision=? AND p.token_revision=d.push_revision
            AND d.revoked_at IS NULL AND d.expires_at>?
            AND (p.provider IN ('fcm','unifiedpush') OR (p.provider='apns' AND p.registered_at IS NOT NULL))`,
          marker.device_id, marker.device_generation, marker.target_revision, now).toArray()[0];
        if (current === undefined) {
          spendCleanupRow();
          this.sql.exec("DELETE FROM retention_push_backfills WHERE device_id=?", marker.device_id);
          continue;
        }
        const rows = this.sql.exec<{ event_sequence: number; expires_at: number; eligible: number }>(`SELECT r.event_sequence,e.expires_at,
          (r.acknowledged=0 AND d.last_ack_cursor<e.sequence AND e.expires_at>?
            AND (r.device_generation='' OR r.device_generation=d.device_generation)
            AND e.direction='hermes_to_app' AND e.event_type!='message_edited'
            AND NOT EXISTS (SELECT 1 FROM retention_push_supersessions s WHERE s.channel_id=e.channel_id AND e.sequence<s.before_sequence
              AND NOT EXISTS (SELECT 1 FROM app_prompts p WHERE p.channel_id=e.channel_id AND p.prompt_message_id=e.message_id))
            AND EXISTS (SELECT 1 FROM conversation_scopes c WHERE c.channel_id=e.channel_id)) AS eligible
          FROM event_recipients r JOIN app_events e ON e.sequence=r.event_sequence JOIN devices d ON d.device_id=r.device_id
          WHERE r.device_id=? AND r.acknowledged=0 AND r.event_sequence>? AND r.event_sequence<=? ORDER BY r.event_sequence LIMIT ?`,
          now, marker.device_id, Math.max(marker.cursor, current.last_ack_cursor), marker.through_cursor, cleanupRemaining()).toArray();
        let cursor = marker.cursor;
        for (const row of rows) {
          if (row.eligible) {
            const existing=this.sql.exec<{target_revision:number}>("SELECT target_revision FROM push_deliveries WHERE event_sequence=? AND device_id=?",row.event_sequence,marker.device_id).toArray()[0];
            if(existing?.target_revision!==marker.target_revision) {
            const bytes = this.sql.exec<{ bytes: number }>("SELECT bytes FROM retained_totals WHERE singleton=1").one().bytes;
            const cost = 128 + 6*8 + new TextEncoder().encode(marker.device_id).byteLength;
            if (existing===undefined && bytes+cost > MAX_RETAINED_BYTES-64*1024) {
              // Optional wake debt cannot stop the expiry/compaction that makes
              // room. Keep its cursor, and let the same alarm do useful cleanup.
              this.sql.exec("UPDATE retention_push_backfills SET cursor=?,next_at=? WHERE device_id=?", cursor, now+1000, marker.device_id);
              return;
            }
            this.sql.exec(`INSERT OR IGNORE INTO push_deliveries
              (event_sequence,device_id,attempt_count,next_attempt_at,expires_at,target_revision,lease_id,lease_until)
              SELECT ?,d.device_id,0,MIN(?,MAX(?,COALESCE((SELECT not_before FROM push_provider_admission WHERE provider=p.provider),0))),?,p.token_revision,NULL,0
              FROM devices d JOIN device_push_registrations p ON p.device_id=d.device_id WHERE d.device_id=?
              ON CONFLICT(event_sequence,device_id) DO UPDATE SET target_revision=excluded.target_revision,
                next_attempt_at=excluded.next_attempt_at,attempt_count=0,lease_id=NULL,lease_until=0
              WHERE push_deliveries.target_revision!=excluded.target_revision`,
              row.event_sequence, row.expires_at, now, row.expires_at, marker.device_id);
            }
          }
          spendCleanupRow();
          cursor = row.event_sequence;
        }
        if (rows.length === 0) cursor = marker.through_cursor;
        if (this.sql.exec("SELECT 1 FROM event_recipients WHERE device_id=? AND acknowledged=0 AND event_sequence>? AND event_sequence<=? LIMIT 1",
          marker.device_id, cursor, marker.through_cursor).toArray().length === 0) {
          this.sql.exec("DELETE FROM retention_push_backfills WHERE device_id=?", marker.device_id);
          // Empty markers spend a row too; an empty batch must not spin forever.
          if (rows.length === 0) spendCleanupRow();
        } else {
          this.sql.exec("UPDATE retention_push_backfills SET cursor=?,next_at=? WHERE device_id=?", cursor, now+1000, marker.device_id);
          return;
        }
      }
    });
  }
  deletedChannelDue(): number | null {
    return this.sql.exec<{ next_at: number }>("SELECT next_at FROM retention_deleted_channels ORDER BY next_at LIMIT 1").toArray()[0]?.next_at ?? null;
  }
  /** Removing the channel is the visibility fence. Its private work row stays
   * until every payload/link/receipt is retired, across restarts and alarms. */
  drainDeletedChannels(now: number, channelId?: string): void {
    sqlBudgetLabel("retentionChannelDelete", () => {
      while (cleanupRemaining() > 0) {
        const marker = this.sql.exec<{ channel_id: string; parent_channel_id: string | null }>(
          `SELECT channel_id,parent_channel_id FROM retention_deleted_channels
           ${channelId === undefined ? "" : "WHERE channel_id=?"} ORDER BY next_at LIMIT 1`,
          ...(channelId === undefined ? [] : [channelId])).toArray()[0];
        if (marker === undefined) return;
        const id = marker.channel_id;
        const queued = this.sql.exec<{ buffer_id: string }>(
          "SELECT buffer_id FROM inbound_queue WHERE channel_id=? ORDER BY sequence LIMIT ?", id, cleanupRemaining()).toArray();
        for (const row of queued) if (spendCleanupRow()) this.removeQueue(row.buffer_id, now);
        const events = this.sql.exec<CleanupEvent>(
          "SELECT sequence,event_id,channel_id,message_id,snapshot_count FROM app_events WHERE channel_id=? ORDER BY sequence LIMIT ?",
          id, cleanupRemaining()).toArray();
        for (const row of events) {
          if (!spendCleanupRow(eventCleanupCost(row))) break;
          this.remove(row, now, false);
        }
        const tables = ["user_submissions", "outbound_requests", "app_prompt_answers", "app_prompts", "app_control_actions", "messages"] as const;
        for (const table of tables) {
          const rows = this.sql.exec<{ rowid: number }>(`SELECT r.rowid FROM ${table} r WHERE r.channel_id=?
            ${table === "user_submissions" ? `AND NOT ${liveSubmissionMediaSql}` : ""} LIMIT ?`,
            id, ...(table === "user_submissions" ? [now] : []), cleanupRemaining()).toArray();
          for (const row of rows) if (spendCleanupRow()) this.sql.exec(`DELETE FROM ${table} WHERE rowid=?`, row.rowid);
        }
        const linkedReceipt = `CASE WHEN json_valid(result_json) THEN
          json_extract(result_json,'$.success')=1 AND json_extract(result_json,'$.thread_id')=?
          AND (SELECT COUNT(*) FROM json_each(result_json))=2 ELSE 0 END`;
        if (marker.parent_channel_id !== null) {
          const rows = this.sql.exec<{ rowid: number }>(`SELECT rowid FROM outbound_requests WHERE channel_id=? AND ${linkedReceipt} LIMIT ?`,
            marker.parent_channel_id, id, cleanupRemaining()).toArray();
          for (const row of rows) if (spendCleanupRow()) this.sql.exec("UPDATE outbound_requests SET result_json=? WHERE rowid=?", this.failedThreadResult, row.rowid);
        }
        // A stock custody receipt has its own expiry. It must not keep a
        // completed channel-deletion marker waking every second until then.
        const remains = ["app_events", "inbound_queue", ...tables].some(table =>
          this.sql.exec(`SELECT 1 FROM ${table} r WHERE r.channel_id=?
            ${table === "user_submissions" ? `AND NOT ${liveSubmissionMediaSql}` : ""} LIMIT 1`,
            id, ...(table === "user_submissions" ? [now] : [])).toArray().length > 0) ||
          (marker.parent_channel_id !== null && this.sql.exec(`SELECT 1 FROM outbound_requests WHERE channel_id=? AND ${linkedReceipt} LIMIT 1`, marker.parent_channel_id, id).toArray().length > 0);
        if (!remains && spendCleanupRow()) {
          this.sql.exec("DELETE FROM retention_deleted_channels WHERE channel_id=?", id);
          this.sql.exec("DELETE FROM retention_admission WHERE channel_id=?",id);
          this.kv.delete(`retention-dispatch:v1:${id}`);
          this.sql.exec("DELETE FROM conversation_bucket_usage WHERE channel_id=? AND active_slots=0 AND active_bytes=0 AND queued=0 AND NOT EXISTS(SELECT 1 FROM channels WHERE channel_id=?)",id,id);
          this.sql.exec("DELETE FROM conversation_dispatch_cursors WHERE channel_id=? AND NOT EXISTS(SELECT 1 FROM channels WHERE channel_id=?)",id,id);
        } else {
          this.sql.exec("UPDATE retention_deleted_channels SET next_at=? WHERE channel_id=?", now+1000, id);
          return;
        }
        if (channelId !== undefined) return;
      }
    });
  }
  unacknowledgedMessages(event: CleanupEvent, now: number): { device_id: string; device_generation: string }[] {
    return this.sql.exec<{ device_id: string; device_generation: string }>(`SELECT r.device_id,d.device_generation
      FROM event_recipients r JOIN devices d ON d.device_id=r.device_id
      JOIN app_events e ON e.sequence=r.event_sequence
      JOIN conversation_scopes c ON c.channel_id=e.channel_id
      WHERE e.sequence=? AND e.event_type='message_created' AND r.acknowledged=0
        AND d.last_ack_cursor<e.sequence AND (r.device_generation='' OR d.device_generation=r.device_generation)
        AND d.revoked_at IS NULL AND d.expires_at>?
        AND NOT EXISTS (SELECT 1 FROM app_prompts p WHERE p.channel_id=e.channel_id AND p.prompt_message_id=e.message_id)`,
      event.sequence, now).toArray();
  }
  recordMissed(event: CleanupEvent, devices: { device_id: string; device_generation: string }[]): void {
    // Event retirement can release a receipt that was protected when the
    // pressure snapshot was taken. Refresh only that message's indexed rows.
    const pressure = this.pressure();
    for (const table of ["user_submissions", "messages", "app_prompt_answers", "app_prompts"] as const) {
      const scopes = [event.channel_id, ""].filter(scope => pressure.has(scope, table));
      if (scopes.length === 0) continue;
      const message = table === "user_submissions" ? "client_message_id" : table === "messages" ? "message_id" : "prompt_message_id";
      const rows = this.sql.exec<ReceiptIdentity>(`SELECT r.rowid,r.expires_at,r.${this.receiptIdentity(table)} AS identity
        FROM ${table} r WHERE r.channel_id=? AND r.${message}=? AND ${this.receiptGuard(table)}`,
        event.channel_id, event.message_id, ...(table === "user_submissions" ? [Date.now()] : [])).toArray();
      for (const scope of scopes) pressure.append(scope, table, rows);
    }
    for (const device of devices) {
      const present = this.sql.exec("SELECT 1 FROM history_gap_counts WHERE device_id=? AND channel_id=?",device.device_id,event.channel_id).toArray().length > 0;
      if (!present && this.sql.exec<{count:number}>("SELECT missed_count_rows AS count FROM conversation_bucket_usage WHERE channel_id=''").one().count >= 3200) {
        const key = `conversation-counts-incomplete:v3:${device.device_id}`;
        const saved = this.kv.get<{generation:string;from:number;through:number}>(key);
        const previous = saved?.generation === device.device_generation ? saved : undefined;
        this.kv.put(key,{generation:device.device_generation,from:Math.min(previous?.from ?? event.sequence,event.sequence),through:Math.max(previous?.through ?? event.sequence,event.sequence)});
        continue;
      }
      const exact=new RetentionGapIndex(this.kv).add(device.device_id,device.device_generation,event.channel_id,event.sequence);
      this.sql.exec(`INSERT INTO history_gap_counts
      (device_id,channel_id,device_generation,from_cursor,through_cursor,message_count) VALUES (?,?,?,?,?,?)
      ON CONFLICT(device_id,channel_id) DO UPDATE SET
        from_cursor=MIN(from_cursor,excluded.from_cursor),through_cursor=MAX(through_cursor,excluded.through_cursor),
        message_count=CASE WHEN excluded.message_count=1000000 THEN 1000000 ELSE MIN(1000000,message_count+1) END`,
      device.device_id, event.channel_id, device.device_generation, event.sequence-1, event.sequence,exact ? 1 : 1000000);
    }
  }
  reportedGapThrough(deviceId: string, generation: string, after: number, through: number): number {
    // The count and its ACK boundary are one receipt. A larger repeat gap
    // cannot acknowledge losses which its frozen count has not yet shown.
    const row = this.sql.exec<{ through: number | null }>(`SELECT MIN(reported_gap_cursor) AS through
      FROM history_gap_counts WHERE device_id=? AND device_generation=? AND reported_count>0
        AND reported_gap_cursor>? AND reported_gap_cursor<=?`, deviceId, generation, after, through).one();
    return row.through ?? through;
  }
  missed(deviceId: string, generation: string, after: number, through: number, limit = 64): Array<{ channelId: string; messageCount: number }> {
    const incomplete=this.kv.get<{generation:string;from:number;through:number}>(`conversation-counts-incomplete:v3:${deviceId}`);
    if (incomplete?.generation === generation && incomplete.from <= through && incomplete.through > after) return [];
    // A channel's losses can straddle retained content. Report its accumulated
    // count at the first overlapping gap, without skipping that retained row.
    // Remember exactly what was shown so a concurrent eviction survives ACK.
    const rows = this.sql.exec<{ channelId: string; messageCount: number; reported: number }>(`SELECT channel_id AS channelId,reported_count AS reported,CASE WHEN reported_count>0 THEN reported_count ELSE message_count END AS messageCount
      FROM history_gap_counts WHERE device_id=? AND device_generation=? AND through_cursor>? AND from_cursor<?
      ORDER BY message_count DESC,channel_id LIMIT ?`, deviceId, generation, after, through, limit).toArray();
    for (const row of rows) if (row.reported===0) {
      new RetentionGapIndex(this.kv).freeze(deviceId,generation,row.channelId);
      this.sql.exec(`UPDATE history_gap_counts SET reported_count=?,reported_gap_cursor=?
        WHERE device_id=? AND device_generation=? AND channel_id=? AND reported_count=0`, row.messageCount, through, deviceId, generation, row.channelId);
    }
    return rows.map(({ channelId,messageCount })=>({ channelId,messageCount }));
  }
  missedConversations(deviceId: string, generation: string, after: number, through: number): { countsComplete: boolean; missed?: Array<{ channelId:string;messageCount:number }> } {
    const incomplete = this.kv.get<{generation:string;from:number;through:number}>(`conversation-counts-incomplete:v3:${deviceId}`);
    if (incomplete?.generation === generation && incomplete.from <= through && incomplete.through > after) return {countsComplete:false};
    const rows = this.missed(deviceId,generation,after,through,3200);
    if (rows.some(row => row.messageCount >= 1000000)) return {countsComplete:false};
    return {countsComplete:true,...(rows.length > 0 ? {missed:rows} : {})};
  }
  ackGap(deviceId: string, generation: string, through: number): void {
    const incompleteKey = `conversation-counts-incomplete:v3:${deviceId}`;
    const incomplete = this.kv.get<{generation:string;from:number;through:number}>(incompleteKey);
    if (incomplete?.generation === generation && incomplete.through <= through) this.kv.delete(incompleteKey);
    const index = new RetentionGapIndex(this.kv);
    const rows = this.sql.exec<{ channel_id:string; through_cursor:number; message_count:number; reported_count:number; reported_gap_cursor:number }>(
      "SELECT channel_id,through_cursor,message_count,reported_count,reported_gap_cursor FROM history_gap_counts WHERE device_id=? AND device_generation=?",deviceId,generation).toArray();
    for (const row of rows) {
      const covered = row.reported_gap_cursor>0 && row.reported_gap_cursor<=through;
      const all = row.through_cursor<=through;
      const cleared = index.acknowledge(deviceId,generation,row.channel_id,all ? Infinity : through,covered || all);
      const count = all ? 0 : cleared.saturated ? 1000000
        : Math.max(cleared.minimumPending ?? 0,row.message_count-cleared.pending-(covered ? row.reported_count : cleared.reported));
      if (count<=0) this.sql.exec("DELETE FROM history_gap_counts WHERE device_id=? AND channel_id=?",deviceId,row.channel_id);
      else this.sql.exec(`UPDATE history_gap_counts SET message_count=?,from_cursor=MAX(from_cursor,?),reported_count=?,reported_gap_cursor=?
        WHERE device_id=? AND channel_id=?`,count,through,covered ? 0 : row.reported_count-cleared.reported,
        covered ? 0 : row.reported_gap_cursor,deviceId,row.channel_id);
    }
  }
  forgetGaps(kind: "device_id" | "channel_id", id: string): void {
    if (kind === "device_id") this.kv.delete(`conversation-counts-incomplete:v3:${id}`);
    const index = new RetentionGapIndex(this.kv);
    for (const row of this.sql.exec<{ device_id:string; device_generation:string; channel_id:string }>(
      `SELECT device_id,device_generation,channel_id FROM history_gap_counts WHERE ${kind}=?`,id)) {
      index.forget(row.device_id,row.device_generation,row.channel_id);
    }
  }
  /** Fencing revokes access immediately. Link reclamation is separate because
   * historical fanout must not turn one cancellation into a bulk SQL delete. */
  removeFencedMediaLinks(mediaId: string): void {
    const key="retention-media-links:v1:"+mediaId;
    const deferred=this.kv.get<boolean>(key)===true;
    const object=this.sql.exec<{state:string}>("SELECT state FROM media_objects WHERE media_id=?",mediaId).toArray()[0];
    if(object!==undefined && object.state!=="FENCED") {this.kv.delete(key);return;}
    const page=this.sql.exec<{rowid:number}>("SELECT rowid FROM media_links WHERE media_id=? LIMIT ?",mediaId,Math.min(20,cleanupRemaining())).toArray();
    for(const row of page) if(spendCleanupRow()) this.sql.exec("DELETE FROM media_links WHERE rowid=?",row.rowid);
    if(this.sql.exec("SELECT 1 FROM media_links WHERE media_id=? LIMIT 1",mediaId).toArray().length>0) this.kv.put(key,true);
    else {
      this.kv.delete(key);
      // The physical DELETE may have settled before its last links drained.
      // Only a closed chain (no etag or write evidence) can lose its owner row.
      if(deferred) this.sql.exec(`DELETE FROM media_objects WHERE media_id=? AND state='FENCED' AND r2_etag IS NULL
        AND NOT EXISTS (SELECT 1 FROM media_object_writes WHERE media_id=?)
        AND NOT EXISTS (SELECT 1 FROM media_links WHERE media_id=?)`,mediaId,mediaId,mediaId);
    }
  }
  private hasMediaLinkGarbage(): boolean {return [...this.kv.list({prefix:"retention-media-links:v1:",limit:1})].length>0;}
  drainGapGarbage(): void {
    new RetentionGapIndex(this.kv).drainGarbage();
    this.pressure().drainGarbage();
    for(const [key] of [...this.kv.list({prefix:"retention-media-links:v1:",limit:8})]) {
      if(cleanupRemaining()===0) break;
      this.removeFencedMediaLinks(key.slice("retention-media-links:v1:".length));
    }
  }
  wake(now: number): void {
    const scan = this.kv.get<{ end: number; pending: boolean }>("retention-scan:v1");
    if (scan !== undefined && !scan.pending) this.kv.put("retention-scan:v1", { ...scan, pending: true });
    this.sql.exec("UPDATE retention_cleanup SET due=MIN(due,?) WHERE singleton=1", now);
  }
  due(): number { return this.pendingDue(true)!; }
  pendingDue(hasEvents: boolean): number | null {
    const garbage = new RetentionGapIndex(this.kv).hasGarbage() || this.pressure().hasGarbage() || this.hasMediaLinkGarbage();
    // Saved work outlives its last event. An idle clock alone is not work.
    if (!hasEvents && !garbage && this.kv.get("retention-scan:v1")===undefined) return null;
    const due = this.sql.exec<{ due: number }>("SELECT due FROM retention_cleanup WHERE singleton=1").one().due;
    return garbage ? Math.min(due,Date.now()+1000) : due;
  }
  private nextPressureTransition(now: number): number {
    const minima = ["app_events", "inbound_queue", "app_prompt_answers", "media_links", "devices"].map(table =>
      this.sql.exec<{ due: number }>(`SELECT expires_at AS due FROM ${table} WHERE expires_at>? ORDER BY expires_at LIMIT 1`, now).toArray()[0]?.due ?? Infinity);
    const prompt = this.sql.exec<{ due: number }>("SELECT snapshot_expires_at AS due FROM app_prompts WHERE snapshot_expires_at>? ORDER BY snapshot_expires_at LIMIT 1", now).toArray()[0]?.due ?? Infinity;
    return Math.min(...minima, prompt, this.nextInactiveAt(now));
  }
  private nextInactiveAt(now: number): number {
    const row = this.sql.exec<{ due: number | null }>(`SELECT MIN(expires_at-?+?) AS due FROM devices
      WHERE revoked_at IS NULL AND expires_at>?`, DEVICE_RETENTION_MS, INACTIVE_DEVICE_MS,
      now + DEVICE_RETENTION_MS - INACTIVE_DEVICE_MS).one();
    // Events without recipients stay until their normal expiry. Future inserts
    // and ACKs wake the scan; avoid spinning over protected content.
    return row.due ?? now + DEVICE_RETENTION_MS;
  }
}
