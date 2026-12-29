// SPDX-License-Identifier: MIT
import { SELF, runInDurableObject } from "cloudflare:test";
import { afterAll, describe, expect, it } from "vitest";
import ackV1Contract from "./fixtures/app-contract/ack-v1.json";
import ackV2Contract from "./fixtures/app-contract/ack-v2.json";
import capabilityProfileUpdateContract from "./fixtures/app-contract/capability-profile-update.json";
import capabilityProfileContract from "./fixtures/app-contract/capability-profile.json";
import channelListContract from "./fixtures/app-contract/channel-list.json";
import channelContract from "./fixtures/app-contract/channel.json";
import deviceV1Contract from "./fixtures/app-contract/device-v1.json";
import deviceV2Contract from "./fixtures/app-contract/device-v2.json";
import enrollmentTokenContract from "./fixtures/app-contract/enrollment-token.json";
import eventMetadataBaseContract from "./fixtures/app-contract/event-metadata-base.json";
import eventMetadataMediaBareContract from "./fixtures/app-contract/event-metadata-media-bare.json";
import eventMetadataMediaContract from "./fixtures/app-contract/event-metadata-media.json";
import eventMetadataPromptContract from "./fixtures/app-contract/event-metadata-prompt.json";
import eventMetadataRichBareContract from "./fixtures/app-contract/event-metadata-rich-bare.json";
import eventMetadataRichReactionsContract from "./fixtures/app-contract/event-metadata-rich-reactions.json";
import eventMetadataRichReplyContract from "./fixtures/app-contract/event-metadata-rich-reply.json";
import eventMetadataRichContract from "./fixtures/app-contract/event-metadata-rich.json";
import eventV1Contract from "./fixtures/app-contract/event-v1.json";
import eventV2Contract from "./fixtures/app-contract/event-v2.json";
import eventsV1Contract from "./fixtures/app-contract/events-v1.json";
import eventsV2EmptyContract from "./fixtures/app-contract/events-v2-empty.json";
import eventsV2GapContract from "./fixtures/app-contract/events-v2-gap.json";
import eventsV2Contract from "./fixtures/app-contract/events-v2.json";
import gatewayListPartialContract from "./fixtures/app-contract/gateway-list-partial.json";
import gatewayListContract from "./fixtures/app-contract/gateway-list.json";
import gatewayStatusContract from "./fixtures/app-contract/gateway-status.json";
import historyGapContract from "./fixtures/app-contract/history-gap.json";
import mediaActionStatusContract from "./fixtures/app-contract/media-action-status.json";
import mediaContextContract from "./fixtures/app-contract/media-context.json";
import mediaDescriptorContract from "./fixtures/app-contract/media-descriptor.json";
import mediaRecipientContract from "./fixtures/app-contract/media-recipient.json";
import mediaSendIntentReplyContract from "./fixtures/app-contract/media-send-intent-reply.json";
import mediaSendIntentContract from "./fixtures/app-contract/media-send-intent.json";
import mediaUploadIntentContract from "./fixtures/app-contract/media-upload-intent.json";
import messageAcceptedContract from "./fixtures/app-contract/message-accepted.json";
import previewCredentialContract from "./fixtures/app-contract/preview-credential.json";
import promptAnswerAcceptedContract from "./fixtures/app-contract/prompt-answer-accepted.json";
import promptOptionBareContract from "./fixtures/app-contract/prompt-option-bare.json";
import promptOptionContract from "./fixtures/app-contract/prompt-option.json";
import promptContract from "./fixtures/app-contract/prompt.json";
import protocolV1Contract from "./fixtures/app-contract/protocol-v1.json";
import protocolV2Contract from "./fixtures/app-contract/protocol-v2.json";
import qualifiedChannelContract from "./fixtures/app-contract/qualified-channel.json";
import qualifiedTopologyContract from "./fixtures/app-contract/qualified-topology.json";
import reactionContract from "./fixtures/app-contract/reaction.json";
import stopRequestedContract from "./fixtures/app-contract/stop-requested.json";
import submissionV1Contract from "./fixtures/app-contract/submission-v1.json";
import mediaAck from "./fixtures/app-contract/media-ack.json";
import mediaDisposition from "./fixtures/app-contract/media-disposition.json";
import liveFrame from "./fixtures/app-contract/live-frame.json";
import transientReset from "./fixtures/app-contract/transient-reset.json";
import topologyChanged from "./fixtures/app-contract/topology-changed.json";
import { enrollGateway, qualifyMediaGateway, withControlledGatewayAlarms, SocketDriver, type EnrolledGateway } from "./helpers";
import { implementedAppCapabilities, fixedBaseV2Capabilities } from "../src/app-protocol";
import { fixtureAppFetch, withFixtureHermesSocket } from "./stock-fixture";

const fixtures: Record<string, { keys: string[]; sample: object }> = {
  "media-ack": mediaAck,
  "media-disposition": mediaDisposition,
  "live-frame": liveFrame,
  "transient-reset": transientReset,
  "topology-changed": topologyChanged,
  "ack-v1": ackV1Contract,
  "ack-v2": ackV2Contract,
  "capability-profile-update": capabilityProfileUpdateContract,
  "capability-profile": capabilityProfileContract,
  "channel-list": channelListContract,
  "channel": channelContract,
  "device-v1": deviceV1Contract,
  "device-v2": deviceV2Contract,
  "enrollment-token": enrollmentTokenContract,
  "event-metadata-base": eventMetadataBaseContract,
  "event-metadata-media-bare": eventMetadataMediaBareContract,
  "event-metadata-media": eventMetadataMediaContract,
  "event-metadata-prompt": eventMetadataPromptContract,
  "event-metadata-rich-bare": eventMetadataRichBareContract,
  "event-metadata-rich-reactions": eventMetadataRichReactionsContract,
  "event-metadata-rich-reply": eventMetadataRichReplyContract,
  "event-metadata-rich": eventMetadataRichContract,
  "event-v1": eventV1Contract,
  "event-v2": eventV2Contract,
  "events-v1": eventsV1Contract,
  "events-v2-empty": eventsV2EmptyContract,
  "events-v2-gap": eventsV2GapContract,
  "events-v2": eventsV2Contract,
  "gateway-list-partial": gatewayListPartialContract,
  "gateway-list": gatewayListContract,
  "gateway-status": gatewayStatusContract,
  "history-gap": historyGapContract,
  "media-action-status": mediaActionStatusContract,
  "media-context": mediaContextContract,
  "media-descriptor": mediaDescriptorContract,
  "media-recipient": mediaRecipientContract,
  "media-send-intent-reply": mediaSendIntentReplyContract,
  "media-send-intent": mediaSendIntentContract,
  "media-upload-intent": mediaUploadIntentContract,
  "message-accepted": messageAcceptedContract,
  "preview-credential": previewCredentialContract,
  "prompt-answer-accepted": promptAnswerAcceptedContract,
  "prompt-option-bare": promptOptionBareContract,
  "prompt-option": promptOptionContract,
  "prompt": promptContract,
  "protocol-v1": protocolV1Contract,
  "protocol-v2": protocolV2Contract,
  "qualified-channel": qualifiedChannelContract,
  "qualified-topology": qualifiedTopologyContract,
  "reaction": reactionContract,
  "stop-requested": stopRequestedContract,
  "submission-v1": submissionV1Contract,
};

