// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes, fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import {MAX_CHANNEL_ACTIVE_EVENTS,MAX_CHANNEL_ACTIVE_BYTES} from "../src/retained-limits";
import { downgradeOperationalFixture } from "./operational-legacy-fixture";
import { env, evictDurableObject, runDurableObjectAlarm, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { enrollGateway, type EnrolledGateway, type SocketDriver } from "./helpers";
import { fixedBaseV2Capabilities, protocolDescriptor } from "../src/app-protocol";
import { createDescriptorFrame, selectedNewHermesConnectionDescriptorProfile } from "../src/protocol";
import { isStockPromptAction, promptFallback, type AnswerPromptAction, type ControlAdmission, type PromptAnswerResult } from "../src/prompt-protocol";
import {
  MAX_APP_EVENTS,
  MAX_INBOUND_QUEUE,
  MAX_OUTBOUND_REQUESTS,
  MAX_UNDELIVERED_BYTES,
  MAX_USER_SUBMISSIONS,
} from "../src/limits";

async function setup() {
  const gateway = await enrollGateway();
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Prompt root" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    expectedRevision: 0, capabilities: ["interactive_prompts", "live_stop"] });
  const admission: ControlAdmission = { ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision, acceptedCapabilities: [...fixedBaseV2Capabilities, "interactive_prompts", "live_stop"] };
  const hermes = await ready(gateway);
  return { gateway, channelId: channel.channelId, admission, hermes };
}
async function ready(gateway: EnrolledGateway) {
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  const hermes = await connectStockFixtureHermes(gateway);
  hermes.send({ type: "hello", platform: "relay", botId: "",
     });
  expect(await hermes.next()).toEqual(createDescriptorFrame("rich"));
  return hermes;
}
function stock(channelId: string, id = "a1b2c3.1234abcd") {
  return { op: "prompt" as const, chat_id: channelId, content: "PRIVATE_APPROVAL_BODY", prompt_kind: "approval" as const,
    prompt_id: id, options: [{ id: "once", label: "Allow Once", style: "primary" as const }, { id: "deny", label: "Deny", style: "danger" as const }],
    reply_to: null, metadata: {} };
}
async function emit(hermes: SocketDriver, action: ReturnType<typeof stock> & { timeout_s?: number }, requestId = crypto.randomUUID().replaceAll("-", "")) {
  hermes.send({ type: "outbound", requestId, action });
  const result = await hermes.next() as { result: { success: boolean; message_id: string } };
  expect(result.result.success).toBe(true);
  return result.result.message_id;
}
function answer(channelId: string, messageId: string, promptId = "a1b2c3.1234abcd"): AnswerPromptAction {
  return { type: "answer_prompt", channelId, answerId: crypto.randomUUID(), promptMessageId: messageId, promptId, optionId: "once" };
}
function request(gateway: EnrolledGateway, admission: ControlAdmission, body: unknown, extra = "") {
  return SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/actions?protocolVersion=2&accept=${admission.acceptedCapabilities.join(",")}&deviceId=${admission.deviceId}&deviceGeneration=${admission.deviceGeneration}&capabilityRevision=${admission.capabilityRevision}${extra}`, {
    method: "POST", headers: { authorization: `Bearer test-account:${gateway.accountId}`, "cf-connecting-ip": fixtureClientIp(gateway.accountId),
       "content-type": "application/json" }, body: JSON.stringify(body),
  });
}
async function rows(gateway: EnrolledGateway, table: "app_prompts" | "app_prompt_answers" | "app_control_actions" | "inbound_queue" | "messages" | "app_events" | "outbound_requests") {
  return runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${table}`).toArray());
}
async function page(gateway: EnrolledGateway, admission: ControlAdmission, afterCursor = 0) {
  return gateway.stub.readEventsV2({ ...admission, acceptedCapabilities: [...admission.acceptedCapabilities], afterCursor });
}
async function ackAll(gateway: EnrolledGateway, admission: ControlAdmission) {
  const result = await page(gateway, admission);
  if (result.kind !== "events") throw new Error("missing_test_events");
  const last = result.events.at(-1)!;
  await gateway.stub.acknowledge({ ...gateway.access, deviceId: admission.deviceId,
    deviceGeneration: admission.deviceGeneration, throughCursor: last.sequence });
}

