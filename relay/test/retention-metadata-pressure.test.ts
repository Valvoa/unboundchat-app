// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect,it } from "vitest";
import { withCleanupBudget } from "../src/retention-cleanup";
import { RetentionPushCounts } from "../src/retention-push-counts";
import { budgetSql } from "../src/sql-budget";
import { MAX_RETAINED_BYTES } from "../src/retained-limits";
import { CLEANUP_METADATA_BYTES } from "../src/retention-guards";
import { loadGateway,fillEvents,fillReceipt,privateCall } from "./retention-adversarial-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { predecessor,fillOldBytes,OLD_BYTE_CAP,assertSqlLedger } from "./retention-upgrade-pressure";

it("all cleanup owners can write at simultaneous old byte, event and receipt caps",async()=>{
  const load=await loadGateway(),{gateway,channels,devices}=load;
  for(let i=20;i<32;i++) channels.push((await gateway.stub.createChannel({...gateway.access,displayName:"Metadata "+i})).channelId);
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      predecessor(sql,state.storage.kv);
      fillEvents(sql,load,100000,1);fillReceipt(sql,load,"app_control_actions");
      const ids=Array.from({length:100},(_,i)=>`00000000-0000-4000-8000-${String(i).padStart(12,"0")}`);
      for(const [i,id] of ids.entries()) sql.exec("INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision) VALUES(?,?,?,?,1)",i+1,id,now,now+86400000);
      fillOldBytes(sql,load,OLD_BYTE_CAP,100000);
      instance.testRunMigrations();
      const counts=new RetentionPushCounts(sql);
      while(counts.pending()) counts.advance();
      const run=budgetSql(sql),device=devices[0]!;
      expect(sql.exec("SELECT events,receipts FROM retained_totals").one()).toEqual({events:100000,receipts:100000});
      // Maximum retained device/channel pairs, including historical device IDs.
      for(const id of ids) {
        expect(counts.exact(id)).toBe(1);
        run.exec("INSERT INTO retention_push_backfills VALUES(?,?,1,0,100000,?)",id,device.deviceGeneration,now+1000);
        run.exec("INSERT INTO push_terminal_failure_state VALUES(?,?,1,1,?,NULL,NULL)",id,device.deviceGeneration,now);
        for(const channel of channels) run.exec("INSERT INTO history_gap_counts(device_id,channel_id,device_generation,from_cursor,through_cursor,message_count) VALUES(?,?,?,0,1,1)",id,channel,device.deviceGeneration);
      }
      for(const channel of channels) {
        run.exec("INSERT INTO retention_deleted_channels VALUES(?,NULL,?)",channel,now+1000);
        run.exec("INSERT INTO retention_push_supersessions VALUES(?,100001,?)",channel,now+1000);
      }
      run.exec("INSERT INTO rate_windows VALUES('cleanup-test',?,1)",now);
      run.exec("UPDATE retention_cleanup SET cursor=1,due=?",now+1000);
      // Fixed-charge updates work too, even though payload slots are full.
      run.exec("UPDATE history_gap_counts SET message_count=2");
      run.exec("UPDATE retention_push_counts SET delivery_count=delivery_count WHERE device_id!=''");
      const charged=Number(sql.exec("SELECT bytes FROM retained_totals").one().bytes)-OLD_BYTE_CAP;
      expect(charged).toBeLessThan(CLEANUP_METADATA_BYTES);
      const credit=Number(sql.exec("SELECT bytes FROM retention_admission WHERE channel_id=''").one().bytes);
      const room=MAX_RETAINED_BYTES+CLEANUP_METADATA_BYTES+credit-Number(sql.exec("SELECT bytes FROM retained_totals").one().bytes);
      expect(()=>run.exec("INSERT INTO rate_windows VALUES(?,0,0)","x".repeat(room+1))).toThrow("retained_byte_quota_exceeded");
      expect(()=>run.exec(`INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        VALUES('cannot-use-metadata-room',?,'message_created',?,'blocked','hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1)`,now,channels[0]!,now+86400000)).toThrow(/quota_exceeded/);
      run.exec("UPDATE gateway_meta SET revision=revision+1");
      run.exec("UPDATE devices SET expires_at=expires_at+1");
      run.exec("UPDATE push_provider_admission SET failure_count=1");
      run.exec("UPDATE push_failure_coverage SET coverage_started_at=coverage_started_at");
      withCleanupBudget(()=>privateCall(instance,"commitAlarmMutation",()=>privateCall(instance,"removeRetainedEvent",
        sql.exec("SELECT sequence,event_id,channel_id,message_id,snapshot_count FROM app_events WHERE sequence=1").one(),now)));
      expect(sql.exec("SELECT events FROM retained_totals").one().events).toBe(99999);
      assertSqlLedger(sql);
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_METADATA_PRESSURE_OK "+JSON.stringify({oldBytes:OLD_BYTE_CAP,events:100000,receipts:100000,deviceRecords:100,channels:32,metadataBytes:charged,metadataAllowance:CLEANUP_METADATA_BYTES}));
    });
  });
},120000);
