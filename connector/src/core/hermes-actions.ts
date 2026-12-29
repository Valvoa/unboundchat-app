// SPDX-License-Identifier: MIT
import type { ConversationDescriptor, DurableEvent, MediaMetadata, PromptMetadata } from "../../../relay/src/conversation-protocol";
import { isTurnId, isV3Contract } from "../../../relay/src/conversation-protocol";
import { parseHermesRelaySessionRoute } from "../../../relay/src/hermes-channel-routing";
import { DeliveryStore } from "./store";
import { processContent } from "./content";
import type { AppTransport, OutboundDelivery } from "./app-transport";
import type { MediaService } from "./media";
import { CoreError, record, requireValue } from "../shared/errors";
import { hash } from "../shared/security";
import { mediaKind } from "../shared/media-validation";
import { stableJson } from "../shared/wire";
import { fitsOneEvent, LONG_TEXT_MAX_PARTS, LONG_TEXT_MAX_UNITS, planStockSplit, type StockSplit } from "./long-text";
import { describeMultipart, type MultipartMember } from "./multipart";

/** Every operation below is stock contract §4, adapter.py send/edit/send_typing,
 * send_prompt, send_reaction, create_handoff_thread/rename_handoff_thread and
 * ws_transport.py send_outbound/get_chat_info/send_follow_up. No provider I/O.
 */
type ReplyMetadata = DurableEvent["metadata"] & { interrupted?: boolean };
interface StreamReply { owner: string; conversationId: string; state: "open" | "complete" | "interrupted" | "deleted"; }
/** `delivery` is the head (the only one for an unsplit message); `deliveries`
 * holds every part of the answer in sequence order. */
export interface HandledAction { result: Record<string, unknown>; delivery?: OutboundDelivery; deliveries: OutboundDelivery[] }
/** Queue every part of one answer in a single commit. The E2E store shares
 * this database connection and owns this transaction, so each publish
 * becomes a savepoint and the E2E quota is measured once: one durable write
 * for N parts, well inside stock's 30 s `outbound_result` wait (64 parts on a
 * store at 98 % of its 384 MiB cap: about 0.1 s). A part whose publish fails
 * is left to outbound replay, as for any message.
 *
 * This never throws. The answer and its outbox rows are already committed, so
 * a failed BEGIN or COMMIT here (another process holds the write lock past
 * `busy_timeout`, or the disk is full) rolls back only the queueing, and
 * outbound replay delivers every part. Failing the action instead would tell
 * stock a committed answer failed: it would show its plain-text fallback next
 * to the answer, or resend it as a second copy after a dropped socket. */
export function offerInOneCommit(store: DeliveryStore, offer: (delivery: OutboundDelivery) => void, deliveries: readonly OutboundDelivery[]): void {
  if (deliveries.length < 2) { for (const delivery of deliveries) offer(delivery); return; }
  try { store.publishTransaction(() => { for (const delivery of deliveries) offer(delivery); }); }
  catch (error) {
    // The same database may refuse the log too. Replay still owns delivery,
    // and each of its publish attempts reports its own failure.
    try { store.log("transport_publish_failed"); }
    catch (logError) { return; }
  }
}
/** Part k (k >= 2) of a split answer. Ids are opaque everywhere, so `:` is safe. */
function partId(messageId: string, k: number): string {
  const id = `${messageId}:${k}`;
  return [...id].length <= 200 ? id : `${hash(messageId).slice(0, 40)}:${k}`;
}
const stockApprovalReplies = {
  approve: { ids: ['once', 'session', 'always'], line: 'Your reply may answer another waiting request. To answer, reply /approve.' },
  deny: { ids: ['deny'], line: 'Your reply may answer another waiting request. To answer, reply /deny.' },
  both: 'Your reply may answer another waiting request. To answer, reply /approve or /deny.',
};

const validStockContent = fitsOneEvent;

