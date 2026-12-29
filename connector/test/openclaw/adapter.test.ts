// SPDX-License-Identifier: MIT
import { expect, setSystemTime, spyOn, test } from "bun:test";
import { statSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { OpenClawClient, OpenClawAdapter, OpenClawError, parseFrame } from "../../src/openclaw/index";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { cleanup, denialRows, fakeClock, harness, sameCardBodies, until, type Harness } from "./harness";

test("★ challenge signature, pairing pending, human approval and saved device token", async () => {
  const h = await harness(false);
  const started = h.adapter.start();
  await until(() => h.notices.length > 0);
  expect(h.notices[0]).toContain("approve this device in OpenClaw");
  expect(h.gateway.requests.some(r => r.method === "device.pair.approve")).toBe(false);
  h.gateway.paired = true;
  await started;
  expect(h.gateway.signatures).toBeGreaterThanOrEqual(2);
  expect(statSync(join(h.dataDir, "openclaw-identity.json")).mode & 0o777).toBe(0o600);
  expect(statSync(join(h.dataDir, "openclaw-credentials.json")).mode & 0o777).toBe(0o600);
  await h.gateway.drop();
  await until(() => h.gateway.requests.filter(r => r.method === "connect").some(r => r.params.auth.deviceToken));
  await until(() => h.client.connected);
  await h.adapter.idle();
  expect(h.gateway.requests.filter(r => r.method === "connect").at(-1)!.params.auth.token).toBeUndefined();
});

test("pinned starting Gateway retries connect, but retryable action errors never replay", async () => {
  const h = await harness(); h.gateway.startingConnections = 1;
  await h.adapter.start();
  expect(h.gateway.connections).toBe(2);
  expect(h.client.connected).toBe(true);
  h.gateway.rejections.set("chat.send", { code: "UNAVAILABLE", retryable: true });
  const c = h.adapter.conversations()[0]!;
  const send = { type: "send_text" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "Question" };
  await expect(h.adapter.submit(send)).rejects.toThrow("openclaw_rpc_rejected");
  await expect(h.adapter.submit(send)).rejects.toThrow("openclaw_rpc_rejected");
  expect(h.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
});

test("★ send, stream and final stay in the right conversation", async () => {
  const h = await harness(); await h.adapter.start();
  const conversation = h.adapter.conversations()[0]!;
  const sendId = crypto.randomUUID();
  await h.adapter.submit({ type: "send_text", channelId: conversation.channelId, conversationId: conversation.conversationId, clientMessageId: sendId, text: "question" });
  h.gateway.chat("agent:main:main", `run-${sendId}`, "delta", 1, { deltaText: "hello " });
  h.gateway.chat("agent:main:main", `run-${sendId}`, "delta", 2, { deltaText: "world" });
  h.gateway.chat("agent:main:main", `run-${sendId}`, "final", 3);
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  const final = h.deliveries.find(d => d.notify_class === "final");
  expect(h.deliveries.every(d => isV3Contract("DurableEvent", d.event))).toBe(true);
  expect(final.event.content).toBe("hello world");
  expect(final.event.conversationId).toBe(conversation.conversationId);
  expect(h.deliveries.filter(d => d.event.direction === "hermes_to_app" && d.notify_class !== "final").every(d => d.notify_class === "silent")).toBe(true);
});

test("★ approval becomes a prompt and duplicate answers send one approval", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "approval-1", request: { sessionKey: "agent:main:main", command: "private command", allowedDecisions: ["allow-once", "deny"] }, createdAtMs: Date.now(), expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const prompt = h.deliveries.find(d => d.notify_class === "needs_input").event;
  expect(isV3Contract("DurableEvent", prompt)).toBe(true);
  const action = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, optionId: "once" };
  await Promise.all([h.adapter.submit(action), h.adapter.submit(action)]);
  await h.adapter.submit({ ...action, answerId: crypto.randomUUID() });
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(h.gateway.requests.find(r => r.method === "exec.approval.resolve")!.params).toEqual({ id: "approval-1", decision: "allow-once" });
});

const repeatRequest = { sessionKey: "agent:main:main", agentId: "main", command: "private-repeat-command", cwd: "/private-repeat-cwd", host: "gateway", security: "allowlist", ask: "always", toolCallId: "call-a" };
function requestRepeat(h: Harness, id: string, request = repeatRequest, extra: Record<string, unknown> = {}) {
  h.gateway.event("exec.approval.requested", { id, request, expiresAtMs: Date.now() + 120000, ...extra });
}
async function answeredRepeat(h: Harness, optionId = "once", request = repeatRequest, ackEvent = true, now = Date.now()) {
  requestRepeat(h, "repeat-a", request, { expiresAtMs: now + 120000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const prompt = h.deliveries.find(d => d.notify_class === "needs_input").event;
  await h.adapter.submit({ type: "answer_prompt", channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, optionId });
  if (ackEvent) h.gateway.event("exec.approval.resolved", { id: "repeat-a", decision: optionId === "once" ? "allow-once" : optionId === "always" ? "allow-always" : "deny" });
  await Bun.sleep(5); await h.adapter.idle();
  return prompt;
}
async function raceDenial(h: Harness, id = "repeat-a", toolCallId = "call-a") {
  const body = `Exec denied (gateway id=${id}, approval-request-failed): private-repeat-command`;
  const rows = h.gateway.history.get("agent:main:main") ?? [];
  h.gateway.history.set("agent:main:main", [...rows, { role: "toolResult", toolName: "exec", toolCallId, isError: true, content: [{ type: "text", text: body }] }]);
  await h.adapter.refresh();
  return body;
}
const resolves = (h: Harness) => h.gateway.requests.filter(r => r.method === "exec.approval.resolve");
const cards = (h: Harness) => h.adapter.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt");

test("honours one identical repeat after the race denial without a duplicate card", async () => {
  const h = await harness(); await h.adapter.start();
  const prompt = await answeredRepeat(h);
  await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(resolves(h).map(r => r.params)).toEqual([{ id: "repeat-a", decision: "allow-once" }, { id: "repeat-b", decision: "allow-once" }]);
  expect(cards(h)).toHaveLength(1);
  expect(h.deliveries.filter(d => d.notify_class === "needs_input")).toHaveLength(1);
  const latest = h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest.metadata as any).prompt.state).toBe("acknowledged");
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_honoured", count: 1 });
  const logs = JSON.stringify(h.logs);
  for (const secret of [repeatRequest.command, repeatRequest.cwd, "repeat-a", "repeat-b", "approval-request-failed"]) expect(logs).not.toContain(secret);
});

test("holds a repeat before denial, then honours it when the matching evidence arrives", async () => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(1); expect(resolves(h)).toHaveLength(1);
  await raceDenial(h);
  expect(resolves(h)).toHaveLength(2); expect(cards(h)).toHaveLength(1);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_honoured", count: 1 });
});

test("an approval-pending tool result is not evidence that A executed", async () => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h);
  h.gateway.history.set("agent:main:main", [{ role: "toolResult", toolName: "exec", toolCallId: "call-a", isError: false, details: { status: "approval-pending", approvalId: "repeat-a" }, content: "Approval required" }]);
  await h.adapter.refresh();
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(1); expect(resolves(h)).toHaveLength(1);
  await raceDenial(h);
  expect(cards(h)).toHaveLength(1); expect(resolves(h)).toHaveLength(2);
});

test("a late resolution event acknowledges A during its repeat window without reopening a final denial", async () => {
  const h = await harness(); await h.adapter.start();
  const prompt = await answeredRepeat(h, "once", repeatRequest, false);
  const latest = () => h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  const count = h.adapter.events().length;
  await raceDenial(h);
  expect(h.adapter.events()).toHaveLength(count);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  h.gateway.event("exec.approval.resolved", { id: "repeat-a", decision: "allow-once" });
  await Bun.sleep(20); await h.adapter.idle();
  expect((latest().metadata as any).prompt.state).toBe("acknowledged");
  await raceDenial(h, "repeat-b", "call-b");
  h.gateway.event("exec.approval.resolved", { id: "repeat-a", decision: "allow-once" });
  await Bun.sleep(20); await h.adapter.idle();
  expect((latest().metadata as any).prompt.state).toBe("response_window_closed");
  expect(resolves(h)).toHaveLength(2); expect(cards(h)).toHaveLength(1);
});

