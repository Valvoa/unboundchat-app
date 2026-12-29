// SPDX-License-Identifier: MIT
import { existsSync, statSync } from "node:fs";
import { join } from "node:path";
import type { ConversationDescriptor, DurableEvent } from "../../../relay/src/conversation-protocol";
import type { OutboundDelivery } from "../core/app-transport";
import { check, object } from "./protocol";
import { privateDirectory, readPrivate, syncPrivateDirectory, writePrivateJson } from "./private-store";

export interface Session {
  key: string; agentId?: string; sessionId?: string; label?: string | null;
}
export interface Route {
  session: Session; conversation: ConversationDescriptor;
  /** Gateway delta cursor, committed only after every page has been imported. */
  historyCursor?: string;
  deferredPatch?: { label?: string | null; model?: string | null };
}
export interface Run {
  conversationId: string; sessionKey: string; agentId?: string;
  runId?: string; seq: number; content: string; message?: unknown; terminal: boolean;
  /** Ownership ended without a confirmed result; late terminal evidence can refine it. */
  outcomeUnknown?: true;
  /** Some text of this run did not fit the app event; logged once per run. */
  unrepresentable?: true;
}
export interface Approval {
  id: string; kind: "exec" | "plugin" | "system-agent"; conversationId: string;
  messageId: string; appPromptId: string; expiresAt: number; options: string[];
  state: "open" | "submitted" | "acknowledged" | "outcome_unknown" | "response_window_closed";
  runId?: string;
  selected?: string;
  executionFailure?: "approval-request-failed";
  /** Only a positive ACK to this connector's user answer can grant a repeat. */
  allowOnceAcceptedAt?: number;
  executionOutcomeKnown?: boolean;
  failureEvidence?: { observedAt: number; body: string };
  repeatWindow?: { expiresAt: number; usedBy?: string; finished?: boolean };
  heldRepeat?: { sourceId: string; releaseAt: number };
  repeatOf?: string;
  hidden?: boolean;
  /** The request does not fit a prompt card. Its card shows a start and is never answerable. */
  unrepresentable?: true;
  /** The app event refused this request's denial row; logged once, never retried. */
  denialRefused?: true;
  request?: Record<string, unknown>;
}
export interface Receipt { fingerprint: string; state: "pending" | "done" | "unknown" | "rejected"; value?: unknown; status?: number }
export interface State {
  version: 1; gatewayId: string; channelId: string;
  routes: Record<string, Route>; runs: Record<string, Run>; approvals: Record<string, Approval>;
  receipts: Record<string, Receipt>; deliveries: OutboundDelivery[];
  remoteMessages: Record<string, string>;
  cronRuns: Record<string, { jobId: string; sessionKey: string }>;
  /** History messages refused for good (keyed by conversation and message
   * ID). A later full read does not log or settle them again. */
  skippedMessages?: Record<string, true>;
}
type JournalOffset = [position: number, offset: number];
const maxStateBytes = 32 * 1024 * 1024;

function decodeJournal(deliveries: OutboundDelivery[], offsets?: JournalOffset[]) {
  check(offsets === undefined || Array.isArray(offsets), "openclaw_invalid_state");
  let previous = 0, offset = 0, change = 0;
  for (const [index, { event }] of deliveries.entries()) {
    const position = index + 1;
    if (offsets) {
      check(event.sequence === position, "openclaw_invalid_state");
      const next = offsets[change];
      if (Array.isArray(next) && next[0] === position) {
        check(next.length === 2 && Number.isSafeInteger(next[1]) && next[1] > offset, "openclaw_invalid_state");
        offset = next[1]; change++;
      }
      // An older connector appends dense positions and preserves the offsets.
      event.sequence += offset;
    }
    check(Number.isSafeInteger(event.sequence) && event.sequence > previous, "openclaw_invalid_state");
    previous = event.sequence;
  }
  check(offsets === undefined || offsets.length === change, "openclaw_invalid_state");
}

function encodeJournal(value: State, watermark: number, logical: OutboundDelivery[]) {
  const { deliveries: _logical, ...fields } = value;
  // SQLite owns rows through the watermark; nothing reads their displayText.
  const deliveries = logical.map(delivery => delivery.event.sequence <= watermark && delivery.displayText !== ""
    ? { ...delivery, displayText: "" } : delivery);
  const journalOffsets: JournalOffset[] = [];
  let offset = 0;
  for (const [index, { event }] of deliveries.entries()) {
    const sequenceOffset = event.sequence - index - 1;
    if (sequenceOffset !== offset) {
      journalOffsets.push([index + 1, sequenceOffset]); offset = sequenceOffset;
    }
  }
  // Version 1 readers allocate the next disk position using array length.
  return JSON.stringify({
    ...fields,
    ...(watermark ? { importedThrough: watermark } : {}),
    ...(journalOffsets.length ? { journalOffsets } : {}),
    deliveries: journalOffsets.length ? deliveries.map((delivery, index) => ({
      ...delivery, event: { ...delivery.event, sequence: index + 1 },
    })) : deliveries,
  });
}

