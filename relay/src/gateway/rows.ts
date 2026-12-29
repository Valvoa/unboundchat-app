// SPDX-License-Identifier: MIT
import {
  type OperationIdentity,
} from "../operation-control";
import {
  type HermesRootRoutingMode,
  type HermesChannelSourceRoute,
} from "../hermes-channel-routing";
import {
  type StoredInboundPayloadV1,
  type StoredPromptPayloadV1,
  type StoredRichSnapshotV1,
  type StoredTextPayloadV1,
} from "../app-event-projector";
import {
  type MediaActionState,
  type MediaUploadIntent,
  type MediaSendIntent,
  type MediaActionStatus,
  type ParsedAppMediaHeaders,
} from "../private-media";
import {
  type AppProtocolCapability,
} from "../app-protocol";
import {
  type GatewayAccess,
  type Channel,
  type RichTextFormat,
  type GatewayInitialization,
} from "../types";
import {
  type ApnsEnvironment,
} from "../apns";
import {
  FcmClient,
} from "../fcm";
import {
  type HermesDescriptorProfile,
  MAX_MESSAGE_LENGTH,
} from "../protocol";
import {
  type UiBlocksLevel,
} from "../ui-block-capabilities";
import {
  type TerminalGatewayProof,
} from "../terminal-account-purge";
import {
  type ContentIdentity,
  type EncryptedContent,
  type TaggedFingerprint,
  type FingerprintPurpose,
  type OperationalIdentity,
} from "../crypto";
import {
  type PromptState,
  type OwnerEvidence,
} from "../prompt-protocol";
import {
  type DeviceCapabilityProfile,
  validateCapabilityRevision,
  parseStoredOptionalCapabilities,
} from "../app-capability-profile";


export interface MetaRow extends Record<string, SqlStorageValue> {
  account_id: string;
  account_generation: string;
  gateway_id: string;
  gateway_generation: string;
  activation_id: string;
  credential_nonce: ArrayBuffer;
  credential_ciphertext: ArrayBuffer;
  credential_revision: number;
  credential_format_version: 1 | 2;
  credential_key_version: number;
  first_device_registered: number;
  state: "PREPARED" | "ACTIVE" | "TOMBSTONED";
  revision: number;
  created_at: number;
  hermes_socket_nonce: string;
}

export type MediaInventoryLifecycle = Pick<
  MetaRow,
  | "account_id"
  | "account_generation"
  | "gateway_id"
  | "gateway_generation"
  | "revision"
>;

export interface MediaPhysicalInventory {
  unreferenced_count: number;
  unreferenced_bytes: number;
  referenced_count: number;
  referenced_bytes: number;
}

export type GatewayOperationIdentity = Extract<
  OperationIdentity,
  { gatewayId: string }
> & { kind: "gateway" };

export interface ChannelRow extends Record<string, SqlStorageValue> {
  channel_id: string;
  display_name: string;
  ordinal: number;
  archived: number;
  home: number;
  created_at: number;
  revision: number;
  parent_channel_id: string | null;
  connector_initial_name: string | null;
  connector_title_owned: number;
  root_routing_mode: HermesRootRoutingMode;
  conversation_root_channel_id: string | null;
  conversation_thread_id: string | null;
  conversation_legacy_channel_id: string | null;
}

export interface ChannelAuthority {
  channel: ChannelRow;
  parent: ChannelRow | null;
  route: HermesChannelSourceRoute;
  provisional?: boolean;
  transportOnly?: boolean;
}

export interface MessageRow extends Record<string, SqlStorageValue> {
  channel_id: string;
  message_id: string;
  direction: "user" | "hermes";
  content_hash: string;
  fingerprint_key_version: number;
  aad_version: number;
  key_version: number | null;
  nonce: ArrayBuffer | null;
  ciphertext: ArrayBuffer | null;
  expires_at: number;
  created_at: number;
  revision: number;
}

export interface QueueRow extends Record<string, SqlStorageValue> {
  buffer_id: string;
  channel_id: string;
  client_message_id: string;
  display_name: string;
  aad_version: number;
  direction: "app_to_hermes";
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
  expires_at: number;
  created_at: number;
  revision: number;
  channel_revision: number;
}

export interface QueueMetadataRow extends Record<string, SqlStorageValue> {
  buffer_id: string;
  channel_id: string;
  client_message_id: string;
  aad_version: number;
  direction: "app_to_hermes";
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
  expires_at: number;
  created_at: number;
  revision: number;
}

