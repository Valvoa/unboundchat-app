// SPDX-License-Identifier: MIT
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { connectHermes, enrollGateway, type EnrolledGateway } from "./helpers";
import { fixedBaseV2Capabilities } from "../src/app-protocol";

import type { ControlAdmission, StopRunAction } from "../src/prompt-protocol";

async function setup(descriptorProfile?: "rich") {
  const gateway = await enrollGateway();
  if (descriptorProfile !== undefined) {
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile(
      descriptorProfile,
    );
  }
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Stop root" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["live_stop"] });
  const admission: ControlAdmission = { ...gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...fixedBaseV2Capabilities, "live_stop"] };
  const action: StopRunAction = { type: "stop_run", channelId: channel.channelId, clientActionId: crypto.randomUUID() };
  return { gateway, admission, action };
}
async function ready(gateway: EnrolledGateway) {
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  return socket;
}
async function counts(gateway: EnrolledGateway) {
  return runInDurableObject(gateway.stub, (_instance, state) => Object.fromEntries(
    ["app_control_actions", "messages", "inbound_queue", "app_events", "user_submissions", "push_dispatches"].map((table) => [table,
      state.storage.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM ${table}`).one().n]),
  ));
}
function request(gateway: EnrolledGateway, admission: ControlAdmission, body: unknown, extra = "") {
  return SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/actions?protocolVersion=2&accept=${admission.acceptedCapabilities.join(",")}&deviceId=${admission.deviceId}&deviceGeneration=${admission.deviceGeneration}&capabilityRevision=${admission.capabilityRevision}${extra}`, {
    method: "POST", headers: { authorization: `Bearer test-account:${gateway.accountId}`, "content-type": "application/json" }, body: JSON.stringify(body),
  });
}

describe("root live Stop", () => {
  it("stores nothing while disconnected and rejects exact grammar and capability violations", async () => {
    const { gateway, admission, action } = await setup();
    const before = await counts(gateway);
    expect(await (await request(gateway, admission, action)).json()).toEqual({ error: "hermes_not_connected" });
    for (const extra of ["&protocolVersion=2", "&accept=live_stop", "&deviceId=x", "&deviceGeneration=x", "&capabilityRevision=1", "&extra=1"]) {
      expect((await request(gateway, admission, action, extra)).status).toBe(422);
    }
    expect((await request(gateway, admission, { ...action, text: "/stop" })).status).toBe(422);
    const denied = await request(gateway, { ...admission, acceptedCapabilities: [...fixedBaseV2Capabilities] }, action);
    expect(denied.status).toBe(422);
    expect(await denied.json()).toEqual({ error: "unsupported_action" });
    expect(await counts(gateway)).toEqual(before);
  });

  for (const route of [
    { name: "selected linked group root", profile: undefined, chatType: "group" },
    { name: "explicit legacy-rich DM root", profile: "rich" as const, chatType: "dm" },
  ]) {
    it(`uses an independent transport ID, sends no buffered work, and replays after disconnect for ${route.name}`, async () => {
      const { gateway, admission, action } = await setup(route.profile);
      for (const id of [action.clientActionId, `stop-${action.clientActionId}`]) {
        await gateway.stub.submitUserMessage({ ...gateway.access, channelId: action.channelId, clientMessageId: id, text: "ordinary" });
      }
      const hermes = await ready(gateway);
      const before = await counts(gateway);
      const response = await request(gateway, admission, action);
      expect(response.status).toBe(202);
      const result = await response.json();
      // The first queued ordinary item is separate from the live command.
      const ordinary = await hermes.next() as { event: { source: { user_id: string } } };
      expect(ordinary).toMatchObject({ type: "inbound", bufferId: expect.any(String) });
      const frame = await hermes.next() as { event: { message_id: string; source: { message_id: string } } };
      expect(frame).not.toHaveProperty("transferControl");
      expect(frame).toEqual({ type: "inbound", event: {
        text: "/stop", message_type: "command", message_id: expect.any(String),
        source: { platform: "relay", chat_id: action.channelId, chat_type: route.chatType, chat_name: "Stop root",
          user_id: ordinary.event.source.user_id, user_name: "Owner", message_id: frame.event.message_id, thread_id: null, chat_topic: null },
      } });
      expect(frame.event.message_id).toMatch(/^[0-9a-f-]{36}$/);
      expect(frame.event.message_id).not.toBe(action.clientActionId);
      expect(frame.event.message_id).not.toBe(`stop-${action.clientActionId}`);
      expect(await counts(gateway)).toEqual({ ...before, app_control_actions: 1 });
      hermes.close();
      const replay = await request(gateway, admission, action);
      expect(replay.status).toBe(202);
      expect(await replay.json()).toEqual(result);
      const fresh = await request(gateway, admission, { ...action, clientActionId: crypto.randomUUID() });
      expect(await fresh.json()).toEqual({ error: "hermes_not_connected" });
      expect(await counts(gateway)).toEqual({ ...before, app_control_actions: 1 });
      const other = await gateway.stub.createChannel({ ...gateway.access, displayName: "Other" });
      expect(await (await request(gateway, admission, { ...action, channelId: other.channelId })).json()).toEqual({ error: "action_id_conflict" });
    });
  }

  it("keeps a reservation unknown after replacement and never resends it", async () => {
    const { gateway, admission, action } = await setup();
    const first = await ready(gateway);
    await gateway.stub.testArmCryptoBarrier("stop_reserved");
    const pending = request(gateway, admission, action);
    await gateway.stub.testWaitForCryptoBarrier();
    expect((await counts(gateway)).app_control_actions).toBe(1);
    const replacement = await ready(gateway);
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await (await pending).json()).toEqual({ error: "stop_outcome_unknown" });
    expect(await (await request(gateway, admission, action)).json()).toEqual({ error: "stop_outcome_unknown" });
    await expect(replacement.next(40)).rejects.toThrow("websocket_frame_timeout");
    await first.closed();
    replacement.close();
  });

  it("never resends a send throw or a crash after socket placement", async () => {
    for (const fault of ["stop_send", "stop_after_send"] as const) {
      const { gateway, admission, action } = await setup();
      const hermes = await ready(gateway);
      await gateway.stub.testArmOutboundFault(fault);
      expect(await (await request(gateway, admission, action)).json()).toEqual({ error: "stop_outcome_unknown" });
      if (fault === "stop_after_send") expect(await hermes.next()).toMatchObject({ event: { text: "/stop" } });
      expect(await (await request(gateway, admission, action)).json()).toEqual({ error: "stop_outcome_unknown" });
      await expect(hermes.next(40)).rejects.toThrow("websocket_frame_timeout");
      expect((await counts(gateway)).app_control_actions).toBe(1);
      hermes.close();
    }
  });

  it("rechecks new action authority after crypto and preserves accepted results after profile changes", async () => {
    for (const change of [false, true]) {
      const { gateway, admission, action } = await setup();
      const hermes = await ready(gateway);
      await gateway.stub.testArmCryptoBarrier("stop_prepare");
      const pending = request(gateway, admission, action);
      await gateway.stub.testWaitForCryptoBarrier();
      if (change) await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: admission.deviceId,
        deviceGeneration: admission.deviceGeneration, expectedRevision: admission.capabilityRevision, capabilities: [] });
      await gateway.stub.testReleaseCryptoBarrier();
      const response = await pending;
      expect(response.status).toBe(change ? 409 : 202);
      expect((await counts(gateway)).app_control_actions).toBe(change ? 0 : 1);
      if (!change) await hermes.next();
      hermes.close();
    }
  });

  it("persists a placed Stop after device revocation and replays it under fresh admission", async () => {
    const { gateway, admission, action } = await setup();
    const hermes = await ready(gateway);
    await gateway.stub.testArmCryptoBarrier("stop_sent");
    const pending = request(gateway, admission, action);
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await hermes.next()).toMatchObject({ event: { text: "/stop" } });
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: admission.deviceId });
    await gateway.stub.testReleaseCryptoBarrier();
    const response = await pending;
    expect(response.status).toBe(202);
    const result = await response.json();
    expect((await request(gateway, admission, action)).status).toBe(404);
    const registered = await gateway.stub.registerDevice({ ...gateway.access, deviceId: admission.deviceId });
    const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: admission.deviceId,
      deviceGeneration: registered.deviceGeneration, expectedRevision: 0, capabilities: ["live_stop"] });
    const current = { ...admission, deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision };
    hermes.close();
    expect(await (await request(gateway, current, action)).json()).toEqual(result);
    expect(await (await request(gateway, current, { ...action, clientActionId: crypto.randomUUID() })).json())
      .toEqual({ error: "hermes_not_connected" });
  });
});