test("canonical matching ignores only request identity and lifetime, retaining nested policy and argv", async () => {
  const h = await harness(); await h.adapter.start();
  const request = { ...repeatRequest, command: ["/usr/bin/touch", "/private/proof"], policy: { z: [1, 2], id: "policy-id", a: true }, id: "old-id", createdAtMs: 1, expiresAtMs: 2 };
  await answeredRepeat(h, "once", request as unknown as typeof repeatRequest); await raceDenial(h);
  const repeat = { expiresAtMs: 4, createdAtMs: 3, id: "new-id", policy: { a: true, id: "policy-id", z: [1, 2] }, ...repeatRequest, command: request.command, toolCallId: "call-b" };
  requestRepeat(h, "repeat-b", repeat as unknown as typeof repeatRequest);
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(1); expect(resolves(h)).toHaveLength(2);
});

test("the held card is released by its timer without another Gateway event", async () => {
  const clock = fakeClock();
  const h = await harness(true, undefined, clock); await h.adapter.start(); await answeredRepeat(h, "once", repeatRequest, true, clock.now());
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" }, { expiresAtMs: clock.now() + 120000 });
  await until(() => h.logs.some((event: any) => event.code === "openclaw_approval_repeat_held")); await h.adapter.idle(); expect(cards(h)).toHaveLength(1);
  await clock.advance(9999, h.adapter);
  expect(cards(h)).toHaveLength(1);
  await clock.advance(1, h.adapter);
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(1);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_released", count: 1 });
}, 15000);

test("an old Allow Once without denial does not hold a new request", async () => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h);
  setSystemTime(new Date(Date.now() + 60001));
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(1);
  expect(h.logs).not.toContainEqual({ code: "openclaw_approval_repeat_held", count: 1 });
});

test.each(["timeout", "executed"])("releases the held repeat on %s without approving it", async outcome => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(1);
  if (outcome === "timeout") setSystemTime(new Date(Date.now() + 10001));
  else h.gateway.history.set("agent:main:main", [{ role: "toolResult", toolName: "exec", toolCallId: "call-a", isError: false, content: [{ type: "text", text: "done" }] }]);
  await h.adapter.refresh();
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(1);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_released", count: 1 });
  await h.adapter.refresh(); expect(cards(h)).toHaveLength(2);
});

test("a denied automatic repeat closes the original card and never auto-resolves a third request", async () => {
  const h = await harness(); await h.adapter.start(); const prompt = await answeredRepeat(h);
  await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  const body = await raceDenial(h, "repeat-b", "call-b");
  const latest = h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect(latest.content).toBe(repeatRequest.command);
  expect((latest.metadata as any).prompt.state).toBe("response_window_closed");
  // B ran as A's repeat, so B's denial (with B's gateway id) is the row under A's card.
  expect(denialRows(h.adapter.events(), "repeat-a").map(e => e.content)).toEqual([body]);
  expect(denialRows(h.adapter.events(), "repeat-b")).toHaveLength(0);
  sameCardBodies(h.adapter.events());
  requestRepeat(h, "repeat-c", { ...repeatRequest, toolCallId: "call-c" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(resolves(h)).toHaveLength(2); expect(cards(h)).toHaveLength(2);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_failed", count: 1 });
});

test.each([
  ["command", { command: "other command" }], ["argv", { command: ["private-repeat-command"] }],
  ["cwd", { cwd: "/other" }], ["host", { host: "node" }],
  ["session", { sessionKey: "agent:main:other" }], ["agent", { agentId: "other" }],
  ["security", { security: "full" }], ["ask", { ask: "on" }],
  ["unknown policy", { policy: { requires: "extra" } }], ["nested id", { policy: { id: "different" } }],
])("a %s mismatch shows the repeat normally", async (_name, changed) => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h); await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, ...changed, toolCallId: "call-b" } as typeof repeatRequest);
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(1);
  expect(h.logs).not.toContainEqual({ code: "openclaw_approval_repeat_honoured", count: 1 });
});

test.each(["deny", "always", "cancel"])("a %s answer never grants a repeat", async option => {
  const h = await harness(); await h.adapter.start();
  const allowedDecisions = option === "deny" ? ["allow-once", "deny"] : ["allow-once", "allow-always", "deny"];
  await answeredRepeat(h, option, { ...repeatRequest, allowedDecisions } as typeof repeatRequest);
  await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, allowedDecisions, toolCallId: "call-b" } as typeof repeatRequest);
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(1);
});

test("non-exec approvals and expired repeats never inherit Allow Once", async () => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h); await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" }, { approvalKind: "plugin", request: { ...repeatRequest, allowedDecisions: ["allow-once", "deny"] } });
  requestRepeat(h, "repeat-c", { ...repeatRequest, toolCallId: "call-c" }, { expiresAtMs: Date.now() - 1 });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(3); expect(resolves(h)).toHaveLength(1);
});

test.each([false, true])("restart preserves the repeat window with expired=%s", async expired => {
  const h = await harness(); await h.adapter.start(); const prompt = await answeredRepeat(h); await raceDenial(h);
  await h.adapter.close();
  if (expired) setSystemTime(new Date(Date.now() + 60001));
  const client = new OpenClawClient(h.client.options);
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
  cleanup.push(() => adapter.close()); await adapter.start();
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await adapter.idle();
  expect(resolves(h)).toHaveLength(expired ? 1 : 2);
  expect(adapter.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt")).toHaveLength(expired ? 2 : 1);
  const latest = adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest.metadata as any).prompt.state).toBe(expired ? "response_window_closed" : "acknowledged");
  if (expired) expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_absent", count: 1 });
});

test.each(["held", "used"])("restart retains the %s repeat claim without replaying a resolve", async phase => {
  const h = await harness(); await h.adapter.start(); await answeredRepeat(h);
  if (phase === "used") await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle(); await h.adapter.close();
  const client = new OpenClawClient(h.client.options);
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
  cleanup.push(() => adapter.close()); await adapter.start();
  if (phase === "held") {
    h.gateway.history.set("agent:main:main", [{ role: "toolResult", toolName: "exec", toolCallId: "call-a", isError: true, content: "Exec denied (gateway id=repeat-a, approval-request-failed): private-repeat-command" }]);
    await adapter.refresh();
  }
  expect(resolves(h)).toHaveLength(2);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  requestRepeat(h, "repeat-c", { ...repeatRequest, toolCallId: "call-c" });
  await Bun.sleep(20); await adapter.idle();
  expect(resolves(h)).toHaveLength(2);
  expect(adapter.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt")).toHaveLength(2);
});

test("another reviewer's Allow Once cannot seed an automatic repeat", async () => {
  const h = await harness(); await h.adapter.start(); requestRepeat(h, "repeat-a");
  await until(() => cards(h).length === 1);
  h.gateway.event("exec.approval.resolved", { id: "repeat-a", decision: "allow-once" });
  await Bun.sleep(20); await h.adapter.idle(); await raceDenial(h);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(cards(h)).toHaveLength(2); expect(resolves(h)).toHaveLength(0);
});

test.each([{ ok: false }, {}, "timeout"])("an automatic resolve without a positive ACK consumes the window: %j", async reply => {
  const h = await harness(); await h.adapter.start(); const prompt = await answeredRepeat(h); await raceDenial(h);
  if (reply === "timeout") h.gateway.ignored.add("exec.approval.resolve"); else h.gateway.replies.set("exec.approval.resolve", reply);
  requestRepeat(h, "repeat-b", { ...repeatRequest, toolCallId: "call-b" });
  await Bun.sleep(20); await h.adapter.idle();
  expect(resolves(h)).toHaveLength(2); expect(cards(h)).toHaveLength(1);
  const latest = h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest.metadata as any).prompt.state).toBe("response_window_closed");
  const unknown = reply === "timeout" || !Object.hasOwn(reply as object, "ok");
  if (unknown) expect(h.logs).not.toContainEqual({ code: "openclaw_approval_repeat_failed", count: 1 });
  else expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_failed", count: 1 });
  expect(h.logs).toContainEqual({ code: unknown ? "openclaw_approval_resolve_unknown" : "openclaw_approval_resolve_failed", count: 1 });
  // B may have run when its outcome is unknown, so "denied" would be false:
  // A's card closes neutrally, with no denial row. A refused B shows A's denial.
  expect(latest.content).toBe(repeatRequest.command);
  expect(denialRows(h.adapter.events(), "repeat-a").map(e => e.content)).toEqual(unknown ? [] : [`Exec denied (gateway id=repeat-a, approval-request-failed): ${repeatRequest.command}`]);
  expect(denialRows(h.adapter.events(), "repeat-b")).toHaveLength(0);
  requestRepeat(h, "repeat-c", { ...repeatRequest, toolCallId: "call-c" });
  await Bun.sleep(20); await h.adapter.idle(); expect(resolves(h)).toHaveLength(2); expect(cards(h)).toHaveLength(2);
  await h.adapter.refresh();
  expect(denialRows(h.adapter.events(), "repeat-a")).toHaveLength(unknown ? 0 : 1);
  sameCardBodies(h.adapter.events());
});