export class AdapterState {
  value: State;
  private readonly path: string;
  private pending: OutboundDelivery[] = [];
  private unsyncedRename = false;
  private watermark = 0;
  private evaluatedThrough = 0;
  private next = 1;
  private savedBytes = 0;
  constructor(dataDir: string, gatewayId: string, channelId?: string,
    private readonly onAppend?: (deliveries: readonly OutboundDelivery[]) => void) {
    privateDirectory(dataDir); this.path = join(dataDir, "openclaw-state.json");
    const exists = existsSync(this.path);
    let changed = !exists;
    if (exists) {
      const value = readPrivate(this.path);
      check(object(value) && value.version === 1 && value.gatewayId === gatewayId && typeof value.channelId === "string" && object(value.routes) && object(value.runs) && object(value.approvals) && object(value.receipts) && object(value.cronRuns) && object(value.remoteMessages) && Array.isArray(value.deliveries), "openclaw_invalid_state");
      const { journalOffsets, importedThrough = 0, ...saved } = value as unknown as State & {
        journalOffsets?: JournalOffset[]; importedThrough?: number;
      };
      decodeJournal(saved.deliveries, journalOffsets);
      const highest = saved.deliveries.at(-1)?.event.sequence ?? 0;
      check(Number.isSafeInteger(importedThrough) && importedThrough >= 0 && importedThrough <= highest &&
        Number.isSafeInteger(highest + 1), "openclaw_invalid_state");
      this.value = saved;
      this.savedBytes = statSync(this.path).size;
      this.watermark = importedThrough;
      this.evaluatedThrough = importedThrough;
      this.next = Math.max(highest, importedThrough) + 1;
      // The process may have died after sending, before saving the response.
      for (const receipt of Object.values(this.value.receipts)) if (receipt.state === "pending") { receipt.state = "unknown"; changed = true; }
      for (const approval of Object.values(this.value.approvals)) if (approval.state === "submitted") { approval.state = "outcome_unknown"; changed = true; }
    } else this.value = { version: 1, gatewayId, channelId: channelId ?? crypto.randomUUID(), routes: {}, runs: {}, approvals: {}, receipts: {}, deliveries: [], cronRuns: {}, remoteMessages: {} };
    check(channelId === undefined || this.value.channelId === channelId, "openclaw_channel_mismatch");
    if (changed) this.save();
    // A previous process may have stopped after renaming the visible file.
    else syncPrivateDirectory(this.path);
  }
  /** Repair the pre-fix attachment that changed the already-advertised root
   * into a thread. A newer revision lets the phone keep its original route. */
  restoreLegacyRoot(): boolean {
    const route = Object.values(this.value.routes).find(r => r.conversation.conversationId === this.value.channelId);
    if (!route || route.conversation.threadId === null && route.conversation.legacyChannelId === this.value.channelId) return false;
    route.conversation = { ...route.conversation, threadId: null, legacyChannelId: this.value.channelId,
      parentConversationId: null, origin: "legacy", revision: route.conversation.revision + 1,
      updatedAt: Math.max(Date.now(), route.conversation.updatedAt) };
    this.save();
    return true;
  }
  get importedThrough() { return this.watermark; }
  get nextSequence() { return this.next + this.pending.length; }
  pendingDeliveries(after: number) {
    return this.pending.filter(d => d.event.sequence > after).map(d => structuredClone(d));
  }

  append(deliveries: OutboundDelivery[]) {
    check(Number.isSafeInteger(this.nextSequence + deliveries.length), "openclaw_invalid_state");
    this.pending.push(...deliveries);
    this.save();
  }

  prepareJournal() {
    if (this.pending.length) this.save();
    else if (this.unsyncedRename) {
      syncPrivateDirectory(this.path);
      this.unsyncedRename = false;
    }
  }

  compact(importedThrough: number) {
    // Keep checkpointing behind the journal barrier even when SQLite already
    // owns the live deliveries.
    if (this.pending.length || this.unsyncedRename || importedThrough <= this.evaluatedThrough) return;
    const original = this.value.deliveries;
    const latest = new Map<string, OutboundDelivery>();
    for (const delivery of original) {
      const { event } = delivery;
      if (event.sequence > importedThrough) break;
      latest.set(JSON.stringify([event.conversationId, event.messageId]), delivery);
    }
    const deliveries = original.filter(delivery => {
      const { event } = delivery;
      return event.sequence > importedThrough || latest.get(JSON.stringify([event.conversationId, event.messageId])) === delivery;
    });
    if (deliveries.length < original.length) {
      const json = encodeJournal(this.value, importedThrough, deliveries);
      const bytes = Buffer.byteLength(json);
      if (bytes <= maxStateBytes && bytes < this.savedBytes) {
        // The older file and the renamed candidate are both recoverable via
        // SQLite. Adopt the checkpoint only after the directory sync succeeds.
        writePrivateJson(this.path, json);
        this.value.deliveries = deliveries;
        this.savedBytes = bytes;
        this.watermark = importedThrough;
      }
    }
    this.evaluatedThrough = importedThrough;
  }

  save() {
    const pending = this.pending;
    const deliveries = pending.length ? [...this.value.deliveries, ...pending] : this.value.deliveries;
    const json = encodeJournal(this.value, this.watermark, deliveries);
    const bytes = Buffer.byteLength(json);
    check(bytes <= maxStateBytes, "openclaw_storage_full");
    this.write(json, () => {
      this.unsyncedRename = true;
      this.savedBytes = bytes;
      if (!pending.length) return;
      this.value.deliveries = deliveries;
      this.next += pending.length;
      this.pending = [];
      this.onAppend?.(pending);
    });
    this.unsyncedRename = false;
  }

  private write(json: string, onRename: () => void) {
    writePrivateJson(this.path, json, onRename);
  }

  deliveries(after = 0): OutboundDelivery[] {
    const deliveries = this.value.deliveries;
    let start = 0, end = deliveries.length;
    while (start < end) {
      const middle = start + Math.floor((end - start) / 2);
      if (deliveries[middle]!.event.sequence <= after) start = middle + 1;
      else end = middle;
    }
    return deliveries.slice(start).map(delivery => structuredClone(delivery));
  }
  events(after = 0): DurableEvent[] { return this.deliveries(after).map(d => d.event); }
}
