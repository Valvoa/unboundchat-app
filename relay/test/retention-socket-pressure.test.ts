// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { incidentFixture, measureGatewayRows, measureRows } from "./retention-incident-fixture";
import { MAX_CHANNEL_RETAINED_BYTES } from "../src/retained-limits";

it.each(["single", "mixed"])("reserves a real %s socket send's cleanup before another channel's expired backlog", async mode => {
  const { gateway, channel, other } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      await runInDurableObject(gateway.stub, (instance, state) => {
        state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<200)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'expired-'||x,?,'message_created',?,'expired-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,0,1 FROM n`,
          Date.now()-1000, other.channelId, Date.now()-1);
        Reflect.set(instance, "lastPurgeAt", 0);
      });
      const frame = { type: "outbound", requestId: "full-socket", action: {
        op: "send", chat_id: channel.channelId, content: "new message",
      } };
      if (mode === "mixed") {
        socket.socket.send(JSON.stringify({ type: "going_idle" })+"\n"+JSON.stringify(frame)+"\n");
        expect(await socket.next()).toMatchObject({ type: "going_idle_ack" });
      } else socket.send(frame);
      expect(await socket.next(10000)).toMatchObject({ result: { success: true } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        const remaining = sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events").one().n;
        expect(10201-remaining).toBeLessThanOrEqual(200);
        expect(sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='full-socket'").toArray()).toHaveLength(1);
      });
    } finally { socket.close(); }
  });
}, 60000);

it.each(["ack", "reactivation"])("refreshes eviction order after device %s changes the saved ranks", async change => {
  const { gateway, channel } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async alarm => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      socket.send({ type: "outbound", requestId: "start-pressure", action: {
        op: "send", chat_id: channel.channelId, content: "new message",
      } });
      expect(await socket.next(10000)).toMatchObject({ result: { success: true } });
      const device = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec<{
        device_id: string; device_generation: string;
      }>(`SELECT device_id,device_generation FROM devices ORDER BY expires_at ${change === "ack" ? "DESC" : "ASC"} LIMIT 1`).one());
      if (change === "ack") {
        await gateway.stub.acknowledge({ ...gateway.access, deviceId: device.device_id,
          deviceGeneration: device.device_generation, throughCursor: 300 });
      } else {
        expect(await gateway.stub.readEventsV2({ ...gateway.access, deviceId: device.device_id,
          deviceGeneration: device.device_generation, afterCursor: 0 })).toMatchObject({ kind: "gap" });
      }
      await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=?", change === "ack" ? 201 : 1).toArray()).toHaveLength(change === "ack" ? 0 : 1);
        expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=4450").toArray()).toHaveLength(1);
      });
    } finally { socket.close(); }
  });
}, 60000);