test("a resolved exec whose waiter fails closes its original card unchanged, with the Gateway denial as one row under it", async () => {
  const h = await harness(); await h.adapter.start();
  const id = crypto.randomUUID(), command = "private-command-canary";
  h.gateway.event("exec.approval.requested", { id, request: { sessionKey: "agent:main:main", command, toolCallId: "exec-call" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const prompt = h.deliveries.find(d => d.notify_class === "needs_input").event;
  const answer = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, optionId: "once" };
  await h.adapter.submit(answer);
  h.gateway.event("exec.approval.resolved", { id, decision: "allow-once" });
  const denial = `Exec denied (gateway id=${id}, approval-request-failed): ${command}`;
  const result = { role: "toolResult", toolName: "exec", toolCallId: "exec-call", isError: true, content: [{ type: "text", text: denial }] };
  h.gateway.history.set("agent:main:main", [result]);
  const reads = h.gateway.requests.filter(r => r.method === "chat.history").length;
  h.gateway.event("session.message", { sessionKey: "agent:main:main" });
  await until(() => h.gateway.requests.filter(r => r.method === "chat.history").length > reads);
  await h.adapter.idle();
  const latest = () => h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest().metadata as any).prompt.state).toBe("acknowledged");
  expect(latest().content).toBe(command);
  // The repeat window is still open: no denial is shown yet.
  expect(denialRows(h.adapter.events(), id)).toHaveLength(0);
  setSystemTime(new Date(Date.now() + 60001));
  await h.adapter.refresh();
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_absent", count: 1 });
  // The card keeps the command the person saw and closes; the app refuses a changed body.
  expect(latest().type).toBe("message_edited");
  expect(latest().content).toBe(command);
  expect((latest().metadata as any).prompt).toMatchObject({ body: command, state: "response_window_closed", selectedOptionId: "once" });
  // The Gateway's own words appear once, as a plain row under the card.
  const rows = denialRows(h.adapter.events(), id);
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({ type: "message_created", direction: "hermes_to_app", conversationId: prompt.conversationId, content: denial, metadata: { version: 2, contentKind: "text", textFormat: "plain" } });
  expect(isV3Contract("DurableEvent", rows[0])).toBe(true);
  expect(h.deliveries.filter(d => d.event.messageId === rows[0]!.messageId).map(d => [d.notify_class, d.preview])).toEqual([["silent", null]]);
  expect(rows[0]!.sequence).toBeGreaterThan(latest().sequence);
  sameCardBodies(h.adapter.events());
  expect(h.logs).toContainEqual({ code: "openclaw_approval_execution_failed", count: 1 });
  expect(h.logs).toContainEqual({ code: "openclaw_error_type_gateway", count: 1 });
  expect(JSON.stringify(h.logs)).not.toContain(command);
  const count = h.adapter.events().length;
  h.gateway.event("exec.approval.resolved", { id, decision: "allow-once" });
  await h.adapter.refresh();
  expect(h.adapter.events()).toHaveLength(count);
  expect((latest().metadata as any).prompt.state).toBe("response_window_closed");
  await expect(h.adapter.submit({ ...answer, answerId: crypto.randomUUID() })).rejects.toThrow("openclaw_prompt_closed");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  await h.adapter.close();
  const client = new OpenClawClient(h.client.options);
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close());
  await adapter.start();
  expect(adapter.events()).toHaveLength(count);
  await expect(adapter.submit({ ...answer, answerId: crypto.randomUUID() })).rejects.toThrow("openclaw_prompt_closed");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(denialRows(adapter.events(), id)).toHaveLength(1);
  sameCardBodies(adapter.events());
});

test("approval failure reconciliation requires the matching exec error and conversation", async () => {
  const h = await harness(); await h.adapter.start();
  const id = crypto.randomUUID();
  h.gateway.event("exec.approval.requested", { id, request: { sessionKey: "agent:main:main", toolCallId: "exec-call", command: "private" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.length === 1);
  const prompt = h.deliveries[0].event;
  const body = `Exec denied (gateway id=${id}, approval-request-failed): private`;
  const error = { role: "toolResult", toolName: "exec", toolCallId: "exec-call", isError: true, content: body };
  for (const value of [{ ...error, role: "assistant" }, { ...error, toolName: "read" }, { ...error, isError: false }, { ...error, toolCallId: "different-call" }, { ...error, content: body.replace(id, crypto.randomUUID()) }]) {
    h.gateway.history.set("agent:main:main", [value]);
    await h.adapter.refresh();
  }
  const other = await h.adapter.create({ idempotencyKey: crypto.randomUUID() });
  const key = h.gateway.sessions.at(-1).key;
  h.gateway.history.set("agent:main:main", []);
  h.gateway.history.set(key, [error]);
  await h.adapter.refresh();
  const latest = h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest.metadata as any).prompt.state).toBe("open");
  expect(latest.content).toBe("private");
  expect(other.conversationId).not.toBe(prompt.conversationId);
  expect(h.logs).not.toContainEqual({ code: "openclaw_approval_execution_failed", count: 1 });
});

test("Stop aborts the chat session and exact-run Stop keeps its run ID", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  const action = { type: "stop_run" as const, channelId: c.channelId, conversationId: c.conversationId, clientActionId: crypto.randomUUID() };
  const result = await h.adapter.submit(action);
  expect(isV3Contract("StopRequested", result.value)).toBe(true);
  await h.adapter.submit(action);
  expect(h.gateway.requests.filter(r => r.method === "chat.abort")).toHaveLength(1);
  expect(h.gateway.requests.find(r => r.method === "chat.abort")!.params).toEqual({ sessionKey: "agent:main:main", agentId: "main" });
  await h.adapter.stopRun(c.conversationId, "exact-run");
  expect(h.gateway.requests.filter(r => r.method === "chat.abort").at(-1)!.params.runId).toBe("exact-run");
  expect(h.adapter.events()).toHaveLength(0);
});

test("reconnect restores subscriptions and finishes a missed reply without duplicates", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "missed-run", "delta", 1, { deltaText: "partial" });
  await until(() => h.deliveries.length === 1);
  h.gateway.history.set("agent:main:main", [{ id: "assistant-row", role: "assistant", runId: "missed-run", content: [{ type: "text", text: "complete" }, { type: "future-block", private: "kept" }] }]);
  await h.gateway.drop();
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  expect(h.deliveries.filter(d => d.notify_class === "final")).toHaveLength(1);
  expect(h.deliveries.at(-1).event.content).toBe("complete");
  expect(h.deliveries.at(-1).event.messageId).toBe(h.deliveries[0].event.messageId);
  h.gateway.chat("agent:main:main", "missed-run", "final", 2, { message: { content: "complete" } });
  await Bun.sleep(20); await h.adapter.idle();
  expect(h.deliveries.filter(d => d.notify_class === "final")).toHaveLength(1);
  expect(h.adapter.richMessage("missed-run", "agent:main:main")).toMatchObject({ content: [{ type: "text", text: "complete" }, { type: "future-block", private: "kept" }] });
  expect(h.gateway.requests.filter(r => r.method === "sessions.messages.subscribe").length).toBeGreaterThan(1);
});

