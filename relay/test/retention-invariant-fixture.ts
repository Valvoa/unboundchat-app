// SPDX-License-Identifier: MIT
import { PUSH_COUNT_COLUMNS } from "../src/retention-push-counts";
import { expect } from "vitest";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../src/operation-health-protocol";
import { MAX_RETAINED_BYTES, retainedLimits, type RetainedLimits } from "../src/retained-limits";
import type { GatewayRelay } from "../src";

const ledgerColumns = { ...GATEWAY_HEALTH_SCHEMA_COLUMNS, retention_push_counts: PUSH_COUNT_COLUMNS };
export const fuzzLimits: RetainedLimits = { ...retainedLimits, events: 24, channelEvents: 8, receipts: 60, channelReceipts: 20 };
export type Row = Record<string, SqlStorageValue>;
export type Snapshot = Record<string, Row[]>;
const excluded = new Set(["_sql_schema_migrations", "gateway_tombstones", "media_admission_epochs", "active_event_refs", "dispatch_fairness", "retained_usage", "retained_totals"]);
const receiptTables = new Set(["user_submissions", "outbound_requests", "app_prompts", "app_prompt_answers", "app_control_actions", "media_actions"]);

/** Lower the real SQL guards, without replacing metering or admission code. */
export function injectLimits(instance: GatewayRelay, sql: SqlStorage, limits = fuzzLimits): void {
  Reflect.set(instance, "retentionLimits", limits);
  const triggers = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_*'").toArray();
  for (const trigger of triggers) {
    let body = trigger.sql;
    for (const [before, after] of [["events FROM retained_totals WHERE singleton=1)>100000", `events FROM retained_totals WHERE singleton=1)>${limits.events}`],
      ["receipts FROM retained_totals WHERE singleton=1)>100000", `receipts FROM retained_totals WHERE singleton=1)>${limits.receipts}`],
      [`bytes FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_BYTES-65536}`, `bytes FROM retained_totals WHERE singleton=1)>${limits.bytes-65536}`],
      [`bytes FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_BYTES}`, `bytes FROM retained_totals WHERE singleton=1)>${limits.bytes}`],
      ["bytes>16777216", `bytes>${limits.channelBytes}`],
      ["events>10000", `events>${limits.channelEvents}`], ["receipts>10000", `receipts>${limits.channelReceipts}`]]) body = body.replaceAll(before!, after!);
    if (body.includes("retained_event_quota_exceeded")) {
      expect(body).toContain(`events FROM retained_totals WHERE singleton=1)>${limits.events}`);
      expect(body).toContain(`receipts FROM retained_totals WHERE singleton=1)>${limits.receipts}`);
      expect(body).toContain(`events>${limits.channelEvents}`);
      expect(body).toContain(`receipts>${limits.channelReceipts}`);
    }
    if (body !== trigger.sql) { sql.exec(`DROP TRIGGER "${trigger.name}"`); sql.exec(body); }
  }
}
export function snapshot(sql: Pick<SqlStorage, "exec">): Snapshot {
  return Object.fromEntries(Object.keys(ledgerColumns).map(table => [table, sql.exec(`SELECT * FROM ${table}`).toArray()]));
}
const size = (value: SqlStorageValue): number => value === null ? 0 : typeof value === "number" ? 8
  : typeof value === "string" ? new TextEncoder().encode(value).byteLength : value.byteLength;
type Usage = { bytes: number; events: number; receipts: number; active_slots: number; active_bytes: number; queued: number };
const empty = (): Usage => ({ bytes: 0, events: 0, receipts: 0, active_slots: 0, active_bytes: 0, queued: 0 });

