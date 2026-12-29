// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { DeliveryStore, type StorageLimits } from "../../src/core/store";
import { HermesActions } from "../../src/core/hermes-actions";
import { MediaService } from "../../src/core/media";
import type { AppTransport, OutboundDelivery } from "../../src/core/app-transport";
import { hash } from "../../src/shared/security";
import { stableJson } from "../../src/shared/wire";
import { splitStockText } from "../../src/core/long-text";
import { longAnswer } from "./long-text-fixtures";

function fixture(limits: Partial<StorageLimits> = {}) {
  const scratch = resolve(import.meta.dir, "../../build/long-text"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "actions-")), store = new DeliveryStore(dir, limits);
  const binding = store.createBinding("main").binding.id, root = store.conversation(binding, store.binding(binding).root_id);
  const published: OutboundDelivery[] = [];
  const transport = { attach() {}, publish(d: OutboundDelivery) { published.push(d); }, transient() {}, async close() {} } as AppTransport;
  const actions = new HermesActions(store, new MediaService(store), transport);
  const send = (content: string, extra: Record<string, unknown> = {}, requestId: string = crypto.randomUUID()) =>
    ({ requestId, out: actions.handle(binding, requestId, { op: "send", chat_id: root.channelId, content, metadata: {}, ...extra }) });
  return { store, binding, root, actions, published, send,
    events(): any[] { return store.db.query<{ json: string }, [string]>("SELECT json FROM events WHERE binding_id=? ORDER BY sequence").all(binding).map(r => JSON.parse(r.json)); },
    codes(): string[] { return store.logs(1000).map(l => JSON.parse(l).code); },
    close() { store.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}
const text = longAnswer(20070);

test("a split answer replays idempotently and refuses a whole-answer edit", () => {
  const f = fixture();
  try {
    const { requestId, out } = f.send(text);
    const n = out.deliveries.length;
    expect(n).toBeGreaterThan(1);
    expect(out.delivery).toBe(out.deliveries[0]);
    // The same request again returns the saved result and writes nothing.
    const again = f.actions.handle(f.binding, requestId, { op: "send", chat_id: f.root.channelId, content: text, metadata: {} });
    expect(again).toEqual({ result: { success: true, message_id: requestId }, deliveries: [] });
    expect(f.events()).toHaveLength(n);
    // An edit of the head is refused whatever its size, and diagnosed after rollback.
    expect(() => f.actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.root.channelId, message_id: requestId, content: "short", metadata: {} }))
      .toThrow(expect.objectContaining({ code: "split_message_edit_unsupported", status: 409 }));
    expect(f.codes()).toContain("hermes_split_edit_rejected");
    expect(f.events()).toHaveLength(n);
    // A reaction on the head changes that bubble only.
    const reacted = f.actions.handle(f.binding, crypto.randomUUID(), { op: "react", chat_id: f.root.channelId, message_id: requestId, emoji: "+1", metadata: {} });
    expect(reacted.deliveries.map(d => [d.event.type, d.event.messageId])).toEqual([["message_edited", requestId]]);
    expect(f.store.db.query<{ json: string }, [string, string]>("SELECT json FROM receipts WHERE binding_id=? AND scope='hermes_split' AND id=?").get(f.binding, requestId)).not.toBeNull();
  } finally { f.close(); }
});

test("a split answer is written whole or not at all", () => {
  const f = fixture({ maxEvents: 3 });
  try {
    expect(() => f.send(text)).toThrow(expect.objectContaining({ code: "storage_overflow" }));
    expect(f.events()).toEqual([]);
    const clash = fixture();
    try {
      const requestId = crypto.randomUUID();
      clash.send("occupies the second part id", { message_id: `${requestId}:2` });
      expect(() => clash.send(text, {}, requestId)).toThrow(expect.objectContaining({ code: "idempotency_conflict", status: 409 }));
      expect(clash.events()).toHaveLength(1);
    } finally { clash.close(); }
  } finally { f.close(); }
});

test("only the head quotes the reply, and a long message id falls back to hashed part ids", () => {
  const f = fixture();
  try {
    const question = f.send("the question").requestId;
    const longId = "m".repeat(199);
    const { out } = f.send(text, { reply_to: question, message_id: longId });
    expect(out.deliveries.map(d => (d.event.metadata as { replyToMessageId?: string }).replyToMessageId ?? null)).toEqual(out.deliveries.map((_, k) => k === 0 ? question : null));
    expect(out.deliveries.map(d => d.event.messageId)).toEqual(out.deliveries.map((_, k) => k === 0 ? longId : `${hash(longId).slice(0, 40)}:${k + 1}`));
  } finally { f.close(); }
});

