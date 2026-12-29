// SPDX-License-Identifier: MIT
export type CloudPlanEnforcement = "off" | "shadow" | "on";
declare global {
  interface Env { FAILURE_ALERT_DISPATCH_SECRET?: string; LEDGER_WITNESS_SIGNING_KEY?: string }
}

export interface EnrollmentIssueInput {
  serviceGrant?: import("./grants/service-grant").ServiceGrant | null;
  accountId: string;
  accountGeneration: string;
  reservationId: string;
  tokenDoId: string;
  tokenGeneration: string;
  expiresInSeconds: number;
}

export interface EnrollmentIssueResult {
  enrollmentToken: string;
  expiresAt: number;
}

export interface EnrollmentResult {
  secret: string;
  deliveryKey: string;
  tenant: string;
  gatewayId: string;
}

export interface GatewayAccess {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
}

export interface GatewayInitialization extends EnrollmentResult {
  serviceGrant?: import("./grants/service-grant").ServiceGrant | null;
  accountId: string;
  accountGeneration: string;
  gatewayGeneration: string;
  activationId: string;
  ownerId: string;
}

export interface Channel {
  gatewayId: string;
  channelId: string;
  displayName: string;
  archived: boolean;
  home: boolean;
  createdAt: number;
}

export interface LinkedChannel extends Channel {
  parentChannelId: string | null;
}

export interface ChannelTopology {
  protocolVersion: 2;
  deviceGeneration: string;
  capabilityRevision: number;
  channels: LinkedChannel[];
}

export interface SubmitUserMessageInput extends GatewayAccess {
  deviceId?: string;
  deviceGeneration?: string;
  capabilityRevision?: number;
  acceptedCapabilities?: import("./app-protocol").AppProtocolCapability[];
  channelId: string;
  clientMessageId: string;
  text: string;
}

export interface SubmitUserMessageResult {
  gatewayId: string;
  channelId: string;
  messageId: string;
  bufferId: string;
  eventId: string;
  sequence: number;
}

export interface SubmitUserReplyInput extends SubmitUserMessageInput {
  replyToMessageId: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: import("./app-protocol").AppProtocolCapability[];
}

export type AppEventType = "message_created" | "message_edited";
export type AppEventDirection = "app_to_hermes" | "hermes_to_app";

export interface AppEvent {
  eventId: string;
  sequence: number;
  createdAt: number;
  type: AppEventType;
  direction: AppEventDirection;
  gatewayId: string;
  channelId: string;
  messageId: string;
  content: string;
}

export type RichTextFormat = "plain" | "markdown";

export interface HermesReaction {
  actor: "hermes";
  emoji: string;
}

export interface AppEventMetadataV1 {
  version: 1;
  contentKind: "text";
  textFormat: "plain";
}

export interface AppEventMetadataV2 {
  version: 2;
  contentKind: "text";
  textFormat: RichTextFormat;
  replyToMessageId?: string | null;
  reactions?: readonly HermesReaction[];
}

export interface AppEventMediaMetadataV3 {
  version: 3;
  contentKind: "media";
  textFormat: "plain";
  media: import("./app-event-projector").StoredMediaRefV1;
  recipient: {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevisionAtEvent: number;
    responsibility: "fallback_only" | "media_required";
  };
  replyToMessageId?: string | null;
  reactions?: readonly HermesReaction[];
}

export type AppEventMetadata = AppEventMetadataV1 | AppEventMetadataV2 |
  AppEventMediaMetadataV3 | {
  version: 2;
  contentKind: "prompt";
  textFormat: "plain";
  prompt: import("./prompt-protocol").PromptSnapshot;
};

export interface AppEventV2 extends AppEvent {
  metadata: AppEventMetadata;
}

export interface EventPage {
  events: AppEvent[];
  nextCursor: number;
}

interface EventPageV2Base {
  protocolVersion: 2;
  deviceGeneration: string;
  nextCursor: number;
}

export type EventPageV2 =
  | (EventPageV2Base & {
      kind: "events";
      events: [AppEventV2, ...AppEventV2[]];
    })
  | (EventPageV2Base & {
      kind: "empty";
      events: [];
    })
  | (EventPageV2Base & {
      kind: "gap";
      events: [];
      gap: {
        fromExclusive: number;
        throughCursor: number;
        reason: "history_unavailable";
        missed?: Array<{ channelId: string; messageCount: number }>;
      };
    });

/** Internal RPC result: absence is authoritative, transport failures still throw. */
export type GatewayListStatus =
  | { kind: "available"; status: GatewayStatus }
  | { kind: "gone"; reason: "not_found" | "tombstoned" };

export interface GatewayStatus {
  gatewayId: string;
  state: "active" | "deleted";
  connected: boolean;
  createdAt: number;
  channelCount: number;
  deviceCount: number;
  queuedMessageCount: number;
  undeliveredEventCount: number;
  undeliveredBytes: number;
  activeDispatchCount: number;
  activeDispatchBytes: number;
  retainedEventCount: number;
  retainedReceiptCount: number;
  retainedBytes: number;
}

export interface DataKeyVersionUsage {
  keyVersion: number;
  rowCount: number;
}

export interface DataKeyPurposeUsage {
  purpose:
    | "content"
    | "media_object"
    | "media_metadata"
    | "media_action_fingerprint";
  keyVersion: number;
  recordCount: number;
  byteCount: number;
}

export interface PushDispatchRecord {
  sequence: number;
  payload: import("./push").WakePayload;
}
