// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { connectStockFixtureHermes } from "./stock-fixture";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { measureRows } from "./retention-incident-fixture";
import { assertCleanupAlarm, assertLedgerAndLinks, assertLiveWorkSurvives, fuzzLimits, injectLimits, rng, snapshot } from "./retention-invariant-fixture";

export async function bytePressureWalk(base: number): Promise<void> {
  const random = rng(base), gateway = await enrollGateway();
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  const channels: string[] = [];
  for (let i=0;i<4;i++) channels.push((await gateway.stub.createChannel({ ...gateway.access, displayName: "Bytes "+i })).channelId);
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  await gateway.stub.registerDevice({ ...gateway.access, deviceId:crypto.randomUUID() });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, ...device, expectedRevision: 0, capabilities: ["interactive_prompts"] });
  await withControlledGatewayAlarms(gateway, async alarm => {
    const socket = await connectStockFixtureHermes(gateway);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" }); await socket.next();
      await runInDurableObject(gateway.stub, async (instance, state) => {
        const sql = state.storage.sql, oracle = { exec: sql.exec.bind(sql) }, server = state.getWebSockets("hermes")[0]!;
        const limits = { ...fuzzLimits, events: 1000, channelEvents: 1000, receipts: 4000, channelReceipts: 1000,
          bytes: 128*1024, channelBytes: 12*1024 };
        injectLimits(instance, sql, limits);
        let serial = 0, result: { success: boolean } | undefined;
        const originalSend = server.send.bind(server), exec = sql.exec;
        let byteFailures = 0;
        sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...bindings: SqlStorageValue[]) {
          try { return exec.call(sql,query,...bindings) as SqlStorageCursor<T>; }
          catch (error) {
            if (error instanceof Error && /retained_byte_quota_exceeded|channel_retention_quota_exceeded/.test(error.message)) byteFailures++;
            throw error;
          }
        };
        server.send = data => {
          if (typeof data==="string") for (const line of data.trim().split("\n")) {
            const frame = JSON.parse(line) as { type?: string; result?: typeof result };
            if (frame.type==="outbound_result") result=frame.result;
          }
          originalSend(data);
        };
        const send = async (channel: string, prompt = false) => {
          result=undefined;
          const id = (++serial).toString(16).padStart(32,"0");
          await instance.webSocketMessage(server,JSON.stringify({ type: "outbound",requestId:id,action:prompt ? {
            op:"prompt",chat_id:channel,content:"Approve?",prompt_kind:"approval",prompt_id:"abcdef.00000001",timeout_s:3600,
            options:[{id:"once",label:"Allow Once",style:"primary"},{id:"deny",label:"Deny",style:"danger"}],reply_to:null,metadata:{},
          } : {op:"send",chat_id:channel,content:"x".repeat(300+random(1500))} }));
          expect(result, `byte pressure must still admit history writes: step=${serial} usage=${JSON.stringify(snapshot(oracle).retained_usage!.map(row=>({events:row.events,receipts:row.receipts,bytes:row.bytes})))}`).toMatchObject({success:true});
          if (!prompt) {
            const throughCursor = oracle.exec<{ sequence:number }>("SELECT sequence FROM app_events ORDER BY sequence DESC LIMIT 1").one().sequence;
            await instance.acknowledge({ ...gateway.access,...device,throughCursor });
          }
        };
        try {
          await instance.submitUserMessage({ ...gateway.access,channelId:channels[0]!,clientMessageId:crypto.randomUUID(),text:"live queued text" });
          await send(channels[0]!,true);
          const prompt = snapshot(oracle).app_prompts![0]!;
          await instance.submitPromptAnswer({ ...gateway.access,...device,capabilityRevision:profile.capabilityRevision,
            acceptedCapabilities:[...fixedBaseV2Capabilities,"interactive_prompts"],type:"answer_prompt",channelId:channels[0]!,
            promptId:String(prompt.prompt_id),promptMessageId:String(prompt.prompt_message_id),optionId:"once",answerId:crypto.randomUUID() });
          const protectedWork = snapshot(oracle);
          expect(protectedWork.inbound_queue!.length).toBeGreaterThanOrEqual(2);
          expect(protectedWork.app_prompt_answers).toHaveLength(1);
          let maxReads = 0, maxBytes = 0;
          for (let step=0;step<120;step++) {
            const before = snapshot(oracle);
            const measured = await measureRows(sql, async () => {
              if (random(4)===0) await alarm(); else await send(channels[1+random(3)]!);
            },state.storage.kv);
            maxReads = Math.max(maxReads,measured.rows+measured.kvReads);
            expect(measured.rows+measured.kvReads,"D: byte-pressure step reads").toBeLessThanOrEqual(25000);
            const after = snapshot(oracle);
            await assertCleanupAlarm(instance,state);
            assertLiveWorkSurvives(before,after,Date.now());
            assertLiveWorkSurvives(protectedWork,after,Date.now());
            assertLedgerAndLinks(after);
            maxBytes = Math.max(maxBytes,Number(after.retained_totals![0]!.bytes));
            expect(after.app_events!.length,"byte pressure must precede event pressure").toBeLessThan(limits.events);
            const credits = new Map(after.retention_admission!.map(row=>[String(row.channel_id),Number(row.bytes)]));
            expect(Number(after.retained_totals![0]!.bytes)).toBeLessThanOrEqual(limits.bytes-65536+(credits.get("") ?? 0));
            for (const usage of after.retained_usage!.filter(row=>row.channel_id!=="")) expect(Number(usage.bytes)).toBeLessThanOrEqual(limits.channelBytes+(credits.get(String(usage.channel_id)) ?? 0));
          }
          expect(byteFailures,"small byte caps were never reached").toBeGreaterThan(0);
          (Reflect.get(globalThis,"__console") as Console ?? console).warn(`RETENTION_BYTE_FUZZ_OK base=${base} steps=120 bytePressure=${byteFailures} maxReads=${maxReads} maxBytes=${maxBytes}`);
        } finally { server.send=originalSend; sql.exec=exec; }
      });
    } finally { socket.close(); }
  });
}
