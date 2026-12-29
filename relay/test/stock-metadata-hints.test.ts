// SPDX-License-Identifier: MIT
import { SELF } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import { enrollGateway, hermesAuthToken, qualifyMediaGateway } from "./helpers";
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
import stock from "./stock-media-v2026.9.24.json";

afterEach(() => vi.restoreAllMocks());
const rejected = { success: false, error: "Action rejected" };

async function setup(rootType: "dm" | "group" = "group") {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  if (rootType === "dm") await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Stock hints" });
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("linked");
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({
    ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    expectedRevision: 0, capabilities: ["conversation_threads", "linked_threads", "private_media", "rich_text_events"],
  });
  const hermes = await connectStockFixtureHermes(gateway);
  hermes.send({ type: "hello", platform: "relay", botId: "" });
  expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
  const warm = await gateway.stub.submitUserMessage({
    ...gateway.access, channelId: channel.channelId,
    clientMessageId: crypto.randomUUID(), text: "stock hint boundary",
  });
  const inbound = await hermes.next() as { event: { source: { user_id: string } }; bufferId: string };
  hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
  const metadata = { user_id: inbound.event.source.user_id };
  const send = async (action: Record<string, unknown>) => {
    hermes.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action });
    return (await hermes.next() as { result: { success: boolean; message_id?: string } }).result;
  };
  const text = (hints: Record<string, unknown>) => ({
    op: "send", chat_id: channel.channelId, content: "Stock notification", reply_to: null,
    metadata: { ...metadata, ...hints },
  });
  const page = () => gateway.stub.readEventsV3({
    ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...fixedBaseV2Capabilities, "conversation_threads", "private_media", "rich_text_events", "linked_threads"],
    afterCursor: warm.sequence, limit: 100,
  });
  const media = async (hints: Record<string, unknown>) => {
    const capture = stock.captures[0]!;
    const bytes = new Uint8Array(capture.bytes);
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const upload = await SELF.fetch("https://relay.test/relay/media", {
      method: "POST", headers: {
        ...capture.uploadHeaders, authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-length": String(bytes.byteLength),
      }, body: bytes,
    });
    expect(upload.status).toBe(201);
    const stored = await upload.json() as { id: string };
    return { ...capture.action, chat_id: channel.channelId,
      source_url: `https://relay.test/relay/media/${stored.id}`,
      metadata: { ...metadata, ...hints, notify: true } };
  };
  return { gateway, channel, hermes, metadata, send, text, page, media };
}

