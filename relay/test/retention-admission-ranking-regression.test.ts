// SPDX-License-Identifier: MIT
import { retentionInvariantWalk } from "./retention-invariant-walk";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";

it.each([1, 2] as const)("ACKs a V%i page whose endpoint was evicted while an earlier event remains owed", async version => {
  const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, ...device, expectedRevision: 0, capabilities: ["history_gap_counts"] });
  const admission = { ...gateway.access, ...device, capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...fixedBaseV2Capabilities, "history_gap_counts" as const] };
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "ACK race" });
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      await socket.next();
      for (let i = 1; i <= 3; i++) {
        socket.send({ type: "outbound", requestId: "evicted-endpoint-" + i,
          action: { op: "send", chat_id: channel.channelId, content: "event " + i } });
        expect(await socket.next()).toMatchObject({ result: { success: true } });
      }
      const read = () => version === 1
        ? gateway.stub.readEvents({ ...gateway.access, deviceId, afterCursor: 0, limit: 2 })
        : gateway.stub.readEventsV2({ ...admission, afterCursor: 0, limit: 2 });
      expect(await read()).toMatchObject({ nextCursor: 2, events: [{ sequence: 1 }, { sequence: 2 }] });
      // A smaller repeat page must not erase proof of the larger page.
      expect(await (version === 1
        ? gateway.stub.readEvents({ ...gateway.access, deviceId, afterCursor: 0, limit: 1 })
        : gateway.stub.readEventsV2({ ...admission, afterCursor: 0, limit: 1 }))).toMatchObject({ nextCursor: 1 });
      await runInDurableObject(gateway.stub, (instance, state) => {
        Reflect.apply(Reflect.get(instance, "commitAlarmMutation"), instance, [() => {
          for (const sequence of [2, 3]) Reflect.apply(Reflect.get(instance, "removeRetainedEvent"), instance, [
            state.storage.sql.exec("SELECT sequence,event_id,channel_id,message_id FROM app_events WHERE sequence=?", sequence).one(), Date.now()]);
        }]);
        expect(state.storage.sql.exec("SELECT event_sequence FROM event_recipients WHERE device_id=? AND acknowledged=0", deviceId).toArray())
          .toEqual([{ event_sequence: 1 }]);
      });
      // The proof must survive a Durable Object restart, not just an in-memory page cache.
      socket.close();
      await evictDurableObject(gateway.stub, { webSockets: "close" });
      const ack = version === 1 ? { ...gateway.access, deviceId } : admission;
      await runInDurableObject(gateway.stub, async (instance, state) => {
        // Unread endpoints and receipts from another generation cannot cross
        // the earlier debt, even though retention removed their event rows.
        await expect(instance.acknowledge({ ...ack, throughCursor: 3 })).rejects.toThrow("ack_event_not_owned");
        const key = "retention-read-page:v1:" + deviceId;
        const receipt = state.storage.kv.get(key);
        state.storage.kv.delete(key);
        await expect(instance.acknowledge({ ...ack, throughCursor: 2 })).rejects.toThrow("ack_event_not_owned");
        state.storage.kv.put(key, { generation: crypto.randomUUID(), through: 2 });
        await expect(instance.acknowledge({ ...ack, throughCursor: 2 })).rejects.toThrow("ack_event_not_owned");
        state.storage.kv.put(key, receipt);
        const logs = vi.spyOn(console, "log");
        try {
          expect(await instance.acknowledge({ ...ack, throughCursor: 2 })).toMatchObject({ throughCursor: 2 });
          expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "relay.ack.ok", reason: "retention_removed_endpoint", throughCursor: 2 }));
        } finally { logs.mockRestore(); }
      });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT last_ack_cursor FROM devices WHERE device_id=?", deviceId).one().last_ack_cursor).toBe(2);
        expect(state.storage.sql.exec("SELECT 1 FROM event_recipients WHERE device_id=? AND acknowledged=0", deviceId).toArray()).toEqual([]);
        // Only the already-read loss clears. The unread event still counts.
        expect(state.storage.sql.exec("SELECT message_count FROM history_gap_counts WHERE device_id=?", deviceId).toArray()).toEqual([{ message_count: 1 }]);
        expect(state.storage.kv.get("retention-read-page:v1:" + deviceId)).toBeUndefined();
      });
    } finally { socket.close(); }
  });
});

it.each(["revoke", "expire", "replace", "purge"] as const)("retires a returned page receipt on %s", async mode => {
  const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Receipt lifecycle" });
  const sent = await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
    clientMessageId: "receipt-lifecycle", text: "synthetic message" });
  await withControlledGatewayAlarms(gateway, async () => {
    expect(await gateway.stub.readEventsV2({ ...gateway.access, ...device, afterCursor: 0 }))
      .toMatchObject({ kind: "events", nextCursor: sent.sequence });
    const key = "retention-read-page:v1:" + deviceId;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.kv.get(key)).toEqual({ generation: device.deviceGeneration, through: sent.sequence });
    });
    if (mode === "revoke") {
      expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(true);
    } else if (mode === "purge") {
      expect(await gateway.stub.purge(gateway.access)).toBe(true);
    } else if (mode === "expire") {
      await runInDurableObject(gateway.stub, (instance, state) => {
        const now = Date.now();
        state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", now - 1, deviceId);
        Reflect.apply(Reflect.get(instance, "purgeExpiredRows"), instance, [now]);
      });
    } else {
      // A saved retired row can be replaced without passing through deleteDevice.
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE devices SET revoked_at=? WHERE device_id=?", Date.now(), deviceId);
      });
      const replacement = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      expect(replacement.deviceGeneration).not.toBe(device.deviceGeneration);
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.kv.get(key)).toBeUndefined();
    });
  });
});

// A CI run reached this second global seed. Always replay
// all 300 steps, regardless of the fuzz suite's wall-clock budget.
retentionInvariantWalk(undefined, false, { baseSeed: 0xdecafbad, mode: "global", index: 5 });

// The expanded active sweep exposed the same stale-ranking refusal.
retentionInvariantWalk(undefined, false, { baseSeed: 160003, mode: "active", index: 12 });

// Keep ranking refreshes within the ordinary request's physical-read budget.
retentionInvariantWalk(undefined, false, { baseSeed: 0xdecafbad, mode: "global", index: 38 });

retentionInvariantWalk(undefined, false, { baseSeed: 0xc0ffee, mode: "prompt", index: 46 });

// Answer admission reactivates an inactive recipient and its dispatch debt.
retentionInvariantWalk(undefined, false, { baseSeed: 0xdecafbad, mode: "global", index: 98 });

// A page's final event can be evicted before its ACK while an earlier event
// in that same page remains owed (active seed 160129, step 77).
retentionInvariantWalk(undefined, false, { baseSeed: 160003, mode: "active", index: 126 });
