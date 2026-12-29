// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import type { ConversationAction, ConversationDescriptor, DurableEvent, MediaMetadata, PromptMetadata } from "../../../relay/src/conversation-protocol";
import { isConversationAction, isV3Contract } from "../../../relay/src/conversation-protocol";
import type { AcceptedAction, OutboundDelivery } from "../core/app-transport";
import type { NotifyClass } from "../../../relay/src/notify-classifier";
import { OpenClawClient } from "./client";
import { check, integer, object, OpenClawError, text, type GatewayEvent } from "./protocol";
import { AdapterState, type Approval, type Route, type Run, type Session } from "./state";
import { displayBlocks, displayText, inlineBytes, isMediaBlock, mediaUrl } from "./message";
import { processContent } from "../core/content";
import { fitsOneEvent } from "../core/long-text";
import { finalTextHash, type FinalDelivery, type FinalSeal } from "./final-delivery";
import { isSecureAction } from "../e2e/validation";
import type { ReviewedPrompt } from "../e2e/contracts";

export interface IncomingMedia {
  key: string; conversationId: string; mime: string; filename: string; kind: MediaMetadata["media"]["kind"];
  source: { bytes: Uint8Array } | { url: string };
}

const index = (...values: unknown[]) => createHash("sha256").update(JSON.stringify(values)).digest("hex");
const messageId = (...values: unknown[]) => `oc-${index(...values)}`;
const matchingRoute = (route: Route, session: Session, jobId: string | null) =>
  route.session.key === session.key &&
  (session.agentId === undefined || route.session.agentId === undefined || route.session.agentId === session.agentId) &&
  (route.conversation.origin === "cron" ? route.conversation.jobId : null) === jobId;
const repeatWindowMs = 60000, repeatHoldMs = 10000;
const unrepresentable = (error: unknown) => error instanceof OpenClawError && error.code === "openclaw_app_event_unrepresentable";
/** Deterministic refusals of one history message. Rereading that history can
 * never succeed, so recovery skips the message and still commits its cursor.
 * RPC, page and unknown-outcome failures are not in this set: they abort. */
const messageLocal = new Set(["openclaw_app_event_unrepresentable", "openclaw_unsafe_artifact_url", "openclaw_invalid_artifact"]);
const isMessageLocal = (error: unknown) => error instanceof OpenClawError && error.outcome === "rejected" && messageLocal.has(error.code);
const loneSurrogate = (char: string) => /^[\uD800-\uDFFF]$/.test(char);
/** The relay's scalar rule: min-max code points, none a lone surrogate. */
const scalars = (value: string, min: number, max: number) => {
  const chars = Array.from(value);
  return chars.length >= min && chars.length <= max && !chars.some(loneSurrogate);
};
/** The app event `id` rule: 1-200 scalars, no lone surrogate (relay conversation-protocol `id`). */
const representableId = (value: string) => scalars(value, 1, 200);
/** The prompt `body` rule (relay `text`) and the app's limit for a user row
 * (hermes_relay_wire.dart: app_to_hermes text over 4,096 runes fails the page). */
const textScalars = 4096;
/** An OpenClaw cron job ID longer than the descriptor's `id` rule is bounded to
 * a stable digest, so its conversation and every message in it stay valid. */
const cronJobId = (jobId: string) => representableId(jobId) ? jobId : `oc-job-${index("cron-job", jobId)}`;
/** The card for a request whose command cannot be a prompt body. It shows the
 * start only and is never answerable, so nothing unseen can be approved from
 * the phone. Like every card, it keeps this body (see `cardBody`).
 * Fixed English text, like the option labels. */
const approvalPreviewScalars = 1000;
const approvalNote = { head: "This request is too long to answer here. Answer it in OpenClaw.", tail: "You can't answer this here. Answer it in OpenClaw.\nIt waits there until it is answered or expires." };
function closedApprovalBody(shown: string, hidden: number) {
  const tail = hidden > 0 ? `${hidden.toLocaleString("en-US")} more characters are not shown.\n${approvalNote.tail}` : approvalNote.tail;
  return [approvalNote.head, ...(shown ? [hidden > 0 ? `${shown}…` : shown] : []), tail].join("\n\n");
}
/** A cut by grapheme cluster where the clusters fit, else by code point: a
 * surrogate pair is never split. Lone surrogates become U+FFFD. */
function previewOf(chars: readonly string[], budget: number) {
  // Grapheme boundaries up to `budget` depend only on what precedes them and
  // the next code point, so segmenting budget+1 code points is exact.
  let taken = 0;
  for (const { segment } of new Intl.Segmenter("en", { granularity: "grapheme" }).segment(chars.slice(0, budget + 1).join(""))) {
    const size = Array.from(segment).length;
    if (taken + size > budget) break;
    taken += size;
  }
  const kept = chars.slice(0, taken || budget);
  return { shown: kept.map(c => loneSurrogate(c) ? "\uFFFD" : c).join(""), count: kept.length };
}
function unrepresentableApprovalBody(command: string) {
  const chars = Array.from(command);
  // The budget is what the note leaves at its longest (every character hidden,
  // plus the cut's "…"), so the body always fits a prompt for any command.
  const budget = Math.max(0, Math.min(approvalPreviewScalars, textScalars - Array.from(closedApprovalBody("", chars.length)).length - 3));
  const { shown, count } = previewOf(chars, budget);
  return closedApprovalBody(shown, chars.length - count);
}
/** The relay's `content` rule for a row: at most 10,000 code points and 10,000
 * UTF-16 units, at most 32 KiB, no lone surrogate. */
const rowScalars = 10000, rowUnits = 10000, rowBytes = 32768;
const utf8 = (value: string) => Buffer.byteLength(value, "utf8");
/** The Gateway's denial text for its row, word for word. A lone surrogate
 * becomes U+FFFD. A longer text is cut by grapheme cluster (by code point for
 * one giant cluster) and ends in "…": it is an error message, not a command,
 * so a cut cannot approve anything unseen. */
function denialRowText(reason: string) {
  const clean = Array.from(reason, c => loneSurrogate(c) ? "\uFFFD" : c).join("");
  if (Array.from(clean).length <= rowScalars && clean.length <= rowUnits && utf8(clean) <= rowBytes) return { text: clean, shortened: false };
  // Leave room for the "…": one code point, one UTF-16 unit, three bytes.
  let scalars = rowScalars - 1, units = rowUnits - 1, bytes = rowBytes - 3, kept = "";
  const take = (part: string) => {
    const size = { scalars: Array.from(part).length, units: part.length, bytes: utf8(part) };
    if (size.scalars > scalars || size.units > units || size.bytes > bytes) return false;
    scalars -= size.scalars; units -= size.units; bytes -= size.bytes; kept += part; return true;
  };
  for (const { segment } of new Intl.Segmenter("en", { granularity: "grapheme" }).segment(clean)) if (!take(segment)) break;
  if (!kept) for (const char of clean) if (!take(char)) break;
  return { text: `${kept}…`, shortened: true };
}
const approvalCommand = (approval: Approval) => typeof approval.request?.command === "string" ? approval.request.command : "OpenClaw approval";
/** Strip only transport identity/lifetime fields at the request root. Nested
 * policy objects (including their IDs) and unknown fields remain significant. */
function repeatFingerprint(request: Record<string, unknown>) {
  const ignored = new Set(["id", "createdAt", "createdAtMs", "updatedAt", "updatedAtMs", "timestamp", "timestampMs", "expiresAt", "expiresAtMs", "toolCallId"]);
  const canonical = (value: unknown): unknown => Array.isArray(value) ? value.map(canonical) : object(value)
    ? Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])])) : value;
  return JSON.stringify(canonical(Object.fromEntries(Object.entries(request).filter(([key]) => !ignored.has(key)))));
}
export interface AdapterOptions {
  /** Approval deadlines use epoch milliseconds; scheduling uses milliseconds. */
  clock?: { now(): number; schedule(fn: () => void, ms: number): unknown; cancel(handle: unknown): void };
  client: OpenClawClient; dataDir: string; gatewayId: string; channelId?: string;
  /** Post-commit hint only. events() is the durable source for app catch-up. */
  publish: (delivery: OutboundDelivery) => void;
  finals?: Pick<FinalDelivery, "routes" | "byMessage" | "byRemote" | "remember"> & {
    commit: (...args: Parameters<FinalDelivery["commit"]>) => void;
    refuseShort: (delivery: OutboundDelivery) => boolean;
  };
  transient?: (gatewayId: string, event: unknown) => void;
  /** The host's private media owner validates the app action and reads bytes. */
  readUpload?: (action: Extract<ConversationAction, { type: "send_media" }>) => Promise<{ bytes: Uint8Array; mime: string; filename: string; metadata: MediaMetadata }>;
  historyGap?: (conversationId: string, code: "openclaw_history_unmapped") => void;
  saveMedia?: (media: IncomingMedia) => Promise<MediaMetadata>;
}
export interface HistoryPage { activeRunIds?: readonly string[]; messages: readonly unknown[]; hasMore: boolean; nextOffset: number | null; olderCursor: string | null; newerCursor: string | null; deltaCursor: string | null; reset: boolean }

/** An engine adapter, not a second authorization layer. The owning AppPort must
 * authorize device/generation/capability and exact address before calling it. */
