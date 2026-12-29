// SPDX-License-Identifier: MIT
import { expect } from "vitest";
import { MAX_APP_EVENTS } from "../src/limits";

const history=new Set(["app_events","event_recipients","push_dispatches","push_deliveries","messages","media_links",
  "media_actions","user_submissions","outbound_requests","app_prompts","app_prompt_answers","app_control_actions","inbound_queue",
  "relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors","retention_push_counts","retained_usage","retained_totals","retention_admission","retention_cleanup","history_gap_counts","active_event_refs","retention_push_supersessions","retention_deleted_channels","retention_push_backfills"]);
export const capturedRetentionQueries=new Map<string,string[]>();
const mediaAckQuery=(q:string)=>/SELECT r\.\*,\s*e\.event_id/i.test(q) && /(?:r\.)?responsibility\s*=\s*'media_required'/i.test(q);

// Each exception describes the SQL shape and its bound. A LIMIT after a
// residual filter is deliberately not sufficient: SQLite may examine history
// before it can return that first matching row.
const reviewedScans: Array<{reason:string; accepts:(query:string,detail:string)=>boolean}>=[
  {reason:"Active dispatch inventory has a hard 2000-slot cap, independent of retained history",accepts:(q,d)=>d==="SCAN active_event_refs" && q==="SELECT COUNT(*) AS count FROM active_event_refs"},
  {reason:"First device claims at most 2000 active dispatch slots once; point probes exclude all historical or deleted-channel events",accepts:(q,d)=>/^SCAN a(?: USING.*)?$/.test(d) && q==="SELECT e.sequence FROM active_event_refs a CROSS JOIN app_events e ON e.sequence=a.sequence WHERE e.snapshot_count=0 AND e.expires_at>? ORDER BY a.sequence"},
  {reason:"First-device v3 backlog still visits only the hard 2000 active slots; each conversation membership and tombstone check is a primary-key probe",accepts:(q,d)=>/^SCAN a(?: USING.*)?$/.test(d) && /^SELECT e.sequence FROM active_event_refs a CROSS JOIN app_events e ON e.sequence=a.sequence WHERE e.snapshot_count=0 AND e.expires_at>\? AND EXISTS\(SELECT 1 FROM relay_conversations c WHERE c.conversation_id=e.channel_id AND \(c.legacy_channel_id IS NOT NULL OR [01]\) AND c.deleted_at IS NULL\) ORDER BY a.sequence$/.test(q)},
  {reason:"One edge of the unbound-action partial index; its predicate has no residual filter", accepts:(q,d)=>d==="SCAN media_actions USING INDEX media_actions_unbound_created" && q.replace(" INDEXED BY media_actions_unbound_created","")==="SELECT created_at+? AS next_at FROM media_actions WHERE media_id IS NULL ORDER BY created_at LIMIT 1"},
  {reason:"Queued usage partial index has at most 500 occupied queue slots and excludes historical channels", accepts:(q,d)=>d==="SCAN retained_usage USING INDEX retained_queued_channels" && q==="SELECT channel_id,queued AS count FROM retained_usage WHERE queued>0"},
  {reason:"Invalid-ledger partial index: at most one bad row is read, with no residual filter", accepts:(q,d)=>d==="SCAN retained_usage USING INDEX retention_usage_invalid" && q==="SELECT 1 AS count FROM retained_usage WHERE bytes<0 OR events<0 OR receipts<0 OR active_slots<0 OR active_bytes<0 OR queued<0 LIMIT 1"},
  {reason:"Active usage partial index has at most the 2000 active slots plus 500 queued slots; it excludes inactive channel history", accepts:(q,d)=>d==="SCAN retained_usage USING INDEX retained_active_channels" && q==="SELECT channel_id,active_slots AS slots,active_bytes AS bytes FROM retained_usage WHERE active_slots>0 OR active_bytes>0"},
  {reason:"Admission grants are cleared with their channel; at most 32 live channels plus the gateway grant", accepts:(q,d)=>d==="SCAN retention_admission" && q==="SELECT channel_id,bytes FROM retention_admission"},
  {reason:"Cleanup meter bootstrap owns one singleton row", accepts:(q,d)=>d==="SCAN retention_cleanup" && q.startsWith("INSERT INTO retained_usage SELECT ") && q.includes(" FROM retention_cleanup GROUP BY ")},
  {reason:"Live prompt snapshots share the hard 2000 active-slot cap; archived-channel checks cover only those snapshots", accepts:(q,d)=>d==="SCAN p USING INDEX app_prompts_live_snapshot" && q.startsWith("SELECT p.* FROM app_prompts p JOIN channels c ON c.channel_id = p.channel_id LEFT JOIN channels parent ON parent.channel_id = c.parent_channel_id WHERE p.key_version IS NOT NULL AND (p.snapshot_expires_at <= ? OR ") && q.endsWith(" LIMIT ?")},
  {reason:"Meter installation visits new cleanup tables only: at most 3200 device/channel gaps, 32 channel markers and 100 device markers", accepts:(q,d)=>/^SCAN (history_gap_counts|retention_deleted_channels|retention_push_backfills|retention_push_supersessions)(?: USING.*)?$/.test(d) && q.startsWith("INSERT INTO retained_usage SELECT ") && / FROM (history_gap_counts|retention_deleted_channels|retention_push_backfills|retention_push_supersessions) GROUP BY /.test(q)},

  {reason:"V19 metadata meters bootstrap once from the old physical-channel inventory, at most 32 legacy rows and the fixed metadata singleton",accepts:(q,d)=>/^SCAN (relay_conversations|conversation_bucket_usage|conversation_dispatch_cursors)(?: USING.*)?$/.test(d) && q.startsWith("INSERT INTO retained_usage SELECT ") && / FROM (relay_conversations|conversation_bucket_usage|conversation_dispatch_cursors) GROUP BY /.test(q)},
  {reason:"Ready conversation heads come only from the occupied-queue partial index, bounded by the unchanged gateway queue ceiling",accepts:(q,d)=>d==="SCAN ready USING INDEX retained_queued_channels" && q.includes("FROM retained_usage ready INDEXED BY retained_queued_channels CROSS JOIN relay_conversations r ON r.conversation_id=ready.channel_id") && q.includes("WHERE ready.queued>0 AND r.deleted_at IS NULL")},
  {reason:"Live conversation prompts use the same active-slot partial index as legacy prompts; route joins add no history candidates",accepts:(q,d)=>d==="SCAN p USING INDEX app_prompts_live_snapshot" && q.startsWith("SELECT p.* FROM app_prompts p JOIN conversation_scopes c ON c.channel_id = p.channel_id LEFT JOIN channels parent ON parent.channel_id = c.parent_channel_id WHERE p.key_version IS NOT NULL AND (p.snapshot_expires_at <= ? OR ") && q.endsWith(" LIMIT ?")},

  {reason:"Push clock filters only a fixed 80-row partial-index page in JS; no residual SQL filter can search history", accepts:(q,d)=>/^SCAN push_deliveries USING (?:COVERING )?INDEX push_deliveries_(unleased_due|leased_due)$/.test(d) && /^SELECT (?:device_id,)?next_attempt_at,(?:lease_until,)?expires_at FROM push_deliveries WHERE lease_id IS (?:NOT )?NULL ORDER BY next_attempt_at LIMIT \?$/i.test(q)},
  {reason:"One index edge, with no residual WHERE filter",accepts:(q,d)=>(/USING (?:COVERING )?INDEX/.test(d) || /^SELECT sequence(?: AS rowid)? FROM app_events ORDER BY sequence(?: DESC)? LIMIT 1$/i.test(q)) && /^SELECT [\w.* ,]+ FROM \w+(?: \w+)? ORDER BY [\w., ]+(?: DESC)? LIMIT 1$/i.test(q)},
  {reason:"Existence stops at the first physical row",accepts:q=>/^SELECT 1 FROM \w+ LIMIT 1$/i.test(q)},
];
export function unreviewedScans(query:string,details:string[]):string[] {
  const normalized=query.replace(/\s+/g," ").trim();
  const aliases=new Map<string,Set<string>>();
  const remember=(alias:string,table:string)=>{
    const key=alias.toLowerCase(),owner=table.toLowerCase();
    if(!aliases.has(key)) aliases.set(key,new Set());
    aliases.get(key)!.add(owner);
  };
  const identifiers=normalized.replace(/["`\[\]]/g,"");
  for(const match of identifiers.matchAll(/\b(?:FROM|JOIN|UPDATE|INTO)\s+(?:\w+\.)?(\w+)(?:\s+(?:AS\s+)?(\w+))?/gi)) {
    remember(match[1]!,match[1]!);
    if(match[2] && !/^(WHERE|SET|ON|ORDER|LIMIT|GROUP|JOIN|CROSS|LEFT|RIGHT|INNER|VALUES|SELECT)$/i.test(match[2])) remember(match[2],match[1]!);
  }
  if (/\bconversation_scopes\b/i.test(normalized)) remember("r","relay_conversations");
  return details.filter(detail=>{
    const scan=/\bSCAN (?:TABLE )?(?:\w+\.)?(\w+)/i.exec(detail);
    // An indexed range can still walk all history when a correlated filter
    // rejects every row. Only a physical page may precede these checks.
    if(!scan) {
      if(!/SEARCH /i.test(detail)) return false;
      if(/^SELECT COUNT\(\*\) AS count FROM push_deliveries WHERE device_id=\?$/i.test(normalized)) return true;
      if(mediaAckQuery(normalized) && !/\bLIMIT\b/i.test(normalized)) return true;
      if(/\(expires_at,rowid\)\s*>/i.test(normalized)) return true;
      if(/WITH page AS MATERIALIZED/i.test(normalized)) return false;
      return /^UPDATE push_deliveries /i.test(normalized) && /WHERE (?:next_attempt_at|lease_id IS NULL AND device_id IN)/i.test(normalized) ||
        /FROM push_deliveries\b/i.test(normalized) && /next_attempt_at\s*<=/i.test(normalized) &&
        /(?:NOT EXISTS|expires_at\s*>)/i.test(normalized) && /ORDER BY next_attempt_at/i.test(normalized) ||
        /^UPDATE push_deliveries SET /i.test(normalized) && /WHERE device_id\s*=\s*\?$/i.test(normalized) ||
        /\(expires_at,rowid\)\s*>/i.test(normalized) ||
        /^SELECT rowid FROM app_prompts WHERE expires_at<=\?/i.test(normalized) && /NOT EXISTS/.test(normalized) ||
        /^SELECT (?:e\.)?sequence.* FROM app_events(?: e)? WHERE /i.test(normalized) && /message_id\s*!=/.test(normalized) && !/sequence\s*=\s*\?/.test(normalized);
    }
    const name=scan[1]!.toLowerCase();
    if(![...(aliases.get(name) ?? new Set([name]))].some(table=>history.has(table))) return false;
    return !reviewedScans.some(entry=>entry.accepts(normalized,detail) && !(entry.reason.startsWith("One ") && details.some(row=>row.includes("TEMP B-TREE"))));
  });
}
export function captureRetentionPlan(exec:SqlStorage["exec"],query:string,values:SqlStorageValue[]):string[] {
  // Schema DDL has its own largest-size upgrade budget test.
  if(!/^\s*(SELECT|WITH|INSERT|UPDATE|DELETE|PRAGMA)\b/i.test(query)) return [];
  const details=exec(`EXPLAIN QUERY PLAN ${query}`,...values).toArray().map(row=>String(row.detail));
  capturedRetentionQueries.set(query.replace(/\s+/g," ").trim(),details);
  const violations=unreviewedScans(query,details).map(detail=>`${detail}\n${query}`);
  if(reviewedScans.some(entry=>entry.reason.startsWith("Push clock") && details.some(detail=>entry.accepts(query.replace(/\s+/g," ").trim(),detail)))) {
    const limit=values.at(-1);
    if(typeof limit!=="number" || limit<0 || limit>80) violations.push("push_clock_page_exceeds_80_rows");
  }
  const normalized=query.replace(/\s+/g," ").trim();
  if(normalized==="SELECT rowid,device_id FROM push_deliveries WHERE rowid>? ORDER BY rowid LIMIT ?") {
    const limit=values.at(-1);
    if(typeof limit!=="number" || !Number.isInteger(limit) || limit<1 || limit>80) violations.push("push_count_page_exceeds_80_rows");
  }
  if(normalized==="SELECT event_sequence FROM push_deliveries WHERE device_id=? LIMIT ?") {
    const limit=values.at(-1);
    if(typeof limit!=="number" || !Number.isInteger(limit) || limit<1 || limit>81) violations.push("push_count_fallback_exceeds_81_rows");
  }
  if(mediaAckQuery(normalized) && /\bLIMIT \?/i.test(normalized)) {
    const limit=values.at(-1);
    if(typeof limit!=="number" || !Number.isSafeInteger(limit) || limit<1 || limit>MAX_APP_EVENTS+1) violations.push("media_ack_page_exceeds_2001_rows");
  }
  return violations;
}
export function assertRetentionPlans(violations:Set<string>):void {
  expect([...violations],"retention SQL has an unreviewed history scan").toEqual([]);
}