const observed = new Set<string>();
afterAll(() => expect([...observed].sort()).toEqual(Object.keys(fixtures).sort()));

function shape(name: string, value: unknown): Record<string, any> {
  expect(value, name).toBeTypeOf("object");
  expect(value, name).not.toBeNull();
  const object = value as Record<string, any>;
  expect(Object.keys(object).sort(), name).toEqual([...fixtures[name]!.keys].sort());
  observed.add(name);
  return object;
}
async function reply(name: string, pending: Promise<Response>, status = 200) {
  const response = await pending;
  expect(response.status, name).toBe(status);
  return shape(name, await response.json());
}
function app(gateway: EnrolledGateway, path: string, method = "GET", body?: unknown) {
  return fixtureAppFetch(gateway, path, {
    method, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}
async function empty(pending: Promise<Response>, status = 204) {
  const response = await pending;
  expect(response.status).toBe(status);
  expect(await response.text()).toBe("");
}

async function live(gateway: EnrolledGateway, path: string, rich = false) {
  const response = await fixtureAppFetch(gateway, path, { headers: { upgrade: "websocket" } });
  expect(response.status).toBe(101);
  expect(response.webSocket).not.toBeNull();
  response.webSocket!.accept();
  const socket = new SocketDriver(response.webSocket!);
  try {
    if (rich) {
      const reset = shape("live-frame", await socket.next());
      shape("transient-reset", reset.event);
      await reply("channel", app(gateway, "channels", "POST", { displayName: "Live topology" }), 201);
      const topology = shape("live-frame", await socket.next());
      shape("topology-changed", topology.event);
    }
  } finally {
    socket.close();
    await socket.closed();
  }
}

describe("installed app response contract", () => {
  it("keeps both gateway status routes at the installed app key set", async () => {
    const gateway = await enrollGateway();
    const headers = { authorization: `Bearer test-account:${gateway.accountId}` };
    const list = await SELF.fetch("https://relay.test/v1/relay/gateways", { headers });
    expect(list.status).toBe(200);
    const body = await list.json() as { gateways: Record<string, unknown>[] };
    shape("gateway-list", body);
    expect(body.gateways).toHaveLength(1);
    shape("gateway-status", body.gateways[0]);
    const one = await SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}`, { headers });
    expect(one.status).toBe(200);
    shape("gateway-status", await one.json());
  });
  it("marks a gateway list with an unreadable status incomplete", async () => {
    const healthy = await enrollGateway();
    const broken = await enrollGateway(healthy.accountId);
    await runInDurableObject(broken.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE gateway_meta SET state = 'PREPARED'");
    });
    const headers = { authorization: `Bearer test-account:${healthy.accountId}` };
    const list = await SELF.fetch("https://relay.test/v1/relay/gateways", { headers });
    expect(list.status).toBe(200);
    const body = shape("gateway-list-partial", await list.json());
    expect(body.complete).toBe(false);
    expect(body.gateways).toHaveLength(1);
    shape("gateway-status", body.gateways[0]);
  });
  it("keeps enrollment and both protocol descriptors closed", async () => {
    const accountId = crypto.randomUUID();
    await reply("enrollment-token", SELF.fetch("https://relay.test/v1/relay/enrollment-tokens", {
      method: "POST", headers: { authorization: `Bearer test-account:${accountId}` },
    }), 201);
    for (const version of [1, 2]) {
      await reply(`protocol-v${version}`, SELF.fetch(`https://relay.test/v1/relay/protocol?maxVersion=${version}&accept=${implementedAppCapabilities.join(",")}`, {
        headers: { authorization: `Bearer test-account:${accountId}` },
      }));
    }
  });

  it("keeps legacy channels, devices, submissions, pages and ACKs closed", async () => {
    const gateway = await enrollGateway();
    const channel = await reply("channel", app(gateway, "channels", "POST", { displayName: "Contract" }), 201);
    const list = await reply("channel-list", app(gateway, "channels"));
    for (const row of list.channels) shape("channel", row);
    await reply("channel", app(gateway, `channels/${channel.channelId}`, "PATCH", { displayName: "Renamed" }));
    const deviceId = crypto.randomUUID();
    await reply("device-v1", app(gateway, "devices", "POST", { deviceId }), 201);
    await live(gateway, `live?deviceId=${deviceId}`);
    const submission = await reply("submission-v1", app(gateway, "messages", "POST", {
      channelId: channel.channelId, clientMessageId: crypto.randomUUID(), text: "Synthetic message",
    }), 201);
    const page = await reply("events-v1", app(gateway, `events?deviceId=${deviceId}&after=0&limit=50`));
    expect(page.events).toHaveLength(1);
    for (const event of page.events) shape("event-v1", event);
    await reply("ack-v1", app(gateway, `devices/${deviceId}/ack`, "POST", { throughCursor: submission.sequence }));
    const base = `protocolVersion=2&accept=${fixedBaseV2Capabilities.join(",")}`;
    const versioned = await reply("device-v2", app(gateway, `devices?${base}`, "POST", { deviceId }), 201);
    await reply("ack-v2", app(gateway, `devices/${deviceId}/ack?${base}&deviceGeneration=${versioned.deviceGeneration}`, "POST", { throughCursor: submission.sequence }));
    await empty(app(gateway, `devices/${deviceId}/push-token`, "PUT", { provider: "fcm", token: "synthetic-contract-token" }));
    await reply("preview-credential", app(gateway, `devices/${deviceId}/preview-credential`, "POST"));
    await empty(app(gateway, `devices/${deviceId}/push-token`, "DELETE"));
    await empty(app(gateway, `channels/${channel.channelId}`, "DELETE"));
    await empty(app(gateway, `devices/${deviceId}`, "DELETE"));
    const revoked = await SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}`, {
      method: "DELETE", headers: { authorization: `Bearer test-account:${gateway.accountId}` },
    });
    await empty(Promise.resolve(revoked));
  });

  it("keeps rich profiles, topology, actions, nested media and prompt replies closed", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const channel = await reply("channel", app(gateway, "channels", "POST", { displayName: "Rich contract" }), 201);
    const deviceId = crypto.randomUUID();
    const base = `protocolVersion=2&accept=${implementedAppCapabilities.join(",")}`;
    const device = await reply("device-v2", app(gateway, `devices?${base}`, "POST", { deviceId }), 201);
    const profile = await reply("capability-profile-update", app(gateway, `devices/${deviceId}/capability-profile?${base}`, "PUT", {
      deviceGeneration: device.deviceGeneration, expectedRevision: 0,
      capabilities: implementedAppCapabilities.filter(name => !fixedBaseV2Capabilities.some(base => base === name)).sort(),
    }));
    await reply("capability-profile", app(gateway, `devices/${deviceId}/capability-profile?${base}&deviceGeneration=${device.deviceGeneration}`));
    const rich = `${base}&deviceId=${deviceId}&deviceGeneration=${device.deviceGeneration}&capabilityRevision=${profile.capabilityRevision}`;
    await live(gateway, `live?${rich}`, true);
    const topology = await reply("qualified-topology", app(gateway, `channels?${rich}`));
    for (const row of topology.channels) shape("qualified-channel", row);
    const pagePath = (accept: readonly string[], after = 0) => `events?protocolVersion=2&accept=${accept.join(",")}&deviceId=${deviceId}&deviceGeneration=${device.deviceGeneration}&capabilityRevision=${profile.capabilityRevision}&after=${after}&limit=50`;
    await reply("events-v2-empty", app(gateway, pagePath(implementedAppCapabilities)));
    const text = await reply("message-accepted", app(gateway, `actions?${rich}`, "POST", {
      type: "send_text", channelId: channel.channelId, clientMessageId: crypto.randomUUID(), text: "Synthetic rich text",
    }), 201);
    const replyText = await reply("message-accepted", app(gateway, `actions?${rich}`, "POST", {
      type: "send_reply", channelId: channel.channelId, clientMessageId: crypto.randomUUID(), replyToMessageId: text.messageId, text: "Synthetic reply",
    }), 201);
    for (const [name, decorations] of [
      ["event-metadata-base", []], ["event-metadata-rich-bare", ["rich_text_events"]],
      ["event-metadata-rich-reply", ["reply_references"]], ["event-metadata-rich-reactions", ["reaction_snapshots"]],
      ["event-metadata-rich", ["reply_references", "reaction_snapshots", "rich_text_events"]],
    ] as const) {
      const page = await reply("events-v2", app(gateway, pagePath([...fixedBaseV2Capabilities, ...decorations])));
      for (const event of page.events) {
        shape("event-v2", event);
        shape(name, event.metadata);
      }
    }
    const bytes = new TextEncoder().encode("bytes");
    const digest = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), b => b.toString(16).padStart(2, "0")).join("");
    for (const withReply of [false, true]) {
      const actionId = crypto.randomUUID(), messageId = crypto.randomUUID();
      await reply("media-context", app(gateway, `devices/${deviceId}/media-context?${base}&deviceGeneration=${device.deviceGeneration}&capabilityRevision=${profile.capabilityRevision}`));
      const uploaded = await reply("media-action-status", fixtureAppFetch(gateway, `media?${rich}`, {
        method: "POST", body: bytes, headers: {
          "content-type": "application/octet-stream", "content-length": String(bytes.length),
          "x-media-filename-utf8": btoa("contract.bin").replace(/=+$/, ""),
          "x-media-action-id": actionId, "x-hermes-channel-id": channel.channelId,
          "x-client-message-id": messageId, "x-media-kind": "document", "x-media-sha256": digest,
        },
      }), 201);
      shape("media-upload-intent", uploaded.uploadIntent);
      await reply("message-accepted", app(gateway, `actions?${rich}`, "POST", {
        type: "send_media", channelId: channel.channelId, clientMessageId: messageId,
        mediaActionId: actionId, mediaId: uploaded.mediaId, mediaKind: "document", caption: "Synthetic file",
        ...(withReply ? { replyToMessageId: replyText.messageId } : {}),
      }), 201);
      const committed = await reply("media-action-status", app(gateway, `media-actions/${actionId}?${rich}`));
      shape("media-upload-intent", committed.uploadIntent);
      shape(withReply ? "media-send-intent-reply" : "media-send-intent", committed.sendIntent);
      shape("message-accepted", committed.acceptedResult);
      for (const [name, accept] of [["event-metadata-media", implementedAppCapabilities],
        ["event-metadata-media-bare", [...fixedBaseV2Capabilities, "private_media"]]] as const) {
        const page = await reply("events-v2", app(gateway, pagePath(accept)));
        const event = page.events.find((event: any) => event.metadata.media?.mediaId === uploaded.mediaId);
        shape("event-v2", event);
        const metadata = shape(name, event.metadata);
        shape("media-descriptor", metadata.media);
        shape("media-recipient", metadata.recipient);
        const download = await app(gateway, `media/${uploaded.mediaId}?${rich}&eventId=${event.eventId}`);
        expect(download.status).toBe(200);
        expect(new Uint8Array(await download.arrayBuffer())).toEqual(bytes);
      }
    }
    // A cancelled, never-uploaded action must retain the same status key set.
    const cancelledId = crypto.randomUUID();
    await empty(app(gateway, `media-actions/${cancelledId}?${rich}`, "DELETE"));
    await reply("media-action-status", app(gateway, `media-actions/${cancelledId}?${rich}`));
    await withFixtureHermesSocket(gateway, async socket => {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      // Drain and ACK app messages so stock control results are unambiguous.
      for (let i = 0; i < 4; i++) {
        const frame = await socket.next() as { bufferId: string };
        socket.send({ type: "inbound_ack", bufferId: frame.bufferId });
      }
      socket.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action: {
        op: "react", chat_id: channel.channelId, message_id: replyText.messageId, emoji: "👍", remove: false, metadata: {},
      } });
      expect(await socket.next()).toMatchObject({ result: { success: true } });
      const reactionsPage = await reply("events-v2", app(gateway, pagePath(implementedAppCapabilities)));
      const reactionEvent = reactionsPage.events.find((event: any) => event.metadata.reactions?.length > 0);
      shape("reaction", reactionEvent.metadata.reactions[0]);
      socket.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action: {
        op: "prompt", chat_id: channel.channelId, content: "Synthetic approval", prompt_kind: "approval",
        prompt_id: "a1b2c3.1234abcd", options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }],
        reply_to: null, metadata: {},
      } });
      const result = await socket.next() as { result: { success: boolean; message_id: string } };
      expect(result.result.success).toBe(true);
      const page = await reply("events-v2", app(gateway, pagePath(implementedAppCapabilities)));
      const promptEvent = page.events.find((event: any) => event.metadata.contentKind === "prompt");
      shape("event-v2", promptEvent);
      const metadata = shape("event-metadata-prompt", promptEvent.metadata);
      const prompt = shape("prompt", metadata.prompt);
      shape("prompt-option", prompt.options[0]);
      shape("prompt-option", prompt.options[1]);
      socket.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action: {
        op: "prompt", chat_id: channel.channelId, content: "Synthetic choice", prompt_kind: "clarify",
        prompt_id: "a1b2c3.1234abce", options: [{ id: "c0", label: "Synthetic choice" }, { id: "other", label: "✏️ Other (type your answer)" }],
        reply_to: null, metadata: {},
      } });
      expect(await socket.next()).toMatchObject({ result: { success: true } });
      const choicesPage = await reply("events-v2", app(gateway, pagePath(implementedAppCapabilities)));
      const choicesEvent = choicesPage.events.find((event: any) => event.metadata.prompt?.kind === "clarify");
      const choices = shape("prompt", choicesEvent.metadata.prompt);
      for (const option of choices.options) shape("prompt-option-bare", option);
      await reply("prompt-answer-accepted", app(gateway, `actions?${rich}`, "POST", {
        type: "answer_prompt", channelId: channel.channelId, answerId: crypto.randomUUID(),
        promptMessageId: result.result.message_id, promptId: prompt.promptId, optionId: "once",
      }), 202);
      await socket.next();
      await reply("stop-requested", app(gateway, `actions?${rich}`, "POST", {
        type: "stop_run", channelId: channel.channelId, clientActionId: crypto.randomUUID(),
      }), 202);
      await socket.next();
    });
    const page = await reply("events-v2", app(gateway, pagePath(implementedAppCapabilities)));
    const mediaDispositions = page.events.filter((event: any) => event.metadata.contentKind === "media").map((event: any) => ({
      eventId: event.eventId, mediaId: event.metadata.media.mediaId,
      disposition: "saved", size: bytes.length, sha256: digest,
    }));
    const ack = await reply("media-ack", app(gateway, `devices/${deviceId}/ack?${base}&deviceGeneration=${device.deviceGeneration}&capabilityRevision=${profile.capabilityRevision}`, "POST", {
      throughCursor: page.nextCursor, mediaDispositions,
    }));
    for (const disposition of ack.mediaDispositions) shape("media-disposition", disposition);
    await empty(app(gateway, `channels/${channel.channelId}`, "DELETE"));
    const gap = await reply("events-v2-gap", app(gateway, pagePath(implementedAppCapabilities, 0)));
    shape("history-gap", gap.gap);
  }, 30_000);
});

// V3 shares the frozen corpus but exercises its own real HTTP routes. The
// installed v1/v2 key assertions above intentionally stay independent.
import { isV3Contract } from "../src/conversation-protocol";
import { conversationCapabilities, conversationFixture, conversationQuery, conversationRequest, textAction } from "./conversation-fixture";
const v3Fixtures = import.meta.glob("./fixtures/app-contract/v3-*.json",{eager:true,import:"default"}) as Record<string,{keys:string[];sample:Record<string,unknown>}>;
const v3Observed=new Set<string>();
afterAll(()=>expect([...v3Observed].sort()).toEqual(Object.keys(v3Fixtures).map(path=>path.split("/v3-")[1]!.replace(".json","")).sort()));
function shapeV3(name:string,value:unknown,contract:string) {
  const fixture=v3Fixtures[`./fixtures/app-contract/v3-${name}.json`];
  if (fixture === undefined) throw new Error("v3_fixture_missing");
  expect(Object.keys(value as object).sort(),name).toEqual([...fixture.keys].sort());
  expect(isV3Contract(contract,value),name).toBe(true);
  const actual=value as Record<string,any>;
  if (name.startsWith("error-")) expect(actual.error,name).toBe(fixture.sample.error);
  if (name.startsWith("descriptor-")) {
    expect(actual.lifecycle,name).toBe(fixture.sample.lifecycle);
    expect(actual.origin,name).toBe(fixture.sample.origin);
  }
  if (name.startsWith("durable-event-metadata-")) expect(Object.keys(actual.metadata).sort(),name).toEqual(Object.keys(fixture.sample.metadata as object).sort());
  v3Observed.add(name);
  return actual;
}

describe("conversation v3 response contract",() => {
  it("round-trips discovery, registration, profile, sends, pages, title and deletion",async () => {
    const setup=await conversationFixture();
    for(const suffix of ["conversations?", "conversations?after=0&"]) {
      const duplicate=await fixtureAppFetch(setup.gateway,`${suffix}${conversationQuery(setup.profile)}&after=0&after=0`);
      expect(duplicate.status).toBe(422);expect(await duplicate.json()).toEqual({error:"invalid_request"});
    }
    expect((await conversationRequest(setup,"conversations/not-a-uuid","DELETE",{
      channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,
    })).status).toBe(422);
    const discovery=await SELF.fetch(`https://relay.test/v1/relay/protocol?maxVersion=3&accept=${conversationCapabilities.join(",")}`,{
      headers:{authorization:`Bearer test-account:${setup.gateway.accountId}`},
    });
    shapeV3("protocol",await discovery.json(),"ProtocolDescriptor");
    const prefix=`protocolVersion=3&accept=${conversationCapabilities.join(",")}`;
    const registrationBody=shapeV3("device-registration-request",{deviceId:crypto.randomUUID()},"DeviceRegistrationRequest");
    const registration=await app(setup.gateway,`devices?${prefix}`,"POST",registrationBody);
    expect(registration.status).toBe(201);
    const device=shapeV3("device-registration",await registration.json(),"DeviceRegistration");
    const updateBody=shapeV3("capability-profile-request",{
      deviceGeneration:device.deviceGeneration,expectedRevision:0,capabilities:["conversation_threads"],
    },"CapabilityProfileRequest");
    const updated=await app(setup.gateway,`devices/${device.deviceId}/capability-profile?${prefix}`,"PUT",updateBody);
    expect(updated.status).toBe(200);
    shapeV3("capability-profile-update",await updated.json(),"CapabilityProfile");
    const profile=await app(setup.gateway,`devices/${device.deviceId}/capability-profile?${prefix}&deviceGeneration=${device.deviceGeneration}`);
    shapeV3("capability-profile",await profile.json(),"CapabilityProfile");
    const scope=Object.fromEntries(conversationQuery(setup.profile));
    const parsedScope={...scope,protocolVersion:3,capabilityRevision:setup.profile.capabilityRevision};
    shapeV3("scoped-query",parsedScope,"ScopedQuery");
    const action={...v3Fixtures["./fixtures/app-contract/v3-send-text.json"]!.sample,...textAction(setup.root.channelId)};
    shapeV3("send-text",action,"SendTextAction");
    shapeV3("address",{channelId:action.channelId,conversationId:action.conversationId},"ConversationAddress");
    const acceptedResponse=await conversationRequest(setup,"actions","POST",action);
    expect(acceptedResponse.status).toBe(201);
    const accepted=shapeV3("message-accepted",await acceptedResponse.json(),"MessageAccepted");
    shapeV3("events-query",{...parsedScope,after:0,limit:50},"EventsQuery");
    const pageResponse=await conversationRequest(setup,"events","GET",undefined,{after:"0",limit:"50",accept:[...fixedBaseV2Capabilities,"conversation_threads"].join(",")});
    expect(pageResponse.status).toBe(200);
    const page=shapeV3("events-page",await pageResponse.json(),"EventPage");
    shapeV3("durable-event",page.events[0],"DurableEvent");
    shapeV3("descriptor-thread",page.events[0].conversation,"ConversationDescriptor");
    const listResponse=await conversationRequest(setup,"conversations","GET",undefined,{after:"0",limit:"1"});
    const firstList=shapeV3("conversation-list-page",await listResponse.json(),"ConversationListPage");
    expect(firstList.nextAfter).not.toBeNull();
    const nextQuery={after:String(firstList.nextAfter),limit:"1",topologyRevision:String(firstList.topologyRevision)};
    shapeV3("list-query-next",{...parsedScope,after:firstList.nextAfter,limit:1,topologyRevision:firstList.topologyRevision},"ConversationListQuery");
    expect((await conversationRequest(setup,"conversations","GET",undefined,nextQuery)).status).toBe(200);
    shapeV3("list-query",{...parsedScope,after:0},"ConversationListQuery");
    const complete=await conversationRequest(setup,"conversations","GET",undefined,{after:"0"});
    const completeList=shapeV3("conversation-list-last-page",await complete.json(),"ConversationListPage");
    expect(completeList.nextAfter).toBeNull();
    shapeV3("descriptor-legacy-root",completeList.conversations.find((c:any)=>c.conversationId === setup.root.channelId),"ConversationDescriptor");
    for (const [name,path,method,body] of [
      ["error-idempotency-conflict","actions","POST",{...action,text:"changed"}],
      ["error-conversation-not-found",`conversations/${crypto.randomUUID()}`,"PATCH",{channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,title:"unknown"}],
      ["error-revision-conflict",`conversations/${action.conversationId}`,"PATCH",{channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:2,title:"wrong revision"}],
    ] as const) {
      const response=await conversationRequest(setup,path,method,body);
      expect(response.status).toBe(name === "error-conversation-not-found" ? 404 : 409);
      shapeV3(name,await response.json(),"ConversationError");
    }
    const renamedResponse=await conversationRequest(setup,`conversations/${action.conversationId}`,"PATCH",{
      ...v3Fixtures["./fixtures/app-contract/v3-patch-request.json"]!.sample,channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,
    });
    expect(renamedResponse.status).toBe(200);
    const renamed=shapeV3("patch-result",await renamedResponse.json(),"ConversationDescriptor");
    shapeV3("patch-request",{...v3Fixtures["./fixtures/app-contract/v3-patch-request.json"]!.sample,channelId:setup.root.channelId},"PatchConversationRequest");
    const topologyRace=await conversationRequest(setup,"conversations","GET",undefined,nextQuery);
    expect(topologyRace.status).toBe(409);
    shapeV3("error-topology-changed",await topologyRace.json(),"ConversationError");
    const clearedResponse=await conversationRequest(setup,`conversations/${action.conversationId}`,"PATCH",{
      ...v3Fixtures["./fixtures/app-contract/v3-patch-clear-title.json"]!.sample,channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:renamed.revision,
    });
    expect(clearedResponse.status).toBe(200);
    const cleared=shapeV3("patch-result",await clearedResponse.json(),"ConversationDescriptor");
    expect(cleared.title).toBeNull();
    shapeV3("patch-clear-title",{channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:renamed.revision,title:null},"PatchConversationRequest");
    shapeV3("ack-request",{throughCursor:accepted.sequence},"AckRequest");
    const ackResponse=await conversationRequest(setup,`devices/${setup.profile.deviceId}/ack`,"POST",{throughCursor:accepted.sequence});
    expect(ackResponse.status).toBe(200);
    shapeV3("ack-result",await ackResponse.json(),"AckResult");
    const emptied=await conversationRequest(setup,"events","GET",undefined,{after:String(accepted.sequence)});
    shapeV3("events-empty",await emptied.json(),"EventPage");
    const deletedResponse=await conversationRequest(setup,`conversations/${action.conversationId}`,"DELETE",{
      ...v3Fixtures["./fixtures/app-contract/v3-delete-request.json"]!.sample,channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:cleared.revision,
    });
    expect(deletedResponse.status).toBe(200);
    const deleted=shapeV3("delete-result",await deletedResponse.json(),"ConversationDescriptor");
    shapeV3("descriptor-deleted",deleted,"ConversationDescriptor");
    shapeV3("delete-request",{channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:cleared.revision},"DeleteConversationRequest");
    const late=await conversationRequest(setup,"actions","POST",{...action,clientMessageId:crypto.randomUUID()});
    expect(late.status).toBe(410);
    shapeV3("error-conversation-deleted",await late.json(),"ConversationError");
    const gap=await conversationRequest(setup,"events","GET",undefined,{after:"0"});
    const lost=shapeV3("events-gap",await gap.json(),"EventPage");
    shapeV3("gap-complete",lost.gap,"HistoryGap");
  });
});

