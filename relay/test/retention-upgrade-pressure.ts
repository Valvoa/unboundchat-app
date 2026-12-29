// SPDX-License-Identifier: MIT
import { expect } from "vitest";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../src/operation-health-protocol";
import { PUSH_COUNT_COLUMNS } from "../src/retention-push-counts";
import { downgradeRetentionCleanupFixture, downgradeRetentionAdmissionFixture } from "./retained-history-legacy-fixture";
import { fillEvents, type Load } from "./retention-adversarial-fixture";

export const OLD_BYTE_CAP=256*1024*1024;
/** Fill the predecessor before starting the new code, with its hard guards. */
export function predecessor(sql:SqlStorage,kv:SyncKvStorage):void {
  downgradeRetentionCleanupFixture(sql);
  downgradeRetentionAdmissionFixture(sql,kv);
  for(const row of sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_*'").toArray()) {
    let body=row.sql.replaceAll("264175616","268369920").replaceAll("264241152","268435456");
    // The old metadata owners used the same hard assertion as payload.
    const oldGuard=sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE name=?",row.name.endsWith("_update") ? "retained_app_events_update" : "retained_app_events_insert").one().sql.match(/SELECT CASE WHEN[\s\S]*?END;/)?.[0];
    if(oldGuard===undefined) throw new Error("missing_predecessor_guard");
    body=body.replace(/\/\* Bounded cleanup metadata[\s\S]*?\*\/ SELECT CASE WHEN[\s\S]*?END;/,oldGuard.replaceAll("NEW.channel_id","''").replaceAll("264175616","268369920").replaceAll("264241152","268435456"));
    if(body!==row.sql) {sql.exec(`DROP TRIGGER "${row.name}"`);sql.exec(body);}
  }
}
export function fillOldBytes(sql:SqlStorage,load:Load,target:number,count=2560):void {
  if(sql.exec("SELECT 1 FROM app_events LIMIT 1").toArray().length===0) fillEvents(sql,load,count,1);
  sql.exec("UPDATE event_recipients SET acknowledged=1");
  const current=Number(sql.exec("SELECT bytes FROM retained_totals").one().bytes);
  const extra=target-current,each=Math.floor(extra/count),rest=extra%count;
  sql.exec("UPDATE app_events SET ciphertext=zeroblob(16+?)",each);
  sql.exec("UPDATE app_events SET ciphertext=zeroblob(16+?+?) WHERE sequence=1",each,rest);
  expect(sql.exec("SELECT bytes FROM retained_totals").one().bytes).toBe(target);
}
/** Recount in SQL without copying a quarter GiB of ciphertext into JS. */
export function assertSqlLedger(sql:SqlStorage):void {
  const expected=new Map<string,{bytes:number;events:number;receipts:number}>();
  const receipts=new Set(["user_submissions","outbound_requests","app_prompts","app_prompt_answers","app_control_actions","media_actions"]);
  const excluded=new Set(["_sql_schema_migrations","gateway_tombstones","media_admission_epochs","active_event_refs","dispatch_fairness","retained_usage","retained_totals"]);
  for(const [table,columns] of Object.entries({...GATEWAY_HEALTH_SCHEMA_COLUMNS,retention_push_counts:PUSH_COUNT_COLUMNS})) {
    if(excluded.has(table)) continue;
    const channel=columns.includes("channel_id" as never) ? "COALESCE(channel_id,'')" : table==="event_recipients" ? "COALESCE((SELECT channel_id FROM app_events WHERE sequence=event_sequence),'')" : "''";
    const charge="128+"+columns.map(c=>`CASE typeof("${c}") WHEN 'null' THEN 0 WHEN 'text' THEN length(CAST("${c}" AS BLOB)) WHEN 'blob' THEN length("${c}") ELSE 8 END`).join("+");
    for(const row of sql.exec<{channel:string;bytes:number;n:number}>(`SELECT ${channel} AS channel,SUM(${charge}) AS bytes,COUNT(*) AS n FROM ${table} GROUP BY ${channel}`)) {
      const total=expected.get(row.channel) ?? {bytes:0,events:0,receipts:0};
      total.bytes+=row.bytes;total.events+=table==="app_events" ? row.n : 0;total.receipts+=receipts.has(table) ? row.n : 0;expected.set(row.channel,total);
    }
  }
  for(const row of sql.exec<{channel_id:string;bytes:number}>("SELECT channel_id,SUM(192+length(CAST(channel_id AS BLOB))) AS bytes FROM active_event_refs GROUP BY channel_id")) expected.get(row.channel_id)!.bytes+=row.bytes;
  let bytes=512,events=0,receiptCount=0;
  const actual=sql.exec<{channel_id:string;bytes:number;events:number;receipts:number}>("SELECT channel_id,bytes,events,receipts FROM retained_usage").toArray();
  expect(actual).toHaveLength(expected.size);
  for(const row of actual) {
    expect({bytes:row.bytes,events:row.events,receipts:row.receipts}).toEqual(expected.get(row.channel_id));
    bytes+=row.bytes+176+new TextEncoder().encode(row.channel_id).byteLength;events+=row.events;receiptCount+=row.receipts;
  }
  expect(sql.exec("SELECT bytes,events,receipts FROM retained_totals").one()).toEqual({bytes,events,receipts:receiptCount});
}