describe("stock inert outbound metadata hints", () => {
  for (const chatType of ["dm", "group", "thread"] as const) {
    it(`delivers the kanban text ping followed by its artifact with chat_type=${chatType}`, async () => {
      const f = await setup(chatType === "dm" ? "dm" : "group");
      try {
        // kanban_watchers_notifier._send_event copies subscription delivery_metadata
        // into send(), then passes the same metadata to artifact delivery.
        const thread = chatType === "thread" ? await f.send({ op: "thread_create",
          chat_id: f.channel.channelId, thread_name: "Kanban thread", metadata: f.metadata }) : null;
        if (thread !== null) expect(thread).toMatchObject({ success: true });
        const threadId = thread === null ? null : Reflect.get(thread, "thread_id") as string;
        const hints = { chat_type: chatType, ...(threadId === null ? {} : { thread_id: threadId }) };
        expect(await f.send(f.text(hints))).toMatchObject({ success: true });
        const artifact = await f.media(hints);
        const log = vi.spyOn(console, "log").mockImplementation(() => {});
        for (const chat_type of ["unknown", ...["dm", "group", "thread"].filter(value => value !== chatType), true, null, 1]) {
          log.mockClear();
          expect(await f.send({ ...artifact, metadata: { ...artifact.metadata, chat_type } })).toEqual(rejected);
          const records = log.mock.calls.map(([line]) => JSON.parse(String(line)))
            .filter(record => record.code === "cloud.mediaAdmission.blocked" && record.phase === "preparation");
          expect(records).toHaveLength(1);
          expect(records[0]).toMatchObject({ reason: "metadata", errorCode: "invalid_action", metadataKey: "chat_type" });
          expect(await f.send(f.text({ ...hints, chat_type }))).toEqual(rejected);
        }
        expect(await f.send(artifact)).toMatchObject({ success: true });
        const page = await f.page();
        expect(page.events).toHaveLength(2);
        expect(page.events[0]).toMatchObject({ content: "Stock notification", metadata: { textFormat: "markdown" } });
        expect(page.events[1]).toMatchObject({ metadata: { contentKind: "media", media: { kind: "document", filename: "review.pdf" } } });
        for (const event of page.events) expect(event.metadata).not.toHaveProperty("chat_type");
        expect(await f.send({ ...f.text(hints), op: "edit", message_id: page.events[0]!.messageId })).toEqual(rejected);
      } finally { f.hermes.close(); }
    });
  }

  it("delivers stock rich/markdown block send and edit frames without changing rendering", async () => {
    const f = await setup();
    try {
      // RelayAdapter._text_metadata stamps these exact combinations.
      for (const format_hints of [{ rich_blocks: true }, { markdown_blocks: true }, { rich_blocks: true, markdown_blocks: true }]) {
        const sent = await f.send(f.text({ format_hints }));
        expect(sent).toMatchObject({ success: true });
        expect(await f.send({ op: "edit", chat_id: f.channel.channelId,
          message_id: sent.message_id, content: "Stock edited blocks",
          metadata: { ...f.metadata, format_hints } })).toMatchObject({ success: true });
      }
      const validMessage = await f.send(f.text({}));
      for (const format_hints of [{}, null, [], true, "rich_blocks", { rich_blocks: false },
        { markdown_blocks: "true" }, { rich_blocks: 1 }, { rich_blocks: true, scope_id: "scope" }, { rich_blocks: true, extra: true }]) {
        expect(await f.send(f.text({ format_hints }))).toEqual(rejected);
        expect(await f.send({ op: "edit", chat_id: f.channel.channelId,
          message_id: validMessage.message_id, content: "Invalid hint edit",
          metadata: { ...f.metadata, format_hints } })).toEqual(rejected);
      }
      const artifact = await f.media({ format_hints: { rich_blocks: true } });
      expect(await f.send(artifact)).toEqual(rejected);
      // Draft streaming is not advertised or implemented by this relay.
      expect(createDescriptorFrame("linked").descriptor.supported_ops).not.toContain("draft");
      expect(await f.send({ op: "draft", chat_id: f.channel.channelId, draft_id: 1,
        content: "Stock draft", final: true, metadata: { ...f.metadata, format_hints: { rich_blocks: true } } })).toEqual(rejected);
      const page = await f.page();
      expect(page.events).toHaveLength(7);
      expect(page.events.map(event => event.content)).toEqual([
        "Stock notification", "Stock edited blocks", "Stock notification", "Stock edited blocks", "Stock notification", "Stock edited blocks", "Stock notification",
      ]);
      for (const event of page.events) {
        expect(event.metadata.textFormat).toBe("markdown");
        expect(event.metadata).not.toHaveProperty("format_hints");
      }
    } finally { f.hermes.close(); }
  });

  it("delivers plain-text approval/clarify fallback without creating approval controls", async () => {
    const f = await setup();
    try {
      const action = { ...f.text({ is_approval_prompt: true }), content: "May I continue?" };
      const sent = await f.send(action);
      expect(sent).toMatchObject({ success: true });
      for (const is_approval_prompt of [false, "true", 1, null, {}]) {
        expect(await f.send(f.text({ is_approval_prompt }))).toEqual(rejected);
      }
      expect(await f.send({ ...action, op: "edit", message_id: sent.message_id })).toEqual(rejected);
      expect(await f.send({ ...action, op: "typing" })).toEqual(rejected);
      expect(await f.send({ ...action, content: { text: "not text" } })).toEqual(rejected);
      expect(await f.send(await f.media({ is_approval_prompt: true }))).toEqual(rejected);
      for (const key of ["scope_id", "profile", "hermes_profile", "parent_chat_id", "slack_team_id",
        "unfurl_links", "telegram_dm_topic_reply_fallback", "direct_messages_topic_id", "unknown"]) {
        expect(await f.send(f.text({ is_approval_prompt: true, [key]: "untrusted" }))).toEqual(rejected);
      }
      expect(await f.send({ ...action, metadata: { is_approval_prompt: true, user_id: "another-owner" } })).toEqual(rejected);
      expect(await f.send({ ...action, chat_id: crypto.randomUUID() })).toEqual(rejected);
      const page = await f.page();
      expect(page.events).toHaveLength(1);
      expect(page.events[0]).toMatchObject({ content: "May I continue?" });
      expect(page.events[0]!.metadata).not.toHaveProperty("is_approval_prompt");
      expect(page.events[0]!.metadata).not.toHaveProperty("prompt");
    } finally { f.hermes.close(); }
  });
});