test("unknown and garbled frames have stable codes; no event is admitted", async () => {
  const canary = "PRIVATE_GATEWAY_URL_CANARY";
  let invalidUrl: unknown;
  try { new OpenClawClient({ url: `ws://[${canary}`, dataDir: join(import.meta.dir, ".tmp", "unused") }); }
  catch (error) { invalidUrl = error; }
  expect(String(invalidUrl)).toBe("Error: openclaw_invalid_url");
  expect(String(invalidUrl)).not.toContain(canary);
  // The pinned EventFrameSchema makes payload optional.
  expect(parseFrame('{"type":"event","event":"tick","seq":1}')).toEqual({ type: "event", event: "tick", seq: 1 });
  expect(() => parseFrame("garbled" )).toThrow("openclaw_invalid_json");
  expect(() => parseFrame('{"type":"unexpected"}')).toThrow("openclaw_unknown_frame");
  expect(() => parseFrame('{"type":"res","id":"x","ok":false}')).toThrow("openclaw_invalid_frame");
  expect(() => parseFrame(new Uint8Array([1]))).toThrow("openclaw_invalid_frame");
  const h = await harness(); await h.adapter.start();
  h.gateway.event("unknown.event", { secret: "canary" });
  await until(() => h.logs.some((v: any) => v.code === "openclaw_unknown_event"));
  expect(h.adapter.events()).toHaveLength(0);
  h.gateway.raw("not-json");
  await until(() => h.logs.some((v: any) => v.code === "openclaw_invalid_json"));
});

test("timeout means unknown; neither a send nor approval is replayed", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.ignored.add("chat.send");
  const send = { type: "send_text" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "private" };
  let outcome: unknown;
  try { await h.adapter.submit(send); } catch (error) { outcome = error; }
  expect(outcome).toBeInstanceOf(OpenClawError);
  expect((outcome as OpenClawError).outcome).toBe("unknown");
  await expect(h.adapter.submit(send)).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
  h.gateway.event("exec.approval.requested", { id: "unknown-approval", request: { sessionKey: "agent:main:main", command: "private" }, createdAtMs: Date.now(), expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const prompt = h.deliveries.find(d => d.notify_class === "needs_input").event;
  const answer = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, answerId: crypto.randomUUID(), optionId: "once" };
  h.gateway.ignored.add("exec.approval.resolve");
  await expect(h.adapter.submit(answer)).rejects.toThrow("openclaw_action_unknown");
  await expect(h.adapter.submit({ ...answer, answerId: crypto.randomUUID() })).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(h.deliveries.at(-1).event.metadata.prompt.state).toBe("outcome_unknown");
});

test("snapshot beats deltaText; replace and duplicate run sequences are safe", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "snapshot", "delta", 1, { deltaText: "old" });
  h.gateway.chat("agent:main:main", "snapshot", "delta", 2, { deltaText: "replacement", replace: true });
  h.gateway.chat("agent:main:main", "snapshot", "delta", 2, { deltaText: "duplicate" });
  h.gateway.chat("agent:main:main", "snapshot", "final", 3, { message: { content: [{ type: "text", text: "snapshot" }, { type: "unknown", data: "private" }] }, deltaText: "snapshot" });
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  expect(h.deliveries.map(d => d.event.content)).toEqual(["old", "replacement", "snapshot"]);
  expect(h.adapter.conversations()).toHaveLength(1);
});

test("list, paging, create, rename, model and hide preserve the remote transcript", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.history.set("agent:main:main", Array.from({ length: 4 }, (_, id) => ({ id: String(id), role: "user", content: `row-${id}` })));
  const page = await h.adapter.history(c.conversationId, { offset: 1, limit: 2 });
  expect(h.gateway.requests.filter(r => r.method === "chat.history").at(-1)!.params.sessionId).toBeUndefined();
  expect(page.messages).toHaveLength(2); expect(page.nextOffset).toBe(3);
  await expect(h.adapter.history(c.conversationId, { cursor: "cursor", offset: 0 })).rejects.toThrow("openclaw_invalid_page");
  const created = await h.adapter.create({ label: "New", idempotencyKey: crypto.randomUUID() });
  expect(created.origin).toBe("user");
  expect((await h.adapter.rename(created.conversationId, "Renamed")).title).toBe("Renamed");
  await h.adapter.setModel(created.conversationId, "provider/model");
  const hidden = h.adapter.hide(created.conversationId);
  expect(isV3Contract("ConversationDescriptor", hidden)).toBe(true);
  expect(hidden.lifecycle).toBe("deleted");
  await h.adapter.list();
  expect(h.adapter.conversations().find(r => r.conversationId === created.conversationId)!.lifecycle).toBe("deleted");
  expect(h.gateway.requests.some(r => r.method === "sessions.delete")).toBe(false);
});

test("cron results get their own conversation; cron status has no reply text", async () => {
  const h = await harness(); await h.adapter.start();
  const main = h.adapter.conversations()[0]!;
  h.gateway.event("cron", { jobId: "job-1", action: "started", sessionKey: "agent:main:main", runId: "cron-run", summary: "must not be displayed" });
  h.gateway.chat("agent:main:main", "cron-run", "final", 1, { message: { content: "Scheduled reply" } });
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  const final = h.deliveries.find(d => d.notify_class === "final");
  expect(final.event.conversation.origin).toBe("cron"); expect(final.event.conversationId).not.toBe(main.conversationId);
  expect(final.cron).toEqual({ jobId: "job-1" });
  expect(h.deliveries).toHaveLength(1);
});

test("device token rotation is saved and the next handshake uses it", async () => {
  const h = await harness(); await h.adapter.start();
  await h.client.rotateToken();
  await until(() => h.gateway.requests.filter(r => r.method === "connect").some(r => r.params.auth.deviceToken === h.gateway.token));
  await until(() => h.client.connected); await h.adapter.idle();
  expect(h.gateway.signatures).toBeGreaterThan(1);
});

test("the operational log stays content-free (canary)", async () => {
  const h = await harness(); await h.adapter.start();
  const canary = "PRIVATE_CONTENT_CANARY_81fe";
  const c = h.adapter.conversations()[0]!;
  await h.adapter.submit({ type: "send_text", channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: canary });
  h.gateway.chat("agent:main:main", "canary-run", "final", 1, { message: { content: canary } });
  h.gateway.event("exec.approval.requested", { id: canary, request: { sessionKey: "agent:main:main", command: canary }, expiresAtMs: Date.now() + 60000 });
  h.gateway.event("unknown.event", { error: { message: canary, token: h.gateway.bootstrap } });
  await until(() => h.logs.some((v: any) => v.code === "openclaw_unknown_event"));
  expect(JSON.stringify(h.logs)).not.toContain(canary);
  expect(JSON.stringify(h.logs)).not.toContain(h.gateway.bootstrap);
  expect(JSON.stringify(h.logs)).not.toContain(h.gateway.token);
  expect(h.logs.every((event: any) => Object.keys(event).sort().join(",") === "code,count" && /^openclaw_[a-z_]+$/.test(event.code) && typeof event.count === "number")).toBe(true);
});

test("media upload is bound to its private metadata; artifact bytes download", async () => {
  const bytes = Buffer.from("fixture upload"), mediaId = crypto.randomUUID();
  const h = await harness(true, async () => ({ bytes, mime: "text/plain", filename: "note.txt", metadata: { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId, kind: "document", mime: "text/plain", filename: "note.txt", size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } } }));
  await h.adapter.start(); const c = h.adapter.conversations()[0]!;
  const action = { type: "send_media" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), mediaActionId: crypto.randomUUID(), mediaId, mediaKind: "document" as const, caption: "note" };
  const accepted = await h.adapter.submit(action);
  expect(isV3Contract("MessageAccepted", accepted.value)).toBe(true);
  const sent = h.gateway.requests.find(r => r.method === "chat.send")!;
  expect(sent.params.attachments[0]).toMatchObject({ mimeType: "text/plain", fileName: "note.txt", content: bytes.toString("base64"), sizeBytes: bytes.length });
  expect(isV3Contract("DurableEvent", h.deliveries.at(-1).event)).toBe(true);
  expect(h.deliveries.at(-1).event.metadata.contentKind).toBe("media");
  const downloaded = await h.adapter.download(c.conversationId, "artifact-1");
  expect("bytes" in downloaded && Buffer.from(downloaded.bytes).toString()).toBe("fixture-media");
});

test("an approval claim survives process restart and history is not republished", async () => {
  const h = await harness(); await h.adapter.start();
  const request = { id: "persistent-approval", request: { sessionKey: "agent:main:main", command: "private command" }, expiresAtMs: Date.now() + 60000 };
  h.gateway.approvals.push(request); h.gateway.event("exec.approval.requested", request);
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const prompt = h.deliveries.find(d => d.notify_class === "needs_input").event;
  const answer = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once" };
  await h.adapter.submit(answer);
  await h.adapter.close();
  const client = new OpenClawClient(h.client.options), deliveries: unknown[] = [];
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => deliveries.push(delivery) });
  cleanup.push(() => adapter.close());
  await adapter.start();
  await expect(adapter.submit({ ...answer, answerId: crypto.randomUUID() })).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(adapter.events().filter(e => e.metadata.contentKind === "prompt")).toHaveLength(3);
  expect(deliveries).toHaveLength(1);
});

