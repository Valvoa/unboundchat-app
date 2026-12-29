// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { DeliveryStore } from "../../src/core/store";
import { harness } from "./helpers";
test("a migrated legacy child keeps its old thread id", async () => {
  const h = await harness("legacy-child");
  try {
    await h.register();
    const root = await h.root(), childId = crypto.randomUUID();
    const fixture = new DeliveryStore(h.dir);
    try {
      fixture.transaction(() => fixture.putConversation({
        ...root, conversationId: childId, threadId: childId, legacyChannelId: childId, parentConversationId: root.conversationId, origin: "legacy"
      }));
    }
    finally {
      fixture.close();
    }
    const hermes = await h.connect();
    const response = await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId: childId, clientMessageId: crypto.randomUUID(), text: "legacy route"
    });
    expect(response.status).toBe(201);
    const frame = await hermes.next();
    expect(frame.event.source).toMatchObject({ chat_id: root.channelId, chat_type: "thread", thread_id: childId });
    hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
    expect(await hermes.action({
      op: "send", chat_id: root.channelId, content: "legacy answer", metadata: { thread_id: childId }
    })).toMatchObject({ success: true });
    const page = await (await h.request("/events?after=0")).json() as any;
    expect(page.events.at(-1)).toMatchObject({ conversationId: childId, conversation: { legacyChannelId: childId } });
  }
  finally {
    await h.cleanup();
  }
});
test("a migrated DM root stays a DM and cannot silently become a group", async () => {
  const h = await harness("dm-root");
  try {
    await h.register();
    const root = await h.root();
    const fixture = new DeliveryStore(h.dir);
    try {
      fixture.db.query("UPDATE conversations SET root_mode='dm' WHERE binding_id=? AND id=?").run(root.gatewayId, root.conversationId);
    }
    finally {
      fixture.close();
    }
    const hermes = await h.connect();
    await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "dm"
    });
    const frame = await hermes.next();
    expect(frame.event.source).toMatchObject({ chat_id: root.channelId, chat_type: "dm", thread_id: null });
    hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
    expect(await (await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: "thread"
    })).json()).toEqual({ error: "threads_require_group_root" });
  }
  finally {
    await h.cleanup();
  }
});
test("stock guarded thread rename cannot overwrite an app title", async () => {
  const h = await harness("title-guard");
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect();
    const made = await hermes.action({
      op: "thread_create", chat_id: root.channelId, thread_name: "seed", metadata: {}
    });
    expect(await hermes.action({
      op: "thread_rename", chat_id: root.channelId, message_id: made.thread_id, thread_name: "auto title", only_if_connector_created: true, metadata: {}
    })).toMatchObject({ success: true });
    const list = await (await h.request("/conversations?after=0")).json() as any, thread = list.conversations.find((c: any) => c.conversationId === made.thread_id);
    expect((await h.request(`/conversations/${thread.conversationId}`, "PATCH", {
      channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: thread.revision, title: "owner title"
    })).status).toBe(200);
    expect(await hermes.action({
      op: "thread_rename", chat_id: root.channelId, message_id: made.thread_id, thread_name: "clobber", only_if_connector_created: true, metadata: {}
    })).toMatchObject({ success: false });
  }
  finally {
    await h.cleanup();
  }
});
