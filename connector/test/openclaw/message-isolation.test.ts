// SPDX-License-Identifier: MIT
import { expect, setSystemTime, test } from "bun:test";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { OpenClawAdapter, OpenClawClient } from "../../src/openclaw/index";
import type { IncomingMedia } from "../../src/openclaw/adapter";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { cleanup, denialRows, fakeClock, harness, sameCardBodies, until, type Harness } from "./harness";

/** One message the app cannot represent never blocks anything else. Long text
 * stays frozen at its last representable snapshot until a split lands. */
const H = 10000, MAIN = "agent:main:main", SECOND = "agent:main:second";
const count = (h: Harness, code: string) => h.logs.filter((e: any) => e.code === code).length;
const saved = (h: Harness) => JSON.parse(readFileSync(join(h.dataDir, "openclaw-state.json"), "utf8"));
const cards = (h: Harness) => h.adapter.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt");
const latest = (h: Harness, id: string) => h.adapter.events().filter(e => e.messageId === id).at(-1) as any;
const resolves = (h: Harness) => h.gateway.requests.filter(r => r.method === "exec.approval.resolve");
const patches = (h: Harness) => h.gateway.requests.filter(r => r.method === "sessions.patch");
const answer = (prompt: any, optionId: string) => ({ type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, optionId });
const stop = (h: Harness) => { const c = h.adapter.conversations()[0]!; return { type: "stop_run" as const, channelId: c.channelId, conversationId: c.conversationId, clientActionId: crypto.randomUUID() }; };
/** The closed card's body (design look §a), spelled out independently of the
 * adapter. Counts are code points; `shown` is the expected preview. */
const HEAD = "This request is too long to answer here. Answer it in OpenClaw.";
const TAIL = "You can't answer this here. Answer it in OpenClaw.\nIt waits there until it is answered or expires.";
const closedBody = (shown: string, hidden: number) => hidden > 0
  ? `${HEAD}\n\n${shown}…\n\n${hidden.toLocaleString("en-US")} more characters are not shown.\n${TAIL}` : `${HEAD}\n\n${shown}\n\n${TAIL}`;