import { ConversationStore } from "../src/conversation-store";
import { RetentionCleanup, withCleanupBudget } from "../src/retention-cleanup";

describe("conversation v3 nested route contracts",() => {
  it("round-trips stock descriptors, rich events, live frames, prompts and Stop",async () => {
    const setup=await conversationFixture();
    // Keep synthetic provider delivery from invalidating preview credentials.
    await withControlledGatewayAlarms(setup.gateway,async()=>{
    const action=textAction(setup.root.channelId);
    expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(201);
    const response=await fixtureAppFetch(setup.gateway,`live?${conversationQuery(setup.profile)}`,{headers:{upgrade:"websocket"}});
    expect(response.status).toBe(101);response.webSocket!.accept();
    const live=new SocketDriver(response.webSocket!);
    const nextLive=async (name:string,contract:string) => {
      const frame=shapeV3("live-frame",await live.next(),"LiveFrame");
      return shapeV3(name,frame.event,contract);
    };
    try {
      await nextLive("live-reset","TransientStatusReset");
      await setup.gateway.stub.registerPushToken({...setup.gateway.access,deviceId:setup.profile.deviceId,provider:"fcm",token:"synthetic-v3-contract-push"});
      await setup.gateway.stub.testSetNewHermesConnectionDescriptorProfile("linked");
      await withFixtureHermesSocket(setup.gateway,async socket => {
        socket.send({type:"hello",platform:"relay",botId:""});await socket.next();
        const initial=await socket.next() as {bufferId:string};socket.send({type:"inbound_ack",bufferId:initial.bufferId});
        const emit=async (value:Record<string,unknown>) => {
          socket.send({type:"outbound",requestId:crypto.randomUUID().replaceAll("-",""),action:value});
          const result=await socket.next() as {result:Record<string,any>};expect(result.result.success).toBe(true);return result.result;
        };
        const page=async (decorations?:string[]) => {
          const extras:Record<string,string>=decorations === undefined ? {} : {accept:[...fixedBaseV2Capabilities,"conversation_threads",...decorations].join(",")};
          return await (await conversationRequest(setup,"events","GET",undefined,{after:"0",...extras})).json() as {events:Record<string,any>[]};
        };
        const replyAction=shapeV3("send-reply",{...textAction(setup.root.channelId,action.conversationId),type:"send_reply",replyToMessageId:action.clientMessageId},"SendReplyAction");
        expect((await conversationRequest(setup,"actions","POST",replyAction)).status).toBe(201);
        const queued=await socket.next() as {bufferId:string};socket.send({type:"inbound_ack",bufferId:queued.bufferId});
        shapeV3("durable-frame",await live.next(),"DurableFrame");
        for(const [name,decorations] of [
          ["durable-event-metadata-rich",["rich_text_events","reply_references","reaction_snapshots"]],
          ["durable-event-metadata-rich-reply",["reply_references"]],
          ["durable-event-metadata-rich-reactions",["reaction_snapshots"]],
        ] as const) shapeV3(name,(await page([...decorations])).events.at(-1),"DurableEvent");
        const route={chat_id:setup.root.channelId,metadata:{thread_id:action.conversationId}};
        await emit({op:"typing",...route,content:"Synthetic progress"});await nextLive("live-status","TransientStatus");
        await emit({op:"typing",...route,content:""});await nextLive("live-clear","TransientStatusClear");
        await emit({op:"send",...route,content:"Synthetic stock reply"});
        shapeV3("durable-frame",await live.next(),"DurableFrame");
        const credential=await setup.gateway.stub.issuePreviewCredential({...setup.gateway.access,deviceId:setup.profile.deviceId});
        const previewEvent=(await page()).events.find(event=>event.direction === "hermes_to_app" && event.metadata.contentKind === "text")!;
        const previewQuery=shapeV3("preview-read",{...Object.fromEntries(conversationQuery(setup.profile)),protocolVersion:3,
          capabilityRevision:setup.profile.capabilityRevision,cursor:previewEvent.sequence,eventId:previewEvent.eventId,
          channelId:setup.root.channelId,conversationId:action.conversationId},"PreviewReadQuery");
        const preview=await SELF.fetch(`https://relay.test/v1/relay/gateways/${setup.gateway.gatewayId}/devices/${setup.profile.deviceId}/notification-preview?${new URLSearchParams(Object.entries(previewQuery).map(([key,value])=>[key,String(value)]))}`,{
          headers:{authorization:`HermesPreview ${credential.credential}`},
        });
        expect(preview.status,preview.headers.get("x-hermes-preview-reason") ?? "preview").toBe(200);
        expect(await preview.json()).toMatchObject({eventId:previewEvent.eventId,text:"Synthetic stock reply"});
        const promptId="a1b2c3.1234abcd";
        const prompt=await emit({op:"prompt",...route,content:"Synthetic approval",prompt_kind:"approval",prompt_id:promptId,
          options:[{id:"once",label:"Allow Once",style:"primary"},{id:"deny",label:"Deny",style:"danger"}],reply_to:null});
        shapeV3("durable-frame",await live.next(),"DurableFrame");
        const promptEvent=(await page()).events.find(event=>event.metadata.contentKind === "prompt");
        shapeV3("durable-event-metadata-prompt",promptEvent,"DurableEvent");
        const answer=shapeV3("answer-prompt",{type:"answer_prompt",channelId:setup.root.channelId,conversationId:action.conversationId,
          answerId:crypto.randomUUID(),promptMessageId:prompt.message_id,promptId,optionId:"once"},"AnswerPromptAction");
        const answered=await conversationRequest(setup,"actions","POST",answer);expect(answered.status).toBe(202);
        shapeV3("prompt-answer-accepted",await answered.json(),"PromptAnswerAccepted");await socket.next();
        // The prompt lifecycle event is durable and independent from Stop.
        await live.next();
        const stop=shapeV3("stop-run",{type:"stop_run",channelId:setup.root.channelId,conversationId:action.conversationId,clientActionId:crypto.randomUUID()},"StopRunAction");
        const stopped=await conversationRequest(setup,"actions","POST",stop);expect(stopped.status).toBe(202);
        shapeV3("stop-requested",await stopped.json(),"StopRequested");await socket.next();
        for(const job of [null,"daily-brief"]) {
          const created=await emit({op:"thread_create",chat_id:setup.root.channelId,thread_name:"Synthetic stock conversation",metadata:{}});
          await nextLive("topology-hint","TopologyChanged");
          if (job !== null) {
            await emit({op:"send",chat_id:setup.root.channelId,content:"Synthetic cron delivery",metadata:{thread_id:created.thread_id,job_id:job}});
            shapeV3("durable-frame",await live.next(),"DurableFrame");
          }
          else {
            for(const metadata of [{thread_id:created.thread_id},{thread_id:created.thread_id,job_id:"existing-origin-job"}]) {
              await emit({op:"send",chat_id:setup.root.channelId,content:"Synthetic existing origin delivery",metadata});
              shapeV3("durable-frame",await live.next(),"DurableFrame");
            }
          }
          const listed=await conversationRequest(setup,"conversations","GET",undefined,{after:"0"});
          const list=await listed.json() as {conversations:Record<string,any>[]};
          shapeV3(job === null ? "descriptor-agent-thread" : "descriptor-cron",list.conversations.find(c=>c.conversationId === created.thread_id),"ConversationDescriptor");
        }
        const identitiesBeforeFlat=await setup.gateway.stub.listChannels(setup.gateway.access);
        await emit({op:"send",chat_id:setup.root.channelId,content:"Synthetic flat cron delivery",metadata:{job_id:"flat-job"}});
        const flat=shapeV3("durable-frame",await live.next(),"DurableFrame");
        expect(flat.event.conversationId).toBe(setup.root.channelId);
        shapeV3("descriptor-legacy-root",flat.event.conversation,"ConversationDescriptor");
        expect(await setup.gateway.stub.listChannels(setup.gateway.access)).toEqual(identitiesBeforeFlat);
        // A real legacy child remains a physical storage bucket after upgrade.
        const child=crypto.randomUUID();
        await runInDurableObject(setup.gateway.stub,(_instance,state)=>state.storage.transactionSync(()=>{
          state.storage.sql.exec(`INSERT INTO channels(channel_id,display_name,ordinal,archived,home,created_at,revision,parent_channel_id,connector_initial_name,connector_title_owned,root_routing_mode)
            VALUES(?,'Legacy child',2,0,0,1,1,?,'Legacy child',1,'dm')`,child,setup.root.channelId);
          new ConversationStore(state.storage.sql,state.storage.kv).backfillPhysical(child);
        }));
        const legacyList=await (await conversationRequest(setup,"conversations","GET",undefined,{after:"0"})).json() as {conversations:Record<string,any>[]};
        shapeV3("descriptor-child",legacyList.conversations.find(c=>c.conversationId === child),"ConversationDescriptor");
      });
    } finally {live.close();await live.closed();}
    });
  },30_000);

  it("round-trips private upload, send, status, download and both media ACK outcomes",async () => {
    const setup=await conversationFixture();await qualifyMediaGateway(setup.gateway);
    const first=textAction(setup.root.channelId);
    expect((await conversationRequest(setup,"actions","POST",first)).status).toBe(201);
    const bytes=new TextEncoder().encode("bytes");
    const digest=Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",bytes)),b=>b.toString(16).padStart(2,"0")).join("");
    let after=0;
    for(const failed of [false,true]) {
      // The ACK completes the preceding transfer. Use a currently retained
      // target for the next reply rather than a positively acknowledged echo.
      const replyTarget=textAction(setup.root.channelId,first.conversationId);
      if (failed) expect((await conversationRequest(setup,"actions","POST",replyTarget)).status).toBe(201);
      const mediaActionId=crypto.randomUUID(),clientMessageId=crypto.randomUUID();
      const headers=shapeV3("upload-headers",{"content-type":"application/octet-stream","content-length":String(bytes.length),
        "x-media-filename-utf8":btoa("contract.bin").replace(/=+$/,""),"x-media-action-id":mediaActionId,
        "x-hermes-channel-id":setup.root.channelId,"x-hermes-conversation-id":first.conversationId,"x-client-message-id":clientMessageId,
        "x-media-kind":"document","x-media-sha256":digest},"UploadHeaders");
      const uploadedResponse=await fixtureAppFetch(setup.gateway,`media?${conversationQuery(setup.profile)}`,{method:"POST",body:bytes,headers});
      expect(uploadedResponse.status).toBe(201);
      const uploaded=shapeV3("media-status",await uploadedResponse.json(),"MediaActionStatus");
      shapeV3("media-upload-intent",uploaded.uploadIntent,"MediaUploadIntent");
      const action=shapeV3(failed ? "send-media-reply" : "send-media",{type:"send_media",channelId:setup.root.channelId,conversationId:first.conversationId,
        clientMessageId,mediaActionId,mediaId:uploaded.mediaId,mediaKind:"document",caption:"Synthetic file",...(failed ? {replyToMessageId:replyTarget.clientMessageId} : {})},"SendMediaAction");
      expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(201);
      const committed=await conversationRequest(setup,`media-actions/${mediaActionId}`);
      expect(committed.status).toBe(200);shapeV3("media-status",await committed.json(),"MediaActionStatus");
      const page=await (await conversationRequest(setup,"events","GET",undefined,{after:String(after)})).json() as {events:Record<string,any>[];nextCursor:number};
      const event=page.events.find(event=>event.metadata.media?.mediaId === uploaded.mediaId)!;
      shapeV3("durable-event-metadata-media",event,"DurableEvent");
      const extra={eventId:event.eventId,channelId:setup.root.channelId,conversationId:first.conversationId};
      shapeV3("media-download-query",{...Object.fromEntries(conversationQuery(setup.profile)),protocolVersion:3,capabilityRevision:setup.profile.capabilityRevision,...extra},"MediaDownloadQuery");
      const download=await conversationRequest(setup,`media/${uploaded.mediaId}`,"GET",undefined,extra);
      expect(download.status).toBe(200);expect(new Uint8Array(await download.arrayBuffer())).toEqual(bytes);
      const ack=shapeV3(failed ? "ack-media-failed-request" : "ack-media-request",{throughCursor:page.nextCursor,mediaDispositions:[{
        eventId:event.eventId,mediaId:uploaded.mediaId,disposition:failed ? "failed" : "saved",...(failed ? {reason:"user_declined"} : {size:bytes.length,sha256:digest}),
      }]},"AckRequest");
      const acked=await conversationRequest(setup,`devices/${setup.profile.deviceId}/ack`,"POST",ack);expect(acked.status).toBe(200);
      shapeV3(failed ? "ack-media-failed-result" : "ack-media-result",await acked.json(),"AckResult");
      after=page.nextCursor;
    }
    // A persisted uncertain transfer is reported honestly and is never admitted.
    const unknown=crypto.randomUUID();
    await setup.gateway.stub.cancelMediaAction({...setup.gateway.access,deviceId:setup.profile.deviceId,deviceGeneration:setup.profile.deviceGeneration,
      capabilityRevision:setup.profile.capabilityRevision,acceptedCapabilities:[...conversationCapabilities],mediaActionId:unknown});
    await runInDurableObject(setup.gateway.stub,(_instance,state)=>{state.storage.sql.exec("UPDATE media_actions SET state='outcome_unknown' WHERE media_action_id=?",unknown);});
    const uncertain=await conversationRequest(setup,`media-actions/${unknown}`);
    expect(uncertain.status).toBe(202);expect(uncertain.headers.get("retry-after")).toBe("1");
    shapeV3("media-status-unknown",await uncertain.json(),"MediaActionStatus");
  },30_000);

  it("round-trips both quota errors and an incomplete history gap",async () => {
    for(const [count,deleted,name] of [[255,false,"error-conversation-quota-exceeded"],[4095,true,"error-conversation-identity-quota-exceeded"]] as const) {
      const setup=await conversationFixture();
      const ids=Array.from({length:count},()=>crypto.randomUUID());
      await runInDurableObject(setup.gateway.stub,(_instance,state)=>state.storage.transactionSync(()=>{
        state.storage.sql.exec(`INSERT INTO relay_conversations SELECT value,?,value,NULL,NULL,NULL,'user',NULL,NULL,0,1,1,1,? FROM json_each(?)`,setup.root.channelId,deleted ? 1 : null,JSON.stringify(ids));
      }));
      const response=await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId));expect(response.status).toBe(429);
      shapeV3(name,await response.json(),"ConversationError");
    }
    const setup=await conversationFixture();const action=textAction(setup.root.channelId);
    const sent=await (await conversationRequest(setup,"actions","POST",action)).json() as {sequence:number;eventId:string;messageId:string};
    await runInDurableObject(setup.gateway.stub,(_instance,state)=>state.storage.transactionSync(()=>{
      const sql=state.storage.sql;
      for(let n=0;n<3200;n++) sql.exec(`INSERT INTO history_gap_counts(device_id,channel_id,device_generation,from_cursor,through_cursor,message_count) VALUES(?,?,?,0,1,1)`,crypto.randomUUID(),crypto.randomUUID(),crypto.randomUUID());
      const cleanup=new RetentionCleanup(sql,()=>{throw new Error("unexpected_event_remove");},()=>{throw new Error("unexpected_queue_remove");},"{}",state.storage.kv);
      withCleanupBudget(()=>cleanup.recordMissed({sequence:sent.sequence,event_id:sent.eventId,channel_id:action.conversationId,message_id:sent.messageId,snapshot_count:1},[{device_id:setup.profile.deviceId,device_generation:setup.profile.deviceGeneration}]));
      sql.exec("DELETE FROM event_recipients WHERE event_sequence=?",sent.sequence);
      sql.exec("DELETE FROM active_event_refs WHERE sequence=?",sent.sequence);
      sql.exec("DELETE FROM app_events WHERE sequence=?",sent.sequence);
    }));
    const page=await (await conversationRequest(setup,"events","GET",undefined,{after:"0"})).json() as {gap:unknown};
    shapeV3("events-gap",page,"EventPage");shapeV3("gap-incomplete",page.gap,"HistoryGap");
  },30_000);
});