export class OpenClawAdapter {
  private readonly store: AdapterState;
  private queue = Promise.resolve();
  private recoveryQueued = false;
  private recoveryAll = false;
  private readonly recoverySessions = new Map<string, Session>();
  private readonly latestMessages = new Map<string, DurableEvent>();
  private readonly historyRetry = new Set<string>();
  private readonly metadataWrites = new Map<Route, Promise<void>>();
  private closed = false;
  private repeatTimer: unknown;
  private readonly clock: NonNullable<AdapterOptions["clock"]>;
  private readonly removeEvent;
  private readonly removeReady;
  private readonly inflight = new Map<string, Promise<AcceptedAction>>();
  constructor(private readonly options: AdapterOptions) {
    this.clock = options.clock ?? {
      now: () => Date.now(),
      schedule: (fn, ms) => { const handle = setTimeout(fn, ms); handle.unref(); return handle; },
      cancel: handle => clearTimeout(handle as ReturnType<typeof setTimeout> | undefined),
    };
    check(/^gw-[A-Za-z0-9._-]+$/.test(options.gatewayId), "openclaw_invalid_gateway");
    this.store = new AdapterState(options.dataDir, options.gatewayId, options.channelId, deliveries => {
      for (const { event } of deliveries) this.latestMessages.set(index(event.conversationId, event.messageId), event);
    });
    for (const route of options.finals?.routes() ?? []) {
      const { session, conversation } = route;
      const jobId = conversation.origin === "cron" ? conversation.jobId : null;
      if (!Object.values(this.state.routes).some(existing => existing.conversation.conversationId === conversation.conversationId ||
          matchingRoute(existing, session, jobId))) {
        this.state.routes[index(session.key, session.agentId ?? "", jobId)] = route;
      }
    }
    for (const { event } of this.state.deliveries) this.latestMessages.set(index(event.conversationId, event.messageId), event);
    if (this.store.restoreLegacyRoot()) this.client.log("openclaw_root_route_restored");
    this.reconcileSealedRuns();
    this.removeEvent = options.client.onEvent(event => {
      if (event.event === "session.message" && object(event.payload) && text(event.payload.sessionKey ?? event.payload.key)) {
        const p = event.payload;
        this.scheduleRecovery({ key: String(p.sessionKey ?? p.key), ...(text(p.agentId) ? { agentId: p.agentId } : {}) });
      } else if (["connector.gap", "sessions.changed", "session.message", "sessions.updated"].includes(event.event)) this.scheduleRecovery();
      else this.enqueue(() => this.handle(event));
    });
    this.removeReady = options.client.onReady(reconnect => { if (reconnect) this.scheduleRecovery(); });
  }
  private get state() { return this.store.value; }
  private get client() { return this.options.client; }
  private async operation<T>(work: () => Promise<T>): Promise<T> {
    this.client.log("openclaw_action_started");
    try { const value = await work(); this.client.log("openclaw_action_ok"); return value; }
    catch (error) {
      this.client.failure(error instanceof OpenClawError && error.outcome === "unknown" ? "openclaw_action_unknown" : "openclaw_action_failed", error);
      throw error;
    }
  }
  private enqueue(work: () => Promise<void>) {
    const pending = this.queue.then(async () => { if (!this.closed) await work(); });
    this.queue = pending.catch(error => {
      this.client.failure(error instanceof OpenClawError && error.code === "openclaw_unknown_event" ? "openclaw_unknown_event" : error instanceof OpenClawError && error.outcome === "unknown" ? "openclaw_recovery_unknown" : "openclaw_recovery_failed", error);
    });
    return pending;
  }
  private scheduleRecovery(session?: Session) {
    if (session) this.recoverySessions.set(index(session.key, session.agentId ?? ""), session);
    else this.recoveryAll = true;
    this.queueRecovery();
  }
  private queueRecovery() {
    if (this.recoveryQueued) { this.client.log("openclaw_import_coalesced"); return; }
    this.recoveryQueued = true;
    this.enqueue(async () => {
      const sessions = this.recoveryAll ? undefined : [...this.recoverySessions.values()];
      this.recoveryAll = false; this.recoverySessions.clear();
      try { await this.recover(sessions); }
      finally {
        this.recoveryQueued = false;
        // Hints arriving during an RPC belong to the next snapshot, including
        // a hint for the same session. A gap always widens recovery to all.
        if (!this.closed && (this.recoveryAll || this.recoverySessions.size)) this.queueRecovery();
      }
    });
  }
  async idle() { await this.queue; }
  async refresh() { this.enqueue(() => this.recover()); await this.idle(); }
  async start() {
    try { await this.client.start(); await this.enqueue(() => this.recover()); await this.idle(); }
    catch (error) { this.client.failure(error instanceof OpenClawError && error.outcome === "unknown" ? "openclaw_import_unknown" : "openclaw_import_failed", error); throw error; }
  }
  updateBusy(): boolean { return this.inflight.size > 0 || Object.values(this.state.runs).some(run => !run.terminal); }
  conversations(): ConversationDescriptor[] { return Object.values(this.state.routes).map(r => structuredClone(r.conversation)); }
  events(after = 0) { return this.store.events(after); }
  deliveries(after = 0): OutboundDelivery[] { return this.store.deliveries(after); }
  get importedThrough() { return this.store.importedThrough; }
  deliveriesForImport(after: number): OutboundDelivery[] {
    try { this.store.prepareJournal(); }
    catch (error) {
      // Keep live deliveries available to SQLite while the private journal
      // retries. Opening a journal after restart still checks its directory.
      this.client.reportJournalFailure("openclaw_delivery_failed", error);
      return [...this.deliveries(after), ...this.store.pendingDeliveries(after)];
    }
    return this.deliveries(after);
  }
  compact(importedThrough: number) { this.store.compact(importedThrough); }
  reviewPrompt(id: string): Omit<ReviewedPrompt, "owner"> {
    const approval = Object.values(this.state.approvals).find(a => a.messageId === id);
    check(approval?.request, "openclaw_approval_review_unavailable");
    const route = this.route(approval.conversationId), event = this.latest(route, id);
    check(event?.metadata.contentKind === "prompt", "openclaw_prompt_not_found");
    return { binding: this.state.gatewayId, channelId: route.conversation.channelId, conversationId: route.conversation.conversationId,
      promptMessageId: id, promptId: approval.appPromptId, body: event.content, options: [...event.metadata.prompt.options],
      action: { method: approval.kind === "exec" ? "exec.approval.resolve" : "approval.resolve", ...(approval.kind === "exec" ? {} : { kind: approval.kind }), id: approval.id, request: structuredClone(approval.request), decisions: [...approval.options] } };
  }
  /** Lossless open message data is private; never stuff it into frozen v3 keys. */
  richMessage(runId: string, sessionKey: string): unknown { return structuredClone(this.state.runs[index(runId, sessionKey)]?.message); }
  private route(id: string) {
    const result = Object.values(this.state.routes).find(r => r.conversation.conversationId === id);
    check(result && result.conversation.lifecycle === "active", "openclaw_conversation_not_found"); return result;
  }
  private address(route: Route) { return { sessionKey: route.session.key, ...(route.session.agentId ? { agentId: route.session.agentId } : {}) }; }
  private keyAddress(route: Route) { return { key: route.session.key, ...(route.session.agentId ? { agentId: route.session.agentId } : {}) }; }
  private ensure(session: Session, origin: ConversationDescriptor["origin"] = "agent_thread", remoteJobId: string | null = null): Route {
    const jobId = remoteJobId === null ? null : cronJobId(remoteJobId);
    // Creation may omit agentId; a later list/event can fill that same address.
    const matches = Object.values(this.state.routes).filter(route => matchingRoute(route, session, jobId));
    check(matches.length <= 1, "openclaw_ambiguous_session");
    if (matches[0]) {
      const route = matches[0]; route.session = { ...route.session, ...session };
      if (!route.deferredPatch && route.conversation.lifecycle === "active" && session.label !== undefined && session.label !== route.conversation.title)
        route.conversation = { ...route.conversation, title: session.label, revision: route.conversation.revision + 1, updatedAt: Date.now() };
      return route;
    }
    const key = index(session.key, session.agentId ?? "", jobId), saved = this.state.routes[key];
    if (saved) { saved.session = { ...saved.session, ...session }; return saved; }
    check(Object.keys(this.state.routes).length < 4096, "openclaw_conversation_quota");
    const now = Date.now(), id = crypto.randomUUID();
    const route: Route = { session, conversation: { gatewayId: this.state.gatewayId, channelId: this.state.channelId, conversationId: id, threadId: id, legacyChannelId: null, parentConversationId: null, title: session.label ?? null, origin, jobId, lifecycle: "active", createdAt: now, updatedAt: now, revision: 1 } };
    if (jobId !== remoteJobId) this.client.log("openclaw_cron_job_id_bounded");
    this.state.routes[key] = route; return route;
  }
  private session(value: unknown): Session {
    // 2026.10.5 sessions.list rows carry key/sessionId directly.
    check(object(value) && text(value.key), "openclaw_invalid_session");
    check(value.agentId === undefined || text(value.agentId));
    check(value.sessionId === undefined || text(value.sessionId));
    check(value.label === undefined || value.label === null || typeof value.label === "string");
    const label = value.label ?? value.displayName ?? value.derivedTitle;
    // A title is 1-120 well-formed scalars (relay `title`). A cut derived title
    // can end in a lone surrogate; an empty label is no title at all.
    const title = typeof label === "string" ? Array.from(label).slice(0, 120).map(c => loneSurrogate(c) ? "\uFFFD" : c).join("") || null : undefined;
    return { key: value.key, ...(text(value.agentId) ? { agentId: value.agentId } : {}), ...(text(value.sessionId) ? { sessionId: value.sessionId } : {}), ...(title !== undefined ? { label: title } : value.label === null ? { label: null } : {}) };
  }
  async list(offset = 0, limit = 100): Promise<{ conversations: ConversationDescriptor[]; nextOffset: number | null }> {
    check(integer(offset) && integer(limit) && limit > 0 && limit <= 100, "openclaw_invalid_page");
    const reply = await this.client.request("sessions.list", { offset, limit, includeDerivedTitles: true });
    check(object(reply) && Array.isArray(reply.sessions), "openclaw_invalid_sessions");
    const routes = reply.sessions.map(s => this.ensure(this.session(s))); this.store.save();
    return { conversations: routes.map(r => structuredClone(r.conversation)), nextOffset: routes.length === limit ? offset + limit : null };
  }
  async create(input: { label?: string; model?: string; agentId?: string; idempotencyKey: string }, conversationId?: string) {
    return this.operation(async () => {
      check(conversationId === undefined || isV3Contract("DeviceRegistrationRequest", { deviceId: conversationId }), "openclaw_invalid_conversation");
      // Session creation also bumps the Gateway's global access revision.
      check(this.canCreateConversation(), "openclaw_metadata_pending");
      const reply = await this.client.request("sessions.create", { ...input, key: `unbound:${input.idempotencyKey}` });
      // The pinned handler returns {ok,key,sessionId,entry,resolved}, not {session}.
      check(object(reply) && reply.ok === true && object(reply.entry), "openclaw_invalid_session");
      const route = this.ensure(this.session({ ...reply.entry, key: reply.key, sessionId: reply.sessionId, ...(input.agentId ? { agentId: input.agentId } : {}) }), "user");
      if (conversationId !== undefined) {
        check(!Object.values(this.state.routes).some(r => r !== route && r.conversation.conversationId === conversationId), "openclaw_conversation_conflict");
        // Hosted bindings advertise this legacy root before an OpenClaw
        // session exists. Attaching its first session must retain that address.
        const root = conversationId === this.state.channelId;
        route.conversation = { ...route.conversation, conversationId, threadId: root ? null : conversationId,
          legacyChannelId: root ? conversationId : null, origin: root ? "legacy" : route.conversation.origin };
        if (root) this.client.log("openclaw_root_route_preserved");
      }
      this.store.save();
      await this.client.request("sessions.messages.subscribe", this.keyAddress(route));
      return structuredClone(route.conversation);
    });
  }
  async rename(conversationId: string, label: string | null) {
    return this.operation(async () => {
      check(label === null || [...label].length <= 120, "openclaw_invalid_title");
      const route = this.route(conversationId);
      await this.patchMetadata(route, { label });
      route.conversation = { ...route.conversation, title: label, revision: route.conversation.revision + 1, updatedAt: Date.now() }; this.store.save();
      return structuredClone(route.conversation);
    });
  }
  /** Hide is local and durable. Never destroy the owner's OpenClaw transcript. */
  hide(conversationId: string) {
    const route = this.route(conversationId);
    route.conversation = { ...route.conversation, title: null, jobId: null, lifecycle: "deleted", revision: route.conversation.revision + 1, updatedAt: Date.now() };
    this.store.save(); return structuredClone(route.conversation);
  }
  async setModel(conversationId: string, model: string | null) { return this.operation(() => this.patchMetadata(this.route(conversationId), { model })); }
  canCreateConversation() { return !this.approvalWaiting(); }
  private approvalWaiting() {
    // The pinned Gateway revision is global. A resolve ACK precedes the
    // waiter's authority check, so only tool/run settlement releases metadata.
    return Object.values(this.state.approvals).some(a => a.expiresAt > this.clock.now() &&
      !a.executionOutcomeKnown && !a.executionFailure);
  }
  private async patchMetadata(route: Route, patch: NonNullable<Route["deferredPatch"]>) {
    route.deferredPatch = { ...route.deferredPatch, ...patch }; this.store.save();
    if (this.approvalWaiting()) { this.client.log("openclaw_metadata_deferred"); return; }
    await this.writeMetadata(route);
  }
  private async writeMetadata(route: Route) {
    // Serialize RPCs per route: an older in-flight ACK cannot overwrite or
    // clear the revision admitted while that request was pending.
    const previous = this.metadataWrites.get(route) ?? Promise.resolve();
    const work = previous.then(async () => {
      if (this.approvalWaiting() || !route.deferredPatch || route.conversation.lifecycle !== "active") return;
      const patch = route.deferredPatch;
      try {
        await this.client.request("sessions.patch", { ...this.keyAddress(route), ...patch });
        if (route.deferredPatch === patch) delete route.deferredPatch;
        this.store.save(); this.client.log("openclaw_metadata_flushed");
      } catch (error) { this.client.failure("openclaw_metadata_failed", error); throw error; }
    });
    // A rejected write is reported to its caller. Its pending revision remains
    // durable and a later explicit flush may reconcile it through the same RPC.
    this.metadataWrites.set(route, work);
    try { await work; }
    finally { if (this.metadataWrites.get(route) === work) this.metadataWrites.delete(route); }
  }
  private async flushMetadata() {
    if (this.approvalWaiting()) return;
    for (const route of Object.values(this.state.routes)) if (route.deferredPatch) await this.writeMetadata(route);
  }
  private settleRun(route: Route, runId?: string, live = false, aliases: readonly string[] = [], clearTransient = true) {
    const active = Object.values(this.state.runs).some(run => run.conversationId === route.conversation.conversationId && !run.terminal);
    // Some approvals precede the send ACK/status. Only a live terminal with no
    // other active run can settle those; replayed old history cannot do so.
    for (const approval of Object.values(this.state.approvals)) if (approval.conversationId === route.conversation.conversationId &&
      (!runId || approval.runId === runId || approval.runId !== undefined && aliases.includes(approval.runId) || live && !approval.runId && !active)) approval.executionOutcomeKnown = true;
    if (active || !clearTransient) return;
    this.options.transient?.(this.state.gatewayId, { version: 2, type: "transient_status_clear", channelId: route.conversation.channelId, conversationId: route.conversation.conversationId });
  }
  private reconcileSealedRuns() {
    const finals = this.options.finals;
    if (!finals) return;
    const settled = new Map<string, string[]>();
    for (const run of Object.values(this.state.runs)) {
      if (!run.runId || run.terminal && !run.outcomeUnknown ||
          !finals.byMessage(run.conversationId, messageId("run", run.runId, run.sessionKey))) continue;
      run.terminal = true;
      delete run.outcomeUnknown;
      const ids = settled.get(run.conversationId) ?? [];
      ids.push(run.runId);
      settled.set(run.conversationId, ids);
    }
    if (!settled.size) return;
    for (const route of Object.values(this.state.routes)) {
      const ids = settled.get(route.conversation.conversationId);
      if (ids) this.settleRun(route, ids[0]!, false, ids, false);
    }
    this.store.save();
    this.client.log("openclaw_run_reconciled", [...settled.values()].reduce((total, runs) => total + runs.length, 0));
  }
  async models() { return this.client.request("models.list", {}); }
  async history(conversationId: string, page: { offset?: number; cursor?: string; limit?: number } = {}): Promise<HistoryPage> {
    check(!(page.cursor !== undefined && page.offset !== undefined), "openclaw_invalid_page");
    check(page.limit === undefined || integer(page.limit) && page.limit > 0 && page.limit <= 100, "openclaw_invalid_page");
    check(page.offset === undefined || integer(page.offset), "openclaw_invalid_page");
    // 2026.10.5 only accepts sessionId with an anchored messageId request.
    // Ordinary and cursor pages must use the live session address alone.
    const route = this.route(conversationId), reply = await this.client.request("chat.history", { ...this.address(route), limit: 100, ...page });
    check(object(reply), "openclaw_invalid_history");
    if (reply.kind === "reset") return { messages: [], hasMore: false, nextOffset: null, olderCursor: null, newerCursor: null, deltaCursor: null, reset: true };
    check(Array.isArray(reply.messages) && (reply.hasMore === undefined || typeof reply.hasMore === "boolean") && (reply.nextOffset === undefined || reply.nextOffset === null || integer(reply.nextOffset)), "openclaw_invalid_history");
    for (const key of ["olderCursor", "newerCursor", "deltaCursor"]) check(reply[key] === undefined || reply[key] === null || text(reply[key]), "openclaw_invalid_history");
    const active = object(reply.sessionInfo) ? reply.sessionInfo.activeRunIds : undefined;
    check(active === undefined || Array.isArray(active) && active.every(text), "openclaw_invalid_run_ownership");
    check(reply.inFlightRun === undefined || reply.inFlightRun === null || object(reply.inFlightRun) && text(reply.inFlightRun.runId), "openclaw_invalid_run_ownership");
    // Missing activeRunIds is unknown, not evidence that a run succeeded or
    // stopped. inFlightRun is an additional owner, even when the list is empty.
    const activeRunIds = Array.isArray(active) ? [...active as string[], ...(object(reply.inFlightRun) ? [String(reply.inFlightRun.runId)] : [])] : undefined;
    return { ...(activeRunIds ? { activeRunIds } : {}), messages: reply.messages, hasMore: reply.hasMore === true, nextOffset: typeof reply.nextOffset === "number" ? reply.nextOffset : null, olderCursor: typeof reply.olderCursor === "string" ? reply.olderCursor : null, newerCursor: typeof reply.newerCursor === "string" ? reply.newerCursor : null, deltaCursor: typeof reply.deltaCursor === "string" ? reply.deltaCursor : null, reset: false };
  }
  private async recover(sessions?: readonly Session[]) {
    this.client.log("openclaw_import_started");
    this.reconcileSealedRuns();
    const matches = (route: Route) => !sessions || sessions.some(s => s.key === route.session.key && (!s.agentId || !route.session.agentId || s.agentId === route.session.agentId));
    // A previously unseen hint still needs discovery. Ordinary hints for known
    // sessions never reload another session's transcript.
    if (!sessions || sessions.some(s => !Object.values(this.state.routes).some(r => r.session.key === s.key && (!s.agentId || !r.session.agentId || s.agentId === r.session.agentId)))) {
      await this.client.request("sessions.subscribe", {});
      let offset: number | null = 0;
      while (offset !== null) { const page = await this.list(offset); offset = page.nextOffset; }
    }
    for (const route of Object.values(this.state.routes)) {
      if (!matches(route) || route.conversation.lifecycle === "deleted" || route.conversation.origin === "cron") continue;
      await this.client.request("sessions.messages.subscribe", this.keyAddress(route));
      await this.recoverHistory(route);
    }
    const pending = await this.client.request("exec.approval.list", {});
    check(Array.isArray(pending), "openclaw_invalid_approvals");
    await this.processApprovalRepeats();
    for (const approval of pending) await this.approvalRequested(approval);
    for (const approval of Object.values(this.state.approvals)) {
      const route = Object.values(this.state.routes).find(r => r.conversation.conversationId === approval.conversationId)!;
      const previous = this.latest(route, approval.messageId);
      if (approval.state === "outcome_unknown" && previous?.metadata.contentKind === "prompt" && previous.metadata.prompt.state !== "outcome_unknown") this.promptEdit(approval);
    }
    this.expireApprovals(); this.store.save(); this.armRepeatTimer();
    await this.flushMetadata();
    this.client.log("openclaw_import_ok");
  }
  private async recoverHistory(route: Route) {
    const conversationId = route.conversation.conversationId;
    this.historyRetry.delete(conversationId);
    // Capture owners before awaiting history: a send admitted while the RPC is
    // pending must not be settled using a snapshot older than its admission.
    const owners = Object.values(this.state.runs).filter(r => r.sessionKey === route.session.key && !r.terminal);
    let request: { offset: number } | { cursor: string } = route.historyCursor ? { cursor: route.historyCursor } : { offset: 0 };
    let cursor: string | null = null, ownership: readonly string[] | undefined;
    const cursors = new Set<string>();
    while (true) {
      this.client.log("cursor" in request ? "openclaw_history_delta_started" : "openclaw_history_full_started");
      const page = await this.history(conversationId, request);
      if (page.reset) {
        check("cursor" in request, "openclaw_invalid_history_page");
        request = { offset: 0 }; cursor = null;
        delete route.historyCursor; this.store.save();
        this.client.log("openclaw_history_cursor_reset"); continue;
      }
      ownership = page.activeRunIds;
      for (const message of page.messages) {
        try { await this.reconcileHistory(route, message); }
        catch (error) {
          // A skip is final, so the cursor still advances (no historyRetry).
          if (!isMessageLocal(error)) throw error;
          this.client.failure("openclaw_history_message_skipped", error);
        }
      }
      this.client.log("openclaw_history_page_ok", page.messages.length);
      cursor = page.deltaCursor ?? cursor;
      if (!page.hasMore) break;
      if ("cursor" in request) {
        check(page.newerCursor && page.newerCursor !== request.cursor && !cursors.has(page.newerCursor), "openclaw_invalid_history_page");
        cursors.add(page.newerCursor); request = { cursor: page.newerCursor };
      } else {
        check(page.nextOffset !== null && page.nextOffset > request.offset, "openclaw_invalid_history_page");
        request = { offset: page.nextOffset };
      }
    }
    if (cursor && !this.historyRetry.has(conversationId)) route.historyCursor = cursor;
    if (!ownership && owners.some(run => !run.terminal && this.state.runs[index(run.runId, run.sessionKey)] === run)) this.client.log("openclaw_run_ownership_unknown");
    if (ownership) for (const run of owners) {
      if (!run.runId || run.terminal || ownership.includes(run.runId) || this.state.runs[index(run.runId, run.sessionKey)] !== run) continue;
      run.terminal = true; run.outcomeUnknown = true;
      // Close only an existing partial row. Ownership absence cannot fabricate
      // a successful assistant reply for a pre-token failure or abort.
      const target = Object.values(this.state.routes).find(r => r.conversation.conversationId === run.conversationId)!;
      if (this.latest(target, messageId("run", run.runId, run.sessionKey))) this.emitRunText(target, run, run.runId, run.content, "silent", { version: 2, contentKind: "text", textFormat: "markdown", interrupted: true });
      this.settleRun(target, run.runId); this.client.log("openclaw_run_outcome_unknown");
    }
    this.store.save();
  }
  private async reconcileHistory(route: Route, value: unknown) {
    if (!object(value)) {
      this.historyRetry.add(route.conversation.conversationId);
      this.client.log("openclaw_history_unmapped");
      this.options.historyGap?.(route.conversation.conversationId, "openclaw_history_unmapped"); return;
    }
    // A resolve ACK and the waiting tool's execution outcome are separate facts.
    await this.reconcileApprovalFailure(route, value);
    // Tool and system rows stay in the full history, not empty phone bubbles.
    if (!["user", "assistant"].includes(String(value.role))) return;
    // A tool-call assistant row is not the final reply for its run. Marking it
    // terminal here would hide the later answer during history-only recovery.
    const blocks = displayBlocks(value);
    if (value.role === "assistant" && (value.stopReason === "toolUse" || value.stopReason === "tool_use" || blocks.some(b => b.type === "toolCall"))) return;
    const emptyAssistant = value.role === "assistant" && !displayText(value).trim() && !blocks.some(isMediaBlock);
    if (emptyAssistant && !this.options.finals) return;
    const meta = object(value.__openclaw) ? value.__openclaw : {};
    const remoteId = text(meta.id) ? meta.id : text(value.id) ? value.id : undefined;
    if (!remoteId) {
      if (emptyAssistant) return;
      this.historyRetry.add(route.conversation.conversationId);
      this.client.log("openclaw_history_unmapped");
      this.options.historyGap?.(route.conversation.conversationId, "openclaw_history_unmapped"); return;
    }
    const automation = object(value.openclawAutomation) && value.openclawAutomation.kind === "cron" ? value.openclawAutomation : undefined;
    const forwarded = object(value.provenance) && value.provenance.kind === "internal_system" && value.provenance.sourceTool === "cron" ? value.provenance : undefined;
    const source = automation ?? forwarded;
    const provenance = source && text(source.jobId) && text(source.runId) ? source : undefined;
    const runId = text(meta.runId) ? meta.runId : provenance ? String(provenance.runId) : text(value.runId) ? value.runId : undefined;
    // ensure() bounds an over-long jobId, so the cron conversation stays valid.
    const cron = provenance ? { jobId: String(provenance.jobId) } : runId ? this.state.cronRuns[index(runId)] : undefined;
    const target = !cron ? route : emptyAssistant
      ? Object.values(this.state.routes).find(candidate => matchingRoute(candidate, route.session, cronJobId(cron.jobId)))
      : this.ensure(route.session, "cron", cron.jobId);
    if (!target) return;
    // buildRunUserTurnIdempotencyKey in 2026.10.5 appends ':user' to the
    // chat.send key. It is a transcript identity, not a second phone message.
    const inputKey = value.role === "user" && text(meta.idempotencyKey) ? meta.idempotencyKey : undefined;
    const suffixed = inputKey?.endsWith(":user") ? inputKey.slice(0, -5) || undefined : inputKey;
    // Phone message IDs always fit. A longer remote key is not one of ours, so
    // the row takes its history identity and still shows in full.
    const clientId = suffixed !== undefined && representableId(suffixed) ? suffixed : undefined;
    const id = clientId ?? (runId && value.role === "assistant" ? messageId("run", runId, route.session.key) : messageId("history", route.session.sessionId ?? "", remoteId));
    const existing = this.latest(target, id);
    const run = runId ? this.state.runs[index(runId, route.session.key)] : undefined;
    const longFinal = value.role === "assistant" && this.options.finals && !fitsOneEvent(displayText(value)) &&
      value.stopReason !== "aborted" && value.stopReason !== "error";
    const candidate = value.role === "assistant" ? this.sealedFinal(target, id, remoteId) : undefined;
    const conflictingRemote = candidate && this.conflictsWithDraftRemote(target, id, remoteId);
    const seal = longFinal || !conflictingRemote ? candidate : undefined;
    if (emptyAssistant && !seal) return;
    if (longFinal && !seal && run?.conversationId === target.conversation.conversationId && run.terminal && !run.outcomeUnknown) {
      // Stop can settle the run before the first row exists.
      if (!await this.emitMedia(target, id, value)) this.historyRetry.add(route.conversation.conversationId);
      return;
    }
    const remoteKey = index(target.conversation.conversationId, id);
    if (!seal && !longFinal && !conflictingRemote) this.state.remoteMessages[remoteKey] = remoteId;
    // A skip is deterministic and final: a later full read neither logs nor
    // settles that message again.
    const skipKey = index(target.conversation.conversationId, id);
    if (!seal && this.state.skippedMessages?.[skipKey]) return;
    // A media-only row has no text row to find; its attachments are its record.
    if (!seal && (existing || !displayText(value)) && (!runId || run?.terminal && !run.outcomeUnknown)) {
      try { if (existing?.metadata.contentKind !== "media" && !await this.emitMedia(target, id, value, existing?.direction ?? (value.role === "assistant" ? "hermes_to_app" : "app_to_hermes"))) this.historyRetry.add(route.conversation.conversationId); }
      catch (error) { if (!isMessageLocal(error)) throw error; this.skipMessage(skipKey, error); }
      return;
    }
    const content = this.messageText(value), direction = value.role === "assistant" ? "hermes_to_app" : "app_to_hermes";
    let headId = id;
    // A refusal of this message's text or media must not strand its run: the
    // run still closes below, then the skip is reported.
    let skipped: { error: unknown } | undefined;
    let committedLong = false;
    try {
      if (seal) {
        this.replayFinal(target, seal, id, content, remoteId);
        headId = seal.headId;
      }
      else if (longFinal) {
        this.checkFinalRemote(target, id, remoteId);
        headId = this.commitLongFinal(target, id, content, remoteId, run === undefined);
        committedLong = true;
      }
      else this.emit(target, id, content, direction, value.role === "assistant" ? "final" : "silent");
    }
    catch (error) { if (!isMessageLocal(error)) throw error; skipped = { error }; }
    try { if (!await this.emitMedia(target, headId, value, direction)) this.historyRetry.add(route.conversation.conversationId); }
    catch (error) { if (!isMessageLocal(error)) throw error; skipped ??= { error }; }
    const aliases = seal || committedLong ? this.settleFinalAliases(target, seal?.headId ?? headId, runId) : [];
    if (runId && value.role === "assistant" && (!seal || run && (!run.terminal || run.outcomeUnknown))) {
      // History is the confirmed final: it settles an unknown outcome on purpose.
      const { outcomeUnknown: _confirmed, ...kept }: Partial<Run> = run ?? {};
      this.state.runs[index(runId, route.session.key)] = { ...kept, conversationId: target.conversation.conversationId, sessionKey: route.session.key, runId, seq: kept.seq ?? -1, content, message: value, terminal: true };
      this.settleRun(target, runId, false, aliases); this.client.log("openclaw_run_reconciled");
    } else if (aliases.length) {
      this.settleRun(target, aliases[0], false, aliases); this.client.log("openclaw_run_reconciled");
    }
    if (skipped && seal) {
      this.store.save();
      this.client.failure("openclaw_history_message_skipped", skipped.error);
    }
    else if (skipped) this.skipMessage(skipKey, skipped.error);
    else this.store.save();
  }
  private skipMessage(key: string, error: unknown) {
    (this.state.skippedMessages ??= {})[key] = true; this.store.save();
    this.client.failure("openclaw_history_message_skipped", error);
  }
  private async reconcileApprovalFailure(route: Route, value: Record<string, unknown>) {
    if (value.role !== "toolResult" || value.toolName !== "exec") return;
    const body = displayText(value);
    const id = value.isError === true ? /^Exec denied \(gateway id=([A-Za-z0-9._:-]{1,128}), approval-request-failed\): /.exec(body)?.[1] : undefined;
    if (!id) {
      // Stock exec can return this while its approval waiter is still active.
      if (object(value.details) && value.details.status === "approval-pending") return;
      // A correlated result makes the speculative hold unnecessary. Never infer
      // execution from an assistant's prose or another tool's result.
      if (text(value.toolCallId)) for (const approval of Object.values(this.state.approvals)) {
        if (approval.kind === "exec" && approval.conversationId === route.conversation.conversationId && approval.request?.toolCallId === value.toolCallId && !approval.executionFailure) approval.executionOutcomeKnown = true;
      }
      await this.processApprovalRepeats(); return;
    }
    const approval = this.state.approvals[index(id)];
    if (!approval || approval.kind !== "exec" || approval.conversationId !== route.conversation.conversationId || approval.executionFailure ||
      text(approval.request?.toolCallId) && approval.request.toolCallId !== value.toolCallId) return;
    approval.executionFailure = "approval-request-failed";
    approval.failureEvidence = { observedAt: this.clock.now(), body };
    if (approval.repeatOf) {
      const source = this.state.approvals[index(approval.repeatOf)];
      if (source?.repeatWindow) this.failRepeat(source, body);
    } else if (approval.allowOnceAcceptedAt !== undefined && approval.selected === "allow-once") this.openRepeatWindow(approval);
    else if (!(approval.state === "submitted" && approval.selected === "allow-once")) this.showApprovalDenial(approval, body);
    this.store.save();
    this.client.failure("openclaw_approval_execution_failed", new OpenClawError("openclaw_approval_wait_failed"));
    await this.processApprovalRepeats();
  }
  /** The card closes with its body unchanged; the Gateway's denial reason is
   * one plain row under it. A repeat's failure (`failRepeat` from history)
   * carries B's text, with B's gateway id, under A's card: A is the card the
   * person answered, and B ran as its repeat. */
  private showApprovalDenial(approval: Approval, reason = approval.failureEvidence?.body) {
    this.closeApproval(approval);
    if (reason !== undefined) this.showDenialReason(approval, reason);
  }
  private closeApproval(approval: Approval) { approval.state = "response_window_closed"; this.promptEdit(approval); }
  /** Deliberately not a tool row (those stay off the phone): without it the
   * person never learns why a request they saw did not run. Shown once, and
   * silent: the card's own push already reached them. */
  private showDenialReason(approval: Approval, reason: string) {
    if (approval.hidden || approval.denialRefused) return;
    const route = Object.values(this.state.routes).find(r => r.conversation.conversationId === approval.conversationId);
    if (!route || route.conversation.lifecycle === "deleted") return;
    const id = messageId("approval-denial", approval.id);
    if (this.latest(route, id)) return;
    // Connectors 0.2.19-0.3.11 put this text into the card itself (the app
    // refused that edit). It is not repeated as a row for such a card.
    if (this.latest(route, approval.messageId)?.content === reason) return;
    const row = denialRowText(reason);
    try {
      this.emit(route, id, row.text, "hermes_to_app", "silent", { version: 2, contentKind: "text", textFormat: "plain" });
      if (row.shortened) this.client.log("openclaw_approval_denial_shortened");
    } catch (error) {
      if (!unrepresentable(error)) throw error;
      // The card is already closed. Refused once, refused on every retry.
      approval.denialRefused = true; this.store.save();
      this.client.failure("openclaw_approval_denial_unrepresentable", error);
    }
  }
  private openRepeatWindow(approval: Approval) {
    if (!approval.repeatWindow && approval.failureEvidence) {
      approval.repeatWindow = { expiresAt: approval.failureEvidence.observedAt + repeatWindowMs };
      this.store.save();
    }
  }
  private windowOpen(approval: Approval, now = this.clock.now()) {
    return !!approval.repeatWindow && !approval.repeatWindow.finished && !approval.repeatWindow.usedBy &&
      approval.selected === "allow-once" && approval.allowOnceAcceptedAt !== undefined && !approval.executionOutcomeKnown &&
      now >= approval.failureEvidence!.observedAt && now < approval.repeatWindow.expiresAt;
  }
  private failRepeat(source: Approval, body = source.failureEvidence?.body) {
    source.repeatWindow!.finished = true; this.showApprovalDenial(source, body); this.store.save();
    this.client.failure("openclaw_approval_repeat_failed", new OpenClawError("openclaw_approval_wait_failed"));
  }
  private async honourRepeat(source: Approval, approval: Approval) {
    // Persist consumption before dispatch. Neither a disconnect nor a restart
    // can replay this automatic decision or turn it into a grant for C.
    source.repeatWindow!.usedBy = approval.id;
    approval.repeatOf = source.id; approval.hidden = true; delete approval.heldRepeat;
    this.store.save();
    try {
      await this.resolveApproval(approval, "allow-once");
      this.client.log("openclaw_approval_repeat_honoured");
    } catch (error) {
      const unknown = !(error instanceof OpenClawError) || error.outcome === "unknown";
      approval.state = unknown ? "outcome_unknown" : "response_window_closed";
      this.client.failure(unknown ? "openclaw_approval_resolve_unknown" : "openclaw_approval_resolve_failed", error);
      if (unknown) {
        // B may have applied. Keep its claim consumed and close A's card
        // neutrally: a denial row would claim that B did not run.
        source.repeatWindow!.finished = true; this.closeApproval(source);
      } else this.failRepeat(source);
    }
    this.store.save();
  }
  private emitApproval(approval: Approval) {
    const route = this.route(approval.conversationId);
    const command = approvalCommand(approval);
    const notify = approval.state === "open" ? "needs_input" : "silent";
    // Only the command itself decides this flag: a refusal for any other
    // reason (the conversation, the event) still throws and is retried.
    if (!approval.unrepresentable && !scalars(command, 1, textScalars)) {
      // Never shorten an approvable command. The card shows its start and
      // stays closed on the phone; the request is answered in OpenClaw.
      approval.unrepresentable = true; this.store.save();
      this.client.log("openclaw_approval_unrepresentable");
    }
    const body = this.cardBody(route, approval);
    this.emit(route, approval.messageId, body, "hermes_to_app", notify, this.promptMetadata(approval, body));
  }
  /** A card's body never changes after it is first shown. The app refuses an
   * edit that changes it, and on E2E a changed body is a changed review, which
   * gets a new prompt version the phone never saw. So every edit reuses the
   * shown body; a card not yet shown gets the command, or the closed note. */
  private cardBody(route: Route, approval: Approval) {
    const shown = this.latest(route, approval.messageId);
    if (shown?.metadata.contentKind === "prompt") return shown.content;
    return approval.unrepresentable ? unrepresentableApprovalBody(approvalCommand(approval)) : approvalCommand(approval);
  }
  private releaseRepeat(approval: Approval) {
    delete approval.heldRepeat; delete approval.hidden;
    if (approval.expiresAt <= this.clock.now() && approval.state === "open") approval.state = "response_window_closed";
    const route = Object.values(this.state.routes).find(r => r.conversation.conversationId === approval.conversationId);
    if (route?.conversation.lifecycle === "active") this.emitApproval(approval);
    this.store.save(); this.client.log("openclaw_approval_repeat_released");
  }
  private async processApprovalRepeats() {
    // Any failure here still re-arms the timer, so later deadlines stay scheduled.
    try {
      const now = this.clock.now();
      for (const approval of Object.values(this.state.approvals)) {
        if (!approval.heldRepeat) continue;
        const source = this.state.approvals[index(approval.heldRepeat.sourceId)];
        if (approval.state !== "open" || approval.heldRepeat.releaseAt <= now || approval.expiresAt <= now || source?.executionOutcomeKnown || !source || source.selected !== "allow-once" || source.repeatWindow?.usedBy || source.repeatWindow?.finished) this.releaseRepeat(approval);
        else if (this.windowOpen(source, now)) await this.honourRepeat(source, approval);
      }
      for (const approval of Object.values(this.state.approvals)) if (approval.repeatWindow && !approval.repeatWindow.usedBy && !approval.repeatWindow.finished && approval.repeatWindow.expiresAt <= now) {
        approval.repeatWindow.finished = true; this.showApprovalDenial(approval); this.store.save();
        this.client.log("openclaw_approval_repeat_absent");
      }
      this.expireApprovals();
      this.store.save();
    } finally { this.armRepeatTimer(); }
  }
  private armRepeatTimer() {
    this.clock.cancel(this.repeatTimer);
    if (this.closed) return;
    const deadlines = Object.values(this.state.approvals).flatMap(a => [
      ...(a.state === "open" ? [a.expiresAt] : []),
      ...(a.heldRepeat ? [a.heldRepeat.releaseAt, a.expiresAt] : []),
      ...(a.repeatWindow && !a.repeatWindow.usedBy && !a.repeatWindow.finished ? [a.repeatWindow.expiresAt] : []),
    ]);
    if (deadlines.length) {
      this.repeatTimer = this.clock.schedule(() => this.enqueue(async () => { await this.processApprovalRepeats(); await this.flushMetadata(); }), Math.max(0, Math.min(2147483647, deadlines.reduce((minimum, deadline) => Math.min(minimum, deadline), Infinity) - this.clock.now())));
    }
  }
  private messageText(value: unknown): string {
    // UNVERIFIED open message body: content/text blocks are a conservative view;
    // the complete snapshot stays available via history()/richMessage().
    // https://github.com/openclaw/openclaw/blob/v2026.10.5/packages/gateway-protocol/src/schema/logs-chat.ts#L409
    const blocks = displayBlocks(value);
    if (blocks.some(b => !["text", "thinking", "toolCall", "toolResult"].includes(String(b.type)) && !isMediaBlock(b))) this.client.log("openclaw_rich_unmapped");
    return displayText(value);
  }
  private async emitMedia(route: Route, parent: string, message: unknown, direction: DurableEvent["direction"] = "hermes_to_app") {
    if (route.conversation.lifecycle === "deleted") return true;
    let complete = true;
    for (const [position, block] of displayBlocks(message).entries()) {
      if (!isMediaBlock(block)) continue;
      const id = messageId("media", parent, position);
      if (this.latest(route, id)) continue;
      this.client.log("openclaw_media_started");
      try {
        check(this.options.saveMedia, "openclaw_media_owner_required");
        const attachment = block.type === "attachment" && object(block.attachment) ? block.attachment : block;
        const nested = object(block.source) ? block.source : {};
        const imageUrl = block.type === "input_image" && text(block.image_url) ? block.image_url : undefined;
        const dataUrl = imageUrl?.match(/^data:(image\/[a-z0-9.+-]+);base64,([\s\S]*)$/i);
        const mime = text(attachment.mimeType) ? attachment.mimeType : text(nested.media_type) ? nested.media_type : dataUrl?.[1]?.toLowerCase() ?? "application/octet-stream";
        const attachmentKind = attachment.isVoiceNote === true && attachment.kind === "audio" ? "voice" : ["image", "audio", "video", "voice"].includes(String(attachment.kind)) ? attachment.kind as "image" | "audio" | "video" | "voice" : "document";
        const kind = block.type === "attachment" ? attachmentKind : block.type === "input_image" ? "image" : block.type as "image" | "audio" | "video";
        const filename = text(attachment.fileName) ? attachment.fileName : text(attachment.label) ? attachment.label : `attachment.${mime.split("/")[1] ?? "bin"}`;
        let source: IncomingMedia["source"];
        if (text(block.artifactId)) source = await this.download(route.conversation.conversationId, block.artifactId);
        else if (text(block.data) || text(nested.data) || dataUrl) source = { bytes: inlineBytes(block.data ?? nested.data ?? dataUrl?.[2]) };
        else {
          const url = mediaUrl(attachment.url ?? block.openUrl ?? imageUrl, this.client.options.url);
          const gateway = new URL(this.client.options.url); gateway.protocol = gateway.protocol === "wss:" ? "https:" : "http:";
          check(new URL(url).origin === gateway.origin && new URL(url).pathname.startsWith(`${gateway.pathname.replace(/\/$/, "")}/api/`), "openclaw_unsafe_artifact_url");
          const path = new URL(url).pathname.slice(gateway.pathname.replace(/\/$/, "").length);
          const managed = /^\/api\/chat\/media\/outgoing\/([^/]+)\/([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})\/full$/i.exec(path);
          if (managed) {
            // Pinned managed-outgoing-artifact-id-Ba11Ib46.mjs: history URLs
            // have no durable ticket. Renew it through the artifact RPC.
            check(managed[1] === encodeURIComponent(route.session.key), "openclaw_unsafe_artifact_url");
            source = await this.download(route.conversation.conversationId, `artifact_managed_${kind === "image" ? "image" : "media"}_${managed[2]}`);
          } else source = { url };
        }
        const metadata = await this.options.saveMedia({ key: id, conversationId: route.conversation.conversationId, mime, filename, kind, source });
        this.emit(route, id, "", direction, "silent", metadata);
        this.client.log("openclaw_media_ok");
      } catch (error) {
        const unknown = error instanceof OpenClawError && error.outcome === "unknown" || error instanceof Error && (["TimeoutError", "AbortError"].includes(error.name) || error.message === "media_source_timed_out");
        this.client.failure(unknown ? "openclaw_media_unknown" : "openclaw_media_failed", error);
        // History often predates the first paired phone. Keep the snapshot;
        // the binding owner retries import when a media recipient appears.
        if (error instanceof Error && error.message === "media_recipient_unavailable") { complete = false; continue; }
        if (unknown) throw new OpenClawError("openclaw_timeout_unknown", "unknown");
        throw error;
      }
    }
    return complete;
  }
  /** A run's text the app cannot represent stays at its last representable
   * snapshot. The caller's tail (settle, metadata, media, save, pulse) runs. */
  private refuseRunText(run: Run, error: unknown) {
    if (!unrepresentable(error)) throw error;
    if (!run.unrepresentable) { run.unrepresentable = true; this.client.failure("openclaw_message_unrepresentable", error); }
  }
  private emitRunText(route: Route, run: Run, runId: string, content: string, notify: NotifyClass, metadata?: DurableEvent["metadata"] & { interrupted?: true }) {
    try { return this.emit(route, messageId("run", runId, run.sessionKey), content, "hermes_to_app", notify, metadata); }
    catch (error) { this.refuseRunText(run, error); return undefined; }
  }
  private latest(route: Route, id: string) { return this.latestMessages.get(index(route.conversation.conversationId, id)); }
  private sealedFinal(route: Route, id: string, remoteId?: string): FinalSeal | undefined {
    const finals = this.options.finals, conversation = route.conversation.conversationId;
    return finals?.byMessage(conversation, id) ?? (remoteId === undefined ? undefined : finals?.byRemote(conversation, remoteId));
  }
  private replayFinal(route: Route, seal: FinalSeal, id: string, content: string, remoteId?: string) {
    check(finalTextHash(content) === seal.contentHash, "openclaw_app_event_unrepresentable");
    this.checkFinalRemote(route, id, remoteId);
    check(id === seal.headId || !this.latest(route, id), "openclaw_app_event_unrepresentable");
    this.options.finals!.remember(route.conversation.conversationId, seal.headId, id, remoteId);
  }
  private checkFinalRemote(route: Route, id: string, remoteId?: string) {
    const established = this.state.remoteMessages[index(route.conversation.conversationId, id)];
    check(established === undefined || remoteId === undefined || established === remoteId, "openclaw_app_event_unrepresentable");
  }
  private conflictsWithDraftRemote(route: Route, id: string, remoteId?: string) {
    const conversation = route.conversation.conversationId;
    const established = this.state.remoteMessages[index(conversation, id)];
    // An established local seal remains authoritative. A remote-only match
    // cannot suppress a short answer from a differently identified draft.
    return established !== undefined && remoteId !== undefined && established !== remoteId &&
      !this.options.finals?.byMessage(conversation, id);
  }
  private settleFinalAliases(route: Route, headId: string, runId?: string): string[] {
    const conversation = route.conversation.conversationId;
    const settled: string[] = [];
    for (const run of Object.values(this.state.runs)) {
      if (run.conversationId !== conversation || run.runId === undefined || run.runId === runId ||
          run.terminal && !run.outcomeUnknown) continue;
      const id = messageId("run", run.runId, run.sessionKey);
      if (id !== headId && this.options.finals!.byMessage(conversation, id)?.headId !== headId) continue;
      run.terminal = true;
      delete run.outcomeUnknown;
      settled.push(run.runId);
    }
    return settled;
  }
  private commitLongFinal(route: Route, id: string, content: string, remoteId?: string, unmatchedRun = false) {
    const headId = this.finalHead(route, id, remoteId);
    const journalEventId = this.latest(route, headId)?.eventId;
    this.options.finals!.commit({ route, headId, messageId: id, content,
      ...(journalEventId === undefined ? {} : { journalEventId }), ...(remoteId === undefined ? {} : { remoteId }),
      ...(unmatchedRun ? { unmatchedRun: true } : {}) });
    return headId;
  }
  private finalHead(route: Route, id: string, remoteId?: string) {
    if (!remoteId || this.latest(route, id)) return id;
    const conversation = route.conversation.conversationId;
    const matches = [...this.latestMessages.values()].filter(event =>
      event.conversationId === conversation && event.direction === "hermes_to_app" &&
      event.metadata.contentKind === "text" && /^oc-[a-f0-9]{64}$/.test(event.messageId) &&
      this.state.remoteMessages[index(conversation, event.messageId)] === remoteId);
    check(matches.length <= 1, "openclaw_app_event_unrepresentable");
    const matched = matches[0];
    if (!matched) return id;
    const run = Object.values(this.state.runs).find(run => run.conversationId === conversation && run.runId !== undefined &&
      messageId("run", run.runId, run.sessionKey) === matched.messageId);
    check(!run?.terminal || run.outcomeUnknown, "openclaw_app_event_unrepresentable");
    return matched.messageId;
  }
  private emit(route: Route, id: string, content: string, direction: DurableEvent["direction"], notify: NotifyClass, metadata: DurableEvent["metadata"] & { interrupted?: true } = { version: 2, contentKind: "text", textFormat: "markdown" }) {
    if (route.conversation.lifecycle === "deleted") return undefined;
    // A conversation fault is not this message's: it must not be skipped as
    // one, or every message of that chat would be lost for good. It aborts.
    check(isV3Contract("ConversationDescriptor", route.conversation), "openclaw_conversation_unrepresentable");
    check(direction !== "hermes_to_app" || metadata.contentKind !== "text" || !this.sealedFinal(route, id), "openclaw_app_event_unrepresentable");
    // The app refuses empty non-media text and fails its whole recovery page
    // with it (hermes_relay_wire.dart). Text-less runs end without a row.
    if (metadata.contentKind === "text" && content === "") { this.client.log("openclaw_empty_text_skipped"); return undefined; }
    // The app admits a user row of at most 4,096 runes; a longer one fails its
    // whole recovery page (hermes_relay_wire.dart), so it is refused here.
    check(direction !== "app_to_hermes" || metadata.contentKind !== "text" || Array.from(content).length <= textScalars, "openclaw_app_event_unrepresentable");
    const previous = this.latest(route, id), now = Date.now();
    const { interrupted, ...baseMetadata } = metadata;
    // The app admits interrupted only on an edit. Persist both snapshots in one
    // private write when a run ends before its first row, so a crash cannot
    // strand an unfinished row. The existing interrupted UI stays usable.
    const snapshots = interrupted && !previous ? [baseMetadata, metadata] : [metadata];
    const deliveries = snapshots.map((snapshot, index) => {
      const event: DurableEvent = { eventId: crypto.randomUUID(), sequence: this.store.nextSequence + index, createdAt: now, type: previous || index > 0 ? "message_edited" : "message_created", gatewayId: this.state.gatewayId, channelId: route.conversation.channelId, conversationId: route.conversation.conversationId, messageId: id, direction, content, metadata: snapshot, conversation: structuredClone(route.conversation) };
      const validation = event.metadata.contentKind === "media" && /^[0-9a-f]{32}$/.test(event.metadata.media.mediaId)
        ? { ...event, metadata: { ...event.metadata, media: { ...event.metadata.media, mediaId: "00000000-0000-4000-8000-000000000001" } } } : event;
      const { interrupted: marker, ...base } = validation.metadata as DurableEvent["metadata"] & { interrupted?: true };
      check(!marker || event.type === "message_edited" && direction === "hermes_to_app", "openclaw_app_event_unrepresentable");
      check(isV3Contract("DurableEvent", { ...validation, metadata: base }), "openclaw_app_event_unrepresentable");
      const processed = processContent({ op: snapshot.contentKind === "prompt" ? "prompt" : "send", content }, event);
      const classification = index < snapshots.length - 1 ? "silent" as const : notify;
      const delivery: OutboundDelivery = { ...processed, notify_class: classification, preview: classification === "silent" ? null : processed.preview, cron: route.conversation.origin === "cron" ? { jobId: route.conversation.jobId } : null };
      return delivery;
    });
    if (notify === "final" && direction === "hermes_to_app" && metadata.contentKind === "text") {
      check(!this.options.finals?.refuseShort(deliveries[0]!), "openclaw_app_event_unrepresentable");
    }
    this.store.append(deliveries);
    for (const delivery of deliveries) {
      try { this.options.publish(structuredClone(delivery)); }
      catch (error) { this.client.failure("openclaw_delivery_failed", error); }
    }
    return deliveries[deliveries.length - 1]!.event;
  }
  private async handle(event: GatewayEvent) {
    const p = event.payload;
    if (event.event === "chat") {
      check(object(p) && text(p.runId) && text(p.sessionKey) && integer(p.seq) && ["status", "delta", "final", "aborted", "error"].includes(String(p.state)), "openclaw_invalid_chat");
      check(p.deltaText === undefined || typeof p.deltaText === "string", "openclaw_invalid_chat");
      check(p.replace === undefined || typeof p.replace === "boolean", "openclaw_invalid_chat");
      const key = index(p.runId, p.sessionKey), old = this.state.runs[key];
      const terminal = ["final", "aborted", "error"].includes(String(p.state));
      const id = messageId("run", p.runId, p.sessionKey);
      if (old && (p.seq <= old.seq || old.terminal && (!old.outcomeUnknown || !terminal) &&
          !(p.state === "final" && this.options.finals?.byMessage(old.conversationId, id)))) return;
      const cron = this.state.cronRuns[index(p.runId)];
      const route = old ? Object.values(this.state.routes).find(r => r.conversation.conversationId === old.conversationId)! : this.ensure({ key: p.sessionKey, ...(text(p.agentId) ? { agentId: p.agentId } : {}) }, cron ? "cron" : "agent_thread", cron?.jobId ?? null);
      if (route.conversation.lifecycle === "deleted") return;
      const content = p.message !== undefined ? this.messageText(p.message) : typeof p.deltaText === "string" ? (p.replace ? "" : old?.content ?? "") + p.deltaText : old?.content ?? "";
      const remoteKey = index(route.conversation.conversationId, id);
      const suppliedRemoteId = object(p.message) && object(p.message.__openclaw) ? p.message.__openclaw.id : object(p.message) ? p.message.id : undefined;
      const remoteId = text(suppliedRemoteId) ? suppliedRemoteId
        : object(p.message) && text(p.message.id) ? p.message.id : this.state.remoteMessages[remoteKey];
      const longFinal = p.state === "final" && this.options.finals && !fitsOneEvent(content);
      const candidate = this.sealedFinal(route, id, remoteId);
      const conflictingRemote = candidate && this.conflictsWithDraftRemote(route, id, remoteId);
      const seal = p.state !== "final" || longFinal || !conflictingRemote ? candidate : undefined;
      if (seal && !terminal) {
        // A partial frame cannot prove a new alias or reopen a sealed answer.
        const aliases = this.settleFinalAliases(route, seal.headId);
        if (aliases.length) { this.settleRun(route, aliases[0], false, aliases); this.store.save(); }
        return;
      }
      if (!seal && !longFinal && !conflictingRemote && text(suppliedRemoteId)) this.state.remoteMessages[remoteKey] = suppliedRemoteId;
      // Carry every saved field forward, including ones a later connector adds.
      // Only a terminal event reaches an unknown outcome (above): it confirms it.
      const { outcomeUnknown: _confirmed, ...kept }: Partial<Run> = old ?? {};
      const run: Run = { ...kept, conversationId: route.conversation.conversationId, sessionKey: p.sessionKey, runId: p.runId, ...(text(p.agentId) ? { agentId: p.agentId } : {}), seq: p.seq, content, ...(p.message === undefined ? {} : { message: p.message }), terminal };
      let headId = id;
      let snapshot: DurableEvent | undefined;
      let committedLong = false;
      if (p.state === "final" && (seal || longFinal)) {
        // A prior draft may need importing first. Until SQLite owns the
        // optional final, leave the prior run recoverable in the journal.
        try {
          if (seal) {
            this.replayFinal(route, seal, id, content, remoteId);
            headId = seal.headId;
          }
          else {
            this.checkFinalRemote(route, id, remoteId);
            headId = this.commitLongFinal(route, id, content, remoteId, old === undefined);
            committedLong = true;
          }
        } catch (error) { this.refuseRunText(run, error); }
        this.state.runs[key] = run;
      } else {
        this.state.runs[key] = run;
        if (seal && terminal) this.refuseRunText(run, new OpenClawError("openclaw_app_event_unrepresentable"));
        if (!seal && p.state !== "status") {
          snapshot = this.emitRunText(route, run, p.runId, content, p.state === "final" ? "final" : "silent",
            { version: 2, contentKind: "text", textFormat: "markdown", ...(["error", "aborted"].includes(String(p.state)) ? { interrupted: true as const } : {}) });
        }
      }
      if (terminal) {
        const aliases = p.state === "final" && (seal || committedLong)
          ? this.settleFinalAliases(route, seal?.headId ?? headId, p.runId) : [];
        this.settleRun(route, p.runId, true, aliases); await this.flushMetadata();
      }
      if (p.state === "final") await this.emitMedia(route, headId, p.message ?? old?.message);
      if (p.state === "error" || p.state === "aborted") this.client.log(p.state === "error" ? "openclaw_run_failed" : "openclaw_run_aborted");
      if (terminal || !snapshot) this.store.save();
      if (!terminal) this.options.transient?.(this.state.gatewayId, { version: 2, type: "transient_status", channelId: route.conversation.channelId, conversationId: route.conversation.conversationId, status: "working", expiresAt: Date.now() + 30000 });
      return;
    }
    if (event.event === "exec.approval.requested" || event.event === "session.approval") { await this.approvalRequested(p); return; }
    if (event.event === "exec.approval.resolved") {
      check(object(p) && text(p.id), "openclaw_invalid_approval");
      const approval = this.state.approvals[index(p.id)];
      if (approval && (!approval.executionFailure || approval.repeatWindow && !approval.repeatWindow.finished) && approval.state !== "acknowledged") { approval.state = p.decision === "deny" ? "response_window_closed" : "acknowledged"; if (text(p.decision)) approval.selected = p.decision; this.promptEdit(approval); }
      return;
    }
    if (event.event === "cron") {
      check(object(p) && text(p.jobId) && ["added", "updated", "removed", "started", "finished", "scheduled"].includes(String(p.action)), "openclaw_invalid_cron");
      // UNVERIFIED optional cron field spellings: the report only says it can
      // carry run/session fields. Never use a cron summary as message content.
      // https://github.com/openclaw/openclaw/blob/main/src/cron/service/state.ts#L49
      if (text(p.runId) && text(p.sessionKey)) { this.state.cronRuns[index(p.runId)] = { jobId: p.jobId, sessionKey: p.sessionKey }; this.ensure({ key: p.sessionKey, ...(text(p.agentId) ? { agentId: p.agentId } : {}) }, "cron", p.jobId); this.store.save(); }
      return;
    }
    if (["tick", "presence", "health", "agent", "shutdown"].includes(event.event)) return;
    throw new OpenClawError("openclaw_unknown_event");
  }
  private async approvalRequested(value: unknown) {
    check(object(value) && text(value.id) && object(value.request) && text(value.request.sessionKey) && integer(value.expiresAtMs), "openclaw_invalid_approval");
    const saved = this.state.approvals[index(value.id)];
    if (saved) {
      // Earlier adapter state did not retain the exact request for E2E review.
      // A current Gateway replay can fill it without reopening an old claim.
      if (!saved.request) { saved.request = structuredClone(value.request); this.store.save(); }
      // A card whose first emit was refused (say, by its conversation) is
      // retried on each replay until it is shown; a held repeat stays hidden.
      const route = Object.values(this.state.routes).find(r => r.conversation.conversationId === saved.conversationId);
      if (!saved.hidden && route?.conversation.lifecycle === "active" && !this.latest(route, saved.messageId)) { this.emitApproval(saved); this.store.save(); }
      return;
    }
    const kind = value.approvalKind ?? "exec";
    check(["exec", "plugin", "system-agent"].includes(String(kind)), "openclaw_invalid_approval");
    // UNVERIFIED unified session.approval envelope/decision lists. Explicit
    // non-exec choices are required; do not infer permission to allow forever.
    // https://github.com/openclaw/openclaw/blob/main/packages/gateway-protocol/src/schema/approvals.ts#L253
    const supplied = value.request.allowedDecisions;
    check(supplied === undefined || Array.isArray(supplied) && supplied.every(text), "openclaw_invalid_approval");
    const choices = Array.isArray(supplied) ? supplied as string[] : kind === "exec" ? ["allow-once", "deny"] : [];
    check(choices.length >= 2 && choices.length <= 3 && new Set(choices).size === choices.length && choices.includes("allow-once") && choices.includes("deny") && choices.every(c => ["allow-once", "allow-always", "deny"].includes(c)), "openclaw_unsupported_approval_options");
    const route = this.ensure({ key: value.request.sessionKey, ...(text(value.request.agentId) ? { agentId: value.request.agentId } : {}) });
    const digest = index("prompt", value.id);
    const activeRuns = Object.values(this.state.runs).filter(run => run.conversationId === route.conversation.conversationId && !run.terminal);
    // Exec's request runId can be an internal attempt, rather than chat.send's
    // run identity. The unique active chat run is the authority we can settle.
    const runId = activeRuns.length === 1 ? activeRuns[0]!.runId : undefined;
    const approval: Approval = { ...(runId ? { runId } : {}), id: value.id, appPromptId: `${digest.slice(0, 6)}.${digest.slice(6, 14)}`, kind: kind as Approval["kind"], conversationId: route.conversation.conversationId, messageId: messageId("approval", value.id), expiresAt: value.expiresAtMs, options: choices, request: structuredClone(value.request), state: value.expiresAtMs <= this.clock.now() ? "response_window_closed" : "open" };
    this.state.approvals[index(value.id)] = approval;
    const now = this.clock.now();
    const source = approval.kind === "exec" && approval.state === "open" ? Object.values(this.state.approvals).reverse().find(a =>
      a !== approval && a.kind === "exec" && a.conversationId === approval.conversationId && a.selected === "allow-once" && a.allowOnceAcceptedAt !== undefined &&
      !a.repeatOf && !a.executionOutcomeKnown && !a.repeatWindow?.usedBy && !a.repeatWindow?.finished &&
      !Object.values(this.state.approvals).some(b => b.heldRepeat?.sourceId === a.id) && a.request &&
      repeatFingerprint(a.request) === repeatFingerprint(approval.request!) &&
      (this.windowOpen(a, now) || !a.executionFailure && now >= a.allowOnceAcceptedAt && now - a.allowOnceAcceptedAt < repeatWindowMs)) : undefined;
    if (source) {
      approval.hidden = true;
      if (this.windowOpen(source, now)) await this.honourRepeat(source, approval);
      else {
        approval.heldRepeat = { sourceId: source.id, releaseAt: now + repeatHoldMs };
        this.store.save(); this.client.log("openclaw_approval_repeat_held");
      }
    } else this.emitApproval(approval);
    this.armRepeatTimer();
    this.store.save();
  }
  private promptMetadata(approval: Approval, body: string): PromptMetadata {
    const always = approval.options.includes("allow-always");
    const options = always ? [{ id: "once", label: "Approve Once", style: "primary" as const }, { id: "always", label: "Always Approve" }, { id: "cancel", label: "Cancel", style: "danger" as const }] : [{ id: "once", label: "Allow Once", style: "primary" as const }, { id: "deny", label: "Deny", style: "danger" as const }];
    const selected = approval.selected === "allow-once" ? "once" : approval.selected === "allow-always" ? "always" : approval.selected === "deny" ? always ? "cancel" : "deny" : null;
    // The frozen v3 approval needs Allow and Deny options, so a request that
    // cannot be shown in full is offered as a closed card instead.
    const state = approval.unrepresentable && approval.state === "open" ? "response_window_closed" : approval.state;
    return { version: 2, contentKind: "prompt", textFormat: "plain", prompt: { version: 1, body, promptId: approval.appPromptId, kind: "approval", options, state, ownerEvidence: "matching", selectedOptionId: selected } };
  }
  /** A state-only edit: the body stays the one shown (`cardBody`). */
  private promptEdit(approval: Approval) {
    if (approval.hidden) { this.store.save(); return; }
    const route = Object.values(this.state.routes).find(r => r.conversation.conversationId === approval.conversationId)!;
    if (route.conversation.lifecycle === "deleted") { this.store.save(); return; }
    // An earlier connector could save an approval whose card it never emitted.
    if (!this.latest(route, approval.messageId)) { this.emitApproval(approval); return; }
    const body = this.cardBody(route, approval);
    this.emit(route, approval.messageId, body, "hermes_to_app", "silent", this.promptMetadata(approval, body));
  }
  private expireApprovals() {
    for (const approval of Object.values(this.state.approvals)) if (approval.state === "open" && approval.expiresAt <= this.clock.now()) { approval.state = "response_window_closed"; this.promptEdit(approval); this.client.log("openclaw_approval_expired"); }
  }
  private async resolveApproval(approval: Approval, decision: string) {
    approval.selected = decision; approval.state = "submitted"; this.promptEdit(approval); this.store.save();
    const reply = await this.client.request(approval.kind === "exec" ? "exec.approval.resolve" : "approval.resolve", { id: approval.id, ...(approval.kind === "exec" ? {} : { kind: approval.kind }), decision });
    if (approval.kind === "exec") {
      if (object(reply) && reply.ok === false) throw new OpenClawError("openclaw_approval_not_applied");
      // An RPC envelope alone is not the pinned handler's {ok:true} ACK.
      if (!object(reply) || reply.ok !== true) throw new OpenClawError("openclaw_approval_ack_unknown", "unknown");
    } else check(object(reply) && reply.applied === true, "openclaw_approval_not_applied");
    if (decision === "deny") { approval.state = "response_window_closed"; this.promptEdit(approval); this.store.save(); this.client.log("openclaw_approval_denied"); }
    this.client.log("openclaw_approval_resolve_ok");
  }
  submit(action: ConversationAction): Promise<AcceptedAction> {
    check(isConversationAction(action) || isSecureAction(action), "openclaw_invalid_action");
    const route = this.route(action.conversationId); check(route.conversation.channelId === action.channelId, "openclaw_address_mismatch");
    const id = "clientMessageId" in action ? action.clientMessageId : action.type === "answer_prompt" ? action.answerId : action.clientActionId;
    const key = index(action.type, action.channelId, id), fingerprint = index(action);
    const saved = this.state.receipts[key];
    if (saved) {
      check(saved.fingerprint === fingerprint, "openclaw_idempotency_conflict");
      if (saved.state === "done") return Promise.resolve({ status: saved.status!, value: structuredClone(saved.value) });
      const inflight = this.inflight.get(key); if (inflight) return inflight;
      return Promise.reject(new OpenClawError(saved.state === "rejected" ? "openclaw_rpc_rejected" : "openclaw_action_unknown", saved.state === "rejected" ? "rejected" : "unknown"));
    }
    const work = this.execute(action, route, key, fingerprint); this.inflight.set(key, work);
    void work.then(() => { this.inflight.delete(key); }, error => { this.inflight.delete(key); });
    return work;
  }
  private async execute(action: ConversationAction, route: Route, key: string, fingerprint: string): Promise<AcceptedAction> {
    this.client.log("openclaw_action_started");
    const common = { protocolVersion: 3, gatewayId: this.state.gatewayId, channelId: route.conversation.channelId, conversationId: route.conversation.conversationId };
    this.state.receipts[key] = { fingerprint, state: "pending" }; this.store.save();
    let approval: Approval | undefined;
    try {
      let accepted: AcceptedAction;
      if (action.type === "answer_prompt") {
        this.expireApprovals(); approval = Object.values(this.state.approvals).find(p => p.appPromptId === action.promptId);
        const decision = action.optionId === "once" ? "allow-once" : action.optionId === "always" ? "allow-always" : ["deny", "cancel"].includes(action.optionId) ? "deny" : undefined;
        check(approval && decision && approval.conversationId === action.conversationId && approval.messageId === action.promptMessageId && approval.options.includes(decision) && this.promptMetadata(approval, "").prompt.options.some(o => o.id === action.optionId), "openclaw_prompt_not_found");
        // A card that could not show its whole request is never answerable
        // here, in any state: no answer reaches OpenClaw, nor echoes one.
        check(!approval.unrepresentable, "openclaw_prompt_closed");
        if (approval.state !== "open") {
          check(approval.selected === decision && ["submitted", "acknowledged", "outcome_unknown"].includes(approval.state), "openclaw_prompt_closed");
          check(approval.state !== "outcome_unknown", "openclaw_approval_unknown");
        } else {
          await this.resolveApproval(approval, decision);
          if (approval.kind === "exec" && decision === "allow-once") {
            approval.allowOnceAcceptedAt = this.clock.now();
            if (approval.executionFailure) this.openRepeatWindow(approval);
            this.store.save();
            this.enqueue(() => this.processApprovalRepeats());
          }
        }
        const event = this.latest(route, approval.messageId)!;
        accepted = { status: 202, value: { ...common, type: "prompt_answer_accepted", promptMessageId: approval.messageId, promptId: approval.appPromptId, answerId: action.answerId, optionId: action.optionId, state: "submitted", bufferId: crypto.randomUUID(), eventId: event.eventId, sequence: event.sequence } };
      } else if (action.type === "stop_run") {
        // Address the chat run owner, including a run awaiting its first token.
        await this.abortSession(route);
        accepted = { status: 202, value: { ...common, type: "stop_requested", clientActionId: action.clientActionId, state: "requested" } };
      } else {
        const content = action.type === "send_media" ? action.caption : action.text;
        const upload = action.type === "send_media" ? await this.upload(action) : undefined;
        const localReplyId = action.type === "send_reply" || action.type === "send_media" && action.replyToMessageId ? action.replyToMessageId : undefined;
        const replySeal = localReplyId && this.sealedFinal(route, localReplyId);
        const remoteReplyId = replySeal ? replySeal.remoteId : localReplyId ? this.state.remoteMessages[index(route.conversation.conversationId, localReplyId)] : undefined;
        check(!localReplyId || remoteReplyId, "openclaw_reply_reference_unavailable");
        const params = { ...this.address(route), message: content, idempotencyKey: action.clientMessageId, ...(remoteReplyId ? { replyToId: remoteReplyId } : {}), ...(upload ? { attachments: [upload.attachment] } : {}) };
        let reply: unknown;
        try { reply = await this.client.request("chat.send", params); }
        catch (error) {
          if (!(error instanceof OpenClawError) || error.code !== "openclaw_placement_changed") throw error;
          this.client.failure("openclaw_send_placement_retry", error);
          // Reuse the attachment bytes and original key; never retry a timeout.
          try { reply = await this.client.request("chat.send", params); }
          catch (retryError) { this.client.failure("openclaw_send_placement_failed", retryError); throw retryError; }
        }
        check(object(reply) && text(reply.runId) && reply.status === "started", "openclaw_send_ack_unknown");
        const runKey = index(reply.runId, route.session.key);
        this.state.runs[runKey] ??= { conversationId: route.conversation.conversationId, sessionKey: route.session.key, runId: reply.runId, seq: -1, content: "", terminal: false };
        const event = this.emit(route, action.clientMessageId, content, "app_to_hermes", "silent", upload?.metadata)!;
        accepted = { status: 201, value: { ...common, type: "message_accepted", messageId: action.clientMessageId, bufferId: crypto.randomUUID(), eventId: event.eventId, sequence: event.sequence } };
      }
      this.state.receipts[key] = { fingerprint, state: "done", status: accepted.status, value: accepted.value }; this.store.save(); this.client.log("openclaw_action_ok"); return accepted;
    } catch (error) {
      // Once admitted to the wire, only an explicit rejection is a known failure.
      const rejected = error instanceof OpenClawError && error.outcome === "rejected" && !["openclaw_send_ack_unknown", "openclaw_approval_unknown"].includes(error.code);
      this.state.receipts[key] = { fingerprint, state: rejected ? "rejected" : "unknown" };
      if (approval?.state === "submitted") { approval.state = rejected ? "response_window_closed" : "outcome_unknown"; this.promptEdit(approval); }
      if (approval?.executionFailure && !approval.repeatWindow) this.showApprovalDenial(approval);
      this.store.save();
      if (action.type === "answer_prompt") this.client.log(rejected ? "openclaw_approval_resolve_failed" : "openclaw_approval_resolve_unknown");
      this.client.failure(rejected ? "openclaw_action_failed" : "openclaw_action_unknown", error);
      if (!rejected) throw new OpenClawError("openclaw_action_unknown", "unknown");
      throw error;
    }
  }
  private async abortSession(route: Route) {
    this.client.log("openclaw_stop_started");
    try {
      // chat.abort addresses the chat.send run owner, including pre-token runs.
      const reply = await this.client.request("chat.abort", this.address(route));
      if (!(object(reply) && reply.ok === true && typeof reply.aborted === "boolean" && Array.isArray(reply.runIds))) throw new OpenClawError("openclaw_stop_ack_unknown", "unknown");
      for (const run of Object.values(this.state.runs)) {
        if (run.conversationId !== route.conversation.conversationId || run.terminal) continue;
        // A successful session abort also covers a run missed during reconnect.
        run.terminal = true;
        if (run.runId) this.emitRunText(route, run, run.runId, run.content, "silent", { version: 2, contentKind: "text", textFormat: "markdown", interrupted: true });
      }
      this.settleRun(route); this.store.save(); this.client.log("openclaw_stop_ok");
    } catch (error) { this.client.failure(error instanceof OpenClawError && error.outcome === "unknown" ? "openclaw_stop_unknown" : "openclaw_stop_failed", error); throw error; }
  }
  async stopRun(conversationId: string, runId: string) { return this.operation(() => this.client.request("chat.abort", { ...this.address(this.route(conversationId)), runId })); }
  private async upload(action: Extract<ConversationAction, { type: "send_media" }>) {
    check(this.options.readUpload, "openclaw_media_owner_required");
    const media = await this.options.readUpload(action);
    check(media.bytes.byteLength <= 20 * 1024 * 1024 && (action.mediaKind !== "image" || media.bytes.byteLength <= 6 * 1024 * 1024), "openclaw_attachment_too_large");
    const policy = this.client.policy.attachments;
    if (policy !== undefined) {
      check(object(policy) && integer(policy.maxBytes) && policy.maxBytes > 0 && integer(policy.maxImageBytes) && policy.maxImageBytes > 0, "openclaw_invalid_attachment_policy");
      check(media.bytes.byteLength <= policy.maxBytes && (action.mediaKind !== "image" || media.bytes.byteLength <= policy.maxImageBytes), "openclaw_attachment_too_large");
    }
    const validation = /^[0-9a-f]{32}$/.test(media.metadata.media.mediaId) ? { ...media.metadata, media: { ...media.metadata.media, mediaId: "00000000-0000-4000-8000-000000000001" } } : media.metadata;
    check(isV3Contract("MediaMetadata", validation) && media.metadata.media.mediaId === action.mediaId && media.metadata.media.kind === action.mediaKind && media.metadata.media.size === media.bytes.byteLength && media.metadata.media.mime === media.mime && media.metadata.media.filename === media.filename && media.metadata.media.sha256 === createHash("sha256").update(media.bytes).digest("hex"), "openclaw_media_integrity");
    return { attachment: { type: action.mediaKind === "image" ? "image" : "file", mimeType: media.mime, fileName: media.filename, content: Buffer.from(media.bytes).toString("base64"), sizeBytes: media.bytes.byteLength }, metadata: media.metadata };
  }
  async download(conversationId: string, artifactId: string, runId?: string): Promise<{ bytes: Uint8Array } | { url: string; expiresAt: number }> {
    return this.operation(async () => {
      check(text(artifactId), "openclaw_invalid_artifact");
      const reply = await this.client.request("artifacts.download", { ...this.address(this.route(conversationId)), artifactId, ...(runId ? { runId } : {}) });
      check(object(reply) && object(reply.artifact), "openclaw_invalid_artifact");
      if (reply.encoding === "base64") {
        return { bytes: inlineBytes(reply.data) };
      }
      const expiresAt = typeof reply.expiresAt === "string" ? Date.parse(reply.expiresAt) : NaN;
      check(text(reply.url) && Number.isFinite(expiresAt), "openclaw_invalid_artifact");
      // Expiry depends on this clock and the reply's delay, not on the
      // message: a later read can succeed, so it is not message-local.
      check(expiresAt > Date.now(), "openclaw_artifact_expired");
      return { url: mediaUrl(reply.url, this.client.options.url), expiresAt };
    });
  }
  async close() { this.closed = true; this.clock.cancel(this.repeatTimer); this.removeEvent(); this.removeReady(); await this.client.close(); await this.queue; }
}
