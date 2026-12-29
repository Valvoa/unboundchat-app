// SPDX-License-Identifier: MIT
import { setCloudMode } from "./cloud-mode-fixture";
import { runInDurableObject } from "cloudflare:test";
import { expect,it,vi } from "vitest";
import { MAX_RETAINED_BYTES } from "../src/retained-limits";
import { RetentionPressure } from "../src/retention-pressure";
import { loadGateway,fillEvents,privateCall } from "./retention-adversarial-fixture";
import { measureRows } from "./retention-incident-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { predecessor,fillOldBytes,OLD_BYTE_CAP,assertSqlLedger } from "./retention-upgrade-pressure";

it.each([Math.floor(255.9*1024*1024),OLD_BYTE_CAP])("starts an old-schema gateway at %i bytes, serves another channel and drains",async target=>{
  const load=await loadGateway(),{gateway,channels}=load;
  await setCloudMode(gateway.stub,"on");
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql;
      predecessor(sql,state.storage.kv);fillOldBytes(sql,load,target);
      const measured=await measureRows(sql,async()=>instance.testRunMigrations(),state.storage.kv);
      expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(25000);
      await instance.getStatus(gateway.access);
      if (target === OLD_BYTE_CAP) {
        // Migration metadata puts this valid predecessor above Free's cap.
        // Refuse atomically, then reclaim a bounded page before retrying.
        await expect(instance.submitUserMessage({...gateway.access,channelId:channels[19]!,clientMessageId:"new-after-upgrade",text:"hello"})).rejects.toMatchObject({ code:"cloud_storage_quota_exceeded" });
        expect(sql.exec("SELECT 1 FROM inbound_queue WHERE client_message_id='new-after-upgrade'").toArray()).toHaveLength(0);
        const cleanup = await measureRows(sql,()=>alarm(),state.storage.kv);
        expect(cleanup.rows+cleanup.kvReads).toBeLessThanOrEqual(25000);
      }
      await instance.submitUserMessage({...gateway.access,channelId:channels[19]!,clientMessageId:"new-after-upgrade",text:"hello"});
      expect(sql.exec("SELECT 1 FROM inbound_queue WHERE client_message_id='new-after-upgrade'").toArray()).toHaveLength(1);
      assertSqlLedger(sql);
      let pages=0,maxReads=0;
      while(Number(sql.exec("SELECT bytes FROM retained_totals").one().bytes)>=MAX_RETAINED_BYTES*.85) {
        const turn=await measureRows(sql,()=>alarm(),state.storage.kv);
        maxReads=Math.max(maxReads,turn.rows+turn.kvReads);
        expect(maxReads).toBeLessThanOrEqual(25000);expect(++pages).toBeLessThan(100);
        assertSqlLedger(sql);
      }
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_OLD_BYTES_UPGRADE "+JSON.stringify({target,upgradeReads:measured.rows+measured.kvReads,pages,maxReads,finalBytes:sql.exec("SELECT bytes FROM retained_totals").one().bytes}));
    });
  });
},120000);

it("keeps the next alarm after the last event until all saved pages are gone",async()=>{
  const load=await loadGateway(),{gateway,channels}=load;
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      let now=Date.now();const clock=vi.spyOn(Date,"now").mockImplementation(()=>now);
      try {
        const sql=state.storage.sql,pressure=new RetentionPressure(state.storage.kv);
        fillEvents(sql,load,1,1);sql.exec("UPDATE app_events SET expires_at=?",now-1);
        pressure.start(channels[0]!,now);pressure.save(channels[0]!,"events2",Array.from({length:5000},(_,i)=>i+1));
        pressure.stop(channels[0]!);
        await alarm();
        expect(sql.exec("SELECT 1 FROM app_events LIMIT 1").toArray()).toHaveLength(0);
        expect(pressure.hasGarbage()).toBe(true);
        let turns=0;
        while(pressure.hasGarbage()) {
          const due=privateCall<import("../src/retention-cleanup").RetentionCleanup>(instance,"cleanup").due();
          const scheduled=await state.storage.getAlarm();
          expect(scheduled,"pending cleanup lost its next alarm").not.toBeNull();
          expect(scheduled!,"pending cleanup alarm exceeds its deadline").toBeLessThanOrEqual(due);
          now=scheduled!;await alarm();expect(++turns).toBeLessThan(20);
        }
        assertSqlLedger(sql);
      } finally {clock.mockRestore();}
    });
  });
});
