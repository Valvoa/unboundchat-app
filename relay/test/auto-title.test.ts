// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { cleanAutoTitle, TITLE_INSTRUCTION, type TitleModel } from "../src/auto-title";
import { ConversationStore } from "../src/conversation-store";
import { conversationFixture, conversationRequest, conversationQuery, textAction } from "./conversation-fixture";
import { fixtureAppFetch, connectStockFixtureHermes } from "./stock-fixture";

const user = "private-user-canary " + "u".repeat(650);
const reply = "private-reply-canary " + "r".repeat(650);
const title = "A Quiet Garden";
afterEach(() => vi.restoreAllMocks());

async function fixture(model: TitleModel, enabled = true, appNaming?: string) {
  const setup = await conversationFixture();
  await runInDurableObject(setup.gateway.stub, instance => instance.testSetTitleModel(model, enabled));
  const action = textAction(setup.root.channelId, undefined, undefined, user);
  expect((await fixtureAppFetch(setup.gateway, `actions?${conversationQuery(setup.profile)}`, {
    method:"POST", body:JSON.stringify(action),
    headers:appNaming === undefined ? {} : {"X-Unbound-Chat-Naming-Enabled":appNaming},
  })).status).toBe(201);
  const socket = await connectStockFixtureHermes(setup.gateway);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  const inbound = await socket.next() as { bufferId: string };
  socket.send({ type: "inbound_ack", bufferId: inbound.bufferId });
  const send = async (requestId = crypto.randomUUID()) => {
    socket.send({ type: "outbound", requestId, action: {
      op: "send", chat_id: setup.root.channelId, content: reply,
      metadata: { thread_id: action.conversationId },
    } });
    expect(await socket.next()).toMatchObject({ result: { success: true } });
  };
  const row = () => runInDurableObject(setup.gateway.stub, (_instance, state) =>
    new ConversationStore(state.storage.sql, state.storage.kv).get(action.conversationId));
  const receipt = () => runInDurableObject(setup.gateway.stub, (_instance, state) =>
    state.storage.kv.get<{ attempts: number; state: string }>(`conversation-auto-title:v1:${action.conversationId}`));
  const rename = async (value: string | null, revision = 1) => {
    expect((await conversationRequest(setup, `conversations/${action.conversationId}`, "PATCH", {
      channelId: setup.root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: revision, title: value,
    })).status).toBe(200);
  };
  return { ...setup, action, socket, send, row, receipt, rename };
}

function expectPrivateAutoTitleLogs(calls: unknown[][], f: Awaited<ReturnType<typeof fixture>>) {
  const serialized = JSON.stringify(calls);
  for (const id of [f.action.conversationId, f.action.clientMessageId]) expect(serialized).not.toContain(id);
  const events = calls.flatMap(([line]) => {
    if (typeof line !== "string") return [];
    try {
      const event = JSON.parse(line) as {event?: string} | null;
      return event?.event === "auto_title" ? [event] : [];
    } catch { return []; }
  });
  for (const event of events) {
    expect(event).not.toHaveProperty("conversationId");
    for (const id of [f.root.channelId, f.gateway.gatewayId]) expect(JSON.stringify(event)).not.toContain(id);
  }
  return events;
}