async function closeLifecycleRaceSocket(socket: SocketDriver): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    if (socket.socket.readyState === WebSocket.OPEN) socket.close();
    await Promise.race([socket.closed(), new Promise<never>((_resolve, reject) => {
      timer = setTimeout(() => reject(new Error("fixture_socket_close_unknown")), 2000);
    })]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

describe("root prompt protocol", () => {
  it("selects linked and gates only the two new app actions", () => {
    expect(selectedNewHermesConnectionDescriptorProfile).toBe("linked");
    expect(createDescriptorFrame("controls").descriptor).toEqual({ ...createDescriptorFrame("rich").descriptor,
      supported_ops: [...createDescriptorFrame("rich").descriptor.supported_ops, "prompt"] });
    expect(createDescriptorFrame("controls").descriptor.supports_threads).toBe(false);
    expect(protocolDescriptor(2).actions).toEqual(["send_text"]);
    expect(protocolDescriptor(2, [...fixedBaseV2Capabilities, "interactive_prompts"]).actions).toEqual(["send_text", "answer_prompt"]);
    expect(protocolDescriptor(2, [...fixedBaseV2Capabilities, "reply_references", "interactive_prompts", "live_stop"]).actions)
      .toEqual(["send_text", "send_reply", "answer_prompt", "stop_run"]);
  });

  it("pins controls as Markdown without changing legacy formats", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: admission.deviceId,
      deviceGeneration: admission.deviceGeneration, expectedRevision: admission.capabilityRevision,
      capabilities: ["interactive_prompts", "live_stop", "rich_text_events"] });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const socket = state.getWebSockets("hermes")[0]!;
      const attachment = socket.deserializeAttachment();
      socket.serializeAttachment({ ...attachment, descriptorProfile: "controls" });
    });
    hermes.send({ type: "hello", platform: "relay", botId: "",
       });
    expect(await hermes.next()).toEqual(createDescriptorFrame("controls"));
    hermes.send({ type: "outbound", requestId: "controls-text", action: {
      op: "send", chat_id: channelId, content: "**Markdown**", message_id: "controls-text",
    } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const result = await page(gateway, { ...admission, capabilityRevision: admission.capabilityRevision + 1,
      acceptedCapabilities: [...admission.acceptedCapabilities, "rich_text_events"] });
    if (result.kind !== "events") throw new Error("missing_test_events");
    expect(result.events[0]?.metadata.textFormat).toBe("markdown");
    hermes.close();
  });

  it("validates exact stock forms, scalar limits, owner metadata and fixed fallback length", () => {
    const good = stock("root");
    expect(isStockPromptAction(good, "owner")).toBe(true);
    expect(isStockPromptAction({ ...good, metadata: { user_id: "owner" }, timeout_s: 3600 }, "owner")).toBe(true);
    for (const change of [{ extra: true }, { content: "" }, { content: "x".repeat(4097) }, { content: "\ud800" },
      { prompt_id: "abcdef.123456789" }, { reply_to: "message" }, { metadata: { user_id: "foreign" } },
      { metadata: { user_id: "owner", notify: true } },
      { timeout_s: 0 }, { timeout_s: 3601 }, { timeout_s: 1.5 },
      { options: [...good.options].reverse() }, { options: [good.options[0], good.options[0]] },
      { prompt_kind: "clarify", options: [{ id: "other", label: "✏️ Other (type your answer)" }] }]) {
      expect(isStockPromptAction({ ...good, ...change }, "owner")).toBe(false);
    }
    expect(isStockPromptAction({
      ...good,
      metadata: { user_id: "owner", thread_id: "child" },
    }, "owner")).toBe(true);
    const body = "😀".repeat(4096);
    expect(Array.from(promptFallback(body, "approval", good.options))).toHaveLength(4096);
    expect(promptFallback(body, "approval", good.options)).toContain("/approve");
    expect(promptFallback(body, "approval", good.options)).toContain("/deny");
    const clarify = [{ id: "c0", label: "First" }, { id: "other", label: "✏️ Other (type your answer)" }];
    expect(isStockPromptAction({ ...good, prompt_kind: "clarify", options: clarify }, "owner")).toBe(true);
    expect(promptFallback("Pick", "clarify", clarify)).toContain("1. First");
  });

  it("has one immutable identity for base and prompt projections and an independent encrypted snapshot", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, { ...stock(channelId), content: "😀".repeat(4096) });
    const rich = await page(gateway, admission);
    const base = await gateway.stub.readEventsV2({ ...admission, acceptedCapabilities: [...fixedBaseV2Capabilities], afterCursor: 0 });
    expect(rich.kind).toBe("events");
    expect(base.kind).toBe("events");
    if (rich.kind !== "events" || base.kind !== "events") throw new Error("missing_test_events");
    expect(rich.events[0]).toMatchObject({ messageId, metadata: { version: 2, contentKind: "prompt", textFormat: "plain",
      prompt: { version: 1, body: "😀".repeat(4096), state: "open", ownerEvidence: "matching", selectedOptionId: null } } });
    expect({ ...rich.events[0], metadata: base.events[0]!.metadata }).toEqual(base.events[0]);
    expect(Array.from(base.events[0]!.content)).toHaveLength(4096);
    expect(await gateway.stub.listDataKeyVersions(gateway.access)).toEqual([{ keyVersion: 1, rowCount: 3 }]);
    await ackAll(gateway, admission);
    expect((await rows(gateway, "messages"))[0]).toMatchObject({ ciphertext: null, key_version: null, nonce: null });
    expect((await rows(gateway, "app_prompts"))[0]?.ciphertext).not.toBeNull();
    expect(await gateway.stub.listDataKeyVersions(gateway.access)).toEqual([{ keyVersion: 1, rowCount: 1 }]);
    const response = await request(gateway, admission, answer(channelId, messageId));
    expect(response.status).toBe(202);
    expect((await page(gateway, admission, 1)).kind).toBe("events");
    hermes.close();
  });

  it("arbitrates concurrent answers, replays retained results, and cleans accepted work after device revocation", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    const first = answer(channelId, messageId);
    const second = { ...first, answerId: crypto.randomUUID(), optionId: "deny" };
    const responses = await Promise.all([request(gateway, admission, first), request(gateway, admission, second)]);
    expect(responses.map((r) => r.status).sort()).toEqual([202, 409]);
    const winner = responses[0]!.status === 202 ? first : second;
    const result = await responses.find((r) => r.status === 202)!.json<PromptAnswerResult>();
    expect((await rows(gateway, "app_prompt_answers"))).toHaveLength(1);
    expect((await rows(gateway, "inbound_queue"))).toHaveLength(1);
    expect((await rows(gateway, "messages"))).toHaveLength(1);
    expect((await rows(gateway, "app_events"))).toHaveLength(2);
    expect(await (await request(gateway, admission, winner)).json()).toEqual(result);
    const inbound = await hermes.next() as { bufferId: string; event: { message_id: string } };
    expect(inbound).toMatchObject({ bufferId: result.bufferId, event: { message_type: "command", text: `/${winner.optionId}`,
      prompt_response: { prompt_id: winner.promptId, option_id: winner.optionId, prompt_message_id: messageId },
      source: { chat_type: "dm", thread_id: null, chat_topic: null, user_name: "Owner", chat_id: channelId } } });
    await gateway.stub.testArmCryptoBarrier("prompt_ack");
    hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: admission.deviceId });
    expect((await request(gateway, admission, winner)).status).toBe(404);
    await gateway.stub.testReleaseCryptoBarrier();
    // A same-socket request is a deterministic fence after the preceding ACK.
    hermes.send({ type: "hello", platform: "relay", botId: "",
       });
    await hermes.next();
    expect(await rows(gateway, "inbound_queue")).toHaveLength(0);
    expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: "acknowledged", key_version: null, nonce: null, ciphertext: null });
    const registered = await gateway.stub.registerDevice({ ...gateway.access, deviceId: admission.deviceId });
    const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: admission.deviceId,
      deviceGeneration: registered.deviceGeneration, expectedRevision: 0, capabilities: ["interactive_prompts"] });
    const current = { ...admission, deviceGeneration: registered.deviceGeneration, capabilityRevision: profile.capabilityRevision };
    const retained = {
      answers: await rows(gateway, "app_prompt_answers"),
      events: await rows(gateway, "app_events"),
      queue: await rows(gateway, "inbound_queue"),
    };
    // Renewed devices may read the accepted result without changing its old queue identity.
    const renewedCurrent = { ...current };
    expect(await (await request(gateway, renewedCurrent, winner)).json()).toEqual(result);
    expect((await request(gateway, renewedCurrent, { ...winner, optionId: winner.optionId === "once" ? "deny" : "once" })).status).toBe(409);
    expect(await rows(gateway, "app_prompt_answers")).toEqual(retained.answers);
    expect(await rows(gateway, "app_events")).toEqual(retained.events);
    expect(await rows(gateway, "inbound_queue")).toEqual(retained.queue);
    const replacement = await ready(gateway);
    await hermes.closed();
    expect((await rows(gateway, "app_prompts"))[0]?.state).toBe("acknowledged");
    replacement.close();
  });

  it("replays stock requests and prompt identities without a second message or a text/edit collision", async () => {
    const { gateway, channelId, hermes } = await setup();
    const requestId = crypto.randomUUID().replaceAll("-", "");
    const action = stock(channelId);
    const first = await emit(hermes, action, requestId);
    expect(await emit(hermes, action, requestId)).toBe(first);
    expect(await emit(hermes, action)).toBe(first);
    for (const action of [{ ...stock(channelId), content: "changed" }, { op: "edit", chat_id: channelId, message_id: first, content: "overwrite" }]) {
      hermes.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action });
      expect(await hermes.next()).toMatchObject({ result: { success: false, error: "Action rejected" } });
    }
    expect(await rows(gateway, "messages")).toHaveLength(1);
    expect(await rows(gateway, "app_events")).toHaveLength(1);
    hermes.close();
  });

  it("requires the originating Hermes socket to stay open through prompt creation", async () => {
    for (const connection of ["open", "closed"] as const) {
      const { gateway, channelId, hermes } = await setup();
      await gateway.stub.testArmCryptoBarrier("prompt_create");
      hermes.send({
        type: "outbound",
        requestId: connection === "open"
          ? "000000000000000000000000000000c1"
          : "000000000000000000000000000000c2",
        action: stock(channelId),
      });
      await gateway.stub.testWaitForCryptoBarrier();
      const release = gateway.stub.testReleaseCryptoBarrier();
      if (connection === "closed") {
        hermes.close();
        expect(hermes.socket.readyState).not.toBe(WebSocket.OPEN);
      }
      await release;
      if (connection === "open") {
        expect(await hermes.next()).toMatchObject({
          result: { success: true },
        });
      }
      for (const table of [
        "app_prompts",
        "messages",
        "app_events",
        "outbound_requests",
      ] as const) {
        expect(await rows(gateway, table), table).toHaveLength(
          connection === "open" ? 1 : 0,
        );
      }
      if (connection === "open") hermes.close();
    }
  });

  it("maps prompt channel races after fingerprint and keeps the socket usable", async () => {
    for (const [index, change] of (["none", "archive", "rename"] as const).entries()) {
      const { gateway, channelId, hermes } = await setup();
      await gateway.stub.testArmCryptoBarrier("prompt_fingerprint");
      hermes.send({
        type: "outbound",
        requestId: `000000000000000000000000000000d${index}`,
        action: stock(channelId),
      });
      await gateway.stub.testWaitForCryptoBarrier();
      if (change === "archive") {
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId,
          archived: true,
        });
      }
      if (change === "rename") {
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId,
          displayName: "Renamed prompt root",
        });
      }
      await gateway.stub.testReleaseCryptoBarrier();
      const outcome = await Promise.race([
        hermes.next().then((result) => ({ kind: "result" as const, result })),
        hermes.closed().then((close) => ({ kind: "close" as const, close })),
      ]);
      expect(outcome).toMatchObject(change === "none"
        ? { kind: "result", result: { result: { success: true } } }
        : {
            kind: "result",
            result: {
              result: {
                success: false,
                error: "Action rejected",
              },
            },
          });
      for (const table of [
        "app_prompts",
        "messages",
        "app_events",
        "outbound_requests",
      ] as const) {
        expect(await rows(gateway, table), table).toHaveLength(
          change === "none" ? 1 : 0,
        );
      }
      if (change === "archive") {
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId,
          archived: false,
        });
      }
      hermes.send({
        type: "outbound",
        requestId: `prompt-race-still-usable-${change}`,
        action: { op: "get_chat_info", chat_id: channelId },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
      hermes.close();
    }
  });

  it("rechecks channel state after prompt encryption and keeps the stock failure generic", async () => {
    for (const change of ["none", "archive"] as const) {
      const { gateway, channelId, hermes } = await setup();
      await gateway.stub.testArmCryptoBarrier("prompt_create");
      hermes.send({
        type: "outbound",
        requestId: "0000000000000000000000000000000a",
        action: stock(channelId),
      });
      await gateway.stub.testWaitForCryptoBarrier();
      if (change === "archive") {
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId,
          archived: true,
        });
      }
      await gateway.stub.testReleaseCryptoBarrier();
      const result = await hermes.next();
      expect(result).toMatchObject(change === "none"
        ? { result: { success: true } }
        : {
            result: {
              success: false,
              error: "Action rejected",
            },
          });
      expect(await rows(gateway, "app_prompts")).toHaveLength(
        change === "none" ? 1 : 0,
      );
      hermes.close();
    }
  });

  it("keeps unknown delivery evidence tied to the actual ACK connection", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    const body = answer(channelId, messageId);
    expect((await request(gateway, admission, body)).status).toBe(202);
    const initial = await hermes.next() as { bufferId: string };
    const next = await ready(gateway);
    expect(await next.next()).toMatchObject({ bufferId: initial.bufferId });
    expect(JSON.parse((await rows(gateway, "app_prompt_answers"))[0]!.delivery_connection_nonces_json as string))
      .toHaveLength(2);
    next.send({ type: "inbound_ack", bufferId: initial.bufferId });
    next.send({ type: "hello", platform: "relay", botId: "",
       });
    await next.next();
    expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: "outcome_unknown", owner_evidence: "unknown" });
    await emit(next, stock(channelId, "a1b2c3.00000001"));
    expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: "acknowledged", owner_evidence: "matching", ciphertext: null });
    expect((await rows(gateway, "app_prompt_answers"))[0]?.state).toBe("acknowledged");
    next.close();
  });

  it("requires the observed owner socket to stay open through reconciliation", async () => {
    for (const connection of ["open", "closing"] as const) {
      const { gateway, channelId, admission, hermes } = await setup();
      const requestId = connection === "open"
        ? "000000000000000000000000000000e1"
        : "000000000000000000000000000000e2";
      const messageId = await emit(hermes, stock(channelId), requestId);
      const next = await ready(gateway);
      await hermes.closed();
      expect((await rows(gateway, "app_prompts")).find(
        (row) => row.prompt_id === "a1b2c3.1234abcd",
      )).toMatchObject({ state: "open", owner_evidence: "unknown" });

      await gateway.stub.testArmCryptoBarrier("prompt_edit");
      next.send({
        type: "outbound",
        requestId: connection === "open"
          ? "000000000000000000000000000000f1"
          : "000000000000000000000000000000f2",
        action: stock(channelId, "a1b2c3.00000001"),
      });
      await gateway.stub.testWaitForCryptoBarrier();
      if (connection === "closing") {
        await runInDurableObject(gateway.stub, (instance, state) => {
          const socket = state.getWebSockets("hermes")[0]!;
          expect(socket.readyState).toBe(WebSocket.OPEN);
          expect(socket.deserializeAttachment()).toMatchObject({
            promptOwnerNonce: "a1b2c3",
          });
          socket.close(1000, "owner_observation_race");
          expect(socket.readyState).toBe(WebSocket.CLOSING);
          expect(state.getWebSockets("hermes")).toContain(socket);
          instance.testReleaseCryptoBarrier();
        });
        await next.closed();
      } else {
        await gateway.stub.testReleaseCryptoBarrier();
        expect(await next.next()).toMatchObject({ result: { success: true } });
      }

      const eventPage = await page(gateway, admission);
      if (eventPage.kind !== "events") throw new Error("missing_test_events");
      const ownerEvidence = eventPage.events
        .filter((event) => event.messageId === messageId)
        .map((event) => (event.metadata as {
          prompt?: { ownerEvidence: string };
        }).prompt?.ownerEvidence);
      expect(ownerEvidence).toEqual(connection === "open"
        ? ["matching", "unknown", "matching"]
        : ["matching", "unknown"]);
      expect((await rows(gateway, "app_prompts")).find(
        (row) => row.prompt_id === "a1b2c3.1234abcd",
      )).toMatchObject({
        state: "open",
        owner_evidence: connection === "open" ? "matching" : "unknown",
      });

      const active = connection === "open" ? next : await ready(gateway);
      expect(await emit(active, stock(channelId), requestId)).toBe(messageId);
      const response = await request(gateway, admission, answer(channelId, messageId));
      expect(response.status).toBe(connection === "open" ? 202 : 409);
      expect(await rows(gateway, "app_prompt_answers")).toHaveLength(
        connection === "open" ? 1 : 0,
      );
      if (connection === "open") await active.next();
      active.close();
    }
  });

  it("does not use a nonce seen on an unrelated connection to upgrade an unknown ACK", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    const body = answer(channelId, messageId);
    await request(gateway, admission, body);
    const inbound = await hermes.next() as { bufferId: string };
    const delivered = await ready(gateway);
    await delivered.next();
    delivered.send({ type: "inbound_ack", bufferId: inbound.bufferId });
    delivered.send({ type: "hello", platform: "relay", botId: "",
       });
    await delivered.next();
    const unrelated = await ready(gateway);
    await emit(unrelated, stock(channelId, "a1b2c3.00000009"));
    expect((await rows(gateway, "app_prompts"))[0]?.state).toBe("outcome_unknown");
    unrelated.close();
  });

  it("answers use independent stable transport IDs even with occupied old prefixes", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    const body = answer(channelId, messageId);
    for (const id of [body.answerId, `answer-${body.answerId}`]) {
      const ordinary = await gateway.stub.submitUserMessage({ ...gateway.access, channelId, clientMessageId: id, text: "ordinary" });
      expect(await hermes.next()).toMatchObject({ bufferId: ordinary.bufferId });
      hermes.send({ type: "inbound_ack", bufferId: ordinary.bufferId });
      hermes.send({ type: "hello", platform: "relay", botId: "",
       });
      await hermes.next();
    }
    const result = await (await request(gateway, admission, body)).json();
    const frame = await hermes.next() as { event: { message_id: string } };
    expect(frame.event.message_id).toMatch(/^[0-9a-f-]{36}$/);
    expect([body.answerId, `answer-${body.answerId}`]).not.toContain(frame.event.message_id);
    expect((await rows(gateway, "app_prompt_answers"))[0]?.control_message_id).toBe(frame.event.message_id);
    expect(await (await request(gateway, admission, body)).json()).toEqual(result);
    await expect(hermes.next(40)).rejects.toThrow("websocket_frame_timeout");
    hermes.close();
  });

  it("marks old unanswered prompts outdated on a new process without extending their deadline", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    const before = (await rows(gateway, "app_prompts"))[0]!;
    const next = await ready(gateway);
    expect((await request(gateway, admission, answer(channelId, messageId))).status).toBe(409);
    await emit(next, stock(channelId, "ffffff.00000001"));
    expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: "outdated", owner_evidence: "different",
      snapshot_expires_at: before.snapshot_expires_at, ciphertext: null });
    next.close();
  });

  it("keeps the encrypted prompt authority across object restart", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const next = await ready(gateway);
    await emit(next, stock(channelId, "a1b2c3.00000002"));
    const response = await request(gateway, admission, answer(channelId, messageId));
    expect(response.status).toBe(202);
    expect(await next.next()).toMatchObject({
      event: {
        prompt_response: {
          prompt_id: "a1b2c3.1234abcd",
          prompt_message_id: messageId,
        },
      },
    });
    next.close();
  });

  it("keeps the prompt expiry alarm through an after-commit crash and restart", async () => {
    const { gateway, channelId, hermes } = await setup();
    await gateway.stub.testArmOutboundFault("after_business_commit");
    hermes.send({
      type: "outbound",
      requestId: "000000000000000000000000000000e0",
      action: { ...stock(channelId), timeout_s: 60 },
    });
    expect(await hermes.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    const expiry = await runInDurableObject(gateway.stub, async (_instance, state) => {
      const prompt = state.storage.sql.exec<{ snapshot_expires_at: number }>(
        "SELECT snapshot_expires_at FROM app_prompts",
      ).one();
      expect(await state.storage.getAlarm()).toBe(prompt.snapshot_expires_at);
      return prompt.snapshot_expires_at;
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(restarted, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBe(expiry);
    });
    // Keep the native timer in the future, then advance the relay's clock.
    // A wall-clock sleep let the real alarm race the forced-alarm assertion.
    const restore = await runInDurableObject(restarted, () => {
      const clock = vi.spyOn(Date, "now").mockReturnValue(expiry+50);
      return () => clock.mockRestore();
    });
    try {
      expect(await runDurableObjectAlarm(restarted)).toBe(true);
      await runInDurableObject(restarted, (_instance, state) => {
        expect(state.storage.sql.exec<{
          state: string;
          key_version: number | null;
          nonce: ArrayBuffer | null;
          ciphertext: ArrayBuffer | null;
        }>("SELECT state, key_version, nonce, ciphertext FROM app_prompts").one())
          .toEqual({
            state: "response_window_closed",
            key_version: null,
            nonce: null,
            ciphertext: null,
          });
      });
    } finally { await runInDurableObject(restarted, () => restore()); }
  });

  it("closes on the original deadline and preserves exact accepted replay after closure", async () => {
    for (const submitted of [false, true]) {
      const { gateway, channelId, admission, hermes } = await setup();
      const messageId = await emit(hermes, { ...stock(channelId), timeout_s: 1 });
      const body = answer(channelId, messageId);
      const result = submitted ? await (await request(gateway, admission, body)).json() : null;
      if (submitted) await hermes.next();
      await new Promise((resolve) => setTimeout(resolve, 1100));
      await runDurableObjectAlarm(gateway.stub);
      expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: submitted ? "outcome_unknown" : "response_window_closed",
        ciphertext: null, nonce: null, key_version: null });
      expect(await rows(gateway, "inbound_queue")).toHaveLength(0);
      const response = await request(gateway, admission, body);
      expect(response.status).toBe(submitted ? 202 : 409);
      if (submitted) expect(await response.json()).toEqual(result);
      hermes.close();
    }
  });

  it.each(["none", "profile", "revoke", "archive", "delete", "replace"] as const)(
    "rechecks lifecycle after answer crypto: %s (only unchanged is accepted)",
    async (change) => {
      // Each race owns a fresh gateway, device profile and original socket.
      const { gateway, channelId, admission, hermes } = await setup();
      let replacement: SocketDriver | null = null;
      let barrierArmed = false;
      let pending: Promise<{ value: Awaited<ReturnType<typeof request>> } | { error: unknown }> | undefined;
      const failures: unknown[] = [];
      try {
        const messageId = await emit(hermes, stock(channelId));
        const body = answer(channelId, messageId);
        await gateway.stub.testArmCryptoBarrier("prompt_answer");
        barrierArmed = true;
        pending = fixtureRpcOutcome(request(gateway, admission, body));
        await Promise.race([
          gateway.stub.testWaitForCryptoBarrier(),
          pending.then((outcome) => {
            fixtureRpcValue(outcome);
            throw new Error("prompt_answer_settled_before_crypto_barrier");
          }),
        ]);
        if (change === "profile") await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: admission.deviceId,
          deviceGeneration: admission.deviceGeneration, expectedRevision: admission.capabilityRevision, capabilities: [] });
        if (change === "revoke") await gateway.stub.deleteDevice({ ...gateway.access, deviceId: admission.deviceId });
        if (change === "archive") await gateway.stub.patchChannel({ ...gateway.access, channelId, archived: true });
        if (change === "delete") await gateway.stub.deleteChannel({ ...gateway.access, channelId });
        replacement = change === "replace" ? await ready(gateway) : null;
        await gateway.stub.testReleaseCryptoBarrier();
        const response = fixtureRpcValue(await pending);
        expect(response.status === 202).toBe(change === "none");
        expect(await rows(gateway, "app_prompt_answers")).toHaveLength(change === "none" ? 1 : 0);
      } catch (error) {
        failures.push(error);
      } finally {
        // Release and join the original held fetch on success and failure.
        if (barrierArmed) {
          try { await gateway.stub.testReleaseCryptoBarrier(); }
          catch (error) { failures.push(error); }
        }
        if (pending !== undefined) {
          const outcome = await pending;
          if ("error" in outcome && !failures.includes(outcome.error)) failures.push(outcome.error);
        }
        const sockets = replacement === null ? [hermes] : [hermes, replacement];
        const closed = await Promise.allSettled(sockets.map(closeLifecycleRaceSocket));
        for (const result of closed) {
          if (result.status === "rejected") failures.push(result.reason);
        }
      }
      if (failures.length === 1) throw failures[0];
      if (failures.length > 1) throw new AggregateError(failures, "prompt_race_and_cleanup_failed");
    },
  );

  it("migrates schema 9 while preserving FCM floors, and purges every owned table", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      state.storage.sql.exec("DELETE FROM push_provider_admission WHERE provider IN ('apns','unifiedpush')");
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) state.storage.sql.exec(`DROP TABLE ${table}`);
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 10");
      state.storage.sql.exec("UPDATE push_provider_admission SET not_before = 1234567, failure_count = 3, revision = 7");
    });
    await evictDurableObject(gateway.stub);
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(fresh, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one()).toEqual({ version: 19 });
      expect(state.storage.sql.exec("SELECT * FROM push_provider_admission ORDER BY provider").toArray()).toEqual([
        { provider: "apns", not_before: 0, failure_count: 0, revision: 0 },
        { provider: "fcm", not_before: 1234567, failure_count: 3, revision: 7 },
        { provider: "unifiedpush", not_before: 0, failure_count: 0, revision: 0 },
      ]);
      expect(state.storage.sql.exec<{ name: string }>(`SELECT name FROM sqlite_master
        WHERE type = 'index' AND name IN ('app_prompts_snapshot_expiry','app_prompts_record_expiry',
          'app_prompts_owner_connection','app_prompt_answers_expiry','app_control_actions_expiry') ORDER BY name`)
        .toArray().map((row) => row.name)).toEqual([
          "app_control_actions_expiry",
          "app_prompt_answers_expiry",
          "app_prompts_owner_connection",
          "app_prompts_record_expiry",
          "app_prompts_snapshot_expiry",
        ]);
    });
    const active = await setup();
    const messageId = await emit(active.hermes, stock(active.channelId));
    await request(active.gateway, active.admission, answer(active.channelId, messageId));
    await active.gateway.stub.requestLiveStop({ ...active.admission, type: "stop_run", channelId: active.channelId, clientActionId: crypto.randomUUID() });
    await active.gateway.stub.purge(active.gateway.access);
    for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions", "inbound_queue", "messages", "app_events"] as const) {
      expect(await rows(active.gateway, table)).toHaveLength(0);
    }
  });

  it("reserves room for the terminal edit when ordinary new events are quota blocked", async () => {
    const { gateway, channelId, admission, hermes } = await setup();
    const messageId = await emit(hermes, stock(channelId));
    await runInDurableObject(gateway.stub, (_instance, state) => {
      // Fill only unrelated retained rows; the real prompt's encrypted copies stay intact.
      for (let i = 1; i < MAX_CHANNEL_ACTIVE_EVENTS - 1; i += 1) state.storage.sql.exec(`INSERT INTO app_events
        (event_id,created_at,event_type,channel_id,message_id,key_version,nonce,ciphertext,expires_at,snapshot_count,revision,direction,aad_version)
        SELECT ?,created_at,event_type,channel_id,?,key_version,nonce,ciphertext,expires_at,0,revision,direction,aad_version
        FROM app_events WHERE sequence = 1`, `quota-${i}`, `unrelated-${i}`);
      state.storage.sql.exec("INSERT INTO active_event_refs SELECT sequence,channel_id,LENGTH(nonce)+LENGTH(ciphertext) FROM app_events WHERE event_id LIKE 'quota-%'");
    });
    expect((await request(gateway, admission, answer(channelId, messageId))).status).toBe(409);
    await gateway.stub.patchChannel({ ...gateway.access, channelId, archived: true });
    expect((await rows(gateway, "app_prompts"))[0]).toMatchObject({ state: "response_window_closed", ciphertext: null });
    expect(await rows(gateway, "app_events")).toHaveLength(MAX_CHANNEL_ACTIVE_EVENTS);
    hermes.close();
  });

  it("charges the prompt snapshot and keeps a quota rejection non-oracular", async () => {
    const { gateway, channelId, hermes } = await setup();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("INSERT INTO active_event_refs VALUES (999999,?,?)",channelId,MAX_CHANNEL_ACTIVE_BYTES-1);

    });
    hermes.send({ type: "outbound", requestId: "00000000000000000000000000000009", action: stock(channelId) });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "00000000000000000000000000000009",
      result: { success: false, error: "Action rejected" },
    });
    expect(await rows(gateway, "app_prompts")).toHaveLength(0);
    expect(await rows(gateway, "app_events")).toHaveLength(0);
    hermes.send({ type: "outbound", requestId: "quota-still-ready",
      action: { op: "get_chat_info", chat_id: channelId } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
  });

  it("shares the outbound-request cap and preserves the last existing slot", async () => {
    const { gateway, channelId, hermes } = await setup();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      _instance.testSetRetainedReceiptLimit(MAX_OUTBOUND_REQUESTS);
      const last = MAX_OUTBOUND_REQUESTS - 2;
      for (let start = 0; start <= last; start += 500) {
        state.storage.sql.exec(`WITH RECURSIVE ids(value) AS (
          VALUES (?) UNION ALL SELECT value + 1 FROM ids WHERE value < ?
        ) INSERT INTO outbound_requests
          (request_id,channel_id,fingerprint_hash,result_json,expires_at)
          SELECT 'ordinary-outbound-' || value, ?, 'ordinary', '{}', ? FROM ids`,
        start, Math.min(start + 499, last), channelId, Date.now() + 60_000);
      }
    });
    hermes.send({
      type: "outbound",
      requestId: "0000000000000000000000000000000b",
      action: stock(channelId),
    });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "0000000000000000000000000000000b",
      result: {
        success: false,
        error: "Action rejected",
      },
    });
    expect(await rows(gateway, "app_prompts")).toHaveLength(0);
    expect(await rows(gateway, "messages")).toHaveLength(0);
    expect(await rows(gateway, "app_events")).toHaveLength(0);
    hermes.close();
  });

  it("shares ordinary inbound and idempotency capacity with controls", async () => {
    {
      const { gateway, channelId, admission, hermes } = await setup();
      const messageId = await emit(hermes, stock(channelId));
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (let index = 0; index < MAX_INBOUND_QUEUE; index += 1) {
          state.storage.sql.exec(`INSERT INTO inbound_queue
            (buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
            VALUES (?, ?, ?, 3, 'app_to_hermes', 1, zeroblob(12), zeroblob(16), ?, ?, 1)`,
          `queue-${index}`, channelId, `queued-message-${index}`, Date.now() + 60_000, Date.now());
        }
      });
      const response = await request(gateway, admission, answer(channelId, messageId));
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({ error: "inbound_queue_quota_exceeded" });
      expect(await rows(gateway, "app_prompt_answers")).toHaveLength(0);
      expect(await rows(gateway, "inbound_queue")).toHaveLength(MAX_INBOUND_QUEUE);
      hermes.close();
    }
    {
      const { gateway, channelId, admission, hermes } = await setup();
      const messageId = await emit(hermes, stock(channelId));
      await runInDurableObject(gateway.stub, (_instance, state) => {
        _instance.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS+2);
        for (let index = 0; index < MAX_USER_SUBMISSIONS; index += 1) {
          state.storage.sql.exec(`INSERT INTO user_submissions
            (channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
            VALUES (?, ?, 'ordinary', ?, ?, ?, ?)`, channelId, `ordinary-${index}`,
          `ordinary-buffer-${index}`, `ordinary-event-${index}`, index, Date.now() + 60_000);
        }
      });
      const answerResponse = await request(gateway, admission, answer(channelId, messageId));
      expect(answerResponse.status).toBe(409);
      expect(await answerResponse.json()).toEqual({ error: "idempotency_quota_exceeded" });
      const stopResponse = await request(gateway, admission, {
        type: "stop_run",
        channelId,
        clientActionId: crypto.randomUUID(),
      });
      expect(stopResponse.status).toBe(409);
      expect(await stopResponse.json()).toEqual({ error: "idempotency_quota_exceeded" });
      expect(await rows(gateway, "app_prompt_answers")).toHaveLength(0);
      expect(await rows(gateway, "app_control_actions")).toHaveLength(0);
      await expect(hermes.next(40)).rejects.toThrow("websocket_frame_timeout");
      hermes.close();
    }
  });
});