/** For commands whose graphemes are single code points: a 1,000 code point preview. */
const oversizedCard = (command: string) => {
  const points = Array.from(command);
  return closedBody(points.slice(0, 1000).join(""), points.length - 1000);
};
const fits = (body: string) => Array.from(body).length <= 4096 && body.length <= 10000 && isV3Contract("PromptSnapshot", { version: 1, body, promptId: "abcdef.12345678", kind: "approval", options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }], state: "response_window_closed", ownerEvidence: "matching", selectedOptionId: null });
const route = (h: Harness) => Object.values((h.adapter as any).store.value.routes)[0] as any;
const approvalState = (h: Harness, id: string) => Object.values((h.adapter as any).store.value.approvals).find((a: any) => a.id === id) as any;
/** Every answer to a card that never showed its whole request is refused, with no RPC. */
async function refusesEveryAnswer(h: Harness, card: any) {
  for (const option of ["once", "deny"]) await expect(h.adapter.submit(answer(card, option))).rejects.toThrow("openclaw_prompt_closed");
  expect(resolves(h)).toHaveLength(0);
}
function media(seen: IncomingMedia[] = []) {
  const bytes = Buffer.from("media bytes");
  return async (input: IncomingMedia) => {
    seen.push(input);
    return { version: 3 as const, contentKind: "media" as const, textFormat: "plain" as const, media: { mediaId: crypto.randomUUID(), kind: input.kind, mime: input.mime, filename: input.filename, size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" as const } };
  };
}
const IMAGE = { type: "image", mimeType: "image/png", data: "YQ==" };
/** Events are serialized; an unknown event is a content-free, state-free marker. */
async function drain(h: Harness) {
  const seen = count(h, "openclaw_unknown_event");
  h.gateway.event("fixture.drain", {});
  await until(() => count(h, "openclaw_unknown_event") > seen);
  await h.adapter.idle();
}
async function overCapRun(h: Harness, runId: string) {
  h.gateway.chat(MAIN, runId, "delta", 1, { deltaText: "a".repeat(6000) });
  h.gateway.chat(MAIN, runId, "delta", 2, { deltaText: "b".repeat(6000) });
  await drain(h);
  expect(h.adapter.updateBusy()).toBe(true);
}

test("band ≤H: a live answer of exactly 10,000 units finishes as one notified bubble", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat(MAIN, "at-cap", "delta", 1, { deltaText: "a".repeat(5000) });
  h.gateway.chat(MAIN, "at-cap", "final", 2, { deltaText: "b".repeat(5000) });
  await drain(h);
  const final = h.deliveries.find(d => d.notify_class === "final");
  expect(final.event.content).toHaveLength(H);
  expect(count(h, "openclaw_message_unrepresentable")).toBe(0);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
});

test("band over-cap stream: the bubble freezes at its last representable text, and the run still ends", async () => {
  const seen: IncomingMedia[] = [];
  const h = await harness(true, undefined, undefined, { saveMedia: media(seen) }); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  h.gateway.chat(MAIN, "long", "status", 1);
  await until(() => h.adapter.updateBusy());
  h.gateway.event("exec.approval.requested", { id: "during-long", request: { sessionKey: MAIN, command: "echo fixture" }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  await h.adapter.rename(c.conversationId, "after-long");
  expect(patches(h)).toHaveLength(0);
  h.gateway.chat(MAIN, "long", "delta", 2, { deltaText: "a".repeat(6000) });
  h.gateway.chat(MAIN, "long", "delta", 3, { deltaText: "b".repeat(6000) });
  h.gateway.chat(MAIN, "long", "delta", 4, { deltaText: "c" });
  h.gateway.chat(MAIN, "long", "final", 5, { message: { content: [{ type: "text", text: `${"a".repeat(6000)}${"b".repeat(6000)}c` }, IMAGE] } });
  await drain(h);
  const text = h.adapter.events().filter(e => e.metadata.contentKind === "text");
  expect(text.at(-1)!.content).toBe("a".repeat(6000));
  // Recorded limit until the split lands: the cut final carries no push.
  expect(h.deliveries.some(d => d.notify_class === "final")).toBe(false);
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
  expect(count(h, "openclaw_message_unrepresentable")).toBe(1);
  expect(h.logs).toContainEqual({ code: "openclaw_app_event_unrepresentable", count: 1 });
  // "Working" stays up past the cap and clears only when the run really ends.
  expect(h.transients.filter(t => t.type === "transient_status")).toHaveLength(4);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(seen).toHaveLength(1);
  expect(h.adapter.events().at(-1)!.metadata.contentKind).toBe("media");
  expect(patches(h).at(-1)?.params.label).toBe("after-long");
  expect(h.adapter.updateBusy()).toBe(false);
  expect(Object.values(saved(h).runs).every((run: any) => run.terminal)).toBe(true);
  expect(h.deliveries.every(d => isV3Contract("DurableEvent", d.event))).toBe(true);
});

test("band H+1: a first snapshot of 10,001 units ends its run without any row", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat(MAIN, "over", "final", 1, { deltaText: "a".repeat(H + 1) });
  await drain(h);
  expect(h.adapter.events()).toHaveLength(0);
  expect(h.transients.at(-1)?.type).toBe("transient_status_clear");
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
  expect(count(h, "openclaw_message_unrepresentable")).toBe(1);
  expect(h.adapter.updateBusy()).toBe(false);
});

test("band over-cap history row: a missed final no longer blocks approvals, later sessions or auto-update", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.deltaCursors.set(MAIN, "tail-main"); h.gateway.deltaCursors.set(SECOND, "tail-second");
  await overCapRun(h, "missed");
  // The Gateway drops before the final: only history can finish this run.
  h.gateway.history.set(MAIN, [{ role: "assistant", content: `${"a".repeat(6000)}${"b".repeat(6000)}`, __openclaw: { id: "missed-row", runId: "missed" } }]);
  // Inserted after the bad route, so it only imports if recovery continues.
  h.gateway.sessions.push({ key: SECOND, agentId: "main", sessionId: "generation-2", label: "Second" });
  h.gateway.history.set(SECOND, [{ id: "second-row", role: "user", content: "second session" }]);
  h.gateway.approvals.push({ id: "offline", request: { sessionKey: MAIN, command: "offline command" }, expiresAtMs: Date.now() + 60000 });
  const imports = count(h, "openclaw_import_ok");
  await h.gateway.drop(); await until(() => h.gateway.connections > 1 && h.client.connected); await h.adapter.idle();
  expect(count(h, "openclaw_import_ok")).toBe(imports + 1);
  expect(cards(h).map(e => e.content)).toEqual(["offline command"]);
  expect(h.deliveries.some(d => d.notify_class === "needs_input")).toBe(true);
  expect(h.adapter.events().some(e => e.content === "second session")).toBe(true);
  expect((Object.values(saved(h).routes) as any[]).map(r => [r.session.key, r.historyCursor])).toEqual([[MAIN, "tail-main"], [SECOND, "tail-second"]]);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(count(h, "openclaw_history_message_skipped")).toBe(1);
  expect(count(h, "openclaw_run_reconciled")).toBe(1);
  expect(h.adapter.events().filter(e => e.direction === "hermes_to_app" && e.metadata.contentKind === "text").map(e => e.content)).toEqual(["a".repeat(6000)]);
});

for (const role of ["assistant", "user"] as const) test(`band over-cap ${role} row: first import skips it; start, later rows and the cursor proceed`, async () => {
  const h = await harness();
  h.gateway.deltaCursors.set(MAIN, "tail-first");
  h.gateway.history.set(MAIN, [{ id: `long-${role}`, role, content: "x".repeat(12000) }, { id: "later", role: "user", content: "later row" }]);
  await h.adapter.start();
  expect(h.adapter.events().map(e => e.content)).toEqual(["later row"]);
  expect(count(h, "openclaw_history_message_skipped")).toBe(1);
  expect(h.logs).toContainEqual({ code: "openclaw_app_event_unrepresentable", count: 1 });
  expect((Object.values(saved(h).routes)[0] as any).historyCursor).toBe("tail-first");
  expect(count(h, "openclaw_import_failed")).toBe(0);
});

test("ownership close of an over-cap run settles it and recovery finishes", async () => {
  const h = await harness(); await h.adapter.start();
  await overCapRun(h, "owned");
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] }, inFlightRun: null });
  const imports = count(h, "openclaw_import_ok"), failures = count(h, "openclaw_recovery_failed");
  await h.adapter.refresh();
  expect(count(h, "openclaw_import_ok")).toBe(imports + 1);
  expect(count(h, "openclaw_recovery_failed")).toBe(failures);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(count(h, "openclaw_run_outcome_unknown")).toBe(1);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  // No "Interrupted" marker on a cut answer: the bubble stays as it froze.
  const rows = h.adapter.events().filter(e => e.direction === "hermes_to_app");
  expect(rows.map(e => e.content)).toEqual(["a".repeat(6000)]);
  expect(rows[0]!.metadata).toEqual({ version: 2, contentKind: "text", textFormat: "markdown" });
});