it("first reply names once, bumps the descriptor, and keeps private data out of logs", async () => {
  const logs = vi.spyOn(console, "log");
  const run = vi.fn<TitleModel["run"]>(async () => ({ response: `“${title}.”` }));
  const f = await fixture({ run });
  try {
    const before = await conversationRequest(f, "conversations", "GET", undefined, { after: "0" }).then(r => r.json()) as { topologyRevision: number };
    const requestId = crypto.randomUUID();
    await f.send(requestId);
    await expect.poll(async () => (await f.row())?.title).toBe(title);
    expect(await f.row()).toMatchObject({ revision: 2, connector_title_owned: 1 });
    const after = await conversationRequest(f, "conversations", "GET", undefined, { after: "0" }).then(r => r.json()) as { topologyRevision: number; conversations: unknown[] };
    expect(after.topologyRevision).toBeGreaterThan(before.topologyRevision);
    expect(after.conversations).toContainEqual(expect.objectContaining({ conversationId: f.action.conversationId, title, revision: 2 }));
    await f.send(requestId);
    await f.send();
    expect(run).toHaveBeenCalledTimes(1);
    const [model, input] = run.mock.calls[0]!;
    expect(model).toBe("@cf/meta/llama-3.3-70b-instruct-fp8-fast");
    expect(input.messages[0]!.content).toBe(TITLE_INSTRUCTION);
    expect(JSON.parse(input.messages[1]!.content)).toEqual({ user: [...user].slice(0,600).join(""), reply: [...reply].slice(0,600).join("") });
    const serialized = JSON.stringify(logs.mock.calls);
    for (const value of ["auto_title", "started", "ok"]) expect(serialized).toContain(value);
    for (const value of [title, "private-user-canary", "private-reply-canary"]) {
      expect(serialized).not.toContain(value);
      expect(JSON.stringify(await f.receipt())).not.toContain(value);
    }
    expect(expectPrivateAutoTitleLogs(logs.mock.calls, f)).toEqual(expect.arrayContaining([
      {event: "auto_title", outcome: "observed", reason: "app_preference", enabled: true},
      {event: "auto_title", outcome: "started", attempt: 1},
      {event: "auto_title", outcome: "ok", attempt: 1},
      {event: "auto_title", outcome: "skipped", reason: "ineligible"},
    ]));
    await f.rename("User takes over", 2);
    await f.send();
    expect((await f.row())?.title).toBe("User takes over");
    expect(run).toHaveBeenCalledTimes(1);
  } finally { f.socket.close(); }
});

it("reply acceptance does not wait for AI; a racing rename wins", async () => {
  let finish!: (value: unknown) => void;
  const run = vi.fn(() => new Promise<unknown>(resolve => { finish = resolve; }));
  const f = await fixture({ run });
  try {
    await f.send();
    await expect.poll(() => run.mock.calls.length).toBe(1);
    await f.rename("User wins");
    await runInDurableObject(f.gateway.stub, () => { finish({ response: title }); });
    await expect.poll(async () => (await f.receipt())?.state).toBe("skipped");
    expect(await f.row()).toMatchObject({ title: "User wins", connector_title_owned: 0, revision: 2 });
  } finally { f.socket.close(); }
});

it.each(["User wins", null])("a prior rename wins, including clearing to %s", async value => {
  const run = vi.fn(async () => ({ response: title }));
  const f = await fixture({ run });
  try { await f.rename(value); await f.send(); expect(run).not.toHaveBeenCalled(); expect((await f.row())?.title).toBe(value); }
  finally { f.socket.close(); }
});

it("the kill switch prevents calls", async () => {
  const run = vi.fn(async () => ({ response: title }));
  const f = await fixture({ run }, false);
  try { await f.send(); expect(run).not.toHaveBeenCalled(); }
  finally { f.socket.close(); }
});

it("bad output is skipped with a reason and no retry", async () => {
  const logs = vi.spyOn(console, "log");
  const run = vi.fn(async () => ({ response: "😀" }));
  const f = await fixture({ run });
  try {
    await f.send();
    await expect.poll(async () => (await f.receipt())?.state).toBe("skipped");
    expect((await f.row())?.title).toBeNull();
    expect(run).toHaveBeenCalledTimes(1);
    expect(JSON.stringify(logs.mock.calls)).toContain("invalid_output");
  } finally { f.socket.close(); }
});

it.each([false, true])("a fault gets one retry (retry succeeds: %s)", async succeeds => {
  const logs = vi.spyOn(console, "log");
  const run = vi.fn().mockRejectedValueOnce(new Error(`private-user-canary ${title}`));
  if (succeeds) run.mockResolvedValue({ response: title });
  else run.mockRejectedValue(new Error(`private-reply-canary ${title}`));
  const f = await fixture({ run });
  try {
    await f.send();
    await expect.poll(async () => (await f.receipt())?.state).toBe(succeeds ? "ok" : "failed");
    await f.send();
    expect(run).toHaveBeenCalledTimes(2);
    expect((await f.receipt())?.attempts).toBe(2);
    expect((await f.row())?.title).toBe(succeeds ? title : null);
    const serialized = JSON.stringify(logs.mock.calls);
    expect(serialized).toContain("model_error");
    expect(serialized).toContain(succeeds ? "ok" : "failed");
    for (const value of [title, "private-user-canary", "private-reply-canary"]) expect(serialized).not.toContain(value);
    expect(expectPrivateAutoTitleLogs(logs.mock.calls, f)).toContainEqual(
      {event: "auto_title", outcome: "failed", reason: "model_error", attempt: 1},
    );
  } finally { f.socket.close(); }
});

