// SPDX-License-Identifier: MIT
import { expect, setSystemTime, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { OpenClawAdapter, OpenClawClient } from "../../src/openclaw/index";
import { OpenClawError } from "../../src/openclaw/protocol";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { cleanup, denialRowId, denialRows, fakeClock, harness, sameCardBodies, until, type Harness } from "./harness";

/** When OpenClaw reports that an approval request failed, the card keeps the
 * body the person saw and closes, and the Gateway's own denial reason is one
 * plain row under it. The app refuses a card edit that changes its body. */
const MAIN = "agent:main:main";
const count = (h: Harness, code: string) => h.logs.filter((e: any) => e.code === code).length;
const cards = (h: Harness) => h.adapter.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt");
const latestOf = (events: readonly any[], id: string) => events.filter(e => e.messageId === id).at(-1) as any;
const resolves = (h: Harness) => h.gateway.requests.filter(r => r.method === "exec.approval.resolve");
const answer = (prompt: any, optionId: string) => ({ type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, optionId });
const reasonFor = (id: string, rest: string) => `Exec denied (gateway id=${id}, approval-request-failed): ${rest}`;
const failure = (toolCallId: string, text: string) => ({ role: "toolResult", toolName: "exec", toolCallId, isError: true, content: [{ type: "text", text }] });
const restart = async (h: Harness) => {
  await h.adapter.close();
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
  cleanup.push(() => adapter.close()); await adapter.start();
  return adapter;
};
async function failedCard(h: Harness, id: string, command: string, reason: string) {
  h.gateway.event("exec.approval.requested", { id, request: { sessionKey: MAIN, command, toolCallId: `call-${id}` }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).some(e => e.content === command));
  const card = cards(h).find(e => e.content === command)!;
  h.gateway.history.set(MAIN, [failure(`call-${id}`, reason)]);
  await h.adapter.refresh();
  return card as any;
}

test("an unanswered card the Gateway fails closes with no buttons, keeps its command and shows the denial row; an answer is refused", async () => {
  const h = await harness(); await h.adapter.start();
  const reason = reasonFor("unanswered", "approval request failed"), command = "echo private-unanswered";
  const card = await failedCard(h, "unanswered", command, reason);
  const edited = latestOf(h.adapter.events(), card.messageId);
  expect(edited.type).toBe("message_edited");
  expect(edited.content).toBe(command);
  // Only an open card has live buttons in the app.
  expect(edited.metadata.prompt).toMatchObject({ body: command, state: "response_window_closed", selectedOptionId: null });
  const rows = denialRows(h.adapter.events(), "unanswered");
  expect(rows.map(e => [e.type, e.direction, e.content, (e as any).metadata])).toEqual([["message_created", "hermes_to_app", reason, { version: 2, contentKind: "text", textFormat: "plain" }]]);
  expect(isV3Contract("DurableEvent", rows[0])).toBe(true);
  expect(h.deliveries.filter(d => d.event.messageId === rows[0]!.messageId).map(d => d.notify_class)).toEqual(["silent"]);
  for (const option of ["once", "deny"]) await expect(h.adapter.submit(answer(card, option))).rejects.toThrow("openclaw_prompt_closed");
  expect(resolves(h)).toHaveLength(0);
  expect(denialRows(h.adapter.events(), "unanswered")).toHaveLength(1);
  sameCardBodies(h.adapter.events());
  expect(JSON.stringify(h.logs)).not.toContain("private-unanswered");
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
});

test("the denial row is shown once across a refresh, a refused Deny, a refused tap and a restart", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.rejections.set("exec.approval.resolve", { code: "FORBIDDEN", retryable: false });
  h.gateway.event("exec.approval.requested", { id: "twice", request: { sessionKey: MAIN, command: "echo twice", toolCallId: "call-twice" }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  const card = cards(h)[0] as any;
  // A refused Deny closes the card first; the Gateway's failure then arrives.
  await expect(h.adapter.submit(answer(card, "deny"))).rejects.toThrow("openclaw_rpc_rejected");
  const reason = reasonFor("twice", "approval request failed");
  h.gateway.history.set(MAIN, [failure("call-twice", reason)]);
  await h.adapter.refresh(); await h.adapter.refresh();
  expect(denialRows(h.adapter.events(), "twice").map(e => e.content)).toEqual([reason]);
  // A later tap is refused and closes the card again (adapter.ts showApprovalDenial, second call).
  await expect(h.adapter.submit(answer(card, "deny"))).rejects.toThrow("openclaw_prompt_closed");
  await expect(h.adapter.submit(answer(card, "once"))).rejects.toThrow("openclaw_prompt_closed");
  expect(denialRows(h.adapter.events(), "twice")).toHaveLength(1);
  expect(latestOf(h.adapter.events(), card.messageId).metadata.prompt).toMatchObject({ body: "echo twice", state: "response_window_closed", selectedOptionId: "deny" });
  const adapter = await restart(h);
  await adapter.refresh();
  await expect(adapter.submit(answer(card, "once"))).rejects.toThrow("openclaw_prompt_closed");
  expect(denialRows(adapter.events(), "twice")).toHaveLength(1);
  expect(resolves(h)).toHaveLength(1);
  sameCardBodies(adapter.events());
});

test("a denial reason over the row limit is shortened with an ellipsis, the card closes and no event fails", async () => {
  const h = await harness(); await h.adapter.start();
  const long = reasonFor("long-reason", "d".repeat(20000));
  const card = await failedCard(h, "long-reason", "echo long", long);
  const emoji = reasonFor("emoji-reason", "😀".repeat(20000));
  const second = await failedCard(h, "emoji-reason", "echo emoji", emoji);
  for (const [id, reason, shown] of [["long-reason", long, long.slice(0, 9999)], ["emoji-reason", emoji, emoji.slice(0, 9998)]] as const) {
    const [row] = denialRows(h.adapter.events(), id) as any[];
    expect(row.content).toBe(`${shown}…`);
    expect(reason.startsWith(shown)).toBe(true);
    expect(row.content.length).toBeLessThanOrEqual(10000);
    expect(isV3Contract("DurableEvent", row)).toBe(true);
  }
  for (const [c, command] of [[card, "echo long"], [second, "echo emoji"]] as const) expect(latestOf(h.adapter.events(), c.messageId).metadata.prompt).toMatchObject({ body: command, state: "response_window_closed" });
  expect(count(h, "openclaw_approval_denial_shortened")).toBe(2);
  expect(count(h, "openclaw_approval_denial_unrepresentable")).toBe(0);
  for (const code of ["openclaw_recovery_failed", "openclaw_history_message_skipped", "openclaw_app_event_unrepresentable"]) expect(count(h, code)).toBe(0);
  expect(h.adapter.events().every(e => isV3Contract("DurableEvent", e))).toBe(true);
  expect(JSON.stringify(h.logs)).not.toContain("dddd");
  sameCardBodies(h.adapter.events());
});

test("a lone surrogate in the denial text becomes U+FFFD, so the row is still valid", async () => {
  const h = await harness(); await h.adapter.start();
  const lone = String.fromCharCode(0xd83d);
  await failedCard(h, "lone", "echo lone", reasonFor("lone", `bad ${lone} byte`));
  const [row] = denialRows(h.adapter.events(), "lone") as any[];
  expect(row.content).toBe(reasonFor("lone", `bad ${String.fromCharCode(0xfffd)} byte`));
  expect(isV3Contract("DurableEvent", row)).toBe(true);
  expect(count(h, "openclaw_approval_denial_shortened")).toBe(0);
});

test("a chat deleted before its repeat window ends gets no denial row", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "gone", request: { sessionKey: MAIN, command: "echo gone", toolCallId: "call-gone" }, expiresAtMs: Date.now() + 120000 });
  await until(() => cards(h).length === 1);
  await h.adapter.submit(answer(cards(h)[0], "once"));
  h.gateway.history.set(MAIN, [failure("call-gone", reasonFor("gone", "approval request failed"))]);
  await h.adapter.refresh();
  const before = h.adapter.events().length;
  h.adapter.hide(cards(h)[0]!.conversationId);
  setSystemTime(new Date(Date.now() + 60001));
  await h.adapter.refresh();
  expect(count(h, "openclaw_approval_repeat_absent")).toBe(1);
  expect(denialRows(h.adapter.events(), "gone")).toHaveLength(0);
  expect(h.adapter.events()).toHaveLength(before);
});

