// SPDX-License-Identifier: MIT
import { observeSqlCursor } from "../src/sql-budget";

export type QueryRead = { statement: string; plan: string[]; rows: number; calls: number };

/** Measure the actual projection, including helpers, without charging EXPLAIN. */
export function captureQueries<T>(sql: SqlStorage, work: () => T) {
  const exec = sql.exec;
  const queries = new Map<string, QueryRead>();
  let complete = true;
  sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
    const statement = query.replace(/\s+/g, " ").trim();
    let read = queries.get(statement);
    if (read === undefined) {
      const plan = exec.call(sql, `EXPLAIN QUERY PLAN ${query}`, ...values).toArray();
      read = { statement, plan: plan.map(row => String(row.detail)), rows: 0, calls: 0 };
      queries.set(statement, read);
    }
    read.calls++;
    const measured = read;
    return observeSqlCursor(exec.call(sql, query, ...values) as SqlStorageCursor<R>,
      delta => { measured.rows += delta; }, () => { complete = false; });
  };
  try {
    const result = work();
    if (!complete) throw new Error("alarm_plan_measurement_incomplete");
    return { result, rows: [...queries.values()].reduce((sum, row) => sum + row.rows, 0), queries: [...queries.values()] };
  } finally { sql.exec = exec; }
}

/** Retained history is large; physical media stays within its separate quota. */
export function seedAlarmHistory(sql: SqlStorage, channelId: string, now: number, count = 2000, liveMedia = 256) {
  const rows = `WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<${count})`;
  const expiry = now + 86_400_000;
  sql.exec(`${rows} INSERT INTO messages
    (channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
    SELECT ?,'history-'||x,'hermes','fixture',2,1,zeroblob(12),zeroblob(16),?,?,1 FROM n`, channelId, expiry, now);
  sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<3)
    INSERT INTO inbound_queue(buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
    SELECT 'pending-'||x,?,'pending-'||x,2,'app_to_hermes',1,zeroblob(12),zeroblob(16),?,?,1 FROM n`, channelId, expiry, now);
  sql.exec(`${rows} INSERT INTO app_events
    (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
    SELECT 'history-'||x,?,'message_created',?,'history-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,3,1 FROM n`, now, channelId, expiry);
  sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
    SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
  sql.exec(`${rows} INSERT INTO user_submissions
    (channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
    SELECT ?,'submission-'||x,'fixture','buffer-'||x,'history-'||x,x,? FROM n`, channelId, expiry);
  sql.exec(`${rows} INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
    SELECT 'request-'||x,?,'fixture','{}',? FROM n`, channelId, expiry);
  sql.exec(`INSERT INTO push_dispatches(sequence,payload_json,expires_at)
    SELECT sequence,'{}',expires_at FROM app_events`);
  sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
    SELECT sequence,(SELECT device_id FROM devices ORDER BY device_id LIMIT 1),?,expires_at,1 FROM app_events`, now + 30_000);
  // Old receipts outlive physical objects, just as in normal media cleanup.
  sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<${count - liveMedia}) INSERT INTO media_actions
    (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
    SELECT 'retired-media-'||x,NULL,'cancelled','device','generation',?,?,1 FROM n`, now - 1000, expiry);
  for (let i = 0; i < liveMedia; i++) {
    sql.exec(`INSERT INTO media_actions
      (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
      VALUES (?,?,'committed','device','generation',?,?,1)`, `live-action-${i}`, `live-media-${i}`, now, expiry);
    sql.exec(`INSERT INTO media_objects
      (media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,
       physical_attempt_id,envelope_key_version,r2_etag,created_at,expires_at,revision)
      VALUES (?,?,?,'READY_REFERENCED','hermes_to_app',1,32,?,1,'payload',?,?,1)`,
      `live-media-${i}`, `live-action-${i}`, `key-${i}`, `payload-${i}`, now, expiry);
    sql.exec(`INSERT INTO media_links(media_id,link_kind,link_id,expires_at)
      VALUES (?,'app_event',?,?)`, `live-media-${i}`, `history-${i + 1}`, expiry);
    sql.exec(`INSERT INTO media_object_writes
      (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,result_size,writer_may_exist,
       qualification_id,lifecycle_revision,object_revision,created_at,settled_at)
      VALUES (?,?,?,'INITIAL_MARKER','SETTLED',NULL,'initial',24,0,'fixture',1,1,?,?),
             (?,?,?,'PAYLOAD','SETTLED','initial','payload',32,0,'fixture',1,1,?,?)`,
      `initial-${i}`, `live-media-${i}`, `key-${i}`, now, now,
      `payload-${i}`, `live-media-${i}`, `key-${i}`, now, now);
  }
  for (let i = 0; i < 12; i++) {
    sql.exec(`INSERT INTO app_prompts
      (prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,
       state,owner_evidence,aad_version,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
      VALUES (?,? ,?,'fixture','approval','owner','connection','outdated','unknown',2,?,?,1,?,?,1)`,
      `prompt-${i}`, channelId, `prompt-message-${i}`, now, now + 60_000, now, expiry);
    sql.exec(`INSERT INTO app_prompt_answers
      (answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,device_id,device_generation,
       capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
      VALUES (?,?,?,?,'option','fixture','device','generation',1,?,?,'[]','outcome_unknown','{}',?,?,1)`,
      `answer-${i}`, `prompt-${i}`, channelId, `prompt-message-${i}`, `control-${i}`, `answer-buffer-${i}`, now, expiry);
    sql.exec(`INSERT INTO app_control_actions
      (client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,
       control_message_id,hermes_connection_nonce,state,created_at,expires_at)
      VALUES (?,'fixture',?,'device','generation',1,?,'connection','requested',?,?)`,
      `action-${i}`, channelId, `control-${i}`, now, expiry);
  }
}