test("Stop on an over-cap run succeeds and releases it", async () => {
  const h = await harness(); await h.adapter.start();
  await overCapRun(h, "stopped");
  const result = await h.adapter.submit(stop(h));
  expect(result.status).toBe(202);
  expect(count(h, "openclaw_stop_ok")).toBe(1);
  expect(count(h, "openclaw_stop_failed")).toBe(0);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(count(h, "openclaw_message_unrepresentable")).toBe(1);
  expect(h.adapter.events().map(e => e.content)).toEqual(["a".repeat(6000)]);
});

test("band empty: Stop before the first token leaves no empty row and settles the run", async () => {
  const h = await harness(); await h.adapter.start();
  const c = h.adapter.conversations()[0]!;
  await h.adapter.submit({ type: "send_text", channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "question" });
  expect(h.adapter.updateBusy()).toBe(true);
  expect((await h.adapter.submit(stop(h))).status).toBe(202);
  expect(h.adapter.events().map(e => [e.direction, e.content])).toEqual([["app_to_hermes", "question"]]);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(count(h, "openclaw_empty_text_skipped")).toBe(1);
  expect(count(h, "openclaw_stop_ok")).toBe(1);
});

test("band empty: a media-only live final adds its attachment without an empty text row", async () => {
  const h = await harness(true, undefined, undefined, { saveMedia: media() }); await h.adapter.start();
  h.gateway.chat(MAIN, "media-only", "final", 1, { message: { content: [IMAGE] } });
  await drain(h);
  expect(h.adapter.events().map(e => e.metadata.contentKind)).toEqual(["media"]);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(h.adapter.updateBusy()).toBe(false);
  expect(count(h, "openclaw_empty_text_skipped")).toBe(1);
});

test("band empty: a media-only history row adds its attachment once, without an empty text row", async () => {
  const h = await harness(true, undefined, undefined, { saveMedia: media() });
  h.gateway.history.set(MAIN, [{ role: "assistant", content: [IMAGE], __openclaw: { id: "media-row", runId: "media-run" } }]);
  await h.adapter.start(); await h.adapter.refresh();
  expect(h.adapter.events().map(e => e.metadata.contentKind)).toEqual(["media"]);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(count(h, "openclaw_run_reconciled")).toBe(1);
});

test("band empty: a replace to empty text keeps the last shown text and still ends the run", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat(MAIN, "emptied", "delta", 1, { deltaText: "draft" });
  h.gateway.chat(MAIN, "emptied", "delta", 2, { deltaText: "", replace: true });
  h.gateway.chat(MAIN, "emptied", "final", 3);
  await drain(h);
  expect(h.adapter.events().map(e => e.content)).toEqual(["draft"]);
  expect(h.transients.at(-1).type).toBe("transient_status_clear");
  expect(h.adapter.updateBusy()).toBe(false);
  expect(count(h, "openclaw_empty_text_skipped")).toBe(2);
});

for (const length of [200, 201]) test(`band id ${length <= 200 ? "≤200" : ">200"}: a ${length}-character idempotency key still shows the row in full`, async () => {
  const h = await harness(), key = "k".repeat(length);
  h.gateway.history.set(MAIN, [
    { role: "user", content: "from OpenClaw UI", __openclaw: { id: "remote-user", idempotencyKey: `${key}:user` } },
    { id: "later", role: "user", content: "later row" },
  ]);
  await h.adapter.start();
  const [row, later] = h.adapter.events();
  expect(row!.content).toBe("from OpenClaw UI");
  if (length <= 200) expect(row!.messageId).toBe(key);
  else expect(row!.messageId).toMatch(/^oc-[0-9a-f]{64}$/);
  expect(later!.content).toBe("later row");
  expect(count(h, "openclaw_history_message_skipped")).toBe(0);
});