export interface QueueHead {
  buffer_id: string;
  channel_id: string;
  client_message_id: string;
  display_name: string;
  aad_version: number;
  direction: "app_to_hermes";
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
  expires_at: number;
  created_at: number;
  revision: number;
  channel_revision: number;
  payload: StoredInboundPayloadV1;
}

export interface EventRow extends Record<string, SqlStorageValue> {
  sequence: number;
  created_at: number;
  event_id: string;
  event_type: string;
  channel_id: string;
  message_id: string;
  direction: "app_to_hermes" | "hermes_to_app";
  aad_version: number;
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
  expires_at: number;
  snapshot_count: number;
  revision: number;
}

export interface EventRecipientRow extends Record<string, SqlStorageValue> {
  event_sequence: number;
  device_id: string;
  acknowledged: number;
  device_generation: string;
  capability_revision_at_event: number;
  responsibility: "fallback_only" | "media_required";
  disposition: "saved" | "failed" | "expired" | "revoked" | null;
  media_id: string | null;
  disposition_size: number | null;
  disposition_sha256: string | null;
  disposition_reason: string | null;
}

export interface MediaActionRow extends Record<string, SqlStorageValue> {
  media_action_id: string;
  media_id: string | null;
  intent_fingerprint: string | null;
  fingerprint_key_version: number;
  state: MediaActionState;
  aad_version: number | null;
  key_version: number | null;
  nonce: ArrayBuffer | null;
  ciphertext: ArrayBuffer | null;
  device_id: string;
  device_generation: string;
  submission_event_sequence: number | null;
  created_at: number;
  expires_at: number;
  revision: number;
}

export interface MediaActionMetadata {
  uploadIntent: MediaUploadIntent | null;
  sendIntent: MediaSendIntent | null;
  verifiedSha256: string | null;
  acceptedResult: MediaActionStatus["acceptedResult"];
}

export interface MediaObjectRow extends Record<string, SqlStorageValue> {
  media_id: string;
  media_action_id: string;
  r2_key: string;
  state:
    | "PREPARING"
    | "READY_UNREFERENCED"
    | "READY_REFERENCED"
    | "DELETE_PENDING"
    | "FENCED";
  direction: "app_to_hermes" | "hermes_to_app";
  plaintext_size: number;
  encoded_size: number;
  physical_attempt_id: string;
  envelope_key_version: number;
  r2_etag: string | null;
  created_at: number;
  expires_at: number;
  revision: number;
}

export interface AppMediaDownloadAuthority {
  protocolVersion?: 3;
  channelId?: string;
  conversationId?: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: readonly AppProtocolCapability[];
  eventId: string;
}

export interface MediaWriteRow extends Record<string, SqlStorageValue> {
  write_id: string;
  media_id: string;
  r2_key: string;
  write_kind:
    | "INITIAL_MARKER"
    | "PAYLOAD"
    | "TERMINAL_MARKER"
    | "ROTATION_PAYLOAD"
    | "HEAD"
    | "DELETE";
  state:
    | "PREPARED"
    | "IN_PROGRESS"
    | "SETTLED"
    | "WRITE_UNKNOWN"
    | "CONDITION_FAILED";
  condition_etag: string | null;
  result_etag: string | null;
  result_size: number | null;
  writer_may_exist: number;
  qualification_id: string;
  lifecycle_revision: number;
  object_revision: number;
  created_at: number;
  settled_at: number | null;
}

export interface AppMediaUploadInput extends GatewayAccess {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: readonly AppProtocolCapability[];
  media: ParsedAppMediaHeaders;
  body: ReadableStream<Uint8Array> | null;
}

export interface MediaDispositionInput {
  eventId: string;
  mediaId: string;
  disposition: "saved" | "failed";
  size?: number;
  sha256?: string;
  reason?: string;
}

export type EventPageV2Selection =
  | { kind: "events"; rows: EventRow[] }
  | { kind: "empty" }
  | { kind: "gap"; throughCursor: number };

export interface DevicePushRegistrationRow extends Record<string, SqlStorageValue> {
  device_id: string;
  provider: "fcm" | "apns" | "unifiedpush";
  token_nonce: ArrayBuffer;
  token_ciphertext: ArrayBuffer;
  token_revision: number;
  token_format_version: 1 | 2;
  token_key_version: number;
  registered_at: number | null;
}

