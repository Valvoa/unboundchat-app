// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { RetentionPressure } from "../src/retention-pressure";
import type { RetentionCleanup } from "../src/retention-cleanup";
import { assertLedgerAndLinks, snapshot } from "./retention-invariant-fixture";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";

it("rolls back content, receipts, gaps, scan pages and ledger after a second deletion throws", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Rollback" });
  await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<4)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'rollback-'||x,?,'message_created',?,'rollback-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1 FROM n`, now, channel.channelId, now+86400000);
      sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
      const before = snapshot(sql), beforeKv = [...state.storage.kv.list()];
      const exec = sql.exec;
      let deleted = 0;
      sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...bindings: SqlStorageValue[]) {
        if (query==="DELETE FROM app_events WHERE sequence=?" && ++deleted===2) throw new Error("forced_halfway_delete");
        return exec.call(sql,query,...bindings) as SqlStorageCursor<T>;
      };
      const run = () => Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[() => {
        const cleanup = Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        expect(cleanup.evictOne(channel.channelId,now)).toBe(true);
        expect(cleanup.evictOne(channel.channelId,now)).toBe(true);
      }]);
      try {
        expect(run).toThrow("forced_halfway_delete");
        expect(deleted).toBe(2);
        expect(snapshot(sql),"J: SQL work escaped rollback").toEqual(before);
        expect([...state.storage.kv.list()],"J: saved ranks or gaps escaped rollback").toEqual(beforeKv);
        assertLedgerAndLinks(snapshot(sql));
      } finally { sql.exec=exec; }
      expect(run).not.toThrow();
      expect(sql.exec("SELECT events FROM retained_totals").one().events).toBe(2);
      expect(new RetentionPressure(state.storage.kv).active(channel.channelId)).toBe(true);
      assertLedgerAndLinks(snapshot(sql));
    });
  });
});
