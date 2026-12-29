// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { ConversationAction, ConversationDescriptor, DeleteConversationRequest, DurableEvent, MediaMetadata, PatchConversationRequest, ScopedQuery } from "../../../relay/src/conversation-protocol";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { OpenClawAdapter, OpenClawClient, OpenClawError } from "../openclaw";
import type { OpenClawBindingConfig } from "../openclaw/binding";
import type { BindingStatus } from "./api";
import type { AcceptedAction, AppTransport, OutboundDelivery } from "./app-transport";
import { engineLedger, secureEngineTransport } from "./secure-engine-dispatch";
import type { Application } from "./application";
import type { QueueRow } from "./store";
import type { DeliveryStore } from "./store";
import type { MediaService } from "./media";
import { CoreError, record, requireValue } from "../shared/errors";
import { hash } from "../shared/security";
import { stableJson } from "../shared/wire";
import { mediaKind } from "../shared/media-validation";
import type { IncomingMedia } from "../openclaw/adapter";
import { FinalDelivery } from "../openclaw/final-delivery";

type Entry = { adapter: OpenClawAdapter; client: OpenClawClient; finals: FinalDelivery; state: NonNullable<BindingStatus["openclawState"]>; imported: number; retryMedia: boolean; task: Promise<void> };

/** The adapter keeps remote claims; SQLite alone owns app paging and ACKs. */
export class OpenClawBindings {
  private readonly entries = new Map<string, Entry>();
  private readonly closing = new Set<Promise<void>>();
  private readonly inflight = new Map<string, { fingerprint: string; task: Promise<AcceptedAction> }>();
  private readonly mutations = new Set<Promise<ConversationDescriptor>>();
  private readonly dispatching = new Map<string, Promise<void>>();
  private readonly uploads = new WeakMap<object, MediaMetadata>();
  constructor(private readonly store: DeliveryStore, private readonly media: MediaService, private readonly transport: AppTransport) {}
  updateBusy(): boolean {
    return this.inflight.size > 0 || this.dispatching.size > 0 || this.mutations.size > 0 ||
      [...this.entries.values()].some(entry => entry.adapter.updateBusy());
  }
  has(id: string) { return this.entries.has(id); }
  state(id: string) { return this.entries.get(id)?.state; }
  /** Local owner status only; never include this evidence in operational logs. */
  localApprovalStatus(id: string) {
    return { openclawApprovalRequestId: this.entries.get(id)?.client.agentProfileState.approvalRequestId ?? null };
  }
  /** Private E2E metadata carries the Gateway pairing evidence to the app. */
  agentProfileState(id: string) {
    const value = this.entries.get(id)?.client.agentProfileState;
    if (!value) return { connected: false, approvalRequestId: null, engineVersion: null, maxUploadBytes: null };
    const max = value.maxUploadBytes;
    requireValue(max === null || typeof max === "number" && Number.isSafeInteger(max) && max >= 0, "agent_profile_invalid");
    return { ...value, maxUploadBytes: max === null ? null : Math.min(max as number, 20 * 1024 * 1024) };
  }
  sync() {
    const bindings = this.store.bindings().filter((b): b is OpenClawBindingConfig => b.kind === "openclaw");
    for (const [id, entry] of this.entries) if (!bindings.some(b => b.id === id)) {
      this.entries.delete(id);
      const close = entry.adapter.close().then(() => entry.task);
      this.closing.add(close);
      void close.then(() => this.closing.delete(close), () => { this.closing.delete(close); this.store.log("openclaw_close_failed"); });
    }
    const failures: unknown[] = [];
    for (const binding of bindings) {
      try {
        if (!this.entries.has(binding.id)) this.start(binding);
        const entry = this.entries.get(binding.id)!;
        this.import(entry);
        if (entry.retryMedia && entry.client.connected && this.store.db.query("SELECT 1 FROM devices WHERE binding_id=? AND capabilities LIKE '%private_media%' LIMIT 1").get(binding.id)) {
          entry.retryMedia = false;
          entry.task = entry.task.then(async () => { await entry.adapter.refresh(); this.import(entry); }).catch(error => { this.store.log("openclaw_media_retry_failed"); });
        }
      } catch (error) {
        failures.push(error);
      }
    }
    // Keep the existing reporting boundary while giving every binding its turn.
    if (failures.length) throw failures[0];
  }
  private start(binding: OpenClawBindingConfig) {
    this.store.log(secureEngineTransport(this.transport) ? "openclaw_secure_dispatch_enabled" : "openclaw_legacy_dispatch_enabled");
    const dataDir = join(this.store.dataDir, "openclaw", binding.id);
    const client = new OpenClawClient({ url: binding.gatewayUrl, dataDir,
      // Auth is injected by the service owner, never put in public config.
      ...(process.env.UNBOUND_OPENCLAW_TOKEN ? { bootstrapToken: process.env.UNBOUND_OPENCLAW_TOKEN } : {}),
      ...(process.env.UNBOUND_OPENCLAW_PASSWORD ? { password: process.env.UNBOUND_OPENCLAW_PASSWORD } : {}),
      log: ({ code, count }) => {
        const entry = this.entries.get(binding.id);
        if (entry) {
          if (code === "openclaw_media_recipient_unavailable") entry.retryMedia = true;
          if (code === "openclaw_pairing_pending") entry.state = "pairing_pending";
          if (code === "openclaw_connected") entry.state = "connected";
          if (code === "openclaw_disconnected" && entry.state !== "pairing_pending" && entry.state !== "failed") entry.state = "disconnected";
        }
        this.store.log(code, count);
      },
    });
    const finals = new FinalDelivery(this.store, binding.id);
    const adapter = new OpenClawAdapter({ client, dataDir, gatewayId: binding.id, channelId: this.store.binding(binding.id).root_id,
      publish: () => { const entry = this.entries.get(binding.id); if (entry) this.import(entry); },
      finals: {
        routes: finals.routes.bind(finals),
        byMessage: finals.byMessage.bind(finals),
        byRemote: finals.byRemote.bind(finals),
        refuseShort: delivery => {
          const entry = this.entries.get(binding.id);
          if (!entry || delivery.event.sequence !== entry.imported + 1 ||
              !finals.shortFinalDisplaced(this.deliveryBytes(delivery)) || this.queuedFinal(delivery.event)) return false;
          this.store.log("storage_overflow");
          return true;
        },
        remember: (...args) => this.optionalFinal(() => finals.remember(...args)),
        commit: (...args) => {
          const entry = this.entries.get(binding.id);
          if (!entry) return;
          // A blocked earlier event must leave the final available for retry.
          this.import(entry);
          this.optionalFinal(() => {
            for (const delivery of finals.commit(...args)) this.offer(delivery);
          });
        },
      },
      transient: (id, event) => this.transport.transient(id, event),
      readUpload: async action => {
        const metadata = this.uploads.get(action);
        requireValue(metadata, "media_forbidden", 403);
        const row = this.media.get(action.mediaId, binding.id);
        return { bytes: readFileSync(row.path), mime: metadata.media.mime, filename: metadata.media.filename, metadata };
      },
      saveMedia: media => this.saveMedia(binding.id, media),
    });
    const entry: Entry = { adapter, client, finals, state: "connecting", imported: adapter.importedThrough, retryMedia: false, task: Promise.resolve() };
    this.entries.set(binding.id, entry);
    entry.task = adapter.start().then(() => this.import(entry)).catch(error => {
      const unknown = error instanceof OpenClawError && error.outcome === "unknown";
      entry.state = unknown ? "disconnected" : "failed"; this.store.log(unknown ? "openclaw_start_unknown" : "openclaw_start_failed");
    });
  }
  private async saveMedia(id: string, input: IncomingMedia): Promise<MediaMetadata> {
    requireValue(this.has(id), "binding_not_found", 404);
    requireValue(this.store.db.query("SELECT 1 FROM devices WHERE binding_id=? AND capabilities LIKE '%private_media%' LIMIT 1").get(id), "media_recipient_unavailable", 503);
    requireValue(input.filename !== "." && input.filename !== ".." && isV3Contract("MediaDescriptor", {
      mediaId: "00000000-0000-4000-8000-000000000001", kind: input.kind, mime: input.mime, filename: input.filename, size: 1, sha256: "0".repeat(64),
    }), "invalid_media_descriptor");
    const fingerprint = hash(stableJson({ key: input.key, conversationId: input.conversationId, mime: input.mime, filename: input.filename, kind: input.kind }));
    let saved = this.store.receipt<{ mediaId: string }>(id, "openclaw_media", input.key, fingerprint);
    if (!saved) {
      let mediaId: string;
      if ("url" in input.source) mediaId = await this.media.importStock(id, input.key, fingerprint, new URL(input.source.url), input.kind, input.filename, () => {
        requireValue(this.has(id), "binding_not_found", 404);
      });
      else {
        mediaKind(input.kind, input.mime);
        const response = await this.media.uploadStock(id, new Request("http://127.0.0.1/openclaw-media", { method: "POST", headers: {
          "content-type": input.mime, "content-length": String(input.source.bytes.length), "x-media-filename": "attachment",
        }, body: Buffer.from(input.source.bytes) }));
        mediaId = (await response.json() as { id: string }).id;
      }
      // Stock's filename header is Latin-1. The validated private descriptor
      // carries the original Unicode name without sending it through a header.
      const descriptor = { ...this.media.descriptor(this.media.get(mediaId, id)), kind: input.kind, filename: input.filename };
      this.store.transaction(() => {
        requireValue(this.has(id), "binding_not_found", 404);
        this.store.db.query("UPDATE media SET descriptor=? WHERE binding_id=? AND id=?").run(JSON.stringify(descriptor), id, mediaId);
        this.store.saveReceipt(id, "openclaw_media", input.key, fingerprint, { mediaId }, 201);
      });
      saved = this.store.receipt(id, "openclaw_media", input.key, fingerprint)!;
    }
    const media = this.media.descriptor(this.media.get(saved.value.mediaId, id));
    const device = this.store.db.query<{ id: string; generation: string; revision: number }, [string]>("SELECT id,generation,revision FROM devices WHERE binding_id=? AND capabilities LIKE '%private_media%' ORDER BY created_at LIMIT 1").get(id);
    requireValue(device, "media_recipient_unavailable", 503);
    return { version: 3, contentKind: "media", textFormat: "plain", media, recipient: {
      deviceId: device.id, deviceGeneration: device.generation, capabilityRevisionAtEvent: device.revision, responsibility: "media_required",
    } };
  }
  private import(entry: Entry) {
    let cleanup = false;
    for (const conversation of entry.adapter.conversations()) {
      if (!this.has(conversation.gatewayId)) return;
      this.store.transaction(() => {
        const prior = this.store.db.query<{ json: string }, [string, string]>("SELECT json FROM conversations WHERE binding_id=? AND id=?").get(conversation.gatewayId, conversation.conversationId);
        if (!prior || prior.json !== JSON.stringify(conversation)) {
          if (prior && (JSON.parse(prior.json).lifecycle === "deleted" || this.store.db.query("SELECT 1 FROM queue WHERE binding_id=? AND conversation_id=? AND json_extract(frame,'$.type')='openclaw_mutation' LIMIT 1").get(conversation.gatewayId, conversation.conversationId))) return;
          this.store.putConversation(conversation);
          if (conversation.lifecycle === "deleted") {
            cleanup = true;
            this.media.deleteConversation(conversation.gatewayId, conversation.conversationId);
            this.store.db.query("DELETE FROM events WHERE binding_id=? AND conversation_id=?").run(conversation.gatewayId, conversation.conversationId);
            this.store.db.query("DELETE FROM messages WHERE binding_id=? AND conversation_id=?").run(conversation.gatewayId, conversation.conversationId);
          }
        }
      });
    }
    if (cleanup) this.media.cleanup();
    const deliveries = entry.adapter.deliveriesForImport(entry.imported);
    try {
      for (const delivery of deliveries) {
        const original = delivery.event;
        if (!this.has(original.gatewayId)) break;
        // Only an already durable tombstone can skip a pending event.
        if (this.store.conversation(original.gatewayId, original.conversationId, false).lifecycle === "deleted") {
          entry.imported = original.sequence;
          continue;
        }
        const imported = this.importDelivery(entry, delivery);
        entry.imported = original.sequence;
        if (imported) this.offer(imported);
      }
    } finally {
      // A failed import leaves that event and its suffix pending. A SQLite
      // receipt proves any commit made before an interrupted checkpoint.
      try { entry.adapter.compact(entry.imported); }
      catch (error) { entry.client.reportJournalFailure("openclaw_compaction_failed", error); }
    }
  }
  private offer(delivery: OutboundDelivery) {
    try { this.transport.publish(delivery); }
    catch {
      try { this.store.log("transport_publish_failed"); }
      catch {
        // Keep offering the remaining deliveries even if diagnostics are unavailable.
        try { console.warn("transport_publish_failed", "openclaw_diagnostic_write_failed"); }
        catch { /* The stderr sink can also be unavailable. */ }
      }
    }
  }
  private optionalFinal(work: () => void) {
    try { work(); }
    catch (error) {
      // DeliveryStore uses CoreError, while encrypted receipt quota throws
      // the same fixed code as an Error from E2EStore.
      if (!(error instanceof Error) || error.message !== "storage_overflow") throw error;
      this.store.log("storage_overflow");
      throw new OpenClawError("openclaw_app_event_unrepresentable");
    }
  }
  private importDelivery(entry: Entry, delivery: OutboundDelivery) {
    const original = delivery.event;
    return this.store.transaction(() => {
      const prior = this.store.receipt<{ sequence: number }>(original.gatewayId, "openclaw_event", original.eventId, original.eventId);
      if (prior) return null;
      // A rolled-back journal may still contain an unimported draft.
      if (original.direction === "hermes_to_app" && original.metadata.contentKind === "text" &&
          entry.finals.byMessage(original.conversationId, original.messageId)) {
        this.store.log("openclaw_app_event_unrepresentable");
        return null;
      }
      if (original.direction === "app_to_hermes" && original.type === "message_created") {
        const existing = this.store.db.query<{ json: string }, [string, string, string]>("SELECT json FROM messages WHERE binding_id=? AND id=? AND conversation_id=?").get(original.gatewayId, original.messageId, original.conversationId);
        if (existing) {
          const saved = JSON.parse(existing.json) as DurableEvent;
          this.store.saveReceipt(original.gatewayId, "openclaw_event", original.eventId, original.eventId, { sequence: saved.sequence }, 200);
          return null;
        }
      }
      const saved = delivery.notify_class === "final" ? this.queuedFinal(original) : undefined;
      if (saved) {
        this.store.saveReceipt(original.gatewayId, "openclaw_event", original.eventId, original.eventId, { sequence: saved.sequence }, 200);
        return null;
      }
      this.store.admission(original.gatewayId, this.deliveryBytes(delivery));
      const event = structuredClone({ ...original, sequence: this.store.next(original.gatewayId, "feed") });
      if (event.metadata.contentKind === "media" && this.transport.outboundMedia) {
        event.metadata.media = this.transport.outboundMedia(event.gatewayId, event.metadata.media.mediaId);
      }
      if (event.metadata.contentKind === "prompt" && this.transport.reviewPrompt) {
        this.transport.reviewPrompt({ ...entry.adapter.reviewPrompt(event.messageId), owner: this.store.binding(event.gatewayId).owner_id });
      }
      const value = { ...delivery, event };
      this.store.addEvent(event, value);
      this.store.saveReceipt(original.gatewayId, "openclaw_event", original.eventId, original.eventId, { sequence: event.sequence }, 200);
      return value;
    });
  }
  private deliveryBytes(delivery: OutboundDelivery) {
    return Buffer.byteLength(JSON.stringify(delivery)) * 3 + 1024;
  }
  private queuedFinal(original: DurableEvent): DurableEvent | undefined {
    // A journal retry can regenerate a final with a fresh event ID.
    const prior = this.store.db.query<{ json: string }, [string, string, string]>(`
      SELECT e.json
      FROM messages m JOIN events e ON e.binding_id=m.binding_id AND e.conversation_id=m.conversation_id
        AND e.sequence=json_extract(m.json,'$.sequence')
      WHERE m.binding_id=? AND m.conversation_id=? AND m.id=?
        AND json_extract(e.delivery,'$.notify_class')='final'`).get(original.gatewayId, original.conversationId, original.messageId);
    if (!prior) return;
    const saved = JSON.parse(prior.json) as DurableEvent;
    if (saved.content === original.content && stableJson(saved.metadata) === stableJson(original.metadata) &&
        this.answerWasQueued(saved)) return saved;
  }
  private answerWasQueued(event: DurableEvent): boolean {
    // E2E publication records this marker in the envelope enqueue transaction.
    // Plaintext mode can run without the E2E tables.
    if (!this.store.db.query("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='e2e_state'").get()) return false;
    return !!this.store.db.query("SELECT 1 FROM e2e_state WHERE binding=? AND kind='published' AND id=?")
      .get(event.gatewayId, event.eventId);
  }
  async submit(app: Application, id: string, scope: ScopedQuery, action: ConversationAction): Promise<AcceptedAction> {
    if (secureEngineTransport(this.transport)) {
      this.store.log("openclaw_secure_dispatch_blocked");
      this.store.log("openclaw_error_type_gateway");
      throw new CoreError("secure_integration_required", 503);
    }
    const actionId = "clientMessageId" in action ? action.clientMessageId : action.type === "answer_prompt" ? action.answerId : action.clientActionId;
    const key = `${id}:${action.channelId}:${actionId}`, fingerprint = hash(stableJson(action));
    const pending = this.inflight.get(key);
    requireValue(!pending || pending.fingerprint === fingerprint, "idempotency_conflict", 409);
    const task = pending?.task ?? this.executeSubmit(app, id, scope, action);
    if (!pending) this.inflight.set(key, { fingerprint, task });
    try { const result = await task; app.authorize(id, scope); return structuredClone(result); }
    finally { if (this.inflight.get(key)?.task === task) this.inflight.delete(key); }
  }
  /** Same commit/dispatch/ACK boundary as stock Hermes. Queue bytes never leave the connector. */
  dispatchQueued(app: Application, id: string, row: QueueRow): Promise<void> {
    const key = `${id}:${row.buffer_id}`, pending = this.dispatching.get(key);
    if (pending) return pending;
    const task = this.executeQueued(app, id, row);
    this.dispatching.set(key, task);
    void task.then(() => this.dispatching.delete(key), error => { this.dispatching.delete(key); });
    return task;
  }
  /** Durable admission survives a crash, but the app result must reflect the
   * Gateway RPC. Control actions bypass unrelated queued creates so a waiting
   * approval cannot deadlock the metadata barrier protecting that same waiter. */
  async confirmAction(app: Application, id: string, scope: ScopedQuery, action: ConversationAction): Promise<AcceptedAction | undefined> {
    const fingerprint = hash(stableJson(action));
    const actionId = "clientMessageId" in action ? action.clientMessageId : action.type === "answer_prompt" ? action.answerId : action.clientActionId;
    const result = () => this.store.receipt<{ code: string | null; result?: AcceptedAction }>(id, "openclaw_action_result", actionId, fingerprint)?.value
      ?? (action.type === "answer_prompt" ? this.store.receipt<{ code: string | null; result?: AcceptedAction }>(id, "openclaw_approval_result", actionId, fingerprint)?.value : null);
    while (!result()) {
      const row = action.type === "answer_prompt" || action.type === "stop_run"
        ? this.store.db.query<QueueRow, [string, string]>("SELECT * FROM queue WHERE binding_id=? AND COALESCE(json_extract(frame,'$.action.answerId'),json_extract(frame,'$.action.clientActionId'))=? LIMIT 1").get(id, actionId)
        : this.store.firstQueued(id);
      if (!row) break;
      try { await this.dispatchQueued(app, id, row); }
      catch (error) {
        if (!result()) throw new CoreError("openclaw_action_unknown", 409);
      }
    }
    app.authorize(id, scope);
    const outcome = result();
    requireValue(outcome, "openclaw_action_unknown", 409);
    if (outcome.code) throw new CoreError(outcome.code, outcome.code === "openclaw_action_unknown" ? 409 : 400);
    return outcome.result;
  }
  private async executeQueued(app: Application, id: string, row: QueueRow): Promise<void> {
    const ledger = engineLedger(this.transport, id, this.store);
    const identity = ledger.store.get<import("../e2e/ledger").ActionIdentity>(id, "dispatch", row.buffer_id);
    if (!identity || !this.transport.dispatchSecure || !this.transport.acknowledgeSecure) {
      this.store.log("openclaw_secure_dispatch_blocked");
      this.store.log("openclaw_error_type_gateway");
      throw new CoreError("secure_integration_required", 503);
    }
    this.store.log("openclaw_secure_dispatch_started");
    let action: ConversationAction | undefined;
    const saveActionResult = (code: string | null) => {
      if (!action) return;
      const fingerprint = hash(stableJson(action));
      const actionId = "clientMessageId" in action ? action.clientMessageId : action.type === "answer_prompt" ? action.answerId : action.clientActionId;
      const namespace = "clientMessageId" in action ? "clientMessageId" : action.type === "answer_prompt" ? "answerId" : "clientActionId";
      const result = code === null ? this.store.receipt<AcceptedAction>(id, `openclaw_rpc:${action.channelId}:${namespace}:action`, actionId, fingerprint)?.value : undefined;
      if (!this.store.receipt(id, "openclaw_action_result", actionId, fingerprint))
        this.store.saveReceipt(id, "openclaw_action_result", actionId, fingerprint, { code, ...(result ? { result } : {}) }, 200);
    };
    try {
      const frame = JSON.parse(row.frame);
      action = frame.type === "openclaw_action" ? frame.action : undefined;
      const rpcScope = `openclaw_rpc:${identity.root}:${identity.namespace}`;
      const fingerprint = hash(stableJson(frame));
      const saved = this.store.receipt(id, rpcScope, identity.id, fingerprint) ?? (frame.type === "openclaw_action"
        ? this.store.receipt(id, rpcScope + ":action", identity.id, hash(stableJson(frame.action))) : null);
      if (saved) requireValue(["dispatching", "acknowledged"].includes(ledger.state(identity) ?? ""), "openclaw_action_unknown", 409);
      if (saved && ledger.state(identity) === "dispatching") {
        await this.transport.acknowledgeSecure(id, row.buffer_id);
        saveActionResult(null);
        this.store.log("openclaw_secure_dispatch_replayed");
        return;
      }
      const state = ledger.state(identity);
      if (state !== "accepted") {
        if (state === "dispatching") ledger.transition(identity, "outcome_unknown");
        await ledger.mirror();
        this.store.acknowledgeInbound(id, row.buffer_id);
        saveActionResult(state === "acknowledged" ? null : "openclaw_action_unknown");
        this.store.log(state === "acknowledged" ? "openclaw_secure_dispatch_replayed" : "openclaw_secure_dispatch_unknown");
        return;
      }
      if (action && "clientMessageId" in action) {
        const entry = this.entries.get(id)!;
        requireValue(entry.client.connected, "openclaw_not_connected", 503);
        const adapter = entry.adapter;
        if (!adapter.conversations().some(c => c.conversationId === action!.conversationId) && !adapter.canCreateConversation()) {
          // A final delta can precede the queued terminal/history reconciliation.
          // Join that reader once before deferring genuinely waiting approval.
          await adapter.idle();
        }
        requireValue(adapter.conversations().some(c => c.conversationId === action!.conversationId) || adapter.canCreateConversation(), "openclaw_metadata_pending", 503);
      }
      let work: Promise<unknown> | undefined;
      const admitted = await this.transport.dispatchSecure(id, row.buffer_id, () => {
        app.authorize(id, frame.scope);
        requireValue(this.has(id), "binding_not_found", 404);
        this.store.log("openclaw_secure_dispatch_dispatching");
        work = (async () => {
          if (frame.type === "openclaw_action") {
            await this.executeSubmit(app, id, frame.scope, frame.action, rpcScope + ":action", frame.media);
          } else {
            requireValue(frame.type === "openclaw_mutation", "invalid_action");
            const entry = this.entries.get(id)!;
            if (frame.remove) entry.adapter.hide(frame.conversationId);
            else await entry.adapter.rename(frame.conversationId, frame.input.title);
            app.authorize(id, frame.scope);
            this.import(entry);
            this.media.cleanup();
          }
          this.store.saveReceipt(id, rpcScope, identity.id, fingerprint, { confirmed: true }, 200);
        })();
      });
      if (!admitted) { this.store.log("openclaw_secure_dispatch_unknown"); return; }
      requireValue(work, "secure_integration_required", 503);
      await work;
      this.store.log("openclaw_secure_dispatch_confirmed");
      await this.transport.acknowledgeSecure(id, row.buffer_id);
      this.store.log("openclaw_secure_dispatch_acknowledged");
      saveActionResult(null);
      this.store.log("openclaw_secure_dispatch_ok");
    } catch (error) {
      const reason = error instanceof CoreError ? error.code : "";
      if (["openclaw_metadata_pending", "openclaw_not_connected"].includes(reason) && ledger.state(identity) === "accepted") {
        // Retain the unsent item, and return control to the app reader so its
        // approval answer can pass this unrelated create on the next envelope.
        this.store.log(reason === "openclaw_metadata_pending" ? "openclaw_metadata_deferred" : "openclaw_secure_dispatch_deferred");
        this.store.log("openclaw_error_type_gateway");
        throw error;
      }
      // Only locally declared refusal codes can become an app result. A lost
      // receipt, witness error or interrupted dispatch remains unknown.
      const refused = ["openclaw_rpc_rejected", "openclaw_approval_not_applied", "openclaw_prompt_closed", "openclaw_prompt_not_found", "openclaw_not_connected", "openclaw_placement_changed"].includes(reason);
      saveActionResult(refused ? reason : "openclaw_action_unknown");
      this.store.log(error instanceof CoreError ? "openclaw_error_type_gateway" : "openclaw_error_type_native");
      const unknown = error instanceof Error && ["witness_timeout_unknown", "openclaw_action_unknown"].includes(error.message);
      if (ledger.state(identity) === "acknowledged") this.store.log("openclaw_secure_dispatch_acknowledged");
      this.store.log(["dispatching", "acknowledged"].includes(ledger.state(identity) ?? "") || unknown ? "openclaw_secure_dispatch_unknown" : "openclaw_secure_dispatch_blocked");
      if (ledger.state(identity) === "dispatching") {
        ledger.transition(identity, "outcome_unknown");
        try { await ledger.mirror(); }
        catch (mirrorError) { this.store.log("openclaw_secure_witness_unknown"); this.store.log(mirrorError instanceof Error ? "openclaw_error_type_native" : "openclaw_error_type_other"); }
      }
      if (ledger.state(identity) === "outcome_unknown") this.store.acknowledgeInbound(id, row.buffer_id);
      throw error;
    }
  }
  private async executeSubmit(app: Application, id: string, scope: ScopedQuery, action: ConversationAction, receiptScope = "openclaw_action", queuedMedia?: MediaMetadata): Promise<AcceptedAction> {
    const entry = this.entries.get(id)!;
    try {
      requireValue(action.channelId === this.store.binding(id).root_id, "conversation_not_found", 404);
      const fingerprint = hash(stableJson(action));
      const key = "clientMessageId" in action ? action.clientMessageId : action.type === "answer_prompt" ? action.answerId : action.clientActionId;
      const prior = this.store.receipt<AcceptedAction>(id, receiptScope, key, fingerprint);
      if (prior) return prior.value;
      requireValue(entry.client.connected, "openclaw_not_connected", 503);
      // Admission is checked before any remote side effect.
      this.store.admission(id, Buffer.byteLength(JSON.stringify(action)) * 4 + 8192);
      const exists = entry.adapter.conversations().some(c => c.conversationId === action.conversationId);
      if (!exists) {
        requireValue(action.type === "send_text" || action.type === "send_media", "conversation_not_found", 404);
        await entry.adapter.create({ idempotencyKey: action.conversationId }, action.conversationId);
        app.authorize(id, scope);
        this.import(entry);
      }
      const conversation = this.store.conversation(id, action.conversationId);
      requireValue(conversation.channelId === action.channelId, "conversation_not_found", 404);
      if (action.type === "send_media") this.uploads.set(action, queuedMedia ?? this.media.forAction(id, scope, action).metadata);
      const accepted = structuredClone(await entry.adapter.submit(action));
      app.authorize(id, scope);
      this.import(entry);
      // Adapter sequence numbers belong to its journal, not the app feed.
      if (record(accepted.value) && typeof accepted.value.eventId === "string") {
        const event = this.store.receipt<{ sequence: number }>(id, "openclaw_event", accepted.value.eventId, accepted.value.eventId);
        requireValue(event, "openclaw_event_not_imported", 503);
        accepted.value.sequence = event.value.sequence;
      }
      this.store.transaction(() => {
        if (!this.store.receipt(id, receiptScope, key, fingerprint))
          this.store.saveReceipt(id, receiptScope, key, fingerprint, accepted, accepted.status);
        if (action.type === "send_media" && !queuedMedia) this.media.committed(id, action, accepted.value);
      });
      return accepted;
    } catch (error) {
      if (error instanceof OpenClawError) throw new CoreError(error.code, error.outcome === "unknown" ? 409 : 400);
      throw error;
    } finally { this.uploads.delete(action); }
  }
  async mutate(app: Application, id: string, scope: ScopedQuery, conversationId: string, input: PatchConversationRequest | DeleteConversationRequest, remove: boolean): Promise<ConversationDescriptor> {
    requireValue(!secureEngineTransport(this.transport), "secure_integration_required", 503);
    const task = this.executeMutation(app, id, scope, conversationId, input, remove);
    this.mutations.add(task);
    try { return await task; }
    catch (error) {
      if (error instanceof OpenClawError) throw new CoreError(error.code, error.outcome === "unknown" ? 409 : 400);
      throw error;
    } finally { this.mutations.delete(task); }
  }
  private async executeMutation(app: Application, id: string, scope: ScopedQuery, conversationId: string, input: PatchConversationRequest | DeleteConversationRequest, remove: boolean): Promise<ConversationDescriptor> {
    const entry = this.entries.get(id)!;
    const fingerprint = hash(stableJson({ conversationId, input, remove }));
    const prior = this.store.receipt<ConversationDescriptor>(id, "mutation", input.clientActionId, fingerprint);
    if (prior) return prior.value;
    const conversation = this.store.conversation(id, conversationId);
    requireValue(conversation.channelId === input.channelId, "conversation_not_found", 404);
    requireValue(conversation.revision === input.expectedRevision, "revision_conflict", 409);
    this.store.admission(id, 8192);
    const claim = this.store.receipt(id, "openclaw_mutation_claim", input.clientActionId, fingerprint);
    requireValue(!claim, "openclaw_mutation_unknown", 409);
    requireValue(entry.client.connected || remove, "openclaw_not_connected", 503);
    this.store.saveReceipt(id, "openclaw_mutation_claim", input.clientActionId, fingerprint, { state: "unknown" }, 202);
    const updated = remove ? entry.adapter.hide(conversationId) : await entry.adapter.rename(conversationId, (input as PatchConversationRequest).title);
    app.authorize(id, scope);
    this.import(entry);
    this.store.saveReceipt(id, "mutation", input.clientActionId, fingerprint, updated, 200);
    this.media.cleanup();
    return updated;
  }
  async close() {
    const entries = [...this.entries.values()]; this.entries.clear();
    await Promise.all(entries.map(async entry => { await entry.adapter.close(); await entry.task; }));
    await Promise.allSettled([...this.inflight.values()].map(value => value.task));
    await Promise.allSettled(this.mutations);
    await Promise.allSettled(this.dispatching.values());
    await Promise.all(this.closing);
  }
}