export interface DeviceRow extends Record<string, SqlStorageValue> {
  device_id: string;
  created_at: number;
  expires_at: number;
  revoked_at: number | null;
  last_ack_cursor: number;
  revision: number;
  push_revision: number;
  device_generation: string;
  app_socket_nonce: string;
  rich_app_socket_nonce: string;
  capability_revision: number;
  capability_names: string;
  media_ack_replay_json: string | null;
  media_ack_fingerprint_key_version: number;
  media_ack_replay_expires_at: number;
}

export interface MediaAckReplayReceiptV1 {
  formatVersion: 1;
  deviceGeneration: string;
  originalAdmittedRevision: number;
  beforeCursor: number;
  throughCursor: number;
  commitTime: number;
  intentDigest: string;
  eventEvidenceDigest: string;
  responseDispositions: Array<{
    eventId: string;
    mediaId: string;
    disposition: "saved" | "failed";
  }>;
}

export interface MediaAckResponse {
  throughCursor: number;
  deviceGeneration?: string;
  mediaDispositions?: MediaAckReplayReceiptV1["responseDispositions"];
}

export interface DevicePushPayload {
  provider: "fcm" | "apns" | "unifiedpush";
  token: string;
  environment?: ApnsEnvironment;
  topic?: string;
}

export interface PushDeliveryRow extends Record<string, SqlStorageValue> {
  event_sequence: number;
  device_id: string;
  attempt_count: number;
  next_attempt_at: number;
  expires_at: number;
  target_revision: number;
  lease_id: string | null;
  lease_until: number;
}

export interface PushProviderAdmissionRow extends Record<string, SqlStorageValue> {
  provider: "fcm" | "apns" | "unifiedpush";
  not_before: number;
  failure_count: number;
  revision: number;
}

export interface FcmCredentialSnapshot {
  readonly revision: unknown;
  readonly source: unknown;
  readonly androidPackageName: unknown;
}

export interface GatewayFcmClient {
  readonly snapshot: FcmCredentialSnapshot;
  readonly client: FcmClient;
  invalidated: boolean;
}

export interface PushAttemptSnapshot {
  deviceGeneration: string;
  deviceRevision: number;
  capabilityRevision: number;
  pushRevision: number;
  deliveryExpiresAt: number;
  targetRevision: number;
  registration: DevicePushRegistrationRow;
  event: EventRow;
}

export interface SocketAttachment {
  role: "hermes" | "app";
  authenticated?: boolean;
  ready?: boolean;
  bufferedOnly?: boolean;
  activeBufferId?: string;
  deviceId?: string;
  deviceGeneration?: string;
  capabilityRevision?: number;
  acceptedCapabilities?: AppProtocolCapability[];
  appProtocol?: "base" | "rich";
  appProtocolVersion?: 3;
  descriptorProfile?: HermesDescriptorProfile;
  uiBlocksLevel?: UiBlocksLevel;
  promptOwnerNonce?: string;
  accountId?: string;
  accountGeneration?: string;
  gatewayId?: string;
  gatewayGeneration?: string;
  connectionNonce: string;
}


export interface GatewayTombstone {
  state: "TOMBSTONED";
  gatewayId: string;
  gatewayGeneration: string;
  accountId: string | null;
  accountGeneration: string | null;
  operationId: string | null;
  terminalProof: TerminalGatewayProof | null;
}

export interface GatewayCredentials {
  secret: string;
  deliveryKey: string;
  tenant: string;
  ownerId: string;
}

/** Why operational key retirement had nothing it could act on. Closed, and
 * carries no identity beyond the echoed request. */
export type OperationalRetirementRefusal =
  | "schema_unsupported"
  | "writer_key_unusable"
  | "gateway_absent"
  | "gateway_not_active";

export type StoredContentIdentity = Omit<
  ContentIdentity,
  "accountId" | "accountGeneration" | "gatewayId" | "gatewayGeneration"
>;

export type CryptoBarrierPoint =
  | "submit"
  | "create"
  | "edit"
  | "reaction"
  | "decrypt"
  | "credential"
  | "device_push"
  | "device_register"
  | "read_page"
  | "socket_replace"
  | "prompt_fingerprint"
  | "prompt_create"
  | "prompt_answer"
  | "prompt_edit"
  | "prompt_ack"
  | "stop_prepare"
  | "stop_reserved"
  | "stop_sent"
  | "thread_create"
  | "thread_create_result"
  | "thread_rename"
  | "channel_delete_result"
  | "inbound_ack"
  | "media_upload_fingerprint"
  | "media_ack_intent"
  | "media_ack_decrypt"
  | "media_send_replay";

