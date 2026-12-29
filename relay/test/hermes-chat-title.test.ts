// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
import { connectStockFixtureHermes } from "./stock-fixture";

interface Inbound {
  bufferId: string;
  event: { text: string; source: { chat_id: string; thread_id: string | null; chat_topic: string | null } };
}

it("uses the current app title, including a rename while the next message is queued", async () => {
  const setup = await conversationFixture();
  const action = textAction(setup.root.channelId);
  expect((await conversationRequest(setup, "actions", "POST", action)).status).toBe(201);
  const rename = (title: string, expectedRevision: number) => conversationRequest(setup,
    `conversations/${action.conversationId}`, "PATCH", {
      channelId: setup.root.channelId, clientActionId: crypto.randomUUID(), expectedRevision, title,
    });
  expect((await rename("First app title", 1)).status).toBe(200);
  const hermes = await connectStockFixtureHermes(setup.gateway);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const first = await hermes.next() as Inbound;
    expect(first.event.source).toMatchObject({ chat_id: setup.root.channelId,
      thread_id: action.conversationId, chat_topic: "First app title" });
    expect((await conversationRequest(setup, "actions", "POST",
      textAction(setup.root.channelId, action.conversationId))).status).toBe(201);
    expect((await rename("Newer app title", 2)).status).toBe(200);
    hermes.send({ type: "inbound_ack", bufferId: first.bufferId });
    const second = await hermes.next() as Inbound;
    expect(second.event.source).toMatchObject({ chat_id: first.event.source.chat_id,
      thread_id: first.event.source.thread_id, chat_topic: "Newer app title" });
    expect((await conversationRequest(setup, "actions", "POST", {
      type: "stop_run", channelId: setup.root.channelId, conversationId: action.conversationId,
      clientActionId: crypto.randomUUID(),
    })).status).toBe(202);
    const stop = await hermes.next() as Inbound;
    expect(stop.event.text).toBe("/stop");
    expect(stop.event.source).toMatchObject({ thread_id: action.conversationId, chat_topic: "Newer app title" });
  } finally {
    hermes.close();
  }
});

it.each([null, ""])("sends a null topic for a thread with title %s", async (title) => {
  const setup = await conversationFixture(), action = textAction(setup.root.channelId);
  expect((await conversationRequest(setup, "actions", "POST", action)).status).toBe(201);
  // The API rejects empty renames; tolerate an empty title already in storage.
  if (title === "") await runInDurableObject(setup.gateway.stub, (_instance, state) => {
    state.storage.sql.exec("UPDATE relay_conversations SET title=? WHERE conversation_id=?", title, action.conversationId);
  });
  const hermes = await connectStockFixtureHermes(setup.gateway);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    expect((await hermes.next() as Inbound).event.source).toMatchObject({
      thread_id: action.conversationId, chat_topic: null,
    });
  } finally {
    hermes.close();
  }
});

it("keeps the legacy root topic null and its channel name intact", async () => {
  const setup = await conversationFixture();
  expect((await conversationRequest(setup, "actions", "POST",
    textAction(setup.root.channelId, setup.root.channelId))).status).toBe(201);
  const hermes = await connectStockFixtureHermes(setup.gateway);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    expect((await hermes.next() as Inbound).event.source).toMatchObject({
      chat_name: "Conversation root", thread_id: null, chat_topic: null,
    });
  } finally {
    hermes.close();
  }
});
