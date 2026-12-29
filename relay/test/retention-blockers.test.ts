// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { runInDurableObject } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { RetentionPressure } from "../src/retention-pressure";
import { withCleanupBudget, type RetentionCleanup } from "../src/retention-cleanup";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { fuzzLimits, injectLimits } from "./retention-invariant-fixture";
import { incidentFixture, measureGatewayRows } from "./retention-incident-fixture";

it("B: an alarm below the cap preserves history still owed to an active device", async () => {
  const { gateway, channel } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async alarm => {
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const sql = state.storage.sql;
      sql.exec("DELETE FROM event_recipients WHERE event_sequence=10000");
      sql.exec("DELETE FROM app_events WHERE sequence=10000");
      sql.exec("UPDATE event_recipients SET acknowledged=0 WHERE device_id=(SELECT device_id FROM devices ORDER BY expires_at DESC LIMIT 1)");
      new RetentionPressure(state.storage.kv).start(channel.channelId, Date.now());
    });
    await runInDurableObject(gateway.stub, () => alarm());
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT events FROM retained_usage WHERE channel_id=?", channel.channelId).one().events,
        "B: background drain deleted active-device debt below the hard cap").toBe(9999);
    });
  });
}, 60000);

it.each(["saved-list", "refused-write"])("E: %s pressure recovers when prompt protection ends", async mode => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Protected receipts" });
  await withControlledGatewayAlarms(gateway, async alarm => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      sql.exec(`INSERT INTO app_prompts(prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,aad_version,key_version,nonce,ciphertext,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
        VALUES ('prompt',?,'protected','fixture','approval','owner','connection','open','matching',2,1,zeroblob(12),zeroblob(16),?,?,1,?,?,1)`,
        channel.channelId, now, now+60000, now, now+86400000);
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
        INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
        SELECT 'receipt-'||x,?,'fixture','{"message_id":"protected"}',? FROM n`, channel.channelId, now+86400000);
      const cleanup = Reflect.apply(Reflect.get(instance, "cleanup"), instance, []) as RetentionCleanup;
      new RetentionPressure(state.storage.kv).start(channel.channelId,now);
      for (let page=0;page<60;page++) withCleanupBudget(()=>cleanup.drainPressure(now));
      if (mode === "saved-list") expect(withCleanupBudget(() => cleanup.evictOne(channel.channelId, now))).toBe(false);
      else await expect(instance.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
        clientMessageId: "protected-refusal", text: "new" })).rejects.toThrow("channel_retention_quota_exceeded");
      // Synthetic ciphertext cannot be decrypted. Close the stored prompt
      // exactly as expiry does, then exercise real alarm recovery.
      sql.exec("UPDATE app_prompts SET key_version=NULL,nonce=NULL,ciphertext=NULL,state='response_window_closed'");
      cleanup.invalidatePressure(channel.channelId);
    });
    for (let i=0;i<60;i++) await runInDurableObject(gateway.stub, () => alarm());
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT receipts FROM retained_usage WHERE channel_id=?", channel.channelId).one().receipts,
        "E: newly safe receipts stayed outside the saved lists").toBeLessThanOrEqual(8500);
    });
  });
}, 60000);

it("A: gateway event pressure evicts fairly before retrying a real socket send", async () => {
  const gateway = await enrollGateway();
  const channels: { channelId: string }[] = [];
  for (let i=0;i<11;i++) channels.push(await gateway.stub.createChannel({ ...gateway.access, displayName: "Fair "+i }));
  const devices = [crypto.randomUUID(),crypto.randomUUID(),crypto.randomUUID()];
  for (const deviceId of devices) await seedLegacyDevice(gateway, deviceId);
  await withControlledGatewayAlarms(gateway, async alarm => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const [i, channel] of channels.slice(0,10).entries()) state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT ?||x,?,'message_created',?,?||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,3,1 FROM n`,
          'global-'+i+'-', Date.now(), channel.channelId, 'global-'+i+'-', Date.now()+86400000);
        state.storage.sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT e.sequence,d.device_id,CASE WHEN e.sequence=10001 OR (e.sequence=20001 AND d.device_id!=?) OR
            (e.sequence NOT IN (10001,20001) AND d.device_id!=?) THEN 1 ELSE 0 END,d.device_generation
          FROM app_events e CROSS JOIN devices d`, devices[2]!,devices[0]!);
        state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", Date.now()+20*86400000,devices[2]!);
      });
      const measured = await measureGatewayRows(gateway, async () => {
        socket.send({ type: "outbound", requestId: "gateway-full", action: {
          op: "send", chat_id: channels[10]!.channelId, content: "new message",
        } });
        return socket.next(15000);
      });
      expect(measured.result, "A: gateway quota skipped history eviction").toMatchObject({ result: { success: true } });
      console.log("retention-gateway-first-write", JSON.stringify({ rows: measured.rows, kvReads: measured.kvReads }));
      expect(measured.rows+measured.kvReads, "first gateway-cap write is bounded, including ranking").toBeLessThanOrEqual(25000);
      const next50: { sql:number; kv:number }[] = [];
      for (let i=0;i<50;i++) {
        const next = await measureGatewayRows(gateway,async()=> {
          socket.send({type:"outbound",requestId:"gateway-pending-"+i,action:{op:"send",chat_id:channels[10]!.channelId,content:"next message"}});
          return socket.next(15000);
        });
        expect(next.result).toMatchObject({result:{success:true}});
        expect(next.rows+next.kvReads,"pending gateway ranking admits the next 50 writes within the bound").toBeLessThanOrEqual(25000);
        next50.push({sql:next.rows,kv:next.kvReads});
      }
      console.log("retention-gateway-next50",JSON.stringify(next50));
      // A first write can use reserve while the exact global ranking is
      // built. Every alarm remains a separate, measured storage turn.
      const alarms: number[] = [];
      const other = await measureGatewayRows(gateway,()=>gateway.stub.getChannel(gateway.access,channels[9]!.channelId));
      expect(other.result).not.toBeNull();
      for (let i=0;i<520;i++) {
        const turn = await runInDurableObject(gateway.stub, async (instance,state)=> {
          const { measureRows } = await import("./retention-incident-fixture");
          const count = await measureRows(state.storage.sql,()=>alarm(),state.storage.kv);
          const pressure = new RetentionPressure(state.storage.kv);
          return { reads:count.rows+count.kvReads,done:pressure.rankedUntil("")>Date.now(), };
        });
        alarms.push(turn.reads);
        expect(turn.reads,"every full-gateway ranking alarm").toBeLessThanOrEqual(25000);
        if (turn.done) break;
      }
      console.log("retention-gateway-ranking-alarms",JSON.stringify({alarms,otherChannel:other.rows+other.kvReads}));
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=10001").toArray(), "delivered history wins across channels").toHaveLength(0);
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray()).toHaveLength(1);
      });
      for (let i=0;i<3;i++) {
        const next = await measureGatewayRows(gateway, async () => {
          socket.send({ type: "outbound", requestId: "gateway-next-"+i, action: {
            op: "send", chat_id: channels[10]!.channelId, content: "next message",
          } });
          return socket.next(15000);
        });
        expect(next.result).toMatchObject({ result: { success: true } });
        expect(next.rows+next.kvReads, "steady global-cap write").toBeLessThanOrEqual(3000);
        console.log("retention-gateway-next-write", JSON.stringify({ rows: next.rows, kvReads: next.kvReads }));
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=?", [20001,1,2][i]!).toArray(), "inactive-only then oldest active debt across channels").toHaveLength(0);
        });
      }
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray(), "oldest evictable event across channels").toHaveLength(0);
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=10002").toArray()).toHaveLength(1);
      });
    } finally { socket.close(); }
  });
}, 60000);

it("keeps live zero-recipient dispatch through an unrelated gap ACK and cap admission", async () => {
  const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
  await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  await gateway.stub.deleteDevice({ ...gateway.access, deviceId });
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Live dispatch" });
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" }); await socket.next();
      await runInDurableObject(gateway.stub, (instance, state) => injectLimits(instance, state.storage.sql,
        { ...fuzzLimits, channelEvents: 3, events: 6 }));
      const send = async (id: string) => {
        socket.send({ type: "outbound", requestId: id, action: { op: "send", chat_id: channel.channelId, content: "live" } });
        return socket.next();
      };
      expect(await send("zero-one")).toMatchObject({ result: { success: true } });
      const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, ...device, expectedRevision: 0, capabilities: ["history_gap_counts"] });
      const page = await gateway.stub.readEventsV2({ ...gateway.access, ...device, capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: ["typed_text_actions", "typed_text_events", "history_gaps", "history_gap_counts"], afterCursor: 0 });
      expect(page.kind).toBe("gap");
      await gateway.stub.acknowledge({ ...gateway.access, ...device, throughCursor: page.nextCursor });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray(), "unowed ACK cannot retire a live zero-recipient dispatch").toHaveLength(1);
      });
      // New sends now have a recipient, and remain live dispatch too.
      expect(await send("zero-two")).toMatchObject({ result: { success: true } });
      expect(await send("zero-three")).toMatchObject({ result: { success: true } });
      expect(await send("zero-four")).toMatchObject({ result: { success: false, code: "capacity_unavailable" } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray(), "live dispatch is protected even without recipients").toHaveLength(1);
      });
    } finally { socket.close(); }
  });
});

it("closes a prompt at the event cap using history released by that same transaction", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Prompt closure" });
  const devices = [crypto.randomUUID(), crypto.randomUUID()];
  for (const deviceId of devices) await seedLegacyDevice(gateway, deviceId);
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  await withControlledGatewayAlarms(gateway, async alarm => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" }); await socket.next();
      await runInDurableObject(gateway.stub, (instance, state) => injectLimits(instance, state.storage.sql));
      socket.send({ type: "outbound", requestId: "00000000000000000000000000000001", action: {
        op: "prompt", chat_id: channel.channelId, content: "Approve?", prompt_kind: "approval", prompt_id: "abcdef.00000001", timeout_s: 60,
        options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }], reply_to: null, metadata: {},
      } });
      expect(await socket.next()).toMatchObject({ result: { success: true } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<7)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'prompt-history-'||x,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,2,revision FROM n,app_events WHERE sequence=1`);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d WHERE e.sequence>1`);
      });
      await gateway.stub.acknowledge({ ...gateway.access, deviceId: devices[0]!, throughCursor: 8 });
      await runInDurableObject(gateway.stub, async (instance, state) => {
        const clock = vi.spyOn(Date, "now").mockReturnValue(Date.now()+61000);
        try {
          await alarm();
          expect(state.storage.sql.exec("SELECT state,key_version FROM app_prompts").one()).toEqual({ state: "response_window_closed", key_version: null });
          expect(state.storage.sql.exec("SELECT 1 FROM messages WHERE key_version IS NOT NULL AND ciphertext IS NOT NULL").toArray()).toHaveLength(1);
          const page = await instance.readEvents({ ...gateway.access, deviceId: devices[1]!, afterCursor: 8 });
          expect(page.events).toHaveLength(1);
          expect(page.events[0]!.type).toBe("message_edited");
        } finally { clock.mockRestore(); }
      });
    } finally { socket.close(); }
  });
});

it("adds newly freed submission receipts to the gateway snapshot before deleting more events", async () => {
  const gateway = await enrollGateway();
  const channels: string[] = [];
  for (let i=0;i<4;i++) channels.push((await gateway.stub.createChannel({ ...gateway.access, displayName: "Receipts "+i })).channelId);
  for (let i=0;i<2;i++) await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" }); await socket.next();
      await runInDurableObject(gateway.stub, (instance, state) => {
        const sql = state.storage.sql;
        injectLimits(instance, sql, { ...fuzzLimits, receipts: 24, channelReceipts: 8 });
        for (const [i, channel] of channels.slice(0,3).entries()) sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<8)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT ?||x,?,'message_created',?,?||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,2,1 FROM n`,
          'receipt-history-'+i+'-',Date.now(),channel,'receipt-history-'+i+'-',Date.now()+86400000);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
        sql.exec(`INSERT INTO user_submissions(channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
          SELECT channel_id,message_id,'fixture',event_id,event_id,sequence,expires_at FROM app_events`);
      });
      socket.send({ type: "outbound", requestId: "both-gateway-caps", action: { op: "send", chat_id: channels[3]!, content: "new" } });
      expect(await socket.next()).toMatchObject({ result: { success: true } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT events,receipts FROM retained_totals").one(), "one freed event plus its receipt admits the write").toEqual({ events: 24, receipts: 24 });
      });
    } finally { socket.close(); }
  });
});