export type OutboundFaultPoint =
  | "after_request_reservation"
  | "during_business_commit"
  | "after_business_commit"
  | "stop_send" | "stop_after_send";

export interface PromptRow extends Record<string, SqlStorageValue> {
  prompt_id: string;
  channel_id: string;
  prompt_message_id: string;
  action_fingerprint_hash: string;
  fingerprint_key_version: number;
  prompt_kind: "approval" | "clarify";
  owner_nonce: string;
  owner_connection_nonce: string;
  state: PromptState;
  owner_evidence: OwnerEvidence;
  selected_option_id: string | null;
  aad_version: number;
  key_version: number | null;
  nonce: ArrayBuffer | null;
  ciphertext: ArrayBuffer | null;
  snapshot_created_at: number;
  snapshot_expires_at: number;
  snapshot_revision: number;
  created_at: number;
  expires_at: number;
  revision: number;
}
export interface AnswerRow extends Record<string, SqlStorageValue> {
  answer_id: string;
  prompt_id: string;
  channel_id: string;
  prompt_message_id: string;
  option_id: string;
  fingerprint_hash: string;
  fingerprint_key_version: number;
  device_id: string;
  device_generation: string;
  capability_revision: number;
  control_message_id: string;
  buffer_id: string;
  delivery_connection_nonces_json: string;
  acked_connection_nonce: string | null;
  state: "submitted" | "acknowledged" | "outcome_unknown";
  result_json: string;
  created_at: number;
  expires_at: number;
  revision: number;
}
export interface ControlRow extends Record<string, SqlStorageValue> {
  client_action_id: string;
  fingerprint_hash: string;
  fingerprint_key_version: number;
  channel_id: string;
  device_id: string;
  device_generation: string;
  capability_revision: number;
  control_message_id: string;
  hermes_connection_nonce: string;
  state: "reserved" | "requested";
  result_json: string | null;
  created_at: number;
  expires_at: number;
}
export interface PromptEdit {
  row: PromptRow;
  message: MessageRow;
  channel: ChannelRow;
  authority: ChannelAuthority;
  payload: StoredPromptPayloadV1;
  eventId: string;
  now: number;
  expiresAt: number;
  messageCopy: EncryptedContent;
  eventCopy: EncryptedContent;
  allowArchived: boolean;
}

export interface ArchivePromptClosure {
  row: PromptRow;
  edit: PromptEdit | null;
}

export interface ChannelPatchCommit {
  channel: Channel;
  eventSequences: number[];
}

export interface CryptoBarrier {
  point: CryptoBarrierPoint;
  target?: Pick<StoredContentIdentity, "kind" | "recordId">;
  claimed: boolean;
  entered: Promise<void>;
  release: Promise<void>;
  markEntered: () => void;
  releaseNow: () => void;
}

export interface OutboundRequestRow extends Record<string, SqlStorageValue> {
  channel_id: string | null;
  fingerprint_hash: string;
  fingerprint_key_version: number;
  result_json: string;
  expires_at: number;
}

export interface ReactionResolution {
  familyId: string;
  messageId: string;
  channelId: string;
}

interface PreparedOutboundBase {
  chatId: string | null;
  channel: ChannelRow | null;
  authority: ChannelAuthority | null;
  reactionResolution?: ReactionResolution;
}

export type PreparedOutbound =
  | (PreparedOutboundBase & {
    kind: "result";
    result: unknown;
    liveEvent?: unknown;
  })
  | (PreparedOutboundBase & {
    kind: "message_match";
    chatId: string;
    channel: ChannelRow;
    message: MessageRow;
    result: unknown;
  })
  | (PreparedOutboundBase & {
    kind: "create";
    chatId: string;
    channel: ChannelRow;
    messageId: string;
    contentHash: TaggedFingerprint;
    messageCopy: EncryptedContent;
    eventCopy: EncryptedContent;
    eventId: string;
    createdAt: number;
    expiresAt: number;
    jobId?: string;
  })
  | (PreparedOutboundBase & {
    kind: "create_media";
    chatId: string;
    channel: ChannelRow;
    messageId: string;
    mediaId: string;
    mediaObjectRevision: number;
    mediaAction: MediaActionRow;
    mediaActionCopy: EncryptedContent;
    contentHash: TaggedFingerprint;
    messageCopy: EncryptedContent;
    eventCopy: EncryptedContent;
    eventId: string;
    createdAt: number;
    expiresAt: number;
  })
  | (PreparedOutboundBase & {
    kind: "edit";
    chatId: string;
    channel: ChannelRow;
    message: MessageRow;
    messageId: string;
    contentHash: TaggedFingerprint;
    messageCopy: EncryptedContent;
    eventCopy: EncryptedContent;
    eventId: string;
    createdAt: number;
    messageExpiresAt: number;
    eventExpiresAt: number;
    result: unknown;
    direction: "user" | "hermes";
  });

