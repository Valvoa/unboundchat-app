// SPDX-License-Identifier: MIT
import { engineLedger, secureEngineTransport } from "./secure-engine-dispatch";
import type { OpenClawBindings } from "./engines";
import { isSecureAction, isSecureAck } from "../e2e/validation";
import type { MultipartMember } from "./multipart";
import type { AckRequest, AckResult, CapabilityProfile, CapabilityProfileRequest, ConversationAction, ConversationDescriptor, ConversationListPage, DeleteConversationRequest, DeviceRegistration, DurableEvent, PatchConversationRequest, ScopedQuery } from "../../../relay/src/conversation-protocol";
import { conversationRequiredCapabilities, isV3Contract, isConversationAction } from "../../../relay/src/conversation-protocol";
import { MAX_APP_RESPONSE_BYTES } from "../../../relay/src/limits";
import { hermesChannelSourceRoute } from "../../../relay/src/hermes-channel-routing";
import { DeliveryStore } from "./store";
import { eventPageMembers, type AcceptedAction, type AppPort, type AppTransport, type InternalEventPage, type OutboundDelivery, type SecureAcceptance } from "./app-transport";
import { record, requireValue } from "../shared/errors";
import { hash } from "../shared/security";
import { stableJson } from "../shared/wire";
import { processContent } from "./content";
import type { MediaService } from "./media";
interface Device {
  id: string;
  generation: string;
  created_at: number;
  revision: number;
  capabilities: string;
  ack: number;
}
export interface CommitHooks {
  beforeHermesRename?: (gatewayId: string, conversationId: string) => void;
  afterCommit?: (direction: "app" | "hermes") => Promise<void>;
}
export class Application implements AppPort {
  engines?: OpenClawBindings;
  hermesClarify?: import("./hermes-approvals").HermesApprovals;
  hermesApprovals?: import("./hermes-approvals").HermesApprovals;
  private engine(id: string): OpenClawBindings | undefined {
    if (!this.store.db.query("SELECT 1 FROM binding_engines WHERE binding_id=?").get(id)) return undefined;
    requireValue(this.engines?.has(id), "openclaw_not_ready", 503);
    return this.engines;
  }
  constructor(readonly store: DeliveryStore, readonly transport: AppTransport, readonly media: MediaService, readonly dispatch: (id: string) => void, readonly hooks: CommitHooks = {}) {
  }
  async discardRecovery(id: string, scope: ScopedQuery, conversation: string, key: string, authorize: () => void): Promise<string> {
    this.authorize(id, scope);
    requireValue(this.hermesApprovals, 'native_recovery_unavailable');
    return this.hermesApprovals.discard(id, conversation, key, () => { this.authorize(id, scope); authorize(); });
  }
  device(id: string, deviceId: string): Device {
    const row = this.store.db.query<Device, [
      string,
      string
    ]>("SELECT * FROM devices WHERE binding_id=? AND id=?").get(id, deviceId);
    requireValue(row, "device_not_found", 403);
    return row;
  }
  register(id: string, deviceId: string): DeviceRegistration {
    this.store.binding(id);
    requireValue(isV3Contract("DeviceRegistrationRequest", { deviceId }), "invalid_request");
    return this.store.transaction(() => {
      const existing = this.store.db.query<Device, [
        string,
        string
      ]>("SELECT * FROM devices WHERE binding_id=? AND id=?").get(id, deviceId);
      requireValue(existing || this.store.count("devices", id) < 32, "device_quota_exceeded", 429);
      if (!existing)
        this.store.db.query("INSERT INTO devices(binding_id,id,generation,created_at) VALUES(?,?,?,?)").run(id, deviceId, crypto.randomUUID(), Date.now());
      const row = this.device(id, deviceId);
      return {
        protocolVersion: 3, deviceId, createdAt: row.created_at, deviceGeneration: row.generation
      };
    });
  }
  retireDevice(id: string, deviceId: string): void {
    // Only the authenticated membership adapter calls this. Pages cascade away;
    // lifetime action receipts are deliberately independent of devices.
    this.store.db.query("DELETE FROM devices WHERE binding_id=? AND id=?").run(id, deviceId);
  }
  adoptMedia(id: string, scope: ScopedQuery, actionId: string, intent: any, manifest: import("../e2e/wire").MediaManifest, bytes: Uint8Array): string {
    this.authorize(id, scope);
    return this.media.adoptVerified(id, scope, actionId, intent, manifest, bytes);
  }
  profile(id: string, deviceId: string, generation: string, request?: CapabilityProfileRequest): CapabilityProfile {
    return this.store.transaction(() => {
      let row = this.device(id, deviceId);
      requireValue(row.generation === generation, "stale_device", 403);
      let changed = false;
      if (request) {
        requireValue(isV3Contract("CapabilityProfileRequest", request), "invalid_request");
        requireValue(request.expectedRevision === row.revision, "revision_conflict", 409);
        const names = [...request.capabilities].sort();
        requireValue(conversationRequiredCapabilities.every(c => names.includes(c)), "unsupported_protocol", 406);
        changed = JSON.stringify(names) !== row.capabilities;
        if (changed) {
          this.store.db.query("UPDATE devices SET capabilities=?,revision=revision+1 WHERE binding_id=? AND id=?").run(JSON.stringify(names), id, deviceId);
          row = this.device(id, deviceId);
        }
      }
      return {
        protocolVersion: 3, deviceId, deviceGeneration: row.generation, capabilityRevision: row.revision, capabilities: JSON.parse(row.capabilities), ...(request ? { changed } : {})
      };
    });
  }
  authorize(id: string, scope: ScopedQuery): void {
    this.store.binding(id);
    requireValue(isV3Contract("ScopedQuery", scope), "invalid_query", 400);
    const row = this.device(id, scope.deviceId);
    requireValue(row.generation === scope.deviceGeneration && row.revision === scope.capabilityRevision, "stale_device", 403);
    const capabilities: string[] = JSON.parse(row.capabilities), offered = scope.accept.split(",");
    requireValue(conversationRequiredCapabilities.every(c => capabilities.includes(c)) && offered.every(c => capabilities.includes(c)), "unsupported_capability", 406);
  }
  conversations(id: string, scope: ScopedQuery, after: number, limit: number, topology?: number): ConversationListPage {
    this.authorize(id, scope);
    requireValue(Number.isSafeInteger(after) && after >= 0 && Number.isSafeInteger(limit) && limit >= 1 && limit <= 100, "invalid_query", 400);
    const revision = this.store.number(id, "topology");
    requireValue(after === 0 || topology === revision, "topology_changed", 409);
    if (topology !== undefined)
      requireValue(topology === revision, "topology_changed", 409);
    const all = this.store.conversations(id), rows = all.slice(after, after + limit);
    return {
      protocolVersion: 3, deviceGeneration: scope.deviceGeneration, capabilityRevision: scope.capabilityRevision, topologyRevision: revision, conversations: rows, nextAfter: after + rows.length < all.length ? after + rows.length : null
    };
  }
  mutate(id: string, scope: ScopedQuery, conversationId: string, input: PatchConversationRequest | DeleteConversationRequest, remove: boolean): ConversationDescriptor | Promise<ConversationDescriptor> {
    this.authorize(id, scope);
    requireValue(isV3Contract(remove ? "DeleteConversationRequest" : "PatchConversationRequest", input), "invalid_request");
    const engine = this.engine(id);
    const secureEngine = !!engine && secureEngineTransport(this.transport);
    if (engine && !secureEngine) return engine.mutate(this, id, scope, conversationId, input, remove);
    const ledger = secureEngine ? engineLedger(this.transport, id, this.store) : undefined;
    const identity = { binding: id, root: input.channelId, namespace: "stockRequestId" as const, id: input.clientActionId };
    const operation = { conversationId, remove, input };
    const fingerprint = hash(stableJson(operation));
    const mutate = () => {
      this.authorize(id, scope);
      const saved = this.store.receipt<ConversationDescriptor>(id, "mutation", input.clientActionId, fingerprint);
      if (saved)
        return saved.value;
      const conversation = this.store.conversation(id, conversationId);
      requireValue(conversation.channelId === input.channelId, "conversation_not_found", 404);
      requireValue(conversation.revision === input.expectedRevision, "revision_conflict", 409);
      const updated = {
        ...conversation, title: remove ? null : (input as PatchConversationRequest).title, jobId: remove ? null : conversation.jobId, lifecycle: remove ? "deleted" as const : "active" as const, updatedAt: Date.now(), revision: conversation.revision + 1
      };
      if (!engine && !remove) this.hooks.beforeHermesRename?.(id, conversationId);
      this.store.putConversation(updated);
      this.store.db.query("UPDATE conversations SET title_owned=0 WHERE binding_id=? AND id=?").run(id, conversationId);
      // A cleared user title is still user-owned. Keep that fact separately
      // from the empty title of a fresh chat, without changing the schema.
      if (!engine && !remove && !this.store.receipt(id, "hermes_title_user", conversationId, "user"))
        this.store.saveReceipt(id, "hermes_title_user", conversationId, "user", { owned: true }, 200);
      if (remove) {
        if (ledger) {
          const queued = this.store.db.query<{ buffer_id: string }, [string, string]>("SELECT buffer_id FROM queue WHERE binding_id=? AND conversation_id=?").all(id, conversationId);
          for (const row of queued) {
            const old = ledger.store.get<import("../e2e/ledger").ActionIdentity>(id, "dispatch", row.buffer_id);
            if (old && ledger.state(old) === "accepted") {
              // A tombstone fences unsent work too. No retry may resurrect it.
              ledger.transition(old, "dispatching");
              ledger.transition(old, "outcome_unknown");
              this.store.log("openclaw_secure_dispatch_superseded");
            }
          }
        }
        this.store.db.query("DELETE FROM queue WHERE binding_id=? AND conversation_id=?").run(id, conversationId);
        this.media.deleteConversation(id, conversationId);
        this.store.db.query("DELETE FROM events WHERE binding_id=? AND conversation_id=?").run(id, conversationId);
        // Keep lifetime replay identities while retiring ownership in the same
        // transaction that removes the messages those owners would finalize.
        const streams = this.store.db.query<{ id: string; json: string }, [string, string]>("SELECT r.id,r.json FROM receipts r JOIN messages m ON m.binding_id=r.binding_id AND m.id=r.id WHERE r.binding_id=? AND r.scope='hermes_stream' AND m.conversation_id=?").all(id, conversationId);
        for (const row of streams) {
          const stream = this.store.receiptValue<object>(id, "hermes_stream", row.id, row.json);
          this.store.writeReceiptValue(id, "hermes_stream", row.id, { ...stream, state: "deleted" });
        }
        if (streams.length) this.store.log("hermes_streams_retired", streams.length);
        this.store.db.query("DELETE FROM messages WHERE binding_id=? AND conversation_id=?").run(id, conversationId);
      }
      if (ledger) {
        this.store.admission(id, 8192, true);
        const bufferId = crypto.randomUUID();
        this.store.next(id, "inbound");
        this.store.enqueue(id, conversationId, bufferId, { type: "openclaw_mutation", scope, conversationId, input, remove });
        ledger.store.put(id, "dispatch", bufferId, identity);
      }
      this.store.saveReceipt(id, "mutation", input.clientActionId, fingerprint, updated, 200);
      this.store.log(remove ? "conversation_deleted" : "conversation_patched");
      return updated;
    };
    const result = this.store.transaction(() => ledger ? ledger.accept(identity, operation, mutate) as ConversationDescriptor : mutate());
    if (remove) this.media.cleanup();
    if (ledger) {
      this.store.log("openclaw_secure_dispatch_accepted");
      return ledger.mirror().then(async () => {
        await ledger.verifyLive();
        this.dispatch(id);
        return result;
      });
    }
    this.dispatch(id);
    return result;
  }
  async submitSecure(id: string, scope: ScopedQuery, action: ConversationAction, acceptance: SecureAcceptance): Promise<AcceptedAction> {
    return this.submit(id, scope, action, acceptance);
  }
  async submit(id: string, scope: ScopedQuery, action: ConversationAction, acceptance?: SecureAcceptance): Promise<AcceptedAction> {
    this.authorize(id, scope);
    requireValue(acceptance ? isSecureAction(action) : isConversationAction(action), "invalid_action");
    const capability = {
      send_text: "typed_text_actions", send_reply: "reply_references", send_media: "private_media", stop_run: "live_stop", answer_prompt: "interactive_prompts"
    }[action.type];
    requireValue(scope.accept.split(",").includes(capability), "unsupported_capability", 406);
    const engine = this.engine(id);
    if (engine && !acceptance) return engine.submit(this, id, scope, action);
    if (engine) engineLedger(this.transport, id, this.store);
    if (!engine && action.type === "answer_prompt") {
      const target = this.store.message(id, action.promptMessageId, action.conversationId);
      if (target.metadata.contentKind === "prompt" && target.metadata.prompt.kind === "approval" &&
        (!acceptance || !this.hermesApprovals?.cards.get(id, action.promptId))) {
        // Log outside the acceptance transaction: refusal rolls that transaction
        // back, and must not erase the evidence explaining the blocked tap.
        this.store.log("hermes_approval_stock_answer_blocked");
        requireValue(false, "prompt_outdated", 409);
      }
    }
    const key = "clientMessageId" in action ? action.clientMessageId : action.type === "stop_run" ? action.clientActionId : action.answerId;
    const namespace = "clientMessageId" in action ? "clientMessageId" : action.type === "stop_run" ? "clientActionId" : "answerId";
    const receiptScope = acceptance ? `e2e:${action.channelId}:${namespace}` : "clientMessageId" in action ? `app:${action.channelId}` : "control";
    const fingerprint = hash(stableJson(acceptance?.operation ?? action));
    let delivery: OutboundDelivery | undefined;
    const accept = (): AcceptedAction => {
      this.authorize(id, scope);
      const saved = this.store.receipt(id, receiptScope, key, fingerprint);
      if (saved)
        return { status: saved.status, value: saved.value };
      // E2E guards share this store, so prompt CAS rolls back with queue/receipt.
      acceptance?.beforeAccept();
      const binding = this.store.binding(id);
      requireValue(action.channelId === binding.root_id, "conversation_not_found", 404);
      let conversation: ConversationDescriptor;
      const exists = this.store.db.query("SELECT 1 FROM conversations WHERE binding_id=? AND id=?").get(id, action.conversationId);
      this.store.admission(id, Buffer.byteLength(stableJson(action)) * 4 + 8192, true);
      if (!exists) {
        requireValue(action.type === "send_text" || action.type === "send_media", "conversation_not_found", 404);
        requireValue(engine || this.store.rootMode(id) === "group", "threads_require_group_root", 409);
        const now = Date.now();
        conversation = {
          gatewayId: id, channelId: binding.root_id, conversationId: action.conversationId, threadId: action.conversationId, legacyChannelId: null, parentConversationId: binding.root_id, title: null, origin: "user", jobId: null, lifecycle: "active", createdAt: now, updatedAt: now, revision: 1
        };
        this.store.putConversation(conversation);
      }
      else
        conversation = this.store.conversation(id, action.conversationId);
      requireValue(conversation.channelId === action.channelId, "conversation_not_found", 404);
      const messageId = "clientMessageId" in action ? action.clientMessageId : crypto.randomUUID();
      let promptEdit: DurableEvent | undefined;
      let text = "text" in action ? action.text : action.type === "send_media" ? action.caption : action.type === "stop_run" ? "/stop" : "";
      let metadata: DurableEvent["metadata"] = { version: 2, contentKind: "text", textFormat: "plain" };
      const route = conversation.threadId === null
        ? hermesChannelSourceRoute({ channelId: binding.root_id, parentChannelId: null, rootRoutingMode: this.store.rootMode(id) })
        : {
          appChannelId: conversation.conversationId, chatId: binding.root_id, chatType: "thread" as const, threadId: conversation.threadId
        };
      // hermes-inbound-frame.ts pulls in Workerd via its payload types. This is
      // the same minimal wire builder: contract §3, ws_transport.py _event_from_wire.
      const wireEvent: Record<string, unknown> = {
        text, message_type: action.type === "stop_run" || action.type === "answer_prompt" ? "command" : "text", message_id: messageId, source: {
          platform: "relay", chat_id: route.chatId, chat_type: route.chatType, chat_name: "UnboundChat", user_id: binding.owner_id, user_name: "Owner", message_id: messageId, thread_id: route.threadId, chat_topic: null
        }
      };
      if (action.type === "send_reply" || action.type === "send_media" && action.replyToMessageId) {
        const targetId = action.replyToMessageId!;
        const target = this.store.message(id, targetId, conversation.conversationId);
        wireEvent.reply_to_message_id = targetId;
        wireEvent.reply_to = { text: target.content, author: target.direction === "hermes_to_app" ? "Hermes" : "Owner", is_own: target.direction === "app_to_hermes" };
        metadata = { ...metadata, replyToMessageId: targetId };
      }
      if (action.type === "answer_prompt") {
        const target = this.store.message(id, action.promptMessageId, conversation.conversationId);
        requireValue(target.metadata.contentKind === "prompt" && target.metadata.prompt.promptId === action.promptId, "prompt_not_found", 404);
        const prompt = target.metadata.prompt;
        if (!engine && prompt.kind === "approval") {
          const native = acceptance && this.hermesApprovals?.cards.get(id, action.promptId);
          requireValue(native, "prompt_outdated", 409);
          requireValue(native.choices?.includes(action.optionId as import("./hermes-actions").ApprovalChoice), "prompt_outdated", 409);
        }
        if (!engine && ("multiSelect" in prompt || "answerText" in action)) {
          const native = acceptance && this.hermesClarify?.cards.get(id, action.promptId);
          requireValue(native && prompt.kind === "clarify" && "multiSelect" in prompt, "prompt_outdated", 409);
          requireValue(action.optionId !== 'other' || "answerText" in action, "invalid_action");
          requireValue(!("answerText" in action) || action.optionId === 'other', "invalid_action");
        }
        requireValue(prompt.state === "open" && prompt.options.some(o => o.id === action.optionId), "prompt_not_open", 409);
        text = `/${action.optionId}`;
        wireEvent.text = text;
        wireEvent.prompt_response = { prompt_id: action.promptId, option_id: action.optionId, prompt_message_id: action.promptMessageId };
        const updated = { ...target, metadata: { ...target.metadata, prompt: { ...prompt, state: "submitted" as const, selectedOptionId: action.optionId } } };
        promptEdit = updated;
      }
      if (action.type === "send_media") {
        const media = this.media.forAction(id, scope, action);
        // Stock's unmodified RelayMediaClient refuses zero bytes and >25 MiB.
        // E2E staging supports its own 100-MiB cap; do not claim agent delivery.
        requireValue(engine || !acceptance || media.metadata.media.size > 0 && media.metadata.media.size <= 25 * 1024 * 1024, "stock_media_size_unsupported", 422);
        metadata = media.metadata;
        wireEvent.message_type = action.mediaKind === "image" ? "photo" : action.mediaKind;
        wireEvent.media_urls = [this.media.stockUrl(media.metadata.media.mediaId)];
        wireEvent.media = [{
          url: this.media.stockUrl(media.metadata.media.mediaId), mime: media.metadata.media.mime, filename: media.metadata.media.filename, size: media.metadata.media.size
        }];
      }
      const bufferId = crypto.randomUUID(), eventId = crypto.randomUUID();
      let event: DurableEvent | undefined;
      if (action.type !== "stop_run" && !(engine && "clientMessageId" in action)) {
        event = promptEdit ? {
          ...promptEdit, eventId, sequence: this.store.next(id, "feed"), createdAt: Date.now(), type: "message_edited", conversation
        } : {
          eventId, sequence: this.store.next(id, "feed"), createdAt: Date.now(), type: "message_created", gatewayId: id, channelId: conversation.channelId, conversationId: conversation.conversationId, messageId, direction: "app_to_hermes", content: text, metadata, conversation
        };
        if (event.direction === "hermes_to_app")
          delivery = processContent({ op: "edit", content: event.content }, event);
        this.store.addEvent(event, delivery);
      }
      // Engine sends have no local inbound event; prompt edits are outbound
      // snapshots and Stop has no event. Each still owns a fresh queue slot.
      if (action.type === "stop_run" || promptEdit || engine)
        this.store.next(id, "inbound");
      const native = action.type === "answer_prompt" && !engine ? this.hermesApprovals?.cards.get(id, action.promptId) ?? this.hermesClarify?.cards.get(id, action.promptId) : null;
      const frame = native ? { type: native.answers ? "hermes_native_clarify" : "hermes_native_approval", target: native.target, promptVersion: (acceptance!.operation as { promptVersion: string }).promptVersion, action, scope } : engine ? { type: "openclaw_action", action, scope, ...(action.type === "send_media" ? { media: metadata } : {}) } : { type: "inbound", event: wireEvent, bufferId };
      this.store.enqueue(id, conversation.conversationId, bufferId, frame);
      acceptance?.onQueued?.(bufferId);
      const common = {
        protocolVersion: 3, gatewayId: id, channelId: conversation.channelId, conversationId: conversation.conversationId
      };
      const value = action.type === "stop_run" ? {
        ...common, type: "stop_requested", clientActionId: action.clientActionId, state: "requested"
      } : action.type === "answer_prompt" ? {
        ...common, type: "prompt_answer_accepted", promptMessageId: action.promptMessageId, promptId: action.promptId, answerId: action.answerId, optionId: action.optionId, state: "submitted", bufferId, eventId, sequence: event!.sequence, ...(acceptance ? { promptVersion: (acceptance.operation as { promptVersion: string }).promptVersion } : {})
      } : {
        ...common, type: "message_accepted", messageId, bufferId, eventId, sequence: event?.sequence ?? 0
      };
      const status = action.type === "stop_run" || action.type === "answer_prompt" ? 202 : 201;
      this.store.saveReceipt(id, receiptScope, key, fingerprint, value, status);
      if (action.type === "send_media" && !engine)
        this.media.committed(id, action, value);
      this.store.log("app_action_committed");
      if (engine) this.store.log("openclaw_secure_dispatch_accepted");
      return { status, value };
    };
    const accepted = this.store.transaction(() => acceptance?.commit ? acceptance.commit(accept) : accept());
    // Crash here leaves both receipt and queue. Retries return that receipt;
    // reconnect drains the queue using the original buffer/message identity.
    await this.hooks.afterCommit?.("app");
    this.authorize(id, scope);
    if (delivery) {
      try {
        this.transport.publish(delivery);
      }
      catch (error) {
        this.store.log("transport_publish_failed");
      }
    }
    this.dispatch(id);
    if (engine && acceptance) {
      const confirmed = await engine.confirmAction(this, id, scope, action);
      if ("clientMessageId" in action) {
        // The ledger holds admission; only a Gateway-confirmed event may make
        // a local draft Sent, including through the paged outgoing echo.
        requireValue(confirmed, "openclaw_action_unknown", 409);
        if (action.type === "send_media") this.media.committed(id, action, confirmed.value);
        return confirmed;
      }
    }
    return accepted;
  }
  events(id: string, scope: ScopedQuery, after: number, limit: number): InternalEventPage {
    this.authorize(id, scope);
    requireValue(Number.isSafeInteger(after) && after >= 0 && Number.isSafeInteger(limit) && limit >= 1 && limit <= 100, "invalid_query", 400);
    const latest = this.store.number(id, "feed");
    requireValue(after <= latest, "invalid_cursor", 409);
    return this.store.transaction(() => {
      const rows = this.store.db.query<{
        sequence: number;
        json: string;
        member: string | null;
      }, [
          string,
          number,
          number
        ]>("SELECT sequence,json,delivery -> '$.multipart' AS member FROM events WHERE binding_id=? AND sequence>? ORDER BY sequence LIMIT ?").all(id, after, limit);
      const next = rows[0]?.sequence ?? latest + 1;
      const base = { protocolVersion: 3 as const, deviceGeneration: scope.deviceGeneration };
      if (next > after + 1 && after < latest) {
        this.pageEvidence(id, scope.deviceId, after, next - 1, "gap");
        return {
          ...base, kind: "gap", events: [], gap: {
            fromExclusive: after, throughCursor: next - 1, reason: "history_unavailable", countsComplete: false
          }, nextCursor: next - 1
        };
      }
      const events: DurableEvent[] = [];
      const members: (MultipartMember | null)[] = [];
      let responseBytes = 512;
      for (const row of rows) {
        if (row.sequence !== after + events.length + 1)
          break;
        const bytes = Buffer.byteLength(row.json) + 1;
        if (responseBytes + bytes > MAX_APP_RESPONSE_BYTES)
          break;
        events.push(JSON.parse(row.json));
        members.push(row.member === null ? null : JSON.parse(row.member));
        responseBytes += bytes;
      }
      const cursor = events.at(-1)?.sequence ?? after;
      if (events.length)
        this.pageEvidence(id, scope.deviceId, after, cursor, "events");
      return {
        ...base, kind: events.length ? "events" : "empty", events, nextCursor: cursor, ...(members.some(member => member !== null) ? { [eventPageMembers]: members } : {})
      };
    });
  }
  private pageEvidence(id: string, deviceId: string, start: number, finish: number, kind: "events" | "gap"): void {
    const touching = this.store.db.query<{
      start: number;
      finish: number;
    }, [
        string,
        string,
        string,
        number,
        number
      ]>("SELECT start,finish FROM pages WHERE binding_id=? AND device_id=? AND kind=? AND start<=? AND finish>=?").all(id, deviceId, kind, finish, start);
    for (const row of touching) {
      start = Math.min(start, row.start);
      finish = Math.max(finish, row.finish);
      this.store.db.query("DELETE FROM pages WHERE binding_id=? AND device_id=? AND start=? AND finish=?").run(id, deviceId, row.start, row.finish);
    }
    requireValue((this.store.db.query("SELECT COUNT(*) AS n FROM pages WHERE binding_id=? AND device_id=?").get(id, deviceId) as {
      n: number;
    }).n < 10000, "storage_overflow", 507);
    this.store.db.query("INSERT OR IGNORE INTO pages(binding_id,device_id,start,finish,kind) VALUES(?,?,?,?,?)").run(id, deviceId, start, finish, kind);
  }
  ack(id: string, scope: ScopedQuery, input: AckRequest): AckResult {
    this.authorize(id, scope);
    requireValue(isV3Contract("AckRequest", input), "invalid_request");
    return this.acknowledge(id, scope, input);
  }
  ackSecure(id: string, scope: ScopedQuery, input: AckRequest): AckResult {
    this.authorize(id, scope);
    requireValue(isSecureAck(input), "invalid_request");
    return this.acknowledge(id, scope, input);
  }
  private acknowledge(id: string, scope: ScopedQuery, input: AckRequest): AckResult {
    return this.store.transaction(() => {
      const fingerprint = hash(stableJson(input)), receiptScope = `ack:${scope.deviceId}`;
      const saved = this.store.receipt<AckResult>(id, receiptScope, String(input.throughCursor), fingerprint);
      if (saved)
        return saved.value;
      const device = this.device(id, scope.deviceId), cursor = input.throughCursor;
      requireValue(cursor >= device.ack && cursor <= this.store.number(id, "feed"), "invalid_ack", 409);
      if (cursor > device.ack) {
        const rows = this.store.db.query<{
          start: number;
          finish: number;
          kind: string;
        }, [
            string,
            string,
            number
          ]>("SELECT start,finish,kind FROM pages WHERE binding_id=? AND device_id=? AND start<? ORDER BY start,finish").all(id, scope.deviceId, cursor);
        let covered = device.ack;
        for (const row of rows) {
          if (row.start > covered)
            break;
          covered = Math.max(covered, row.finish);
        }
        requireValue(covered >= cursor, "unread_prefix", 409);
        requireValue(rows.some(row => row.kind === "events" && row.start < cursor && row.finish >= cursor) && this.store.db.query("SELECT 1 FROM events WHERE binding_id=? AND sequence=?").get(id, cursor), "history_gap_not_acknowledgeable", 409);
      }
      const mediaDispositions = this.media.ack(id, scope, device.ack, cursor, input.mediaDispositions);
      this.store.db.query("UPDATE devices SET ack=? WHERE binding_id=? AND id=?").run(cursor, id, scope.deviceId);
      this.store.db.query("DELETE FROM pages WHERE binding_id=? AND device_id=? AND finish<=?").run(id, scope.deviceId, cursor);
      const result: AckResult = {
        protocolVersion: 3, deviceGeneration: scope.deviceGeneration, throughCursor: cursor, ...(mediaDispositions.length ? { mediaDispositions } : {})
      };
      this.store.saveReceipt(id, receiptScope, String(cursor), fingerprint, result, 200);
      return result;
    });
  }
  upload(id: string, scope: ScopedQuery, request: Request) {
    this.authorize(id, scope);
    return this.media.uploadApp(id, scope, request, () => this.authorize(id, scope));
  }
  download(id: string, scope: ScopedQuery, mediaId: string, address: {
    eventId: string;
    channelId: string;
    conversationId: string;
  }) {
    this.authorize(id, scope);
    return this.media.downloadApp(id, scope, mediaId, address);
  }
  mediaStatus(id: string, scope: ScopedQuery, actionId: string) {
    this.authorize(id, scope);
    return this.media.status(id, scope, actionId);
  }
}
