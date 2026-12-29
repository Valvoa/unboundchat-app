// SPDX-License-Identifier: MIT
import { storeLegacyOwnerBacklog } from "./stock-fixture";
import { runInDurableObject, evictDurableObject, env } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { FINAL_WAKE_DEBOUNCE_MS } from "../src/limits";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import { connectHermes, enrollGateway, withControlledGatewayAlarms, type SocketDriver } from "./helpers";

const sockets: SocketDriver[] = [];
afterEach(() => { for (const socket of sockets.splice(0)) socket.close(); vi.restoreAllMocks(); });
async function setup(devices = 1) {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Wake test" });
  const ids: string[] = [];
  for (let n = 0; n < devices; n++) {
    const deviceId = crypto.randomUUID(); ids.push(deviceId);
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({ ...gateway.access, deviceId,
      provider: "fcm", token: `${n === 0 ? "c" : "d"}123456789012345678901` });
  }
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret); sockets.push(hermes);
  hermes.send({ type: "hello", platform: "relay", botId: "" });
  expect(await hermes.next()).toEqual(createDescriptorFrame("rich"));
  const sends: unknown[] = [];
  await runInDurableObject(gateway.stub, (instance) => instance.testSetFcmSender({
    send: async (_fid, payload, eventClass) => { sends.push({ payload, eventClass }); return { outcome: "transient", ioSettlement: "settled", messageDispatched: true }; },
  }));
  async function emit(action: Record<string, unknown>) {
    const requestId = crypto.randomUUID().replaceAll("-", "");
    hermes.send({ type: "outbound", requestId, action: { chat_id: channel.channelId, metadata: {}, ...action } });
    const frame = await hermes.next() as { result: { success: boolean; message_id: string } };
    expect(frame.result.success).toBe(true);
    return frame.result.message_id;
  }
  return { gateway, channelId: channel.channelId, ids, hermes, sends, emit };
}
type Fixture = Awaited<ReturnType<typeof setup>>;
async function rows(f: Fixture, table = "push_deliveries") {
  return runInDurableObject(f.gateway.stub, (_instance, state) =>
    state.storage.sql.exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${table}`).toArray());
}
async function alarmAt(f: Fixture, now: number) {
  await runInDurableObject(f.gateway.stub, async (instance) => {
    const clock = vi.spyOn(Date, "now").mockReturnValue(now);
    try { await instance.alarm(); } finally { clock.mockRestore(); }
  });
}
function prompt() {
  return { op: "prompt", content: "May I?", prompt_kind: "approval", prompt_id: "a1b2c3.1234abcd",
    options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }],
    reply_to: null, metadata: {} };
}

describe("wake classification at commit", () => {
  it("react stores an event but creates zero deliveries", async () => {
    const f = await setup();
    const id = await f.emit({ op: "send", content: "source", metadata: { notify: false } });
    await f.emit({ op: "react", message_id: id, emoji: "👀", remove: false });
    expect(await rows(f, "app_events")).toHaveLength(2);
    expect(await rows(f)).toHaveLength(0);
    expect(await rows(f, "push_dispatches")).toHaveLength(0);
  });

  it("edit stores an event but creates zero deliveries", async () => {
    const f = await setup();
    const id = await f.emit({ op: "send", content: "source", metadata: { notify: false } });
    await f.emit({ op: "edit", message_id: id, content: "edited" });
    expect(await rows(f, "app_events")).toHaveLength(2);
    expect(await rows(f)).toHaveLength(0);
  });

  it("app_to_hermes wakes neither the sending device nor its sibling", async () => {
    const f = await setup(2);

    await f.gateway.stub.submitUserMessage({ ...f.gateway.access, channelId: f.channelId,
      clientMessageId: "own-message", text: "hello" });
    expect(await rows(f, "app_events")).toHaveLength(1);
    expect(await rows(f, "event_recipients")).toHaveLength(2);
    expect(await rows(f)).toHaveLength(0);
  });

  it("prompt wakes each device at once and resolution edits stay silent", async () => {
    const f = await setup(2);

    await withControlledGatewayAlarms(f.gateway, async (runAlarm) => {
      const messageId = await f.emit(prompt());
      await runInDurableObject(f.gateway.stub, (_instance, state) => {
        const pending = state.storage.sql.exec<Record<string, SqlStorageValue>>(
          "SELECT * FROM push_deliveries",
        ).toArray();
        expect(pending).toHaveLength(2);
        expect(pending.every((row) => Number(row.next_attempt_at) <= Date.now())).toBe(true);
      });
      const deviceId = f.ids[0]!;
      const device = await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId });
      const profile = await f.gateway.stub.putCapabilityProfile({ ...f.gateway.access, deviceId,
        deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["interactive_prompts"] });
      await f.gateway.stub.submitPromptAnswer({ ...f.gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
        capabilityRevision: profile.capabilityRevision, acceptedCapabilities: [...fixedBaseV2Capabilities, "interactive_prompts"],
        type: "answer_prompt", channelId: f.channelId, answerId: crypto.randomUUID(),
          promptMessageId: messageId, promptId: "a1b2c3.1234abcd", optionId: "once" });
      expect((await rows(f, "app_events")).filter((row) => row.event_type === "message_edited")).toHaveLength(1);
      expect(await rows(f)).toHaveLength(2);
      const observed = await runInDurableObject(f.gateway.stub, async (instance, state) => {
        // A platform callback may arrive first, but only this test runs the handler.
        await instance.alarm();
        const pending = state.storage.sql.exec<Record<string, SqlStorageValue>>(
          "SELECT * FROM push_deliveries",
        ).toArray();
        const now = Date.now();
        // Force the real retry write into the old emit/read gap.
        await runAlarm();
        const retried = state.storage.sql.exec<Record<string, SqlStorageValue>>(
          "SELECT * FROM push_deliveries",
        ).toArray();
        expect(retried).toHaveLength(2);
        expect(retried.every((row) => Number(row.next_attempt_at) > now)).toBe(true);
        expect(f.sends).toHaveLength(2);
        return { pending, now };
      });
      const pending = observed.pending;
      expect(pending).toHaveLength(2);
      expect(pending.every((row) => Number(row.next_attempt_at) <= observed.now)).toBe(true);
      expect(f.sends).toHaveLength(2);
      expect(f.sends[0]).toMatchObject({ eventClass: "needs_input" });
    });
  });

  it("burst sends exactly one wake after the quiet window", async () => {
    const f = await setup();
    const id = await f.emit({ op: "send", content: "seed", metadata: { notify: false } });
    await f.emit({ op: "react", message_id: id, emoji: "👀", remove: false });
    await f.emit({ op: "send", content: "possible final" });
    for (const content of ["📚 skill_view(['name'])\n{\"name\": \"pdf\"}", "💻 terminal\n```\nls\n```", "📋 todo(['merge'])\n{\"merge\": true}"]) {
      await f.emit({ op: "send", content });
    }
    await f.emit({ op: "react", message_id: id, emoji: "✅", remove: false });
    expect(await rows(f)).toHaveLength(0);
    const before = Date.now();
    await f.emit({ op: "send", content: "Your answer is ready." });
    const pending = await rows(f);
    expect(pending).toHaveLength(1);
    const due = Number(pending[0]!.next_attempt_at);
    expect(due).toBeGreaterThanOrEqual(before + FINAL_WAKE_DEBOUNCE_MS);
    await alarmAt(f, due - 1); expect(f.sends).toHaveLength(0);
    await alarmAt(f, due); expect(f.sends).toHaveLength(1);
    expect(f.sends[0]).toMatchObject({ eventClass: "final" });
  });

  it("keeps forced tool chatter silent and still wakes for real cron answers", async () => {
    const f = await setup();
    await f.emit({ op: "send", content: "answer", metadata: { notify: false } });
    expect(await rows(f)).toHaveLength(0);
    await f.emit({ op: "send", content: "📚 Listing skills", metadata: { notify: true } });
    expect(await rows(f)).toHaveLength(0);
    await f.emit({ op: "send", content: "📚 Listing skills", metadata: { job_id: "news-job" } });
    expect(await rows(f)).toHaveLength(0);
    await f.emit({ op: "send", content: "News is ready.", metadata: { job_id: "news-job" } });
    expect(await rows(f)).toHaveLength(1);
    await alarmAt(f, Number((await rows(f))[0]!.next_attempt_at));
    expect(f.sends).toHaveLength(1);
  });

  it("a trailing reaction and edit preserve the final wake", async () => {
    const f = await setup();

    await f.gateway.stub.submitUserMessage({ ...f.gateway.access, channelId: f.channelId,
      clientMessageId: "user-question", text: "hello" });
    await f.hermes.next();
    const id = await f.emit({ op: "send", content: "Your answer is ready." });
    const due = Number((await rows(f))[0]!.next_attempt_at);
    await f.emit({ op: "react", message_id: "user-question", emoji: "✅", remove: false });
    await f.emit({ op: "edit", message_id: id, content: "Your complete answer is ready." });
    expect(Date.now()).toBeLessThan(due);
    await alarmAt(f, due - 1); expect(f.sends).toHaveLength(0);
    await alarmAt(f, due); expect(f.sends).toHaveLength(1);
    expect(f.sends[0]).toMatchObject({ eventClass: "final" });
  });

  it("a later app_to_hermes message preserves the final wake", async () => {
    const f = await setup();

    await f.emit({ op: "send", content: "Your answer is ready." });
    const due = Number((await rows(f))[0]!.next_attempt_at);
    await f.gateway.stub.submitUserMessage({ ...f.gateway.access, channelId: f.channelId,
      clientMessageId: "user-followup", text: "thanks" });
    await f.hermes.next();
    expect(Date.now()).toBeLessThan(due);
    await alarmAt(f, due - 1); expect(f.sends).toHaveLength(0);
    await alarmAt(f, due); expect(f.sends).toHaveLength(1);
    expect(f.sends[0]).toMatchObject({ eventClass: "final" });
  });

  it("a later tool-progress send cancels a pending final inside the window, preserves prompts, and leaves news alone", async () => {
    const f = await setup();
    const news = await f.gateway.stub.createChannel({ ...f.gateway.access, displayName: "news" });
    await f.emit({ op: "send", chat_id: news.channelId, content: '```ui\n{"type":"news","title":"News","summary":"The bridge is open."}\n```', metadata: { job_id: "cron" } });
    await f.emit(prompt());
    await f.emit({ op: "send", content: "possible final" });
    const pending = await rows(f);
    expect(pending).toHaveLength(3);
    const due = Number(pending.find((row) => Number(row.next_attempt_at) > Date.now())!.next_attempt_at);
    await f.emit({ op: "send", content: "📚 Listing skills" });
    expect(Date.now()).toBeLessThan(due);
    expect(await rows(f)).toHaveLength(2);
    expect(await rows(f, "push_dispatches")).toHaveLength(2);
    f.sends.length = 0;
    await alarmAt(f, Math.max(...(await rows(f)).map((r) => Number(r.next_attempt_at))));
    expect(f.sends).toHaveLength(2);
  });

  it("never cancels a leased final and respects the provider hold", async () => {
    const f = await setup();
    const hold = Date.now() + 60_000;
    await runInDurableObject(f.gateway.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE push_provider_admission SET not_before=? WHERE provider='fcm'", hold);
    });
    await f.emit({ op: "send", content: "answer" });
    expect((await rows(f))[0]!.next_attempt_at).toBe(hold);
    await runInDurableObject(f.gateway.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE push_deliveries SET lease_id='in-flight',lease_until=?", hold);
    });
    await f.emit({ op: "send", content: "📚 Listing skills" });
    expect(await rows(f)).toHaveLength(1);
    expect(await rows(f, "push_dispatches")).toHaveLength(1);
  });

  it("backfills only incoming creates beside historical unbound Owner debt, with the accepted old-progress limitation", async () => {
    const f = await setup(0);
    await storeLegacyOwnerBacklog(f.gateway, { channelId: f.channelId, clientMessageId: "own", text: "outgoing" });
    await expect(f.hermes.next(40)).rejects.toThrow("websocket_frame_timeout");
    const id = await f.emit({ op: "send", content: "📚 Listing skills" });
    await f.emit({ op: "edit", message_id: id, content: "📚 Listing skills (×2)" });
    const deviceId = crypto.randomUUID();
    await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId });
    await f.gateway.stub.registerPushToken({ ...f.gateway.access, deviceId, provider: "fcm", token: "c123456789012345678901" });
    expect(await rows(f)).toHaveLength(1);
    const events = await rows(f, "app_events");
    expect(events.find((e) => e.message_id === id && e.event_type === "message_created")!.sequence)
      .toBe((await rows(f))[0]!.event_sequence);
    expect(await rows(f, "inbound_queue")).toHaveLength(1);
    // Retained Owner debt drains to the stock gateway after the next drain trigger.

    expect(await f.hermes.next()).toMatchObject({ type: "inbound", event: { text: "outgoing" } });
    expect(await rows(f, "inbound_queue")).toHaveLength(1);
  });

  it("retains the known schema and debounce across eviction", async () => {
    const f = await setup();
    await f.emit({ op: "send", content: "final" });
    const pending = await rows(f);
    f.hermes.close();
    await evictDurableObject(f.gateway.stub, { webSockets: "close" });
    const stub = env.GATEWAY_RELAY.getByName(f.gateway.gatewayId);
    await runInDurableObject(stub, async (instance, state) => {
      const meta = state.storage.sql.exec<Record<string, SqlStorageValue>>("SELECT * FROM gateway_meta").one();
      const identity = { kind: "gateway" as const, accountId: String(meta.account_id), accountGeneration: String(meta.account_generation),
        gatewayId: String(meta.gateway_id), gatewayGeneration: String(meta.gateway_generation) };
      expect(instance.inspectOperation(identity)).toMatchObject({ knownSchema: true, schemaVersion: 19 });
      expect(await instance.inspectOperationHealth(identity)).toMatchObject({ schemaStatus: "SUPPORTED", schemaVersion: 19 });
      expect(state.storage.sql.exec("SELECT * FROM push_deliveries").toArray()).toEqual(pending);
    });
  });
});