it("admits Hermes and user writes at the real gateway receipt cap through SQL cleanup", async () => {
  const gateway = await enrollGateway(), channels: string[] = [];
  for (let i=0;i<11;i++) channels.push((await gateway.stub.createChannel({ ...gateway.access, displayName: "Global receipts "+i })).channelId);
  await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" }); await socket.next();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const [i, channel] of channels.slice(0,10).entries()) state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000)
          INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
          SELECT ?||x,?,'fixture','{}',? FROM n`, 'global-receipt-'+i+'-',channel,Date.now()+86400000);
      });
      socket.send({ type: "outbound", requestId: "at-real-receipt-cap", action: { op: "send", chat_id: channels[10]!, content: "new" } });
      expect(await socket.next(), "receipt preflight must reach the SQL cleanup retry").toMatchObject({ result: { success: true } });
      await expect(gateway.stub.submitUserMessage({ ...gateway.access, channelId: channels[10]!, clientMessageId: "user-at-real-receipt-cap", text: "new" })).resolves.toMatchObject({ channelId: channels[10] });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT receipts FROM retained_totals").one().receipts).toBe(100000);
        expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='global-receipt-0-1'").toArray()).toHaveLength(0);
        expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='global-receipt-1-1'").toArray()).toHaveLength(1);
      });
    } finally { socket.close(); }
  });
}, 60000);

it("scopes a write's protected message ID to its own channel during global eviction", async () => {
  const gateway = await enrollGateway(), channels: string[] = [];
  for (let i=0;i<3;i++) channels.push((await gateway.stub.createChannel({ ...gateway.access, displayName: "Shared ID "+i })).channelId);
  const devices = [crypto.randomUUID(),crypto.randomUUID()];
  for (const deviceId of devices) await seedLegacyDevice(gateway, deviceId);
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql;
      injectLimits(instance, sql, { ...fuzzLimits, events: 8, channelEvents: 4 });
      for (const [i,channel] of channels.slice(0,2).entries()) sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<4)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT ?||x,?,CASE WHEN x=1 THEN 'message_created' ELSE 'message_edited' END,?,'shared-client-id','hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,2,1 FROM n`,
        'shared-history-'+i+'-',Date.now(),channel,Date.now()+86400000);
      sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,CASE WHEN d.device_id=? THEN 1 ELSE 0 END,d.device_generation FROM app_events e CROSS JOIN devices d`,devices[0]!);
    });
    await expect(gateway.stub.submitUserMessage({ ...gateway.access, channelId: channels[2]!, clientMessageId: "shared-client-id", text: "new" }),
      "equal IDs in other channels are ordinary evictable history").resolves.toMatchObject({ channelId: channels[2] });
    await runInDurableObject(gateway.stub, (_instance,state) => {
      expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=1").toArray()).toHaveLength(0);
      expect(state.storage.sql.exec("SELECT events FROM retained_totals").one().events).toBe(8);
    });
  });
});
