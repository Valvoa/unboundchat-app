// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { withCleanupBudget, type RetentionCleanup } from "../src/retention-cleanup";
import { RetentionPressure } from "../src/retention-pressure";
import { fuzzLimits, injectLimits } from "./retention-invariant-fixture";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";

it("sleeps after a full pressure pass cannot delete active-device debt; ACK wakes it", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Active debt" });
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql;
      let now = Date.now();
      const clock = vi.spyOn(Date, "now").mockImplementation(() => now);
      try {
        injectLimits(instance, sql);
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<8)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'idle-'||x,?,'message_created',?,'idle-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1 FROM n`, now, channel.channelId, now+86400000);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT sequence,?,0,? FROM app_events`, device.deviceId, device.deviceGeneration);
        const pressure = new RetentionPressure(state.storage.kv);
        pressure.start(channel.channelId, now);
        const cleanup = Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        let emptyChain = 0;
        for (let i=0;i<12;i++) {
          now += 1000;
          withCleanupBudget(() => cleanup.drainPressure(now));
          if ((cleanup.pressureDue() ?? Infinity)<=now+1000) emptyChain++; else break;
        }
        expect(emptyChain,"H: no-progress alarm chain must stop after a full pass").toBeLessThanOrEqual(8);
        expect(sql.exec("SELECT events FROM retained_usage WHERE channel_id=?",channel.channelId).one().events).toBe(fuzzLimits.channelEvents);
        cleanup.refreshPressure(now);
        expect(cleanup.pressureDue()).toBe(now+1000);
      } finally { clock.mockRestore(); }
    });
  });
});

it("rebuilds the saved prefix when a device becomes inactive during discovery",async()=> {
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Expiry during pages"});
  for (let i=0;i<2;i++) await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async()=> {
    await runInDurableObject(gateway.stub,(instance,state)=> {
      const sql=state.storage.sql;
      let now=Date.now();
      const clock=vi.spyOn(Date,"now").mockImplementation(()=>now);
      try {
        injectLimits(instance,sql,{...fuzzLimits,events:1200,channelEvents:600});
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<600)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'transition-'||x,?,'message_created',?,'transition-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,2,1 FROM n`,now,channel.channelId,now+86400000);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
        sql.exec("UPDATE devices SET expires_at=?",now+21*86400000+1000);
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        new RetentionPressure(state.storage.kv).start(channel.channelId,now);
        withCleanupBudget(()=>cleanup.drainPressure(now));
        now+=2000;
        for (let page=0;page<6;page++) withCleanupBudget(()=>cleanup.drainPressure(now));
        expect(sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray(),"expiry change must rebuild the saved prefix before choosing younger history").toHaveLength(0);
        expect(sql.exec("SELECT events FROM retained_usage WHERE channel_id=?",channel.channelId).one().events).toBeLessThanOrEqual(510);
      } finally {clock.mockRestore();}
    });
  });
});