it.each([null, {}, { response: "" }, { response: "x" }, { response: "one two\nthree four" }, { response: "one two 😀" }, { response: "one \ud800two" }])("rejects invalid output %j", output => {
  expect(cleanAutoTitle(output)).toBeNull();
});
it("cleans quotes and punctuation and caps whole characters", () => {
  expect(cleanAutoTitle({ response: '  "Quiet garden planning."  ' })).toBe("Quiet garden planning");
  expect([...cleanAutoTitle({ response: "𐐀".repeat(45) + " garden plans" })!]).toHaveLength(48);
});
it("keeps titles from scripts without spaces and one-word titles", () => {
  expect(cleanAutoTitle({ response: "東京旅行の計画" })).toBe("東京旅行の計画");
  expect(cleanAutoTitle({ response: "报税准备" })).toBe("报税准备");
  expect(cleanAutoTitle({ response: "Steuererklärung" })).toBe("Steuererklärung");
});


it("an encrypted gateway never claims work or calls AI", async () => {
  const logs = vi.spyOn(console, "log");
  const run = vi.fn(async () => ({ response: title }));
  const setup = await conversationFixture();
  await runInDurableObject(setup.gateway.stub, (instance, state) => {
    instance.testSetTitleModel({ run }, true);
    state.storage.kv.put("gateway-binding-mode:v1", "e2e_v1");
    const claim = vi.spyOn(ConversationStore.prototype, "claimAutoTitle");
    // Probe the guard with no readable legacy lifecycle. It must return first.
    Reflect.get(instance, "scheduleAutoTitle").call(instance, null, crypto.randomUUID(), crypto.randomUUID());
    expect(claim).not.toHaveBeenCalled();
    expect(instance.getBindingMode()).toBe("e2e_v1");
  });
  expect(run).not.toHaveBeenCalled();
  expect(JSON.stringify(logs.mock.calls)).toContain("encrypted_gateway");
});

it("a fresh store cannot claim an already attempted conversation", async () => {
  const run = vi.fn(async () => ({ response: "😀" }));
  const f = await fixture({ run });
  try {
    await f.send();
    await expect.poll(async () => (await f.receipt())?.state).toBe("skipped");
    await runInDurableObject(f.gateway.stub, (_instance, state) => {
      const first = state.storage.sql.exec<{message_id:string}>("SELECT message_id FROM messages WHERE channel_id=? AND direction='hermes' ORDER BY rowid LIMIT 1", f.action.conversationId).one();
      expect(new ConversationStore(state.storage.sql, state.storage.kv).claimAutoTitle(f.action.conversationId, first.message_id)).toBeNull();
    });
    await f.send();
    expect(run).toHaveBeenCalledTimes(1);
  } finally { f.socket.close(); }
});


it("still names from the first input after normal app ACK removes that input", async () => {
  const run = vi.fn<TitleModel["run"]>(async () => ({ response: title }));
  const f = await fixture({ run });
  try {
    const sequence = await runInDurableObject(f.gateway.stub, (_instance, state) =>
      state.storage.sql.exec<{sequence:number}>("SELECT MAX(sequence) AS sequence FROM app_events").one().sequence);
    await f.gateway.stub.acknowledge({ ...f.gateway.access, deviceId:f.profile.deviceId, throughCursor:sequence });
    await runInDurableObject(f.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT 1 FROM messages WHERE channel_id=? AND direction='user'",f.action.conversationId).toArray()).toHaveLength(0);
    });
    await f.send();
    await expect.poll(async () => (await f.row())?.title).toBe(title);
    expect(JSON.parse(run.mock.calls[0]![1].messages[1]!.content).user).toBe([...user].slice(0,600).join(""));
  } finally { f.socket.close(); }
});

it.each(["binding_unavailable", "input_unavailable", "admission_error", "background_error"])("logs %s while reply delivery still succeeds", async reason => {
  const logs = vi.spyOn(console, "log");
  const run = vi.fn(async () => ({ response: title }));
  const f = await fixture({ run });
  try {
    await runInDurableObject(f.gateway.stub, (instance, state) => {
      if (reason === "binding_unavailable") Reflect.set(instance, "titleModel", undefined);
      if (reason === "input_unavailable") {
        Reflect.get(instance, "titleUserSamples").clear();
        state.storage.sql.exec("UPDATE messages SET key_version=NULL,nonce=NULL,ciphertext=NULL WHERE channel_id=? AND direction='user'",f.action.conversationId);
      }
      if (reason === "admission_error" || reason === "background_error") {
        vi.spyOn(ConversationStore.prototype, reason === "admission_error" ? "claimAutoTitle" : "chargeAutoTitle").mockImplementationOnce(() => { throw new Error("private-user-canary"); });
      }
    });
    await f.send();
    await expect.poll(() => JSON.stringify(logs.mock.calls)).toContain(reason);
    expect(run).not.toHaveBeenCalled();
    expect(JSON.stringify(logs.mock.calls)).not.toContain("private-user-canary");
  } finally { f.socket.close(); }
});

