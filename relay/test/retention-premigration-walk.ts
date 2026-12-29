// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect } from "vitest";
import { retainedLimits, type RetainedLimits } from "../src/retained-limits";
import { loadGateway,fillEvents,sequence } from "./retention-adversarial-fixture";
import { assertSqlLedger,fillOldBytes,OLD_BYTE_CAP,predecessor } from "./retention-upgrade-pressure";
import { assertCleanupAlarm, fuzzLimits,injectLimits,rng } from "./retention-invariant-fixture";
import { measureRows } from "./retention-incident-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { CLOUD_FREE_BYTES, CloudPlanError } from "../src/grants/cloud-plan";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export async function preMigrationWalk(seed:number,full=false,check?:(operation:string,meter:Meter,bound?:number)=>void):Promise<void> {
  const random=rng(seed);let cases=0,maxReads=0;
  for(const kind of ["events","receipts","bytes"] as const) for(const scope of ["channel","gateway"] as const) {
    const load=await loadGateway(),{gateway,channels}=load;
    const limits:RetainedLimits=full || kind==="bytes" ? retainedLimits : fuzzLimits;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now(),channel=channels[0]!;
        predecessor(sql,state.storage.kv);injectLimits(instance,sql,limits);
        const owner=scope==="channel" ? {...load,channels:Array<string>(20).fill(channel)} : load;
        if(kind==="events") {
          fillEvents(sql,owner,scope==="channel" ? limits.channelEvents : limits.events,1);
          sql.exec("UPDATE event_recipients SET acknowledged=1");
        } else if(kind==="receipts") {
          const count=scope==="channel" ? limits.channelReceipts : limits.receipts;
          sql.exec(`${sequence(count)} INSERT INTO app_control_actions(client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
            SELECT 'old-'||x,'f',json_extract(?,'$['||((x-1)%20)||']'),'device','generation',1,'c'||x,'connection','requested','{}',?,? FROM n`,JSON.stringify(owner.channels),now,now+86400000);
          expect(sql.exec("SELECT receipts FROM retained_totals").one().receipts).toBe(count);
        } else if(scope==="gateway") fillOldBytes(sql,owner,random(2) ? OLD_BYTE_CAP : Math.floor(255.9*1024*1024));
        else {
          fillEvents(sql,owner,128,1);sql.exec("UPDATE event_recipients SET acknowledged=1");
          const total=Number(sql.exec("SELECT bytes FROM retained_totals").one().bytes),used=Number(sql.exec("SELECT bytes FROM retained_usage WHERE channel_id=?",channel).one().bytes);
          fillOldBytes(sql,owner,total+limits.channelBytes-used,128);
          expect(sql.exec("SELECT bytes FROM retained_usage WHERE channel_id=?",channel).one().bytes).toBe(limits.channelBytes);
        }
        const name=`pre-migration-${full ? "full" : seed}-${scope}-${kind}`;
        const upgrade=await measureRows(sql,async()=>instance.testRunMigrations(),state.storage.kv);
        // Reinstall injected ceilings on newly added guards, retaining old ones.
        injectLimits(instance,sql,limits);
        check?.(name+"-upgrade",upgrade);maxReads=Math.max(maxReads,upgrade.rows+upgrade.kvReads);
        expect(upgrade.rows+upgrade.kvReads).toBeLessThanOrEqual(25000);
        assertSqlLedger(sql);
        for(let step=0;step<8;step++) {
          const turn=await measureRows(sql,async()=>{
            if(step===0) await instance.getStatus(gateway.access);
            else if(step===1 || random(3)!==0) {
              try { await instance.submitUserMessage({...gateway.access,channelId:step===1 ? channels[19]! : channel,clientMessageId:`upgrade-${step}`,text:"new"}); }
              catch(error) {
                // A predecessor at its exact cap gains metered migration
                // metadata. Free must refuse growth until cleanup frees room.
                expect(kind).toBe("bytes");
                expect(Number(sql.exec("SELECT bytes FROM retained_totals WHERE singleton=1").one().bytes)).toBeGreaterThan(CLOUD_FREE_BYTES);
                expect(error).toBeInstanceOf(CloudPlanError);
                expect((error as CloudPlanError).code).toBe("cloud_storage_quota_exceeded");
                await alarm();
              }
            }
            else await alarm();
          },state.storage.kv);
          maxReads=Math.max(maxReads,turn.rows+turn.kvReads);check?.(name+"-step-"+step,turn);
          expect(turn.rows+turn.kvReads).toBeLessThanOrEqual(25000);
          try { await assertCleanupAlarm(instance,state); } catch (error) { throw new Error(`${name}-step-${step}`, {cause:error}); }
        }
        assertSqlLedger(sql);cases++;
      });
    });
  }
  (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_PREMIGRATION_FUZZ_OK "+JSON.stringify({seed,full,cases,maxReads}));
}
