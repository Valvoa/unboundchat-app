// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { MAX_CHANNEL_RETAINED_BYTES } from "../src/retained-limits";
import { withSqlBudget } from "../src/sql-budget";
import { withControlledGatewayAlarms } from "./helpers";
import { incidentFixture, measureRows } from "./retention-incident-fixture";

it("bounds reads across write retries and an incident alarm while another channel works", async () => {
  const { gateway, channel, other } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async alarm => {
    const [counts, otherResult] = await Promise.all([runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      for (let i=0;;i++) {
        const before = sql.exec<{ bytes: number }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes;
        if (MAX_CHANNEL_RETAINED_BYTES-before<500000) {
          sql.exec("UPDATE messages SET ciphertext=zeroblob(?) WHERE channel_id=? AND message_id='padding-0'", 400000+MAX_CHANNEL_RETAINED_BYTES-before, channel.channelId);
          break;
        }
        sql.exec(`INSERT INTO messages(channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
          VALUES (?,?,'hermes','fixture',2,1,zeroblob(12),zeroblob(400000),?,?,1)`, channel.channelId, 'padding-'+i, now+86400000, now);
      }
      const write = await measureRows(sql, () => withSqlBudget("fetch", () => instance.submitUserMessage({
        ...gateway.access, channelId: channel.channelId, clientMessageId: "large-new", text: "x".repeat(4000),
      })));
      console.log("retention-incident-write", JSON.stringify({ rowsRead: write.rows, rowsWritten: write.written }));
      expect(write.result.channelId).toBe(channel.channelId);
      expect(write.rows).toBeLessThanOrEqual(25000);
      sql.exec("UPDATE retention_cleanup SET due=0");
      const cleanup = await measureRows(sql, () => alarm());
      console.log("retention-incident-alarm", JSON.stringify({ rowsRead: cleanup.rows, rowsWritten: cleanup.written }));
      expect(cleanup.rows).toBeLessThanOrEqual(25000);
      sql.exec("UPDATE retention_cleanup SET cursor=4300,due=0");
      // Concurrent quiet-channel inserts must not change this removal count.
      const before = sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events WHERE channel_id=?", channel.channelId).one().n;
      const inactive = await measureRows(sql, () => alarm());
      expect(inactive.rows).toBeLessThanOrEqual(25000);
      expect(before-sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events WHERE channel_id=?", channel.channelId).one().n).toBe(200);
      return { write: write.rows, activePageAlarm: cleanup.rows, inactivePageAlarm: inactive.rows };
    }), gateway.stub.submitUserMessage({ ...gateway.access, channelId: other.channelId,
      clientMessageId: "other-still-works", text: "hi" })]);
    console.log("retention-incident-reads", JSON.stringify(counts));
    expect(otherResult).toMatchObject({ channelId: other.channelId });
  });
}, 60000);

it("rechecks receipts freed by event eviction without rescanning the receipt table", async () => {
  const { gateway, channel } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql;
      sql.exec(`INSERT INTO user_submissions(channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
        SELECT channel_id,message_id,'fixture',event_id,event_id,sequence,expires_at FROM app_events`);
      const measured = await measureRows(sql, () => instance.submitUserMessage({ ...gateway.access,
        channelId: channel.channelId, clientMessageId: "both-caps", text: "new message" }));
      expect(measured.result.channelId).toBe(channel.channelId);
      expect(measured.rows).toBeLessThanOrEqual(25000);
    });
  });
}, 60000);

it("bounds protection probes when the same channel holds old prompt answers", async () => {
  const { gateway, channel } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<500)
        INSERT INTO app_prompt_answers(answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,device_id,device_generation,capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
        SELECT 'answer-'||x,'prompt-'||x,?,'prompt-message-'||x,'option','fixture','device','generation',1,'answer-control-'||x,'answer-buffer-'||x,'[]','acknowledged','{}',?,?,1 FROM n`, channel.channelId, now, now+86400000);
      const measured = await measureRows(sql, () => instance.submitUserMessage({ ...gateway.access,
        channelId: channel.channelId, clientMessageId: "answers-present", text: "new message" }));
      expect(measured.rows).toBeLessThanOrEqual(25000);
    });
  });
}, 60000);

it("bounds alarms with ten device debts per event", async () => {
  const { gateway,channel }=await incidentFixture();
  await withControlledGatewayAlarms(gateway,async alarm=> {
    for (let i=0;i<7;i++) await seedLegacyDevice(gateway);
    await runInDurableObject(gateway.stub,(_instance,state)=> {
      const sql=state.storage.sql;
      sql.exec("DELETE FROM event_recipients WHERE event_sequence>4000");
      sql.exec("DELETE FROM app_events WHERE sequence>4000");
      sql.exec(`INSERT OR IGNORE INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
      sql.exec("UPDATE app_events SET snapshot_count=10");
      sql.exec("UPDATE event_recipients SET acknowledged=0");
      sql.exec("UPDATE devices SET expires_at=?",Date.now()+20*86400000);
      sql.exec("UPDATE retention_cleanup SET due=0");
    });
    const alarms: number[]=[];
    for (let i=0;i<8;i++) {
      const result=await runInDurableObject(gateway.stub,async (_instance,state)=> {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        return measureRows(state.storage.sql,()=>alarm(),state.storage.kv);
      });
      alarms.push(result.rows+result.kvReads);
      expect(result.rows+result.kvReads,"ten-device alarm reads").toBeLessThanOrEqual(25000);
    }
    console.log("retention-ten-device-alarms",JSON.stringify(alarms));
  });
},60000);
