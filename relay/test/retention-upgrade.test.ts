// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { downgradeRetentionCleanupFixture, downgradeRetentionAdmissionFixture } from "./retained-history-legacy-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { incidentFixture, measureRows } from "./retention-incident-fixture";

it.each(["app_prompts","app_prompt_answers","app_control_actions","outbound_requests"])("measures the largest valid upgrade: 100000 events and 100000 %s receipts", async (fullTable) => {
  const { gateway, channel, other } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async () => {
    const extra: string[] = [];
    for (let i=0;i<8;i++) extra.push((await gateway.stub.createChannel({ ...gateway.access,displayName:"Full gateway "+i })).channelId);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      const ids=JSON.stringify([channel.channelId,other.channelId,...extra]);
      const small = `WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<100000)`;
      const owner = `json_extract(?,'$[' || ((x-1)%10) || ']')`;
      if(fullTable==="outbound_requests") sql.exec(`${small} INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
        SELECT 'receipt-'||x,${owner},'fixture','{}',? FROM n`,ids,now+86400000);
      if(fullTable==="app_prompts") sql.exec(`${small} INSERT INTO app_prompts(prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,aad_version,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
        SELECT 'prompt-'||x,${owner},'prompt-message-'||x,'fixture','approval','owner','connection','acknowledged','unknown',2,?,?,1,?,?,1 FROM n`, ids, now, now+60000, now, now+86400000);
      if(fullTable==="app_prompt_answers") sql.exec(`${small} INSERT INTO app_prompt_answers(answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,device_id,device_generation,capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
        SELECT 'answer-'||x,'prompt-'||x,${owner},'prompt-message-'||x,'option','fixture','device','generation',1,'answer-control-'||x,'answer-buffer-'||x,'[]','acknowledged','{}',?,?,1 FROM n`, ids, now, now+86400000);
      if(fullTable==="app_control_actions") sql.exec(`${small} INSERT INTO app_control_actions(client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
        SELECT 'action-'||x,'fixture',${owner},'device','generation',1,'control-'||x,'connection','requested','{}',?,? FROM n`, ids, now, now+86400000);
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1000) INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'other-'||x,?,'message_created',?,'other-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,0,1 FROM n`, now, other.channelId, now+86400000);
      for (const id of [...extra,other.channelId]) sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<?)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT ?||x,?,'message_created',?,?||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,3,1 FROM n`,id===other.channelId ? 9000 : 10000,id,now,id,id,now+86400000);
      sql.exec(`INSERT OR IGNORE INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d WHERE e.sequence>11000`);
      downgradeRetentionCleanupFixture(sql);
      downgradeRetentionAdmissionFixture(sql,state.storage.kv);
      sql.exec("DROP INDEX retention_answers_message");
      sql.exec("DROP INDEX retention_outbound_channel");
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) sql.exec(`DROP INDEX IF EXISTS retention_${table}_channel`);
    });
    const measured = await runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql;
      const originalExec = sql.exec;
      const exec = originalExec.bind(sql);
      const indexes: { name: string; table: string; inputRows: number; rowsRead: number }[] = [];
      // Account native index construction separately from query/JS work. Each
      // missing index may visit its quota-bounded input exactly once.
      sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
        const index = /^CREATE INDEX(?: IF NOT EXISTS)? (\w+) ON (\w+)\(/i.exec(query);
        const missing = index !== null && exec(
          "SELECT 1 FROM sqlite_master WHERE type='index' AND name=?", index[1]!,
        ).toArray().length === 0;
        const cursor = exec<R>(query, ...values);
        if (missing) {
          indexes.push({
            name: index[1]!, table: index[2]!,
            inputRows: Number(exec(`SELECT COUNT(*) AS n FROM ${index[2]!}`).one().n),
            rowsRead: cursor.rowsRead,
          });
        }
        return cursor;
      };
      try {
        const result = await measureRows(sql, async () => instance.testRunMigrations(), state.storage.kv);
        expect(exec("SELECT COUNT(*) AS n FROM app_events").one().n).toBe(100000);
        expect(exec("SELECT events FROM retained_totals").one().events).toBe(100000);
        expect(exec(`SELECT COUNT(*) AS n FROM ${fullTable}`).one().n).toBe(100000);
        return { rowsRead: result.rows, kvReads: result.kvReads, indexes };
      } finally {
        sql.exec = originalExec;
      }
    });
    const expectedIndexes = [
      ["retention_app_prompts_channel", "app_prompts"],
      ["retention_app_prompt_answers_channel", "app_prompt_answers"],
      ["retention_app_control_actions_channel", "app_control_actions"],
      ["retention_answers_message", "app_prompt_answers"],
      ["retention_outbound_channel", "outbound_requests"],
    ];
    for (const [name, table] of expectedIndexes) {
      expect(measured.indexes.find(index => index.name === name)).toMatchObject({
        table, inputRows: table === fullTable ? 100000 : 0,
      });
    }
    expect(measured.indexes.reduce((sum, index) => sum + index.inputRows, 0))
      .toBe(fullTable === "app_prompt_answers" ? 200000 : 100000);
    const nativeReads = measured.indexes.reduce((sum, index) => sum + index.rowsRead, 0);
    expect(measured.rowsRead - nativeReads + measured.kvReads,
      "migration query work must stay within its 25000-row budget").toBeLessThanOrEqual(25000);
    console.warn("retention-upgrade", JSON.stringify({ table: fullTable, ...measured }));
  });
}, 30000);
