// SPDX-License-Identifier: MIT
import { isV3Contract, type ConversationDescriptor, type DurableEvent } from "../../../relay/src/conversation-protocol";
import type { OutboundDelivery } from "../core/app-transport";
import { processContent } from "../core/content";
import type { DeliveryStore } from "../core/store";
import { CoreError } from "../shared/errors";
import { hash } from "../shared/security";
import { check } from "./protocol";
import type { Route, Session } from "./state";
import { interruptedFinalText, projectFinalText } from "./terminal-text";

const scope = "openclaw_final";
const routeScope = "openclaw_final_route";

export interface FinalSeal {
  headId: string;
  contentHash: string;
  partCount: number;
  remoteId?: string;
}

export const finalTextHash = (content: string) => hash(JSON.stringify(content));

interface ConfirmedFinal {
  route: Route;
  headId: string;
  messageId: string;
  content: string;
  remoteId?: string;
  journalEventId?: string;
  unmatchedRun?: true;
}
interface Capacity { events: number; messages: number; receipts: number; bytes: number }
interface RouteReceipt { session: Session; awaitingRemote: number; capacity?: Capacity }

/** The feed and its receipts are the authority even after a journal restore. */
export class FinalDelivery {
  constructor(private readonly store: DeliveryStore, private readonly binding: string) {}

  routes(): Route[] {
    // A brand new session's final may commit before its first journal save.
    // Reuse the feed's conversation address if that save was lost.
    return this.store.db.query<{ id: string; json: string }, [string, string]>(`
      SELECT c.id,c.json FROM conversations c JOIN receipts r
        ON r.binding_id=c.binding_id AND r.id=c.id
      WHERE c.binding_id=? AND r.scope=? ORDER BY c.id`).all(this.binding, routeScope).map(row => ({
      conversation: JSON.parse(row.json) as ConversationDescriptor,
      session: this.savedRoute(row.id)!.session,
    }));
  }

  private savedRoute(conversation: string) {
    return this.store.receipt<RouteReceipt>(this.binding, routeScope, conversation, conversation)?.value;
  }

  private usedBytes(): number {
    return this.store.db.query<{ used_bytes: number }, [string]>(
      "SELECT used_bytes FROM counters WHERE binding_id=?",
    ).get(this.binding)!.used_bytes;
  }

  shortFinalDisplaced(bytes: number): boolean {
    const id = this.binding, limits = this.store.limits;
    if (!this.store.db.query("SELECT 1 FROM receipts WHERE binding_id=? AND scope=? LIMIT 1").get(id, routeScope)) return false;
    const usage = { bytes: this.usedBytes(), events: this.store.count("events", id),
      messages: this.store.count("messages", id), receipts: this.store.count("receipts", id) };
    const fits = (credit: Capacity) => usage.bytes - credit.bytes + bytes < limits.maxBytes &&
      usage.events - credit.events < limits.maxEvents && usage.messages - credit.messages < limits.maxEvents &&
      usage.receipts - credit.receipts < limits.maxReceipts;
    const credit: Capacity = { bytes: 0, events: 0, messages: 0, receipts: 0 };
    if (fits(credit)) return false;
    // Credit only recorded group charges from retained conversations. A
    // physical write failure or pre-existing quota refusal proves nothing.
    for (const route of this.routes()) {
      if (route.conversation.lifecycle !== "active") continue;
      const charge = this.savedRoute(route.conversation.conversationId)?.capacity;
      if (!charge) continue;
      credit.bytes += charge.bytes;
      credit.events += charge.events;
      credit.messages += charge.messages;
      credit.receipts += charge.receipts;
    }
    return fits(credit);
  }

  private key(conversation: string, kind: "head" | "message" | "remote", id: string) {
    return hash(JSON.stringify([conversation, kind, id]));
  }

  private read<T>(key: string) {
    return this.store.receipt<T>(this.binding, scope, key, key)?.value;
  }

  private save(key: string, value: unknown) {
    this.store.saveReceipt(this.binding, scope, key, key, value, 200);
  }

  private head(conversation: string, id: string) {
    return this.read<FinalSeal>(this.key(conversation, "head", id));
  }