import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
it("binds v3 Stop to its thread and rejects another thread's replay",async () => {
  const current=await conversationFixture();
  const first=textAction(current.root.channelId),second=textAction(current.root.channelId);
  for(const action of [first,second]) expect((await conversationRequest(current,"actions","POST",action)).status).toBe(201);
  const socket=await ready(current.gateway);
  for(let n=0;n<2;n++) {
    const frame=await socket.next() as {bufferId:string};socket.send({type:"inbound_ack",bufferId:frame.bufferId});
  }
  const action={type:"stop_run",channelId:current.root.channelId,conversationId:first.conversationId,clientActionId:crypto.randomUUID()};
  expect((await conversationRequest(current,"actions","POST",action)).status).toBe(202);
  const frame=await socket.next() as {event:{message_id:string;source:{chat_id:string;thread_id:string}}};
  expect(frame.event.source).toMatchObject({chat_id:current.root.channelId,chat_type:"thread",thread_id:first.conversationId});
  expect((await conversationRequest(current,"actions","POST",textAction(current.root.channelId,second.conversationId,frame.event.message_id))).status).toBe(409);
  const wrong=await conversationRequest(current,"actions","POST",{...action,conversationId:second.conversationId});
  expect(wrong.status).toBe(409);
  expect((await conversationRequest(current,"actions","POST",{...action,clientActionId:crypto.randomUUID(),conversationId:crypto.randomUUID()})).status).toBe(404);
  socket.close();
});
