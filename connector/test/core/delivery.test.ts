// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { harness } from "./helpers";
const cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0))
    await cleanup();
});
test("app sends commit before Hermes receives exact root and conversation routes", async () => {
  const h = await harness("routes");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root(), hermes = await h.connect();
  const rootSend = await h.request("/actions", "POST", {
    type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "root text"
  });
  expect(rootSend.status).toBe(201);
  const rootFrame = await hermes.next();
  expect(rootFrame.event.source).toMatchObject({ chat_id: root.channelId, chat_type: "group", thread_id: null });
  hermes.send({ type: "inbound_ack", bufferId: rootFrame.bufferId });
  const conversationId = crypto.randomUUID();
  const send = await h.request("/actions", "POST", {
    type: "send_text", channelId: root.channelId, conversationId, clientMessageId: crypto.randomUUID(), text: "new thread"
  });
  expect(send.status).toBe(201);
  const frame = await hermes.next();
  expect(frame.event.source).toMatchObject({ chat_id: root.channelId, chat_type: "thread", thread_id: conversationId });
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  const reply = await hermes.action({
    op: "send", chat_id: root.channelId, content: "reply", metadata: { thread_id: conversationId }
  });
  expect(reply.success).toBe(true);
  const events = await (await h.request("/events?after=0")).json() as any;
  expect(events.events.at(-1)).toMatchObject({ conversationId, content: "reply", direction: "hermes_to_app" });
});
test("saved receipts reject changed bodies and root-wide cross-conversation replay", async () => {
  const h = await harness("identity");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root();
  const action = {
    type: "send_text", channelId: root.channelId, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: "identity canary"
  };
  const accepted = await (await h.request("/actions", "POST", action)).json();
  expect(await (await h.request("/actions", "POST", action)).json()).toEqual(accepted);
  expect(await (await h.request("/actions", "POST", { ...action, text: "changed" })).json()).toEqual({ error: "idempotency_conflict" });
  expect(await (await h.request("/actions", "POST", { ...action, conversationId: crypto.randomUUID() })).json()).toEqual({ error: "idempotency_conflict" });
  await h.restart();
  expect(await (await h.request("/actions", "POST", action)).json()).toEqual(accepted);
  const hermes = await h.connect(), frame = await hermes.next();
  expect(frame.event.message_id).toBe(action.clientMessageId);
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  expect((await (await h.request("/events?after=0")).json() as any).events).toHaveLength(1);
});
test("thread_create adds only a conversation and unknown thread output is refused", async () => {
  const h = await harness("thread-create");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root(), hermes = await h.connect();
  const result = await hermes.action({
    op: "thread_create", chat_id: root.channelId, thread_name: "Job title", metadata: { job_id: "job-42" }
  });
  expect(result.success).toBe(true);
  const rows = await (await h.request("/conversations?after=0")).json() as any;
  expect(rows.conversations.find((c: any) => c.threadId === result.thread_id)).toMatchObject({ origin: "cron", jobId: "job-42", legacyChannelId: null });
  expect((await (await h.request("/events?after=0")).json() as any).events).toHaveLength(0);
  expect(await hermes.action({
    op: "send", chat_id: root.channelId, content: "not admitted", metadata: { thread_id: crypto.randomUUID() }
  })).toEqual({ success: false, error: "unknown_thread" });
  expect(await hermes.action({
    op: "send", chat_id: root.channelId, content: "job reply", metadata: { thread_id: result.thread_id }
  })).toMatchObject({ success: true });
});
test("300 conversations share one profile with no channel-count cap", async () => {
  const h = await harness("scale");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root();
  for (let i = 0; i < 300; i++) {
    const response = await h.request("/actions", "POST", {
      type: "send_text", channelId: root.channelId, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: `message ${i}`
    });
    expect(response.status).toBe(201);
  }
  expect(h.running.status().bindings[0]!.conversations).toBe(301);
  let after = 0, count = 0, topology: number | undefined;
  do {
    const page = await (await h.request(`/conversations?after=${after}&limit=100${topology === undefined ? "" : `&topologyRevision=${topology}`}`)).json() as any;
    count += page.conversations.length;
    topology = page.topologyRevision;
    after = page.nextAfter;
  } while (after !== null);
  expect(count).toBe(301);
}, 20000);
test("reply, prompt answer, Stop, edit, reactions, info and idle use stock frames", async () => {
  const h = await harness("controls");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root(), hermes = await h.connect();
  expect(await hermes.action({ op: "get_chat_info", chat_id: root.channelId })).toEqual({ success: true, chat_info: { name: "UnboundChat", type: "group" } });
  const sent = await hermes.action({
    op: "send", chat_id: root.channelId, content: "original", metadata: {}
  });
  expect((await h.request("/actions", "POST", {
    type: "send_reply", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "my reply", replyToMessageId: sent.message_id
  })).status).toBe(201);
  let frame = await hermes.next();
  expect(frame.event.reply_to).toEqual({ text: "original", author: "Hermes", is_own: false });
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  expect(await hermes.action({
    op: "edit", chat_id: root.channelId, message_id: sent.message_id, content: "edited", metadata: {}
  })).toMatchObject({ success: true });
  expect(await hermes.action({
    op: "react", chat_id: root.channelId, message_id: sent.message_id, emoji: "👍", metadata: {}
  })).toMatchObject({ success: true });
  const prompt = await hermes.action({
    op: "prompt", chat_id: root.channelId, prompt_id: "abcdef.12345678", prompt_kind: "clarify", content: "Approve?", options: [{ id: "c0", label: "Yes" }, { id: "other", label: "✏️ Other (type your answer)" }], reply_to: null, metadata: {}
  });
  expect(prompt.success).toBe(true);
  const answer = {
    type: "answer_prompt", channelId: root.channelId, conversationId: root.conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.message_id, promptId: "abcdef.12345678", optionId: "c0"
  };
  expect((await h.request("/actions", "POST", answer)).status).toBe(202);
  frame = await hermes.next();
  expect(frame.event.prompt_response).toEqual({ prompt_id: "abcdef.12345678", option_id: "c0", prompt_message_id: prompt.message_id });
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  expect((await h.request("/actions", "POST", { ...answer, answerId: crypto.randomUUID() })).status).toBe(409);
  expect((await h.request("/actions", "POST", {
    type: "stop_run", channelId: root.channelId, conversationId: root.conversationId, clientActionId: crypto.randomUUID()
  })).status).toBe(202);
  frame = await hermes.next();
  expect(frame.event).toMatchObject({ text: "/stop", message_type: "command" });
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  hermes.send({ type: "interrupt", session_key: `agent:main:relay:group:${root.channelId}` });
  expect((await hermes.next()).type).toBe("interrupt_inbound");
  hermes.send({ type: "going_idle" });
  expect((await hermes.next()).type).toBe("going_idle_ack");
  const idle = await h.request("/actions", "POST", {
    type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "queued while idle"
  });
  expect(idle.status).toBe(201);
  await h.restart();
  const reconnected = await h.connect();
  expect((await reconnected.next()).event.text).toBe("queued while idle");
});
test("prompt answers edit the prompt snapshot and Stop adds no chat bubble", async () => {
  const h = await harness("control-events");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root(), hermes = await h.connect();
  const prompt = await hermes.action({
    op: "prompt", chat_id: root.channelId, prompt_id: "abcdef.12345678", prompt_kind: "clarify", content: "Approve?", options: [{ id: "c0", label: "Yes" }, { id: "other", label: "✏️ Other (type your answer)" }], reply_to: null, metadata: {}
  });
  const result = await (await h.request("/actions", "POST", {
    type: "answer_prompt", channelId: root.channelId, conversationId: root.conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.message_id, promptId: "abcdef.12345678", optionId: "c0"
  })).json() as any;
  const frame = await hermes.next();
  hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
  let page = await (await h.request("/events?after=0")).json() as any;
  expect(page.events.at(-1)).toMatchObject({
    eventId: result.eventId, type: "message_edited", messageId: prompt.message_id, content: "Approve?", metadata: { contentKind: "prompt", prompt: { state: "submitted", selectedOptionId: "c0" } }
  });
  const count = page.events.length;
  await h.request("/actions", "POST", {
    type: "stop_run", channelId: root.channelId, conversationId: root.conversationId, clientActionId: crypto.randomUUID()
  });
  page = await (await h.request("/events?after=0")).json() as any;
  expect(page.events).toHaveLength(count);
});