  byMessage(conversation: string, id: string): FinalSeal | undefined {
    const direct = this.head(conversation, id);
    if (direct) return direct;
    // The existing stock ordinal convention fits every OpenClaw head ID.
    const part = /^(oc-[a-f0-9]{64}):([2-9]|[1-9][0-9])$/.exec(id);
    if (part) {
      const seal = this.head(conversation, part[1]!);
      return seal && Number(part[2]) <= seal.partCount ? seal : undefined;
    }
    const alias = this.read<string>(this.key(conversation, "message", id));
    return alias === undefined ? undefined : this.head(conversation, alias);
  }

  byRemote(conversation: string, remoteId: string): FinalSeal | undefined {
    const headId = this.read<string>(this.key(conversation, "remote", remoteId));
    return headId === undefined ? undefined : this.head(conversation, headId);
  }

  /** Fill only missing identities. Replays never write feed rows or offer them. */
  remember(conversation: string, headId: string, messageId: string, remoteId?: string) {
    this.store.transaction(() => {
      const seal = this.head(conversation, headId)!;
      const local = this.byMessage(conversation, messageId);
      const remote = remoteId === undefined ? undefined : this.byRemote(conversation, remoteId);
      check((!local || local.headId === headId) && (!remote || remote.headId === headId) &&
        (remoteId === undefined || seal.remoteId === undefined || seal.remoteId === remoteId), "openclaw_app_event_unrepresentable");
      if (!local) {
        // An existing row may already have a different Reply target.
        check(!this.store.db.query("SELECT 1 FROM messages WHERE binding_id=? AND conversation_id=? AND id=?")
          .get(this.binding, conversation, messageId), "openclaw_app_event_unrepresentable");
        this.save(this.key(conversation, "message", messageId), headId);
      }
      if (remoteId !== undefined && seal.remoteId === undefined) {
        this.save(this.key(conversation, "remote", remoteId), headId);
        const key = this.key(conversation, "head", headId);
        this.store.writeReceiptValue(this.binding, scope, key, { ...seal, remoteId });
        const route = this.savedRoute(conversation)!;
        this.store.writeReceiptValue(this.binding, routeScope, conversation, { ...route, awaitingRemote: route.awaitingRemote - 1 });
        if (!this.store.hasAdmissionBytes(this.binding, 0)) throw new CoreError("storage_overflow", 507);
      }
    });
  }

