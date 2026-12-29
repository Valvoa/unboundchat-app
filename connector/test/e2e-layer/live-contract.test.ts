// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { isV3Contract, type DurableEvent } from "../../../relay/src/conversation-protocol";
import { openEnvelope } from "../../src/e2e/wire";
import { fixture } from "../hardening/fixtures";

test("stock typing is encrypted as the frozen LiveFrame, not a bare event", async () => {
  const f = await fixture();
  try {
    const event = { version: 2, type: "transient_status", channelId: f.channel, conversationId: f.channel, status: "working", expiresAt: Date.now() + 6000 };
    f.transport.transient(f.binding, event);
    const payload = f.store.outgoing(f.binding, f.self.device.id)
      .map(envelope => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.list))
      .find(payload => payload.operation === "live");
    expect(payload.body).toEqual({ type: "live", event });
    expect(isV3Contract("LiveFrame", payload.body)).toBe(true);
  } finally { await f.close(); }
});

const stockTypingCases = [
  { title: "without metadata", metadata: {}, turnId: undefined },
  { title: "with an opaque ID", metadata: { message_id: "stock:turn/fixture" }, turnId: "stock:turn/fixture" },
  { title: "at the UTF-16 limit", metadata: { message_id: "🧵".repeat(100) }, turnId: "🧵".repeat(100) },
  { title: "with an empty ID", metadata: { message_id: "" }, turnId: undefined },
  { title: "with a null ID", metadata: { message_id: null }, turnId: undefined },
  { title: "with a non-string ID", metadata: { message_id: 7 }, turnId: undefined },
  { title: "with an unpaired surrogate", metadata: { message_id: "\ud800" }, turnId: undefined },
  { title: "over the UTF-16 limit", metadata: { message_id: "🧵".repeat(100) + "a" }, turnId: undefined },
];
for (const { title, metadata, turnId } of stockTypingCases) {
  test(`stock typing ${title} reaches the app as a valid LiveFrame`, async () => {
    const f = await fixture();
    try {
      const handled = f.hermes().handle(f.binding, crypto.randomUUID(), {
        op: "typing", chat_id: f.channel, metadata,
      });
      expect(handled.result).toEqual({ success: true });
      const payload = f.store.outgoing(f.binding, f.self.device.id)
        .map(envelope => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.list))
        .find(payload => payload.operation === "live");
      expect(payload?.body).toEqual({
        type: "live",
        event: {
          version: 2, type: "transient_status", channelId: f.channel, conversationId: f.channel,
          status: "typing", expiresAt: expect.any(Number),
          ...(turnId === undefined ? {} : { turnId }),
        },
      });
      expect(isV3Contract("LiveFrame", payload?.body)).toBe(true);
    } finally { await f.close(); }
  });
}

test("stock typing with empty content clears the status instead of showing typing", async () => {
  const f = await fixture();
  try {
    const handled = f.hermes().handle(f.binding, crypto.randomUUID(), {
      op: "typing", chat_id: f.channel, content: "", metadata: {},
    });
    expect(handled.result).toEqual({ success: true });
    const payload = f.store.outgoing(f.binding, f.self.device.id)
      .map(envelope => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.list))
      .find(payload => payload.operation === "live");
    expect(payload?.body).toEqual({
      type: "live",
      event: { version: 2, type: "transient_status_clear", channelId: f.channel, conversationId: f.channel },
    });
    expect(isV3Contract("LiveFrame", payload?.body)).toBe(true);
  } finally { await f.close(); }
});

test("stock typing with text content still reaches the app as working", async () => {
  const f = await fixture();
  try {
    const handled = f.hermes().handle(f.binding, crypto.randomUUID(), {
      op: "typing", chat_id: f.channel, content: "Searching", metadata: {},
    });
    expect(handled.result).toEqual({ success: true });
    const payload = f.store.outgoing(f.binding, f.self.device.id)
      .map(envelope => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.list))
      .find(payload => payload.operation === "live");
    expect(payload?.body).toEqual({
      type: "live",
      event: {
        version: 2, type: "transient_status", channelId: f.channel, conversationId: f.channel,
        status: "working", expiresAt: expect.any(Number),
      },
    });
    expect(isV3Contract("LiveFrame", payload?.body)).toBe(true);
  } finally { await f.close(); }
});