it.each(["bytes", "receipts"])("keeps real socket writes cheap at the %s cap and drains that cap to 85%%", async cap => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Full" });
  await withControlledGatewayAlarms(gateway, async alarm => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    const send = async (requestId: string) => {
      socket.send({ type: "outbound", requestId, action: { op: "send", chat_id: channel.channelId, content: "new message" } });
      return socket.next(10000);
    };
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      expect(await send("cap-template")).toMatchObject({ result: { success: true } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        if (cap === "receipts") {
          sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
            INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
            SELECT 'padding-'||x,?,'fixture','{}',? FROM n`, channel.channelId, Date.now()+86400000);
        } else {
          for (let i=0;i<15;i++) sql.exec(`INSERT INTO outbound_requests
            SELECT ?,channel_id,fingerprint_hash,?,expires_at,fingerprint_key_version FROM outbound_requests WHERE request_id='cap-template'`,
            "padding-"+i, "x".repeat(1024*1024));
          const before = sql.exec<{ bytes: number }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes;
          sql.exec("UPDATE outbound_requests SET result_json=? WHERE request_id='padding-0'",
            "x".repeat(1024*1024+MAX_CHANNEL_RETAINED_BYTES-before));
        }
      });
      const writes = [], alarms = [];
      for (let i=0;i<=50;i++) {
        const measured = await measureGatewayRows(gateway, () => send("at-cap-"+i));
        expect(measured.result).toMatchObject({ result: { success: true } });
        if (i>0) expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(3000);
        writes.push({ sql: measured.rows, kv: measured.kvReads });
      }
      for (let i=0;i<12;i++) {
        const measured = await runInDurableObject(gateway.stub, async (_instance, state) => {
          const counts = await measureRows(state.storage.sql, () => alarm(), state.storage.kv);
          const usage = state.storage.sql.exec<{ bytes: number; events: number; receipts: number }>("SELECT bytes,events,receipts FROM retained_usage WHERE channel_id=?", channel.channelId).one();
          return { ...counts, usage };
        });
        expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(25000);
        alarms.push({ sql: measured.rows, kv: measured.kvReads });
        if (measured.usage.receipts<=8500 && measured.usage.bytes<=Math.floor(MAX_CHANNEL_RETAINED_BYTES*0.85)) break;
      }
      console.log("retention-socket-cap-reads", JSON.stringify({ cap, writes, alarms }));
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const usage = state.storage.sql.exec("SELECT bytes,events,receipts FROM retained_usage WHERE channel_id=?", channel.channelId).one();
        expect(usage.receipts).toBeLessThanOrEqual(8500);
        expect(usage.bytes).toBeLessThanOrEqual(Math.floor(MAX_CHANNEL_RETAINED_BYTES*0.85));
        expect(usage.events).toBeLessThanOrEqual(8500);
      });
    } finally { socket.close(); }
  });
}, 60000);

it("keeps the scan moving when near-cap writes land between incident alarms", async () => {
  const { gateway, channel } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async alarm => {
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DELETE FROM app_events WHERE sequence>9800");
    });
    let previous = 0;
    for (let i=0;i<23;i++) {
      await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
        clientMessageId: "interleaved-"+i, text: "new message" });
      const cursor = await runInDurableObject(gateway.stub, async (_instance, state) => {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        await alarm();
        return state.storage.sql.exec<{ cursor: number }>("SELECT cursor FROM retention_cleanup").one().cursor;
      });
      expect(cursor, "each alarm advances past its last page").toBeGreaterThan(previous);
      previous = cursor;
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence=4301").toArray()).toHaveLength(0);
    });
  });
}, 60000);

it.each(["send", "send-ack"])("keeps the next 50 real socket writes cheap and drains to the low-water mark: %s", async mode => {
  const { gateway, channel, other } = await incidentFixture();
  await withControlledGatewayAlarms(gateway, async alarm => {
    const activeId = mode === "send-ack" ? await runInDurableObject(gateway.stub,(_instance,state) => {
      const device = state.storage.sql.exec<{ device_id:string }>("SELECT device_id FROM devices ORDER BY expires_at DESC LIMIT 1").one();
      state.storage.sql.exec("UPDATE devices SET last_ack_cursor=10000,expires_at=?",Date.now()+28*86400000);
      return device.device_id;
    }) : null;
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      const writes: number[] = [], alarms: number[] = [], writeKv: number[] = [], alarmKv: number[] = [];
      for (let i=0;i<=50;i++) {
        const measured = await measureGatewayRows(gateway, async () => {
            socket.send({ type: "outbound", requestId: "pressure-"+i, action: {
              op: "send", chat_id: channel.channelId, content: "new message",
            } });
            return socket.next(10000);
          });
        expect(measured.result).toMatchObject({ result: { success: true } });
        expect(measured.rows+measured.kvReads, "every write includes bounded ranking work").toBeLessThanOrEqual(25000);
        writes.push(measured.rows);
        writeKv.push(measured.kvReads);
        if (i>0) expect(measured.rows+measured.kvReads, "later writes have a fixed 3000-row bound, including KV reads").toBeLessThanOrEqual(3000);
        if (activeId!==null) {
          const page = await gateway.stub.readEvents({ ...gateway.access,deviceId:activeId,afterCursor:10000+i,limit:1 });
          await gateway.stub.acknowledge({ ...gateway.access,deviceId:activeId,throughCursor:page.nextCursor });
        }
      }
      const otherRead = await runInDurableObject(gateway.stub, (instance, state) =>
        measureRows(state.storage.sql, () => instance.submitUserMessage({ ...gateway.access,
          channelId: other.channelId, clientMessageId: "during-drain", text: "other channel" }), state.storage.kv));
      expect(otherRead.result.channelId).toBe(other.channelId);
      for (let i=0;i<60;i++) {
        const measured = await runInDurableObject(gateway.stub, async (_instance, state) => {
          state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
          const before = state.storage.sql.exec<{ events: number }>("SELECT events FROM retained_usage WHERE channel_id=?", channel.channelId).one().events;
          const result = await measureRows(state.storage.sql, () => alarm(), state.storage.kv);
          const usage = state.storage.sql.exec<{ events: number }>("SELECT events FROM retained_usage WHERE channel_id=?", channel.channelId).one();
          expect(before-usage.events).toBeLessThanOrEqual(200);
          return { rows: result.rows, kvReads: result.kvReads, events: usage.events };
        });
        alarms.push(measured.rows);
        alarmKv.push(measured.kvReads);
        expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(25000);
        if (measured.events<=8500) break;
      }
      console.log("retention-socket-pressure-reads", JSON.stringify({ mode, firstWrite: writes[0], next50: writes.slice(1), alarms, otherChannel: otherRead.rows,
        kvReads: { firstWrite: writeKv[0], next50: writeKv.slice(1), alarms: alarmKv, otherChannel: otherRead.kvReads } }));
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT events FROM retained_usage WHERE channel_id=?", channel.channelId).one().events).toBeLessThanOrEqual(8500);
      });
    } finally { socket.close(); }
  });
}, 60000);