test("approval expiry and another reviewer's answer cannot grant permission", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "expired", request: { sessionKey: "agent:main:main", command: "private" }, expiresAtMs: Date.now() - 1 });
  await until(() => h.deliveries.length === 1);
  const p = h.deliveries[0].event;
  expect(p.metadata.prompt.state).toBe("response_window_closed");
  await expect(h.adapter.submit({ type: "answer_prompt", channelId: p.channelId, conversationId: p.conversationId, answerId: crypto.randomUUID(), promptId: p.metadata.prompt.promptId, promptMessageId: p.messageId, optionId: "once" })).rejects.toThrow("openclaw_prompt_closed");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(0);
  h.gateway.event("exec.approval.requested", { id: "other-reviewer", request: { sessionKey: "agent:main:main", command: "private" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.length === 2);
  const pending = h.deliveries.at(-1).event;
  h.gateway.event("exec.approval.resolved", { id: "other-reviewer", decision: "deny", ts: Date.now() });
  await until(() => h.deliveries.length === 3);
  await expect(h.adapter.submit({ type: "answer_prompt", channelId: pending.channelId, conversationId: pending.conversationId, answerId: crypto.randomUUID(), promptId: pending.metadata.prompt.promptId, promptMessageId: pending.messageId, optionId: "once" })).rejects.toThrow("openclaw_prompt_closed");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(0);
});

test("reply references use the remote message ID, never the app's hash", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "reply-run", "final", 1, { message: { id: "remote-message-id", content: "Answer" } });
  await until(() => h.deliveries.length === 1);
  const event = h.deliveries[0].event;
  await h.adapter.submit({ type: "send_reply", channelId: event.channelId, conversationId: event.conversationId, clientMessageId: crypto.randomUUID(), text: "Follow-up", replyToMessageId: event.messageId });
  expect(h.gateway.requests.find(r => r.method === "chat.send")!.params.replyToId).toBe("remote-message-id");
});

test("same run sequence after reconnect is new socket data, not a duplicate socket frame", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.event("chat", { sessionKey: "agent:main:main", runId: "sequence-run", state: "delta", seq: 1, deltaText: "first" }, 100);
  await until(() => h.deliveries.length === 1);
  await h.gateway.drop(); await until(() => h.gateway.connections > 1 && h.client.connected); await h.adapter.idle();
  h.gateway.event("chat", { sessionKey: "agent:main:main", runId: "sequence-run", state: "delta", seq: 1, deltaText: "duplicate" }, 1);
  h.gateway.event("chat", { sessionKey: "agent:main:main", runId: "sequence-run", state: "final", seq: 2, deltaText: " second" }, 2);
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  expect(h.deliveries.map(d => d.event.content)).toEqual(["first", "first second"]);
});

test("pinned create envelope and later agentId fill keep one subscribed conversation", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.replies.set("sessions.create", { ok: true, key: "agent:main:new", sessionId: "new-generation", entry: { label: "New" }, resolved: {} });
  const created = await h.adapter.create({ label: "New", idempotencyKey: crypto.randomUUID() });
  h.gateway.sessions.push({ key: "agent:main:new", agentId: "main", sessionId: "new-generation", label: "New" });
  await h.adapter.list();
  expect(h.adapter.conversations().filter(c => c.title === "New")).toEqual([created]);
  expect(h.gateway.requests.some(r => r.method === "sessions.messages.subscribe" && r.params.key === "agent:main:new")).toBe(true);
});

test("pinned pending approval list replays a missed prompt on startup", async () => {
  const h = await harness();
  h.gateway.approvals.push({ id: "missed", request: { sessionKey: "agent:main:main", command: "pending command" }, expiresAtMs: Date.now() + 60000 });
  await h.adapter.start();
  expect(h.adapter.events().filter(e => e.metadata.contentKind === "prompt")).toHaveLength(1);
});

test("pinned nested history metadata deduplicates both sides and keeps reply IDs", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!, id = crypto.randomUUID();
  await h.adapter.submit({ type: "send_text", channelId: c.channelId, conversationId: c.conversationId, clientMessageId: id, text: "Question" });
  h.gateway.chat("agent:main:main", `run-${id}`, "delta", 1, { deltaText: "partial" });
  await until(() => h.deliveries.length === 2);
  h.gateway.history.set("agent:main:main", [
    { role: "user", content: "Question", __openclaw: { id: "user-remote", idempotencyKey: `${id}:user`, seq: 1 } },
    { role: "toolResult", content: "tool data", __openclaw: { id: "tool-remote", seq: 2 } },
    { role: "assistant", content: "Complete", __openclaw: { id: "assistant-remote", runId: `run-${id}`, seq: 3 } },
  ]);
  await h.gateway.drop();
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  expect(h.adapter.events().filter(e => e.direction === "app_to_hermes")).toHaveLength(1);
  expect(new Set(h.adapter.events().filter(e => e.direction === "hermes_to_app").map(e => e.messageId)).size).toBe(1);
  const final = h.adapter.events().at(-1)!;
  await h.adapter.submit({ type: "send_reply", channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "Next", replyToMessageId: final.messageId });
  expect(h.gateway.requests.filter(r => r.method === "chat.send").at(-1)!.params.replyToId).toBe("assistant-remote");
  expect(h.logs.some((v: any) => v.code === "openclaw_history_unmapped")).toBe(false);
});

test("pinned cron provenance recovers a scheduled reply without any cron event", async () => {
  const h = await harness();
  h.gateway.history.set("agent:main:main", [{ role: "assistant", content: "Scheduled", openclawAutomation: { kind: "cron", jobId: "job-missed", runId: "cron-missed" }, __openclaw: { id: "cron-row", seq: 1 } }]);
  await h.adapter.start();
  expect(h.deliveries).toHaveLength(1);
  expect(h.deliveries[0].event.conversation.origin).toBe("cron");
  expect(h.deliveries[0].cron).toEqual({ jobId: "job-missed" });
  await h.gateway.drop(); await until(() => h.gateway.connections > 1 && h.client.connected); await h.adapter.idle();
  expect(h.deliveries).toHaveLength(1);
});

test("pinned ISO ticket expiry is parsed and stale or unsafe tickets fail closed", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  const expiry = new Date(Date.now() + 60000).toISOString();
  h.gateway.replies.set("artifacts.download", { artifact: { id: "a" }, url: "https://gateway.example/api/artifacts/download/ticket", expiresAt: expiry });
  expect(await h.adapter.download(c.conversationId, "a")).toEqual({ url: "https://gateway.example/api/artifacts/download/ticket", expiresAt: Date.parse(expiry) });
  // A stale ticket depends on this clock, not the message: its own code.
  h.gateway.replies.set("artifacts.download", { artifact: {}, url: "https://gateway.example/a", expiresAt: "2020-01-01T00:00:00Z" });
  await expect(h.adapter.download(c.conversationId, "a")).rejects.toThrow("openclaw_artifact_expired");
  h.gateway.replies.set("artifacts.download", { artifact: {}, url: "https://gateway.example/a", expiresAt: "not a date" });
  await expect(h.adapter.download(c.conversationId, "a")).rejects.toThrow("openclaw_invalid_artifact");
  h.gateway.replies.set("artifacts.download", { artifact: {}, url: "http://remote.example/a", expiresAt: expiry });
  await expect(h.adapter.download(c.conversationId, "a")).rejects.toThrow("openclaw_unsafe_artifact_url");
});

