// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { dirname } from "node:path";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { DeliveryStore } from "../../src/core/store";
import { devToken } from "../../src/shared/security";
import { harness } from "./helpers";

test("stock sees the current app title after a rename, even for queued messages and stop", async () => {
  const h = await harness("chat-title");
  try {
    await h.register();
    const root = await h.root(), conversationId = crypto.randomUUID();
    const send = () => h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId,
      clientMessageId: crypto.randomUUID(), text: "hello",
    });
    const rename = (title: string, expectedRevision: number) => h.request(`/conversations/${conversationId}`, "PATCH", {
      channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision, title,
    });
    expect((await send()).status).toBe(201);
    expect((await rename("First app title", 1)).status).toBe(200);
    const hermes = await h.connect();
    const first = await hermes.next();
    expect(first.event.source).toMatchObject({ chat_name: "UnboundChat", chat_id: root.channelId,
      thread_id: conversationId, chat_topic: "First app title" });
    expect((await send()).status).toBe(201);
    expect((await rename("Newer app title", 2)).status).toBe(200);
    hermes.send({ type: "inbound_ack", bufferId: first.bufferId });
    const second = await hermes.next();
    expect(second.event.source).toMatchObject({ chat_name: "UnboundChat", chat_id: root.channelId,
      thread_id: conversationId, chat_topic: "Newer app title" });
    expect((await h.request("/actions", "POST", { type: "stop_run", channelId: root.channelId,
      conversationId, clientActionId: crypto.randomUUID() })).status).toBe(202);
    hermes.send({ type: "inbound_ack", bufferId: second.bufferId });
    const stop = await hermes.next();
    expect(stop.event.text).toBe("/stop");
    expect(stop.event.source.chat_topic).toBe("Newer app title");
  } finally {
    await h.cleanup();
  }
});

for (const title of [null, ""]) test(`a thread with title ${JSON.stringify(title)} has no topic`, async () => {
  const h = await harness(title === null ? "chat-title-null" : "chat-title-empty");
  try {
    await h.register();
    const root = await h.root(), conversationId = crypto.randomUUID();
    expect((await h.request("/actions", "POST", { type: "send_text", channelId: root.channelId,
      conversationId, clientMessageId: crypto.randomUUID(), text: "hello" })).status).toBe(201);
    // Empty renames are invalid, but old stored titles must still be safe.
    if (title === "") {
      const store = new DeliveryStore(h.dir);
      try {
        store.putConversation({ ...store.conversation(root.gatewayId, conversationId), title });
      } finally {
        store.close();
      }
    }
    const hermes = await h.connect();
    expect((await hermes.next()).event.source).toMatchObject({ chat_name: "UnboundChat",
      thread_id: conversationId, chat_topic: null });
  } finally {
    await h.cleanup();
  }
});

test("the legacy root keeps a null topic and its old chat name", async () => {
  const h = await harness("chat-title-root");
  try {
    await h.register();
    const root = await h.root();
    expect((await h.request("/actions", "POST", { type: "send_text", channelId: root.channelId,
      conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "hello" })).status).toBe(201);
    const hermes = await h.connect();
    expect((await hermes.next()).event.source).toMatchObject({ chat_name: "UnboundChat",
      thread_id: null, chat_topic: null });
  } finally {
    await h.cleanup();
  }
});

test("a rename during secure dispatch is read when the socket actually sends", async () => {
  let release!: () => void, reached!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const atSend = new Promise<void>(resolve => { reached = resolve; });
  const h = await harness("chat-title-secure-delay", {
    transport: store => Object.assign(new LoopbackDevTransport(devToken(dirname(store.path))), {
      async dispatchSecure(_id: string, _bufferId: string, send: () => void) {
        reached();
        await gate;
        send();
        return true;
      },
    }),
  });
  try {
    await h.register();
    const root = await h.root(), conversationId = crypto.randomUUID(), hermes = await h.connect();
    expect((await h.request("/actions", "POST", { type: "send_text", channelId: root.channelId,
      conversationId, clientMessageId: crypto.randomUUID(), text: "hello" })).status).toBe(201);
    await atSend;
    expect((await h.request(`/conversations/${conversationId}`, "PATCH", {
      channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: 1,
      title: "Renamed during secure dispatch",
    })).status).toBe(200);
    release();
    expect((await hermes.next()).event.source).toMatchObject({ chat_name: "UnboundChat",
      thread_id: conversationId, chat_topic: "Renamed during secure dispatch" });
  } finally {
    release();
    await h.cleanup();
  }
});