export interface CommittedOutbound {
  admissionRefused?: true;
  result: unknown;
  stored: boolean;
  businessCommitted: boolean;
  eventSequence?: number;
  liveEvent?: unknown;
}

export interface FingerprintPreparation {
  readonly writerVersion: number | Error;
  sideEffects: boolean;
  readonly requested: Map<string, Set<number>>;
  readonly comparisons: Map<string, TaggedFingerprint>;
  readonly inputs: WeakMap<
    TaggedFingerprint,
    { meta: MetaRow; purpose: FingerprintPurpose; value: string; key: string }
  >;
}

export function channelFromRow(
  gatewayId: string,
  row: ChannelRow,
  effectivelyArchived = row.archived !== 0,
): Channel {
  return {
    gatewayId,
    channelId: row.channel_id,
    displayName: row.display_name,
    archived: effectivelyArchived,
    home: row.home !== 0,
    createdAt: row.created_at,
  };
}

export function messageContentIdentity(row: MessageRow): StoredContentIdentity {
  return {
    kind: "message",
    recordId: `${row.channel_id}:${row.message_id}`,
    direction: row.direction === "user" ? "app_to_hermes" : "hermes_to_app",
    channelId: row.channel_id,
    messageId: row.message_id,
    eventType: "message_content",
    createdAt: row.created_at,
    expiresAt: row.expires_at,
    revision: row.revision,
  };
}

export function richPayload(
  fallbackText: string,
  textFormat: RichTextFormat,
  available: Pick<StoredRichSnapshotV1, "replyToMessageId" | "reactions">,
): StoredTextPayloadV1 {
  return {
    storageVersion: 1,
    fallbackText,
    rich: { textFormat, ...available },
  };
}

export function inboundPayload(
  fallbackText: string,
  rich: NonNullable<StoredInboundPayloadV1["rich"]> | null,
): StoredInboundPayloadV1 {
  return { storageVersion: 1, fallbackText, rich };
}

export interface ValidatedMediaDisposition {
  eventId: string;
  eventSequence: number;
  mediaId: string;
  disposition: "saved" | "failed";
  size?: number;
  sha256?: string;
}

export function replySnapshot(value: string): string {
  const characters = Array.from(value);
  return characters.length <= MAX_MESSAGE_LENGTH
    ? value
    : `${characters.slice(0, MAX_MESSAGE_LENGTH - 1).join("")}…`;
}

export function sourceTextFormat(
  connection?: SocketAttachment,
): RichTextFormat {
  return connection?.descriptorProfile === "rich" ||
      connection?.descriptorProfile === "controls" ||
      connection?.descriptorProfile === "linked"
    ? "markdown"
    : "plain";
}

export function capabilityProfileFromDevice(
  device: DeviceRow,
): DeviceCapabilityProfile {
  return {
    deviceId: device.device_id,
    deviceGeneration: device.device_generation,
    capabilityRevision: validateCapabilityRevision(device.capability_revision),
    capabilities: parseStoredOptionalCapabilities(device.capability_names),
  };
}

export function gatewayOperationalIdentity(
  input: GatewayInitialization | MetaRow,
  revision: number,
): OperationalIdentity {
  const stored = typeof Reflect.get(input, "account_id") === "string";
  return {
    purpose: "active_gateway",
    accountId: stored
      ? Reflect.get(input, "account_id") as string
      : (input as GatewayInitialization).accountId,
    accountGeneration: stored
      ? Reflect.get(input, "account_generation") as string
      : (input as GatewayInitialization).accountGeneration,
    objectId: stored
      ? Reflect.get(input, "gateway_id") as string
      : (input as GatewayInitialization).gatewayId,
    generation: stored
      ? Reflect.get(input, "gateway_generation") as string
      : (input as GatewayInitialization).gatewayGeneration,
    revision,
  };
}

