// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { harness } from "./helpers";
test("ACK requires all prior pages; a high cursor alone is not evidence", async () => {
  const h = await harness("ack-prefix");
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect();
    for (let i = 0; i < 3; i++)
      expect((await hermes.action({ op: "send", chat_id: root.channelId, content: `reply ${i}` })).success).toBe(true);
    const tail = await (await h.request("/events?after=2")).json() as any;
    expect(tail.nextCursor).toBe(3);
    const skipped = await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: 3 });
    expect(skipped.status).toBe(409);
    const first = await (await h.request("/events?after=0&limit=2")).json() as any;
    expect(isV3Contract("EventPage", first)).toBe(true);
    const ack = await (await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: 3 })).json();
    expect(isV3Contract("AckResult", ack)).toBe(true);
    expect(await (await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: 3 })).json()).toEqual(ack);
  }
  finally {
    await h.cleanup();
  }
});
test("delete keeps a tombstone and exact gaps; a gap itself cannot be ACKed", async () => {
  const h = await harness("gap");
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect(), conversationId = crypto.randomUUID();
    const accepted = await (await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId, clientMessageId: crypto.randomUUID(), text: "delete me"
    })).json() as any;
    const inbound = await hermes.next();
    hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
    await hermes.action({ op: "send", chat_id: root.channelId, content: "keep me" });
    const input = { channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: 1 };
    const deleted = await (await h.request(`/conversations/${conversationId}`, "DELETE", input)).json();
    expect(isV3Contract("ConversationDescriptor", deleted)).toBe(true);
    expect(await (await h.request(`/conversations/${conversationId}`, "DELETE", input)).json()).toEqual(deleted);
    const gap = await (await h.request("/events?after=0")).json() as any;
    expect(gap).toMatchObject({
      kind: "gap", events: [], gap: { fromExclusive: 0, throughCursor: accepted.sequence, countsComplete: false }, nextCursor: accepted.sequence
    });
    expect(isV3Contract("EventPage", gap)).toBe(true);
    expect((await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: gap.nextCursor })).status).toBe(409);
    const page = await (await h.request(`/events?after=${gap.nextCursor}`)).json() as any;
    expect(page.events[0].content).toBe("keep me");
    expect((await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: page.nextCursor })).status).toBe(200);
    expect(await hermes.action({
      op: "send", chat_id: root.channelId, content: "late", metadata: { thread_id: conversationId }
    })).toEqual({ success: false, error: "conversation_deleted" });
    expect(await (await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId, clientMessageId: crypto.randomUUID(), text: "resurrect"
    })).json()).toEqual({ error: "conversation_deleted" });
  }
  finally {
    await h.cleanup();
  }
});
test("mutations check revisions, snapshot races, scope and bearer", async () => {
  const h = await harness("mutation");
  try {
    await h.register();
    const root = await h.root();
    const before = await (await h.request("/conversations?after=0")).json() as any;
    const request = {
      channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: 1, title: "new title"
    };
    const renamed = await (await h.request(`/conversations/${root.conversationId}`, "PATCH", request)).json() as any;
    expect(renamed.revision).toBe(2);
    expect(await (await h.request(`/conversations/${root.conversationId}`, "PATCH", request)).json()).toEqual(renamed);
    expect((await h.request(`/conversations/${root.conversationId}`, "PATCH", { ...request, clientActionId: crypto.randomUUID() })).status).toBe(409);
    expect((await h.request(`/conversations?after=1&topologyRevision=${before.topologyRevision}`)).status).toBe(409);
    expect((await h.request(`/conversations/${crypto.randomUUID()}`, "PATCH", { ...request, clientActionId: crypto.randomUUID() })).status).toBe(404);
    expect((await h.request("/events?after=0&after=1")).status).toBe(400);
    expect((await fetch(`${h.running.listenUrl}/v1/relay/gateways/${h.credentials.gatewayId}/events?${h.query()}&after=0`)).status).toBe(401);
    expect((await h.request(`/devices/${crypto.randomUUID()}/ack`, "POST", { throughCursor: 0 })).status).toBe(403);
  }
  finally {
    await h.cleanup();
  }
});