test("band prompt ≤4,096: a command of exactly 4,096 characters is shown in full and answerable", async () => {
  const h = await harness(); await h.adapter.start();
  const command = "c".repeat(4096);
  h.gateway.event("exec.approval.requested", { id: "at-cap", request: { sessionKey: MAIN, command }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  const card = cards(h)[0] as any;
  expect(card.content).toBe(command);
  expect(card.metadata.prompt.state).toBe("open");
  expect(card.metadata.prompt.options.map((o: any) => o.id)).toEqual(["once", "deny"]);
  await h.adapter.submit(answer(card, "deny"));
  expect(resolves(h).map(r => r.params.decision)).toEqual(["deny"]);
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(0);
});

test("band prompt >4,096: an oversized command gets a closed card with its start, and the next approval still shows", async () => {
  const h = await harness(), big = "c".repeat(5000);
  h.gateway.approvals.push(
    { id: "big", request: { sessionKey: MAIN, command: big }, expiresAtMs: Date.now() + 60000 },
    { id: "small", request: { sessionKey: MAIN, command: "echo small" }, expiresAtMs: Date.now() + 60000 },
  );
  // The first recovery that sees the approval used to fail here.
  await h.adapter.start();
  const [bigCard, smallCard] = cards(h) as any[];
  expect(bigCard.content).toBe(oversizedCard(big));
  expect(Array.from(bigCard.content as string).length).toBeLessThanOrEqual(4096);
  // Nothing unseen can be approved: the card is closed on the phone.
  expect(bigCard.metadata.prompt.state).toBe("response_window_closed");
  expect(bigCard.metadata.prompt.selectedOptionId).toBeNull();
  expect(h.deliveries.find(d => d.event.messageId === bigCard.messageId).notify_class).toBe("needs_input");
  for (const option of ["once", "deny"]) await expect(h.adapter.submit(answer(bigCard, option))).rejects.toThrow("openclaw_prompt_closed");
  expect(resolves(h)).toHaveLength(0);
  expect(smallCard.content).toBe("echo small");
  expect(smallCard.metadata.prompt.state).toBe("open");
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(1);
  // Expiry edits the card again without throwing.
  setSystemTime(new Date(Date.now() + 60001));
  await h.adapter.refresh();
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
  expect(count(h, "openclaw_approval_expired")).toBe(2);
  expect(latest(h, bigCard.messageId).type).toBe("message_edited");
  expect(latest(h, bigCard.messageId).content).toBe(oversizedCard(big));
  expect(latest(h, smallCard.messageId).metadata.prompt.state).toBe("response_window_closed");
  await refusesEveryAnswer(h, latest(h, bigCard.messageId));
  expect(JSON.stringify(h.logs)).not.toContain("cccc");
});

test("the approval timer re-arms after an oversized card, so a later deadline still closes its card", async () => {
  const clock = fakeClock();
  const h = await harness(true, undefined, clock); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "big-timer", request: { sessionKey: MAIN, command: "c".repeat(5000) }, expiresAtMs: clock.now() + 100 });
  h.gateway.event("exec.approval.requested", { id: "small-timer", request: { sessionKey: MAIN, command: "echo later" }, expiresAtMs: clock.now() + 200 });
  await until(() => h.adapter.events().some(e => e.content === "echo later")); await h.adapter.idle();
  await clock.advance(100, h.adapter);
  await clock.advance(100, h.adapter);
  const small = h.adapter.events().filter(e => e.content === "echo later").at(-1) as any;
  expect(small.metadata.prompt.state).toBe("response_window_closed");
  expect(count(h, "openclaw_approval_expired")).toBe(2);
});

test("a held repeat whose command is oversized is released as a closed card instead of failing the timer", async () => {
  const clock = fakeClock();
  const h = await harness(true, undefined, clock); await h.adapter.start();
  const request = { sessionKey: MAIN, command: "echo seed", toolCallId: "call-a" };
  h.gateway.event("exec.approval.requested", { id: "seed", request, expiresAtMs: clock.now() + 120000 });
  await until(() => cards(h).length === 1);
  await h.adapter.submit(answer(cards(h)[0], "once")); await h.adapter.idle();
  // Only stored state can pair an oversized command with an earlier Allow Once.
  const big = "c".repeat(5000);
  (Object.values((h.adapter as any).store.value.approvals)[0] as any).request.command = big;
  h.gateway.event("exec.approval.requested", { id: "held", request: { ...request, command: big, toolCallId: "call-b" }, expiresAtMs: clock.now() + 120000 });
  await until(() => count(h, "openclaw_approval_repeat_held") === 1); await h.adapter.idle();
  await clock.advance(10000, h.adapter);
  expect(count(h, "openclaw_approval_repeat_released")).toBe(1);
  expect(cards(h).map(e => e.content)).toEqual(["echo seed", oversizedCard(big)]);
  expect(resolves(h)).toHaveLength(1);
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(1);
  const released = cards(h)[1] as any;
  expect(released.metadata.prompt.state).toBe("response_window_closed");
  for (const option of ["once", "deny"]) await expect(h.adapter.submit(answer(released, option))).rejects.toThrow("openclaw_prompt_closed");
  expect(resolves(h)).toHaveLength(1);
});