  commit({ route: { conversation, session }, headId, messageId, content, remoteId, journalEventId, unmatchedRun }: ConfirmedFinal): OutboundDelivery[] {
    const id = this.binding, conversationId = conversation.conversationId;
    return this.store.transaction(() => {
      if (this.store.conversation(id, conversationId, false).lifecycle === "deleted") return [];
      check(isV3Contract("ConversationDescriptor", conversation), "openclaw_conversation_unrepresentable");
      // Check inside the feed transaction as well as at the adapter boundary.
      check(!this.byMessage(conversationId, messageId) && !this.byMessage(conversationId, headId) &&
        (remoteId === undefined || !this.byRemote(conversationId, remoteId)), "openclaw_app_event_unrepresentable");
      const current = this.store.db.query<{ json: string; notify: string | null }, [string, string]>(`
        SELECT m.json, json_extract(e.delivery,'$.notify_class') AS notify
        FROM messages m LEFT JOIN events e ON e.binding_id=m.binding_id
          AND e.sequence=json_extract(m.json,'$.sequence')
        WHERE m.binding_id=? AND m.id=?`).get(id, headId);
      const previous = current && JSON.parse(current.json) as DurableEvent;
      check(!previous || previous.conversationId === conversationId &&
        previous.direction === "hermes_to_app" && previous.metadata.contentKind === "text", "openclaw_app_event_unrepresentable");
      // Only the journal can distinguish a provisional interruption from
      // Stop. A newer durable interruption alone cannot authorize an edit.
      check(current?.notify !== "final" && (!previous || !("interrupted" in previous.metadata) ||
        previous.eventId === journalEventId), "openclaw_app_event_unrepresentable");
      const savedRoute = this.savedRoute(conversationId);
      check(remoteId !== undefined || !savedRoute, "openclaw_app_event_unrepresentable");
      // An unfamiliar run may be replaying a seal that had no Gateway ID.
      check(!unmatchedRun || previous || !savedRoute?.awaitingRemote, "openclaw_app_event_unrepresentable");
      const parts = projectFinalText(content);
      const prefix = parts === undefined && !previous ? interruptedFinalText(content) : undefined;
      check(parts || prefix, "openclaw_app_event_unrepresentable");
      const created = previous && this.store.db.query<{ created: number }, [string, string, string]>(`
        SELECT json_extract(json,'$.createdAt') AS created FROM events
        WHERE binding_id=? AND conversation_id=? AND json_extract(json,'$.messageId')=?
          AND json_extract(json,'$.type')='message_created' ORDER BY sequence LIMIT 1`).get(id, conversationId, headId);
      const now = Math.max(Date.now(), created?.created ?? previous?.createdAt ?? 0);
      const metadata = { version: 2, contentKind: "text", textFormat: "markdown" } as const;
      const deliveries = (parts ?? [prefix!, prefix!]).map((part, ordinal): OutboundDelivery => {
        const partId = ordinal === 0 || !parts ? headId : `${headId}:${ordinal + 1}`;
        if (partId !== headId) {
          check(!this.store.db.query("SELECT 1 FROM messages WHERE binding_id=? AND id=?").get(id, partId), "openclaw_app_event_unrepresentable");
        }
        const event: DurableEvent = {
          eventId: crypto.randomUUID(), sequence: ordinal + 1, createdAt: now,
          type: (ordinal === 0 && previous) || (!parts && ordinal === 1) ? "message_edited" : "message_created",
          gatewayId: id, channelId: conversation.channelId, conversationId, messageId: partId,
          direction: "hermes_to_app", content: part, metadata, conversation,
        };
        check(isV3Contract("DurableEvent", event), "openclaw_app_event_unrepresentable");
        if (!parts && ordinal === 1) {
          const interrupted = { ...metadata, interrupted: true };
          event.metadata = interrupted;
        }
        const final = ordinal === (parts ? 0 : 1);
        const processed = processContent({ op: "send", content: part }, event);
        const preview = final ? processContent({ op: "send", content: parts ? content : part }, event).preview : null;
        return { ...processed, notify_class: final ? "final" : "silent", preview,
          cron: conversation.origin === "cron" ? { jobId: conversation.jobId } : null };
      });
      const seal: FinalSeal = { headId, partCount: parts?.length ?? 1, contentHash: finalTextHash(content),
        ...(remoteId === undefined ? {} : { remoteId }) };
      const routeReceipt: RouteReceipt = { session, awaitingRemote: (savedRoute?.awaitingRemote ?? 0) + (remoteId === undefined ? 1 : 0) };
      const bytes = deliveries.reduce((sum, delivery) => sum + Buffer.byteLength(JSON.stringify(delivery)) * 3 + 1024, 0)
        + Buffer.byteLength(JSON.stringify(seal)) + Buffer.byteLength(JSON.stringify(routeReceipt));
      this.store.admission(id, bytes, false, deliveries.length);
      const before = this.usedBytes();
      const committed = deliveries.map(delivery => {
        const event = { ...delivery.event, sequence: this.store.next(id, "feed") };
        const value = { ...delivery, event };
        this.store.addEvent(event, value);
        this.store.saveReceipt(id, "openclaw_event", event.eventId, event.eventId, { sequence: event.sequence }, 200);
        return value;
      });
      this.save(this.key(conversationId, "head", headId), seal);
      if (messageId !== headId) this.save(this.key(conversationId, "message", messageId), headId);
      if (remoteId !== undefined) this.save(this.key(conversationId, "remote", remoteId), headId);
      const prior = savedRoute?.capacity;
      routeReceipt.capacity = {
        bytes: (prior?.bytes ?? 0) + Math.max(0, this.usedBytes() - before),
        events: (prior?.events ?? 0) + deliveries.length,
        messages: (prior?.messages ?? 0) + (parts?.length ?? 1) - Number(!!previous),
        receipts: (prior?.receipts ?? 0) + deliveries.length + 1 + Number(messageId !== headId) + Number(remoteId !== undefined),
      };
      if (!savedRoute) this.store.saveReceipt(id, routeScope, conversationId, conversationId, routeReceipt, 200);
      else this.store.writeReceiptValue(id, routeScope, conversationId, routeReceipt);
      return committed;
    });
  }
}