import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
it("rejects a v3 prompt answer from a sibling conversation",async () => {
  const current=await conversationFixture();
  const first=textAction(current.root.channelId),second=textAction(current.root.channelId);
  for(const action of [first,second]) expect((await conversationRequest(current,"actions","POST",action)).status).toBe(201);
  const socket=await connectStockFixtureHermes(current.gateway);
  socket.send({type:"hello",platform:"relay",botId:""});
  await socket.next();
  for(let n=0;n<2;n++) {
    const frame=await socket.next() as {bufferId:string};
    socket.send({type:"inbound_ack",bufferId:frame.bufferId});
  }
  socket.send({type:"outbound",requestId:crypto.randomUUID().replaceAll("-",""),action:{
    ...stock(current.root.channelId),metadata:{thread_id:first.conversationId},
  }});
  const prompt=await socket.next() as {result:{success:boolean;message_id:string}};
  expect(prompt.result.success).toBe(true);
  const answer={type:"answer_prompt",channelId:current.root.channelId,conversationId:second.conversationId,
    answerId:crypto.randomUUID(),promptMessageId:prompt.result.message_id,promptId:"a1b2c3.1234abcd",optionId:"once"};
  expect((await conversationRequest(current,"actions","POST",answer)).status).toBe(409);
  expect((await conversationRequest(current,"actions","POST",{...answer,conversationId:first.conversationId})).status).toBe(202);
  const inbound=await socket.next() as {bufferId:string;event:{source:{chat_id:string;thread_id:string}}};
  expect(inbound.event.source).toMatchObject({chat_id:current.root.channelId,thread_id:first.conversationId});
  socket.send({type:"inbound_ack",bufferId:inbound.bufferId});
  socket.close();
});