test("a denial over 4,096 characters closes the card with its original command and shows in full as a row", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.event("exec.approval.requested", { id: "denied-long", request: { sessionKey: MAIN, command: "echo original", toolCallId: "call-long" }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  const denial = `Exec denied (gateway id=denied-long, approval-request-failed): ${"d".repeat(5000)}`;
  h.gateway.history.set(MAIN, [{ role: "toolResult", toolName: "exec", toolCallId: "call-long", isError: true, content: [{ type: "text", text: denial }] }]);
  await h.adapter.refresh();
  const card = latest(h, cards(h)[0]!.messageId);
  expect(card.content).toBe("echo original");
  expect(card.metadata.prompt.state).toBe("response_window_closed");
  // A row may hold 10,000 characters, so this denial is not shortened.
  expect(denialRows(h.adapter.events(), "denied-long").map(e => e.content)).toEqual([denial]);
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(0);
  expect(count(h, "openclaw_approval_denial_shortened")).toBe(0);
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
  sameCardBodies(h.adapter.events());
});

test("run fields survive deltas, a restart and history reconciliation", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat(MAIN, "fields", "delta", 1, { deltaText: "hello", agentId: "main" });
  h.gateway.chat(MAIN, "fields", "delta", 2, { deltaText: " world" });
  await drain(h);
  const run = () => Object.values((h.adapter as any).store.value.runs)[0] as any;
  run().future = { kept: true }; // A later connector's field.
  h.gateway.chat(MAIN, "fields", "delta", 3, { deltaText: "x".repeat(H) });
  h.gateway.chat(MAIN, "fields", "delta", 4, { deltaText: "y" });
  await drain(h);
  expect(run()).toMatchObject({ agentId: "main", future: { kept: true }, unrepresentable: true, seq: 4, terminal: false });
  expect(count(h, "openclaw_message_unrepresentable")).toBe(1);
  await h.adapter.close();
  h.gateway.history.set(MAIN, [{ role: "assistant", content: "short confirmed", __openclaw: { id: "fields-row", runId: "fields" } }]);
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  const after = Object.values(saved(h).runs)[0] as any;
  expect(after).toMatchObject({ agentId: "main", future: { kept: true }, terminal: true, content: "short confirmed" });
  expect(after.outcomeUnknown).toBeUndefined();
  expect(adapter.updateBusy()).toBe(false);
});

test("a confirmed late final clears an unknown outcome on purpose, so a second final cannot reopen it", async () => {
  const h = await harness(); await h.adapter.start();
  h.gateway.chat(MAIN, "late", "delta", 1, { deltaText: "partial" });
  await drain(h);
  h.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] }, inFlightRun: null });
  await h.adapter.refresh();
  expect((Object.values(saved(h).runs)[0] as any).outcomeUnknown).toBe(true);
  h.gateway.replies.delete("chat.history");
  h.gateway.chat(MAIN, "late", "final", 2, { message: { content: "late answer" } });
  await drain(h);
  expect((Object.values(saved(h).runs)[0] as any)).toMatchObject({ terminal: true, content: "late answer" });
  expect((Object.values(saved(h).runs)[0] as any).outcomeUnknown).toBeUndefined();
  h.gateway.chat(MAIN, "late", "final", 3, { message: { content: "again" } });
  await drain(h);
  expect(h.deliveries.filter(d => d.notify_class === "final").map(d => d.event.content)).toEqual(["late answer"]);
});