export function devicePushOperationalIdentity(
  meta: MetaRow,
  deviceId: string,
  deviceGeneration: string,
  revision: number,
): OperationalIdentity {
  return {
    purpose: "device_push",
    accountId: meta.account_id,
    accountGeneration: meta.account_generation,
    objectId: `${meta.gateway_id}:${deviceId}`,
    generation: `${meta.gateway_generation}:${deviceGeneration}`,
    revision,
  };
}

export function encryptedStoredBytes(row: {
  nonce: ArrayBuffer | null;
  ciphertext: ArrayBuffer | null;
}): number {
  return (row.nonce?.byteLength ?? 0) + (row.ciphertext?.byteLength ?? 0);
}

export function sameEventMetadata(left: EventRow, right: EventRow): boolean {
  return left.sequence === right.sequence &&
    left.created_at === right.created_at &&
    left.event_id === right.event_id &&
    left.event_type === right.event_type &&
    left.channel_id === right.channel_id &&
    left.message_id === right.message_id &&
    left.direction === right.direction &&
    left.aad_version === right.aad_version &&
    left.key_version === right.key_version &&
    left.expires_at === right.expires_at &&
    left.revision === right.revision &&
    buffersEqual(left.nonce, right.nonce) &&
    buffersEqual(left.ciphertext, right.ciphertext);
}

export function samePushRegistration(
  left: DevicePushRegistrationRow,
  right: DevicePushRegistrationRow,
): boolean {
  return left.device_id === right.device_id &&
    left.provider === right.provider &&
    left.token_revision === right.token_revision &&
    left.token_format_version === right.token_format_version &&
    left.token_key_version === right.token_key_version &&
    left.registered_at === right.registered_at &&
    buffersEqual(left.token_nonce, right.token_nonce) &&
    buffersEqual(left.token_ciphertext, right.token_ciphertext);
}

export function sameMessageMetadata(left: MessageRow, right: MessageRow): boolean {
  return left.channel_id === right.channel_id &&
    left.message_id === right.message_id &&
    left.direction === right.direction &&
    left.content_hash === right.content_hash &&
    left.fingerprint_key_version === right.fingerprint_key_version &&
    left.aad_version === right.aad_version &&
    left.key_version === right.key_version &&
    left.expires_at === right.expires_at &&
    left.created_at === right.created_at &&
    left.revision === right.revision &&
    nullableBuffersEqual(left.nonce, right.nonce) &&
    nullableBuffersEqual(left.ciphertext, right.ciphertext);
}

export function sameChannelMetadata(left: ChannelRow, right: ChannelRow): boolean {
  return left.channel_id === right.channel_id &&
    left.display_name === right.display_name &&
    left.ordinal === right.ordinal &&
    left.archived === right.archived &&
    left.home === right.home &&
    left.created_at === right.created_at &&
    left.revision === right.revision &&
    left.parent_channel_id === right.parent_channel_id &&
    left.connector_initial_name === right.connector_initial_name &&
    left.connector_title_owned === right.connector_title_owned &&
    left.root_routing_mode === right.root_routing_mode;
}

export function sameQueueMetadata(
  left: QueueMetadataRow,
  right: QueueMetadataRow | QueueHead,
): boolean {
  return left.buffer_id === right.buffer_id &&
    left.channel_id === right.channel_id &&
    left.client_message_id === right.client_message_id &&
    left.direction === right.direction &&
    left.aad_version === right.aad_version &&
    left.key_version === right.key_version &&
    left.created_at === right.created_at &&
    left.expires_at === right.expires_at &&
    left.revision === right.revision &&
    buffersEqual(left.nonce, right.nonce) &&
    buffersEqual(left.ciphertext, right.ciphertext);
}

export function buffersEqual(left: ArrayBuffer, right: ArrayBuffer): boolean {
  if (left.byteLength !== right.byteLength) return false;
  const leftBytes = new Uint8Array(left);
  const rightBytes = new Uint8Array(right);
  for (let index = 0; index < leftBytes.length; index += 1) {
    if (leftBytes[index] !== rightBytes[index]) return false;
  }
  return true;
}

export function nullableBuffersEqual(
  left: ArrayBuffer | null,
  right: ArrayBuffer | null,
): boolean {
  return left === null || right === null ? left === right : buffersEqual(left, right);
}

export interface OperationHealthStoredRange extends Record<string, SqlStorageValue> {
  row_count: number;
  invalid_count: number;
  minimum: number | null;
  maximum: number | null;
}