function stockApprovalText(content: string, options: unknown): string {
  if (!Array.isArray(options)) return content;
  const approve = options.some(option => record(option) && typeof option.id === 'string' && stockApprovalReplies.approve.ids.includes(option.id));
  const deny = options.some(option => record(option) && typeof option.id === 'string' && stockApprovalReplies.deny.ids.includes(option.id));
  const line = approve && deny ? stockApprovalReplies.both
    : approve ? stockApprovalReplies.approve.line : deny ? stockApprovalReplies.deny.line : undefined;
  if (!line) return content;
  const reply = content + '\n\n' + line;
  // The durable wire has the same content limit as the incoming action.
  return validStockContent(reply) ? reply : content;
}

export class HermesActions {
  private flushingRecovery = new Set<string>();
  /** Refusal diagnostics raised inside the recovery flush's outer transaction.
   * They are written after its rollback, which would otherwise erase them. */
  private flushRefusals: { code: string; count: number }[] | null = null;
  recoveryBlocks?: (id: string, conversation: string) => boolean;
  constructor(readonly store: DeliveryStore, readonly media: MediaService, readonly transport: AppTransport) {
  }
  /** Records why an action was refused, after the rollback of its writes. */
  private logRefusal(code: string, count = 1): void {
    if (this.flushRefusals) this.flushRefusals.push({ code, count });
    else this.store.log(code, count);
  }
  flushRecovery(id: string, offer: (delivery: OutboundDelivery) => void): void {
    const rows = this.store.db.query<{ id: string; json: string }, [string]>(
      "SELECT id,json FROM receipts WHERE binding_id=? AND scope='hermes_recovery_output' ORDER BY rowid").all(id);
    for (const row of rows) {
      const saved = this.store.receiptValue<any>(id, 'hermes_recovery_output', row.id, row.json);
      if (saved.done) continue;
      const metadata = record(saved.action.metadata) ? saved.action.metadata : {};
      const route = this.store.route(id, saved.action.chat_id, metadata.thread_id);
      if (this.recoveryBlocks?.(id, route.conversationId)) continue;
      this.flushingRecovery.add(id);
      const refusals: { code: string; count: number }[] = this.flushRefusals = [];
      let result: ReturnType<HermesActions['handle']>;
      try {
        result = this.store.transaction(() => {
          const result = this.handle(id, row.id, saved.action, saved.preparedMediaId, saved.socketId);
          // The ordinary stock receipt now owns replay/idempotency. Keep
          // only outstanding output in this queue.
          this.store.db.query("DELETE FROM receipts WHERE binding_id=? AND scope='hermes_recovery_output' AND id=?").run(id, row.id);
          return result;
        });
      } catch (error) {
        this.flushRefusals = null;
        for (const { code, count } of refusals) this.store.log(code, count);
        throw error;
      } finally { this.flushingRecovery.delete(id); this.flushRefusals = null; }
      offerInOneCommit(this.store, offer, result.deliveries);
      this.store.log('hermes_crash_recovery_output_released');
    }
  }
  async prepareMedia(id: string, requestId: string, action: Record<string, unknown>, current: () => void, signal?: AbortSignal): Promise<string | undefined> {
    if (action.op !== "send_media") return undefined;
    const fingerprint = hash(stableJson(action));
    if (this.store.receipt(id, "stock", requestId, fingerprint)) return undefined;
    requireValue(typeof action.source_url === "string" && action.source_url.length <= 2048, "unsupported_media_source");
    let url: URL;
    try { url = new URL(action.source_url); } catch (error) { throw new CoreError("unsupported_media_source"); }
    requireValue(["http:", "https:"].includes(url.protocol) && !url.username && !url.password && !url.hash, "unsupported_media_source");
    const localId = /^\/relay\/media\/([a-f0-9-]{36})$/.exec(url.pathname)?.[1];
    if (localId && this.media.stockUrl(localId) === url.href) return localId;
    requireValue(["image", "video", "document", "voice", "audio"].includes(String(action.media_kind)), "invalid_media_kind");
    const revalidate = () => {
      current();
      const binding = this.store.binding(id), metadata = record(action.metadata) ? action.metadata : {};
      requireValue(metadata.profile === undefined || metadata.profile === binding.profile, "profile_mismatch", 403);
      requireValue(metadata.user_id === undefined || metadata.user_id === binding.owner_id, "owner_mismatch", 403);
      requireValue(typeof action.chat_id === "string", "invalid_action");
      this.store.route(id, action.chat_id, metadata.thread_id);
    };
    revalidate();
    return this.media.importStock(id, requestId, fingerprint, url, action.media_kind as MediaMetadata["media"]["kind"], typeof action.filename === "string" ? action.filename : "attachment", revalidate, signal);
  }
  /** Parts for a non-streamed `send`/`follow_up` whose text does not fit one
   * event; null when the content fits or the operation keeps its one-event
   * limit (edit, prompt, media caption, streaming send: an open stream is
   * edited by id later). Over the caps the answer is refused with
   * `invalid_content`, so stock shows its visible plain-text fallback. */
  private longTextSplit(action: Record<string, unknown>): StockSplit | null {
    const content = action.content;
    if (!["send", "follow_up"].includes(String(action.op)) || typeof content !== "string" || validStockContent(content) ||
      record(action.metadata) && action.metadata.streaming === true) return null;
    const split = content.length <= LONG_TEXT_MAX_UNITS ? planStockSplit(content) : null;
    if (!split || split.parts.length > LONG_TEXT_MAX_PARTS) {
      this.logRefusal("hermes_long_text_rejected", content.length);
      throw new CoreError("invalid_content");
    }
    return split;
  }
  handle(id: string, requestId: string, action: Record<string, unknown>, preparedMediaId?: string, socketId = "local"): HandledAction {
    const fingerprint = hash(stableJson(action));
    const split = this.longTextSplit(action);
    const parts = split?.parts ?? null;
    try { return this.store.transaction((): HandledAction => {
      const saved = this.store.receipt<Record<string, unknown>>(id, "stock", requestId, fingerprint);
      if (saved)
        return { result: saved.value, deliveries: [] };
      const binding = this.store.binding(id), metadata = record(action.metadata) ? action.metadata : {};
      requireValue(metadata.profile === undefined || metadata.profile === binding.profile, "profile_mismatch", 403);
      requireValue(metadata.user_id === undefined || metadata.user_id === binding.owner_id, "owner_mismatch", 403);
      let chat = action.chat_id, thread = metadata.thread_id;
      if (action.op === "follow_up") {
        const route = parseHermesRelaySessionRoute(action.session_key);
        requireValue(route, "invalid_session");
        chat = route.chatId;
        thread = route.threadId;
      }
      requireValue(typeof chat === "string", "invalid_action");
      const conversation = this.store.route(id, chat, thread);
      let held = false, heldSlots = 0;
      for (const row of this.store.db.query<{ id: string; json: string }, [string]>(
        "SELECT id,json FROM receipts WHERE binding_id=? AND scope='hermes_recovery_output'").all(id)) {
        const value = this.store.receiptValue<any>(id, 'hermes_recovery_output', row.id, row.json);
        if (value.done) continue;
        held ||= value.conversation === conversation.conversationId;
        heldSlots += typeof value.slots === 'number' ? value.slots : 1;
      }
      if (!this.flushingRecovery.has(id) && (this.recoveryBlocks?.(id, conversation.conversationId) || held) &&
          ['send', 'follow_up', 'edit', 'prompt', 'react', 'send_media'].includes(String(action.op))) {
        // Only what the flush can commit is held: a long send/follow_up splits
        // there; every other long content is refused now, as unheld.
        requireValue(action.op === 'react' || validStockContent(action.content) || parts !== null, 'invalid_content');
        const old = this.store.receipt(id, 'hermes_recovery_output', requestId, fingerprint);
        if (!old) {
          // Admit the event slots the flush will write: one per part, after
          // the slots of the output already held. A hold that succeeds then
          // always has its event slots at the flush, unless other
          // conversations fill the store in between. Bytes are admitted for
          // this output alone, so the flush can still be refused for space.
          const slots = parts?.length ?? 1;
          this.store.admission(id, Buffer.byteLength(stableJson(action)) * 4 + 8192 * slots, false, slots + heldSlots);
          this.store.saveReceipt(id, 'hermes_recovery_output', requestId, fingerprint,
            { action, conversation: conversation.conversationId, ...(preparedMediaId === undefined ? {} : { preparedMediaId }), socketId, done: false, slots }, 200);
          this.store.log('hermes_crash_recovery_output_held');
        }
        return { result: { success: true, message_id: typeof action.message_id === 'string' ? action.message_id : requestId }, deliveries: [] };
      }
      if (action.op === "typing") {
        // Hermes sends empty content for "stop typing": clear the status now,
        // as Simple mode does, instead of showing "typing" until it expires.
        if (action.content === "") {
          this.transport.transient(id, { version: 2, type: "transient_status_clear", channelId: conversation.channelId, conversationId: conversation.conversationId });
          return { result: { success: true }, deliveries: [] };
        }
        this.transport.transient(id, {
          version: 2, type: "transient_status", channelId: conversation.channelId, conversationId: conversation.conversationId, status: action.content ? "working" : "typing",
          ...(isTurnId(metadata.message_id) ? { turnId: metadata.message_id } : {}), expiresAt: Date.now() + 10000
        });
        return { result: { success: true }, deliveries: [] };
      }
      requireValue(this.store.count("receipts", id) < this.store.limits.maxReceipts, "storage_overflow", 507);
      if (action.op === "get_chat_info")
        return this.save(id, requestId, fingerprint, { success: true, chat_info: { name: conversation.title ?? "UnboundChat", type: conversation.threadId === null ? this.store.rootMode(id) : "thread" } });
      if (action.op === "thread_create") {
        requireValue(conversation.threadId === null && this.store.rootMode(id) === "group", "invalid_thread_parent");
        requireValue(isV3Contract("PatchConversationRequest", {
          channelId: chat, clientActionId: crypto.randomUUID(), expectedRevision: 1, title: action.thread_name
        }), "invalid_thread_name");
        requireValue(metadata.job_id === undefined || typeof metadata.job_id === "string" && metadata.job_id.length > 0 && metadata.job_id.length <= 200, "invalid_job_id");
        const now = Date.now(), threadId = crypto.randomUUID();
        const child: ConversationDescriptor = {
          ...conversation, conversationId: threadId, threadId, legacyChannelId: null, parentConversationId: conversation.conversationId, title: action.thread_name as string, origin: metadata.job_id ? "cron" : "agent_thread", jobId: typeof metadata.job_id === "string" ? metadata.job_id : null, createdAt: now, updatedAt: now, revision: 1
        };
        this.store.putConversation(child);
        this.store.log("thread_created");
        return this.save(id, requestId, fingerprint, { success: true, thread_id: threadId });
      }
      if (action.op === "thread_rename") {
        requireValue(typeof action.message_id === "string", "unknown_thread", 404);
        const target = this.store.route(id, chat, action.message_id);
        requireValue(isV3Contract("PatchConversationRequest", {
          channelId: chat, clientActionId: crypto.randomUUID(), expectedRevision: target.revision, title: action.thread_name
        }), "invalid_thread_name");
        if (action.only_if_connector_created === true) {
          const ownership = this.store.db.query<{
            initial_name: string | null;
            title_owned: number;
          }, [
              string,
              string
            ]>("SELECT initial_name,title_owned FROM conversations WHERE binding_id=? AND id=?").get(id, target.conversationId)!;
          requireValue(ownership.title_owned === 1 && ownership.initial_name === target.title, "thread_title_changed", 409);
        }
        requireValue(action.only_if_current_name === undefined || action.only_if_current_name === target.title, "thread_title_changed", 409);
        this.store.putConversation({
          ...target, title: action.thread_name as string, updatedAt: Date.now(), revision: target.revision + 1
        });
        if (action.only_if_connector_created !== true)
          this.store.db.query("UPDATE conversations SET title_owned=0 WHERE binding_id=? AND id=?").run(id, target.conversationId);
        return this.save(id, requestId, fingerprint, { success: true });
      }
      requireValue(["send", "follow_up", "edit", "prompt", "react", "send_media"].includes(String(action.op)), "unsupported_op");
      requireValue(action.op === "react" || validStockContent(action.content) || parts !== null, "invalid_content");
      const slots = parts?.length ?? 1;
      const admissionBytes = Buffer.byteLength(stableJson(action)) * 4 + 8192 * slots;
      this.store.admission(id, admissionBytes, false, slots);
      const editing = action.op === "edit" || action.op === "react";
      const messageId = typeof action.message_id === "string" ? action.message_id : requestId;
      requireValue(messageId.length > 0 && [...messageId].length <= 200, "invalid_message_id");
      // A split answer cannot be edited as a whole: no event deletes its tail,
      // and editing the head alone would mix old and new text. Stock edits
      // only streamed messages, which are never split.
      requireValue(action.op !== "edit" || !this.store.db.query("SELECT 1 FROM receipts WHERE binding_id=? AND scope='hermes_split' AND id=?").get(id, messageId),
        "split_message_edit_unsupported", 409);
      const streamRow = this.store.db.query<{ json: string }, [string, string]>("SELECT json FROM receipts WHERE binding_id=? AND scope='hermes_stream' AND id=?").get(id, messageId);
      const stream = streamRow ? this.store.receiptValue<StreamReply>(id, "hermes_stream", messageId, streamRow.json) : null;
      if (editing && action.op !== "react" && stream) {
        requireValue(stream.state !== "interrupted", "reply_interrupted", 409);
        requireValue(stream.state !== "open" || stream.owner === socketId, "connection_changed", 409);
      }
      let content = typeof action.content === "string" ? action.content : "";
      let reactionMember: MultipartMember | null = null;
      let promptVersion: string | undefined;
      let direction: DurableEvent["direction"] = "hermes_to_app";
      let eventMetadata: DurableEvent["metadata"] = { version: 2, contentKind: "text", textFormat: "markdown" };
      if (!editing) {
        // IDs are binding-wide, because stock fallback dedupe omits thread_id.
        const identity = this.store.receipt<Record<string, unknown>>(id, "stock_message", messageId, fingerprint);
        if (identity) {
          this.store.saveReceipt(id, "stock", requestId, fingerprint, identity.value, 200);
          return { result: identity.value, deliveries: [] };
        }
        for (const part of [messageId, ...(parts ?? []).slice(1).map((_, k) => partId(messageId, k + 2))])
          requireValue(!this.store.db.query("SELECT 1 FROM messages WHERE binding_id=? AND id=?").get(id, part), "idempotency_conflict", 409);
      }
      if (editing) {
        // Reactions edit the target snapshot, including an app-authored message.
        // The actor applying a reaction is not the author of its target.
        const target = this.store.message(id, messageId, conversation.conversationId);
        direction = target.direction;
        eventMetadata = target.metadata.version === 1 ? { ...target.metadata, version: 2 } : target.metadata;
        if (action.op === "react") {
          requireValue(eventMetadata.contentKind !== "prompt" && typeof action.emoji === "string" && [...action.emoji].length > 0 && [...action.emoji].length <= 32, "invalid_reaction");
          const reactions = new Set(("reactions" in eventMetadata ? eventMetadata.reactions : [])?.map(r => r.emoji));
          if (action.remove === true)
            reactions.delete(action.emoji);
          else
            reactions.add(action.emoji);
          requireValue(reactions.size <= 32, "reaction_overflow", 429);
          content = target.content;
          if (this.transport.supportsMultipartPreview) reactionMember = this.store.multipartMember(id, target.sequence);
          eventMetadata = { ...eventMetadata, reactions: [...reactions].sort().map(emoji => ({ actor: "hermes" as const, emoji })) };
        }
        else
          requireValue(eventMetadata.contentKind !== "prompt", "prompt_edit_unsupported");
      }
      if (action.reply_to !== undefined && action.reply_to !== null) {
        requireValue(typeof action.reply_to === "string", "invalid_reply");
        this.store.message(id, action.reply_to, conversation.conversationId);
        eventMetadata = { ...eventMetadata, version: eventMetadata.contentKind === "media" ? 3 : 2, replyToMessageId: action.reply_to } as DurableEvent["metadata"];
      }
      if (action.op === "prompt" && action.prompt_kind === "approval") {
        // The stock relay ID resolves FIFO. Only the native bridge may review
        // an executable approval; this surface is always plain text.
        content = stockApprovalText(content, action.options);
        eventMetadata = { version: 2, contentKind: "text", textFormat: "plain" };
      }
      if (action.op === "prompt" && action.prompt_kind !== "approval") {
        const prompt: PromptMetadata["prompt"] = {
          version: 1, body: content, promptId: action.prompt_id as string, kind: action.prompt_kind as "approval" | "clarify", options: stockPromptOptions(action.prompt_kind, action.options) as PromptMetadata["prompt"]["options"], state: "open", ownerEvidence: "matching", selectedOptionId: null
        };
        requireValue(isV3Contract("PromptSnapshot", prompt), "invalid_prompt");
        eventMetadata = {
          version: 2, contentKind: "prompt", textFormat: "plain", prompt
        };
        // Stock clarify resolves a choice, with no hidden executable arguments.
        // Executable approvals are reviewed separately by the native bridge.
        if (action.prompt_kind === "clarify") promptVersion = this.transport.reviewPrompt?.({
          binding: id, channelId: conversation.channelId, conversationId: conversation.conversationId,
          promptMessageId: messageId, promptId: prompt.promptId, action: structuredClone(action),
          owner: binding.owner_id, body: content, options: [...prompt.options],
        });
      }
      if (action.op === "send_media") {
        requireValue(typeof action.source_url === "string", "unsupported_media_source");
        let url: URL;
        try {
          url = new URL(action.source_url);
        }
        catch (error) {
          throw new CoreError("unsupported_media_source");
        }
        const mediaId = preparedMediaId ?? /^\/relay\/media\/([a-f0-9-]{36})$/.exec(url.pathname)?.[1];
        requireValue(mediaId && (preparedMediaId !== undefined || this.media.stockUrl(mediaId) === url.href), "unsupported_media_source");
        const media = this.transport.outboundMedia?.(id, mediaId) ?? this.media.descriptor(this.media.get(mediaId, id));
        requireValue(["image", "video", "document", "voice", "audio"].includes(String(action.media_kind)), "invalid_media_kind");
        mediaKind(String(action.media_kind), media.mime);
        const device = this.store.db.query<{
          id: string;
          generation: string;
          revision: number;
        }, [
            string
          ]>("SELECT id,generation,revision FROM devices WHERE binding_id=? AND capabilities LIKE '%private_media%' ORDER BY created_at LIMIT 1").get(id);
        requireValue(device, "media_recipient_unavailable", 503);
        eventMetadata = {
          version: 3, contentKind: "media", textFormat: "plain", media: { ...media, kind: action.media_kind as MediaMetadata["media"]["kind"] }, recipient: {
            deviceId: device.id, deviceGeneration: device.generation, capabilityRevisionAtEvent: device.revision, responsibility: "media_required"
          }
        };
      }
      const createdAt = Date.now(), events: DurableEvent[] = [];
      for (const [k, text] of (parts ?? [content]).entries()) {
        // Parts share one createdAt and take consecutive sequences: the app
        // orders by createdAt, then sequence. Only the head quotes the reply.
        const event: DurableEvent = {
          eventId: crypto.randomUUID(), sequence: this.store.next(id, "feed"), createdAt, type: editing ? "message_edited" : "message_created", gatewayId: id, channelId: conversation.channelId, conversationId: conversation.conversationId,
          messageId: k === 0 ? messageId : partId(messageId, k + 1), direction, content: text,
          metadata: k === 0 ? eventMetadata : { version: 2, contentKind: "text", textFormat: "markdown" }, conversation
        };
        const validationEvent = event.metadata.contentKind === "media" && this.transport.outboundMedia ? {
          ...event, metadata: { ...event.metadata, media: { ...event.metadata.media, mediaId: "00000000-0000-4000-8000-000000000001", size: Math.max(1, Math.min(event.metadata.media.size, 25 * 1024 * 1024)) } },
        } : event;
        // The connector's final-state marker is not part of the frozen rich-text
        // shape. Keep it on reactions, while validating the base content contract.
        const { interrupted, ...baseMetadata } = validationEvent.metadata as ReplyMetadata;
        requireValue((interrupted === undefined || interrupted === true) && isV3Contract("DurableEvent", { ...validationEvent, metadata: baseMetadata }), "invalid_event");
        events.push(event);
      }
      const [event] = events as [DurableEvent, ...DurableEvent[]];
      if (promptVersion && event.metadata.contentKind === "prompt") Object.assign(event.metadata.prompt, { promptVersion });
      // The whole answer decides the notification and its preview (the start).
      // Parts 2..n are silent: one wake per answer, its cursor on the head.
      const whole = processContent(action, event);
      const deliveries = events.map((part, k): OutboundDelivery => k === 0 && !parts ? whole : {
        ...processContent({ ...action, content: part.content }, part),
        notify_class: k === 0 ? whole.notify_class : "silent", preview: k === 0 ? whole.preview : null, cron: whole.cron,
      });
      if (this.transport.supportsMultipartPreview && split && split.parts.length >= 2) {
        const started = performance.now();
        const members = describeMultipart(messageId, content, split);
        if (!members) this.store.log("hermes_multipart_fallback_boundary", slots);
        else if (!this.store.hasMultipartSlot(id)) this.store.log("hermes_multipart_fallback_series_limit", slots);
        else {
          // Each property adds one comma in place of the opening brace.
          const extraBytes = members.reduce((sum, multipart) => sum + Buffer.byteLength(JSON.stringify({ multipart })) - 1, 0);
          if (this.store.hasAdmissionBytes(id, admissionBytes + extraBytes)) {
            for (const [k, delivery] of deliveries.entries()) deliveries[k] = { ...delivery, multipart: members[k]! };
            this.store.log("hermes_multipart_marked", slots);
          } else this.store.log("hermes_multipart_fallback_space", slots);
        }
        this.store.log("hermes_multipart_elapsed_ms", Math.round(performance.now() - started));
      } else if (reactionMember) {
        deliveries[0] = { ...deliveries[0]!, multipart: reactionMember };
      }
      for (const [k, part] of events.entries()) this.store.addEvent(part, deliveries[k]);
      if (["send", "follow_up", "edit"].includes(String(action.op))) {
        const state: StreamReply = { owner: socketId, conversationId: conversation.conversationId, state: metadata.streaming === true ? "open" : "complete" };
        if (stream) this.store.writeReceiptValue(id, "hermes_stream", messageId, state);
        else if (metadata.streaming === true) this.store.saveReceipt(id, "hermes_stream", messageId, "stream", state, 200);
      }
      const result = { success: true, message_id: messageId };
      this.store.saveReceipt(id, "stock", requestId, fingerprint, result, 200);
      if (!editing)
        this.store.saveReceipt(id, "stock_message", messageId, fingerprint, result, 200);
      if (parts) {
        this.store.saveReceipt(id, "hermes_split", messageId, fingerprint, { parts: events.map(e => e.messageId), conversationId: conversation.conversationId }, 200);
        this.store.log("hermes_long_text_split", parts.length);
      }
      this.store.log("hermes_action_committed");
      return { result, delivery: deliveries[0]!, deliveries };
    }); } catch (error) {
      // The refused transaction rolled back; record the refusal after it.
      if (error instanceof CoreError && error.code === "split_message_edit_unsupported") this.logRefusal("hermes_split_edit_rejected");
      throw error;
    }
  }
  /** Finalization and its tombstone share one commit. Replay uses the saved event ID. */
  interrupt(id: string, owner?: string): OutboundDelivery[] {
    return this.store.transaction(() => {
      const deliveries: OutboundDelivery[] = [];
      for (const row of this.store.db.query<{ id: string; json: string }, [string]>("SELECT id,json FROM receipts WHERE binding_id=? AND scope='hermes_stream'").all(id)) {
        const stream = this.store.receiptValue<StreamReply>(id, "hermes_stream", row.id, row.json);
        if (stream.state !== "open" || owner !== undefined && stream.owner !== owner) continue;
        // Recover databases written before deletion retired stream ownership.
        if (this.store.conversation(id, stream.conversationId, false).lifecycle === "deleted") {
          this.store.writeReceiptValue(id, "hermes_stream", row.id, { ...stream, state: "deleted" });
          this.store.log("hermes_streams_retired");
          continue;
        }
        const partial = this.store.message(id, row.id, stream.conversationId);
        const metadata: ReplyMetadata = { ...partial.metadata, interrupted: true };
        const event: DurableEvent = {
          ...partial, eventId: crypto.randomUUID(), sequence: this.store.next(id, "feed"), createdAt: Date.now(), type: "message_edited",
          metadata,
        };
        const delivery = processContent({ op: "edit", content: event.content }, event);
        this.store.addEvent(event, delivery);
        this.store.writeReceiptValue(id, "hermes_stream", row.id, { ...stream, state: "interrupted" });
        deliveries.push(delivery);
      }
      return deliveries;
    });
  }
  private save(id: string, key: string, fingerprint: string, result: Record<string, unknown>): HandledAction {
    this.store.saveReceipt(id, "stock", key, fingerprint, result, 200);
    return { result, deliveries: [] };
  }
}
function stockPromptOptions(kind: unknown, input: unknown): unknown {
  if (kind !== "clarify") return input;
  // Stock now translates its built-in Other label (even the English copy
  // changed). Route by its stable option ID and project the app's frozen label;
  // user choices remain verbatim. Keep all shape/size/style checks at the edge.
  requireValue(Array.isArray(input) && input.length >= 2 && input.length <= 5 && input.every((option, index) =>
    isV3Contract("PromptOption", option) && !Object.hasOwn(option, "style") &&
    option.id === (index === input.length - 1 ? "other" : `c${index}`)), "invalid_prompt");
  return input.map((option, index) => index === input.length - 1
    ? { ...option, label: "✏️ Other (type your answer)" } : option);
}

export type ApprovalChoice = 'once' | 'session' | 'always' | 'deny';
export const stockApprovalDefaults = [
  { id: 'once', label: 'Allow Once', style: 'primary' },
  { id: 'session', label: 'Allow Session' },
  { id: 'always', label: 'Always Allow' },
  { id: 'deny', label: 'Deny', style: 'danger' },
] as const;

/** Labels belong to stock; stable IDs and styles define the command surface. */
export function stockApprovalOptions(input: unknown): PromptMetadata['prompt']['options'] {
  requireValue(Array.isArray(input) && input.length >= 2 && input.length <= 4 &&
    new Set(input.map(o => record(o) ? o.id : undefined)).size === input.length &&
    input.every(o => isV3Contract('PromptOption', o) && stockApprovalDefaults.some(d => d.id === o.id &&
      ('style' in d ? d.style : undefined) === o.style)) &&
    ['once', 'deny'].every(id => input.some(o => o.id === id)), 'native_approval_options_invalid');
  return input.map(o => ({ ...o }));
}