test("encrypted event paging uses the frozen after cursor", async () => {
  const f = await fixture();
  try {
    const accepted = await f.send("actions", { type: "send_text", channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: "local cursor test" });
    expect(accepted.operation).toBe("actions_result");
    const page = await f.send("events", { query: { ...f.queryScope, after: accepted.body.sequence, limit: 50 } });
    expect(page.operation).toBe("events_result");
    expect(page.body.events).toEqual([]);
    expect(page.body.nextCursor).toBe(accepted.body.sequence);
  } finally { await f.close(); }
});

test("Stop retains its dispatch identity even though its wire result has no buffer ID", async () => {
  const f = await fixture();
  try {
    const clientActionId = crypto.randomUUID();
    const action = { type: "stop_run", channelId: f.channel, conversationId: f.channel, clientActionId };
    const accepted = await f.send("actions", action);
    expect(accepted.operation).toBe("actions_result");
    expect(accepted.body.type).toBe("stop_requested");
    expect(accepted.body.bufferId).toBeUndefined();
    const queued = f.core.firstQueued(f.binding)!;
    const identity = { binding: f.binding, root: f.channel, namespace: "clientActionId" as const, id: clientActionId };
    expect(f.store.get(f.binding, "dispatch", queued.buffer_id)).toEqual(identity);
    expect(f.ledger.state(identity)).toBe("accepted");
    await f.send("actions", action);
    expect(f.core.count("queue", f.binding)).toBe(1);
    expect(f.core.firstQueued(f.binding)!.buffer_id).toBe(queued.buffer_id);
    f.privacy();
  } finally { await f.close(); }
});

test("media ACK keeps the frozen file ID and still checks the saved digest", async () => {
  const f = await fixture();
  try {
    const mediaId = "ab".repeat(16), digest = "cd".repeat(32);
    const event: DurableEvent = {
      eventId: crypto.randomUUID(), sequence: f.core.next(f.binding, "feed"), createdAt: Date.now(), type: "message_created",
      gatewayId: f.binding, channelId: f.channel, conversationId: f.channel, messageId: crypto.randomUUID(), direction: "hermes_to_app", content: "file",
      metadata: { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId, kind: "document", mime: "text/plain", filename: "local.txt", size: 3, sha256: digest }, recipient: { deviceId: f.scope.deviceId, deviceGeneration: f.scope.deviceGeneration, capabilityRevisionAtEvent: f.scope.capabilityRevision, responsibility: "media_required" } },
      conversation: f.core.conversation(f.binding, f.channel),
    };
    f.core.addEvent(event);
    const page = await f.send("events", { query: { ...f.queryScope, after: 0, limit: 50 } });
    expect(page.operation).toBe("events_result");
    expect(page.body.events[0].metadata.media.mediaId).toBe(mediaId);
    const disposition = { eventId: event.eventId, mediaId, disposition: "saved", size: 3, sha256: digest };
    const bad = await f.send("app_ack", { throughCursor: event.sequence, mediaDispositions: [{ ...disposition, sha256: "ef".repeat(32) }] });
    expect(bad.operation).toBe("error");
    const request = { throughCursor: event.sequence, mediaDispositions: [disposition] };
    const accepted = await f.send("app_ack", request);
    expect(accepted.operation).toBe("app_ack_result");
    expect(accepted.body.mediaDispositions).toEqual([{ eventId: event.eventId, mediaId, disposition: "saved" }]);
    expect((await f.send("app_ack", request)).body).toEqual(accepted.body);
    f.privacy();
  } finally { await f.close(); }
});