test("state written by a newer connector keeps unknown keys through load and save", async () => {
  const h = await harness(); await h.adapter.start(); await h.adapter.close();
  const path = join(h.dataDir, "openclaw-state.json"), value = JSON.parse(readFileSync(path, "utf8"));
  value.futureTopLevel = { kept: [1, 2] };
  writeFileSync(path, JSON.stringify(value));
  const adapter = new OpenClawAdapter({ client: new OpenClawClient(h.client.options), dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  h.gateway.chat(MAIN, "after-restart", "final", 1, { deltaText: "saved again" });
  await until(() => adapter.events().length === 1); await adapter.idle();
  expect(JSON.parse(readFileSync(path, "utf8")).futureTopLevel).toEqual({ kept: [1, 2] });
});

for (const [reason, block] of [
  ["openclaw_unsafe_artifact_url", { type: "image", mimeType: "image/png", url: "https://outside.invalid/private-ticket" }],
  ["openclaw_invalid_artifact", { type: "image", mimeType: "image/png", artifactId: "artifact-1" }],
] as const) test(`a history row whose media fails with ${reason} is skipped; later rows and the cursor proceed`, async () => {
  const h = await harness(true, undefined, undefined, { saveMedia: media() });
  if (reason === "openclaw_invalid_artifact") h.gateway.replies.set("artifacts.download", {});
  h.gateway.deltaCursors.set(MAIN, "tail-media");
  h.gateway.history.set(MAIN, [{ id: "bad-media", role: "assistant", content: [{ type: "text", text: "see attached" }, block] }, { id: "later", role: "user", content: "later row" }]);
  await h.adapter.start();
  expect(h.adapter.events().map(e => e.content)).toEqual(["see attached", "later row"]);
  expect(count(h, "openclaw_history_message_skipped")).toBe(1);
  expect(count(h, reason)).toBeGreaterThanOrEqual(1);
  expect((Object.values(saved(h).routes)[0] as any).historyCursor).toBe("tail-media");
  expect(JSON.stringify(h.logs)).not.toContain("private-ticket");
});

test("an unknown media outcome in history still aborts recovery and keeps the cursor", async () => {
  const h = await harness(true, undefined, undefined, { saveMedia: async () => { throw new DOMException("private", "TimeoutError"); } });
  h.gateway.deltaCursors.set(MAIN, "tail-unknown");
  h.gateway.history.set(MAIN, [{ id: "slow-media", role: "assistant", content: [{ type: "text", text: "slow" }, IMAGE] }]);
  await expect(h.adapter.start()).rejects.toThrow("openclaw_timeout_unknown");
  expect((Object.values(saved(h).routes)[0] as any).historyCursor).toBeUndefined();
  expect(count(h, "openclaw_history_message_skipped")).toBe(0);
});

// ---- Round 2: user rows, conversation faults, the closed card's body ----
const LONE = String.fromCharCode(0xd83d), REPLACEMENT = String.fromCharCode(0xfffd), ACUTE = String.fromCharCode(0x301);
const FAMILY = String.fromCodePoint(0x1f469, 0x200d, 0x1f469, 0x200d, 0x1f467); // Five code points, one grapheme.
const EMOJI = String.fromCodePoint(0x1f600);

for (const [band, content, shown] of [
  ["4,096", "u".repeat(4096), true],
  ["4,096 emoji (8,192 units)", EMOJI.repeat(4096), true],
  ["4,097", "u".repeat(4097), false],
] as const) test(`band user row ${band}: ${shown ? "shown in full" : "skipped, and later rows and the cursor proceed"}`, async () => {
  const h = await harness();
  h.gateway.deltaCursors.set(MAIN, "tail-user");
  h.gateway.history.set(MAIN, [{ id: "long-user", role: "user", content }, { id: "later", role: "user", content: "later row" }]);
  await h.adapter.start();
  expect(h.adapter.events().map(e => e.content)).toEqual(shown ? [content, "later row"] : ["later row"]);
  expect(count(h, "openclaw_history_message_skipped")).toBe(shown ? 0 : 1);
  if (!shown) expect(h.logs).toContainEqual({ code: "openclaw_app_event_unrepresentable", count: 1 });
  expect(route(h).historyCursor).toBe("tail-user");
});

test("band agent row 4,097: an answer may be longer than a user row, so it is shown in full", async () => {
  const h = await harness();
  h.gateway.history.set(MAIN, [{ id: "long-agent", role: "assistant", content: "a".repeat(4097) }]);
  await h.adapter.start();
  expect(h.adapter.events().map(e => e.content)).toEqual(["a".repeat(4097)]);
  expect(count(h, "openclaw_history_message_skipped")).toBe(0);
});

test("a skipped history row is neither logged nor settled again by a later full read", async () => {
  const h = await harness();
  h.gateway.history.set(MAIN, [
    { role: "assistant", content: "x".repeat(12000), __openclaw: { id: "long-run-row", runId: "long-run" } },
    { id: "long-user", role: "user", content: "u".repeat(4097) },
    { id: "later", role: "user", content: "later row" },
  ]);
  await h.adapter.start(); await h.adapter.refresh(); await h.adapter.refresh();
  expect(h.adapter.events().map(e => e.content)).toEqual(["later row"]);
  expect(count(h, "openclaw_history_full_started")).toBe(3);
  expect(count(h, "openclaw_history_message_skipped")).toBe(2);
  expect(count(h, "openclaw_run_reconciled")).toBe(1);
  expect(Object.keys(saved(h).skippedMessages)).toHaveLength(2);
});

for (const [name, label, title] of [["an empty", "", null], ["a lone-surrogate", `Plan ${LONE}`, `Plan ${REPLACEMENT}`]] as const)
  test(`${name} session label is no fault of its messages: the title is made valid, history is kept and nothing is skipped`, async () => {
    const h = await harness();
    h.gateway.sessions[0].label = label;
    h.gateway.deltaCursors.set(MAIN, "tail-label");
    h.gateway.history.set(MAIN, [{ id: "kept", role: "user", content: "kept row" }]);
    await h.adapter.start();
    expect(h.adapter.conversations()[0]!.title).toBe(title);
    expect(h.adapter.conversations().every(c => isV3Contract("ConversationDescriptor", c))).toBe(true);
    expect(h.adapter.events().map(e => e.content)).toEqual(["kept row"]);
    expect(count(h, "openclaw_history_message_skipped")).toBe(0);
    expect(route(h).historyCursor).toBe("tail-label");
  });

test("a conversation fault aborts that chat's import and keeps its cursor; nothing is skipped, and a fixed title imports it", async () => {
  const h = await harness(); await h.adapter.start();
  route(h).conversation.title = ""; // As an earlier connector could save it.
  h.gateway.deltaCursors.set(MAIN, "tail-bad");
  h.gateway.history.set(MAIN, [{ id: "row", role: "user", content: "a row" }]);
  const failures = count(h, "openclaw_recovery_failed");
  // A hint for a known session reads its history without listing sessions.
  h.gateway.event("session.message", { sessionKey: MAIN });
  await until(() => count(h, "openclaw_recovery_failed") > failures); await h.adapter.idle();
  expect(h.logs).toContainEqual({ code: "openclaw_conversation_unrepresentable", count: 1 });
  expect(h.adapter.events()).toHaveLength(0);
  expect(count(h, "openclaw_history_message_skipped")).toBe(0);
  expect(route(h).historyCursor).toBeUndefined();
  // A full read lists the session's label again and imports the row.
  await h.adapter.refresh();
  expect(route(h).conversation.title).toBe("Main");
  expect(h.adapter.events().map(e => e.content)).toEqual(["a row"]);
  expect(route(h).historyCursor).toBe("tail-bad");
});

test("a short command in a chat with an invalid title is not marked unrepresentable: it throws, and its open card shows once the title is valid", async () => {
  const h = await harness(); await h.adapter.start();
  route(h).conversation.title = "";
  const request = { id: "short", request: { sessionKey: MAIN, command: "echo short" }, expiresAtMs: Date.now() + 60000 };
  h.gateway.approvals.push(request);
  const failures = count(h, "openclaw_recovery_failed");
  h.gateway.event("exec.approval.requested", request);
  await until(() => count(h, "openclaw_recovery_failed") > failures); await h.adapter.idle();
  expect(approvalState(h, "short").unrepresentable).toBeUndefined();
  expect(cards(h)).toHaveLength(0);
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(0);
  expect(h.logs).toContainEqual({ code: "openclaw_conversation_unrepresentable", count: 1 });
  await h.adapter.refresh();
  const card = cards(h)[0] as any;
  expect(card.content).toBe("echo short");
  expect(card.metadata.prompt.state).toBe("open");
  await h.adapter.submit(answer(card, "deny"));
  expect(resolves(h).map(r => r.params.decision)).toEqual(["deny"]);
});

test("a cron job ID over 200 characters is bounded, so its runs still show in one valid cron conversation", async () => {
  const h = await harness(); await h.adapter.start();
  const jobId = "j".repeat(201), session = "agent:main:cron:long";
  for (const [run, answerText] of [["cron-1", "first answer"], ["cron-2", "second answer"]] as const) {
    h.gateway.event("cron", { jobId, action: "started", runId: run, sessionKey: session });
    h.gateway.chat(session, run, "final", 1, { deltaText: answerText });
  }
  await drain(h);
  const crons = h.adapter.conversations().filter(c => c.origin === "cron");
  expect(crons).toHaveLength(1);
  expect(crons[0]!.jobId).toMatch(/^oc-job-[0-9a-f]{64}$/);
  expect(isV3Contract("ConversationDescriptor", crons[0])).toBe(true);
  const finals = h.deliveries.filter(d => d.notify_class === "final");
  expect(finals.map(d => [d.event.content, d.cron])).toEqual([["first answer", { jobId: crons[0]!.jobId }], ["second answer", { jobId: crons[0]!.jobId }]]);
  expect(count(h, "openclaw_cron_job_id_bounded")).toBe(1);
  expect(count(h, "openclaw_message_unrepresentable")).toBe(0);
});

test("a cron job ID of exactly 200 characters is kept as it is", async () => {
  const h = await harness(); await h.adapter.start();
  const jobId = "j".repeat(200);
  h.gateway.event("cron", { jobId, action: "started", runId: "cron-200", sessionKey: "agent:main:cron:200" });
  await drain(h);
  expect(h.adapter.conversations().find(c => c.origin === "cron")!.jobId).toBe(jobId);
  expect(count(h, "openclaw_cron_job_id_bounded")).toBe(0);
});

test("an expired artifact ticket in history aborts and keeps the cursor, so a later read still delivers the attachment", async () => {
  const h = await harness(true, undefined, undefined, { saveMedia: media() });
  h.gateway.replies.set("artifacts.download", { artifact: { id: "a" }, url: "https://gateway.example/api/artifacts/download/private-ticket", expiresAt: "2020-01-01T00:00:00Z" });
  h.gateway.deltaCursors.set(MAIN, "tail-expired");
  h.gateway.history.set(MAIN, [{ id: "expired-media", role: "assistant", content: [{ type: "text", text: "see attached" }, { type: "image", mimeType: "image/png", artifactId: "artifact-1" }] }]);
  await expect(h.adapter.start()).rejects.toThrow("openclaw_artifact_expired");
  expect(route(h).historyCursor).toBeUndefined();
  expect(count(h, "openclaw_history_message_skipped")).toBe(0);
  expect(count(h, "openclaw_artifact_expired")).toBeGreaterThanOrEqual(1);
  expect(JSON.stringify(h.logs)).not.toContain("private-ticket");
  h.gateway.replies.delete("artifacts.download"); // A fresh read: the fixture's inline bytes.
  await h.adapter.refresh();
  expect(h.adapter.events().map(e => e.metadata.contentKind)).toEqual(["text", "media"]);
  expect(route(h).historyCursor).toBe("tail-expired");
});

test("band prompt ≤4,096 emoji: a command of 4,096 astral characters (8,192 units) is shown in full and open", async () => {
  const h = await harness(); await h.adapter.start();
  const command = EMOJI.repeat(4096);
  h.gateway.event("exec.approval.requested", { id: "emoji-cap", request: { sessionKey: MAIN, command }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  expect(cards(h)[0]!.content).toBe(command);
  expect((cards(h)[0] as any).metadata.prompt.state).toBe("open");
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(0);
});

test("the closed card's body: emoji, a lone surrogate, a grapheme at the cut, one giant grapheme, a large count and an empty command all fit", async () => {
  const h = await harness(); await h.adapter.start();
  const cases: [string, string][] = [
    [EMOJI.repeat(5000), closedBody(EMOJI.repeat(1000), 4000)],
    [EMOJI.repeat(10000), closedBody(EMOJI.repeat(1000), 9000)],
    [`echo ${LONE} done`, closedBody(`echo ${REPLACEMENT} done`, 0)],
    // The cut never splits a grapheme that fits whole before or after it.
    [`${"a".repeat(999)}${FAMILY}${"b".repeat(5000)}`, closedBody("a".repeat(999), 5005)],
    // One grapheme longer than the preview falls back to a code-point cut.
    [`e${ACUTE.repeat(5000)}`, closedBody(`e${ACUTE.repeat(999)}`, 4001)],
    ["c".repeat(1234567), closedBody("c".repeat(1000), 1233567)],
    ["", `${HEAD}\n\n${TAIL}`],
  ];
  for (const [i, [command]] of cases.entries()) h.gateway.event("exec.approval.requested", { id: `card-${i}`, request: { sessionKey: MAIN, command }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === cases.length);
  for (const [i, [, body]] of cases.entries()) {
    const card = cards(h).find(e => e.messageId === approvalState(h, `card-${i}`).messageId) as any;
    expect(card.content).toBe(body);
    expect(fits(card.content)).toBe(true);
    expect(card.metadata.prompt.state).toBe("response_window_closed");
    await refusesEveryAnswer(h, card);
  }
  expect(cards(h).find(e => e.messageId === approvalState(h, "card-5").messageId)!.content).toContain("\n\n1,233,567 more characters are not shown.\n");
  expect(count(h, "openclaw_approval_unrepresentable")).toBe(cases.length);
  expect(JSON.stringify(h.logs)).not.toContain("echo");
});

for (const decision of ["allow-once", "deny"] as const) test(`an oversized card decided in OpenClaw (${decision}) keeps its body and refuses every answer`, async () => {
  const h = await harness(); await h.adapter.start();
  const big = "c".repeat(5000);
  h.gateway.event("exec.approval.requested", { id: `decided-${decision}`, request: { sessionKey: MAIN, command: big }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  h.gateway.event("exec.approval.resolved", { id: `decided-${decision}`, decision });
  await drain(h);
  const card = latest(h, cards(h)[0]!.messageId);
  expect(card.type).toBe("message_edited");
  expect(card.content).toBe(oversizedCard(big));
  expect(card.metadata.prompt).toMatchObject(decision === "deny" ? { state: "response_window_closed", selectedOptionId: "deny" } : { state: "acknowledged", selectedOptionId: "once" });
  await refusesEveryAnswer(h, card);
});

test("an oversized card keeps its body when OpenClaw reports the request failed, shows the denial row, and refuses every answer", async () => {
  const h = await harness(); await h.adapter.start();
  const big = "c".repeat(5000);
  h.gateway.event("exec.approval.requested", { id: "failed-big", request: { sessionKey: MAIN, command: big, toolCallId: "call-big" }, expiresAtMs: Date.now() + 60000 });
  await until(() => cards(h).length === 1);
  const denial = "Exec denied (gateway id=failed-big, approval-request-failed): short reason";
  h.gateway.history.set(MAIN, [{ role: "toolResult", toolName: "exec", toolCallId: "call-big", isError: true, content: [{ type: "text", text: denial }] }]);
  await h.adapter.refresh();
  const card = latest(h, cards(h)[0]!.messageId);
  expect(card.type).toBe("message_edited");
  expect(card.content).toBe(oversizedCard(big));
  expect(card.metadata.prompt.state).toBe("response_window_closed");
  expect(count(h, "openclaw_approval_execution_failed")).toBe(1);
  expect(denialRows(h.adapter.events(), "failed-big").map(e => e.content)).toEqual([denial]);
  await refusesEveryAnswer(h, card);
  expect(denialRows(h.adapter.events(), "failed-big")).toHaveLength(1);
  sameCardBodies(h.adapter.events());
});

test("an oversized approval saved without a card by an earlier connector gets the closed card when it expires", async () => {
  const h = await harness(); await h.adapter.start();
  const big = "c".repeat(5000), conversationId = h.adapter.conversations()[0]!.conversationId;
  (h.adapter as any).store.value.approvals.legacy = { id: "legacy", kind: "exec", conversationId, messageId: "oc-legacy-card", appPromptId: "abcdef.12345678", expiresAt: Date.now() - 1, options: ["allow-once", "deny"], request: { sessionKey: MAIN, command: big }, state: "open" };
  await h.adapter.refresh();
  const card = latest(h, "oc-legacy-card");
  expect(card.content).toBe(oversizedCard(big));
  expect(card.metadata.prompt.state).toBe("response_window_closed");
  expect(count(h, "openclaw_approval_expired")).toBe(1);
  expect(count(h, "openclaw_recovery_failed")).toBe(0);
  await refusesEveryAnswer(h, card);
});