test("a card from a 0.3.11 connector whose saved edit already holds the denial keeps that body after a restart and gets no row", async () => {
  // Connectors 0.2.19-0.3.11 put the Gateway's denial into the card body. The
  // app refused that edit and still shows the command; this fix does not heal it.
  const h = await harness(); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "old-card", request: { sessionKey: MAIN, command: "echo old", toolCallId: "call-old" }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  const card = cards(h)[0] as any;
  await h.adapter.close();
  const path = join(h.dataDir, "openclaw-state.json"), state = JSON.parse(readFileSync(path, "utf8"));
  const reason = reasonFor("old-card", "approval request failed");
  const saved = Object.values(state.approvals).find((a: any) => a.id === "old-card") as any;
  Object.assign(saved, { state: "response_window_closed", executionFailure: "approval-request-failed", failureEvidence: { observedAt: Date.now(), body: reason } });
  const created = state.deliveries.filter((d: any) => d.event.messageId === card.messageId).at(-1);
  const edit = structuredClone(created);
  Object.assign(edit.event, { eventId: crypto.randomUUID(), sequence: state.deliveries.length + 1, type: "message_edited", content: reason });
  Object.assign(edit.event.metadata.prompt, { body: reason, state: "response_window_closed" });
  Object.assign(edit, { notify_class: "silent", preview: null });
  state.deliveries.push(edit);
  writeFileSync(path, JSON.stringify(state));
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
  cleanup.push(() => adapter.close()); await adapter.start();
  const before = adapter.events().length;
  // A refused tap is the next edit (adapter.ts execute catch -> showApprovalDenial).
  await expect(adapter.submit(answer(card, "once"))).rejects.toThrow("openclaw_prompt_closed");
  const events = adapter.events();
  expect(events).toHaveLength(before + 1);
  // The next edit keeps the saved body: either body is refused by the app for
  // such a card (its E2E review version was re-randomized), so it stays as it is.
  expect(events.at(-1)).toMatchObject({ messageId: card.messageId, type: "message_edited", content: reason });
  expect((events.at(-1) as any).metadata.prompt).toMatchObject({ body: reason, state: "response_window_closed" });
  expect(denialRows(events, "old-card")).toHaveLength(0);
  await adapter.refresh();
  expect(denialRows(adapter.events(), "old-card")).toHaveLength(0);
});