test("pinned relative media tickets retain the proxy prefix and never leak through URL errors", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!, expiry = new Date(Date.now() + 60000).toISOString();
  h.client.options.url = `${h.gateway.url}/proxy`;
  const ticket = "PRIVATE_MEDIA_TICKET_CANARY";
  const path = `/api/chat/media/outgoing/session/file/full?mediaTicket=${ticket}`;
  h.gateway.replies.set("artifacts.download", { artifact: {}, url: path, expiresAt: expiry });
  expect(await h.adapter.download(c.conversationId, "a")).toEqual({ url: `${h.gateway.url.replace("ws:", "http:")}/proxy${path}`, expiresAt: Date.parse(expiry) });
  for (const url of [`http://[${ticket}`, `//attacker.example/${ticket}`, `/api/../${ticket}`, `/api/\\attacker/${ticket}`]) {
    h.gateway.replies.set("artifacts.download", { artifact: {}, url, expiresAt: expiry });
    let failure: unknown;
    try { await h.adapter.download(c.conversationId, "a"); } catch (error) { failure = error; }
    expect(failure).toBeInstanceOf(OpenClawError);
    expect(String(failure)).toBe("Error: openclaw_unsafe_artifact_url");
    expect(String(failure)).not.toContain(ticket);
  }
});

test("pinned attachment policy accepts small files and enforces the Gateway cap", async () => {
  const bytes = Buffer.from("small"), mediaId = crypto.randomUUID();
  const h = await harness(true, async () => ({ bytes, mime: "text/plain", filename: "note.txt", metadata: { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId, kind: "document", mime: "text/plain", filename: "note.txt", size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } } }));
  h.gateway.attachmentPolicy = { maxBytes: 5, maxImageBytes: 3 };
  await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  const send = { type: "send_media" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), mediaActionId: crypto.randomUUID(), mediaId, mediaKind: "document" as const, caption: "note" };
  expect((await h.adapter.submit(send)).status).toBe(201);
  h.client.policy.attachments!.maxBytes = 4;
  await expect(h.adapter.submit({ ...send, clientMessageId: crypto.randomUUID() })).rejects.toThrow("openclaw_attachment_too_large");
});

test("a send_media whose stored bytes do not match their sha256 is refused to the phone with openclaw_media_integrity", async () => {
  // upload() is reached only from send_media, never from history recovery, so
  // this refusal is never a skipped message: it is an error the sender sees.
  const bytes = Buffer.from("stored bytes"), mediaId = crypto.randomUUID();
  const h = await harness(true, async () => ({ bytes, mime: "text/plain", filename: "note.txt", metadata: { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId, kind: "document", mime: "text/plain", filename: "note.txt", size: bytes.length, sha256: createHash("sha256").update("other bytes").digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } } }));
  await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  const send = { type: "send_media" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), mediaActionId: crypto.randomUUID(), mediaId, mediaKind: "document" as const, caption: "note" };
  const before = h.adapter.events().length;
  await expect(h.adapter.submit(send)).rejects.toThrow("openclaw_media_integrity");
  expect(h.adapter.events()).toHaveLength(before);
  expect(h.logs.some((e: any) => e.code === "openclaw_history_message_skipped")).toBe(false);
});

test("exec approval requires a positive Gateway acknowledgement", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.replies.set("exec.approval.resolve", { ok: false });
  h.gateway.event("exec.approval.requested", { id: "refused-ack", request: { sessionKey: "agent:main:main", command: "private command" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const p = h.deliveries.find(d => d.notify_class === "needs_input").event;
  const answer = { type: "answer_prompt" as const, channelId: p.channelId, conversationId: p.conversationId, answerId: crypto.randomUUID(), promptId: p.metadata.prompt.promptId, promptMessageId: p.messageId, optionId: "once" };
  await expect(h.adapter.submit(answer)).rejects.toThrow("openclaw_approval_not_applied");
  expect(h.deliveries.at(-1).event.metadata.prompt.state).toBe("response_window_closed");
  expect(h.logs).toContainEqual({ code: "openclaw_approval_resolve_failed", count: 1 });
});

test.each(["INVALID_REQUEST", "FORBIDDEN", "APPROVAL_NOT_FOUND", "UNAVAILABLE", "private-canary-code"])("approval refusal preserves only the fixed Gateway code: %s", async code => {
  const h = await harness(); await h.adapter.start();
  h.gateway.rejections.set("exec.approval.resolve", { code, retryable: false });
  h.gateway.event("exec.approval.requested", { id: "refused-rpc", request: { sessionKey: "agent:main:main", command: "private command" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const p = h.deliveries.find(d => d.notify_class === "needs_input").event;
  await expect(h.adapter.submit({ type: "answer_prompt", channelId: p.channelId, conversationId: p.conversationId, answerId: crypto.randomUUID(), promptId: p.metadata.prompt.promptId, promptMessageId: p.messageId, optionId: "once" })).rejects.toThrow("openclaw_rpc_rejected");
  expect(h.logs).toContainEqual({ code: "openclaw_approval_resolve_failed", count: 1 });
  expect(h.logs).toContainEqual({ code: code === "private-canary-code" ? "openclaw_rpc_other" : `openclaw_rpc_${code.toLowerCase()}`, count: 1 });
  expect(JSON.stringify(h.logs)).not.toContain("private-canary-code");
});

test("missing approval ACK is unknown, logged and never replayed", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.replies.set("exec.approval.resolve", {});
  h.gateway.event("exec.approval.requested", { id: "missing-ack", request: { sessionKey: "agent:main:main", command: "private command" }, expiresAtMs: Date.now() + 60000 });
  await until(() => h.deliveries.some(d => d.notify_class === "needs_input"));
  const p = h.deliveries.find(d => d.notify_class === "needs_input").event;
  const action = { type: "answer_prompt" as const, channelId: p.channelId, conversationId: p.conversationId, answerId: crypto.randomUUID(), promptId: p.metadata.prompt.promptId, promptMessageId: p.messageId, optionId: "once" };
  await expect(h.adapter.submit(action)).rejects.toThrow("openclaw_action_unknown");
  await expect(h.adapter.submit(action)).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_resolve_unknown", count: 1 });
});


test("history winning the terminal race clears working and a late final cannot reopen it", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "long", "delta", 1, { deltaText: "partial" });
  await until(() => h.transients.length > 0);
  h.gateway.history.set("agent:main:main", [{ role: "assistant", content: "rain ".repeat(1200), __openclaw: { id: "long-final", runId: "long" } }]);
  await h.adapter.refresh();
  expect(h.deliveries.at(-1).event.content).toBe("rain ".repeat(1200));
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  h.gateway.chat("agent:main:main", "long", "final", 2);
  await Bun.sleep(10); await h.adapter.idle();
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(h.logs).toContainEqual({ code: "openclaw_run_reconciled", count: 1 });
});

test("connector session keys do not trigger Gateway dashboard auto-titles", async () => {
  const h = await harness(); await h.adapter.start();
  const id = crypto.randomUUID();
  await h.adapter.create({ idempotencyKey: id });
  expect(h.gateway.requests.find(r => r.method === "sessions.create")!.params.key).toBe(`unbound:${id}`);
});

test("metadata waits past resolve ACK until the approval waiter settles", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.chat("agent:main:main", "pending", "status", 1);
  await answeredRepeat(h);
  await h.adapter.rename(c.conversationId, "private-title");
  await h.adapter.setModel(c.conversationId, "private-model");
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(0);
  h.gateway.chat("agent:main:main", "pending", "final", 2, { message: { content: "DONE" } });
  await until(() => h.gateway.requests.some(r => r.method === "sessions.patch"));
  await h.adapter.idle();
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch").at(-1)!.params).toMatchObject({ label: "private-title", model: "private-model" });
  expect(h.logs).toContainEqual({ code: "openclaw_metadata_deferred", count: 1 });
  expect(h.logs).toContainEqual({ code: "openclaw_metadata_flushed", count: 1 });
});

test("a placement refusal retries the exact idempotent send once", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.rejectionsOnce.set("chat.send", { code: "INVALID_REQUEST", retryable: false, message: "Error: Session fixture-id placement authority changed" });
  const action = { type: "send_text" as const, channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "private-text" };
  await h.adapter.submit(action);
  const sends = h.gateway.requests.filter(r => r.method === "chat.send");
  expect(sends).toHaveLength(2); expect(sends[1]!.params).toEqual(sends[0]!.params);
  await h.adapter.submit(action);
  expect(h.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(2);
  expect(h.logs).toContainEqual({ code: "openclaw_send_placement_retry", count: 1 });
});

test("an unknown Stop ACK keeps working and is not reported as a confirmed abort", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.chat("agent:main:main", "active", "status", 1);
  await until(() => h.transients.length > 0);
  h.gateway.replies.set("chat.abort", { ok: true });
  const stop = { type: "stop_run" as const, channelId: c.channelId, conversationId: c.conversationId, clientActionId: crypto.randomUUID() };
  await expect(h.adapter.submit(stop)).rejects.toMatchObject({ outcome: "unknown" });
  expect(h.transients.at(-1).type).toBe("transient_status");
  expect(h.logs).toContainEqual({ code: "openclaw_stop_unknown", count: 1 });
  expect(h.logs).toContainEqual({ code: "openclaw_action_unknown", count: 1 });
  await expect(h.adapter.submit(stop)).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "chat.abort")).toHaveLength(1);
});