export function assertLedgerAndLinks(rows: Snapshot): void {
  const frontier=Number(rows.retention_push_counts!.find(row=>row.device_id==="")?.cursor ?? -1);
  // Fuzz gateways finish initialization while empty. Every step independently
  // recounts jobs, including after failed writes and device retirement.
  expect(frontier,"push count initialization must finish").toBe(-1);
  const pushCounts=new Map<string,number>();
  for(const row of rows.push_deliveries!) pushCounts.set(String(row.device_id),(pushCounts.get(String(row.device_id)) ?? 0)+1);
  expect(rows.retention_push_counts!.filter(row=>row.device_id!=="").map(row=>[row.device_id,row.delivery_count]).sort(),"push counter equals recount").toEqual([...pushCounts].sort());
  const expected = new Map<string, Usage>();
  const usage = (channel: string) => { if (!expected.has(channel)) expected.set(channel, empty()); return expected.get(channel)!; };
  const events = rows.app_events!;
  for (const [table, columns] of Object.entries(ledgerColumns)) {
    if (excluded.has(table)) continue;
    for (const row of rows[table]!) {
      const channel = columns.includes("channel_id" as never) ? String(row.channel_id ?? "") : table === "event_recipients"
        ? String(events.find(event => event.sequence === row.event_sequence)?.channel_id ?? "") : "";
      const count = usage(channel);
      count.bytes += 128+columns.reduce((sum, key) => sum+size(row[key]!), 0);
      if (table === "app_events") count.events++;
      if (receiptTables.has(table)) count.receipts++;
      if (table === "app_prompts" && row.key_version !== null) { count.active_slots++; count.active_bytes += 3*(size(row.nonce!)+size(row.ciphertext!))+512; }
      if (table === "inbound_queue") { count.queued++; count.active_bytes += 2*(size(row.nonce!)+size(row.ciphertext!)); }
    }
  }
  for (const row of rows.active_event_refs!) {
    const count = usage(String(row.channel_id));
    count.bytes += 192+size(row.channel_id!); count.active_slots++; count.active_bytes += Number(row.byte_cost);
    expect(events.some(event => event.sequence === row.sequence), "C: orphan dispatch ref").toBe(true);
  }
  const total = empty(); total.bytes = 512;
  expect(rows.retained_usage!.length, "C: missing ledger channel").toBe(expected.size);
  for (const row of rows.retained_usage!) {
    const wanted = usage(String(row.channel_id));
    for (const key of Object.keys(total) as (keyof Usage)[]) {
      expect(row[key], `C: ${row.channel_id}.${key}`).toBe(wanted[key]); total[key] += wanted[key];
    }
    total.bytes += 176+size(row.channel_id!);
  }
  for (const key of Object.keys(total) as (keyof Usage)[]) expect(rows.retained_totals![0]![key], `C: total ${key}`).toBe(total[key]);
  for (const table of ["event_recipients", "push_deliveries", "push_dispatches"]) for (const row of rows[table]!) {
    expect(events.some(event => event.sequence === (row.event_sequence ?? row.sequence)), `C: orphan ${table}`).toBe(true);
  }
  for (const link of rows.media_links!) {
    expect(rows.media_objects!.some(object => object.media_id === link.media_id), "C: orphan media object link").toBe(true);
    const owner = link.link_kind === "app_event" ? events.some(event => event.event_id === link.link_id)
      : link.link_kind === "inbound_queue" ? rows.inbound_queue!.some(queue => queue.buffer_id === link.link_id)
      : link.link_kind === "prepared_action" ? rows.media_actions!.some(action => action.media_action_id === link.link_id)
      : link.link_kind === "outbound_result" ? rows.outbound_requests!.some(receipt => receipt.request_id === link.link_id)
      : rows.user_submissions!.some(receipt => receipt.buffer_id === link.link_id);
    expect(owner, `C: orphan ${link.link_kind} link`).toBe(true);
  }
}
export function owed(rows: Snapshot, event: Row, now: number, activeOnly = false): Row[] {
  return rows.devices!.filter(device => device.revoked_at === null && Number(device.expires_at)>now &&
    (!activeOnly || Number(device.expires_at)>now+28*86400000-7*86400000) && Number(device.last_ack_cursor)<Number(event.sequence) &&
    rows.event_recipients!.some(recipient => recipient.event_sequence === event.sequence && recipient.device_id === device.device_id &&
      recipient.acknowledged === 0 && (recipient.device_generation === "" || recipient.device_generation === device.device_generation)));
}
export function protectedEvent(rows: Snapshot, event: Row, now: number): boolean {
  return rows.inbound_queue!.some(queue => queue.channel_id === event.channel_id && queue.client_message_id === event.message_id && Number(queue.expires_at)>now) ||
    rows.app_prompts!.some(prompt => prompt.channel_id === event.channel_id && prompt.prompt_message_id === event.message_id && prompt.key_version !== null && Number(prompt.snapshot_expires_at)>now) ||
    rows.app_prompt_answers!.some(answer => answer.channel_id === event.channel_id && answer.prompt_message_id === event.message_id && answer.state !== "acknowledged" && Number(answer.expires_at)>now) ||
    rows.active_event_refs!.some(ref => ref.sequence === event.sequence) && (event.snapshot_count === 0 || owed(rows, event, now, true).length>0);
}
export function protectedReceipts(rows: Snapshot, channel: string | null, now: number): number {
  let count = 0;
  const matches = (row: Row) => channel === null || row.channel_id === channel;
  // A receipt's history reference is not permanent protection: admission can
  // retire ordinary history first, then free the newly unreferenced receipt.
  const hasEvent = (row: Row, id: SqlStorageValue) => rows.app_events!.some(event => event.channel_id === row.channel_id && event.message_id === id && protectedEvent(rows,event,now));
  const livePrompt = (row: Row, id: SqlStorageValue) => rows.app_prompts!.some(prompt => prompt.channel_id === row.channel_id && prompt.prompt_message_id === id && prompt.key_version !== null && Number(prompt.snapshot_expires_at)>now);
  for (const table of receiptTables) for (const row of rows[table]!.filter(matches)) {
    if (table === "media_actions") { count++; continue; }
    if (table === "outbound_requests") {
      let id: SqlStorageValue = null;
      try { id = (JSON.parse(String(row.result_json)) as { message_id?: string }).message_id ?? null; }
      catch (error) { if (!(error instanceof SyntaxError)) throw error; }
      if (livePrompt(row, id)) count++;
    } else if (table === "user_submissions") {
      if (hasEvent(row, row.client_message_id!) || rows.inbound_queue!.some(queue => queue.buffer_id === row.buffer_id) ||
        rows.media_actions!.some(action => action.submission_event_sequence === row.event_sequence && rows.media_links!.some(link =>
          link.media_id === action.media_id && link.link_id === row.buffer_id && Number(link.expires_at)>now))) count++;
    } else if (table === "app_prompts") {
      if (row.key_version !== null || !["acknowledged", "response_window_closed", "outdated"].includes(String(row.state)) || hasEvent(row, row.prompt_message_id!) ||
        rows.app_prompt_answers!.some(answer => answer.prompt_id === row.prompt_id && answer.state !== "acknowledged")) count++;
    } else if (table === "app_prompt_answers") {
      if (row.state !== "acknowledged" || hasEvent(row, row.prompt_message_id!) || rows.inbound_queue!.some(queue => queue.buffer_id === row.buffer_id)) count++;
    } else if (row.state === "reserved" || row.result_json === null) count++;
  }
  return count;
}
export function rng(seed: number): (max: number) => number {
  let state = seed >>> 0;
  return max => { state += 0x6d2b79f5; let x = state; x = Math.imul(x ^ x>>>15, x|1); x ^= x+Math.imul(x ^ x>>>7, x|61); return ((x ^ x>>>14)>>>0)%max; };
}