test("a hidden held repeat whose request fails while held gets no denial row, and its release shows the card closed", async () => {
  // Pin: B is held behind A's repeat window, so the person never saw B's card.
  const clock = fakeClock();
  const h = await harness(true, undefined, clock); await h.adapter.start();
  const request = { sessionKey: MAIN, agentId: "main", command: "echo held", cwd: "/held", host: "gateway", security: "allowlist", ask: "always" };
  h.gateway.event("exec.approval.requested", { id: "held-a", request: { ...request, toolCallId: "call-a" }, expiresAtMs: clock.now() + 120000 });
  await until(() => cards(h).length === 1);
  await h.adapter.submit(answer(cards(h)[0], "once"));
  h.gateway.event("exec.approval.resolved", { id: "held-a", decision: "allow-once" });
  await Bun.sleep(5); await h.adapter.idle();
  // A's own failure has not been seen yet, so B is held as a possible repeat.
  h.gateway.event("exec.approval.requested", { id: "held-b", request: { ...request, toolCallId: "call-b" }, expiresAtMs: clock.now() + 120000 });
  await until(() => h.logs.some((e: any) => e.code === "openclaw_approval_repeat_held")); await h.adapter.idle();
  expect(cards(h)).toHaveLength(1);
  h.gateway.history.set(MAIN, [failure("call-b", reasonFor("held-b", "approval request failed"))]);
  await h.adapter.refresh();
  // The failure closes B while it is hidden, and the next repeat pass
  // (releaseRepeat) shows B's card, already closed.
  expect(h.logs).toContainEqual({ code: "openclaw_approval_repeat_released", count: 1 });
  expect(cards(h)).toHaveLength(2);
  const shown = latestOf(h.adapter.events(), cards(h)[1]!.messageId);
  expect(shown.metadata.prompt).toMatchObject({ body: "echo held", state: "response_window_closed" });
  expect(denialRows(h.adapter.events(), "held-b")).toHaveLength(0);
}, 15000);

test("a denial row the contract refuses is recorded once, logged once and never retried after a restart", async () => {
  const h = await harness(); await h.adapter.start();
  const rowId = denialRowId("refused");
  const emit = (h.adapter as any).emit.bind(h.adapter);
  // No text can fail the row rule (a lone surrogate is repaired), so the
  // refusal is stubbed at the adapter's own event check.
  (h.adapter as any).emit = (route: unknown, id: string, ...rest: unknown[]) => {
    if (id === rowId) throw new OpenClawError("openclaw_app_event_unrepresentable");
    return emit(route, id, ...rest);
  };
  const card = await failedCard(h, "refused", "echo refused", reasonFor("refused", "approval request failed"));
  expect(denialRows(h.adapter.events(), "refused")).toHaveLength(0);
  expect(count(h, "openclaw_approval_denial_unrepresentable")).toBe(1);
  expect(latestOf(h.adapter.events(), card.messageId).metadata.prompt).toMatchObject({ body: "echo refused", state: "response_window_closed" });
  await h.adapter.refresh(); await h.adapter.refresh();
  expect(count(h, "openclaw_approval_denial_unrepresentable")).toBe(1);
  await h.adapter.close();
  const saved = Object.values(JSON.parse(readFileSync(join(h.dataDir, "openclaw-state.json"), "utf8")).approvals).find((a: any) => a.id === "refused") as any;
  expect(saved.denialRefused).toBe(true);
  const adapter = await restart(h);
  await adapter.refresh(); await adapter.refresh();
  expect(denialRows(adapter.events(), "refused")).toHaveLength(0);
  expect(count(h, "openclaw_approval_denial_unrepresentable")).toBe(1);
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
});