test("old history cannot settle a newer approval or clear its working status", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "newer", "status", 1);
  await answeredRepeat(h);
  const c = h.adapter.conversations()[0]!;
  await h.adapter.rename(c.conversationId, "deferred");
  h.gateway.history.set("agent:main:main", [{ role: "assistant", content: "old", __openclaw: { id: "old-row", runId: "older" } }]);
  await h.adapter.refresh();
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(0);
  expect(h.transients.at(-1).type).toBe("transient_status");
});

test("a prompt before the first status settles on the live terminal", async () => {
  const h = await harness(); await h.adapter.start();
  await answeredRepeat(h);
  const c = h.adapter.conversations()[0]!;
  await h.adapter.rename(c.conversationId, "deferred");
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(0);
  h.gateway.chat("agent:main:main", "ack-raced", "final", 1, { message: { content: "DONE" } });
  await until(() => h.gateway.requests.some(r => r.method === "sessions.patch"));
  await h.adapter.idle();
  expect(h.logs).toContainEqual({ code: "openclaw_metadata_flushed", count: 1 });
});

test("session hint bursts coalesce history work without starving a terminal reply", async () => {
  const h = await harness(); await h.adapter.start();
  const before = h.gateway.requests.filter(r => r.method === "chat.history").length;
  for (let i = 0; i < 100; i++) h.gateway.event("sessions.changed", { reason: "fixture" });
  h.gateway.chat("agent:main:main", "burst", "delta", 1, { deltaText: "partial" });
  h.gateway.chat("agent:main:main", "burst", "final", 2, { deltaText: " complete" });
  await until(() => h.deliveries.some(d => d.event.content === "partial complete"));
  await h.adapter.idle();
  expect(h.gateway.requests.filter(r => r.method === "chat.history").length - before).toBeLessThanOrEqual(2);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(h.logs).toContainEqual({ code: "openclaw_import_coalesced", count: 1 });
});

test("regression: a newer metadata write consumes deferred edits across the approval barrier", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  requestRepeat(h, "metadata-barrier", repeatRequest, { expiresAtMs: Date.now() + 1000 });
  await until(() => cards(h).length === 1);
  await h.adapter.rename(c.conversationId, "A"); await h.adapter.setModel(c.conversationId, "model-A");
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(0);
  setSystemTime(new Date(Date.now() + 1001));
  await h.adapter.rename(c.conversationId, "B");
  await h.adapter.refresh();
  const patches = h.gateway.requests.filter(r => r.method === "sessions.patch");
  expect(patches.map(r => r.params.label)).toEqual(["B"]);
  expect(patches[0]!.params.model).toBe("model-A");
  expect(h.logs).toContainEqual({ code: "openclaw_metadata_flushed", count: 1 });
});

test("regression: a quiet ordinary approval expires durably without a resolve", async () => {
  const clock = fakeClock();
  const h = await harness(true, undefined, clock); await h.adapter.start();
  requestRepeat(h, "quiet-expiry", repeatRequest, { expiresAtMs: clock.now() + 250 });
  await until(() => cards(h).length === 1);
  const prompt = cards(h)[0]!;
  expect((prompt.metadata as any).prompt.state).toBe("open");
  await clock.advance(249, h.adapter);
  expect((h.adapter.events().at(-1)!.metadata as any).prompt.state).toBe("open");
  await clock.advance(1, h.adapter);
  const latest = h.adapter.events().filter(e => e.messageId === prompt.messageId).at(-1)!;
  expect((latest.metadata as any).prompt.state).toBe("response_window_closed");
  expect(resolves(h)).toHaveLength(0);
  expect(h.logs).toContainEqual({ code: "openclaw_approval_expired", count: 1 });
  await h.adapter.close();
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  expect((adapter.events().at(-1)!.metadata as any).prompt.state).toBe("response_window_closed");
});

for (const displayed of [false, true]) test(`regression: recovery releases a missed terminal run with unknown outcome (displayed=${displayed})`, async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "lost-terminal", displayed ? "delta" : "status", 1, displayed ? { deltaText: "partial" } : {});
  await until(() => h.adapter.updateBusy()); await h.adapter.idle();
  // No ownership evidence must leave the outcome and activity unknown.
  await h.adapter.refresh(); expect(h.adapter.updateBusy()).toBe(true);
  expect(h.logs).toContainEqual({ code: "openclaw_run_ownership_unknown", count: 1 });
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: ["lost-terminal"] }, inFlightRun: null });
  await h.adapter.refresh(); expect(h.adapter.updateBusy()).toBe(true);
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] }, inFlightRun: { runId: "lost-terminal" } });
  await h.adapter.refresh(); expect(h.adapter.updateBusy()).toBe(true);
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] }, inFlightRun: null });
  await h.gateway.drop(); await until(() => h.gateway.connections > 1 && h.client.connected); await h.adapter.idle();
  expect(h.adapter.updateBusy()).toBe(false);
  expect(h.deliveries.every(d => d.notify_class !== "final")).toBe(true);
  if (displayed) expect(h.deliveries.at(-1).event.metadata.interrupted).toBe(true);
  expect(h.logs).toContainEqual({ code: "openclaw_run_outcome_unknown", count: 1 });
  await h.adapter.close();
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: d => h.deliveries.push(d) });
  cleanup.push(() => adapter.close()); await adapter.start();
  expect(adapter.updateBusy()).toBe(false);
  h.gateway.chat("agent:main:main", "lost-terminal", "final", 2, { message: { content: "late confirmed final" } });
  await until(() => h.deliveries.some(d => d.notify_class === "final"));
  expect(h.deliveries.at(-1).event.content).toBe("late confirmed final");
});

test("regression: session hints use durable delta cursors and only the dirty session", async () => {
  const h = await harness(); h.gateway.sessions.push({ key: "other", sessionId: "other-generation" });
  const request = h.client.request.bind(h.client);
  let reset = false;
  h.client.request = async (method, params: any) => {
    if (method !== "chat.history") return request(method, params);
    h.gateway.requests.push({ method, params });
    if (params.cursor && reset) { reset = false; return { kind: "reset" }; }
    return { messages: params.cursor ? [] : [{ id: params.sessionKey, role: "user", content: "saved" }], hasMore: false, deltaCursor: `tail-${params.sessionKey}` };
  };
  await h.adapter.start();
  const before = h.gateway.requests.length;
  h.gateway.event("session.message", { sessionKey: "agent:main:main" });
  await until(() => h.gateway.requests.length > before); await h.adapter.idle();
  const histories = h.gateway.requests.slice(before).filter(r => r.method === "chat.history");
  expect(histories.map(r => r.params.sessionKey)).toEqual(["agent:main:main"]);
  expect(histories[0]!.params.cursor).toBe("tail-agent:main:main");
  expect(h.logs).toContainEqual({ code: "openclaw_history_delta_started", count: 1 });
  expect(h.logs).toContainEqual({ code: "openclaw_history_full_started", count: 1 });
  expect(h.logs).toContainEqual({ code: "openclaw_history_page_ok", count: 0 });
  expect(h.adapter.events()).toHaveLength(2);
  reset = true; const resetBefore = h.gateway.requests.length;
  await h.adapter.refresh();
  const recovery = h.gateway.requests.slice(resetBefore).filter(r => r.method === "chat.history" && r.params.sessionKey === "agent:main:main");
  expect(recovery.map(r => r.params.cursor ?? r.params.offset)).toEqual(["tail-agent:main:main", 0]);
  expect(h.logs).toContainEqual({ code: "openclaw_history_cursor_reset", count: 1 });
  await h.adapter.close();
  const client = new OpenClawClient(h.client.options), persisted: any[] = [];
  const rpc = client.request.bind(client);
  client.request = async (method, params) => { if (method === "chat.history") { persisted.push(params); return { messages: [], deltaCursor: "next-tail" }; } return rpc(method, params); };
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  expect(persisted.every(p => typeof p.cursor === "string")).toBe(true);
  expect(adapter.events()).toHaveLength(2);
});

