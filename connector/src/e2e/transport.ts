// SPDX-License-Identifier: MIT
import type { TrustedAddCodeChannel } from "./trusted-add-code";
import type { MailboxTrustedAddAutoChannel } from './trusted-add-auto-channel';
import * as autoWire from './trusted-add-auto-wire';
import { checkAppBody as checkAutoAppBody, checkPlanStartMember } from './trusted-add-auto-adapter-wire';
import { DEVICE_PROFILES_CAPABILITY, deviceProfile, type DeviceProfile } from './device-profiles';
const MEMBERSHIP_LEAVE_CAPABILITY = "membership_leave_v1";
export const TRUSTED_ADD_CODE_CAPABILITY = "trusted_add_code_v1_r6";
export const TRUSTED_ADD_CODE_PROGRESS_CAPABILITY = "trusted_add_code_progress_v1";
export const TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY = "trusted_add_code_owner_pass_v1";
import { MailboxRejection, readPublishRefusal, receiptFrameLog } from "./mailbox-receipts";
import { MailboxErasure, mailboxRetryDelay } from "./mailbox-erasure";
import { Application } from '../core/application';
import { bindingAgentProfile, validateAgentProfile, validateAgentProfileRequest, type AgentProfile } from './agent-profile';
import { validateHistoryRequest } from "../../../protocol/reference/ts/history-import";
import { monotonicClock, rebaseWait, savedWait, type MonotonicClock, type SavedWait } from "../shared/clock";
import { conversationRequiredCapabilities, isConversationAction, isV3Contract } from "../../../relay/src/conversation-protocol";
import type { ConversationAction, ScopedQuery } from "../../../relay/src/conversation-protocol";
import { eventPageMembers, type AcceptedAction, type AppPort, type AppTransport, type InternalEventPage, type OutboundDelivery, type SecureAcceptance } from "../core/app-transport";
import type { MultipartMember } from "../core/multipart";
import { sealAppPacket } from "./multipart-preview";
import { isSecureAction, isSecureAck } from "./validation";
import { ActionLedger, type ActionIdentity } from "./ledger";
import { C, canonical, hex, random } from "./crypto";
import { exact, bytes, integer, type Identity, type Envelope, type QR } from "./wire";
import { E2EStore, type DeliveryAck } from "./store";
import { PromptApprovals, scopedSender, type ReviewedPrompt } from "./contracts";
import { BlobTransportRefused, type MailboxClient } from "./mailbox";
import { MembershipManager } from "./membership";
import { EncryptedMedia } from "./media";
import { PairingSessions, loadIdentity } from "./pairing";
import { RecoveryManager, WorkBudget, WORK_BUDGET_LIMITS, type WorkBudgetProfile } from "./contracts";
/** A relay 429 with a valid wait on an incoming piece: the App asks again after it. */
class MediaRetryLater extends Error {
  constructor(readonly retryAfterMs: number) { super("media_incomplete"); }
}
export interface ScopedFence {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
}
export interface AppMessage {
  kind: "app_v3";
  operation: string;
  request_id: string;
  scope: ScopedFence | null;
  body: any;
  preview: string | null;
}
/** The core must invoke beforeAccept inside the SAME SQLite transaction, after its saved-receipt lookup. */
export interface SecureAppPort extends AppPort {
  submitSecure(gatewayId: string, scope: ScopedQuery, action: ConversationAction, acceptance: SecureAcceptance): Promise<AcceptedAction>;
}
export interface E2EServices {
  trustedAddAutoEnabled?: boolean;
  trustedAddAuto?: MailboxTrustedAddAutoChannel;
  foregroundPending?: () => boolean;
  /** Join one queued Pair pass after negative work, before ordinary replies. */
  drainBootstrap?: () => Promise<void>;
  receiptTimeoutMs?: number;
  maintenanceAllowed?: () => boolean;
  trustedAddCode?: TrustedAddCodeChannel;
  agentProfile?: () => AgentProfile;
  credentials?: { handle(owner: string, id: string, request: unknown): Promise<unknown> };
  history?: { handle(owner: string, request: unknown): unknown };
  clock?: MonotonicClock;
  ledger?: ActionLedger;
  requireWitness?: boolean;
  imports?: { list(request: any): Promise<unknown>; continue(sender: string, scope: ScopedQuery, request: any): Promise<unknown> };
  membership?: MembershipManager;
  media?: EncryptedMedia;
  pairing?: PairingSessions;
  pairOffers?: { url: string; deliver(qr: QR, envelope: Envelope): void | Promise<void> };
  recovery?: RecoveryManager;
  ownerId?: string;
}
function completeCodeFlow(pairing: PairingSessions | undefined, membership: MembershipManager | undefined): boolean {
  return pairing?.code?.deadlineSupported === true && typeof pairing.receive === "function" && !!membership
    && ["prepare", "stageConnector", "propose", "commit", "cancel", "plan"].every(method => typeof (membership as any)[method] === "function")
    && ["offer", "redeem", "receive", "approve", "authorized", "link", "committed", "sweep", "cancel", "status", "joinStatus", "evidence", "routes", "relaySnapshot", "readResult"].every(method => typeof (pairing.code as any)[method] === "function");
}
interface PublishRetry { failures: number; wait: SavedWait; }
export class E2EAppTransport implements AppTransport {
  readonly supportsMultipartPreview = true;
  #codeReady = false;
  #codeUnsubscribe: (() => void) | undefined;
  #emptyCodeSnapshotObserved = false;
  #hermesConnected = false;
  #retrySummaryLogged = false;
  #profileLog?: (code: string) => void;
  #deviceProfileGate = "";
  #sentEpoch = 0;
  #sentThrough = 0;
  readonly #localAckEnvelopes = new Set<string>();
  #port: AppPort | undefined;
  #closed = false;
  #serial: Promise<void> = Promise.resolve();
  #mailboxSerial: Promise<void> = Promise.resolve();
  #fetchPending = false;
  #receiptPending = false;
  /** Pair verification may share a pure network wait, never App dispatch. */
  get waitingForFetch(): boolean { return this.#fetchPending; }
  get waitingForReceipt(): boolean { return this.#receiptPending; }
  get foregroundRepliesPending(): boolean {
    const epoch = this.store.list(this.binding).body.epoch;
    const after = this.#sentEpoch === epoch ? this.#sentThrough : 0;
    return this.store.pendingOutgoing(this.binding, this.self.device.id, after).length > 0;
  }
  #erasure?: MailboxErasure;
  #eraseStopped = false;
  #eraseLifetime: AbortController | undefined;
  #eraseTask: Promise<void> | undefined;
  #eraseReply: { resolve: (frame: any) => void; reject: (error: unknown) => void } | undefined;
  #reading = false;
  #readError: unknown;
  #frames: any[] = [];
  #readers: { resolve: (frame: any) => void; reject: (error: unknown) => void }[] = [];
  #mailboxPending = 0;
  /** First unconfirmed chunk per file, kept only for this connection. */
  readonly #mediaUploads = new Map<string, { reservation: string; next: number }>();
  #foregroundAt: number;
  readonly approvals: PromptApprovals;
  constructor(readonly store: E2EStore, readonly binding: string, readonly self: Identity, readonly mailbox: MailboxClient, readonly onError: (code: string, count?: number) => void, readonly services: E2EServices = {}) { this.approvals = new PromptApprovals(store, binding); this.#foregroundAt = this.clock.now(); }
  get trustedAddCodeEnabled(): boolean {
    const channel = this.services.trustedAddCode, pairing = this.services.pairing, membership = this.services.membership;
    return this.#codeReady && !!channel && channel.revision === 6 && !!this.services.pairOffers && [channel.register, channel.retire, channel.offer, channel.pair, channel.listen, channel.synchronize].every(f => typeof f === "function") && completeCodeFlow(pairing, membership) && !!pairing && !!membership && membership.pairing === pairing && membership.store === this.store && pairing.store === this.store && membership.binding === this.binding && pairing.binding === this.binding && pairing.identity === this.self && membership.self === this.self && URL.canParse(this.services.pairOffers.url);
  }
  get trustedAddAutoEnabled(): boolean {
    return this.trustedAddCodeEnabled && this.services.trustedAddAutoEnabled === true &&
      this.services.trustedAddAuto?.creationReady === true && this.services.pairing?.auto.eligible() === true;
  }
  initializeTrustedAddAuto(): void {
    this.services.pairing?.auto.configure(this.services.trustedAddAutoEnabled === true,
      this.services.trustedAddAuto?.creationReady === true, this.services.trustedAddAuto?.ready === true);
    if (this.services.pairing) this.services.trustedAddAuto?.bind(this.services.pairing.auto);
    this.services.trustedAddCode?.excludeGrouped?.(pair => this.services.pairing?.auto.has(pair) === true);
  }
  /** A runtime must attach all independent channels before advertising support. */
  async initializeTrustedAddCode(): Promise<void> {
    this.#codeReady = false; this.#codeUnsubscribe?.(); this.#codeUnsubscribe = undefined;
    const channel = this.services.trustedAddCode, code = this.services.pairing?.code;
    if (!channel || channel.revision !== 6 || !code || !completeCodeFlow(this.services.pairing, this.services.membership) || !this.services.pairOffers || !this.services.membership || this.services.membership.pairing !== this.services.pairing || ![channel.register, channel.retire, channel.offer, channel.pair, channel.listen, channel.synchronize].every(f => typeof f === "function")) {
      this.onError("trusted_add_code_mode_disabled"); return;
    }
    try {
      this.#codeUnsubscribe = channel.listen({ ticket: p => code.redeem(p), status: r => code.joinStatus(r), evidence: r => code.evidence(r), snapshot: () => this.codeRelaySnapshot(code), read: (kind, endpoint, request) => code.readResult(kind, endpoint, request) });
      channel.excludeGrouped?.(pair => this.services.pairing?.auto.has(pair) === true);
      for (const route of code.routes()) if (!this.services.pairing?.auto.has(route.pair_id)) await channel.register(route);
      this.#codeReady = true;
      this.onError("trusted_add_code_mode_enabled");
      await this.flushCodeNotifications();
    } catch (error) {
      this.#codeReady = false; this.#codeUnsubscribe?.(); this.#codeUnsubscribe = undefined;
      this.onError("trusted_add_code_channel_failed"); throw error;
    }
  }
  private codeRelaySnapshot(code: PairingSessions['code']): { statuses: any[]; plans: any[] } {
    try {
      code.sweep();
      // The r7 adapter owns grouped metadata. The legacy channel discards it;
      // avoid constructing and synchronously journaling that empty projection
      // on every flush. Recheck sessions and expiry rather than cache authority.
      if (!this.store.entries<any>(this.binding, 'code_pair').some(row =>
        row.value.reserved && !this.services.pairing?.auto.has(row.id))) {
        if (!this.#emptyCodeSnapshotObserved) this.onError('trusted_add_code_relay_snapshot_empty');
        this.#emptyCodeSnapshotObserved = true;
        return { statuses: [], plans: [] };
      }
    } catch (error) {
      this.onError('trusted_add_code_error_type_native');
      this.onError('trusted_add_code_relay_snapshot_failed');
      this.onError('trusted_add_code_error_invalid');
      throw error;
    }
    this.#emptyCodeSnapshotObserved = false;
    return code.relaySnapshot();
  }
  private requireCode(sender: string) {
    if (!this.trustedAddCodeEnabled || this.store.get(this.binding, "trusted_add_code_capable", sender) !== true) throw Error("upgrade_required");
    return this.services.pairing!.code;
  }
  private async flushCodeNotifications(selection: "all" | "terminal" | "plans" = "all"): Promise<void> {
    if (!this.trustedAddCodeEnabled) return;
    const terminalOnly = selection === "terminal";
    const kinds = terminalOnly ? ["code_notifications"] : selection === "plans"
      ? ["code_plan_notifications"] : ["code_notifications", "code_cleanup", "code_plan_notifications", "code_progress_notifications"];
    for (const kind of kinds) {
      for (const row of this.store.entries<any>(this.binding, kind)) {
        if (this.services.pairing?.auto.has(row.value.pair_id)) continue;
        const expiry = row.value.expires + (kind === "code_cleanup" ? 600000 : 0);
        if (expiry <= Date.now()) { this.store.remove(this.binding, kind, row.id); continue; }
        if (kind === "code_progress_notifications") {
          const recipient = row.value.envelope.header.recipients[0].id;
          // Older r6 member readers reject unknown notice operations. Pair
          // joiners already treat notices as opaque hints, so only enrolled
          // recipients need this explicit additive capability gate.
          if (this.store.list(this.binding).body.devices.some(d => d.id === recipient) &&
              this.store.get(this.binding, "trusted_add_code_progress_capable", recipient) !== true) {
            this.store.remove(this.binding, kind, row.id);
            this.onError("trusted_add_code_progress_unnegotiated");
            continue;
          }
        }
        if (kind === "code_notifications") {
          const recipient = row.value.envelope.header.recipients[0];
          const member = this.store.list(this.binding).body.devices.find(d => d.id === recipient.id);
          if (row.value.predecessorReceipt === true && !terminalOnly) {
            // Ordinary startup follows signed-head registration. The retained
            // proposal-key copy owns replay once predecessor admission ends.
            this.store.remove(this.binding, kind, row.id);
            continue;
          }
          if (terminalOnly && member && row.value.predecessorReceipt !== true) {
            const pair = this.store.get<{ plan_id: string | null }>(this.binding, "code_pair", row.value.pair_id);
            const plan = pair?.plan_id ? this.store.get<{ predecessor: import('./wire').DeviceList }>(this.binding, "membership_plan", pair.plan_id) : null;
            const predecessor = plan?.predecessor.body.devices.find(d => d.id === recipient.id);
            // Proposal-key survivors become relay-routable only after signed
            // head registration. Keep their outbox row for that activation.
            if (predecessor && predecessor.key_id !== recipient.key_id) continue;
          }
          if (member && member.key_id !== recipient.key_id && row.value.predecessorReceipt !== true) {
            // A later signed rotation supersedes this member's old-key notice.
            // The committed winner and independent evidence remain available;
            // retrying an undeliverable notice must not block mailbox startup.
            this.store.remove(this.binding, kind, row.id);
            this.onError("trusted_add_code_notification_superseded");
            continue;
          }
        }
        if (row.value.wait) {
          row.value.wait = rebaseWait(row.value.wait, this.clock, 300000);
          this.store.put(this.binding, kind, row.id, row.value);
          if (row.value.wait.remaining > 0) continue;
        }
        const attempts = (row.value.attempts ?? 0) + 1;
        try {
          if (kind === "code_cleanup") {
            const { ticket_id, pair_id, expires } = row.value;
            // Old durable cleanup rows predate the completion marker. Derive
            // it from the committed receipt rather than from transport delivery.
            const completed = row.value.completed === true ||
              this.store.get<any>(this.binding, "code_pair", pair_id)?.state === "committed";
            await this.services.trustedAddCode!.retire({ ticket_id, pair_id, expires, completed });
          } else await this.services.trustedAddCode!.pair(row.value.pair_id, row.value.envelope);
          this.onError(kind === "code_cleanup" ? "trusted_add_code_cleanup_queued" : "trusted_add_code_notification_queued");
        } catch (error) {
          this.onError(kind === "code_cleanup" ? "trusted_add_code_cleanup_unknown" : "trusted_add_code_notification_unknown");
          throw error;
        } finally {
          // Socket queueing is not delivery. Preserve the exact seal and retry
          // with a durable bounded backoff until the bootstrap grace ends.
          this.store.transaction(() => {
            // A terminal transaction may delete this row, or newer cumulative
            // evidence may replace its seal while the RPC is in flight. Only
            // this exact generation inherits the attempted delivery's backoff.
            const pending = this.store.get<any>(this.binding, kind, row.id);
            const sameGeneration = kind === "code_cleanup"
              ? pending?.completed === row.value.completed
              : pending?.envelope.header.id === row.value.envelope.header.id;
            if (pending && sameGeneration) this.store.put(this.binding, kind, row.id, { ...pending, attempts, wait: savedWait(this.clock, mailboxRetryDelay(attempts)) });
          });
        }
      }
    }
  }
  private get clock(): MonotonicClock { return this.services.clock ?? monotonicClock; }
  attach(port: AppPort): void {
    this.#port = port;
    if (port instanceof Application) {
      this.#profileLog = code => port.store.log(code);
      if (!this.#retrySummaryLogged) {
        this.#retrySummaryLogged = true;
        // One bounded ops entry counts persisted media failures/backoffs and
        // the publish delay, without exposing file IDs or envelope contents.
        const count = this.store.entries<any>(this.binding, "media_publication").filter(row => row.value.failed || row.value.retryAt).length
          + (this.store.get(this.binding, "publish_retry_at") ? 1 : 0);
        if (count) port.store.log("mailbox_retry_state_restored", count);
      }
      this.services.agentProfile ??= () => bindingAgentProfile(
        port.store, this.binding, port.engines, this.#hermesConnected,
        !!this.services.credentials,
      );
    }
  }
  /** Wrapping runtimes forward the stock socket's authenticated state here. */
  hermesConnection(binding: string, connected: boolean): void {
    if (binding === this.binding) this.#hermesConnected = connected;
  }
  private port(): AppPort {
    if (!this.#port)
      throw Error("app_port_missing");
    return this.#port;
  }
  /** Called only after verified membership commits; endpoint IDs never come from request bodies. */
  enrollScope(endpoint: string): ScopedFence {
    return this.store.transaction(() => {
      const list = this.store.list(this.binding);
      if (!list.body.devices.some(d => d.id === endpoint))
        throw Error("forbidden");
      const saved = this.store.get<{
        endpoint: string;
        scope: ScopedFence;
      }>(this.binding, "scope", endpoint);
      if (saved)
        return saved.scope;
      const registration = this.port().register(this.binding, crypto.randomUUID());
      const profile = this.port().profile(this.binding, registration.deviceId, registration.deviceGeneration, { deviceGeneration: registration.deviceGeneration, expectedRevision: 0, capabilities: [...conversationRequiredCapabilities, "reply_references", "interactive_prompts", "live_stop", "private_media", "reaction_snapshots", "rich_text_events", "transient_status"] });
      const scope = { deviceId: profile.deviceId, deviceGeneration: profile.deviceGeneration, capabilityRevision: profile.capabilityRevision };
      this.store.put(this.binding, "scope", endpoint, { endpoint, scope, accept: profile.capabilities.join(",") });
      this.queue("device_scope", hex(random(16)), { endpoint, scope });
      return scope;
    });
  }
  reconcileScopes(): void {
    this.store.transaction(() => {
      const list = this.store.list(this.binding);
      for (const row of this.store.entries<any>(this.binding, "scope")) if (!list.body.devices.some(d => d.id === row.id)) {
        this.port().retireDevice?.(this.binding, row.value.scope.deviceId);
        this.store.remove(this.binding, "scope", row.id);
      }
      for (const device of list.body.devices) this.enrollScope(device.id);
    });
    this.deviceProfilePeersSupported();
  }
  private queue(operation: string, request_id: string | null, body: unknown, preview: string | null = null, notify: "silent" | "answer" | "attention" = "silent", members?: (MultipartMember | null)[]): Envelope {
    this.foregroundActivity();
    return sealAppPacket(this.store, this.binding, this.self, { operation, request_id, body, preview }, notify, members, this.onError);
  }
  projectEvent(input: unknown): any {
    const event: any = structuredClone(input);
    if (event.metadata.contentKind !== "prompt") return event;
    // The event owns the version shown at that time, even in old history pages.
    if (typeof event.metadata.prompt.promptVersion === "string") return event;
    const review = this.store.get<ReviewedPrompt>(this.binding, "reviewed_prompt", event.messageId);
    if (!review) {
      event.metadata = { version: 2, contentKind: "text", textFormat: "plain" };
      return event;
    }
    const current = this.store.get<any>(this.binding, "prompt", review.promptId);
    if (!current || canonical(current.review) !== canonical(review)) throw Error("prompt_review_required");
    event.metadata.prompt.promptVersion = current.version;
    return event;
  }
  publish(delivery: OutboundDelivery): void {
    if (delivery.event.gatewayId !== this.binding)
      return;
    this.store.transaction(() => {
      const key = delivery.event.eventId;
      if (this.store.get(this.binding, "published", key))
        return;
      const event = this.projectEvent(delivery.event);
      if (event.metadata.contentKind === "media") {
        const manifest = this.store.get<any>(this.binding, "media_manifest", event.metadata.media.mediaId);
        if (!manifest) throw Error("media_not_found");
        if (this.services.media?.isInbound(manifest)) {
          if (!this.store.get(this.binding, "media_echo", manifest.file_id)) {
            this.onError("media_echo_inbound");
            this.store.put(this.binding, "media_echo", manifest.file_id, true);
          }
        } else if (!this.store.get(this.binding, "media_publication", manifest.file_id)) {
          // Delivery-state edits must not reset uploaded files or retry waits.
          this.store.put(this.binding, "media_publication", manifest.file_id, { manifest, ready: false });
        }
        // The frozen app wire associates a manifest with each eventId, while
        // upload state and inbound diagnostics belong to the file itself.
        this.queue("media_manifest", hex(random(16)), { eventId: event.eventId, manifest });
      }
      const notify = delivery.notify_class === "final" ? "answer" : delivery.notify_class === "needs_input" ? "attention" : "silent";
      this.queue("event", hex(random(16)), event, delivery.preview, notify, delivery.multipart === undefined ? undefined : [delivery.multipart]);
      this.store.put(this.binding, "published", key, { queued: true });
    });
  }
  /** The Hermes lane calls this inside its prompt publication transaction, with a proved owner and exact action. */
  reviewPrompt(review: ReviewedPrompt): string {
    return this.store.transaction(() => {
      const previous = this.store.get<any>(this.binding, "prompt", review.promptId);
      const version = previous && canonical(previous.review) === canonical(review) ? previous.version : this.approvals.publish(review);
      this.store.put(this.binding, "reviewed_prompt", review.promptMessageId, review);
      return version;
    });
  }
  transient(gatewayId: string, event: unknown): void {
    if (gatewayId === this.binding)
      this.queue("live", hex(random(16)), { type: "live", event });
  }
  /** One owner covers the whole request/response exchange, including polls.
   * Inbox dispatch has its own lane and must never wait on this one. */
  private mailboxOperation<T>(operation: () => Promise<T>, foreground = true): Promise<T> {
    if (foreground) this.foregroundActivity();
    this.#mailboxPending++;
    const result = this.#mailboxSerial.then(() => {
      if (this.#closed) throw Error("transport_closed");
      return operation();
    }).finally(() => {
      this.#mailboxPending--;
      if (foreground) this.foregroundActivity();
    });
    // The caller owns the result/error. Keep the scheduling tail usable after
    // a failed exchange without creating a second unhandled rejection.
    this.#mailboxSerial = result.then(() => {}, () => {});
    return result;
  }
  flush(): Promise<void> {
    return this.mailboxOperation(() => this.flushMailbox(), false).then(() => {
      // The runtime's one-second idle tick retries this coalesced task. Never
      // join maintenance from the pump: a new wake must reach poll immediately.
      void this.maintainMailbox();
    });
  }
  flushForeground(): Promise<void> { return this.mailboxOperation(() => this.flushForegroundMailbox()); }
  /** Bootstrap publishes an immutable snapshot before any App request drains. */
  flushBootstrapSnapshot(): Promise<void> {
    return this.mailboxOperation(() => this.flushAppMailbox(this.mailbox.publishReceipts ? 8 : 1));
  }
  private async flushMailbox(): Promise<void> {
    await this.flushForegroundMailbox();
    const auto = this.services.pairing?.auto, autoChannel = this.services.trustedAddAuto;
    if (auto && autoChannel?.ready) await autoChannel.synchronize(auto, this.mailbox.trustedAddCode as import('./trusted-add-code-channel').MailboxTrustedAddCodeChannel | undefined, this.services.foregroundPending);
  }
  private async flushForegroundMailbox(): Promise<void> {
    const auto = this.services.pairing?.auto, autoChannel = this.services.trustedAddAuto;
    if (auto && autoChannel?.ready) {
      // Public read admission and terminal observations precede foreground App
      // work; the queue pump below yields historical jobs after two results.
      await autoChannel.metadata(auto, true); await autoChannel.terminalReads(auto);
      await autoChannel.foregroundTickets(auto);
      await this.services.drainBootstrap?.();
    }
    // Ordinary history outlives creation switches and relay extension rollout.
    if (auto && this.store.entries(this.binding, 'auto_event').length) auto.queueEvents(this.self);
    this.services.pairing?.code.sweep();
    const channel = this.services.trustedAddCode;
    const ownerPass = this.store.entries<any>(this.binding, "code_pair").some(row =>
      this.store.get(this.binding, "trusted_add_code_owner_pass_capable", row.value.request.requester) === true);
    // Reuse bootstrap's bounded exact-receipt window after public admission.
    // Immutable App envelopes keep sender order; Stored never settles delivery.
    const width = this.services.trustedAddAutoEnabled === true && autoChannel?.ready && this.mailbox.publishReceipts ? 8 : 1;
    const foreground = async () => {
      if (ownerPass && channel?.synchronizeMetadata) {
        // Register admission before sending sealed plans. Catch-up replies and
        // ordinary App publication must not delay independent survivor staging.
        // Keep this order through terminal recovery: queued old status reads
        // otherwise block the new epoch's protocol and chat replies.
        await channel.synchronizeMetadata();
        await this.flushCodeNotifications("terminal");
        await this.flushCodeNotifications("plans");
        await this.flushAppMailbox(width);
        await this.flushCodeNotifications();
        await channel.synchronize();
      } else {
        await channel?.synchronize();
        await this.flushCodeNotifications();
        await this.flushAppMailbox(width);
      }
    };
    // The signed start and its ordinary plan have independent delivery ACKs.
    // Start notice delivery alongside App publication after public admission;
    // neither ACK should hold the other's bytes on a slow relay. The mailbox
    // still owns one App reader, while the extension demultiplexer owns RPCs.
    const delivered = await Promise.allSettled([
      foreground(),
      auto && autoChannel?.ready ? (async () => {
        // Only updates to an already admitted proposal-slot snapshot remain.
        // Keep notices behind their public ACK while the immutable ordinary
        // reply proceeds independently. Join both lanes on failure as before.
        await autoChannel.metadata(auto); await autoChannel.notices(auto);
      })() : Promise.resolve(),
    ]);
    // Retain reader ownership until both lanes join, including a failed ACK.
    for (const result of delivered) if (result.status === 'rejected') throw result.reason;
  }
  /** Cancel the cycle even while its pump is queued or budget-deferred. Its
   * shared reader consumes a late receipt without blocking foreground work
   * or reopening a healthy socket. Shutdown also cancels that reader's I/O. */
  foregroundActivity(): void {
    this.#foregroundAt = this.clock.now();
    this.#eraseLifetime?.abort();
  }
  /** Two seconds spans two idle ticks and coalesces ordinary burst gaps. With
   * one-second runtime ticks, cleanup starts 2–3 seconds after the last foreground publication/poll.
   * Receipt routing keeps even a late wake off the maintenance queue. */
  maintainMailbox(): Promise<void> {
    if (this.#eraseTask) return this.#eraseTask;
    if (this.#eraseReply) return Promise.resolve();
    try {
      if (this.#closed || this.#eraseStopped || this.#mailboxPending ||
          this.clock.now() - this.#foregroundAt < 2000 ||
          this.services.maintenanceAllowed?.() === false) return Promise.resolve();
      if (this.pendingPublications().length ||
          this.store.entries<any>(this.binding, "inbox").some(row => row.value.state === "accepted")) return Promise.resolve();
    } catch (error) {
      this.onError("mailbox_erase_store_failed"); this.onError("mailbox_erase_error_type_native");
      return Promise.resolve();
    }
    const lifetime = this.#eraseLifetime = new AbortController();
    const task = this.eraseMailbox(lifetime.signal).finally(() => {
      if (this.#eraseLifetime === lifetime) this.#eraseLifetime = undefined;
      this.#eraseTask = undefined;
    });
    return this.#eraseTask = task;
  }
  private async eraseMailbox(signal: AbortSignal): Promise<void> {
    this.#erasure ??= new MailboxErasure(this.store, this.binding, this.self.device.id, this.clock, this.onError);
    await this.#erasure.run(async row => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      // There is no erase request id. Keep exactly one response slot until its
      // terminal frame arrives, even when foreground activity abandons the
      // logical cycle. A late receipt cannot advance the abandoned cursor.
      const receipt = new Promise<any>((resolve, reject) => { this.#eraseReply = { resolve, reject }; });
      try {
        const sent = this.mailbox.send({ type: "erase", epoch: row.epoch, sender: row.sender, through: row.through });
        this.readMailbox();
        const exchange = Promise.all([sent, receipt]).then(([, frame]) => {
          const rejection = MailboxRejection.read(frame);
          if (rejection) { receiptFrameLog(frame, this.onError); throw rejection; }
          exact(frame, ["type"]);
          if (frame.type !== "erased") throw Error("mailbox_receipt_mismatch");
        });
        await this.eraseStep(() => Promise.race([exchange, new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(Error("mailbox_receipt_timeout")), this.services.receiptTimeoutMs ?? 15000);
        })]), signal);
      } catch (error) {
        // Unknown wire state requires an ordinary reconnect. Preemption keeps
        // the one response slot alive instead; it must not cut a healthy socket.
        if (!signal.aborted && !(error instanceof MailboxRejection)) await this.mailbox.close();
        throw error;
      } finally { clearTimeout(timer); }
    }, signal);
  }
  /** One socket reader demultiplexes the distinct erase terminal frame. Other
   * frames remain available to the foreground while its receipt is outstanding.
   * Errors have no request id: fail both owners rather than hide a real refusal.
   * The relay's erase handler is synchronous; no wire change is needed. */
  private readMailbox(): void {
    if (this.#reading || this.#closed || this.#readError || (!this.#eraseReply && !this.#readers.length)) return;
    this.#reading = true;
    void this.mailbox.receive().then(frame => {
      const erase = this.#eraseReply;
      if (erase && (frame?.type === "erased" || frame?.type === "error" ||
          (!this.#mailboxPending && !this.#eraseLifetime?.signal.aborted && !this.#readers.length && frame?.type !== "recovery" && frame?.type !== "recovery_exchange"))) {
        this.#eraseReply = undefined;
        erase.resolve(frame);
        if (frame?.type !== "error" || !this.#mailboxPending) return;
        // An uncorrelated error during overlap cannot safely identify either
        // mutation. Fence later replies as ordinary unknown receipt handling
        // does, and surface the refusal to foreground as well.
        this.onError("mailbox_erase_receipt_ambiguous");
        receiptFrameLog(frame, this.onError);
        frame = { type: "mailbox_erase_receipt_ambiguous" };
      }
      const reader = this.#readers.shift();
      if (reader) reader.resolve(frame);
      else {
        if (this.#frames.length >= 128) throw Error("mailbox_frame_limit_exceeded");
        this.#frames.push(frame);
      }
    }).catch(async error => {
      this.#readError = error;
      this.#eraseReply?.reject(error); this.#eraseReply = undefined;
      for (const reader of this.#readers.splice(0)) reader.reject(error);
      if (error instanceof Error && error.message === "mailbox_frame_limit_exceeded") {
        this.onError("mailbox_receipt_frame_limit_exceeded");
        this.onError("mailbox_erase_error_type_native");
        try { await this.mailbox.close(); }
        catch (closeError) { this.onError("mailbox_erase_close_failed"); this.onError("mailbox_erase_error_type_native"); }
      }
    }).finally(() => { this.#reading = false; this.readMailbox(); });
  }
  private receiveFrame(): Promise<any> {
    if (this.#readError) return Promise.reject(this.#readError);
    if (this.#frames.length) return Promise.resolve(this.#frames.shift());
    return new Promise((resolve, reject) => { this.#readers.push({ resolve, reject }); this.readMailbox(); });
  }
  private async eraseStep<T>(work: () => Promise<T>, signal: AbortSignal): Promise<T> {
    signal.throwIfAborted();
    let cancel!: () => void;
    const cancelled = new Promise<never>((_, reject) => {
      cancel = () => reject(Error("mailbox_erase_cancelled"));
      signal.addEventListener("abort", cancel, { once: true });
    });
    try { return await Promise.race([work(), cancelled]); }
    finally { signal.removeEventListener("abort", cancel); }
  }
  private pendingPublications(): Envelope[] {
    return this.store.pendingOutgoing(this.binding, this.self.device.id, this.#sentThrough)
      .filter(envelope => !this.store.get(this.binding, "mailbox_publish_failure", envelope.header.id));
  }
  private async flushAppMailbox(width = 1): Promise<void> {
    this.refreshAgentProfile();
    this.flushAcks();
    // A finished publication releases its own pieces in the transaction that
    // marks it failed. Pieces whose file id is also an app upload stay.
    const releaseFinished = (manifest: any): boolean => {
      const file = manifest.file_id;
      if (this.store.get(this.binding, "media_origin", file) === "app_upload"
        || this.store.entries<any>(this.binding, "media_upload").some(upload => upload.value?.input?.manifest?.file_id === file)) return false;
      let held = false;
      for (let index = 0; index < manifest.chunks && !held; index++)
        held = this.store.get(this.binding, "media_chunk", `${file}_${index}`) !== null;
      EncryptedMedia.releaseChunks(this.store, this.binding, manifest);
      return held;
    };
    let released = 0;
    try {
      for (const row of this.store.entries<any>(this.binding, "media_publication")) {
        if (row.value.ready || row.value.failed) continue;
        const epoch = this.store.list(this.binding).body.epoch;
        if (row.value.manifest.epoch < epoch) {
          // The relay serves no earlier list, so this file can never upload.
          try {
            if (this.store.transaction(() => {
              const freed = releaseFinished(row.value.manifest);
              this.store.put(this.binding, "media_publication", row.id, { ...row.value, failed: true, retryAt: null, retryAfterMs: null });
              return freed;
            })) released++;
          } catch (error) {
            if (!(error instanceof Error) || error.message !== "storage_overflow") throw error;
            // Retry cleanup on a later flush and let queued envelopes through.
            this.onError("mailbox_media_stale_epoch_storage_overflow");
            continue;
          }
          this.#mediaUploads.delete(row.value.manifest.file_id);
          this.onError("mailbox_media_stale_epoch");
          continue;
        }
        if (row.value.manifest.epoch !== epoch) continue;
        if (row.value.retryAt) {
          // A relay Retry-After may exceed the normal 300 s backoff cap.
          row.value.retryAt = rebaseWait(row.value.retryAt, this.clock, Math.max(300000, row.value.retryAfterMs ?? 0));
          this.store.put(this.binding, "media_publication", row.id, row.value);
          if (row.value.retryAt.remaining > 0) continue;
        }
        if (!this.mailbox.blob) throw Error("secure_integration_required");
        const manifest = row.value.manifest;
        try {
          this.onError("mailbox_media_upload_started");
          const recipients = this.store.list(this.binding).body.devices.map(d => d.id).sort();
          await this.mailbox.send({ type: "blob_reserve", file_id: manifest.file_id, chunks: manifest.chunks, recipients });
          if (this.mailbox.blobReservationReceipts) await this.mailboxReceipt(frame => {
            exact(frame, ["type"]);
            if (frame.type !== "blob_reserved") throw Error("mailbox_receipt_mismatch");
          });
          // The relay returns an unexpired matching reservation unchanged. It
          // outlives this connection's session, so chunks accepted earlier on
          // this connection for the same reservation are still stored.
          const reservation = canonical({ epoch: manifest.epoch, chunks: manifest.chunks, recipients });
          const saved = this.#mediaUploads.get(manifest.file_id);
          let index = saved?.reservation === reservation ? saved.next : 0;
          if (index > 0) this.onError("mailbox_media_upload_resumed", index);
          for (; index < manifest.chunks; index++) {
            const chunk = this.store.get<string>(this.binding, "media_chunk", `${manifest.file_id}_${index}`);
            if (!chunk) throw Error("media_incomplete");
            await this.mailbox.blob("PUT", manifest.file_id, index, Buffer.from(chunk, "hex"));
            this.#mediaUploads.set(manifest.file_id, { reservation, next: index + 1 });
          }
          this.store.transaction(() => {
            EncryptedMedia.releaseChunks(this.store, this.binding, manifest);
            this.store.put(this.binding, "media_publication", row.id, { ...row.value, ready: true, failures: 0, permanentFailures: 0, retryAt: null, retryAfterMs: null });
          });
          this.#mediaUploads.delete(manifest.file_id);
          this.onError("mailbox_media_upload_ok");
        } catch (error) {
          const code = error instanceof MailboxRejection ? error.code : error instanceof Error ? error.message : "other";
          if (!(error instanceof MailboxRejection) && code !== "blob_transport_refused" && code !== "media_incomplete") throw error;
          if (!(error instanceof MailboxRejection)) this.onError(code);
          const failures = (row.value.failures ?? 0) + 1;
          // Transient failures must not consume the permanent media failure limit.
          const permanentFailures = (row.value.permanentFailures ?? 0) + (code === "idempotency_conflict" || code === "media_incomplete" ? 1 : 0);
          const failed = permanentFailures >= 5;
          if (failed) this.#mediaUploads.delete(manifest.file_id);
          // A valid relay Retry-After is a minimum; absent or malformed keeps the backoff.
          const retryAfterMs = error instanceof BlobTransportRefused ? error.retryAfterMs : null;
          if (retryAfterMs !== null) this.onError("mailbox_media_retry_after", retryAfterMs);
          const next = { ...row.value, failures, permanentFailures, failed, retryAfterMs, retryAt: savedWait(this.clock, Math.max(mailboxRetryDelay(failures), retryAfterMs ?? 0)) };
          if (!failed) this.store.put(this.binding, "media_publication", row.id, next);
          else if (this.store.transaction(() => {
            this.store.put(this.binding, "media_publication", row.id, next);
            return releaseFinished(manifest);
          })) released++;
          this.onError(failed ? "mailbox_media_failed" : "mailbox_media_backoff");
        }
      }
    } finally { if (released > 0) this.onError("mailbox_media_chunks_released", released); }
    const epoch = this.store.list(this.binding).body.epoch;
    if (this.#sentEpoch !== epoch) { this.#sentThrough = 0; this.#sentEpoch = epoch; }
    const retry = this.store.get<PublishRetry>(this.binding, "publish_retry_at");
    if (retry) {
      retry.wait = rebaseWait(retry.wait, this.clock, 300000);
      this.store.put(this.binding, "publish_retry_at", "current", retry);
      if (retry.wait.remaining > 0) return;
    }
    if (this.store.get(this.binding, "mailbox_publish_single")) width = 1;
    const outgoing = this.pendingPublications();
    if (outgoing.length) this.foregroundActivity();
    const outgoingIds = new Set(outgoing.map(envelope => envelope.header.id));
    for (const id of this.#localAckEnvelopes) if (!outgoingIds.has(id)) this.#localAckEnvelopes.delete(id);
    if (outgoing.length && outgoing.every(envelope => this.#localAckEnvelopes.has(envelope.header.id)) &&
        this.services.trustedAddAutoEnabled === true && this.services.trustedAddAuto?.ready &&
        this.mailbox.sendBufferedAcknowledgement && this.mailbox.joinBufferedAcknowledgements) {
      for (const envelope of outgoing) {
        await this.mailbox.sendBufferedAcknowledgement(envelope, this.onError, this.services.receiptTimeoutMs);
        // This socket-only hint never removes a durable seal. Retirement or
        // restart replays it through the original strict receipt path.
        this.#sentThrough = envelope.header.seq;
        this.#localAckEnvelopes.delete(envelope.header.id);
      }
      return;
    }
    if (outgoing.length) await this.mailbox.joinBufferedAcknowledgements?.();
    for (let offset = 0; offset < outgoing.length;) {
      const auto = this.services.pairing?.auto;
      const isEvent = (envelope: Envelope) => this.store.entries<any>(this.binding, 'auto_event').some(row => row.value.envelope?.header.id === envelope.header.id);
      if (auto && !auto.admitEvent(outgoing[offset]!)) return;
      const window: Envelope[] = [];
      for (const envelope of outgoing.slice(offset, offset + width)) {
        if (window.length && (isEvent(window[0]!) || isEvent(envelope))) break;
        window.push(envelope);
      }
      offset += window.length;
      let refused = false;
      try {
        if (window.length > 1) refused = await this.publishWindow(window);
        else {
          const envelope = window[0]!;
          await this.mailbox.send({ type: "publish", envelope });
          if (this.mailbox.publishReceipts) {
            await this.publicationReceipt(envelope);
            auto?.eventStored(envelope);
          }
        }
        this.#sentThrough = window.at(-1)!.header.seq;
        for (const envelope of window) this.#localAckEnvelopes.delete(envelope.header.id);
        this.store.remove(this.binding, "publish_retry_at", "current");
      } catch (error) {
        if (!(error instanceof MailboxRejection)) throw error;
        if (error.code === "idempotency_conflict") {
          if (window.length === 1) this.publicationRefused(window[0]!);
          else {
            // Error frames have no ID. Reconnect and isolate exact seals rather
            // than assigning one window's refusal to unrelated publications.
            this.store.put(this.binding, "mailbox_publish_single", "current", true);
            this.onError("mailbox_publish_conflict_unattributed");
          }
          throw error;
        }
        const failures = (this.store.get<PublishRetry>(this.binding, "publish_retry_at")?.failures ?? 0) + 1;
        this.store.put(this.binding, "publish_retry_at", "current", { failures, wait: savedWait(this.clock, mailboxRetryDelay(failures)) });
        this.onError("mailbox_publish_backoff");
        return;
      }
      // Named refusals are already recorded and the rest of the window is
      // stored. Report the conflict as a single refused publication does.
      if (refused) throw new MailboxRejection("idempotency_conflict");
    }
    // Slow publication receipts are foreground work too: quiet time starts
    // after their completion, never while the last reply is still in flight.
    if (outgoing.length) this.foregroundActivity();
  }
  /** Resolves true when the relay named at least one refused envelope. */
  private async publishWindow(envelopes: Envelope[]): Promise<boolean> {
    const pending = new Map(envelopes.map(envelope => [envelope.header.id, this.store.fingerprint(envelope)]));
    let refused = false, unmatched = false;
    const deadline = performance.now() + (this.services.receiptTimeoutMs ?? 15000);
    this.onError("mailbox_publish_window_started", envelopes.length);
    try {
      // Existing immutable publications may share a bounded flight window.
      // One reader correlates every receipt; admission never grants authority.
      for (const envelope of envelopes) await this.mailbox.send({ type: "publish", envelope });
      while (pending.size) {
        await this.mailboxReceipt(frame => {
          if (this.mailbox.publishRefusal === true && frame?.type === "publish_refused") {
            // Only a negotiated socket may name a refusal, and only for an
            // outstanding submission with the exact ID and envelope hash.
            const refusal = readPublishRefusal(frame);
            if (!refusal || pending.get(refusal.id) !== refusal.hash) { unmatched = true; throw Error("mailbox_receipt_mismatch"); }
            this.publicationRefused(envelopes.find(envelope => envelope.header.id === refusal.id)!);
            pending.delete(refusal.id); refused = true;
            return;
          }
          exact(frame, ["type", "id", "hash", "expires"]);
          integer(frame.expires, 1);
          if (frame.type !== "stored" || !pending.has(frame.id) || pending.get(frame.id) !== frame.hash)
            throw Error("mailbox_receipt_mismatch");
          pending.delete(frame.id);
        }, deadline);
      }
      this.onError("mailbox_publish_window_ok", envelopes.length);
      return refused;
    } catch (error) {
      // An uncorrelated rejection cannot identify a particular publication.
      // Retain the whole window and fence late receipts before exact replay.
      this.onError("mailbox_publish_window_unknown", pending.size);
      await this.mailbox.close();
      // A refusal that names no outstanding submission is an unattributed conflict.
      if (unmatched) throw new MailboxRejection("idempotency_conflict");
      throw error;
    }
  }
  /** This refusal cannot prove whether an older delivery succeeded.
   * Keep ACK evidence, but never republish or reseal this envelope. */
  private publicationRefused(envelope: Envelope): void {
    const { id, epoch, seq } = envelope.header;
    this.store.transaction(() => {
      this.store.put(this.binding, "mailbox_publish_failure", id, { epoch, seq, code: "idempotency_conflict" });
      this.store.remove(this.binding, "publish_retry_at", "current");
    });
    this.onError("mailbox_publish_idempotency_conflict");
  }
  private async publicationReceipt(envelope: Envelope): Promise<void> {
    await this.mailboxReceipt(frame => {
      if (this.mailbox.publishRefusal === true && frame?.type === "publish_refused") {
        const refusal = readPublishRefusal(frame);
        if (refusal?.id !== envelope.header.id || refusal.hash !== this.store.fingerprint(envelope)) throw Error("mailbox_receipt_mismatch");
        throw new MailboxRejection("idempotency_conflict");
      }
      exact(frame, ["type", "id", "hash", "expires"]);
      integer(frame.expires, 1);
      if (frame.type !== "stored" || frame.id !== envelope.header.id || frame.hash !== this.store.fingerprint(envelope))
        throw Error("mailbox_receipt_mismatch");
    });
  }
  private async mailboxReceipt(validate: (frame: any) => void, deadline = performance.now() + (this.services.receiptTimeoutMs ?? 15000)): Promise<void> {
    let frame: any;
    try {
      for (;;) {
        // Unsolicited recovery must not restart the receipt's timeout or be
        // confused with relay admission. It uses the poll's recovery handler.
        const remaining = deadline - performance.now();
        if (remaining <= 0) throw Error("mailbox_receipt_timeout");
        this.#receiptPending = true;
        try { frame = await this.nextFrame(remaining, "mailbox_receipt_timeout"); }
        finally { this.#receiptPending = false; }
        if (frame?.type !== "recovery" && frame?.type !== "recovery_exchange") break;
        const budget = new WorkBudget(this.store, this.binding, this.clock);
        try {
          this.recoveryFrame(frame, budget);
          budget.succeeded();
        } catch (error) {
          budget.failed();
          throw error;
        }
      }
    } catch (error) {
      this.onError(error instanceof Error && error.message === "mailbox_receipt_timeout" ? "mailbox_receipt_timeout" : "mailbox_receipt_failed");
      await this.mailbox.close();
      throw error;
    }
    const rejection = MailboxRejection.read(frame);
    if (rejection) {
      receiptFrameLog(frame, this.onError);
      throw rejection;
    }
    try {
      validate(frame);
    } catch (error) {
      // A named refusal matched to its submission is consumed like a bare one.
      if (error instanceof MailboxRejection) { receiptFrameLog(frame, this.onError); throw error; }
      this.onError("mailbox_receipt_mismatch");
      receiptFrameLog(frame, this.onError);
      // An uncertain response must not be mistaken for a later request's
      // receipt. Reconnect and retry the retained envelope with the same ID.
      await this.mailbox.close();
      throw Error("mailbox_receipt_mismatch");
    }
  }
  /** Already-connected live delivery still spends the persisted crypto budget. */
  async receiveLive(envelope: Envelope): Promise<void> {
    const known = this.store.db.query("SELECT 1 FROM e2e_ids WHERE binding=? AND sender=? AND id=?").get(this.binding, envelope.header.sender, envelope.header.id);
    // Even duplicates reach signature/decrypt checks; an attacker cannot buy
    // unbounded crypto by replaying a known public ID with changed bytes.
    const exactDuplicate = known && this.store.db.query<{ hash: string }, [string, string, string]>("SELECT hash FROM e2e_ids WHERE binding=? AND sender=? AND id=?").get(this.binding, envelope.header.sender, envelope.header.id)?.hash === this.store.fingerprint(envelope);
    if (!exactDuplicate && !new WorkBudget(this.store, this.binding, this.clock).take(hex(random(16)), 0, 1, 1)) throw Error("work_budget_exhausted");
    await this.receive(envelope);
  }
  async receive(envelope: Envelope): Promise<void> {
    this.foregroundActivity();
    if (this.#closed)
      throw Error("transport_closed");
    const result = this.store.receive(envelope, this.self);
    this.store.touchDevice(this.binding, envelope.header.sender);
    if (result.payload.kind !== "delivery_ack") {
      this.store.transaction(()=>{
        const old=this.store.get<any>(this.binding,"ack_pending",result.ack.sender);
        this.store.put(this.binding,"ack_pending",result.ack.sender,{ack:result.ack,count:(old?.count??0)+(result.duplicate?0:1),wait:rebaseWait(old?.wait,this.clock,1000,1000)});
        this.flushAcks();
      });
    }
    this.#serial = this.#serial.catch(error => { this.onError("inbox_retry"); }).then(() => this.drain());
    await this.#serial;
  }
  private flushAcks():void {
    this.store.transaction(()=>{
      for(const row of this.store.entries<any>(this.binding,"ack_pending")){
        if(row.value.ack.epoch!==this.store.list(this.binding).body.epoch){this.store.remove(this.binding,"ack_pending",row.id);continue;}
        row.value.wait = rebaseWait(row.value.wait, this.clock, 1000, 1000);
        delete row.value.due;
        if(row.value.count<32 && row.value.wait.remaining>0){this.store.put(this.binding,"ack_pending",row.id,row.value);continue;}
        const envelope = this.store.enqueue(this.binding,this.self,row.value.ack);
        this.#localAckEnvelopes.add(envelope.header.id);
        this.store.remove(this.binding,"ack_pending",row.id);
      }
    });
  }
  async drain(): Promise<void> {
    const pending = this.store.entries<any>(this.binding, "inbox").sort((a, b) => a.value.sender.localeCompare(b.value.sender) || a.value.epoch - b.value.epoch || a.value.seq - b.value.seq);
    for (const row of pending) {
      if (row.value.state !== "accepted")
        continue;
      const { sender } = row.value;
      let payload = row.value.payload;
      try {
        if (row.value.epoch !== this.store.list(this.binding).body.epoch)
          throw Error("stale_epoch");
        if (row.value.credential) payload = this.store.credentialPayload(this.binding, sender, row.value.epoch, row.value.seq, this.self);
        const result = await this.dispatch(sender, payload);
        this.store.transaction(() => { if (result) this.queue(result.operation, payload.request_id, result.body, null, "silent", result.members); this.store.put(this.binding, "inbox", row.id, { ...row.value, state: "complete" }); });
      }
      catch (error) {
        const raw = error && typeof error === "object" && "code" in error ? String(error.code) : error instanceof Error ? error.message : "request_failed";
        const code = /^[a-z][a-z0-9_]{0,63}$/.test(raw) ? raw : "request_failed";
        const retryAfterMs = error instanceof MediaRetryLater ? error.retryAfterMs : null;
        this.store.transaction(() => { this.queue("error", payload.request_id ?? hex(random(16)), { code, retry_after_ms: retryAfterMs }); this.store.put(this.binding, "inbox", row.id, { ...row.value, state: "rejected", code }); });
        this.onError(code);
      }
    }
  }
  private fence(sender: string, message: AppMessage): ScopedQuery {
    const mapping = this.store.get<any>(this.binding, "scope", sender);
    if (!mapping)
      throw Error("forbidden");
    if (message.operation === "agent_profile_v1") {
      if (message.scope !== null) throw Error("invalid_shape");
      scopedSender(sender, mapping.scope, mapping);
    } else scopedSender(sender, message.scope, mapping);
    const scope: ScopedQuery = { protocolVersion: 3, ...mapping.scope, accept: mapping.accept };
    // Nested query fences are checked before any port call.
    const body = message.body?.query ?? message.body;
    for (const key of ["deviceId", "deviceGeneration", "capabilityRevision"] as const)
      if (body && Object.hasOwn(body, key) && body[key] !== mapping.scope[key])
        throw Error("forbidden");
    this.port().authorize(this.binding, scope);
    return scope;
  }
  private async dispatch(sender: string, m: AppMessage): Promise<{
    operation: string;
    body: unknown;
    members?: (MultipartMember | null)[];
  } | null> {
    exact(m, ["kind", "operation", "request_id", "scope", "body", "preview"]);
    bytes(m.request_id, 16);
    if (m.kind !== "app_v3" || m.preview !== null || !m.body || typeof m.body !== "object" || Array.isArray(m.body))
      throw Error("invalid_shape");
    const scope = this.fence(sender, m), port = this.port();
    if (this.store.get(this.binding, "restore_blocked"))
      throw Error("recovery_blocked");
    const validate = (name: string, value: unknown) => {
      if (!isV3Contract(name, value))
        throw Error("invalid_shape");
    };
    const result = (operation: string, body: unknown) => ({ operation, body });
    switch (m.operation) {
      case "recovery_discard": {
        exact(m.body, ['conversationId', 'requestId']);
        bytes(m.body.requestId, 32);
        if (typeof m.body.conversationId !== 'string' || m.body.conversationId.length > 200 || !port.discardRecovery) throw Error('invalid_shape');
        const state = await port.discardRecovery(this.binding, scope, m.body.conversationId, m.body.requestId,
          () => { this.fence(sender, m); });
        return result('recovery_discard_result', { requestId: m.body.requestId, state });
      }

      case "actions": {
        const action = { ...m.body };
        const version = action.promptVersion;
        delete action.promptVersion;
        if (!isSecureAction(action) || (action.type !== "answer_prompt" && version !== undefined))
          throw Error("invalid_shape");
        if (this.store.get(this.binding, "import_readonly", action.conversationId)) throw Error("import_read_only");
        if (this.services.requireWitness && !this.services.ledger) throw Error("witness_required");
        if (action.type === "send_media") {
          const media = this.services.media, upload = this.store.get<any>(this.binding, "media_upload", action.mediaActionId);
          if (!media || !upload?.verified || upload.state === "cancelled" || upload.input.manifest.file_id !== action.mediaId || !port.adoptMedia) throw Error("media_incomplete");
          if (upload.state === "committed") {
            // Adoption normally checks upload ownership before the ledger handles replay.
            if (upload.input.intent.deviceId !== scope.deviceId || upload.input.intent.deviceGeneration !== scope.deviceGeneration)
              throw Error("media_forbidden");
          } else {
            port.adoptMedia(this.binding, scope, action.mediaActionId, upload.input.intent, upload.input.manifest, media.complete(action.mediaId));
          }
        }
        const secure = port as Partial<SecureAppPort>;
        if (!secure.submitSecure)
          throw Error("secure_integration_required");
        const namespace = "clientMessageId" in action ? "clientMessageId" : action.type === "answer_prompt" ? "answerId" : "clientActionId";
        const identity: ActionIdentity = { binding: this.binding, root: action.channelId, namespace, id: action.clientMessageId ?? action.answerId ?? action.clientActionId };
        const ledger = this.services.ledger;
        const accepted = await secure.submitSecure(this.binding, scope, action, { operation: m.body,
          ...(ledger ? {
            commit: (accept: () => AcceptedAction) => ledger.accept(identity, m.body, accept) as AcceptedAction,
            onQueued: (bufferId: string) => this.store.put(this.binding, "dispatch", bufferId, identity),
          } : {}), beforeAccept: () => {
            this.fence(sender, m);
            if (action.type === "answer_prompt") {
              bytes(version, 32);
              const live = this.store.get<any>(this.binding, "prompt", action.promptId);
              const owner = this.services.ownerId ?? scope.deviceId;
              if (!live || live.review.owner !== owner)
                throw Error("prompt_outdated");
              this.approvals.accept({ binding: this.binding, channelId: action.channelId, conversationId: action.conversationId, promptMessageId: action.promptMessageId, promptId: action.promptId, optionId: action.optionId, answerId: action.answerId, promptVersion: version }, owner);
            }
          } });
        this.fence(sender, m);
        await ledger?.mirror();
        await ledger?.verifyLive();
        if (action.type === "send_media") {
          this.store.transaction(() => {
            const row = this.store.get<any>(this.binding, "media_upload", action.mediaActionId);
            if (row.state !== "committed")
              EncryptedMedia.releaseChunks(this.store, this.binding, row.input.manifest);
            this.store.put(this.binding, "media_upload", action.mediaActionId, { ...row, state: "committed", acceptedResult: accepted.value, sendIntent: m.body });
          });
        }
        return result("actions_result", { ...accepted.value as object, ...(version === undefined ? {} : { promptVersion: version }) });
      }
      case "conversations":
        exact(m.body, ["query"]);
        validate("ConversationListQuery", m.body.query);
        return result("conversations_result", port.conversations(this.binding, scope, m.body.query.after ?? 0, m.body.query.limit ?? 50, m.body.query.topologyRevision));
      case "events": {
        exact(m.body, ["query"]);
        validate("EventsQuery", m.body.query);
        const page = port.events(this.binding, scope, m.body.query.after, m.body.query.limit ?? 50);
        const members = page[eventPageMembers];
        return { operation: "events_result", body: this.projectPage(page), ...(members ? { members } : {}) };
      }
      case "patch_conversation":
      case "delete_conversation":
        if (this.store.get(this.binding, "import_readonly", m.body.conversationId)) throw Error("import_read_only");
        exact(m.body, ["conversationId", "request"]);
        validate(m.operation === "patch_conversation" ? "PatchConversationRequest" : "DeleteConversationRequest", m.body.request);
        return result("conversation_result", await port.mutate(this.binding, scope, m.body.conversationId, m.body.request, m.operation === "delete_conversation"));
      case "app_ack":
        if (!isSecureAck(m.body)) throw Error("invalid_shape");
        if (!port.ackSecure) throw Error("secure_integration_required");
        return result("app_ack_result", port.ackSecure(this.binding, scope, m.body));
      case "capability": {
        validate("CapabilityProfileRequest", m.body);
        const profile = port.profile(this.binding, scope.deviceId, scope.deviceGeneration, m.body);
        const fence = { deviceId: profile.deviceId, deviceGeneration: profile.deviceGeneration, capabilityRevision: profile.capabilityRevision };
        this.store.transaction(() => { this.store.put(this.binding, "scope", sender, { endpoint: sender, scope: fence, accept: profile.capabilities.join(",") }); this.queue("device_scope", m.request_id, { endpoint: sender, scope: fence }); });
        return result("capability_result", profile);
      }
      case "protocol":
        exact(m.body, ["maxVersion", "accept"]);
        if (m.body.maxVersion !== 3 || !Array.isArray(m.body.accept) || m.body.accept.length > 64 || !m.body.accept.every((v: unknown) => typeof v === "string" && /^[\x21-\x7e]{1,64}$/.test(v)))
          throw Error("unsupported_operation");
        this.store.put(this.binding, "agent_profile_capable", sender, m.body.accept.includes("agent_profile_v1"));
        this.store.put(this.binding, "device_profiles_capable", sender, m.body.accept.includes(DEVICE_PROFILES_CAPABILITY));
        this.store.put(this.binding, "membership_leave_capable", sender, m.body.accept.includes(MEMBERSHIP_LEAVE_CAPABILITY));
        this.store.put(this.binding, "history_import_capable", sender, m.body.accept.includes("history_import_v1"));
        this.store.put(this.binding, "credentials_capable", sender, m.body.accept.includes("agent_credentials_v1"));
        this.store.put(this.binding, "trusted_add_code_capable", sender, this.trustedAddCodeEnabled && m.body.accept.includes(TRUSTED_ADD_CODE_CAPABILITY));
        this.store.put(this.binding, "trusted_add_code_progress_capable", sender, this.trustedAddCodeEnabled && m.body.accept.includes(TRUSTED_ADD_CODE_PROGRESS_CAPABILITY));
        this.store.put(this.binding, "trusted_add_code_owner_pass_capable", sender, this.trustedAddCodeEnabled && m.body.accept.includes(TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY));
        this.services.pairing?.auto.accept(sender, m.body.accept);
        return result("protocol_result", { protocolVersion: 3, capabilities: [...conversationRequiredCapabilities, "reply_references", "private_media", "interactive_prompts", "live_stop", ...(this.deviceProfilePeersSupported() ? [DEVICE_PROFILES_CAPABILITY] : []), ...(this.membershipLeaveSupported() ? [MEMBERSHIP_LEAVE_CAPABILITY] : []), ...(this.trustedAddCodeEnabled ? [TRUSTED_ADD_CODE_CAPABILITY] : []), ...(this.trustedAddAutoEnabled ? [autoWire.MODE.capability] : [])], actions: ["send_text", "send_reply", "send_media", "stop_run", "answer_prompt"], eventTypes: ["message_created", "message_edited"] });
      case 'device_profile_set': {
        this.requireDeviceProfiles(sender);
        const profile = deviceProfile(m.body);
        this.store.transaction(() => {
          const old = this.store.get<DeviceProfile>(this.binding, 'device_profile', sender) ?? {};
          this.store.put(this.binding, 'device_profile', sender, { ...old, ...profile });
        });
        this.onError('device_profile_set_ok');
        return result('device_profile_set_result', {});
      }
      case 'device_profiles':
        this.requireDeviceProfiles(sender);
        exact(m.body, []);
        this.onError('device_profiles_ok');
        return result('device_profiles_result', { devices: this.store.deviceProfiles(this.binding) });
      case 'trusted_add_auto_offer': {
        if (!this.trustedAddAutoEnabled || !this.services.pairOffers) throw Error('upgrade_required');
        checkAutoAppBody(m.operation, m.body);
        const auto = this.services.pairing!.auto; auto.offer(sender, m.body, this.services.pairOffers.url);
        await this.services.trustedAddAuto!.registerGroup(auto, m.body.group_id);
        return result('trusted_add_auto_offer_result', auto.offer(sender, m.body, this.services.pairOffers.url));
      }
      case 'trusted_add_auto_authorization_get':
        if (!this.services.pairing) throw Error('unavailable');
        return result('trusted_add_auto_authorization_result', { authorization: this.services.pairing.auto.authorization(sender, m.body) });
      case 'trusted_add_auto_approve': {
        if (!this.trustedAddCodeEnabled || !this.services.trustedAddAuto?.creationReady) throw Error('upgrade_required');
        checkAutoAppBody(m.operation, m.body);
        const auto = this.services.pairing!.auto, membership = this.services.membership!;
        this.onError('add_auto.plan.started');
        try {
          // The durable approval request ID also owns preparation. A reconnect
          // reuses the saved plan; it never allocates a second action or stage.
          const { approval, plan } = this.store.transaction(() => {
            const approval = auto.approve(sender, m.body), s = auto.load(m.body.body.group_id);
            const plan = s.start ? membership.plan(s.start.body.plan_id) : membership.prepare(sender, {
              clientActionId: m.request_id, expectedEpoch: m.body.body.predecessor_epoch,
              remove: [], pair_id: m.body.body.pair_id,
            });
            return { approval, plan };
          });
          // The immutable public route must be admitted before fresh keys are
          // staged. Notice delivery remains in its independent durable outbox.
          await this.services.trustedAddAuto.metadata(auto);
          this.fence(sender, m);
          if (plan.state === 'staging') membership.stageConnector(plan.plan_id);
          // A fetch can split these publications. Stage the exact plan before
          // the approval ACK releases the owner's foreground rotation; an
          // ACK-only batch would otherwise cause a redundant prepare request.
          this.store.transaction(() => {
            this.queue('membership_plan', hex(random(16)), this.publicPlan(membership.plan(plan.plan_id)));
            this.queue('trusted_add_auto_approve_result', m.request_id, approval);
          });
          this.onError('add_auto_approval_plan_first');
          this.onError('add_auto.plan.ok');
          return null;
        } catch (error) {
          // drain() owns the stable error code and retained unknown request.
          this.onError('add_auto.plan.degraded');
          throw error;
        }
      }
      case 'trusted_add_auto_cancel':
        if (!this.services.pairing) throw Error('unavailable');
        checkAutoAppBody(m.operation, m.body);
        return result('trusted_add_auto_cancel_result', this.services.pairing.auto.cancel(sender, m.body));
      case 'trusted_add_auto_device_added': throw Error('forbidden');
      case "trusted_add_offer": {
        const code = this.requireCode(sender), channel = this.services.trustedAddCode!;
        const offer = code.offer(sender, m.body, this.services.pairOffers!.url);
        // The exact seal and route already survived the creation transaction.
        const route = code.routes().find(route => route.pair_id === offer.pair_id);
        if (!route) throw Error("pair_expired");
        if (channel.registerOffer) await channel.registerOffer(route, offer.envelope);
        else { await channel.register(route); await channel.offer(offer.pair_id, offer.envelope); }
        return null;
      }
      case "trusted_add_status":
        if (!this.services.pairing) throw Error("secure_integration_required");
        return result("trusted_add_status_result", this.services.pairing.code.status(sender, m.body));
      case "trusted_add_join_status": {
        if (!this.services.pairing || m.body?.body?.device_id !== sender) throw Error("forbidden");
        return result("trusted_add_join_status_result", { envelope: this.services.pairing.code.joinStatus(m.body) });
      }
      case "trusted_add_approve": {
        const code = this.requireCode(sender);
        const auto = this.services.pairing!.auto, pair = m.body?.approval?.body?.pair_id;
        if (typeof pair === 'string' && auto.has(pair) && this.store.get(this.binding, 'trusted_add_code_owner_pass_capable', sender) === true) {
          this.onError('add_auto.plan.started');
          try {
            // Grouped plans must become durable before their public mirror can
            // be registered. An uncertain ACK retains this same signed approval
            // and plan for retry; the App receives no success before staging.
            const p = this.store.transaction(() => {
              const status = code.approve(sender, m.body);
              if (status.receipt || status.terminal) return null;
              return status.plan_id ? this.services.membership!.plan(status.plan_id) : this.services.membership!.prepare(sender, {
                clientActionId: m.body.clientActionId, expectedEpoch: m.body.approval.body.epoch, remove: [], pair_id: status.pair_id,
              });
            });
            if (p) {
              if (!this.services.trustedAddAuto?.creationReady) throw Error('upgrade_required');
              await this.services.trustedAddAuto.metadata(auto);
              this.fence(sender, m);
              this.store.transaction(() => {
                this.services.membership!.stageConnector(p.plan_id);
                this.queue('membership_plan', p.clientActionId, this.publicPlan(this.services.membership!.plan(p.plan_id)));
              });
            }
            const status = code.approve(sender, m.body);
            this.onError('trusted_add_code_owner_pass_prepared'); this.onError('add_auto.plan.ok');
            return result('trusted_add_status_result', status);
          } catch (error) {
            const code = error instanceof Error && ['upgrade_required', 'unavailable', 'pair_expired', 'stale_epoch', 'forbidden', 'invalid_shape', 'invalid_signature', 'invalid_proof', 'storage_overflow'].includes(error.message) ? error.message : 'delivery_unknown';
            this.onError('add_auto_error_type_native'); this.onError(`add_auto_error_${code}`);
            this.onError(code === 'pair_expired' ? 'add_auto.plan.timedOut' : code === 'delivery_unknown' ? 'add_auto.plan.degraded' : 'add_auto.plan.failed'); throw error;
          }
        }
        return this.store.transaction(() => {
          let status = code.approve(sender, m.body);
          if (this.store.get(this.binding, "trusted_add_code_owner_pass_capable", sender) === true &&
              !status.receipt && !status.terminal) {
            // The approval action is also the stable prepare action. Lost replies
            // reuse the same membership receipt; no connector acquires owner-list
            // signing authority and every survivor still supplies a fresh key.
            const p = status.plan_id ? this.services.membership!.plan(status.plan_id) : this.services.membership!.prepare(sender, {
              clientActionId: m.body.clientActionId, expectedEpoch: m.body.approval.body.epoch,
              remove: [], pair_id: status.pair_id,
            });
            if (p.state === "staging") this.services.membership!.stageConnector(p.plan_id);
            this.queue("membership_plan", p.clientActionId, this.publicPlan(this.services.membership!.plan(p.plan_id)));
            status = code.approve(sender, m.body);
            this.onError("trusted_add_code_owner_pass_prepared");
          }
          // A crash or staging refusal cannot leave an acknowledged approval
          // without the prepared plan that the negotiated owner awaits.
          return result("trusted_add_status_result", status);
        });
      }
      case "trusted_add_cancel":
        if (!this.services.pairing) throw Error("secure_integration_required");
        return result("trusted_add_status_result", this.services.pairing.code.cancel(sender, m.body));
      case "pair_offer": {
        const pairing = this.services.pairing, offers = this.services.pairOffers;
        if (!pairing || !offers) throw Error("secure_integration_required");
        const offer = pairing.requestOffer(sender, m.body, offers.url);
        await offers.deliver(offer.qr, offer.envelope);
        // §13 makes this a private bootstrap response, never an App broadcast.
        return null;
      }
      case "media_status": {
        exact(m.body, ["mediaActionId"]);
        if (!this.services.media)
          throw Error("secure_integration_required");
        this.mediaOwner(m.body.mediaActionId, scope);
        try {
          return result("media_result", await this.services.media.reconcile(m.body.mediaActionId, this.mailbox, () => this.fence(sender, m)));
        } catch (error) {
          // Staged pieces are skipped on the next status; other refusals stay final.
          if (error instanceof BlobTransportRefused && error.retryAfterMs !== null) throw new MediaRetryLater(error.retryAfterMs);
          throw error;
        }
      }
      case "media_intent": {
        if (!this.services.media)
          throw Error("secure_integration_required");
        if (m.body.intent?.deviceId !== scope.deviceId || m.body.intent?.deviceGeneration !== scope.deviceGeneration)
          throw Error("forbidden");
        this.services.media.intent(m.body);
        return result("media_result", this.services.media.status(m.body.mediaActionId));
      }
      case "media_cancel": {
        exact(m.body, ["mediaActionId", "clientActionId"]);
        if (!this.services.media)
          throw Error("secure_integration_required");
        this.mediaOwner(m.body.mediaActionId, scope);
        const fingerprint = this.store.fingerprint(m.body), old = this.store.get<string>(this.binding, "media_cancel", m.body.clientActionId);
        if (old && old !== fingerprint)
          throw Error("idempotency_conflict");
        return this.store.transaction(() => { const status = this.services.media!.cancel(m.body.mediaActionId); this.store.put(this.binding, "media_cancel", m.body.clientActionId, fingerprint); return result("media_result", status); });
      }
      case "membership_leave": {
        this.requireMembershipLeave(sender);
        const receipt = this.services.membership!.leave(sender, m.body);
        this.queue("membership_leave_notice", hex(random(16)), receipt);
        this.onError("membership_leave_accepted");
        return result("membership_leave_result", receipt);
      }
      case "membership_leaves": {
        this.requireMembershipLeave(sender);
        exact(m.body, []);
        const requests = this.services.membership!.leaves(sender);
        if (requests.endpoints.length) this.onError("membership_leaves_delivered");
        return result("membership_leaves_result", requests);
      }
      case "membership_prepare": {
        if (!this.services.membership)
          throw Error("secure_integration_required");
        if (m.body.pair_id && this.services.pairing?.code.has(m.body.pair_id)) this.requireCode(sender);
        const p = this.services.membership.prepare(sender, m.body);
        if (p.pair_id && this.services.pairing?.auto.has(p.pair_id)) {
          if (!this.services.trustedAddAuto?.creationReady) throw Error('upgrade_required');
          await this.services.trustedAddAuto.metadata(this.services.pairing.auto);
          // The public snapshot ACK fences staging. Notice delivery has its
          // own durable outbox and drains with the ordinary transport flush.
        }
        if (p.pair_id && this.services.pairing?.code.has(p.pair_id)) await this.services.trustedAddCode?.synchronize?.();
        if (p.state === "staging")
          this.services.membership.stageConnector(p.plan_id);
        return result("membership_plan", this.publicPlan(this.services.membership.plan(p.plan_id)));
      }
      case "key_proposal": {
        exact(m.body, ["plan_id", "proposal"]);
        if (!this.services.membership)
          throw Error("secure_integration_required");
        this.services.membership.propose(sender, m.body.plan_id, m.body.proposal);
        const p = this.services.membership.plan(m.body.plan_id);
        if (p.pair_id && this.services.pairing?.code.has(p.pair_id)) this.services.pairing.code.proposalsReady(p);
        return result("membership_plan", this.publicPlan(p));
      }
      case "membership_commit": {
        exact(m.body, ["plan_id", "list"]);
        if (!this.services.membership)
          throw Error("secure_integration_required");
        // The commit validates its durable plan, proposals and CAS locally.
        // Publish recovery admission first, without waiting for unrelated
        // queued status reads. Legacy adapters retain their original exchange.
        const channel = this.services.trustedAddCode;
        const autoPlan = this.services.membership.plan(m.body.plan_id);
        if (autoPlan.pair_id && this.services.pairing?.auto.has(autoPlan.pair_id)) {
          await this.services.trustedAddAuto?.metadata(this.services.pairing.auto);
        }
        if (autoPlan.pair_id && this.services.pairing?.auto.isR7(autoPlan.pair_id)) {
          const auto = this.services.pairing.auto, channel = this.services.trustedAddAuto;
          if (!channel?.ready) throw Error('upgrade_required');
          await channel.metadata(auto); auto.bind(autoPlan.plan_id, m.body.list);
          // Binding and its exact notice are durable before CAS. A slow relay
          // notice ACK must not hold the authoritative commit transaction.
        }
        if (channel?.synchronizeMetadata) await channel.synchronizeMetadata();
        else await channel?.synchronize();
        const list = this.services.membership.commit(m.body.plan_id, m.body.list, sender), p = this.services.membership.plan(m.body.plan_id);
        if (p.pair_id && this.services.pairing?.auto.isR7(p.pair_id)) {
          // Outcome, erasure and exact responses are already durable. A lost
          // terminal delivery cannot roll back the winning membership commit.
          try { await this.services.trustedAddAuto?.terminalReads(this.services.pairing.auto, true); }
          catch (error) { this.onError('add_auto_error_type_native'); this.onError('add_auto_error_delivery_unknown'); this.onError('add_auto.commit.degraded'); }
        }
        if (p.pair_id && this.services.pairing?.code.has(p.pair_id)) {
          // These exact envelopes were sealed in the membership transaction.
          // Deliver while the predecessor socket is still admitted, before
          // epoch registration invalidates it. Failure leaves replay intact.
          this.onError("trusted_add_code_terminal_delivery_started");
          const started = performance.now();
          try {
            // The atomic commit already saved this exact frozen join_status.
            // B can verify it on its existing Pair socket before epoch startup.
            const joined = this.store.get<Envelope>(this.binding, "pair_result", p.pair_id);
            if (joined) await this.services.trustedAddCode!.offer(p.pair_id, joined);
            await this.flushCodeNotifications("terminal");
            this.onError("trusted_add_code_terminal_delivery_ok");
          } catch (error) {
            this.onError("trusted_add_code_terminal_delivery_unknown");
          } finally {
            this.onError("trusted_add_code_terminal_delivery_ms", Math.round(performance.now() - started));
          }
        }
        this.activateIdentity();
        return result("membership_result", { plan_id: p.plan_id, clientActionId: p.clientActionId, list });
      }
      case "membership_cancel": {
        exact(m.body, ["plan_id", "clientActionId"]);
        if (!this.services.membership)
          throw Error("secure_integration_required");
        const p = this.services.membership.cancelPrepared(sender, m.body);
        return result("membership_plan", this.publicPlan(p));
      }
      case "agent_credentials_v1":
        if (!this.services.credentials) throw Error("unsupported_operation");
        if (!this.store.list(this.binding).body.devices.some(d => d.id === sender && d.admin)) throw Error("credentials_unauthorized_device");
        this.store.put(this.binding, "credentials_capable", sender, true);
        if (this.store.list(this.binding).body.devices.some(d => !this.store.get(this.binding, "credentials_capable", d.id))) throw Error("credentials_peers_upgrade_required");
        return result("agent_credentials_v1_result", await this.services.credentials.handle(sender, m.request_id, m.body));
      case "agent_profile_v1": {
        validateAgentProfileRequest(m.body);
        if (!this.services.agentProfile) throw Error("unsupported_operation");
        this.store.put(this.binding, "agent_profile_capable", sender, true);
        if (!this.profilePeersSupported()) throw Error("agent_profile_peers_upgrade_required");
        const profile = this.services.agentProfile();
        validateAgentProfile(profile);
        this.store.put(this.binding, "agent_profile_last", "current", profile);
        this.profileEvent(profile);
        return result("agent_profile_v1_result", profile);
      }
      case "history_import_v1":
        if (!this.services.history) throw Error("unsupported_operation");
        if (!this.store.list(this.binding).body.devices.some(d => d.id === sender && d.admin)) throw Error("forbidden");
        validateHistoryRequest(m.body);
        this.store.put(this.binding, "history_import_capable", sender, true);
        if (this.store.list(this.binding).body.devices.some(d => !this.store.get(this.binding, "history_import_capable", d.id))) throw Error("history_peers_upgrade_required");
        return result("history_import_v1_result", this.services.history.handle(sender, m.body));
      case "import":
        if (!this.services.imports) throw Error("secure_integration_required");
        return result("import_result", await this.services.imports.list(m.body));
      case "continue_import":
        if (m.body.strategy !== "seed") throw Error("unsupported_operation");
        if (!this.services.imports) throw Error("secure_integration_required");
        return result("continue_result", await this.services.imports.continue(sender, scope, m.body));
      default: throw Error("unsupported_operation");
    }
  }
  private membershipLeaveSupported(): boolean {
    return !!this.services.membership && this.store.list(this.binding).body.devices.every(d => this.store.get(this.binding, "membership_leave_capable", d.id) === true);
  }
  private requireMembershipLeave(sender: string): void {
    if (!this.membershipLeaveSupported() || this.store.get(this.binding, "membership_leave_capable", sender) !== true) throw Error("unsupported_operation");
  }
  private deviceProfilePeersSupported(): boolean {
    // Rev 2 requires every binding device on each connector envelope. Gate
    // before sealing: filtering publication would leave sequence gaps, and
    // retained ciphertext must remain safe on reconnect and process restart.
    const devices = this.store.list(this.binding).body.devices;
    const states = devices.map(d => this.store.get<boolean>(this.binding, 'device_profiles_capable', d.id));
    const capable = states.filter(v => v === true).length;
    const unknown = states.filter(v => v === null).length;
    const snapshot = canonical({ epoch: this.store.list(this.binding).body.epoch, states });
    if (snapshot !== this.#deviceProfileGate) {
      this.#deviceProfileGate = snapshot;
      this.onError('device_profiles_member_count', devices.length);
      this.onError('device_profiles_capable_count', capable);
      this.onError('device_profiles_unknown_count', unknown);
      this.onError(capable === devices.length ? 'device_profiles_gate_enabled' : unknown ? 'device_profiles_gate_unnegotiated' : 'device_profiles_gate_peer_unsupported');
    }
    return capable === devices.length;
  }
  private requireDeviceProfiles(sender: string): void {
    if (this.store.get(this.binding, 'device_profiles_capable', sender) !== true) throw Error('unsupported_operation');
    if (!this.deviceProfilePeersSupported()) throw Error('device_profiles_peers_upgrade_required');
  }
  private profilePeersSupported(): boolean {
    return this.store.list(this.binding).body.devices.every(d => this.store.get(this.binding, "agent_profile_capable", d.id) === true);
  }
  /** Uses the same encrypted broadcast stream and per-endpoint opt-in as history. */
  refreshAgentProfile(): void {
    if (!this.services.agentProfile || !this.profilePeersSupported()) return;
    let profile: AgentProfile;
    try {
      profile = this.services.agentProfile();
      validateAgentProfile(profile);
    } catch (error) {
      // Refuse malformed engine metadata without blocking ordinary delivery.
      this.onError("agent_profile_invalid");
      return;
    }
    this.store.transaction(() => {
      const previous = this.store.get<AgentProfile>(this.binding, "agent_profile_last");
      if (previous && canonical(previous) !== canonical(profile)) {
        this.queue("agent_profile_v1_result", null, profile);
        this.profileEvent(profile);
      }
      if (!previous || canonical(previous) !== canonical(profile)) this.store.put(this.binding, "agent_profile_last", "current", profile);
    });
  }
  private profileEvent(profile: AgentProfile): void {
    this.#profileLog?.("agent_profile_ok");
    this.#profileLog?.(profile.capabilities.modelAccess ? "agent_profile_model_access_available" : "agent_profile_model_access_unavailable");
    this.#profileLog?.(profile.engine === "hermes" ? "agent_profile_engine_hermes" : "agent_profile_engine_openclaw");
    this.#profileLog?.(profile.state === "ready" ? "agent_profile_state_ready" : profile.state === "approval_required" ? "agent_profile_state_approval_required" : "agent_profile_state_unreachable");
  }
  projectPage(page: InternalEventPage): unknown {
    const { [eventPageMembers]: _members, ...body } = page;
    return { ...body, events: body.events.map(event => this.projectEvent(event)) };
  }
  async submitSeed(sender: string, scope: ScopedQuery, action: ConversationAction, _request: unknown): Promise<void> {
    await this.dispatch(sender, { kind: "app_v3", operation: "actions", request_id: hex(random(16)), scope: { deviceId: scope.deviceId, deviceGeneration: scope.deviceGeneration, capabilityRevision: scope.capabilityRevision }, body: action, preview: null });
  }
  private mediaOwner(actionId: string, scope: ScopedQuery): void {
    const row = this.store.get<any>(this.binding, "media_upload", actionId);
    if (!row || row.input.intent.deviceId !== scope.deviceId || row.input.intent.deviceGeneration !== scope.deviceGeneration) throw Error("forbidden");
  }
  private publicPlan(p: ReturnType<MembershipManager["plan"]>): unknown {
    const auto = this.services.pairing?.auto;
    const start = p.pair_id && auto?.isR7(p.pair_id) ? auto.groupForPair(p.pair_id).start : null;
    if (p.pair_id && auto?.isR7(p.pair_id) && !start) throw Error('unavailable');
    const result = { plan_id: p.plan_id, clientActionId: p.clientActionId, next_epoch: p.next_epoch, previous: p.previous, remove: p.remove, added: p.added, proposals: p.proposals, candidate_hash: p.candidate_hash, ...(start ? { add_auto_start: start } : {}), ...(p.pair_id && this.services.pairing?.code.has(p.pair_id) ? { plan_binding: this.store.get<any>(this.binding, "code_pair", p.pair_id).plan_binding } : {}) };
    if (start) checkPlanStartMember(start);
    return result;
  }
  private activateIdentity(): void { const fresh = loadIdentity(this.store, this.binding); this.self.encryption.fill(0); this.self.encryption = fresh.encryption; this.self.device = fresh.device; }
  private recoveryFrame(frame: any, budget: WorkBudget): void {
    try {
      const checks = frame.type === "recovery_exchange" && ["proposal", "commit"].includes(frame.exchange?.body?.kind) ? 2 : 1;
      if (!this.services.recovery || !budget.take(hex(random(16)), 0, checks, 0))
        throw Error("work_budget_exhausted");
      if (frame.type === "recovery") {
        exact(frame, ["type", "hint"]);
        this.services.recovery.hint(frame.hint);
      }
      else {
        exact(frame, ["type", "exchange"]);
        this.services.recovery.accept(frame.exchange);
        if (this.services.recovery.state.committed)
          this.activateIdentity();
      }
      this.onError("mailbox_recovery_ok");
    } catch (error) {
      this.onError("mailbox_recovery_failed");
      throw error;
    }
  }
  /** One poll is serialized across processes by a persisted lease. Every crypto attempt spends the shared budget. */
  poll(sender: string, profile: WorkBudgetProfile = "default"): Promise<boolean> { return this.mailboxOperation(() => this.pollMailbox(sender, profile)); }
  private async pollMailbox(sender: string, profile: WorkBudgetProfile): Promise<boolean> {
    const budget = new WorkBudget(this.store, this.binding, this.clock, profile), token = hex(random(16));
    const blocked = this.store.transaction(() => {
      const lease = this.loadLease();
      if (lease && lease.wait.remaining > 0) return "work_busy";
      if (!budget.take(token, 1, 0, 0)) return "work_budget_exhausted";
      this.store.put(this.binding, "work_lease", "current", { token, wait: savedWait(this.clock, 30000) });
      return null;
    });
    if (blocked) throw Error(blocked);
    const heartbeat=setInterval(()=>this.store.transaction(()=>{
      const lease=this.loadLease();
      if(lease?.token===token && lease.wait.remaining>0)this.store.put(this.binding,"work_lease","current",{token,wait:savedWait(this.clock,30000)});
    }),10000);heartbeat.unref();
    try {
      const list = this.store.list(this.binding);
      this.#fetchPending = true;
      await this.mailbox.send({ type: "fetch", epoch: list.body.epoch, sender, after: this.store.through(this.binding, list.body.epoch, sender), limit: 100 });
      const deadline = performance.now() + 15000;
      let frame = await this.nextFrame();
      for (;;) {
        // Stored is transport admission only. It never advances a stream or an action.
        if (!this.mailbox.publishReceipts && frame.type === "stored") {
          frame = await this.nextFrame(Math.max(0, deadline - performance.now()));
          continue;
        }
        if (frame?.type !== "recovery" && frame?.type !== "recovery_exchange") break;
        this.recoveryFrame(frame, budget);
        // Embedded transports can return recovery as the fetch reply. Hosted
        // WSS fetches return a batch, which must still be drained after a hint.
        if (!this.mailbox.publishReceipts) { budget.succeeded(); return false; }
        frame = await this.nextFrame(Math.max(0, deadline - performance.now()));
      }
      this.#fetchPending = false;
      exact(frame, ["type", "envelopes", "more"]);
      if (frame.type !== "batch" || !Array.isArray(frame.envelopes) || typeof frame.more!=="boolean" || frame.envelopes.length > 100 || C(frame).length > 1048576)
        throw Error("invalid_shape");
      let pending = frame.more;
      for (const envelope of frame.envelopes) {
        // A continuous batch can starve the heartbeat timer. Renew at the same
        // interval using the remaining monotonic time while we hold the lock.
        const live = this.store.transaction(() => {
          const lease = this.loadLease();
          if (lease?.token !== token || lease.wait.remaining <= 0) return false;
          if (lease.wait.remaining <= 30000 - 10000)
            this.store.put(this.binding, "work_lease", "current", { token, wait: savedWait(this.clock, 30000) });
          return true;
        });
        if (!live) throw Error("work_lease_expired");
        if (!budget.take(hex(random(16)), 0, 1, 1)) { pending = true; break; }
        await this.receive(envelope);
      }
      budget.succeeded();
      // Return to the runtime before maintenance: it must dispatch the batch
      // and publish its replies before waiting for an erase receipt at flush end.
      return pending;
    }
    catch (error) {
      budget.failed();
      throw error;
    }
    finally {
      this.#fetchPending = false;
      clearInterval(heartbeat);
      this.store.transaction(() => {
        const lease = this.store.get<any>(this.binding, "work_lease");
        if (lease?.token === token)
          this.store.remove(this.binding, "work_lease", "current");
      });
    }
  }
  /** Read-only scheduling hint. Admission remains exclusively in WorkBudget.take. */
  workRetryDelay(profile: WorkBudgetProfile = "default"): number {
    const delay = new WorkBudget(this.store, this.binding, this.clock, profile).delay();
    const lease = this.loadLease();
    return Math.max(delay, lease?.wait.remaining ?? 0);
  }
  private loadLease(): { token: string; wait: SavedWait } | null {
    const lease = this.store.get<{ token: string; wait?: SavedWait }>(this.binding, "work_lease");
    if (!lease) return null;
    const rebased = { token: lease.token, wait: rebaseWait(lease.wait, this.clock, 30000, 30000) };
    this.store.put(this.binding, "work_lease", "current", rebased);
    return rebased;
  }
  private async nextFrame(within = 15000, timeoutCode = "mailbox_timeout_unknown"):Promise<any> {
    let timer:ReturnType<typeof setTimeout>|undefined;
    try {
      const read = () => Promise.race([this.receiveFrame(), new Promise((_, reject) => { timer = setTimeout(() => reject(Error(timeoutCode)), within); })]);
      return await read();
    }
    catch(error){await this.mailbox.close();throw error;}
    finally{if(timer)clearTimeout(timer);}
  }
  /** Stop maintenance before a runtime joins its pump or drains ordinary work. */
  cancelMaintenance(): void { this.#eraseStopped = true; this.#eraseLifetime?.abort(); }
  async close(): Promise<void> { this.#closed = true; this.cancelMaintenance(); this.#codeReady = false; this.#codeUnsubscribe?.(); await this.mailbox.close(); await this.#mailboxSerial; await this.#serial; await this.#eraseTask; }
}