test("held recovery output keeps only what its flush can commit", () => {
  const f = fixture();
  try {
    let blocked = true;
    f.actions.recoveryBlocks = () => blocked;
    // A held long edit is refused at hold time: its flush could never commit it.
    expect(() => f.actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.root.channelId, message_id: "x", content: text, metadata: {} }))
      .toThrow(expect.objectContaining({ code: "invalid_content" }));
    // A held long send is accepted and split, with the same ids, at flush.
    const { requestId, out } = f.send(text);
    expect(out).toEqual({ result: { success: true, message_id: requestId }, deliveries: [] });
    expect(f.codes()).toContain("hermes_crash_recovery_output_held");
    blocked = false;
    const offered: OutboundDelivery[] = [];
    f.actions.flushRecovery(f.binding, d => { offered.push(d); });
    expect(offered.map(d => d.event.messageId)).toEqual(offered.map((_, k) => k === 0 ? requestId : `${requestId}:${k + 1}`));
    expect(offered.length).toBeGreaterThan(1);
    expect(f.events().map(e => e.content).join("").length).toBeLessThanOrEqual(text.length + 20);
  } finally { f.close(); }
});

test("a held long send admits every part its flush writes, or is refused at hold", () => {
  const n = splitStockText(text)!.length;
  const heldRows = (f: ReturnType<typeof fixture>) => f.store.db.query("SELECT 1 FROM receipts WHERE binding_id=? AND scope='hermes_recovery_output'").all(f.binding).length;
  expect(n).toBeGreaterThan(2);
  // Room for every part: the hold succeeds and its flush commits all of them.
  const fits = fixture({ maxEvents: n });
  try {
    fits.actions.recoveryBlocks = () => true;
    const { requestId, out } = fits.send(text);
    expect(out.result).toEqual({ success: true, message_id: requestId });
    fits.actions.recoveryBlocks = () => false;
    fits.actions.flushRecovery(fits.binding, () => {});
    expect(fits.events()).toHaveLength(n);
    expect(heldRows(fits)).toBe(0);
  } finally { fits.close(); }
  // One slot short: refused when held, never accepted and then refused at every flush.
  const short = fixture({ maxEvents: n - 1 });
  try {
    short.actions.recoveryBlocks = () => true;
    expect(() => short.send(text)).toThrow(expect.objectContaining({ code: "storage_overflow" }));
    expect(heldRows(short)).toBe(0);
  } finally { short.close(); }
  // Output already held counts against the same room.
  const queued = fixture({ maxEvents: n + 1 });
  try {
    queued.actions.recoveryBlocks = () => true;
    expect(queued.send("held first").out.result).toMatchObject({ success: true });
    expect(queued.send(text).out.result).toMatchObject({ success: true });
    expect(() => queued.send("one more")).toThrow(expect.objectContaining({ code: "storage_overflow" }));
    queued.actions.recoveryBlocks = () => false;
    queued.actions.flushRecovery(queued.binding, () => {});
    expect(queued.events()).toHaveLength(n + 1);
    expect(heldRows(queued)).toBe(0);
  } finally { queued.close(); }
});

test("a refusal inside the recovery flush keeps its diagnostic after the flush rolls back", () => {
  const f = fixture();
  try {
    let blocked = true;
    f.actions.recoveryBlocks = () => blocked;
    // A long send and an edit of its head, both held: the edit is refused only at flush.
    const { requestId } = f.send(text);
    f.actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.root.channelId, message_id: requestId, content: "short", metadata: {} });
    blocked = false;
    expect(() => f.actions.flushRecovery(f.binding, () => {})).toThrow(expect.objectContaining({ code: "split_message_edit_unsupported" }));
    expect(f.events()).toHaveLength(splitStockText(text)!.length);
    expect(f.codes()).toContain("hermes_split_edit_rejected");
  } finally { f.close(); }
  const old = fixture();
  try {
    // Output held before the content cap existed (an earlier connector) is refused at flush.
    const action = { op: "send", chat_id: old.root.channelId, content: "word ".repeat(30000), metadata: {} }, requestId = crypto.randomUUID();
    old.store.saveReceipt(old.binding, "hermes_recovery_output", requestId, hash(stableJson(action)),
      { action, conversation: old.root.conversationId, socketId: "local", done: false }, 200);
    expect(() => old.actions.flushRecovery(old.binding, () => {})).toThrow(expect.objectContaining({ code: "invalid_content" }));
    expect(old.events()).toEqual([]);
    expect(old.store.logs(1000).map(l => JSON.parse(l))).toContainEqual(expect.objectContaining({ code: "hermes_long_text_rejected", count: 150000 }));
  } finally { old.close(); }
});
