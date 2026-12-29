// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { captureRetentionPlan, assertRetentionPlans, capturedRetentionQueries } from "./retention-query-plans";
import { runInDurableObject } from "cloudflare:test";
import { DEVICE_RETENTION_MS } from "../src/limits";
import { observeSqlCursor, observeKvStorage } from "../src/sql-budget";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";

export async function incidentFixture() {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Incident" });
  const other = await gateway.stub.createChannel({ ...gateway.access, displayName: "Other" });
  const devices = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()];
  for (const deviceId of devices) await seedLegacyDevice(gateway, deviceId);
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'incident-'||x,?,'message_created',?,'incident-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,3,1 FROM n`, now, channel.channelId, now+86400000);
      sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,CASE WHEN (e.sequence>4300 AND d.device_id=?) OR (e.sequence<=4300 AND d.device_id!=?) THEN 1 ELSE 0 END,d.device_generation
        FROM app_events e CROSS JOIN devices d`, devices[0]!, devices[0]!);
      for (const deviceId of devices.slice(1)) sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", now+DEVICE_RETENTION_MS-8*86400000, deviceId);
      sql.exec("UPDATE retention_cleanup SET due=0");
      sql.exec(`INSERT INTO messages(channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
        VALUES (?,'padding','hermes','fixture',2,1,zeroblob(12),zeroblob(16),?,?,1)`, other.channelId, now+86400000, now);
    });
  });
  return { gateway, channel, other };
}

function observeKv(kv?:SyncKvStorage) {
  return kv===undefined ? ()=>({kvReads:0,kvWrites:0,kvCalls:0}) : observeKvStorage(kv);
}

/** Bulk-load the held-job backlog without rewriting 100000 indexed leases. */
export function seedHeldPushJobs(sql: SqlStorage, channelId: string, now: number) {
  sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000)
    INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
    SELECT 'push-'||x,?,'message_created',?,'push-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,10,1 FROM n`,now,channelId,now+86400000);
  sql.exec(`WITH RECURSIVE devices(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM devices WHERE n<9)
    INSERT INTO push_deliveries(event_sequence,device_id,attempt_count,next_attempt_at,expires_at,target_revision,lease_id,lease_until)
    SELECT e.sequence,'push-device-'||d.n,0,?,?,1,'unknown',? FROM app_events e CROSS JOIN devices d
    WHERE e.channel_id=?`,now,now+86400000,now+60000,channelId);
}

export async function measureRows<T>(sql: SqlStorage, work: () => Promise<T>, kv?: SyncKvStorage) {
  const exec = sql.exec;
  const finishKv = observeKv(kv);
  let rows = 0, written = 0;
  const violations=new Set<string>();
  sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
    for(const violation of captureRetentionPlan(exec.bind(sql),query,values)) violations.add(violation);
    const cursor = exec.call(sql, query, ...values) as SqlStorageCursor<R>;
    return observeSqlCursor(cursor, delta => { rows += delta; }, () => { throw new Error("incomplete_measurement"); },delta=>{written+=delta;});
  };
  try { const result=await work(); assertRetentionPlans(violations); return { result, rows, written, ...finishKv() }; }
  finally { sql.exec = exec; finishKv(); }
}

/** Install the observer in the owner, but send from the client's I/O context.
 * Optional statement evidence contains SQL forms/plans and counters, never bindings. */
export async function measureGatewayRows<T>(gateway: Awaited<ReturnType<typeof enrollGateway>>, work: () => Promise<T>, traceStatements = false) {
  const finish = await runInDurableObject(gateway.stub, (_instance, state) => {
    const sql = state.storage.sql, exec = sql.exec;
    const finishKv = observeKv(state.storage.kv);
    let rows = 0, written=0;
    const statements: Array<{ statement: string; plan: string[]; rows: number; written: number }> = [];
    const violations=new Set<string>();
    sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
      for(const violation of captureRetentionPlan(exec.bind(sql),query,values)) violations.add(violation);
      const statement = query.replace(/\s+/g," ").trim();
      const trace = traceStatements ? { statement, plan: capturedRetentionQueries.get(statement) ?? [], rows: 0, written: 0 } : undefined;
      if (trace) statements.push(trace);
      const cursor = exec.call(sql, query, ...values) as SqlStorageCursor<R>;
      return observeSqlCursor(cursor, delta => { rows += delta; if (trace) trace.rows += delta; }, () => { throw new Error("incomplete_measurement"); },delta=>{written+=delta; if (trace) trace.written += delta;});
    };
    return () => { sql.exec = exec; const kv=finishKv(); assertRetentionPlans(violations); return { rows, written, ...kv, ...(traceStatements ? { statements } : {}) }; };
  });
  try {
    const result = await work();
    const counts = await runInDurableObject(gateway.stub, () => finish());
    return { result, ...counts };
  } finally { await runInDurableObject(gateway.stub, () => finish()); }
}