it("a slow model times out once, logs the unknown outcome, and never applies a late title", async () => {
  const logs = vi.spyOn(console, "log");
  let finish!: (value: unknown) => void;
  const run = vi.fn(() => new Promise<unknown>(resolve => { finish = resolve; }));
  const f = await fixture({ run });
  try {
    await f.send();
    await expect.poll(async () => (await f.receipt())?.state, {timeout:12000}).toBe("timedOut");
    await runInDurableObject(f.gateway.stub, () => { finish({ response:title }); });
    await f.send();
    expect((await f.row())?.title).toBeNull();
    expect(run).toHaveBeenCalledTimes(1);
    expect(JSON.stringify(logs.mock.calls)).toContain("model_timeout");
    expect(JSON.stringify(logs.mock.calls)).toContain("timedOut");
  } finally { f.socket.close(); }
}, 15000);


it("a sample read fault is logged without breaking the message path", async () => {
  const logs = vi.spyOn(console, "log");
  const f = await fixture({run: async () => ({response:title})});
  try {
    await runInDurableObject(f.gateway.stub, instance => {
      vi.spyOn(ConversationStore.prototype, "autoTitleUserId").mockImplementationOnce(() => { throw new Error("private-user-canary"); });
      expect(() => Reflect.get(instance,"rememberAutoTitleSample").call(instance,f.action.conversationId,f.action.clientMessageId,user,Date.now()+10000)).not.toThrow();
    });
    await f.send();
    await expect.poll(async () => (await f.row())?.title).toBe(title);
    expect(JSON.stringify(logs.mock.calls)).toContain("sample_unavailable");
    expect(JSON.stringify(logs.mock.calls)).not.toContain("private-user-canary");
  } finally { f.socket.close(); }
});


it.each([undefined, "true", "false"])("app naming preference %s has a durable admission decision", async preference => {
  const logs = vi.spyOn(console,"log");
  const run = vi.fn(async () => ({response:title}));
  const f = await fixture({run},true,preference);
  try {
    if (preference === "false") {
      expect(await f.receipt()).toMatchObject({state:"skipped",attempts:0});
      await runInDurableObject(f.gateway.stub, instance => {
        // Drop the RAM sample to exercise the durable admission decision.
        Reflect.get(instance,"titleUserSamples").clear();
      });
      await f.send();
      expect(run).not.toHaveBeenCalled();
      expect((await f.row())?.title).toBeNull();
    } else {
      await f.send();
      await expect.poll(async () => (await f.row())?.title).toBe(title);
      expect(run).toHaveBeenCalledTimes(1);
    }
    const exported=JSON.stringify(logs.mock.calls);
    expect(exported).toContain("app_preference");
    expect(exported).toContain(`"enabled":${preference !== "false"}`.replaceAll('"','\\"'));
    expect(exported).not.toContain("private-user-canary");
    expect(exported).not.toContain("private-reply-canary");
  } finally { f.socket.close(); }
});

it("an invalid app naming preference is refused before storing a message", async () => {
  const logs=vi.spyOn(console,"log");
  const f=await conversationFixture();
  const action=textAction(f.root.channelId);
  const response=await fixtureAppFetch(f.gateway,`actions?${conversationQuery(f.profile)}`,{
    method:"POST",body:JSON.stringify(action),headers:{"X-Unbound-Chat-Naming-Enabled":"private-invalid-canary"},
  });
  expect(response.status).toBe(422);
  expect(await runInDurableObject(f.gateway.stub,(_instance,state) =>
    new ConversationStore(state.storage.sql,state.storage.kv).get(action.conversationId))).toBeNull();
  const exported=JSON.stringify(logs.mock.calls);
  expect(exported).toContain("chat_naming_preference_invalid");
  expect(exported).toContain("ValidationError");
  expect(exported).toContain("blocked");
  expect(exported).not.toContain("private-invalid-canary");
});
