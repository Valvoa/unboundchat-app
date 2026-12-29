// SPDX-License-Identifier: MIT
import type { PhoneAppTransport } from "../mcp/transport";
import type { AckRequest, AckResult, CapabilityProfile, CapabilityProfileRequest, ConversationAction, ConversationDescriptor, ConversationListPage, DeleteConversationRequest, DeviceRegistration, DurableEvent, EventPage, MediaActionStatus, PatchConversationRequest, ScopedQuery, } from "../../../relay/src/conversation-protocol";
import type { NotifyClass } from "../../../relay/src/notify-classifier";
import type { ReviewedPrompt } from "../e2e/contracts";
import type { MediaManifest } from "../e2e/wire";
import type { MultipartMember } from "./multipart";

export const eventPageMembers = Symbol("eventPageMembers");
export type InternalEventPage = EventPage & {
  [eventPageMembers]?: (MultipartMember | null)[];
};

/** Plaintext exists only on this port. The mailbox transport will encrypt it.
 * App v3 event key sets stay frozen; notification hints live outside the event.
 */
export interface OutboundDelivery {
  readonly event: DurableEvent;
  readonly notify_class: NotifyClass;
  readonly preview: string | null;
  readonly multipart?: MultipartMember;
  readonly displayText: string;
  readonly cron: {
    readonly jobId: string | null;
  } | null;
}
export interface AcceptedAction {
  readonly status: number;
  readonly value: unknown;
}
export interface SecureAcceptance {
  readonly operation: unknown;
  readonly beforeAccept: () => void;
  readonly onQueued?: (bufferId: string) => void;
  readonly commit?: (accept: () => AcceptedAction) => AcceptedAction;
}
export interface AppPort {
  discardRecovery?(id: string, scope: ScopedQuery, conversation: string, key: string, authorize: () => void): Promise<string>;
  retireDevice?(gatewayId: string, deviceId: string): void;
  adoptMedia?(gatewayId: string, scope: ScopedQuery, actionId: string, intent: any, manifest: MediaManifest, bytes: Uint8Array): string;
  register(gatewayId: string, deviceId: string): DeviceRegistration;
  profile(gatewayId: string, deviceId: string, generation: string, request?: CapabilityProfileRequest): CapabilityProfile;
  authorize(gatewayId: string, scope: ScopedQuery): void;
  conversations(gatewayId: string, scope: ScopedQuery, after: number, limit: number, topology?: number): ConversationListPage;
  mutate(gatewayId: string, scope: ScopedQuery, conversationId: string, request: PatchConversationRequest | DeleteConversationRequest, remove: boolean): ConversationDescriptor | Promise<ConversationDescriptor>;
  submit(gatewayId: string, scope: ScopedQuery, action: ConversationAction): Promise<AcceptedAction>;
  submitSecure?(gatewayId: string, scope: ScopedQuery, action: ConversationAction, acceptance: SecureAcceptance): Promise<AcceptedAction>;
  events(gatewayId: string, scope: ScopedQuery, after: number, limit: number): InternalEventPage;
  ack(gatewayId: string, scope: ScopedQuery, request: AckRequest): AckResult;
  ackSecure?(gatewayId: string, scope: ScopedQuery, request: AckRequest): AckResult;
  upload(gatewayId: string, scope: ScopedQuery, request: Request): Promise<{
    first: boolean;
    value: MediaActionStatus;
  }>;
  download(gatewayId: string, scope: ScopedQuery, mediaId: string, address: {
    eventId: string;
    channelId: string;
    conversationId: string;
  }): Response;
  mediaStatus(gatewayId: string, scope: ScopedQuery, actionId: string): MediaActionStatus;
}
export interface AppTransport extends Partial<PhoneAppTransport> {
  /** Local opt-in for transports that seal app_v3 previews. */
  readonly supportsMultipartPreview?: boolean;
  secureLedger?(gatewayId: string): import("../e2e/ledger").ActionLedger | undefined;
  outboundMedia?(gatewayId: string, mediaId: string): import("../../../relay/src/conversation-protocol").MediaDescriptor;
  reviewPrompt?(review: ReviewedPrompt): string;
  dispatchSecure?(gatewayId: string, bufferId: string, send: () => void): Promise<boolean>;
  acknowledgeSecure?(gatewayId: string, bufferId: string): Promise<void>;
  pairingStatus?(gatewayId: string): { active?: boolean; state: string; devices: string[]; mailboxUrl?: string; witness: string };
  /** Current authenticated stock socket, never a persisted last-seen guess. */
  hermesConnection?(gatewayId: string, connected: boolean): void;
  attach(port: AppPort): void;
  /** Called after the event transaction commits. Paging is the durable source. */
  publish(delivery: OutboundDelivery): void;
  transient(gatewayId: string, event: unknown): void;
  /** Only the development adapter owns local HTTP routes. */
  fetch?(request: Request): Promise<Response | undefined>;
  close(): Promise<void>;
}