/** Compare the work itself, independently of the byte ledger. An incorrect
 * delete must fail even when its accounting triggers do exactly the right thing. */
export function assertLiveWorkSurvives(before: Snapshot, after: Snapshot, now: number): void {
  const keep = (table: string, id: string, live: (row: Row) => boolean) => {
    for (const row of before[table]!.filter(live)) {
      const retained = after[table]!.find(candidate=>candidate[id]===row[id] && candidate.channel_id===row.channel_id);
      expect(retained, `I: live ${table} disappeared`).toBeDefined();
      for (const field of ["nonce", "ciphertext", "content_hash", "buffer_id", "client_message_id", "prompt_message_id"]) {
        if (field in row) expect(retained![field], `I: live ${table}.${field} changed`).toEqual(row[field]);
      }
    }
  };
  const queued = (row: Row) => before.inbound_queue!.some(queue=>queue.buffer_id===row.buffer_id && Number(queue.expires_at)>now);
  keep("inbound_queue", "buffer_id", row=>Number(row.expires_at)>now);
  keep("user_submissions", "client_message_id", queued);
  keep("app_prompts", "prompt_id", row=>row.key_version!==null && Number(row.snapshot_expires_at)>now);
  keep("app_prompt_answers", "answer_id", row=>Number(row.expires_at)>now && (row.state!=="acknowledged" || queued(row)));
}

/** Actual durable alarm, not just the projected plan. Overdue work must be
 * scheduled now; future work must never wait beyond its own deadline. */
export async function assertCleanupAlarm(instance:GatewayRelay,state:DurableObjectState):Promise<void> {
  const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as import("../src/retention-cleanup").RetentionCleanup;
  const counts=Reflect.apply(Reflect.get(instance,"pushCounts"),instance,[]) as import("../src/retention-push-counts").RetentionPushCounts;
  const now=Date.now();
  const deadline=Math.min(cleanup.pendingDue(state.storage.sql.exec("SELECT 1 FROM app_events LIMIT 1").toArray().length>0) ?? Infinity,cleanup.backfillDue() ?? Infinity,cleanup.deletedChannelDue() ?? Infinity,
    cleanup.supersessionDue() ?? Infinity,cleanup.pressureDue() ?? Infinity,counts.pending() ? now+1000 : Infinity);
  if(!Number.isFinite(deadline)) return;
  const actual=await state.storage.getAlarm();
  expect(actual,"J: pending cleanup has no alarm").not.toBeNull();
  expect(actual!,"J: cleanup alarm exceeds its deadline").toBeLessThanOrEqual(Math.max(now,deadline));
}