test("regression: replay lookup reads a linear number of journal entries", async () => {
  const measurements: number[] = [];
  for (const count of [20, 40, 80]) {
    const h = await harness();
    // This regression measures journal lookup work, not atomic file publication.
    // Keep the real journal and replay code; persistence has separate tests.
    const store = (h.adapter as any).store;
    const save = spyOn(store, "write").mockImplementation((_json: string, onRename: () => void) => onRename());
    try {
      h.gateway.history.set("agent:main:main", Array.from({ length: count }, (_, n) => ({ id: String(n), role: "user", content: "row" })));
      await h.adapter.start();
      const state = store.value;
      let reads = 0;
      state.deliveries = new Proxy(state.deliveries, { get(target, key, receiver) { if (typeof key === "string" && /^\d+$/.test(key)) reads++; return Reflect.get(target, key, receiver); } });
      const latest = (h.adapter as any).latestMessages;
      const get = latest.get.bind(latest);
      let lookups = 0;
      const lookup = spyOn(latest, "get").mockImplementation((key: unknown) => { lookups++; return get(key); });
      try { await h.adapter.refresh(); } finally { lookup.mockRestore(); }
      measurements.push(reads + lookups);
      expect(lookups).toBe(count);
      expect(reads).toBeLessThan(count * 15);
      expect(h.adapter.events()).toHaveLength(count);
    } finally { save.mockRestore(); }
  }
  // Doubling N must double indexed reads, rather than quadrupling scans.
  expect(measurements[1]).toBe(measurements[0]! * 2);
  expect(measurements[2]).toBe(measurements[1]! * 2);
});

test("regression: metadata ACK clears only its revision and serializes the newer write", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!, calls: any[] = [];
  const request = h.client.request.bind(h.client);
  let release!: () => void;
  const wait = new Promise<void>(resolve => { release = resolve; });
  h.client.request = async (method, params) => {
    if (method !== "sessions.patch") return request(method, params);
    calls.push(params);
    if (calls.length === 1) await wait;
    return { applied: true };
  };
  const older = h.adapter.rename(c.conversationId, "older");
  await until(() => calls.length === 1);
  const newer = h.adapter.rename(c.conversationId, "newer");
  // Always join the two operations, including on the old implementation.
  const beforeAck = calls.length;
  release(); await Promise.all([older, newer]);
  expect(beforeAck).toBe(1);
  expect(calls.map(p => p.label)).toEqual(["older", "newer"]);
  expect(h.adapter.conversations()[0]!.title).toBe("newer");
  await h.adapter.refresh(); expect(calls).toHaveLength(2);
});

test("regression: startup settles saved run ownership without inventing an assistant reply", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat("agent:main:main", "offline-error", "status", 1);
  await until(() => h.adapter.updateBusy()); await h.adapter.idle(); await h.adapter.close();
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] }, inFlightRun: null });
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  expect(adapter.updateBusy()).toBe(false); expect(adapter.events()).toHaveLength(0);
  expect(h.logs).toContainEqual({ code: "openclaw_run_outcome_unknown", count: 1 });
});

test("regression: delta catch-up spans pages and a gap reconciles every session", async () => {
  const h = await harness(); h.gateway.sessions.push({ key: "other", sessionId: "other-generation" });
  const request = h.client.request.bind(h.client), reads: any[] = [];
  let catchup = false;
  h.client.request = async (method, params: any) => {
    if (method !== "chat.history") return request(method, params);
    reads.push(params);
    if (!catchup) return { messages: [], deltaCursor: `tail-${params.sessionKey}` };
    if (params.cursor === "tail-agent:main:main") return { messages: [{ id: "gap-1", role: "user", content: "first" }], hasMore: true, newerCursor: "next-page", deltaCursor: "tail-old" };
    if (params.cursor === "next-page") return { messages: [{ id: "gap-2", role: "user", content: "second" }], deltaCursor: "tail-new" };
    if (["tail-new", "other-new"].includes(params.cursor)) return { messages: [], deltaCursor: params.cursor };
    return { messages: [{ id: "other-row", role: "user", content: "other" }], deltaCursor: "other-new" };
  };
  await h.adapter.start(); reads.length = 0; catchup = true;
  h.gateway.event("connector.gap", {});
  await until(() => reads.length === 3); await h.adapter.idle();
  expect(reads.map(p => p.cursor)).toEqual(["tail-agent:main:main", "next-page", "tail-other"]);
  expect(h.adapter.events().map(e => e.content)).toEqual(["first", "second", "other"]);
  reads.length = 0;
  await h.gateway.drop(); await until(() => h.gateway.connections > 1 && h.client.connected); await h.adapter.idle();
  expect(reads.map(p => p.cursor)).toEqual(["tail-new", "other-new"]);
});

for (const malformed of ["ownership", "cursor"] as const) test(`regression: malformed ${malformed} preserves cursor and logs the failure`, async () => {
  const h = await harness(), request = h.client.request.bind(h.client);
  let bad = false;
  h.client.request = async (method, params: any) => {
    if (method !== "chat.history") return request(method, params);
    if (!bad) return { messages: [], deltaCursor: "safe-tail" };
    return malformed === "ownership"
      ? { messages: [], deltaCursor: "unsafe-tail", sessionInfo: { activeRunIds: [12] } }
      : { messages: [], deltaCursor: "unsafe-tail", hasMore: true, newerCursor: params.cursor };
  };
  await h.adapter.start(); bad = true;
  await h.adapter.refresh();
  const route = Object.values((h.adapter as any).store.value.routes)[0] as any;
  expect(route.historyCursor).toBe("safe-tail");
  expect(h.logs).toContainEqual({ code: "openclaw_recovery_failed", count: 1 });
  expect(h.logs).toContainEqual({ code: malformed === "ownership" ? "openclaw_invalid_run_ownership" : "openclaw_invalid_history_page", count: 1 });
});

test("regression: a hint during startup cannot race the history cursor commit", async () => {
  const h = await harness(), request = h.client.request.bind(h.client), reads: any[] = [];
  let release!: () => void;
  const wait = new Promise<void>(resolve => { release = resolve; });
  h.client.request = async (method, params) => {
    if (method !== "chat.history") return request(method, params);
    reads.push(params);
    const call = reads.length;
    if (call === 1) await wait;
    return { messages: [], deltaCursor: `tail-${call}` };
  };
  const starting = h.adapter.start();
  await until(() => reads.length === 1);
  h.gateway.event("session.message", { sessionKey: "agent:main:main" });
  await Bun.sleep(20);
  const beforeCommit = reads.length;
  release(); await starting; await h.adapter.idle();
  expect(beforeCommit).toBe(1);
  expect(reads.map(p => p.cursor ?? p.offset)).toEqual([0, "tail-1"]);
});

test("recovery imports pending approvals before releasing deferred metadata", async () => {
  const h = await harness(); await h.adapter.start();
  requestRepeat(h, "old-barrier", repeatRequest, { expiresAtMs: Date.now() + 1000 });
  await until(() => cards(h).length === 1);
  await h.adapter.rename(h.adapter.conversations()[0]!.conversationId, "pending-title");
  setSystemTime(new Date(Date.now() + 1001));
  h.gateway.approvals.push({ id: "new-barrier", request: repeatRequest, expiresAtMs: Date.now() + 60000 });
  await h.adapter.refresh();
  expect(cards(h)).toHaveLength(2);
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(0);
});


test("default approval clock schedules and cancels a real unreferenced timer", async () => {
  const h = await harness(); await h.adapter.start();
  const now = spyOn(Date, "now").mockReturnValue(1700000000000);
  const schedule = spyOn(globalThis, "setTimeout");
  const cancel = spyOn(globalThis, "clearTimeout");
  try {
    requestRepeat(h, "default-timer", repeatRequest, { expiresAtMs: 1700000120000 });
    await until(() => cards(h).length === 1); await h.adapter.idle();
    const call = schedule.mock.calls.findIndex(args => args[1] === 120000);
    expect(now).toHaveBeenCalled();
    expect(call).toBeGreaterThanOrEqual(0);
    const handle = schedule.mock.results[call]!.value as ReturnType<typeof setTimeout>;
    expect(handle.hasRef()).toBe(false);
    await h.adapter.close();
    expect(cancel).toHaveBeenCalledWith(handle);
  } finally { now.mockRestore(); schedule.mockRestore(); cancel.mockRestore(); }
});