it("closes a virtual conversation's prompt window on delete without deleting its root",async () => {
  const current=await conversationFixture();const action=textAction(current.root.channelId);
  expect((await conversationRequest(current,"actions","POST",action)).status).toBe(201);
  const socket=await connectStockFixtureHermes(current.gateway);
  try {
    socket.send({type:"hello",platform:"relay",botId:""});await socket.next();
    const queued=await socket.next() as {bufferId:string};socket.send({type:"inbound_ack",bufferId:queued.bufferId});
    const promptAction={...stock(current.root.channelId),metadata:{thread_id:action.conversationId}};
    socket.send({type:"outbound",requestId:crypto.randomUUID().replaceAll("-",""),action:promptAction});
    const prompt=await socket.next() as {result:{success:boolean;message_id:string}};
    expect(prompt.result.success).toBe(true);
    expect((await conversationRequest(current,`conversations/${action.conversationId}`,"DELETE",{
      channelId:current.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,
    })).status).toBe(200);
    const late=await conversationRequest(current,"actions","POST",{...answer(current.root.channelId,prompt.result.message_id),conversationId:action.conversationId});
    expect(late.status).toBe(410);
    socket.send({type:"outbound",requestId:crypto.randomUUID().replaceAll("-",""),action:{...promptAction,prompt_id:"a1b2c3.1234abce"}});
    expect(await socket.next()).toMatchObject({result:{success:false}});
    expect(await rows(current.gateway,"app_prompts")).toEqual([]);
    expect(await rows(current.gateway,"app_prompt_answers")).toEqual([]);
    expect(await current.gateway.stub.listChannels(current.gateway.access)).toHaveLength(1);
  } finally {socket.close();await socket.closed();}
});
