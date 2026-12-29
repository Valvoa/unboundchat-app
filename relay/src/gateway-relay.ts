// SPDX-License-Identifier: MIT
import { PushDelivery } from "./gateway/push-delivery";
import type { AddAutoRendezvous } from "./mailbox/add-auto";
import { MailboxPersonality } from "./gateway/mailbox-personality";
import { GatewayTestSeams } from "./gateway/test-seams";
import { GatewaySchema, GATEWAY_PAYLOAD_TABLES, PUSH_FAILURE_CREATION_QUALIFICATION_REF, tableExists, columnExists } from "./gateway/schema";
import { autoEnabled } from "./mailbox/add-auto-wire";
import { AutoTicketTransport } from "./mailbox/add-auto-tickets";
import { type AddCodeRendezvous, addCodeEnabled, type AddCodePrincipal } from "./mailbox/add-code";
import type { VerifiedBootAdmission } from "./mailbox/guest-admission";
import type { BootAllocationOwner, DevicePrincipal } from "./mailbox/boot-grants";
import { WebPushClient, type WebPushEnvironment } from "./webpush";
import { parseWebPushTarget } from "./webpush-endpoint";
import { CloudBindingPlan, CloudPlanError, cloudErrorStatuses, cloudRefuse, cloudLog, cloudPlanEnforcement } from "./grants/cloud-plan";
import { CloudBudget, releaseCloudBudgetReceipt } from "./grants/cloud-budget";
import { migrateCloudHistorySchema, cloudAuthenticatedExpiry } from "./grants/cloud-history-schema";
import { configureCloudHistoryCapacity, reconcileCloudHistory } from "./grants/cloud-history";
import type { ServiceGrant } from "./grants/service-grant";
import { currentGrantAuthority } from "./grants/relay-grant";
import { ServerAlerts, ALERT_HEALTH_OWNER, type AlertDevice, type ServerAlertPayload } from "./server-alerts";
import { HostedLedgerWitness } from "./mailbox/witness";
import { MailboxTransport } from "./mailbox/transport";
import { SqlMailboxStorage } from "./mailbox/storage";
import { type Provisioning } from "./mailbox/auth";
import { MailboxError } from "./mailbox/wire";
import type { MailboxPushTarget, WakeJob } from "./mailbox/mailbox";
import { projectConversationEvent, boundedConversationEventPage, boundedConversationListPage } from "./app-event-projector";
import * as v3 from "./conversation-protocol";
import { autoTitleLog, DEFAULT_TITLE_MODEL, runAutoTitle, type TitleModel } from "./auto-title";
import { ConversationStore } from "./conversation-store";
import { uiBlocksLevel, refreshUiBlockDescriptors, uiBlockSupportStatus, type UiBlocksLevel, type UiBlockSupportStatus } from "./ui-block-capabilities";
import { RetentionPushCounts, PUSH_COUNT_COLUMNS } from "./retention-push-counts";
import { legacyHistoryPage } from "./retention-legacy-page";
import { retentionExpiryPage } from "./retention-expiry-page";
import { ensureRetentionGuards, registerRetentionGuards } from "./retention-guards";
import { ApnsClient, type ApnsEnvironment, type ApnsWakeSender, type ApnsSendResult } from "./apns";
import { APNS_PROVIDER_OWNER, apnsConfigurationHash, readApnsConfiguration, sameApnsConfiguration, type ApnsConfiguration } from "./apns-provider-credentials";
import { randomSecret, signApnsProviderProof } from "./crypto";
import { RetentionCleanup, withCleanupTransaction, withCleanupBudget, withCleanupAdmission, reserveCleanupForWrite, cleanupRemaining, spendCleanupRow, eventCleanupCost, type CleanupEvent } from "./retention-cleanup";
import { RetainedHistory,MAX_RETAINED_RECEIPTS,MAX_RETAINED_EVENTS,MAX_RETAINED_BYTES } from "./retained-history";
import { MAX_CHANNEL_INBOUND_QUEUE, MAX_CHANNEL_RETAINED_BYTES, MAX_CHANNEL_RETAINED_EVENTS, MAX_CHANNEL_RETAINED_RECEIPTS, retainedLimits, CHANNEL_RANK_RESERVE, GATEWAY_RANK_RESERVE, CHANNEL_RANK_BYTE_RESERVE, GATEWAY_RANK_BYTE_RESERVE } from "./retained-limits";
import { mintPreviewCredential, parsePreviewCredential, previewKeys, verifyPreviewCredential,
  PREVIEW_MAX_AGE_MS, type PreviewIdentity, type PreviewReason } from "./preview-credential";
import { notificationPreview, type NotificationPreview } from "./notification-preview";
import { selectAbuseBucketKeys, deriveAbuseBucketNames, abuseBucketSelectionIsCurrent } from "./crypto";
import { budgetSql, sqlBudgetLabel, sqlBudgetFrame, withSqlBudget } from "./sql-budget";
import {
  type TypingDelivery,
  TypingObservability,
  typingRefusalForError,
} from "./typing-observability";
import {
  ALARM_EVIDENCE_KEY, ALARM_LATE_MS, ALARM_RECONCILE_LIMIT,
  alarmCoverageComplete, alarmHealth, alarmMinimum, alarmProjection, createAlarmEvidence, emptyAlarmPlan,
  encodeAlarmEvidence, nextAlarmRevision, projectAlarmEvidence, readAlarmEvidence, retainAlarmFailure,
  type AlarmClaim, type AlarmEvidence, type AlarmFamily, type AlarmIdentity, type AlarmPlan,
} from "./gateway-alarm-evidence";
import { AsyncLocalStorage } from "node:async_hooks";
import {
  isDrillSubjectAccount,
  operationDeploymentMode,
  isOperationQuarantine,
  OperationControl,
  type OperationIdentity,
  type OperationPermit,
  sameOperationIdentity,
  validOperationIdentity,
} from "./operation-control";
import {
  boundedHealthEnvelope,
  exactHealthSchema,
  GATEWAY_HEALTH_SCHEMA_COLUMNS,
  GATEWAY_QUOTA_METRICS,
  type GatewayHealthEvidenceV1,
  type GatewayQuotaHealth,
  isSaneHealthInteger,
  OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS,
  OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN,
  type OperationHealthEnvelope,
} from "./operation-health";
import { isUuid } from "./auth";
import { hermesInboundFrame } from "./hermes-inbound-frame";
import {
  type HermesChannelSourceRoute,
  hermesChannelSourceRoute,
  hermesConversationSourceRoute,
  type HermesRootRoutingMode,
  parseHermesRelaySessionRoute,
} from "./hermes-channel-routing";
import {
  type AnswerPromptAction,
  type ControlAdmission,
  exactObject,
  isAnswerPromptAction,
  isStockPromptAction,
  canonicalStockPromptOptions,
  isStockScopeMetadata,
  isStopRunAction,
  type OwnerEvidence,
  type PromptAnswerResult,
  promptFallback,
  type PromptSnapshot,
  type PromptState,
  type StockPromptAction,
  type StopResult,
  type StopRunAction,
} from "./prompt-protocol";
import { DurableObject } from "cloudflare:workers";
import {
  constantTimeEqual,
  type ContentIdentity,
  type ContentStorageFormat,
  type DataKeyEnvironment,
  decryptContent,
  type DecryptedContent,
  encryptContent,
  type EncryptedContent,
  fingerprintAtVersion,
  type FingerprintPurpose,
  hmacHex,
  type InternalProofInput,
  openOperationalJson,
  type OperationalIdentity,
  type OperationalKeyUsage,
  operationalWriteKeyVersion,
  type RichInternalProofInput,
  sealOperationalJson,
  selectFingerprintVersion,
  type TaggedFingerprint,
  validFingerprintVersion,
  validOperationalKeyTag,
  verifyInternalProof,
  verifyRichInternalProof,
} from "./crypto";
import {
  ABSOLUTE_MAX_RETENTION_MS,
  AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT,
  AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
  AUTHENTICATED_HERMES_FRAME_RATE_WINDOW_MS,
  CLEANUP_BATCH_ROWS,
  DEVICE_RETENTION_MS,
  INACTIVE_DEVICE_MS,
  FINAL_WAKE_DEBOUNCE_MS,
  MAX_APP_EVENTS,
  MAX_APP_RESPONSE_BYTES,
  MAX_CHANNEL_NAME_LENGTH,
  MAX_CHANNELS_PER_GATEWAY,
  MAX_CLIENT_MESSAGE_ID_LENGTH,
  MAX_DEVICE_RECORDS_PER_GATEWAY,
  MAX_DEVICES_PER_GATEWAY,
  MAX_INBOUND_QUEUE,
  MAX_JSON_BODY_BYTES,
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY,
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY,
  MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY,
  MAX_PUSH_TOKEN_BYTES,
  MAX_REFERENCED_MEDIA_BYTES,
  MAX_REFERENCED_MEDIA_OBJECTS,
  MAX_RETENTION_MS,
  MAX_UNDELIVERED_BYTES,
  MAX_UNREFERENCED_MEDIA_BYTES,
  MAX_UNREFERENCED_MEDIA_OBJECTS,
  MEDIA_STOCK_ORPHAN_MS,
  MIN_PUSH_TOKEN_BYTES,
} from "./limits";
import { classifyOutboundNotification, type NotifyClass } from "./notify-classifier";
import { buildWakePayload, type PushRetryFloor } from "./push";
import {
  FcmClient,
  type FcmSendResult,
  type FcmWakeSender,
  parseFcmCredentialRevision,
} from "./fcm";
import {
  type AppProtocolCapability,
  type SendMediaAction,
  validateAcceptedCapabilityIntersection,
} from "./app-protocol";
import {
  type DeviceCapabilityProfile,
  effectiveAppCapabilities,
  type OptionalAppCapability,
  parseStoredOptionalCapabilities,
  requestedOptionalCapabilities,
  validateCapabilityRevision,
  validateOptionalCapabilities,
} from "./app-capability-profile";
import {
  decodeStoredInboundPayload,
  decodeStoredRichPayload,
  encodeStoredInboundPayload,
  encodeStoredRichPayload,
  isValidEmoji,
  mediaFallbackText,
  projectAppEvent,
  type StoredAppEvent,
  type StoredInboundPayloadV1,
  type StoredMediaEventPayloadV2,
  type StoredMediaInboundPayloadV2,
  type StoredMediaKind,
  type StoredMediaRefV1,
  type StoredPromptPayloadV1,
  type StoredRichPayloadV1,
  type StoredRichSnapshotV1,
  type StoredTextPayloadV1,
} from "./app-event-projector";
import {
  AUTH_TTL_SECONDS,
  createDescriptorFrame,
  type HermesDescriptorProfile,
  isGatewayId,
  jsonLine,
  MAX_FRAME_BYTES,
  MAX_MESSAGE_LENGTH,
  type ParsedGatewayToken,
  parseGatewayToken,
  selectedNewHermesConnectionDescriptorProfile,
  stableJson,
} from "./protocol";
import type {
  AppEvent,
  AppEventType,
  Channel,
  ChannelTopology,
  DataKeyPurposeUsage,
  DataKeyVersionUsage,
  EventPage,
  EventPageV2,
  GatewayAccess,
  GatewayInitialization,
  GatewayListStatus,
  GatewayStatus,
  PushDispatchRecord,
  RichTextFormat,
  SubmitUserMessageInput,
  SubmitUserMessageResult,
  SubmitUserReplyInput,
} from "./types";
import type {
  ActivationFence,
  OrdinaryMediaVerdict,
} from "./relay-account";
import { inventoryBaselineId } from "./relay-account";
import {
  acquireMediaControl,
  acquireMediaStream,
  hashExactMediaBody,
  type MediaActionState,
  type MediaActionStatus,
  mediaBucket,
  mediaEnvironmentAvailable,
  mediaMarkerBody,
  mediaPublicOrigin,
  mediaQualificationId,
  mediaSelfServeAdmissionEnabled,
  type MediaSendIntent,
  type MediaUploadIntent,
  type ParsedAppMediaHeaders,
  type ParsedStockMediaHeaders,
  parseStockMediaHeaders,
  safeMediaDispositionFilename,
} from "./private-media";
import {
  createMediaEnvelopeDownload,
  createMediaEnvelopeUpload,
  mediaEnvelopeEncodedSize,
  type MediaEnvelopeIdentity,
  type MediaEnvelopeUpload,
} from "./private-media-envelope";
import type {
  TerminalCleanupInput,
  TerminalGatewayCleanupInput,
  TerminalMediaExpectation,
  TerminalGatewayProof,
  TerminalMediaAbsenceProof,
} from "./terminal-account-purge";
import {
  type GatewayMediaIdentity,
  type MediaIdentityInput,
  type MediaInventoryQualification,
  validAccountMediaIdentity,
  validMediaAbsenceAuthority,
  validMediaIdentityInput,
  validMediaInventoryQualification,
} from "./media-inventory-qualification";
import {
  type MetaRow,
  type FingerprintPreparation,
  type GatewayTombstone,
  type CryptoBarrier,
  type OutboundFaultPoint,
  type GatewayFcmClient,
  type SocketAttachment,
  buffersEqual,
  type GatewayOperationIdentity,
  type MediaInventoryLifecycle,
  type OperationHealthStoredRange,
  type MediaPhysicalInventory,
  type OperationalRetirementRefusal,
  gatewayOperationalIdentity,
  devicePushOperationalIdentity,
  type DeviceRow,
  type GatewayCredentials,
  type CryptoBarrierPoint,
  type StoredContentIdentity,
  type ChannelRow,
  type ArchivePromptClosure,
  type PromptRow,
  type ChannelPatchCommit,
  richPayload,
  inboundPayload,
  messageContentIdentity,
  replySnapshot,
  type MessageRow,
  type MediaActionMetadata,
  type AnswerRow,
  type PromptEdit,
  encryptedStoredBytes,
  type ChannelAuthority,
  type ControlRow,
  type EventRow,
  type EventRecipientRow,
  sameEventMetadata,
  capabilityProfileFromDevice,
  type DevicePushPayload,
  type MediaDispositionInput,
  type MediaAckResponse,
  type MediaAckReplayReceiptV1,
  type AppMediaUploadInput,
  type MediaObjectRow,
  type MediaActionRow,
  type AppMediaDownloadAuthority,
  type MediaWriteRow,
  type PushDeliveryRow,
  type DevicePushRegistrationRow,
  type PushAttemptSnapshot,
  type PushProviderAdmissionRow,
  type FcmCredentialSnapshot,
  type QueueMetadataRow,
  sameQueueMetadata,
  type QueueHead,
  type PreparedOutbound,
  type CommittedOutbound,
  type ReactionResolution,
  sourceTextFormat,
  type OutboundRequestRow,
  type QueueRow,
  type EventPageV2Selection,
  sameMessageMetadata,
  sameChannelMetadata,
  channelFromRow,
} from "./gateway/rows";
import {
  parseStoredTerminalGatewayProof,
  validGatewayAccess,
  validOperationHealthRange,
  validOperationHealthStoredRange,
  isExactPushPayload,
  validatePushToken,
  isOpaqueUuid,
  initializationErrors,
  sameActivation,
  isValidMessageContent,
  gatewayTombstoneMatches,
  sameAccess,
  minimumAlarmDue,
  validateDisplayName,
  isValidMessageId,
  boundedLegacyEventPage,
  boundedV2EventPage,
  validatePushProvider,
  urlPath,
  isUuidLike,
  gatewayTombstoneOutcome,
  gatewayTerminalProofFromTombstone,
  gatewayTerminalProof,
  frameByteLength,
  saturatingEpochAdd,
  promptDeliveryConnections,
  isPromptOutboundRejection,
  boundedAppJsonLine,
  MAX_PROMPT_DELIVERY_CONNECTIONS,
} from "./gateway/validation";
import {
  parseMediaAckReplayReceipt,
  mediaMetadataIdentity,
  sameMediaObjectContentIdentity,
  normalizeMediaAckIntentDispositions,
  mediaAckIntent,
  validateMediaDispositions,
  mediaRecipientFence,
  MEDIA_ACK_REPLAY_TTL_MS,
  MAX_MEDIA_ACK_REPLAY_BYTES,
  mediaAckResponseMatchesInput,
  stockMediaKind,
  parseMediaKeyVersion,
  errorMessage,
  sameMediaObjectAttemptIdentity,
  mediaErrorResponse,
  mediaJsonError,
  unauthorizedHermes,
  stockUploadErrorResponse,
  parseStockMediaSource,
  parseMediaActionMetadata,
  sameMediaActionDownloadIdentity,
  sameMediaActionMetadata,
} from "./gateway/media-values";
import {
  isCosmeticHermesFrame,
  hermesOutboundResultFrame,
  genericFailure,
  parseOutboundResult,
  isStockThreadCreateAction,
  isStockThreadRenameAction,
  type StockThreadCreateAction,
  type StockThreadRenameAction,
  stockRoutingMetadata,
  isStockReactionAction,
  isStockOutboundOperationMetadata,
  refusedStockMediaMetadataKey,
  isStockSendMediaAction,
  isValidStockOutboundTextContent,
  isLegacyOutboundPlaceholder,
  legacyTypingProjection,
} from "./gateway/stock-actions";
export type { MediaDispositionInput } from "./gateway/rows";


/** Only raised before admission, or after an owning SQL transaction rolled
 * back a known quota failure. Never translate post-commit uncertainty. */
class OutboundCapacityRefused extends Error {
  constructor(){super("outbound_temporarily_unavailable");}
}
const GATEWAY_CREDENTIAL_MAX_BYTES = 64 * 1024;
const retryableCapacityFailure={success:false,error:"relay network capacity temporarily unavailable",code:"capacity_unavailable",effect:"not_applied",retryable:true};


const topologyChangedEvent = { version: 1, type: "topology_changed" } as const;

/** Tables whose sealed payload counts toward `undelivered_bytes`. The running
 * total lives in `gateway_meta.undelivered_bytes`, maintained by per-row
 * triggers in the same statement as every payload write. NULL means unknown:
 * arithmetic on NULL stays NULL, so a ledger is never half-trusted and is
 * rebuilt from the exact scan below. */
const UNDELIVERED_BYTE_TABLES = [
  "messages",
  "inbound_queue",
  "app_events",
  "app_prompts",
] as const;
const UNDELIVERED_BYTES_SCAN_SQL = `SELECT
  COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM messages), 0) +
  COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM inbound_queue), 0) +
  COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_events), 0) +
  COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_prompts), 0)`;
const undeliveredRowBytes = (row: "NEW" | "OLD") =>
  `COALESCE(LENGTH(${row}.nonce) + LENGTH(${row}.ciphertext), 0)`;
const UNDELIVERED_BYTE_TRIGGERS = UNDELIVERED_BYTE_TABLES.flatMap((table) => [
  {
    name: `undelivered_bytes_${table}_insert`,
    sql: `AFTER INSERT ON ${table} WHEN ${undeliveredRowBytes("NEW")} != 0`,
    delta: undeliveredRowBytes("NEW"),
  },
  {
    name: `undelivered_bytes_${table}_delete`,
    sql: `AFTER DELETE ON ${table} WHEN ${undeliveredRowBytes("OLD")} != 0`,
    delta: `-${undeliveredRowBytes("OLD")}`,
  },
  {
    name: `undelivered_bytes_${table}_update`,
    sql: `AFTER UPDATE OF nonce, ciphertext ON ${table}
      WHEN ${undeliveredRowBytes("NEW")} != ${undeliveredRowBytes("OLD")}`,
    delta: `${undeliveredRowBytes("NEW")} - ${undeliveredRowBytes("OLD")}`,
  },
]);

/** The lifecycle tables an operator drill can bring due. Every one of them is
 * already swept by `purgeExpiredRows`/`expireMediaObjects`; the drill only
 * moves the clock the sweep reads, so the drill exercises the real retention
 * path rather than a second deletion path that could drift from it.
 *
 * The set must stay in step with `CONTENT_ALARM_FAMILIES`: a family the status
 * readback counts as retained content but the drill cannot bring due would
 * leave `oldestContentExpiresAt` pinned after a completed drill, which is
 * exactly the observation the drill exists to produce. `outbound_requests` is
 * in because its `result_json` carries relayed content, not just bookkeeping.
 * `devices` is in because device expiry is what closes undelivered events, and
 * the push tables are out: they hold no content and follow their own rows.
 *
 * `guard` is an extra predicate ANDed onto the update. Media rows are the only
 * ones that need it: a fenced object is already terminal, and an object whose
 * writer may still exist must keep the expiry its in-flight compare-and-set was
 * issued against. */
const DRILL_EXPIRY_TABLES = [
  { table: "messages", guard: "" },
  { table: "app_events", guard: "" },
  { table: "inbound_queue", guard: "" },
  { table: "user_submissions", guard: "" },
  { table: "app_prompts", guard: "" },
  { table: "app_prompt_answers", guard: "" },
  { table: "app_control_actions", guard: "" },
  { table: "outbound_requests", guard: "" },
  { table: "devices", guard: "" },
  {
    table: "media_objects",
    guard: `AND state!='FENCED' AND NOT EXISTS (
      SELECT 1 FROM media_object_writes w WHERE w.media_id=media_objects.media_id
        AND w.writer_may_exist=1 AND w.state IN ('IN_PROGRESS','WRITE_UNKNOWN'))`,
  },
  {
    table: "media_actions",
    guard: `AND NOT EXISTS (
      SELECT 1 FROM media_object_writes w WHERE w.media_id=media_actions.media_id
        AND w.writer_may_exist=1 AND w.state IN ('IN_PROGRESS','WRITE_UNKNOWN'))`,
  },
] as const;
export type DrillExpiryTable = typeof DRILL_EXPIRY_TABLES[number]["table"];
export interface OperatorExpireNowResult {
  gatewayId: string;
  expiredAt: number;
  rowsExpired: Record<DrillExpiryTable, number>;
  purged: Record<DrillExpiryTable, number>;
  /** Media the sweep has not finished with. `expireMediaObjects` fences at most
   * eight objects per call, and it skips any object whose writer may still
   * exist, so a drill is only complete once both of these read zero. */
  mediaRemaining: number;
  mediaWritersPending: number;
}
/** Retained-content families. The push tables and `pushAttempt`/`mediaAck`/
 * `mediaCeiling` are operational bookkeeping and `devices` is an authority
 * record, so none of them may move the horizon an operator reads as "oldest
 * content still held". `outbound_requests` is content: its `result_json` holds
 * relayed results. */
const CONTENT_ALARM_FAMILIES = [
  "messages",
  "inbound_queue",
  "app_events",
  "user_submissions",
  "app_prompts",
  "app_prompt_answers",
  "app_control_actions",
  "outbound_requests",
  "mediaExpiry",
] as const satisfies readonly AlarmFamily[];
export interface OperatorGatewayStatus extends GatewayStatus {
  uiBlocks: UiBlockSupportStatus;
  oldestContentExpiresAt: number | null;
  nextExpiryAt: number | null;
}

/** Payload tables every migrated gateway object owns; a tombstoned object that
 * has some but not all of them is broken, not erased. */
const TOMBSTONE_STRUCTURAL_TABLES = [
  "gateway_meta",
  "devices",
  "channels",
  "messages",
  "device_push_registrations",
  "push_deliveries",
  "media_object_writes",
] as const;
class FingerprintPreparationRestart extends Error {
  constructor() {
    super("fingerprint_preparation_restart");
  }
}

export class GatewayRelay extends DurableObject<Env> {
  private readonly titleUserSamples = new Map<string, { messageId: string; text: string; expiresAt: number }>();
  private titleModel: TitleModel | undefined;
  private titleEnabledOverride: boolean | undefined;
  private mediaRetries = new Map<string, { signature: string; delay: number; nextAt: number }>();
  private mediaRearmAfterAttempt = false;
  private lastPurgeAt = Number.NEGATIVE_INFINITY;
  private alarmMutationDepth = 0;
  private alarmReconciliation: Promise<boolean> | null = null;
  private alarmCallbackActive = false;
  private enrollmentReservations = 0;
  private purgeBudgetDrain: Promise<void> | null = null;

  private purgeBudgetPending(): boolean {
    return this.enrollmentReservations !== 0 || this.purgeBudgetDrain !== null ||
      this.ctx.storage.kv.get("cloud:budget:v1") !== undefined ||
      this.ctx.storage.kv.get("cloud:shadow-budget:v1") !== undefined;
  }

  /** Budget receipts survive erasure until all idempotent ledger removals settle.
   * Do not race a fresh enrollment's reservation: its final fence owns cleanup
   * after the reply, including a reply that arrived after the purge committed.
   */
  private async drainPurgeBudget(): Promise<void> {
    if (this.tombstone === null || this.enrollmentReservations !== 0) return;
    if (this.purgeBudgetDrain !== null) return this.purgeBudgetDrain;
    const drain = this.drainPurgeBudgetReceipts(this.tombstone.gatewayId);
    this.purgeBudgetDrain = drain;
    try { await drain; } finally { this.purgeBudgetDrain = null; }
  }

  private async drainPurgeBudgetReceipts(gatewayId: string): Promise<void> {
    await this.cloudBudgetValue?.retireForPurge();
    const store = this.ctx.storage.kv;
    store.delete("cloud:plan:v1");
    store.delete("cloud:alert-subject:v1");
    for (const [key, mode] of [["cloud:budget:v1", "on"], ["cloud:shadow-budget:v1", "shadow"]] as const) {
      if (store.get(key) === undefined) continue;
      const startedAt = Date.now();
      cloudLog("purgeCleanup", "started", { gatewayId, count: 1 });
      try {
        await releaseCloudBudgetReceipt(store, this.env, key, mode, gatewayId);
        store.delete(key);
      } catch {
        cloudLog("quota", "failed", { gatewayId, errorType: "CloudPlanError", errorCode: "cloud_authority_unavailable", durationMs: Date.now() - startedAt });
        // Retain this receipt for recovery and attempt the other journal.
        continue;
      }
      cloudLog("purgeCleanup", "ok", { gatewayId, count: 1, durationMs: Date.now() - startedAt });
    }
  }

  private alarmIdentity(meta: MetaRow): AlarmIdentity {
    return { accountId: meta.account_id, accountGeneration: meta.account_generation,
      gatewayId: meta.gateway_id, gatewayGeneration: meta.gateway_generation };
  }

  private currentAlarmEvidence(): AlarmEvidence | null {
    const identity = this.storedOperationIdentity();
    if (identity === null || identity.kind !== "gateway") return null;
    const record = readAlarmEvidence(this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY), identity);
    if (record === null) return null;
    if (!record.terminal && record.coverage === "COMPLETE") {
      const created = this.ctx.storage.sql.exec<{ created_at: number }>(
        "SELECT created_at FROM gateway_meta WHERE singleton=1").toArray()[0];
      if (created === undefined || record.startedAt !== created.created_at) return null;
    }
    const terminal = tableExists(this.ctx.storage.sql, "gateway_tombstones") &&
      this.ctx.storage.sql.exec("SELECT 1 FROM gateway_tombstones WHERE singleton=1").toArray().length !== 0;
    return record.terminal === terminal ? record : null;
  }

  private putAlarmEvidence(record: AlarmEvidence): void {
    this.ctx.storage.kv.put(ALARM_EVIDENCE_KEY, encodeAlarmEvidence(record));
  }

  /** All business DML passes here, including writes outside an explicit transaction.
   * Nested helpers share one SQL+KV transaction and one captured projection clock.
   * Dispatch happens only after the outer transaction commits successfully.
   */
  private retentionLimits = retainedLimits;
  private retentionWriteChannel: string | null = null;
  private retentionWriteMessage: string | null = null;
  private retentionCleanupReady = false;
  private pendingPushSupersessions: Map<string, { sequence: number; messageId: string }> | null = null;

  private commitAlarmMutation<T>(work: () => T): T {
    if (this.alarmMutationDepth !== 0) return work();
    if (isOperationQuarantine(this.env)) throw new Error("operation_quarantined");
    return withCleanupBudget(() => {
      const pressured = new Set<string>();
      let result: T;
      try {
        result = withCleanupTransaction(() => this.ctx.storage.transactionSync(() => {
          for (;;) {
            this.retentionWriteChannel = null;
            this.retentionWriteMessage = null;
            try {
              return withCleanupTransaction(() => this.ctx.storage.transactionSync(() => {
                this.alarmMutationDepth++;
                this.pendingPushSupersessions = new Map();
                try {
                  const checkCloudWrite = this.cloudBudgetValue?.writesActive() === true;
                  const beforeBytes = checkCloudWrite ? this.cloudStoredBytes() : 0;
                  const value = work();
                  if (checkCloudWrite) this.cloudBudgetValue!.assertGrowth(beforeBytes);
                  // Admit payloads before spending the batch on old wake jobs.
                  for (const [channelId, event] of this.pendingPushSupersessions) {
                    this.retentionWriteChannel = channelId;
                    this.retentionWriteMessage = event.messageId;
                    this.cleanup().queuePushSupersession(channelId, event.sequence, Date.now());
                  }
                  for (const [channelId] of this.pendingPushSupersessions) this.cleanup().drainSupersededPushes(Date.now(), channelId);
                  this.commitAlarmProjection();
                  return value;
                } finally { this.pendingPushSupersessions = null; this.alarmMutationDepth--; }
              }));
            } catch (error) {
              const channelId = this.retentionWriteChannel;
              const messageId = this.retentionWriteMessage;
              if (error instanceof Error && /(?:channel_retention|retained_byte|retained_event|retained_receipt)_quota_exceeded/.test(error.message) &&
                  this.cloudPlan().retentionState() !== "free") {
                this.cloudPlan().check(error.message === "retained_byte_quota_exceeded" ? "cloud_storage_quota_exceeded" : "cloud_history_capacity_exceeded");
              }
              if (!(error instanceof Error) ||
                  !/(?:channel_retention|retained_byte|retained_event|retained_receipt)_quota_exceeded/.test(error.message) ||
                  channelId === null && error.message.includes("channel_retention_quota_exceeded")) throw error;
              const scope = error.message.includes("channel_retention_quota_exceeded") ? channelId! : "";
              pressured.add(scope);
              if (withCleanupAdmission(cleanupRemaining) === 0) throw error;
              // Attempts have savepoints. A refusal at another cap also rolls
              // back the history retired inside this outer transaction.
              const freed = withCleanupAdmission(() => {
                this.alarmMutationDepth++;
                try { return this.cleanup().evictOne(scope, Date.now(), messageId, false,
                  error.message.includes("retained_receipt_quota_exceeded") ? "receipts" : error.message.includes("retained_event_quota_exceeded") ? "events" : error.message.includes("retained_byte_quota_exceeded") ? "bytes" : "channel", channelId); }
                finally { this.alarmMutationDepth--; }
              });
              if (!freed) throw error;
            }
          }
        }));
      } catch (error) {
        // Keep only the cleanup intent after a refused write. Payloads, gaps
        // and deletions rolled back; alarms must still discover released rows.
        if (error instanceof Error && /(?:channel_retention|retained_byte|retained_event|retained_receipt)_quota_exceeded/.test(error.message) && pressured.size>0) {
          this.ctx.storage.transactionSync(() => {
            for (const scope of pressured) this.cleanup().retainPressure(scope, Date.now());
            this.commitAlarmProjection();
          });
          if (!this.alarmCallbackActive) this.dispatchAlarmReconciliation();
        }
        throw error;
      }
      if (!this.alarmCallbackActive) this.dispatchAlarmReconciliation();
      return result;
    });
  }

  private mutateSql<T extends Record<string, SqlStorageValue>>(
    query: string, ...bindings: SqlStorageValue[]
  ): SqlStorageCursor<T> & { readonly affectedRows: number } {
    return this.commitAlarmMutation(() => {
      const cursor=budgetSql(this.ctx.storage.sql).exec<T>(query,...bindings);
      // Cloudflare rowsWritten includes indexes and accounting triggers. CAS
      // authority needs the statement's own row count, captured synchronously
      // before later alarm/ledger statements can replace SQLite changes().
      const affectedRows=this.ctx.storage.sql.exec<{count:number}>("SELECT changes() AS count").one().count;
      if(!Number.isSafeInteger(affectedRows)||affectedRows<0)throw new Error("mutation_row_count_unavailable");
      return new Proxy(cursor,{
        get(target,property){
          if(property==="affectedRows")return affectedRows;
          const value=Reflect.get(target,property,target);
          return typeof value==="function"?value.bind(target):value;
        },
      }) as SqlStorageCursor<T> & {readonly affectedRows:number};
    });
  }

  private commitAlarmProjection(): void {
    if (!this.schemaReady) return;
    // One captured clock per projection, read at commit time so long-running
    // callers cannot mint immediate dues in the past.
    const now = Date.now();
    const raw = this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY);
    const meta = this.meta();
    // Terminal intent is written before SQL payload deletion in the same transaction.
    const existing = readAlarmEvidence(raw);
    if (existing?.terminal) {
      if (this.currentAlarmEvidence() === null) throw new Error("alarm_evidence_invalid");
      return;
    }
    if (meta === null) return;
    const identity = this.alarmIdentity(meta);
    // A missing, malformed, mismatched or unbound record has no repair authority:
    // it is superseded by an INCOMPLETE record, never by COMPLETE coverage, and
    // the gap stays reported. Freezing business writes would help nobody.
    const previous = (raw === undefined ? null : this.currentAlarmEvidence()) ?? createAlarmEvidence(identity, now, false);
    const plan = this.projectAlarmPlan(now);
    const mediaDues = { mediaFence: plan.mediaFence.due, mediaDelete: plan.mediaDelete.due };
    const next = projectAlarmEvidence(previous, plan, now);
    // Only completed maintenance consumes an immediate media deadline. Ordinary
    // writes cannot slide it, but new progress may end an existing backoff.
    // Project the original evidence first so a late claim keeps its real source.
    for (const family of ["mediaFence", "mediaDelete"] as const) {
      const priorDue = previous.plan[family].due;
      const nextDue = mediaDues[family];
      if (priorDue !== null && nextDue !== null && nextDue !== priorDue &&
          ((this.mediaRearmAfterAttempt && priorDue <= now) || nextDue < priorDue)) {
        next.plan[family].due = nextDue;
        next.plan[family].generation = nextAlarmRevision(previous.plan[family].generation);
      }
    }
    const source = alarmMinimum(next.plan);
    next.logicalDueAt = source === null ? null : next.plan[source].due;
    // Unrelated SQL writes cannot slide deadlines or disturb an acknowledged claim.
    if (raw !== undefined && JSON.stringify(next.plan) === JSON.stringify(previous.plan) &&
      JSON.stringify(next.failure) === JSON.stringify(previous.failure)) return;
    this.putAlarmEvidence(next);
  }

  private dispatchAlarmReconciliation(): void {
    this.ctx.waitUntil(this.reconcileAlarm().catch(() => {
      // The durable intent was PENDING before dispatch. Storage failure cannot
      // manufacture APPLIED, and this final catch prevents background rejection.
    }));
  }

  /** Awaited reconciliation for async paths. Outcome is durable evidence, not a result. */
  private async settleAlarmReconciliation(): Promise<void> {
    try { await this.reconcileAlarm(); } catch {
      // The durable intent stays PENDING/UNKNOWN in evidence; recovery retries.
    }
  }

  private recoverAlarmClaim(): void {
    this.ctx.storage.transactionSync(() => {
      const record = this.currentAlarmEvidence();
      if (record?.running === null || record === null) return;
      // The claimed callback never settled: that is a callback failure, retained
      // until a strictly newer obligation is serviced on time. The dead claim is
      // released so later callbacks can be attributed again.
      const now = Math.max(Date.now(), record.updatedAt);
      record.updatedAt = now;
      retainAlarmFailure(record, "CALLBACK", now, record.running);
      record.running = null;
      record.uncertainty = "ORPHAN";
      record.application = "UNKNOWN";
      this.putAlarmEvidence(record);
    });
  }

  /** One physical writer per instance. A stale effect is repaired, not just ignored. */
  private reconcileAlarm(): Promise<boolean> {
    if (isOperationQuarantine(this.env)) return Promise.resolve(false);
    if (this.alarmReconciliation !== null) return this.alarmReconciliation;
    const task = Promise.resolve().then(() => this.reconcileAlarmLoop());
    this.alarmReconciliation = task;
    // Both branches settle the lock; the returned promise retains failures for
    // awaited callers and dispatchAlarmReconciliation catches background failures.
    void task.then(() => { this.alarmReconciliation = null; }, () => { this.alarmReconciliation = null; });
    return task;
  }

  private async reconcileAlarmLoop(): Promise<boolean> {
    for (let attempt = 0; attempt < ALARM_RECONCILE_LIMIT; attempt++) {
      let wanted = this.currentAlarmEvidence();
      if (wanted === null) return false;
      if (this.alarmCallbackActive) return false;
      if (wanted.terminal && this.purgeBudgetPending()) {
        // Terminal content evidence stays empty. Quota recovery is separate
        // bookkeeping and must not be mistaken for retained user content.
        try {
          const due = await this.ctx.storage.getAlarm();
          const now = Date.now();
          if (due === null || due <= now || due > now + 60_000) await this.ctx.storage.setAlarm(now + 60_000);
        } catch (error) {
          cloudLog("purgeCleanup", "failed", { errorType: "StorageError", errorCode: "cloud_cleanup_alarm_unavailable" });
          throw error;
        }
        if (this.purgeBudgetPending()) return false;
        continue;
      }
      // Verify a settled revision without rewriting its durable projection.
      if (wanted.application === "APPLIED") {
        const before = encodeAlarmEvidence(wanted);
        let observed: number | null | undefined;
        try { observed = await this.ctx.storage.getAlarm(); } catch { observed = undefined; }
        const current = this.currentAlarmEvidence();
        if (current === null || encodeAlarmEvidence(current) !== before) continue;
        if (observed === wanted.physicalDueAt) return true;
      }
      const now = Math.max(Date.now(), wanted.updatedAt);
      wanted.updatedAt = now;
      wanted.application = "PENDING";
      wanted.appliedRevision = null;
      wanted.appliedAt = null;
      wanted.physicalDueAt = wanted.logicalDueAt === null ? null : Math.max(now, wanted.logicalDueAt);
      this.ctx.storage.transactionSync(() => this.putAlarmEvidence(wanted!));
      const requested = encodeAlarmEvidence(wanted);
      let failure: "SET" | "DELETE" | "READBACK" | null = null;
      let observed: number | null = null;
      try {
        if (wanted.physicalDueAt === null) await this.ctx.storage.deleteAlarm();
        else await this.ctx.storage.setAlarm(wanted.physicalDueAt);
        failure = "READBACK";
        observed = await this.ctx.storage.getAlarm();
        if (observed === wanted.physicalDueAt) failure = null;
      } catch {
        failure ??= wanted.physicalDueAt === null ? "DELETE" : "SET";
      }
      let stale = false;
      this.ctx.storage.transactionSync(() => {
        const current = this.currentAlarmEvidence();
        if (current === null || encodeAlarmEvidence(current) !== requested) {
          stale = true;
          if (current !== null && failure !== null) {
            const at = Math.max(Date.now(), current.updatedAt, wanted!.updatedAt);
            const attempted = structuredClone(wanted!);
            attempted.failure = null;
            retainAlarmFailure(attempted, failure, at);
            if (current.failure === null || current.failure.clearedAt !== null) current.failure = attempted.failure;
            current.updatedAt = at;
            current.application = "UNKNOWN";
            current.uncertainty = "PHYSICAL";
            this.putAlarmEvidence(current);
          }
          return;
        }
        const completedAt = Math.max(Date.now(), current.updatedAt);
        current.updatedAt = completedAt;
        if (failure !== null) {
          current.application = "UNKNOWN";
          current.uncertainty = "PHYSICAL";
          retainAlarmFailure(current, failure, completedAt);
        } else {
          current.application = "APPLIED";
          current.appliedRevision = current.revision;
          current.appliedAt = completedAt;
          // An exactly acknowledged revision is a complete new obligation. Past
          // uncertainty is settled; retained failure/coverage history is not.
          current.uncertainty = "NONE";
        }
        this.putAlarmEvidence(current);
      });
      if (stale) continue;
      return failure === null;
    }
    this.ctx.storage.transactionSync(() => {
      const current = this.currentAlarmEvidence();
      if (current === null) return;
      current.application = "UNKNOWN";
      current.uncertainty = "EXHAUSTED";
      current.updatedAt = Math.max(Date.now(), current.updatedAt);
      this.putAlarmEvidence(current);
    });
    return false;
  }

  private claimAlarm(now: number): AlarmClaim | null {
    return this.ctx.storage.transactionSync(() => {
      const record = this.currentAlarmEvidence();
      if (record === null || record.terminal) return null;
      const source = alarmMinimum(record.plan);
      // A callback's event clock can predate a concurrent reconciler's write.
      // Preserve durable chronology without using that floor to claim early.
      record.updatedAt = Math.max(now, record.updatedAt);
      if (record.running !== null || record.application !== "APPLIED" ||
        record.appliedRevision !== record.revision || source === null ||
        record.physicalDueAt === null || record.physicalDueAt > now || record.logicalDueAt! > now ||
        record.uncertainty !== "NONE") {
        record.uncertainty = record.running === null ? "UNATTRIBUTED" : "ORPHAN";
        record.application = "UNKNOWN";
        this.putAlarmEvidence(record);
        return null;
      }
      const claim: AlarmClaim = { revision: record.revision, source,
        generation: record.plan[source].generation, due: record.logicalDueAt!,
        count: record.pendingRows, startedAt: now };
      record.running = claim;
      if (now - claim.due > ALARM_LATE_MS) retainAlarmFailure(record, "LATE", now, claim);
      this.putAlarmEvidence(record);
      return claim;
    });
  }

  private settleAlarmClaim(claim: AlarmClaim | null, failed: boolean): void {
    this.commitAlarmMutation(() => {
      const record = this.currentAlarmEvidence();
      if (record === null || claim === null || record.terminal ||
        JSON.stringify(record.running) !== JSON.stringify(claim)) return;
      const now = Math.max(Date.now(), record.updatedAt);
      record.updatedAt = now;
      if (failed) retainAlarmFailure(record, "CALLBACK", now, claim);
      const failure = record.failure;
      if (!failed && failure !== null && failure.clearedAt === null &&
        failure.due !== null && failure.absentAt !== null && failure.absentAt <= claim.startedAt &&
        claim.due > failure.due && claim.startedAt - claim.due <= ALARM_LATE_MS &&
        record.uncertainty === "NONE") failure.clearedAt = now;
      record.running = null;
      record.application = "PENDING";
      record.appliedAt = null;
      record.appliedRevision = null;
      this.putAlarmEvidence(record);
    });
  }

  private readonly operationControl: OperationControl;
  private readonly operationContext = new AsyncLocalStorage<OperationPermit>();
  private readonly fingerprintContext = new AsyncLocalStorage<
    FingerprintPreparation
  >();
  private readonly conversationContext = new AsyncLocalStorage<{
    root: string; id: string; allowCreate: boolean; createdAt: number; action?: v3.ConversationAction; chatNamingEnabled?: boolean;
  }>();
  private erased = false;
  private tombstone: GatewayTombstone | null = null;
  private cryptoBarrier: CryptoBarrier | null = null;
  private outboundFault: OutboundFaultPoint | null = null;
  private schemaReady = false;
  /** Set only after a committed migration installed the byte ledger. */
  private undeliveredLedgerReady = false;
  private testDataKeys: DataKeyEnvironment | null = null;
  private fcmSender: FcmWakeSender | null = null;
  private apnsSender: ApnsWakeSender | null = null;
  private apnsClient: { configuration: ApnsConfiguration; client: ApnsClient; invalidated: boolean } | null = null;
  private fcmClient: GatewayFcmClient | null = null;
  private testMediaBucket: R2Bucket | null | undefined;
  private newConnectionDescriptorProfile =
    selectedNewHermesConnectionDescriptorProfile;
  // Memory only: typing outcomes must never add SQL to the typing path.
  private readonly typingObservability = new TypingObservability();

  private cloudHistorySchemaCurrent(): boolean { return this.ctx.storage.kv.get("cloud-history-schema:v1") === 1; }
  private cloudPlan(): CloudBindingPlan { return new CloudBindingPlan(this.ctx.storage.kv, Date.now, cloudPlanEnforcement(this.env)); }
  private cloudBudgetValue: CloudBudget | null = null;
  private cloudBudget(): CloudBudget {
    if (this.cloudBudgetValue) return this.cloudBudgetValue;
    const meta = this.meta();
    const saved = this.ctx.storage.kv.get<{ binding?: string; member: string }>("cloud:budget:v1");
    const identity = saved?.binding ? { binding: saved.binding, owner: saved.member }
      : meta ? { binding: meta.gateway_id, owner: meta.account_id } : this.mailbox().box.cloudIdentity();
    return this.cloudBudgetValue = new CloudBudget(this.ctx.storage.kv, this.env, identity.binding, identity.owner, () => this.cloudStoredBytes());
  }
  private cloudStoredBytes(): number {
    if (this.getBindingMode() === "e2e_v1") return this.mailbox().box.storedBytes();
    if (!this.schemaReady || this.erased) return 0;
    const history = this.ctx.storage.sql.exec<{ bytes: number }>("SELECT bytes FROM retained_totals WHERE singleton=1").toArray()[0]?.bytes ?? 0;
    const media = this.ctx.storage.sql.exec<{ bytes: number }>("SELECT COALESCE(SUM(plaintext_size),0) AS bytes FROM media_objects").one().bytes;
    return history + media;
  }
  /** Public callers reach this internal RPC after account admission and a
   * device-key proof. A Cloud grant never provides content access.
   */
  async applyCloudGrant(access: GatewayAccess, grant: ServiceGrant | null): Promise<void> {
    return this.withOperationServing(async () => {
      this.assertAccess(access);
      const budget = this.cloudBudget();
      await budget.deviceMutation(() => this.cloudPlan().admit(grant, async () => {
        if (grant?.limits.paid_writes) await budget.reserve(0);
      }));
      this.ctx.storage.transactionSync(() => configureCloudHistoryCapacity(this.ctx.storage.sql, this.ctx.storage.kv, this.cloudPlan()));
    });
  }
  private cloudHistoryAge(): number { return this.cloudPlan().historyExpiry(0); }
  private cloudRowAvailable(row: { created_at: number; expires_at: number }): boolean { return this.cloudPlan().retainedExpiry(row.created_at, row.expires_at) > Date.now(); }
  private cloudDeviceIds(now: number): string[] { return this.ctx.storage.sql.exec<{ device_id: string }>("SELECT device_id FROM devices WHERE revoked_at IS NULL AND expires_at>?", now).toArray().map(row => row.device_id); }
  private cloudAlertUntil = 0;
  private async refreshCloudAlertEntitlement(): Promise<void> {
    this.cloudAlertUntil = 0;
    const grant = this.ctx.storage.kv.get<ServiceGrant>("cloud:alert-subject:v1");
    if (!grant) return;
    try {
      const authority = await currentGrantAuthority(this.env, grant);
      if (authority.paid && authority.memberActive && authority.deviceActive) this.cloudAlertUntil = Date.now() + 60000;
      else cloudLog("alert", "blocked", { errorCode: "cloud_paid_required" });
    } catch (error) {
      const timedOut = error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name);
      cloudLog("alert", timedOut ? "timedOut" : "degraded", { errorType: "GrantError", errorCode: timedOut ? "cloud_authority_timed_out" : "cloud_authority_unavailable" });
    }
  }

  private serverAlertConnected(exclude?: WebSocket): boolean {
    if (this.getBindingMode() === "e2e_v1") return this.mailbox().agentConnected(exclude);
    return this.ctx.getWebSockets("hermes").some(socket => {
      const a = socket.deserializeAttachment() as SocketAttachment | null;
      return socket !== exclude && socket.readyState === WebSocket.OPEN &&
        a?.role === "hermes" && a.authenticated === true && this.attachmentIsActive(a);
    });
  }

  private serverAlerts(): ServerAlerts {
    return new ServerAlerts(this.ctx.storage.kv, {
      connected: () => this.serverAlertConnected(),
      available: device => this.cloudAlertUntil > Date.now() && (this.getBindingMode() === "e2e_v1"
        ? !!this.mailbox().box.currentList()?.body.devices.some(d => d.id === device) && !!this.mailbox().box.pushTarget(device)
        : this.meta()?.state === "ACTIVE" && this.deviceIsActive(device) && this.pushRegistrationRow(device) !== null),
      retired: id => this.getBindingMode() === "e2e_v1" &&
        this.mailbox().box.storage.get<boolean>(`retired:${id}`) === true,
      healthy: async (binding, offline) => {
        await this.refreshCloudAlertEntitlement();
        return this.env.GATEWAY_DIRECTORY.getByName(ALERT_HEALTH_OWNER).serverAlertHealthy(binding, offline);
      },
      send: (device, payload, current) => this.sendServerAlert(device, payload, current),
    });
  }

  /** Trusted provisioner seam; never exposed as a client entitlement setter. */
  async configureServerAlerts(binding: string, device: AlertDevice, mutedUntil = 0): Promise<void> {
    if (operationDeploymentMode(this.env) !== "serving") throw Error("operation_unavailable");
    if (device.alertEntitled && !this.cloudPlan().limits().paid) cloudRefuse("cloud_paid_required");
    if (device.alertEntitled) {
      this.ctx.storage.kv.put("cloud:alert-subject:v1", this.cloudPlan().grant()!);
      this.cloudAlertUntil = Date.now() + 60000;
    }
    if (this.getBindingMode() === "e2e_v1") {
      if (this.mailbox().box.currentList()?.body.binding !== binding ||
          !this.mailbox().box.currentList()?.body.devices.some(d => d.id === device.id)) throw Error("alert_binding_mismatch");
      this.serverAlerts().configure(binding, device, mutedUntil);
      await this.scheduleMailboxAlarm(this.mailbox().box.nextAlarm());
    } else await this.withOperationServing(async () => {
      if (this.meta()?.gateway_id !== binding) throw Error("alert_binding_mismatch");
      this.assertActiveDevice(device.id);
      this.commitAlarmMutation(() => this.serverAlerts().configure(binding, device, mutedUntil));
      await this.scheduleNextAlarm();
    });
  }

  private async scheduleMailboxAlarm(at: number | null): Promise<void> {
    // An idle unused boot route has no mailbox alarm (null); alerts may still
    // need one. Never arm an alarm when neither side has work.
    const alertAt = this.serverAlerts().nextAlarm();
    const servingAlertAt = alertAt === null ? null : operationDeploymentMode(this.env) === "serving" ? alertAt : Math.max(Date.now() + 60000, alertAt);
    const retirement = this.ctx.storage.kv.get<{ retiring?: boolean; retired?: boolean }>("boot-allocation:v1");
    const retry = retirement?.retiring && !retirement.retired || this.mailbox().box.storage.get("deleted") && this.ctx.storage.kv.get("cloud:budget:v1") ? Date.now() + 60000 : null;
    const candidates = [at, servingAlertAt, retry].filter((value): value is number => value !== null);
    const next = candidates.length ? Math.min(...candidates) : null;
    if (next !== null) await this.ctx.storage.setAlarm(next);
    else await this.ctx.storage.deleteAlarm();
  }

  private async sendServerAlert(device: string, payload: ServerAlertPayload, current: () => boolean): Promise<import("./push").PushDeliveryResult> {
    const retry = { outcome: "configuration" as const, messageDispatched: false, ioSettlement: "settled" as const };
    if (!current() || operationDeploymentMode(this.env) !== "serving") return retry;
    let target: MailboxPushTarget;
    if (this.getBindingMode() === "e2e_v1") {
      const value = this.mailbox().box.pushTarget(device);
      if (!value) return retry;
      target = value;
    } else {
      const meta = this.meta();
      if (!meta || meta.state !== "ACTIVE" || meta.gateway_id !== payload.binding) return retry;
      const value = await this.readPushRegistration(meta, device);
      if (!value) return retry;
      if (value.provider === "apns") {
        if (!value.environment || !value.topic) return retry;
        target = { provider: "apns", token: value.token, environment: value.environment, topic: value.topic };
      } else if (value.provider === "unifiedpush") target = { provider: "unifiedpush", token: value.token };
      else target = { provider: "fcm", fid: value.token };
    }
    const mode = this.getBindingMode();
    const captured = JSON.stringify(target);
    const lifecycle = mode === "legacy" ? this.meta() : null;
    const registration = mode === "legacy" ? this.pushRegistrationRow(device) : null;
    const generation = mode === "legacy" ? this.device(device)?.device_generation : null;
    const fence = () => {
      if (!current() || operationDeploymentMode(this.env) !== "serving" || this.getBindingMode() !== mode) return false;
      if (mode === "e2e_v1") return JSON.stringify(this.mailbox().box.pushTarget(device)) === captured;
      const meta = this.meta(), row = this.pushRegistrationRow(device);
      return !!meta && !!lifecycle && !!row && !!registration && meta.state === "ACTIVE" &&
        meta.account_id === lifecycle.account_id && meta.account_generation === lifecycle.account_generation &&
        meta.gateway_generation === lifecycle.gateway_generation && this.device(device)?.device_generation === generation &&
        row.provider === registration.provider && row.token_revision === registration.token_revision &&
        row.token_key_version === registration.token_key_version && row.registered_at === registration.registered_at &&
        buffersEqual(row.token_nonce, registration.token_nonce) && buffersEqual(row.token_ciphertext, registration.token_ciphertext);
    };
    if (!fence()) return retry;
    let result: import("./push").PushDeliveryResult;
    if (target.provider === "apns") {
      const config = readApnsConfiguration(this.env);
      if (!config) return retry;
      const hash = await apnsConfigurationHash(config);
      const sender = new ApnsClient({ environment: config.environment, topic: config.topic, configurationHash: hash,
        isCurrent: () => fence() && sameApnsConfiguration(config, readApnsConfiguration(this.env)),
        issue: async () => {
          if (!fence()) throw Error("alert_superseded");
          const namespace = this.env.APNS_PROVIDER_CREDENTIALS, owner = namespace.idFromName(APNS_PROVIDER_OWNER);
          const input = { ownerId: owner.toString(), configurationHash: hash, operation: "issue" as const, nonce: randomSecret(), expiresAt: Date.now() + 10000 };
          const proof = await signApnsProviderProof(input, this.env);
          if (!fence()) throw Error("alert_superseded");
          return namespace.get(owner).issue(input, proof);
        } });
      result = await sender.sendServerAlert(target, payload, { expiresAt: Date.now() + 60000, requestId: crypto.randomUUID() });
    } else if (target.provider === "unifiedpush") {
      const environment = this.env as Env & WebPushEnvironment;
      const source = environment.WEBPUSH_VAPID_JWK, subject = environment.WEBPUSH_VAPID_SUBJECT;
      result = await new WebPushClient({ environment, isCurrent: () => fence() && environment.WEBPUSH_VAPID_JWK === source && environment.WEBPUSH_VAPID_SUBJECT === subject }).sendServerAlert(target.token, payload);
    } else {
      const snapshot = this.fcmCredentialSnapshot();
      const sender = new FcmClient({ serviceAccountJson: this.env.FCM_SERVICE_ACCOUNT_JSON, credentialRevision: this.env.FCM_CREDENTIAL_REVISION,
        androidPackageName: Reflect.get(this.env, "FCM_ANDROID_PACKAGE"),
        isCurrent: () => fence() && snapshot.source === Reflect.get(this.env, "FCM_SERVICE_ACCOUNT_JSON") && snapshot.revision === Reflect.get(this.env, "FCM_CREDENTIAL_REVISION") && snapshot.androidPackageName === Reflect.get(this.env, "FCM_ANDROID_PACKAGE") });
      result = await sender.sendServerAlert(target.fid, payload);
    }
    if (result.whenSettled) this.ctx.waitUntil(result.whenSettled);
    return result;
  }

  private mailboxPersonalityValue?: MailboxPersonality;
  private mailboxPersonality(): MailboxPersonality {
    const relay = this;
    return this.mailboxPersonalityValue ??= new MailboxPersonality({
      ctx: this.ctx, get env() { return relay.env; },
      get erased() { return relay.erased; },
      get tombstone() { return relay.tombstone; },
      get cloudBudgetValue() { return relay.cloudBudgetValue; },
      set cloudBudgetValue(value) { relay.cloudBudgetValue = value; },
      cloudPlan: (...args) => this.cloudPlan(...args),
      cloudBudget: (...args) => this.cloudBudget(...args),
      cloudStoredBytes: (...args) => this.cloudStoredBytes(...args),
      configureServerAlerts: (...args) => this.configureServerAlerts(...args),
      admitBootMailbox: (...args) => this.admitBootMailbox(...args),
      serverAlerts: (...args) => this.serverAlerts(...args),
      scheduleMailboxAlarm: (...args) => this.scheduleMailboxAlarm(...args),
      deleteMailbox: () => this.deleteMailbox(),
      sendMailboxWake: (...args) => this.sendMailboxWake(...args),
    });
  }

  private addCodeStore(): AddAutoRendezvous {
    return this.mailboxPersonality().addCodeStore();
  }

  async addCodeWorkAvailable(): Promise<void> {
    return this.mailboxPersonality().addCodeWorkAvailable();
  }

  private async addCodeSchedule(box: AddCodeRendezvous): Promise<void> {
    return this.mailboxPersonality().addCodeSchedule(box);
  }

  private addCodeScope(origin: string): void {
    return this.mailboxPersonality().addCodeScope(origin);
  }

  async addCodeReadAdmission(origin: string, ip: import("./mailbox/add-code-quota").AddressIds) {
    return this.mailboxPersonality().addCodeReadAdmission(origin, ip);
  }

  async addCodeMember(frame: unknown, principal: AddCodePrincipal, origin: string) {
    return this.mailboxPersonality().addCodeMember(frame, principal, origin);
  }

  async addCodePublic(request: Request, account?: string): Promise<Response> {
    return this.mailboxPersonality().addCodePublic(request, account);
  }

  private autoTickets(): AutoTicketTransport {
    return this.mailboxPersonality().autoTickets();
  }

  async addAutoTerminalStatus(group: string, origin: string) {
    return this.mailboxPersonality().addAutoTerminalStatus(group, origin);
  }

  async addAutoReadAdmission(origin: string, ip: import("./mailbox/add-code-quota").AddressIds) {
    return this.mailboxPersonality().addAutoReadAdmission(origin, ip);
  }

  async addAutoControl(origin: string, binding: string, lease: import("./mailbox/add-auto-control").AutoLease) {
    return this.mailboxPersonality().addAutoControl(origin, binding, lease);
  }

  async addAutoMember(frame: unknown, principal: AddCodePrincipal, origin: string) {
    return this.mailboxPersonality().addAutoMember(frame, principal, origin);
  }

  async addAutoPublic(request: Request, account?: string): Promise<Response> {
    return this.mailboxPersonality().addAutoPublic(request, account);
  }

  private async drainAddCodeCleanup(): Promise<void> {
    return this.mailboxPersonality().drainAddCodeCleanup();
  }

  async addCodeDeleteBinding(origin: string, binding: string): Promise<void> {
    return this.mailboxPersonality().addCodeDeleteBinding(origin, binding);
  }

  private witness(): HostedLedgerWitness {
    return this.mailboxPersonality().witness();
  }

  getBindingMode(): "legacy" | "e2e_v1" {
    return this.mailboxPersonality().getBindingMode();
  }

  async initializeMailbox(input: Provisioning): Promise<void> {
    return this.mailboxPersonality().initializeMailbox(input);
  }

  private mailbox(): MailboxTransport {
    return this.mailboxPersonality().mailbox();
  }

  setMailboxPushTarget(sessionId: string, target: MailboxPushTarget | null): void {
    return this.mailboxPersonality().setMailboxPushTarget(sessionId, target);
  }

  async deleteMailbox(): Promise<void> {
    return this.mailboxPersonality().deleteMailbox();
  }

  async reapIdleMailbox(): Promise<boolean> {
    return this.mailboxPersonality().reapIdleMailbox();
  }

  private recordBootAllocation(owner: BootAllocationOwner): void {
    return this.mailboxPersonality().recordBootAllocation(owner);
  }

  private async retireBootMailboxAllocation(): Promise<void> {
    return this.mailboxPersonality().retireBootMailboxAllocation();
  }

  private async sendMailboxWake(job: WakeJob): Promise<boolean | import("./push").PushDeliveryResult> {
    // Delivery targets are public-provider routing credentials, never previews.
    const target = this.mailbox().box.pushTarget(job.payload.device);
    if (!target) return true;
    const epoch = job.payload.epoch;
    const current = () => this.getBindingMode() === "e2e_v1" && operationDeploymentMode(this.env) === "serving" &&
      this.mailbox().box.currentList()?.body.epoch === epoch &&
      JSON.stringify(this.mailbox().box.pushTarget(job.payload.device)) === JSON.stringify(target);
    if (!current()) return false;
    if (target.provider === "unifiedpush") {
      const result = await new WebPushClient({ environment: this.env as Env & WebPushEnvironment, isCurrent: current }).sendMailbox(target.token, job.payload);
      if (result.whenSettled) this.ctx.waitUntil(result.whenSettled);
      if (result.outcome === "permanent_invalid_target") this.mailbox().box.dropPushTarget(job.payload.device, target);
      return result;
    }
    if (target.provider === "apns") {
      const configuration = readApnsConfiguration(this.env);
      if (!configuration) return false;
      const configurationHash = await apnsConfigurationHash(configuration);
      const sender = new ApnsClient({ environment: configuration.environment, topic: configuration.topic, configurationHash,
        isCurrent: () => current() && sameApnsConfiguration(configuration, readApnsConfiguration(this.env)),
        issue: async () => {
          if (!current()) throw new MailboxError("temporarily_unavailable", 503);
          const namespace = this.env.APNS_PROVIDER_CREDENTIALS, owner = namespace.idFromName(APNS_PROVIDER_OWNER);
          const input = { ownerId: owner.toString(), configurationHash, operation: "issue" as const, nonce: randomSecret(), expiresAt: Date.now() + 10000 };
          const proof = await signApnsProviderProof(input, this.env);
          if (!current()) throw new MailboxError("temporarily_unavailable", 503);
          return namespace.get(owner).issue(input, proof);
        } });
      const result = await sender.sendMailbox(target, job.payload, job.notify, { expiresAt: job.expires, requestId: crypto.randomUUID() });
      if (result.whenSettled) this.ctx.waitUntil(result.whenSettled);
      if (result.outcome === "permanent_invalid_target") this.mailbox().box.dropPushTarget(job.payload.device, target);
      return result;
    }
    const snapshot = this.fcmCredentialSnapshot();
    const sender = new FcmClient({ serviceAccountJson: this.env.FCM_SERVICE_ACCOUNT_JSON,
      credentialRevision: this.env.FCM_CREDENTIAL_REVISION, androidPackageName: Reflect.get(this.env, "FCM_ANDROID_PACKAGE"),
      isCurrent: () => current() && snapshot.source === Reflect.get(this.env, "FCM_SERVICE_ACCOUNT_JSON") &&
        snapshot.revision === Reflect.get(this.env, "FCM_CREDENTIAL_REVISION") &&
        snapshot.androidPackageName === Reflect.get(this.env, "FCM_ANDROID_PACKAGE") });
    const result = await sender.sendMailbox(target.fid, job.payload, job.notify);
    if (result.whenSettled) this.ctx.waitUntil(result.whenSettled);
    if (result.outcome === "permanent_invalid_target") this.mailbox().box.dropPushTarget(job.payload.device, target);
    return result;
  }

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    autoTitleLog("observed", "configuration", undefined, env.RELAY_AUTO_TITLE_ENABLED === "true");
    console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: addCodeEnabled(env) }));
    console.log(JSON.stringify({ code: "add_auto.negotiate.progress", phase: "r7_creation_enabled", mode: "unavailable", count: Number(autoEnabled(env)) }));
    console.log(JSON.stringify({ code: "add_auto.negotiate.progress", phase: "r6_creation_enabled", mode: "unavailable", count: Number(addCodeEnabled(env)) }));
    this.operationControl = new OperationControl(ctx.storage, env, () => this.storedOperationIdentity(), undefined,
      () => this.operationMaintenanceCoverageComplete());
    ctx.blockConcurrencyWhile(async () => {
      if (this.getBindingMode() === "e2e_v1") return;
      // Inspection in quarantine must not migrate, recover or schedule work.
      if (isOperationQuarantine(env)) return;
      if (!tableExists(ctx.storage.sql, "gateway_tombstones")) return;
      const storedTombstone = ctx.storage.sql
        .exec<{ gateway_id: string; gateway_generation: string }>(
          `SELECT gateway_id, gateway_generation FROM gateway_tombstones
           WHERE singleton = 1`,
        )
        .toArray()[0];
      if (storedTombstone === undefined) {
        this.migrate();
        this.recoverAlarmClaim();
        this.recoverInterruptedMediaAttempts();
        await this.scheduleNextAlarm();
        return;
      }
      this.addGatewayTombstoneColumns();
      this.recordGatewayTombstoneSchema();
      if (tableExists(ctx.storage.sql, "gateway_meta") && tableExists(ctx.storage.sql, "device_push_registrations")
      ) {
        this.addOperationalKeyColumns();
        this.addFingerprintKeyColumns();
      }
      this.schemaReady = true;
      const tombstone = ctx.storage.sql
        .exec<{
          gateway_id: string;
          gateway_generation: string;
          account_id: string | null;
          account_generation: string | null;
          operation_id: string | null;
          terminal_proof_json: string | null;
        }>(
          `SELECT gateway_id, gateway_generation, account_id,
                  account_generation, operation_id, terminal_proof_json
             FROM gateway_tombstones
           WHERE singleton = 1`,
        )
        .toArray()[0];
      if (tombstone !== undefined) {
        this.erased = true;
        this.tombstone = {
          state: "TOMBSTONED",
          gatewayId: tombstone.gateway_id,
          gatewayGeneration: tombstone.gateway_generation,
          accountId: tombstone.account_id,
          accountGeneration: tombstone.account_generation,
          operationId: tombstone.operation_id,
          terminalProof: parseStoredTerminalGatewayProof(
            tombstone.terminal_proof_json,
          ),
        };
        await this.reconcileAlarm();
        return;
      }
      this.migrate();
      this.recoverAlarmClaim();
      this.recoverInterruptedMediaAttempts();
      await this.scheduleNextAlarm();
    });
  }

  private storedOperationIdentity(): OperationIdentity | null {
    const intent = this.ctx.storage.kv.get<OperationIdentity>("gateway-operation-admission:v1");
    if (intent !== undefined && (!validOperationIdentity(intent) || intent.kind !== "gateway")) {
      throw new Error("operation_identity_unknown");
    }
    for (
      const table of ["gateway_meta", "gateway_tombstones", "media_admission_epochs"]
    ) {
      if (!tableExists(this.ctx.storage.sql, table)) continue;
      const columns = this.ctx.storage.sql.exec<{ name: string }>(
        `PRAGMA table_info(${table})`,
      ).toArray();
      if (!["account_id", "account_generation", "gateway_id", "gateway_generation"]
          .every((name) => columns.some((column) => column.name === name))) return null;
      const row = this.ctx.storage.sql.exec<{
        account_id: string; account_generation: string; gateway_id: string; gateway_generation: string;
      }>(`SELECT account_id,account_generation,gateway_id,gateway_generation FROM ${table} WHERE singleton=1`,
      ).toArray()[0];
      if (row === undefined) continue;
      const access = { accountId: row.account_id, accountGeneration: row.account_generation,
        gatewayId: row.gateway_id, gatewayGeneration: row.gateway_generation };
      if (!validGatewayAccess(access)) return null;
      const identity: OperationIdentity = { kind: "gateway", ...access };
      if (intent !== undefined && !sameOperationIdentity(intent, identity)) {
        throw new Error("operation_identity_unknown");
      }
      return identity;
    }
    return intent ?? null;
  }

  private assertOperationIdentity(identity: OperationIdentity): void {
    if (identity.kind !== "gateway" ||
        !sameOperationIdentity(identity, this.storedOperationIdentity()!)) {
      throw new Error("operation_identity_mismatch");
    }
  }

  private assertOperationServing(): void {
    const permit = this.operationContext.getStore();
    if (permit === undefined) this.operationControl.admission();
    else this.operationControl.recheck(permit);
  }

  private checkOperationContext(): void {
    const permit = this.operationContext.getStore();
    if (permit !== undefined) this.operationControl.recheck(permit);
  }

  private operationServingAvailable(): boolean {
    try { this.assertOperationServing(); return true; }
    catch { return false; }
  }

  private async withOperationServing<T>(
    work: () => Promise<T>,
    purpose: Parameters<OperationControl["beginIo"]>[0] = "mutation",
    provisionalIdentity?: OperationIdentity,
  ): Promise<T> {
    if (this.getBindingMode() === "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    registerRetentionGuards(this.ctx.storage.sql,this.ctx.storage.kv);
    const permit = this.operationContext.getStore() ?? this.operationControl.admission(provisionalIdentity);
    this.operationControl.recheck(permit);
    if (provisionalIdentity !== undefined && this.storedOperationIdentity() === null) {
      // Bind first preparation before crypto yields, so an operator can fence it.
      this.ctx.storage.kv.put("gateway-operation-admission:v1", provisionalIdentity);
    }
    const hold = this.operationControl.beginIo(purpose, provisionalIdentity);
    return withCleanupBudget(() => withSqlBudget("fetch", () => this.operationContext.run(permit, async () => {
      try {
        const result = await work();
        try {
          this.operationControl.recheck(permit);
        } catch (error) {
          if (result instanceof Response && result.body !== null) {
            await result.body.cancel(error);
          }
          throw error;
        }
        return result;
      } finally {
        this.operationControl.settleIo(hold);
      }
    })));
  }

  /** Cleanup owns work without gaining a serving permit, including while retired. */
  private async withOperationMaintenance<T>(
    work: () => Promise<T>,
    access?: GatewayAccess,
    remoteEffect = false,
  ): Promise<T> {
    registerRetentionGuards(this.ctx.storage.sql,this.ctx.storage.kv);
    if (isOperationQuarantine(this.env)) {
      throw new Error("operation_quarantined");
    }
    const identity = this.storedOperationIdentity() ?? (access !== undefined && validGatewayAccess(access)
      ? { kind: "gateway" as const, accountId: access.accountId, accountGeneration: access.accountGeneration,
        gatewayId: access.gatewayId, gatewayGeneration: access.gatewayGeneration } : null);
    // Empty alarm/socket callbacks and invalid inputs have no mutable work.
    if (identity === null) return work();
    const hold = this.operationControl.beginMaintenanceIo("mutation", identity);
    let uncertain = false;
    try { return await withCleanupBudget(work); }
    catch (error) { uncertain = remoteEffect; throw error; }
    finally {
      if (uncertain) this.operationControl.abandonIo(hold);
      else this.operationControl.settleIo(hold);
    }
  }

  private operationMaintenanceCoverageComplete(): boolean {
    // Local source coverage only. The operator must separately qualify inventory.
    // Do not call inspectOperation here: its core snapshot uses this callback.
    try {
      const sql = this.ctx.storage.sql;
      if (this.tombstone !== null) return this.tombstonedCoverageComplete();
      if (
        !tableExists(sql, "_sql_schema_migrations") ||
          sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version !== 19 || !this.cloudHistorySchemaCurrent() ||
        !GATEWAY_PAYLOAD_TABLES.every((table) => tableExists(sql, table))
      ) return false;
      const identity = this.storedOperationIdentity();
      if (identity === null || !this.inspectOperationalKeyUsage(identity).operationalKeysKnown ||
        !this.inspectFingerprintKeyUsage(identity).fingerprintKeysKnown
      ) return false;
      return sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_object_writes WHERE state IN ('IN_PROGRESS','WRITE_UNKNOWN') OR writer_may_exist=1",
      ).one().count === 0 && sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_object_writes w LEFT JOIN media_objects o ON o.media_id=w.media_id WHERE o.media_id IS NULL",
      ).one().count === 0 && sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM push_deliveries WHERE lease_id IS NOT NULL",
      ).one().count === 0;
    } catch {
      return false;
    }
  }

  /** A committed tombstone is the purge result, not a broken object: payload
   * rows were deleted inside that transaction, sockets were closed and nothing
   * new can be admitted, so an erased gateway owes no outstanding work and must
   * not become a permanent `UNAVAILABLE` that no scoped control can ever drain.
   * An erased gateway never had to reach schema 16 — a deletion wake tombstones
   * an uninitialized object without creating its payload schema. Coverage still
   * requires a structurally sound, identity-consistent record, and any payload
   * table that did survive must hold no outstanding work. */
  private tombstonedCoverageComplete(): boolean {
    const tombstone = this.tombstone;
    const sql = this.ctx.storage.sql;
    if (
      tombstone === null || tombstone.state !== "TOMBSTONED" ||
      !tableExists(sql, "gateway_tombstones")
    ) return false;
    const identity = this.storedOperationIdentity();
    if (
      identity === null || identity.kind !== "gateway" ||
      identity.gatewayId !== tombstone.gatewayId ||
      identity.gatewayGeneration !== tombstone.gatewayGeneration ||
      (tombstone.accountId !== null &&
        (identity.accountId !== tombstone.accountId ||
          identity.accountGeneration !== tombstone.accountGeneration))
    ) return false;
    // Structural soundness: an initialized object keeps every payload table it
    // ever created (a dropped table is a broken object, not an erased one), and
    // an uninitialized object has none of them.
    const initialized = tableExists(sql, "_sql_schema_migrations");
    const present = TOMBSTONE_STRUCTURAL_TABLES.map((table) => tableExists(sql, table));
    if (initialized ? !present.every(Boolean) : present.some(Boolean)) return false;
    const outstanding = (table: string, where: string): boolean =>
      tableExists(sql, table) &&
      sql.exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table} ${where}`).one().count !== 0;
    return !outstanding(
      "media_object_writes",
      "WHERE state IN ('IN_PROGRESS','WRITE_UNKNOWN') OR writer_may_exist=1",
    ) && !outstanding("push_deliveries", "WHERE lease_id IS NOT NULL");
  }

  changeOperation(input: Parameters<OperationControl["change"]>[0]) {
    if (input.action === "resume" && this.drainOperation(input.identity).state !== "DRAINED") {
      return { ok: false as const, code: "drain_pending" as const };
    }
    const result = this.operationControl.change(input);
    if (result.ok && input.action !== "resume") this.closeAllSockets();
    return result;
  }

  inspectOperation(identity: OperationIdentity) {
    this.assertOperationIdentity(identity);
    const sql = this.ctx.storage.sql;
    const version = tableExists(sql, "_sql_schema_migrations")
      ? sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version
      : null;
    const knownSchema = version === 19 && this.cloudHistorySchemaCurrent();
    const counts: Record<string, number> = {};
    const keyVersions: Record<string, { version: number; count: number }[]> = {};
    try {
      if (knownSchema) {
        for (const table of GATEWAY_PAYLOAD_TABLES) {
          if (!tableExists(sql, table)) {
          return { identity, schemaVersion: version, knownSchema: false,
            control: this.operationControl.inspect(), counts: null, keyVersions: null };
        }
          // Operator tuples are closed. Private cleanup metadata is covered by
          // schema checks and the retained ledger, without adding wire keys.
          if (table === "retention_push_counts" || table === "retention_admission" || table === "history_gap_counts" || table === "retention_cleanup" || table === "retention_deleted_channels" || table === "retention_push_backfills" || table === "retention_push_supersessions") continue;
          counts[table] = sql.exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM ${table}`,
          ).one().count;
        }
        for (
          const [table, column] of [["messages", "key_version"], ["inbound_queue", "key_version"],
        ["app_events", "key_version"], ["app_prompts", "key_version"], ["media_actions", "key_version"],
        ["media_objects", "envelope_key_version"]]
        ) {
          const groups = sql.exec<{ version: number; count: number }>(
          `SELECT ${column} AS version,COUNT(*) AS count FROM ${table} WHERE ${column} IS NOT NULL GROUP BY ${column} ORDER BY ${column} LIMIT 33`,
          ).toArray();
          if (
            groups.length > 32 ||
            groups.some((group) =>
            !Number.isSafeInteger(group.version) || group.version <= 0 ||
            !Number.isSafeInteger(group.count) || group.count < 0
            )
          ) {
          return { identity, schemaVersion: version, knownSchema: false,
            control: this.operationControl.inspect(), counts: null, keyVersions: null };
        }
          keyVersions[table!] = groups;
        }
      counts.unknown_media_operations = sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_object_writes WHERE state IN ('IN_PROGRESS','WRITE_UNKNOWN') OR writer_may_exist=1",
      ).one().count;
      counts.orphan_media_operations = sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_object_writes w LEFT JOIN media_objects o ON o.media_id=w.media_id WHERE o.media_id IS NULL",
      ).one().count;
      counts.push_leases = sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM push_deliveries WHERE lease_id IS NOT NULL",
      ).one().count;
      }
    } catch {
      return { identity, schemaVersion: version, knownSchema: false,
        control: this.operationControl.inspect(), counts: null, keyVersions: null };
    }
    return { identity, schemaVersion: version, knownSchema, control: this.operationControl.inspect(),
      counts: knownSchema ? counts : null, keyVersions: knownSchema ? keyVersions : null };
  }

  /** Private bounded metadata read. It never admits, repairs, or schedules. */
  async inspectOperationHealth(
    identity: OperationIdentity,
  ): Promise<OperationHealthEnvelope<GatewayHealthEvidenceV1>> {
    const startedAt = Date.now();
    let minimumCompletionAt = startedAt;
    let schemaVersion: number | null = null;
    let schemaStatus: "SUPPORTED" | "UNSUPPORTED" = "UNSUPPORTED";
    let actualIdentity: OperationIdentity | null = null;
    const finish = (
      state: "KNOWN" | "UNKNOWN",
      evidence: GatewayHealthEvidenceV1 | null,
    ): OperationHealthEnvelope<GatewayHealthEvidenceV1> => {
      const completedAt = Date.now();
      const soundClock = isSaneHealthInteger(startedAt) &&
        isSaneHealthInteger(completedAt) &&
        isSaneHealthInteger(minimumCompletionAt) &&
        completedAt >= startedAt && completedAt >= minimumCompletionAt;
      const sourceObservationAt = isSaneHealthInteger(completedAt)
        ? completedAt
        : 0;
      const envelope: OperationHealthEnvelope<GatewayHealthEvidenceV1> = {
        version: 1,
        objectKind: "gateway",
        state: soundClock ? state : "UNKNOWN",
        identity: actualIdentity,
        schemaVersion,
        schemaStatus,
        sourceObservationAt,
        evidence: soundClock && state === "KNOWN" ? evidence : null,
        inventoryQualified: false,
        providerProof: false,
      };
      if (boundedHealthEnvelope(envelope)) return envelope;
      return { ...envelope, state: "UNKNOWN", evidence: null };
    };

    try {
      if (
        !validOperationIdentity(identity) || identity.kind !== "gateway" ||
        this.env.GATEWAY_RELAY.idFromName(identity.gatewayId).toString() !==
          this.ctx.id.toString()
      ) return finish("UNKNOWN", null);
      const sql = this.ctx.storage.sql;
      if (!tableExists(sql, "_sql_schema_migrations")) {
        return finish("UNKNOWN", null);
      }
      const version = sql.exec<{ version: number }>(
        "SELECT MAX(version) AS version FROM _sql_schema_migrations",
      ).one().version;
      schemaVersion = isSaneHealthInteger(version) ? version : null;
      if (
        schemaVersion !== 19 || !this.cloudHistorySchemaCurrent() ||
        !exactHealthSchema(sql, { ...GATEWAY_HEALTH_SCHEMA_COLUMNS, retention_push_counts: PUSH_COUNT_COLUMNS })
      ) return finish("UNKNOWN", null);
      schemaStatus = "SUPPORTED";
      actualIdentity = this.operationHealthIdentity(identity);

      const observedAt = startedAt;
      if (
        !isSaneHealthInteger(observedAt) ||
        !this.operationHealthExpiriesValid()
      ) return finish("UNKNOWN", null);
      const promptReservations = this.promptReservations();
      const ordinaryQuotaValues = {
        active_devices: sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM devices
           WHERE revoked_at IS NULL AND expires_at > ?`,
          observedAt,
        ).one().count,
        app_event_slots: this.history().activeCount() + promptReservations.slots,
        channels: this.count("channels"),
        device_records: this.count("devices"),
        inbound_queue_rows: this.count("inbound_queue"),
        logical_user_actions: this.countLogicalUserActions(observedAt),
        outbound_requests: this.outboundRequestCount(),
        undelivered_bytes: this.history().activeBytes(),
      } as const;
      if (
        !isSaneHealthInteger(promptReservations.slots) ||
        !isSaneHealthInteger(promptReservations.bytes) ||
        Object.values(ordinaryQuotaValues).some((value) =>
          !isSaneHealthInteger(value)
        )
      ) return finish("UNKNOWN", null);

      const media = this.operationHealthMediaInventory();
      const quota = (
        metric: GatewayQuotaHealth["metric"],
        used: number | null,
        limit: number,
      ): GatewayQuotaHealth => ({
        metric,
        state: used === null ? "UNKNOWN" : "KNOWN",
        used,
        limit,
      });
      const quotaValues: Record<GatewayQuotaHealth["metric"], {
        used: number | null;
        limit: number;
      }> = {
        inbound_queue_rows: { used: ordinaryQuotaValues.inbound_queue_rows, limit: MAX_INBOUND_QUEUE },
        logical_user_actions: { used: ordinaryQuotaValues.logical_user_actions, limit: MAX_RETAINED_RECEIPTS },
        app_event_slots: { used: ordinaryQuotaValues.app_event_slots, limit: MAX_APP_EVENTS },
        undelivered_bytes: { used: ordinaryQuotaValues.undelivered_bytes, limit: MAX_UNDELIVERED_BYTES },
        unreferenced_media_objects: { used: media?.unreferenced_count ?? null, limit: MAX_UNREFERENCED_MEDIA_OBJECTS },
        unreferenced_media_bytes: { used: media?.unreferenced_bytes ?? null, limit: MAX_UNREFERENCED_MEDIA_BYTES },
        referenced_media_objects: { used: media?.referenced_count ?? null, limit: MAX_REFERENCED_MEDIA_OBJECTS },
        referenced_media_bytes: { used: media?.referenced_bytes ?? null, limit: MAX_REFERENCED_MEDIA_BYTES },
        outbound_requests: { used: ordinaryQuotaValues.outbound_requests, limit: MAX_RETAINED_RECEIPTS },
        retained_events:{used:this.history().retainedUsage().events,limit:MAX_RETAINED_EVENTS},
        retained_receipts:{used:this.history().retainedReceipts(),limit:MAX_RETAINED_RECEIPTS},
        retained_bytes:{used:this.history().retainedUsage().bytes,limit:MAX_RETAINED_BYTES},
        channels: { used: ordinaryQuotaValues.channels, limit: MAX_CHANNELS_PER_GATEWAY },
        device_records: { used: ordinaryQuotaValues.device_records, limit: MAX_DEVICE_RECORDS_PER_GATEWAY },
        active_devices: { used: ordinaryQuotaValues.active_devices, limit: MAX_DEVICES_PER_GATEWAY },
      };
      const quotas = GATEWAY_QUOTA_METRICS.map((metric) =>
        quota(metric, quotaValues[metric].used, quotaValues[metric].limit)
      );

      const push = sql.exec<{
        pending_count: number;
        joined_count: number;
        invalid_attempt_count: number;
        invalid_event_created_at: number;
        attempt_sum: number;
        attempt_max: number;
        oldest_created_at: number | null;
        newest_created_at: number | null;
        lease_count: number;
      }>(`SELECT COUNT(*) AS pending_count,
          COALESCE(SUM(CASE WHEN event.sequence IS NOT NULL THEN 1 ELSE 0 END),0)
            AS joined_count,
          COALESCE(SUM(CASE WHEN typeof(delivery.attempt_count)!='integer'
            OR delivery.attempt_count<0 THEN 1 ELSE 0 END),0)
            AS invalid_attempt_count,
          COALESCE(SUM(CASE WHEN event.sequence IS NOT NULL AND
            (typeof(event.created_at)!='integer' OR event.created_at<0)
            THEN 1 ELSE 0 END),0) AS invalid_event_created_at,
          COALESCE(SUM(delivery.attempt_count),0) AS attempt_sum,
          COALESCE(MAX(delivery.attempt_count),0) AS attempt_max,
          MIN(event.created_at) AS oldest_created_at,
          MAX(event.created_at) AS newest_created_at,
          COALESCE(SUM(delivery.lease_id IS NOT NULL),0) AS lease_count
        FROM push_deliveries AS delivery
        LEFT JOIN app_events AS event
          ON event.sequence=delivery.event_sequence`).one();
      const admissions = sql.exec<{
        provider: string;
        not_before: number;
        failure_count: number;
      }>(`SELECT provider,not_before,failure_count
          FROM push_provider_admission ORDER BY provider LIMIT 4`).toArray();
      const coverageRows = sql.exec<{
        singleton: number;
        coverage_started_at: number;
        history_complete: number;
        qualified_at: number | null;
        qualification_ref_sha256: string | null;
      }>(`SELECT singleton,coverage_started_at,history_complete,qualified_at,
                 qualification_ref_sha256
            FROM push_failure_coverage LIMIT 2`).toArray();
      const failures = sql.exec<{
        retained_count: number;
        matched_generation_count: number;
        invalid_count: number;
        active_count: number;
        failed_rows: number;
        last_failure_at: number | null;
      }>(`SELECT COUNT(*) AS retained_count,
          COALESCE(SUM(CASE WHEN device.device_id IS NOT NULL THEN 1 ELSE 0 END),0)
            AS matched_generation_count,
          COALESCE(SUM(CASE
            WHEN typeof(failure.failed_target_revision)!='integer'
              OR failure.failed_target_revision<=0
              OR typeof(failure.failed_rows)!='integer'
              OR failure.failed_rows<=0 OR failure.failed_rows>?
              OR typeof(failure.last_failure_at)!='integer'
              OR failure.last_failure_at<0 OR failure.last_failure_at>?
              OR failure.last_failure_at<(
                SELECT coverage_started_at FROM push_failure_coverage
                WHERE singleton=1)
              OR (failure.cleared_at IS NULL) !=
                 (failure.clear_target_revision IS NULL)
              OR (failure.cleared_at IS NOT NULL AND
                 (typeof(failure.cleared_at)!='integer'
                  OR failure.cleared_at<failure.last_failure_at
                  OR failure.cleared_at>?
                  OR typeof(failure.clear_target_revision)!='integer'
                  OR failure.clear_target_revision<=failure.failed_target_revision))
            THEN 1 ELSE 0 END),0) AS invalid_count,
          COALESCE(SUM(CASE WHEN failure.cleared_at IS NULL
            AND device.revoked_at IS NULL AND device.expires_at>?
            THEN 1 ELSE 0 END),0) AS active_count,
          COALESCE(SUM(CASE WHEN failure.cleared_at IS NULL
            AND device.revoked_at IS NULL AND device.expires_at>?
            THEN failure.failed_rows ELSE 0 END),0) AS failed_rows,
          MAX(CASE WHEN failure.cleared_at IS NULL
            AND device.revoked_at IS NULL AND device.expires_at>?
            THEN failure.last_failure_at ELSE NULL END) AS last_failure_at
        FROM push_terminal_failure_state AS failure
        LEFT JOIN devices AS device ON device.device_id=failure.device_id
          AND device.device_generation=failure.device_generation`,
        MAX_APP_EVENTS,
        observedAt,
        observedAt,
        observedAt,
        observedAt,
        observedAt,
      ).one();
      if (
        admissions.length !== 3 || admissions[0]!.provider !== "apns" || admissions[1]!.provider !== "fcm" || admissions[2]!.provider !== "unifiedpush" ||
        push.joined_count !== push.pending_count ||
        push.invalid_attempt_count !== 0 ||
        push.invalid_event_created_at !== 0 ||
        !isSaneHealthInteger(push.pending_count) ||
        !isSaneHealthInteger(push.joined_count) ||
        !isSaneHealthInteger(push.invalid_attempt_count) ||
        !isSaneHealthInteger(push.invalid_event_created_at) ||
        !isSaneHealthInteger(push.attempt_sum) ||
        !isSaneHealthInteger(push.attempt_max) ||
        !isSaneHealthInteger(push.lease_count) ||
        push.lease_count > push.pending_count ||
        admissions.some(row => !isSaneHealthInteger(row.not_before) || !isSaneHealthInteger(row.failure_count))
      ) return finish("UNKNOWN", null);
      const coverage = coverageRows[0];
      if (
        coverageRows.length !== 1 || coverage === undefined ||
        coverage.singleton !== 1 ||
        !isSaneHealthInteger(coverage.coverage_started_at) ||
        coverage.coverage_started_at > observedAt ||
        (coverage.history_complete !== 0 && coverage.history_complete !== 1) ||
        (coverage.history_complete === 0
          ? coverage.qualified_at !== null ||
            coverage.qualification_ref_sha256 !== null
          : !isSaneHealthInteger(coverage.qualified_at) ||
            coverage.qualified_at < coverage.coverage_started_at ||
            coverage.qualified_at > observedAt ||
            typeof coverage.qualification_ref_sha256 !== "string" ||
            coverage.qualification_ref_sha256 !==
              PUSH_FAILURE_CREATION_QUALIFICATION_REF) ||
        !isSaneHealthInteger(failures.retained_count) ||
        failures.retained_count > MAX_DEVICE_RECORDS_PER_GATEWAY ||
        failures.matched_generation_count !== failures.retained_count ||
        !isSaneHealthInteger(failures.invalid_count) ||
        failures.invalid_count !== 0 ||
        !isSaneHealthInteger(failures.active_count) ||
        failures.active_count > failures.retained_count ||
        !isSaneHealthInteger(failures.failed_rows) ||
        (failures.active_count === 0
          ? failures.failed_rows !== 0 || failures.last_failure_at !== null
          : failures.failed_rows < failures.active_count ||
            !isSaneHealthInteger(failures.last_failure_at) ||
            failures.last_failure_at > observedAt)
      ) return finish("UNKNOWN", null);

      const writers = sql.exec<{
        unresolved_count: number;
        oldest_created_at: number | null;
        newest_created_at: number | null;
        invalid_created_at: number;
      }>(`SELECT COUNT(*) AS unresolved_count,
          MIN(created_at) AS oldest_created_at,
          MAX(created_at) AS newest_created_at,
          COALESCE(SUM(CASE WHEN typeof(created_at)!='integer' OR created_at<0
            THEN 1 ELSE 0 END),0) AS invalid_created_at
        FROM media_object_writes
        WHERE state IN ('IN_PROGRESS','WRITE_UNKNOWN') OR writer_may_exist=1`)
        .one();
      if (
        !isSaneHealthInteger(writers.unresolved_count) ||
        !isSaneHealthInteger(writers.invalid_created_at) ||
        writers.invalid_created_at !== 0
      ) return finish("UNKNOWN", null);

      const alarmBefore = this.currentAlarmEvidence();
      const alarmRaw = this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY);
      const lifecycleBefore = JSON.stringify(this.operationHealthIdentity(identity));
      const metaBefore = sql.exec("SELECT state,revision FROM gateway_meta WHERE singleton=1").toArray();
      const storedAt = await this.ctx.storage.getAlarm();
      const readAt = Date.now();
      const drift = alarmRaw !== this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY) ||
        lifecycleBefore !== JSON.stringify(this.operationHealthIdentity(identity)) ||
        JSON.stringify(metaBefore) !== JSON.stringify(sql.exec("SELECT state,revision FROM gateway_meta WHERE singleton=1").toArray()) ||
        (alarmBefore !== null && this.currentAlarmEvidence() === null);
      const projection = drift || alarmBefore === null || alarmBefore.updatedAt > readAt
        ? null : alarmProjection(alarmBefore);
      const alarmState = alarmHealth(projection, storedAt, readAt);
      const alarmComplete = alarmCoverageComplete(projection, storedAt, readAt);
      const controlDrain = this.operationControl.drainStatus();
      const completedAtBound = Date.now();
      minimumCompletionAt = completedAtBound;
      const oldestPush = push.oldest_created_at;
      const newestPush = push.newest_created_at;
      const oldestWriter = writers.oldest_created_at;
      const newestWriter = writers.newest_created_at;
      if (
        !isSaneHealthInteger(readAt) || readAt < startedAt ||
        !isSaneHealthInteger(completedAtBound) || completedAtBound < readAt ||
        (storedAt !== null && !isSaneHealthInteger(storedAt)) ||
        (push.pending_count === 0
          ? oldestPush !== null || newestPush !== null ||
            push.attempt_sum !== 0 || push.attempt_max !== 0
          : !validOperationHealthRange(
            oldestPush,
            newestPush,
            completedAtBound,
          )) ||
        (writers.unresolved_count === 0
          ? oldestWriter !== null || newestWriter !== null
          : !validOperationHealthRange(
            oldestWriter,
            newestWriter,
            completedAtBound,
          )) ||
        !["UNKNOWN", "UNAVAILABLE", "DRAINING", "DRAINED"].includes(
          controlDrain.state,
        ) ||
        !isSaneHealthInteger(controlDrain.active) ||
        !isSaneHealthInteger(controlDrain.unknown) ||
        typeof controlDrain.bounded !== "boolean"
      ) return finish("UNKNOWN", null);

      return finish("KNOWN", {
        alarm: {
          storedAt,
          readAt,
          controlDrain,
          version: 2,
          coverage: alarmComplete ? "COMPLETE" : "INCOMPLETE",
          reason: alarmComplete ? null : "alarm_evidence_missing",
          state: alarmState,
          projection,
        },
        quotas,
        push: {
          pendingCount: push.pending_count,
          attemptSum: push.attempt_sum,
          attemptMax: push.attempt_max,
          oldestEventCreatedAt: oldestPush,
          leaseCount: push.lease_count,
          admissionFailureCount: admissions.reduce((sum, row) => sum + row.failure_count, 0),
          admissionNotBefore: Math.max(...admissions.map(row => row.not_before)),
          failureEvidence: {
            coverage: coverage.history_complete === 1
              ? "COMPLETE"
              : "INCOMPLETE",
            reason: coverage.history_complete === 1
              ? null
              : "push_failure_evidence_unavailable",
            failedRows: failures.failed_rows,
            lastFailureAt: failures.last_failure_at,
          },
        },
        mediaWriters: {
          unresolvedCount: writers.unresolved_count,
          oldestCreatedAt: oldestWriter,
        },
      });
    } catch {
      return finish("UNKNOWN", null);
    }
  }

  private operationHealthIdentity(
    requested: OperationIdentity,
  ): GatewayOperationIdentity {
    let actual: GatewayOperationIdentity | null = null;
    const agree = (value: unknown) => {
      if (
        !validOperationIdentity(value) || value.kind !== "gateway" ||
        !sameOperationIdentity(value, requested) ||
        (actual !== null && !sameOperationIdentity(actual, value))
      ) throw new Error("operation_identity_unknown");
      actual = {
        kind: "gateway",
        accountId: value.accountId,
        accountGeneration: value.accountGeneration,
        gatewayId: value.gatewayId,
        gatewayGeneration: value.gatewayGeneration,
      };
    };
    const sql = this.ctx.storage.sql;
    for (const table of [
      "gateway_meta",
      "gateway_tombstones",
      "media_admission_epochs",
    ] as const) {
      const rows = sql.exec<{
        account_id: string;
        account_generation: string;
        gateway_id: string;
        gateway_generation: string;
      }>(`SELECT account_id,account_generation,gateway_id,gateway_generation
          FROM ${table} WHERE singleton=1 LIMIT 2`).toArray();
      if (rows.length > 1) throw new Error("operation_identity_unknown");
      for (const row of rows) {
        agree({
          kind: "gateway",
          accountId: row.account_id,
          accountGeneration: row.account_generation,
          gatewayId: row.gateway_id,
          gatewayGeneration: row.gateway_generation,
        });
      }
    }
    const admission = this.ctx.storage.kv.get<unknown>(
      "gateway-operation-admission:v1",
    );
    if (admission !== undefined) agree(admission);
    const operation = this.operationControl.inspect();
    if (
      operation.state !== "KNOWN" || operation.identity === null
    ) throw new Error("operation_identity_unknown");
    agree(operation.identity);
    const operationRecords = [...this.ctx.storage.kv.list<unknown>({
      prefix: "operation-control:v1:object:",
      limit: 258,
    })];
    if (operationRecords.length > 257) {
      throw new Error("operation_identity_unknown");
    }
    for (const [key, value] of operationRecords) {
      if (
        (key !== "operation-control:v1:object:control" &&
          !key.startsWith("operation-control:v1:object:hold:")) ||
        typeof value !== "object" || value === null || !("identity" in value)
      ) throw new Error("operation_identity_unknown");
      agree(value.identity);
    }
    if (actual === null) throw new Error("operation_identity_unknown");
    return actual as GatewayOperationIdentity;
  }

  private operationHealthMeta(): MediaInventoryLifecycle | null {
    return this.ctx.storage.sql.exec<MediaInventoryLifecycle>(
      `SELECT account_id,account_generation,gateway_id,gateway_generation,
              revision
       FROM gateway_meta WHERE singleton=1 LIMIT 2`,
    ).toArray()[0] ?? null;
  }

  private operationHealthExpiriesValid(): boolean {
    const sql = this.ctx.storage.sql;
    for (const table of [
      "devices",
      "user_submissions",
      "app_prompt_answers",
      "app_control_actions",
      "media_actions",
    ] as const) {
      const range = sql.exec<OperationHealthStoredRange>(
        `SELECT COUNT(*) AS row_count,
           COALESCE(SUM(CASE WHEN typeof(expires_at)!='integer'
             OR expires_at<0 OR expires_at>?
             THEN 1 ELSE 0 END),0) AS invalid_count,
           MIN(expires_at) AS minimum,MAX(expires_at) AS maximum
         FROM ${table}`,
        Number.MAX_SAFE_INTEGER,
      ).one();
      if (
        !validOperationHealthStoredRange(range) || range.invalid_count !== 0
      ) return false;
    }
    return true;
  }

  private operationHealthMediaInventory(): MediaPhysicalInventory | null {
    const bounds = this.ctx.storage.sql.exec<{
      object_count: number;
      invalid_size_count: number;
      minimum_size: number | null;
      maximum_size: number | null;
      closed_chain_count: number;
      maximum_chain_writes: number;
    }>(`WITH closed_chains AS (
          SELECT deletion.media_id,deletion.r2_key
          FROM media_object_writes AS deletion
          JOIN media_objects AS object ON object.media_id=deletion.media_id
          WHERE deletion.write_kind='DELETE' AND deletion.state='SETTLED'
          GROUP BY deletion.media_id,deletion.r2_key
        ), closed_chain_sizes AS (
          SELECT COUNT(*) AS chain_writes
          FROM closed_chains AS closed
          JOIN media_object_writes AS journal
            ON journal.media_id=closed.media_id AND journal.r2_key=closed.r2_key
          GROUP BY closed.media_id,closed.r2_key
        ) SELECT
          (SELECT COUNT(*) FROM media_objects) AS object_count,
          (SELECT COALESCE(SUM(CASE WHEN typeof(plaintext_size)!='integer'
             OR plaintext_size<0 OR plaintext_size>?
             THEN 1 ELSE 0 END),0) FROM media_objects) AS invalid_size_count,
          (SELECT MIN(plaintext_size) FROM media_objects) AS minimum_size,
          (SELECT MAX(plaintext_size) FROM media_objects) AS maximum_size,
          (SELECT COUNT(*) FROM closed_chains) AS closed_chain_count,
          COALESCE((SELECT MAX(chain_writes) FROM closed_chain_sizes),0)
            AS maximum_chain_writes`, Number.MAX_SAFE_INTEGER).one();
    if (
      !validOperationHealthStoredRange({
        row_count: bounds.object_count,
        invalid_count: bounds.invalid_size_count,
        minimum: bounds.minimum_size,
        maximum: bounds.maximum_size,
      }) ||
      bounds.invalid_size_count !== 0 ||
      !isSaneHealthInteger(bounds.closed_chain_count) ||
      bounds.closed_chain_count > OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS ||
      !isSaneHealthInteger(bounds.maximum_chain_writes) ||
      bounds.maximum_chain_writes >
        OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN
    ) return null;
    const inventory = this.mediaPhysicalInventory(this.operationHealthMeta());
    return inventory !== null && Object.values(inventory).every((value) =>
      isSaneHealthInteger(value)
    ) ? inventory : null;
  }

  /** Private metadata only; legacy dependency is explicit and never retired here. */
  inspectOperationalKeyUsage(identity: OperationIdentity) {
    this.assertOperationIdentity(identity);
    const unknown = () => ({ identity, state: "UNKNOWN" as const, keyPurposes: null, operationalKeysKnown: false,
      requiresLegacyInternalKey: null, inventoryQualified: false });
    try {
      const sql = this.ctx.storage.sql;
      if (
        !tableExists(sql, "_sql_schema_migrations") ||
          sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version !== 19 || !this.cloudHistorySchemaCurrent()
      ) return unknown();
      const usage: OperationalKeyUsage[] = [];
      for (
        const [table, prefix, purpose] of [
        ["gateway_meta", "credential", "active_gateway"],
        ["device_push_registrations", "token", "device_push"],
      ] as const
      ) {
        const rows = sql.exec<
          {
            format_version: number;
            key_version: number;
            record_count: number;
            byte_count: number;
            invalid: number;
          }
        >(
          `SELECT ${prefix}_format_version AS format_version,${prefix}_key_version AS key_version,
             COUNT(*) AS record_count,SUM(length(${prefix}_nonce)+length(${prefix}_ciphertext)) AS byte_count,
             SUM(CASE WHEN typeof(${prefix}_nonce)!='blob' OR length(${prefix}_nonce)!=12
               OR typeof(${prefix}_ciphertext)!='blob' OR length(${prefix}_ciphertext)<16 THEN 1 ELSE 0 END) AS invalid
           FROM ${table} GROUP BY ${prefix}_format_version,${prefix}_key_version LIMIT 33`,
        ).toArray();
        if (rows.length > 32) return unknown();
        for (const row of rows) {
          if (!validOperationalKeyTag(row.format_version,row.key_version) || row.invalid !== 0 ||
              !Number.isSafeInteger(row.record_count) || row.record_count < 1 ||
              !Number.isSafeInteger(row.byte_count) || row.byte_count < 28) return unknown();
          usage.push({ family: "operational", purpose, formatVersion: row.format_version as 1 | 2,
            keyVersion: row.key_version, recordCount: row.record_count, byteCount: row.byte_count });
        }
      }
      return {
        identity,
        state: "KNOWN" as const,
        keyPurposes: usage,
        operationalKeysKnown: true,
        requiresLegacyInternalKey: usage.some((row) => row.formatVersion === 1),
        inventoryQualified: false,
      };
    } catch {
      return unknown();
    }
  }

  /** Re-seals this gateway's operational rows onto the current ring version.
   *
   * `inspectOperationalKeyUsage` can report a legacy dependency but has no
   * authority to remove one, so a gateway enrolled before the operational ring
   * existed keeps its format-1 rows forever and pins `RELAY_INTERNAL_KEY` in
   * the deployment. This is the only writer that retires them. Each row is
   * opened under the tag it carries and re-sealed under the *same* identity —
   * the revision never moves — so no reader's fence changes and nothing but the
   * protecting key differs afterwards. A row already written by the current
   * writer is left alone, which makes a second call a no-op.
   *
   * Retained digest rows (`fingerprint_key_version` and its relatives) are
   * deliberately out of scope: they are preserved by design and leave through
   * retention, not through a rewrite. */
  async retireLegacyOperationalKeys(identity: OperationIdentity) {
    this.assertOperationIdentity(identity);
    const unknown = (reason: OperationalRetirementRefusal) => ({
      identity,
      state: "UNKNOWN" as const,
      reason,
      writerKeyVersion: null,
      credential: null,
      pushTokens: null,
      requiresLegacyInternalKey: null,
    });
    const sql = this.ctx.storage.sql;
    if (
      !tableExists(sql, "_sql_schema_migrations") ||
      !tableExists(sql, "gateway_meta") ||
      !tableExists(sql, "device_push_registrations") ||
      sql.exec<{ version: number }>(
          "SELECT MAX(version) AS version FROM _sql_schema_migrations",
        ).one().version !== 19 || !this.cloudHistorySchemaCurrent()
    ) return unknown("schema_unsupported");
    let writerKeyVersion: number;
    try {
      writerKeyVersion = operationalWriteKeyVersion(this.env);
    } catch (error) {
      // A deployment without a usable write version cannot retire anything; it
      // must not half-rewrite one row and then discover that.
      void error;
      return unknown("writer_key_unusable");
    }
    if (this.meta() === null) return unknown("gateway_absent");
    return this.withOperationServing(async () => {
      const meta = this.meta();
      if (meta === null) return unknown("gateway_absent");
      // PREPARED counts: its credential was sealed at enrollment under exactly
      // the identity tuple every reader rebuilds, `initializeEnrollment` opens
      // it in that state, and `assertSameEnrollmentLifecycle` pins the state, so
      // an activation racing the re-seal fails closed rather than crossing it.
      if (meta.state !== "ACTIVE" && meta.state !== "PREPARED") {
        return unknown("gateway_not_active");
      }
      const credential = await this.retireCredentialKey(meta, writerKeyVersion);
      const lifecycle = this.meta();
      if (lifecycle === null || lifecycle.state !== meta.state) {
        throw new Error("account_access_denied");
      }
      // The push pass is ACTIVE-only: a registration's fence
      // (`assertSameLifecycle`) admits no other state, and no device can
      // register against a gateway that was never activated, so there is
      // nothing a PREPARED gateway could be hiding here.
      const pushTokens = lifecycle.state === "ACTIVE"
        ? await this.retirePushTokenKeys(lifecycle, writerKeyVersion)
        : { resealed: 0, skipped: 0, current: 0, truncated: false };
      return {
        identity,
        state: "KNOWN" as const,
        reason: null,
        writerKeyVersion,
        credential,
        pushTokens,
        requiresLegacyInternalKey: this.legacyOperationalRowsPresent(),
      };
    });
  }

  /** Opens under the stored tag, re-seals under the same credential revision,
   * and writes back only over the exact bytes that were opened. */
  private async retireCredentialKey(meta: MetaRow, writerKeyVersion: number) {
    if (meta.credential_ciphertext.byteLength > GATEWAY_CREDENTIAL_MAX_BYTES + 16) throw new Error("operational_decryption_failed");
    const before = {
      formatVersion: meta.credential_format_version,
      keyVersion: meta.credential_key_version,
    };
    if (before.formatVersion === 2 && before.keyVersion === writerKeyVersion) {
      return { before, after: before, resealed: false };
    }
    const operational = gatewayOperationalIdentity(
      meta,
      meta.credential_revision,
    );
    const value = await this.gatewayCredentials(meta);
    const sealed = await sealOperationalJson(value, operational, this.env);
    this.commitAlarmMutation(() => {
      // The seal is another yield: re-check, then let the full-value guard
      // decide, so a concurrent credential write is never overwritten.
      this.assertSameEnrollmentLifecycle(meta);
      const changed = this.mutateSql(
        `UPDATE gateway_meta
         SET credential_nonce = ?, credential_ciphertext = ?,
             credential_format_version = ?, credential_key_version = ?
         WHERE singleton = 1 AND credential_revision = ?
           AND credential_format_version = ? AND credential_key_version = ?
           AND credential_nonce = ? AND credential_ciphertext = ?`,
        sealed.nonce,
        sealed.ciphertext,
        sealed.formatVersion,
        sealed.keyVersion,
        meta.credential_revision,
        before.formatVersion,
        before.keyVersion,
        meta.credential_nonce,
        meta.credential_ciphertext,
      );
      changed.toArray();
      if (changed.affectedRows !== 1) {
        throw new Error("operational_reseal_failed");
      }
    });
    return {
      before,
      after: {
        formatVersion: sealed.formatVersion,
        keyVersion: sealed.keyVersion,
      },
      resealed: true,
    };
  }

  /** Bounded by the device quota the gateway already enforces: a registration
   * belongs to a device, so more stale rows than devices is not a larger job to
   * finish, it is a gateway to look at. */
  private async retirePushTokenKeys(
    lifecycle: MetaRow,
    writerKeyVersion: number,
  ) {
    // An expired device's registration is already gone in logical terms; sweep
    // first so it is gone in stored terms too, rather than being reported as a
    // legacy dependency nobody can act on.
    this.purgeExpiredRows(Date.now());
    // Only rows of a live device are candidates. A revoked or expired device's
    // registration is unreadable by design and leaves with the device.
    const stale = this.ctx.storage.sql.exec<{ device_id: string }>(
      `SELECT registration.device_id AS device_id
       FROM device_push_registrations AS registration
       JOIN devices AS device ON device.device_id = registration.device_id
       WHERE (registration.token_format_version != 2
           OR registration.token_key_version != ?)
         AND device.revoked_at IS NULL AND device.expires_at > ?
       ORDER BY registration.device_id LIMIT ?`,
      writerKeyVersion,
      Date.now(),
      MAX_DEVICES_PER_GATEWAY + 1,
    ).toArray();
    let resealed = 0;
    let skipped = 0;
    for (const row of stale.slice(0, MAX_DEVICES_PER_GATEWAY)) {
      try {
        if (
          await this.retirePushTokenKey(lifecycle, row.device_id, writerKeyVersion)
        ) resealed++;
      } catch (error) {
        // A device revoked since the scan, or a registration that no longer
        // describes its device, is that row's own problem: it is reported and
        // stepped over. A lifecycle or key failure is not row-local and still
        // stops the pass, and the credential write that already committed is
        // correct either way.
        if (
          !(error instanceof Error) ||
          (error.message !== "device_not_found" &&
            error.message !== "push_registration_invalid")
        ) throw error;
        skipped++;
      }
    }
    return {
      resealed,
      skipped,
      current: this.ctx.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM device_push_registrations
         WHERE token_format_version = 2 AND token_key_version = ?`,
        writerKeyVersion,
      ).one().count,
      truncated: stale.length > MAX_DEVICES_PER_GATEWAY,
    };
  }

  private async retirePushTokenKey(
    lifecycle: MetaRow,
    deviceId: string,
    writerKeyVersion: number,
  ): Promise<boolean> {
    const device = this.assertActiveDevice(deviceId);
    const row = this.pushRegistrationRow(deviceId);
    if (row === null) return false;
    if (
      row.token_format_version === 2 && row.token_key_version === writerKeyVersion
    ) return false;
    const operational = devicePushOperationalIdentity(
      lifecycle,
      deviceId,
      device.device_generation,
      row.token_revision,
    );
    const value = await openOperationalJson<unknown>(
      {
        formatVersion: row.token_format_version,
        keyVersion: row.token_key_version,
        nonce: row.token_nonce,
        ciphertext: row.token_ciphertext,
      },
      operational,
      this.env,
    );
    await this.waitAtCryptoBarrier("device_push");
    this.assertSameLifecycle(lifecycle);
    const currentDevice = this.assertActiveDevice(deviceId);
    const current = this.pushRegistrationRow(deviceId);
    if (
      current === null ||
      currentDevice.device_generation !== device.device_generation ||
      currentDevice.push_revision !== device.push_revision ||
      row.token_revision !== device.push_revision ||
      current.device_id !== row.device_id ||
      current.provider !== row.provider ||
      current.token_revision !== row.token_revision ||
      current.token_format_version !== row.token_format_version ||
      current.token_key_version !== row.token_key_version ||
      current.registered_at !== row.registered_at ||
      !buffersEqual(current.token_nonce, row.token_nonce) ||
      !buffersEqual(current.token_ciphertext, row.token_ciphertext) ||
      !isExactPushPayload(value) ||
      value.provider !== row.provider
    ) {
      throw new Error("push_registration_invalid");
    }
    try {
      validatePushToken(value.provider, value.token);
    } catch (error) {
      void error;
      throw new Error("push_registration_invalid");
    }
    const sealed = await sealOperationalJson(value, operational, this.env);
    this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const changed = this.mutateSql(
        `UPDATE device_push_registrations
         SET token_nonce = ?, token_ciphertext = ?,
             token_format_version = ?, token_key_version = ?
         WHERE device_id = ? AND provider = ? AND token_revision = ?
           AND token_format_version = ? AND token_key_version = ?
           AND token_nonce = ? AND token_ciphertext = ?`,
        sealed.nonce,
        sealed.ciphertext,
        sealed.formatVersion,
        sealed.keyVersion,
        deviceId,
        row.provider,
        row.token_revision,
        row.token_format_version,
        row.token_key_version,
        row.token_nonce,
        row.token_ciphertext,
      );
      changed.toArray();
      if (changed.affectedRows !== 1) {
        throw new Error("operational_reseal_failed");
      }
    });
    return true;
  }

  /** A format-1 presence probe over the same two operational tables
   * `inspectOperationalKeyUsage` groups. It is not that read: it validates no
   * tags and counts nothing, it only answers whether any surviving row would
   * still need the legacy internal key. */
  private legacyOperationalRowsPresent(): boolean {
    const sql = this.ctx.storage.sql;
    return [
      ["gateway_meta", "credential"],
      ["device_push_registrations", "token"],
    ].some(([table, prefix]) =>
      sql.exec<{ present: number }>(
        `SELECT 1 AS present FROM ${table}
         WHERE ${prefix}_format_version = 1 LIMIT 1`,
      ).toArray().length !== 0
    );
  }

  /** Bounded retained digest metadata; PITR/key-retirement authority stays external. */
  inspectFingerprintKeyUsage(identity: OperationIdentity) {
    this.assertOperationIdentity(identity);
    const unknown = () => ({
      identity,
      state: "UNKNOWN" as const,
      fingerprintKeysKnown: false,
      keyPurposes: null,
      requiresLegacyInternalKey: null,
      inventoryQualified: false,
    });
    try {
      const sql = this.ctx.storage.sql;
      if (
        !tableExists(sql, "_sql_schema_migrations") ||
        sql.exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          ).one().version !== 19 || !this.cloudHistorySchemaCurrent()
      ) return unknown();
      const totals = new Map<
        string,
        {
          family: "fingerprint";
          purpose: string;
          keyVersion: number;
          recordCount: number;
          byteCount: number;
        }
      >();
      const add = (
        purpose: string,
        keyVersion: number,
        recordCount: number,
      ) => {
        const key = JSON.stringify([purpose, keyVersion]);
        const count = (totals.get(key)?.recordCount ?? 0) + recordCount;
        if (!Number.isSafeInteger(count) || !Number.isSafeInteger(count * 32)) {
          throw new Error("fingerprint_inventory_unknown");
        }
        totals.set(key, {
          family: "fingerprint",
          purpose,
          keyVersion,
          recordCount: count,
          byteCount: count * 32,
        });
      };
      // These are retained row families. In particular a message can contain a
      // prompt_action or media_send digest, not only message_content.
      for (
        const [table, column, purpose, nullable] of [
          ["messages", "content_hash", "message_digest", false],
          ["user_submissions", "content_hash", "submission_digest", false],
          [
            "outbound_requests",
            "fingerprint_hash",
            "outbound_action_digest",
            false,
          ],
          ["app_prompts", "action_fingerprint_hash", "prompt_action", false],
          ["app_prompt_answers", "fingerprint_hash", "prompt_answer", false],
          ["app_control_actions", "fingerprint_hash", "stop_action", false],
          ["media_actions", "intent_fingerprint", "media_upload", true],
        ] as const
      ) {
        const groups = sql.exec<
          { version: number; count: number; invalid: number }
        >(
          `SELECT fingerprint_key_version AS version,COUNT(${column}) AS count,
             SUM(CASE WHEN ${nullable ? `${column} IS NULL THEN 0 WHEN` : ""}
               typeof(${column})!='text' OR length(${column})!=64 OR ${column} GLOB '*[^0-9a-f]*' THEN 1 ELSE 0 END) AS invalid
           FROM ${table} GROUP BY fingerprint_key_version ORDER BY fingerprint_key_version LIMIT 33`,
        ).toArray();
        if (groups.length > 32) return unknown();
        for (const group of groups) {
          if (
            !validFingerprintVersion(group.version) || group.invalid !== 0 ||
            !Number.isSafeInteger(group.count) || group.count < 0
          ) return unknown();
          if (group.count > 0) add(purpose, group.version, group.count);
        }
      }
      const devices = sql.exec<DeviceRow>("SELECT * FROM devices LIMIT 257")
        .toArray();
      if (devices.length > 256) return unknown();
      for (const device of devices) {
        const version = device.media_ack_fingerprint_key_version;
        if (!validFingerprintVersion(version)) return unknown();
        if (device.media_ack_replay_json === null) {
          if (device.media_ack_replay_expires_at !== 0) return unknown();
          continue;
        }
        // Check expiry as stored metadata, not as permission to ignore a retained
        // digest. The parser at its exact commit time validates the full receipt.
        const raw: unknown = JSON.parse(device.media_ack_replay_json);
        const commit = raw !== null && typeof raw === "object"
          ? Reflect.get(raw, "commitTime")
          : undefined;
        if (
          typeof commit !== "number" ||
          parseMediaAckReplayReceipt(device, commit) === null
        ) return unknown();
        add("media_ack_intent", version, 1);
        add("media_ack_event_evidence", version, 1);
      }
      const keyPurposes = [...totals.values()].sort((a, b) =>
        a.purpose.localeCompare(b.purpose) || a.keyVersion - b.keyVersion
      );
      return {
        identity,
        state: "KNOWN" as const,
        fingerprintKeysKnown: true,
        keyPurposes,
        requiresLegacyInternalKey: keyPurposes.some((row) =>
          row.keyVersion === 0
        ),
        inventoryQualified: false,
      };
    } catch {
      return unknown();
    }
  }

  inspectOperationMedia(
    input: {
      identity: OperationIdentity;
      after?: { mediaId: string; key: string };
      limit: number;
    },
  ) {
    this.assertOperationIdentity(input.identity);
    if (!Number.isSafeInteger(input.limit) || input.limit < 1 || input.limit > 64 ||
        (input.after !== undefined && (!isOpaqueUuid(input.after.mediaId) ||
          !/^m1\/[A-Za-z0-9_-]{43}$/.test(input.after.key)))) throw new Error("invalid_operation_cursor");
    if (!this.inspectOperation(input.identity).knownSchema) {
      throw new Error("operation_inventory_unknown");
    }
    const rows = this.ctx.storage.sql.exec<{ media_id: string; r2_key: string }>(
      `SELECT media_id,r2_key FROM (SELECT media_id,r2_key FROM media_objects
        UNION SELECT media_id,r2_key FROM media_object_writes)
       WHERE media_id>? OR (media_id=? AND r2_key>?) ORDER BY media_id,r2_key LIMIT ?`,
      input.after?.mediaId ?? "", input.after?.mediaId ?? "", input.after?.key ?? "", input.limit + 1,
    ).toArray();
    const more = rows.length > input.limit;
    const page = rows.slice(0, input.limit);
    const last = page.at(-1);
    return { identity: input.identity, chains: page,
      next: more && last !== undefined ? { mediaId: last.media_id, key: last.r2_key } : null,
      // These private locators must be sealed by the operator before persistence.
      providerProof: false };
  }

  drainOperation(identity: OperationIdentity) {
    this.assertOperationIdentity(identity);
    return { ...this.operationControl.drainStatus(), providerProof: false };
  }

  private recoverInterruptedMediaAttempts(): void {
    const lifecycle = this.meta();
    const qualificationId = lifecycle === null
      ? null : this.mediaQualification(lifecycle)?.qualificationId ?? null;
    if (lifecycle === null || lifecycle.state !== "ACTIVE" ||
        qualificationId === null) {
      return;
    }
    // Admission changes the marker before R2 can see the write. Only a
    // lone, untouched marker on the current key proves replay is safe.
    budgetSql(this.ctx.storage.sql).exec(
      `UPDATE media_actions AS action SET state='retryable'
       WHERE action.state='in_progress' AND action.expires_at>?
         AND action.submission_event_sequence IS NULL
         AND EXISTS (
           SELECT 1 FROM media_objects AS object
           JOIN media_links AS link ON link.media_id=object.media_id
             AND link.link_kind='prepared_action' AND link.link_id=action.media_action_id
             AND link.expires_at=action.expires_at
           JOIN media_object_writes AS marker ON marker.r2_key=object.r2_key
             AND marker.media_id=object.media_id AND marker.object_revision=object.revision
           WHERE object.media_id=action.media_id AND object.media_action_id=action.media_action_id
             AND object.state='PREPARING' AND object.direction='app_to_hermes'
             AND object.created_at=action.created_at AND object.expires_at=action.expires_at
             AND object.r2_etag IS NULL
             AND marker.qualification_id=? AND marker.lifecycle_revision=?
             AND marker.write_kind='INITIAL_MARKER' AND marker.state='PREPARED'
             AND marker.writer_may_exist=0 AND marker.condition_etag IS NULL
             AND marker.result_etag IS NULL AND marker.result_size IS NULL
             AND marker.settled_at IS NULL
             AND NOT EXISTS (
               SELECT 1 FROM media_object_writes AS other
               WHERE other.r2_key=object.r2_key AND other.write_id!=marker.write_id
             )
         )`,
      Date.now(), qualificationId, lifecycle.revision,
    ).toArray();
    this.recoverInterruptedSettledMediaAttempts(lifecycle, qualificationId);
  }

  private recoverInterruptedSettledMediaAttempts(
    lifecycle: MetaRow,
    qualificationId: string,
  ): void {
    const interrupted = this.ctx.storage.sql.exec<{
      media_action_id: string;
      media_id: string;
      action_revision: number;
      object_revision: number;
      r2_key: string;
      physical_attempt_id: string;
    }>(
      `SELECT action.media_action_id,object.media_id,
              action.revision AS action_revision,
              object.revision AS object_revision,object.r2_key,
              object.physical_attempt_id
       FROM media_actions AS action JOIN media_objects AS object
         ON object.media_id=action.media_id
       WHERE action.state='in_progress' AND object.state='PREPARING'
         AND object.direction='app_to_hermes' AND object.r2_etag IS NOT NULL
         AND EXISTS (
           SELECT 1 FROM media_object_writes AS settled
           WHERE settled.media_id=object.media_id
             AND settled.r2_key=object.r2_key
             AND settled.object_revision=object.revision
             AND settled.qualification_id=?
             AND settled.lifecycle_revision=?
             AND settled.write_kind IN ('INITIAL_MARKER','PAYLOAD')
             AND settled.state='SETTLED'
             AND settled.writer_may_exist=0
             AND settled.result_etag=object.r2_etag
             AND settled.result_size IS NOT NULL
         )
         AND NOT EXISTS (
           SELECT 1 FROM media_object_writes AS unresolved
           WHERE unresolved.media_id=object.media_id
             AND unresolved.r2_key=object.r2_key
             AND unresolved.state IN ('IN_PROGRESS','WRITE_UNKNOWN')
             AND unresolved.writer_may_exist=1
         )
         AND NOT EXISTS (
           SELECT 1 FROM media_object_writes AS conflicting
           WHERE conflicting.media_id=object.media_id
             AND conflicting.r2_key=object.r2_key
             AND conflicting.object_revision=object.revision
             AND (conflicting.qualification_id!=?
               OR conflicting.lifecycle_revision!=?)
         )`,
      qualificationId,
      lifecycle.revision,
      qualificationId,
      lifecycle.revision,
    ).toArray();
    for (const attempt of interrupted) {
      const changed = this.mutateSql(
        `UPDATE media_actions SET state='cleanup_pending'
         WHERE media_action_id=? AND media_id=? AND state='in_progress'
           AND revision=? AND EXISTS (
             SELECT 1 FROM media_objects AS object
             WHERE object.media_id=? AND object.media_action_id=?
               AND object.r2_key=? AND object.physical_attempt_id=?
               AND object.state='PREPARING' AND object.revision=?
           )`,
        attempt.media_action_id,
        attempt.media_id,
        attempt.action_revision,
        attempt.media_id,
        attempt.media_action_id,
        attempt.r2_key,
        attempt.physical_attempt_id,
        attempt.object_revision,
      );
      changed.toArray();
    }
  }

  async initializeEnrollment(input: GatewayInitialization): Promise<boolean> {
    if (this.getBindingMode() === "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    if (initializationErrors(input).length !== 0) return false;
    const savedIdentity = this.storedOperationIdentity();
    if (savedIdentity !== null) {
      this.operationControl.admission();
      if (!sameOperationIdentity(savedIdentity, { kind: "gateway", accountId: input.accountId,
          accountGeneration: input.accountGeneration, gatewayId: input.gatewayId,
          gatewayGeneration: input.gatewayGeneration })) return false;
    }
    return this.withOperationServing(async () => {
    if (this.erased || this.tombstone !== null) return false;
    if (initializationErrors(input).length !== 0) return false;
    const existing = this.meta();
    if (existing !== null) {
      if (!(
        (existing.state === "PREPARED" || existing.state === "ACTIVE") &&
        existing.account_id === input.accountId &&
        existing.account_generation === input.accountGeneration &&
        existing.gateway_id === input.gatewayId &&
        existing.gateway_generation === input.gatewayGeneration &&
        existing.activation_id === input.activationId
      )) return false;
      const credentials = await this.gatewayCredentials(existing);
      this.assertSameEnrollmentLifecycle(existing);
      return credentials.secret === input.secret &&
        credentials.deliveryKey === input.deliveryKey &&
        credentials.tenant === input.tenant &&
        credentials.ownerId === input.ownerId;
    }
    const credentialRevision = 1;
    const sealed = await sealOperationalJson(
      {
        secret: input.secret,
        deliveryKey: input.deliveryKey,
        tenant: input.tenant,
        ownerId: input.ownerId,
      } satisfies GatewayCredentials,
      gatewayOperationalIdentity(input, credentialRevision),
      this.env,
    );
    await this.waitAtCryptoBarrier("credential");
    if (this.erased || this.tombstone !== null || this.meta() !== null) return false;
    this.checkOperationContext();
    this.migrate();
    this.cloudPlan().record(input.serviceGrant ?? null);
    this.cloudBudgetValue ??= new CloudBudget(this.ctx.storage.kv, this.env, input.gatewayId, input.accountId, () => this.cloudStoredBytes());
    this.enrollmentReservations++;
    try {
    await this.cloudBudgetValue.reserve(65536);
    const createdAt = Date.now();
    const initialized = this.commitAlarmMutation(() => {
      const identity = this.storedOperationIdentity();
      if (this.erased || this.tombstone !== null || this.meta() !== null ||
          identity === null || !sameOperationIdentity(identity, {
            kind: "gateway", accountId: input.accountId, accountGeneration: input.accountGeneration,
            gatewayId: input.gatewayId, gatewayGeneration: input.gatewayGeneration,
          })) return false;
      this.checkOperationContext();
      configureCloudHistoryCapacity(this.ctx.storage.sql, this.ctx.storage.kv, this.cloudPlan());
      // Complete coverage exists only when no record of any kind preceded this meta insert.
      if (input.serviceGrant) this.cloudPlan().record(input.serviceGrant);
      const fresh = this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY) === undefined;
    this.mutateSql(
      `INSERT INTO gateway_meta
       (singleton, account_id, account_generation, gateway_id,
        gateway_generation, activation_id, credential_nonce,
        credential_ciphertext, credential_revision, credential_format_version, credential_key_version, first_device_registered,
        state, revision, created_at, undelivered_bytes)
       VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'PREPARED', 1, ?, (${UNDELIVERED_BYTES_SCAN_SQL}))`,
      input.accountId,
      input.accountGeneration,
      input.gatewayId,
      input.gatewayGeneration,
      input.activationId,
      sealed.nonce,
      sealed.ciphertext,
      credentialRevision,
      sealed.formatVersion,
      sealed.keyVersion,
      createdAt,
    );
      this.putAlarmEvidence(createAlarmEvidence({ accountId: input.accountId,
        accountGeneration: input.accountGeneration, gatewayId: input.gatewayId,
        gatewayGeneration: input.gatewayGeneration }, createdAt, fresh));
      return true;
    });
    if (!initialized) cloudLog("enrollment", "blocked", { gatewayId: input.gatewayId, errorType: "Error", errorCode: "account_access_denied" });
    return initialized;
    } finally {
      this.enrollmentReservations--;
      if (this.tombstone !== null) {
        await this.drainPurgeBudget();
        await this.settleAlarmReconciliation();
      }
    }
      }, "enrollment", { kind: "gateway", accountId: input.accountId, accountGeneration: input.accountGeneration, gatewayId: input.gatewayId, gatewayGeneration: input.gatewayGeneration });
  }

  activateEnrollment(input: ActivationFence): boolean {
    this.assertOperationServing();
    const meta = this.meta();
    if (meta === null || !sameActivation(meta, input)) return false;
    if (meta.state === "ACTIVE") {
      return true;
    }
    if (meta.state !== "PREPARED") return false;
    const changed = this.mutateSql(
      `UPDATE gateway_meta SET state = 'ACTIVE', revision = revision + 1
       WHERE singleton = 1 AND state = 'PREPARED'
         AND account_id = ? AND account_generation = ? AND gateway_id = ?
         AND gateway_generation = ? AND activation_id = ?`,
      input.accountId,
      input.accountGeneration,
      input.gatewayId,
      input.gatewayGeneration,
      input.activationId,
    );
    changed.toArray();
    return changed.affectedRows > 0;
  }

  enrollmentState(input: ActivationFence): "PREPARED" | "ACTIVE" | null {
    const meta = this.meta();
    if (meta === null || !sameActivation(meta, input)) return null;
    return meta.state === "PREPARED" || meta.state === "ACTIVE"
      ? meta.state
      : null;
  }

  private testSeams(): GatewayTestSeams {
    const relay = this;
    return new GatewayTestSeams({
      ctx: this.ctx,
      assertTestMode: (...args) => this.assertTestMode(...args),
      assertAccess: (...args) => this.assertAccess(...args),
      handleOutbound: (...args) => this.handleOutbound(...args),
      assertSameLifecycle: (...args) => this.assertSameLifecycle(...args),
      message: (...args) => this.message(...args),
      decrypt: (...args) => this.decrypt(...args),
      sameFingerprintMessageMetadata: (...args) => this.sameFingerprintMessageMetadata(...args),
      richPayloadFromDecrypted: (...args) => this.richPayloadFromDecrypted(...args),
      readPushRegistration: (...args) => this.readPushRegistration(...args),
      migrate: (...args) => this.migrate(...args),
      internalProofIsValid: (...args) => this.internalProofIsValid(...args),
      richInternalProofIsValid: (...args) => this.richInternalProofIsValid(...args),
      get cryptoBarrier() { return relay.cryptoBarrier; },
      set cryptoBarrier(value) { relay.cryptoBarrier = value; },
      get outboundFault() { return relay.outboundFault; },
      set outboundFault(value) { relay.outboundFault = value; },
      get newConnectionDescriptorProfile() { return relay.newConnectionDescriptorProfile; },
      set newConnectionDescriptorProfile(value) { relay.newConnectionDescriptorProfile = value; },
      get testDataKeys() { return relay.testDataKeys; },
      set testDataKeys(value) { relay.testDataKeys = value; },
      get titleModel() { return relay.titleModel; },
      set titleModel(value) { relay.titleModel = value; },
      get titleEnabledOverride() { return relay.titleEnabledOverride; },
      set titleEnabledOverride(value) { relay.titleEnabledOverride = value; },
      get apnsSender() { return relay.apnsSender; },
      set apnsSender(value) { relay.apnsSender = value; },
      get fcmSender() { return relay.fcmSender; },
      set fcmSender(value) { relay.fcmSender = value; },
      get testMediaBucket() { return relay.testMediaBucket; },
      set testMediaBucket(value) { relay.testMediaBucket = value; },
      get testRetainedReceiptLimit() { return relay.testRetainedReceiptLimit; },
      set testRetainedReceiptLimit(value) { relay.testRetainedReceiptLimit = value; },
    });
  }

  testArmCryptoBarrier(
    point: CryptoBarrierPoint,
    target?: Pick<StoredContentIdentity, "kind" | "recordId">,
  ): void {
    return this.testSeams().testArmCryptoBarrier(point, target);
  }

  async testWaitForCryptoBarrier(): Promise<void> {
    return this.testSeams().testWaitForCryptoBarrier();
  }

  testReleaseCryptoBarrier(): void {
    return this.testSeams().testReleaseCryptoBarrier();
  }

  testArmOutboundFault(point: OutboundFaultPoint): void {
    return this.testSeams().testArmOutboundFault(point);
  }

  testSetNewHermesConnectionDescriptorProfile(
    profile: HermesDescriptorProfile,
  ): void {
    return this.testSeams().testSetNewHermesConnectionDescriptorProfile(profile);
  }

  async testEditHermesMessage(input: {
    access: GatewayAccess;
    channelId: string;
    messageId: string;
    content: string;
  }): Promise<{ success: boolean }> {
    return this.testSeams().testEditHermesMessage(input);
  }

  async testReadMessageContent(input: {
    access: GatewayAccess;
    channelId: string;
    messageId: string;
  }): Promise<string> {
    return this.testSeams().testReadMessageContent(input);
  }

  async testReadPushRegistration(input: GatewayAccess & {
    deviceId: string;
  }): Promise<{
    provider: "fcm" | "apns" | "unifiedpush";
    token: string;
    tokenRevision: number;
  } | null> {
    return this.testSeams().testReadPushRegistration(input);
  }

  testSetDataKeyConfig(input: DataKeyEnvironment): void {
    return this.testSeams().testSetDataKeyConfig(input);
  }

  testSetTitleModel(model: TitleModel, enabled: boolean): void {
    return this.testSeams().testSetTitleModel(model, enabled);
  }

  testSetApnsSender(sender: ApnsWakeSender): void {
    return this.testSeams().testSetApnsSender(sender);
  }

  testSetFcmSender(sender: FcmWakeSender): void {
    return this.testSeams().testSetFcmSender(sender);
  }

  testSetMediaBucket(bucket: R2Bucket | null): void {
    return this.testSeams().testSetMediaBucket(bucket);
  }

  private currentMediaBucket(): R2Bucket | null {
    return this.testMediaBucket === undefined
      ? mediaBucket(this.env)
      : this.testMediaBucket;
  }

  private testRetainedReceiptLimit=MAX_RETAINED_RECEIPTS;
  testSetRetainedReceiptLimit(limit:number):void{
    return this.testSeams().testSetRetainedReceiptLimit(limit);
  }
  testRunMigrations(): void {
    return this.testSeams().testRunMigrations();
  }

  async testInternalProofValid(
    input: InternalProofInput & { proof: string },
  ): Promise<boolean> {
    return this.testSeams().testInternalProofValid(input);
  }

  async testRichInternalProofValid(
    input: RichInternalProofInput & { proof: string },
  ): Promise<boolean> {
    return this.testSeams().testRichInternalProofValid(input);
  }

  async getListStatus(access: GatewayAccess): Promise<GatewayListStatus> {
    if (this.getBindingMode() === "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    // Even an empty object must honor deployment/control fences. A provisional
    // read permit does not initialize it or authorize registry cleanup.
    this.operationControl.admission(this.storedOperationIdentity() ?? {
      kind: "gateway",
      accountId: access.accountId,
      accountGeneration: access.accountGeneration,
      gatewayId: access.gatewayId,
      gatewayGeneration: access.gatewayGeneration,
    });
    if (this.tombstone !== null) {
      if (!gatewayTombstoneMatches(this.tombstone, access)) throw new Error("account_access_denied");
      return { kind: "gone", reason: "tombstoned" };
    }
    const meta = this.meta();
    if (meta === null) return { kind: "gone", reason: "not_found" };
    if (!sameAccess(meta, access)) throw new Error("account_access_denied");
    if (meta.state === "TOMBSTONED") return { kind: "gone", reason: "tombstoned" };
    // Preserve status accounting, operation holds and post-await lifecycle checks.
    // PREPARED/mismatched/uncertain states still fail through the existing path.
    return { kind: "available", status: await this.getStatus(access) };
  }

  async getStatus(access: GatewayAccess): Promise<GatewayStatus> {
    return this.withOperationServing(async () => {
    const meta = this.assertAccess(access);
    this.purgeExpiredRows(Date.now());
    await this.scheduleNextAlarm();
    this.assertSameLifecycle(meta);
    return {
      gatewayId: meta.gateway_id,
      state: meta.state === "ACTIVE" ? "active" : "deleted",
      connected: this.ctx.getWebSockets("hermes").length > 0,
      createdAt: meta.created_at,
      channelCount: this.count("channels"),
      deviceCount: this.ctx.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM devices WHERE revoked_at IS NULL AND expires_at > ?",
          Date.now(),
        )
        .one().count,
      queuedMessageCount: this.count("inbound_queue"),
      undeliveredEventCount: this.count("app_events"),
      undeliveredBytes: this.undeliveredBytes(),
      activeDispatchCount:this.history().activeCount(),
      activeDispatchBytes:this.history().activeBytes(),
      retainedEventCount:this.history().retainedUsage().events,
      retainedReceiptCount:this.history().retainedReceipts(),
      retainedBytes:this.history().retainedUsage().bytes,
    };
      });
  }

  /** Operator-only readback. The app route deliberately does not carry expiry
   * horizons: they are deployment evidence, not client state. Both values come
   * from the same projected alarm plan the scheduler acts on, so a drill can be
   * verified against what the gateway will actually do rather than a restated
   * copy of the retention constant. */
  async operatorStatus(access: GatewayAccess): Promise<OperatorGatewayStatus> {
    return this.withOperationServing(async () => {
      const status = await this.getStatus(access);
      const plan = this.projectAlarmPlan(Date.now());
      const soonest = alarmMinimum(plan);
      const lifecycle = this.assertAccess(access);
      const uiBlocks = await uiBlockSupportStatus(this.ctx.storage.sql);
      this.assertSameLifecycle(lifecycle);
      return {
        ...status,
        uiBlocks,
        oldestContentExpiresAt: minimumAlarmDue(plan, CONTENT_ALARM_FAMILIES),
        nextExpiryAt: soonest === null ? null : plan[soonest].due,
      };
    });
  }

  /** Operator-only expire-now for an enumerated synthetic drill subject.
   *
   * Twenty-eight days of content retention cannot otherwise be observed on a
   * staging deployment, so the expiry it is supposed to enforce has never been
   * watched end to end. This brings the subject's own rows due and then runs
   * the ordinary sweep: no row is deleted here that `purgeExpiredRows` and
   * `expireMediaObjects` would not delete on their own.
   *
   * Two invariants keep the seam from becoming a retention bypass: the account
   * must be named exactly in `RELAY_DRILL_SUBJECT_ACCOUNT_IDS`, and every write
   * may only move a due time earlier, never later. */
  async operatorExpireNow(
    access: GatewayAccess,
  ): Promise<OperatorExpireNowResult> {
    return this.withOperationServing(async () => {
      const meta = this.assertAccess(access);
      if (!isDrillSubjectAccount(this.env, meta.account_id)) {
        throw new Error("drill_subject_not_allowed");
      }
      const now = Date.now();
      const expiredAt = now - 1;
      const before = this.drillTableCounts();
      const rowsExpired = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(meta);
        const counted: Record<string, number> = {};
        for (const { table, guard } of DRILL_EXPIRY_TABLES) {
          // Counted before the write, not from `rowsWritten`: these tables carry
          // an expiry index, so a single logical row reports more than one
          // written row and would overstate what the drill touched.
          counted[table] = this.ctx.storage.sql.exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM ${table} WHERE expires_at>? ${guard}`,
            expiredAt,
          ).one().count;
          // `expires_at>?` is the shortening guard: a row already due at or
          // before `expiredAt` keeps the earlier due it carries.
          this.mutateSql(
            `UPDATE ${table} SET expires_at=? WHERE expires_at>? ${guard}`,
            expiredAt,
            expiredAt,
          ).toArray();
        }
        return counted as Record<DrillExpiryTable, number>;
      });
      this.purgeExpiredRows(now);
      await this.expireMediaObjects(meta, now);
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(meta);
        this.deleteCompletedEvents(now);
      });
      await this.scheduleNextAlarm();
      const after = this.drillTableCounts();
      const purged: Record<string, number> = {};
      for (const { table } of DRILL_EXPIRY_TABLES) {
        purged[table] = before[table] - after[table];
      }
      return {
        gatewayId: meta.gateway_id,
        expiredAt,
        rowsExpired,
        purged: purged as Record<DrillExpiryTable, number>,
        ...this.drillMediaProgress(now),
      };
    });
  }

  /** Read-only operator projection. It does not admit, so it stays answerable
   * while the deployment is paused; quarantine is refused at the ingress. This
   * is not a claim that nothing runs: a cold gateway still performs its
   * constructor recovery, exactly as any other call to it would. What this read
   * adds on top of that is nothing.
   *
   * The caller's expected identity is checked against the stored one so a
   * deletion-token holder cannot read across accounts. */
  operatorInspect(expected: { accountId: string; gatewayId: string }) {
    const identity = this.storedOperationIdentity();
    if (
      identity === null || identity.kind !== "gateway" ||
      identity.accountId !== expected.accountId ||
      identity.gatewayId !== expected.gatewayId
    ) return null;
    return {
      inspection: this.inspectOperation(identity),
      drain: this.drainOperation(identity),
    };
  }

  private drillTableCounts(): Record<DrillExpiryTable, number> {
    const counts: Record<string, number> = {};
    for (const { table } of DRILL_EXPIRY_TABLES) {
      counts[table] = this.ctx.storage.sql
        .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
        .one().count;
    }
    return counts as Record<DrillExpiryTable, number>;
  }

  /** What the drill could not finish. `expireMediaObjects` fences at most eight
   * objects per call and never touches one whose writer may still exist, so a
   * single drill is not by itself evidence that media retention completed. */
  private drillMediaProgress(
    now: number,
  ): { mediaRemaining: number; mediaWritersPending: number } {
    return {
      mediaRemaining: this.ctx.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_objects
         WHERE state!='FENCED' AND expires_at<=?`,
        now,
      ).one().count,
      mediaWritersPending: this.ctx.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE writer_may_exist=1 AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')`,
      ).one().count,
    };
  }

  private assertConversationProfileContext(): void {
    const context = this.conversationContext.getStore();
    if (context === undefined) return;
    const row = this.conversations().get(context.id);
    if (row !== null) this.conversations().require(context.root,context.id);
    else if (!context.allowCreate) throw new Error("conversation_not_found");
  }

  async submitConversationAction(input: ControlAdmission & { action: v3.ConversationAction; chatNamingEnabled?: boolean }): Promise<unknown> {
    if (!v3.isConversationAction(input.action)) throw new Error("invalid_request");
    const action = {...input.action};
    return this.conversationContext.run({ root:action.channelId,id:action.conversationId,
      allowCreate:action.type === "send_text" || action.type === "send_media",createdAt:Date.now(),action,chatNamingEnabled:input.chatNamingEnabled },async () => {
      const meta = this.assertAccess(input);
      const profile = this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities);
      if (!effectiveAppCapabilities(profile.capabilities,input.acceptedCapabilities).includes("conversation_threads")) throw new Error("unsupported_capabilities");
      const root = this.transportChannel(action.channelId);
      if (root === null || root.parent_channel_id !== null) throw new Error("channel_not_found");
      if (root.archived !== 0) throw new Error("channel_archived");
      this.assertConversationProfileContext();
      const admission={...input,acceptedCapabilities:[...input.acceptedCapabilities]};
      let result: SubmitUserMessageResult | PromptAnswerResult | StopResult;
      switch (action.type) {
        case "send_text":
          result=await this.submitUserMessage({...admission,...action,channelId:action.conversationId});break;
        case "send_reply":
          result=await this.submitUserReply({...admission,...action,channelId:action.conversationId});break;
        case "send_media": {
          const {conversationId,...media}=action;
          result=await this.submitUserMedia({...admission,action:{...media,channelId:conversationId}});break;
        }
        case "answer_prompt":
          result=await this.submitPromptAnswer({...admission,...action,channelId:action.conversationId});break;
        case "stop_run":
          result=await this.requestLiveStop({...admission,...action,channelId:action.conversationId});break;
      }
      this.assertSameLifecycle(meta);
      return { ...result,protocolVersion:3,channelId:action.channelId,conversationId:action.conversationId,
        ...((action.type === "send_text" || action.type === "send_reply") ? {type:"message_accepted"} : {}) };
    }).catch((error: unknown) => {
      if (error instanceof Error && ["message_id_conflict","action_id_conflict","media_action_conflict"].includes(error.message)) throw new Error("idempotency_conflict");
      throw error;
    });
  }

  listConversations(input: ControlAdmission & { after: number; limit?: number; topologyRevision?: number }): v3.ConversationListPage {
    this.assertOperationServing();
    this.assertAccess(input);
    const profile = this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
    const store = this.conversations();
    const revision = store.topologyRevision();
    if (input.after !== 0 && input.topologyRevision !== revision) throw new Error("topology_changed");
    if (input.topologyRevision !== undefined && input.topologyRevision !== revision) throw new Error("topology_changed");
    const limit = input.limit ?? 50;
    if (!Number.isSafeInteger(input.after) || input.after < 0 || !Number.isSafeInteger(limit) || limit < 1 || limit > 100) throw new Error("invalid_request");
    const rows = store.page(input.after,limit+1);
    return boundedConversationListPage({protocolVersion:3,deviceGeneration:input.deviceGeneration,capabilityRevision:profile.capabilityRevision,
      topologyRevision:revision,conversations:rows.slice(0,limit).map(row => store.descriptor(input.gatewayId,row)),nextAfter:rows.length>limit ? input.after+limit : null},input.after);
  }

  async mutateConversation(input: ControlAdmission & { conversationId: string; delete: boolean; request: v3.PatchConversationRequest | v3.DeleteConversationRequest }): Promise<v3.ConversationDescriptor> {
    return this.withFingerprintOperation(async () => {
      if (!v3.isV3Contract(input.delete ? "DeleteConversationRequest" : "PatchConversationRequest",input.request)) throw new Error("invalid_request");
      const meta = this.assertAccess(input);
      this.purgeBeforeRetainedWrite(Date.now(),input.conversationId);
      const assert = () => { this.assertSameLifecycle(meta);this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads"); };
      assert();
      const prior = this.controlAction(input.request.clientActionId);
      const fingerprint = await this.fingerprint(meta,"stop_action",stableJson({protocolVersion:3,conversationId:input.conversationId,delete:input.delete,...input.request}),prior?.fingerprint_key_version ?? this.fingerprintWriterVersion());
      const descriptor = this.commitAlarmMutation(() => {
        assert();
        const old = this.controlAction(input.request.clientActionId);
        if (old !== null) {
          if (!this.fingerprintMatches(old.fingerprint_hash,old.fingerprint_key_version,fingerprint) || old.result_json === null) throw new Error("idempotency_conflict");
          const current=this.conversations().require(input.request.channelId,input.conversationId,true);
          if (current.deleted_at !== null && !input.delete) throw new Error("conversation_deleted");
          return JSON.parse(old.result_json) as v3.ConversationDescriptor;
        }
        if (!this.hasReceiptAdmissionRoom()) throw new Error("idempotency_quota_exceeded");
        this.retentionWriteChannel=input.delete ? "" : input.conversationId;
        const store = this.conversations();
        store.require(input.request.channelId,input.conversationId);
        const now = Date.now();
        const row = input.delete ? store.tombstone(input.request.channelId,input.conversationId,input.request.expectedRevision,now)
          : store.setTitle(input.request.channelId,input.conversationId,input.request.expectedRevision,(input.request as v3.PatchConversationRequest).title,now);
        this.titleUserSamples.delete(input.conversationId);
        if (input.delete) {
          this.cleanup().clearPressure(input.conversationId);
          this.cleanup().forgetGaps("channel_id",input.conversationId);
          this.mutateSql("DELETE FROM history_gap_counts WHERE channel_id=?",input.conversationId);
          this.mutateSql("INSERT INTO retention_deleted_channels VALUES(?,?,?)",input.conversationId,row.root_channel_id,now+1000);
          this.cleanup().drainDeletedChannels(now,input.conversationId);
        }
        const result = store.descriptor(input.gatewayId,row);
        const written = this.writeFingerprint(fingerprint);
        this.mutateSql(`INSERT INTO app_control_actions(client_action_id,fingerprint_hash,fingerprint_key_version,channel_id,device_id,device_generation,capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
          VALUES(?,?,?,?,?,?,?,?,?,'requested',?,?,?)`,input.request.clientActionId,written.digest,written.keyVersion,input.delete ? "" : input.conversationId,input.deviceId,input.deviceGeneration,input.capabilityRevision,this.newControlMessageId(),"conversation",JSON.stringify(result),now,now+this.cloudHistoryAge());
        this.fingerprintSideEffect();
        return result;
      });
      await this.scheduleNextAlarm();
      assert();
      this.sendLive(meta,topologyChangedEvent);
      await this.drainReadyHermesSockets();
      return descriptor;
    });
  }

  createChannel(input: GatewayAccess & {
    displayName: string;
    ensureUsableRoot?: boolean;
  }): Channel {
    this.assertOperationServing();
    const meta = this.assertAccess(input);
    this.purgeExpiredRows(Date.now());
    const displayName = validateDisplayName(input.displayName);
    // The read and create have no await boundary: the Durable Object serializes
    // competing devices and retries after a committed but lost HTTP response.
    if (input.ensureUsableRoot === true) {
      const root = this.conversations().physicalRows<ChannelRow>()
        .find(row => row.parent_channel_id === null && row.archived === 0);
      if (root !== undefined) return this.projectChannel(meta.gateway_id, root);
    }
    const channel = this.commitAlarmMutation(() => {
      if (this.count("channels") >= MAX_CHANNELS_PER_GATEWAY) {
        throw new Error("channel_quota_exceeded");
      }
      const nextOrdinal = this.ctx.storage.sql
        .exec<{ ordinal: number }>(
          "SELECT COALESCE(MAX(ordinal), 0) + 1 AS ordinal FROM channels",
        )
        .one().ordinal;
      const hasHome = this.ctx.storage.sql
        .exec<{ present: number }>(
          "SELECT 1 AS present FROM channels WHERE home = 1 LIMIT 1",
        )
        .toArray()[0];
      const channelId = crypto.randomUUID();
      const createdAt = Date.now();
      this.conversations().createPhysical({id:channelId,title:displayName,ordinal:nextOrdinal,
        home:hasHome === undefined,createdAt,routing:this.newConnectionDescriptorProfile === "linked" ? "group" : "dm"});
      return {
        gatewayId: meta.gateway_id,
        channelId,
        displayName,
        archived: false,
        home: hasHome === undefined,
        createdAt,
      };
    });
    this.sendLive(meta, topologyChangedEvent);
    return channel;
  }

  listChannels(access: GatewayAccess): Channel[] {
    this.assertOperationServing();
    const meta = this.assertAccess(access);
    return this.conversations().physicalRows<ChannelRow>()
      .map((row) => this.projectChannel(meta.gateway_id, row));
  }

  listChannelsV2(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
  }): ChannelTopology {
    this.assertOperationServing();
    this.assertAccess(input);
    const accepted = validateAcceptedCapabilityIntersection(
      input.acceptedCapabilities,
    );
    const profile = this.assertRichDeviceProfile(
      input.deviceId,
      input.deviceGeneration,
      input.capabilityRevision,
      accepted,
    );
    if (
      this.newConnectionDescriptorProfile !== "linked" ||
      !effectiveAppCapabilities(profile.capabilities, accepted).includes(
        "linked_threads",
      )
    ) {
      throw new Error("unsupported_capabilities");
    }
    return {
      protocolVersion: 2,
      deviceGeneration: input.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      channels: this.listChannelRows().map((row) => ({
        ...this.projectChannel(input.gatewayId, row),
        parentChannelId: row.parent_channel_id,
      })),
    };
  }

  getChannel(access: GatewayAccess, channelId: string): Channel | null {
    this.assertOperationServing();
    const meta = this.assertAccess(access);
    const row = this.channel(channelId);
    return row === null ? null : this.projectChannel(meta.gateway_id, row);
  }

  async patchChannel(input: GatewayAccess & {
    channelId: string;
    displayName?: string;
    archived?: boolean;
    home?: boolean;
  }): Promise<Channel | null> {
    return this.withOperationServing(async () => {
    const meta = this.assertAccess(input);
    this.purgeBeforeRetainedWrite(Date.now(), input.channelId);
    const result = input.archived === true
      ? await this.patchChannelWithPromptClosure(meta, input)
      : this.commitChannelPatch(meta, input, [])?.channel ?? null;
    await this.expirePrompts();
    await this.scheduleNextAlarm();
    if (result !== null) {
      this.sendLive(meta, topologyChangedEvent);
      await this.drainReadyHermesSockets();
    }
    return result;
      });
  }

  private async patchChannelWithPromptClosure(
    meta: MetaRow,
    input: GatewayAccess & {
      channelId: string;
      displayName?: string;
      archived?: boolean;
      home?: boolean;
    },
  ): Promise<Channel | null> {
    for (let attempt = 0; attempt < 4; attempt += 1) {
      const rows = this.archivePromptRows(input.channelId);
      let closures: ArchivePromptClosure[];
      try {
        closures = await Promise.all(rows.map(async (row) => {
          const state = row.state === "open"
            ? "response_window_closed"
            : row.state === "submitted"
              ? "outcome_unknown"
              : row.state;
          return {
            row,
            edit: state === row.state
              ? null
              : await this.preparePromptEdit(
                  row,
                  state,
                  row.owner_evidence,
                  row.selected_option_id,
                  true,
                ),
          };
        }));
      } catch (error) {
        if (error instanceof Error && error.message === "prompt_unavailable") {
          continue;
        }
        throw error;
      }
      if (closures.length > 0) {
        await this.waitAtCryptoBarrier("prompt_edit");
      }
      try {
        const committed = this.commitChannelPatch(meta, input, closures);
        if (committed !== null) {
          for (const sequence of committed.eventSequences) {
            await this.deliverStoredEvent(meta, sequence);
          }
          return committed.channel;
        }
        return null;
      } catch (error) {
        if (error instanceof Error &&
            (error.message === "archive_preparation_stale" ||
              error.message === "prompt_unavailable")) {
          continue;
        }
        throw error;
      }
    }
    throw new Error("channel_update_conflict");
  }

  private archivePromptRows(channelId: string): PromptRow[] {
    return this.ctx.storage.sql.exec<PromptRow>(
      `SELECT p.* FROM app_prompts p
       JOIN conversation_scopes c ON c.channel_id = p.channel_id
       WHERE p.key_version IS NOT NULL AND
         (c.channel_id = ? OR c.parent_channel_id = ?)
       ORDER BY p.prompt_id`,
      channelId,
      channelId,
    ).toArray();
  }

  private commitChannelPatch(
    meta: MetaRow,
    input: GatewayAccess & {
      channelId: string;
      displayName?: string;
      archived?: boolean;
      home?: boolean;
    },
    closures: ArchivePromptClosure[],
  ): ChannelPatchCommit | null {
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(meta);
      const row = this.transportChannel(input.channelId);
      if (row === null) return null;
      const parent = row.parent_channel_id === null
        ? null
        : this.transportChannel(row.parent_channel_id);
      if (row.parent_channel_id !== null && input.home === true) {
        throw new Error("invalid_channel");
      }
      if (
        row.parent_channel_id !== null &&
        input.archived === false &&
        (parent === null || parent.archived !== 0)
      ) {
        throw new Error("parent_archived");
      }
      const displayName = input.displayName === undefined
        ? row.display_name
        : validateDisplayName(input.displayName);
      const archived = input.archived ?? row.archived !== 0;
      let home = input.home ?? row.home !== 0;
      if (archived && home) home = false;

      if (input.archived === true) {
        const current = this.archivePromptRows(input.channelId);
        if (current.length !== closures.length || current.some((prompt, index) =>
          prompt.prompt_id !== closures[index]?.row.prompt_id ||
          prompt.revision !== closures[index]?.row.revision ||
          prompt.snapshot_revision !== closures[index]?.row.snapshot_revision ||
          prompt.key_version !== closures[index]?.row.key_version)) {
          throw new Error("archive_preparation_stale");
        }
        for (const closure of closures) {
          if (closure.edit !== null) this.assertPromptEditCurrent(closure.edit);
        }
      }

      const eventSequences: number[] = [];
      for (const closure of closures) {
        this.mutateSql(
          `DELETE FROM inbound_queue WHERE buffer_id IN
             (SELECT buffer_id FROM app_prompt_answers WHERE prompt_id = ?)`,
          closure.row.prompt_id,
        );
        if (closure.edit === null) {
          this.mutateSql(
            `UPDATE app_prompts SET key_version = NULL, nonce = NULL,
                 ciphertext = NULL, revision = revision + 1
             WHERE prompt_id = ?`,
            closure.row.prompt_id,
          );
        } else {
          this.mutateSql(
            `UPDATE app_prompt_answers SET state = 'outcome_unknown',
                 revision = revision + 1
             WHERE prompt_id = ? AND state != 'acknowledged'`,
            closure.row.prompt_id,
          );
          eventSequences.push(this.commitPromptEdit(closure.edit, true));
        }
      }

      if (input.home === true && !archived) {
        this.mutateSql(
          "UPDATE channels SET home = 0, revision = revision + 1 WHERE home = 1",
        );
        home = true;
      }
      this.conversations().patchPhysical({id:input.channelId,title:displayName,archived,home,
        connectorOwned:input.displayName === undefined ? row.connector_title_owned : 0});
      this.ensureActiveHome();
      const updated = this.channel(input.channelId);
      if (updated === null) return null;
      const channel = this.projectChannel(meta.gateway_id, updated);
      return { channel, eventSequences };
    });
  }

  async deleteChannel(
    input: GatewayAccess & { channelId: string },
  ): Promise<boolean> {
    return this.withOperationServing(async () => {
      const meta = this.assertAccess(input);
      this.purgeExpiredRows(Date.now());
      const deleted = this.commitAlarmMutation(() => {
        this.assertAccess(input);
        const row = this.transportChannel(input.channelId);
        if (row === null) return false;
      const child = this.ctx.storage.sql.exec<{ present: number }>(
        `SELECT 1 AS present FROM channels
         WHERE parent_channel_id = ? LIMIT 1`,
        input.channelId,
      ).toArray()[0];
      if (child !== undefined || this.ctx.storage.sql.exec("SELECT 1 FROM relay_conversations WHERE root_channel_id=? AND legacy_channel_id IS NULL AND deleted_at IS NULL LIMIT 1",input.channelId).toArray().length > 0) throw new Error("channel_has_children");
      const conversation = this.conversations().physical(input.channelId);
      if (conversation !== null && conversation.deleted_at === null) this.conversations().tombstone(conversation.root_channel_id,conversation.conversation_id,conversation.revision,Date.now());
      // The parent row is the visibility fence; its bounded work survives until
      // every dependent row is gone. Other channels need no large deletion pass.
      this.mutateSql("DELETE FROM channels WHERE channel_id=?", input.channelId);
      this.cleanup().clearPressure(input.channelId);
      this.cleanup().forgetGaps("channel_id",input.channelId);
      this.mutateSql("DELETE FROM history_gap_counts WHERE channel_id=?", input.channelId);
      this.mutateSql("INSERT INTO retention_deleted_channels VALUES(?,?,?) ON CONFLICT(channel_id) DO UPDATE SET next_at=MIN(next_at,excluded.next_at)", input.channelId, row.parent_channel_id, Date.now()+1000);
      this.cleanup().drainDeletedChannels(Date.now(), input.channelId);
        this.ensureActiveHome();
        return true;
      });
      await this.scheduleNextAlarm();
      await this.waitAtCryptoBarrier("channel_delete_result");
    if (deleted) {
      this.sendLive(meta, topologyChangedEvent);
      await this.drainReadyHermesSockets();
    }
      return deleted;
    });
  }

  async submitUserMessage(
    input: SubmitUserMessageInput,
  ): Promise<SubmitUserMessageResult> {
    return this.withCloudWrite(async () => {
      const meta = this.assertAccess(input);
      const assertProfile = () => {
        this.assertSameLifecycle(meta);
        if (input.deviceId !== undefined) {
          this.assertRichDeviceProfile(input.deviceId, input.deviceGeneration!, input.capabilityRevision,
            validateAcceptedCapabilityIntersection(input.acceptedCapabilities!));
        }
      };
      assertProfile();
    this.assertMessageInput(input.channelId, input.clientMessageId, input.text);
    const authority = this.assertAvailableChannel(input.channelId);
      const channel = authority.channel;
      const contentHash = await this.fingerprint(
        meta,
        "message_content",
        this.conversationContext.getStore()?.action === undefined ? input.text : stableJson(this.conversationContext.getStore()!.action),
        this.submission(input.channelId, input.clientMessageId)
          ?.fingerprint_key_version ?? this.fingerprintWriterVersion(),
      );
      assertProfile();
      const channelAfterHash = this.channel(input.channelId);
    if (
      channelAfterHash === null ||
      channelAfterHash.revision !== channel.revision ||
      !this.channelAuthorityIsCurrent(authority)
    ) {
      throw new Error("channel_not_found");
    }
    const duplicate = this.submission(input.channelId, input.clientMessageId);
    if (duplicate !== null) {
      const result = this.duplicateSubmission(meta, input, duplicate, contentHash);
      await this.scheduleNextAlarm();
      return result;
    }

      const now = Date.now();
      const expiresAt = now + this.cloudHistoryAge();
      const bufferId = crypto.randomUUID();
      const eventId = crypto.randomUUID();
    const messagePayload = richPayload(input.text, "plain", {
      replyToMessageId: null,
      reactions: [],
    });
      const queuePayload = inboundPayload(input.text, null);
    const encodedMessage = encodeStoredRichPayload(messagePayload);
      const [messageCopy, queueCopy, eventCopy] = await Promise.all([
        this.encrypt(encodedMessage, {
          kind: "message",
          recordId: `${input.channelId}:${input.clientMessageId}`,
          direction: "app_to_hermes",
          channelId: input.channelId,
          messageId: input.clientMessageId,
          eventType: "message_content",
          createdAt: now,
          expiresAt,
          revision: 1,
        }),
      this.encrypt(encodeStoredInboundPayload(queuePayload), {
        kind: "inbound",
        recordId: bufferId,
        direction: "app_to_hermes",
        channelId: input.channelId,
        messageId: input.clientMessageId,
        eventType: "inbound_message",
        createdAt: now,
        expiresAt,
        revision: 1,
      }),
      this.encrypt(encodedMessage, {
        kind: "event",
        recordId: eventId,
        direction: "app_to_hermes",
        channelId: input.channelId,
        messageId: input.clientMessageId,
        eventType: "message_created",
        createdAt: now,
        expiresAt,
        revision: 1,
      }),
      ]);
      await this.waitAtCryptoBarrier("submit");
      this.purgeBeforeRetainedWrite(Date.now(), input.channelId);

      const result = this.commitAlarmMutation(() => {
        assertProfile();
        const currentChannel = this.channel(input.channelId);
      if (
        currentChannel === null ||
        currentChannel.revision !== channel.revision ||
        !this.channelAuthorityIsCurrent(authority)
      ) {
        throw new Error("channel_not_found");
      }
      const raced = this.submission(input.channelId, input.clientMessageId);
      if (raced !== null) {
        return this.duplicateSubmission(meta, input, raced, contentHash);
      }
      if (this.count("inbound_queue") >= MAX_INBOUND_QUEUE) {
        throw new Error("inbound_queue_quota_exceeded");
      }
      if (!this.hasReceiptAdmissionRoom()) {
        throw new Error("idempotency_quota_exceeded");
      }
      this.assertEventAndByteCapacity(
        messageCopy.byteLength + queueCopy.byteLength + eventCopy.byteLength,
        input.channelId,
      );
      const collision = this.message(input.channelId, input.clientMessageId);
      if (collision !== null) throw new Error("message_id_conflict");
      this.insertMessage(
        input.channelId,
        input.clientMessageId,
        "user",
        contentHash,
        messageCopy,
        expiresAt,
        now,
      );
      this.insertQueue(
        bufferId,
        input.channelId,
        input.clientMessageId,
        queueCopy,
        expiresAt,
        now,
      );
      const event = this.insertEvent(
        "message_created",
        input.channelId,
        input.clientMessageId,
        eventId,
        eventCopy,
        "app_to_hermes",
        now,
        expiresAt,
      );
        this.mutateSql(
          `INSERT INTO user_submissions
         (channel_id, client_message_id, content_hash, fingerprint_key_version, buffer_id, event_id,
          event_sequence, expires_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
          input.channelId,
          input.clientMessageId,
          this.writeFingerprint(contentHash).digest,
          this.writeFingerprint(contentHash).keyVersion,
          bufferId,
          eventId,
          event.sequence,
          expiresAt,
        );
      return {
        gatewayId: meta.gateway_id,
        channelId: input.channelId,
        messageId: input.clientMessageId,
        bufferId,
        eventId,
        sequence: event.sequence,
      };
      });
      await this.scheduleNextAlarm();
      this.assertSameLifecycle(meta);
      await this.deliverStoredEvent(meta, result.sequence);
      await this.drainReadyHermesSockets();
      this.assertSameLifecycle(meta);
      return result;
    });
  }

  async submitUserReply(
    input: SubmitUserReplyInput,
  ): Promise<SubmitUserMessageResult> {
    return this.withCloudWrite(async () => {
      const meta = this.assertAccess(input);
    this.assertMessageInput(input.channelId, input.clientMessageId, input.text);
    if (!isValidMessageId(input.replyToMessageId)) {
      throw new Error("invalid_message");
    }
    const acceptedCapabilities = validateAcceptedCapabilityIntersection(
      input.acceptedCapabilities,
    );
    this.assertRichDeviceProfile(
      input.deviceId,
      input.deviceGeneration,
      input.capabilityRevision,
      acceptedCapabilities,
      "reply_references",
    );
    const authority = this.assertAvailableChannel(input.channelId);
      const channel = authority.channel;
      const requestFingerprint = await this.fingerprint(
        meta,
        "reply_submission",
        stableJson({
          type: "send_reply",
          channelId: input.channelId,
          clientMessageId: input.clientMessageId,
          replyToMessageId: input.replyToMessageId,
          text: input.text,
        }),
        this.submission(input.channelId, input.clientMessageId)
          ?.fingerprint_key_version ?? this.fingerprintWriterVersion(),
      );
      this.assertSameLifecycle(meta);
    this.assertRichDeviceProfile(
      input.deviceId,
      input.deviceGeneration,
      input.capabilityRevision,
      acceptedCapabilities,
      "reply_references",
    );
      const channelAfterHash = this.channel(input.channelId);
    if (
      channelAfterHash === null ||
      channelAfterHash.revision !== channel.revision ||
      !this.channelAuthorityIsCurrent(authority)
    ) {
      throw new Error("channel_not_found");
    }
    const duplicate = this.submission(input.channelId, input.clientMessageId);
    if (duplicate !== null) {
      const result = this.duplicateSubmission(
        meta,
        input,
        duplicate,
        requestFingerprint,
      );
      await this.scheduleNextAlarm();
      return result;
    }

      const contentHash = await this.fingerprint(
        meta,
        "message_content",
        input.text,
      );
      this.assertSameLifecycle(meta);

    const target = this.message(input.channelId, input.replyToMessageId);
    if (!messageHasAvailableContent(target)) {
      throw new Error("reply_target_unavailable");
    }
    const targetDecrypted = await this.decrypt(
      {
        aad_version: target.aad_version,
        key_version: target.key_version,
        nonce: target.nonce,
        ciphertext: target.ciphertext,
      },
      messageContentIdentity(target),
    );
    const targetPayload = this.richPayloadFromDecrypted(targetDecrypted);
    if ("contentKind" in targetPayload && targetPayload.contentKind !== "media") {
      throw new Error("reply_target_unavailable");
    }
      this.assertSameLifecycle(meta);
    const targetAfterDecrypt = this.message(
      input.channelId,
      input.replyToMessageId,
    );
      if (
      !this.channelAuthorityIsCurrent(authority) ||
      targetAfterDecrypt === null ||
        !this.sameFingerprintMessageMetadata(targetAfterDecrypt, target) ||
        !messageHasAvailableContent(targetAfterDecrypt) ||
        targetAfterDecrypt.expires_at <= Date.now()
      ) {
        throw new Error("reply_target_unavailable");
      }

      const now = Date.now();
      const expiresAt = now + this.cloudHistoryAge();
      const bufferId = crypto.randomUUID();
      const eventId = crypto.randomUUID();
    const quote: NonNullable<StoredInboundPayloadV1["rich"]> = {
      replyToMessageId: target.message_id,
      replyTo: {
        text: replySnapshot(targetPayload.fallbackText),
        author: target.direction === "hermes" ? "Hermes" : "Owner",
        isOwn: target.direction === "hermes",
      },
    };
    const messagePayload = richPayload(input.text, "plain", {
      replyToMessageId: target.message_id,
      reactions: [],
    });
    const encodedMessage = encodeStoredRichPayload(messagePayload);
      const [messageCopy, queueCopy, eventCopy] = await Promise.all([
        this.encrypt(encodedMessage, {
          kind: "message",
          recordId: `${input.channelId}:${input.clientMessageId}`,
          direction: "app_to_hermes",
          channelId: input.channelId,
          messageId: input.clientMessageId,
          eventType: "message_content",
          createdAt: now,
          expiresAt,
          revision: 1,
        }),
      this.encrypt(
        encodeStoredInboundPayload(inboundPayload(input.text, quote)),
        {
          kind: "inbound",
          recordId: bufferId,
          direction: "app_to_hermes",
          channelId: input.channelId,
          messageId: input.clientMessageId,
          eventType: "inbound_message",
          createdAt: now,
          expiresAt,
          revision: 1,
        },
      ),
      this.encrypt(encodedMessage, {
        kind: "event",
        recordId: eventId,
        direction: "app_to_hermes",
        channelId: input.channelId,
        messageId: input.clientMessageId,
        eventType: "message_created",
        createdAt: now,
        expiresAt,
        revision: 1,
      }),
      ]);
      await this.waitAtCryptoBarrier("submit");
      this.purgeBeforeRetainedWrite(Date.now(), input.channelId);

      const result = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(meta);
      this.assertRichDeviceProfile(
        input.deviceId,
        input.deviceGeneration,
        input.capabilityRevision,
        acceptedCapabilities,
        "reply_references",
      );
        const currentChannel = this.channel(input.channelId);
      if (
        currentChannel === null ||
        currentChannel.revision !== channel.revision ||
        !this.channelAuthorityIsCurrent(authority)
      ) {
        throw new Error("channel_not_found");
      }
      const raced = this.submission(input.channelId, input.clientMessageId);
      if (raced !== null) {
        return this.duplicateSubmission(
          meta,
          input,
          raced,
          requestFingerprint,
        );
      }
      const currentTarget = this.message(
        input.channelId,
        input.replyToMessageId,
      );
        if (
          currentTarget === null ||
          !this.sameFingerprintMessageMetadata(currentTarget, target) ||
          !messageHasAvailableContent(currentTarget) ||
          currentTarget.expires_at <= Date.now()
        ) {
        throw new Error("reply_target_unavailable");
      }
      if (this.count("inbound_queue") >= MAX_INBOUND_QUEUE) {
        throw new Error("inbound_queue_quota_exceeded");
      }
      if (!this.hasReceiptAdmissionRoom()) {
        throw new Error("idempotency_quota_exceeded");
      }
      this.assertEventAndByteCapacity(
        messageCopy.byteLength + queueCopy.byteLength + eventCopy.byteLength,
        input.channelId,
      );
      if (this.message(input.channelId, input.clientMessageId) !== null) {
        throw new Error("message_id_conflict");
      }
      const submissionWriteFingerprint = this.writeFingerprint(requestFingerprint);
      this.insertMessage(
        input.channelId,
        input.clientMessageId,
        "user",
        contentHash,
        messageCopy,
        expiresAt,
        now,
      );
      this.insertQueue(
        bufferId,
        input.channelId,
        input.clientMessageId,
        queueCopy,
        expiresAt,
        now,
      );
      const event = this.insertEvent(
        "message_created",
        input.channelId,
        input.clientMessageId,
        eventId,
        eventCopy,
        "app_to_hermes",
        now,
        expiresAt,
      );
        this.mutateSql(
          `INSERT INTO user_submissions
         (channel_id, client_message_id, content_hash, fingerprint_key_version, buffer_id, event_id,
          event_sequence, expires_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
          input.channelId,
          input.clientMessageId,
          submissionWriteFingerprint.digest,
          submissionWriteFingerprint.keyVersion,
          bufferId,
          eventId,
          event.sequence,
          expiresAt,
        );
      return {
        gatewayId: meta.gateway_id,
        channelId: input.channelId,
        messageId: input.clientMessageId,
        bufferId,
        eventId,
        sequence: event.sequence,
      };
      });
      await this.scheduleNextAlarm();
      this.assertSameLifecycle(meta);
      await this.deliverStoredEvent(meta, result.sequence);
      await this.drainReadyHermesSockets();
      this.assertSameLifecycle(meta);
      return result;
    });
  }

  async submitUserMedia(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
    action: SendMediaAction;
  },
  ): Promise<NonNullable<MediaActionStatus["acceptedResult"]>> {
    return this.withCloudWrite(async () => {
      const lifecycle = this.assertPrivateMediaProfile(input);
      const action = input.action;
    if (!isOpaqueUuid(action.mediaActionId) || !isOpaqueUuid(action.mediaId) ||
        !isOpaqueUuid(action.channelId) || !isValidMessageId(action.clientMessageId) ||
        Array.from(action.caption).length > MAX_MESSAGE_LENGTH) {
      throw new Error("invalid_media_request");
    }
    if (action.replyToMessageId !== undefined) {
      if (!isValidMessageId(action.replyToMessageId)) {
        throw new Error("invalid_media_request");
      }
      this.assertRichDeviceProfile(
        input.deviceId,
        input.deviceGeneration,
        input.capabilityRevision,
        input.acceptedCapabilities,
        "reply_references",
      );
    }
    const authority = this.assertAvailableChannel(action.channelId);
      const row = this.mediaAction(action.mediaActionId);
    if (row === null || row.media_id !== action.mediaId ||
        row.device_id !== input.deviceId ||
        row.device_generation !== input.deviceGeneration) {
      throw new Error("media_action_conflict");
    }
    if (row.expires_at <= Date.now()) throw new Error("media_action_expired");
      const priorStatus = await this.mediaStatus(lifecycle, row);
      const uploadIntent = priorStatus.uploadIntent;
    if (uploadIntent === null || uploadIntent.channelId !== action.channelId ||
        uploadIntent.clientMessageId !== action.clientMessageId ||
        uploadIntent.mediaKind !== action.mediaKind ||
        priorStatus.verifiedSha256 === null) {
      throw new Error("media_action_conflict");
    }
    const sendIntent: MediaSendIntent = {
      type: "send_media",
      channelId: action.channelId,
      clientMessageId: action.clientMessageId,
      mediaActionId: action.mediaActionId,
      mediaId: action.mediaId,
      mediaKind: action.mediaKind,
      caption: action.caption,
      ...(action.replyToMessageId === undefined
        ? {}
        : { replyToMessageId: action.replyToMessageId }),
    };
    const sendFingerprint = await this.fingerprint(
      lifecycle,
      "media_send",
      stableJson(sendIntent),
    );
    const currentAfterPreparation = this.mediaAction(action.mediaActionId);
    if (currentAfterPreparation === null) {
      throw new Error("media_action_conflict");
    }
    if (currentAfterPreparation.expires_at <= Date.now()) {
      throw new Error("media_action_expired");
    }
      if (!this.sameFingerprintMediaMetadata(currentAfterPreparation, row)) {
        if (
          currentAfterPreparation.fingerprint_key_version !==
            row.fingerprint_key_version
        ) throw new FingerprintPreparationRestart();
        throw new Error("media_action_conflict");
      }
      if (row.state === "committed") {
      if (priorStatus.sendIntent === null || priorStatus.acceptedResult === null) {
        throw new Error("media_action_conflict");
      }
      const priorFingerprint = await this.fingerprint(
        lifecycle,
        "media_send",
        stableJson(priorStatus.sendIntent),
      );
        await this.waitAtCryptoBarrier("media_send_replay");
        this.assertSameLifecycle(lifecycle);
        this.assertPrivateMediaProfile(input);
      if (!this.channelAuthorityIsCurrent(authority)) {
        throw new Error("channel_not_found");
      }
      const currentReplay = this.mediaAction(action.mediaActionId);
      if (currentReplay !== null && currentReplay.expires_at <= Date.now()) {
        throw new Error("media_action_expired");
      }
        if (
          currentReplay === null ||
          !this.sameFingerprintMediaMetadata(currentReplay, row) ||
          !constantTimeEqual(priorFingerprint.digest, this.writeFingerprint(sendFingerprint).digest)
        ) {
          throw new Error("media_action_conflict");
        }
        return priorStatus.acceptedResult;
      }
    if (row.state !== "ready") throw new Error("media_not_ready");
    if (row.submission_event_sequence !== null) {
      throw new Error("media_action_conflict");
    }
      const object = this.mediaObject(action.mediaId);
    if (object === null || object.media_action_id !== action.mediaActionId ||
        object.state !== "READY_UNREFERENCED" ||
        object.expires_at <= Date.now()) {
      throw new Error("media_not_ready");
    }
      let quote: StoredMediaInboundPayloadV2["rich"] = null;
      let replyTarget: MessageRow | null = null;
    if (action.replyToMessageId !== undefined) {
      const target = this.message(action.channelId, action.replyToMessageId);
      if (!messageHasAvailableContent(target)) {
        throw new Error("reply_target_unavailable");
      }
      const decrypted = await this.decrypt({
        aad_version: target.aad_version,
        key_version: target.key_version,
        nonce: target.nonce,
        ciphertext: target.ciphertext,
      }, messageContentIdentity(target));
      const payload = this.richPayloadFromDecrypted(decrypted);
      if ("contentKind" in payload && payload.contentKind !== "media") {
        throw new Error("reply_target_unavailable");
      }
      replyTarget = target;
      quote = {
        replyToMessageId: target.message_id,
        replyTo: {
          text: replySnapshot(payload.fallbackText),
          author: target.direction === "hermes" ? "Hermes" : "Owner",
          isOwn: target.direction === "hermes",
        },
      };
    }
    const media: StoredMediaRefV1 = {
      mediaId: action.mediaId,
      kind: action.mediaKind,
      mime: uploadIntent.mime,
      filename: uploadIntent.filename,
      size: uploadIntent.size,
      sha256: priorStatus.verifiedSha256,
    };
    const fallbackText = action.caption.length === 0
      ? mediaFallbackText(action.mediaKind)
      : action.caption;
    const messagePayload: StoredMediaEventPayloadV2 = {
      storageVersion: 2,
      contentKind: "media",
      caption: action.caption,
      fallbackText,
      rich: {
        textFormat: "plain",
        replyToMessageId: action.replyToMessageId ?? null,
        reactions: [],
      },
      media,
    };
    const queuePayload: StoredMediaInboundPayloadV2 = {
      storageVersion: 2,
      contentKind: "media",
      caption: action.caption,
      fallbackText,
      rich: quote,
      media,
    };
      const now = Date.now();
      const expiresAt = now + this.cloudHistoryAge();
      const bufferId = crypto.randomUUID();
      const eventId = crypto.randomUUID();
      const predictedSequence = this.nextEventSequence();
    const acceptedResult: NonNullable<MediaActionStatus["acceptedResult"]> = {
      protocolVersion: 2,
      type: "message_accepted",
      gatewayId: lifecycle.gateway_id,
      channelId: action.channelId,
      messageId: action.clientMessageId,
      bufferId,
      eventId,
      sequence: predictedSequence,
    };
    const nextMetadata: MediaActionMetadata = {
      uploadIntent,
      sendIntent,
      verifiedSha256: priorStatus.verifiedSha256,
      acceptedResult,
    };
      const [messageCopy, queueCopy, eventCopy, statusCopy] = await Promise.all(
        [
          this.encrypt(encodeStoredRichPayload(messagePayload), {
            kind: "message",
            recordId: `${action.channelId}:${action.clientMessageId}`,
            direction: "app_to_hermes",
            channelId: action.channelId,
            messageId: action.clientMessageId,
            eventType: "message_content",
            createdAt: now,
            expiresAt,
            revision: 1,
          }, "media_payload_v1"),
      this.encrypt(encodeStoredInboundPayload(queuePayload), {
        kind: "inbound", recordId: bufferId, direction: "app_to_hermes",
        channelId: action.channelId, messageId: action.clientMessageId,
        eventType: "inbound_message", createdAt: now, expiresAt, revision: 1,
      }, "media_payload_v1"),
      this.encrypt(encodeStoredRichPayload(messagePayload), {
        kind: "event", recordId: eventId, direction: "app_to_hermes",
        channelId: action.channelId, messageId: action.clientMessageId,
        eventType: "message_created", createdAt: now, expiresAt, revision: 1,
      }, "media_payload_v1"),
      this.encrypt(JSON.stringify(nextMetadata), mediaMetadataIdentity(
        action.mediaActionId, "", "", row.created_at, row.expires_at,
        row.revision + 1,
      ), "media_payload_v1"),
        ],
      );
      await this.waitAtCryptoBarrier("submit");
      let result: typeof acceptedResult;
      try {
      result = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        this.assertPrivateMediaProfile(input);
      if (!this.channelAuthorityIsCurrent(authority)) {
        throw new Error("channel_not_found");
      }
        if (replyTarget !== null) {
        const currentTarget = this.message(
          action.channelId,
          action.replyToMessageId!,
        );
          if (
            currentTarget === null ||
            !this.sameFingerprintMessageMetadata(currentTarget, replyTarget) ||
            !messageHasAvailableContent(currentTarget)
          ) {
          throw new Error("reply_target_unavailable");
        }
        }
      const currentAction = this.mediaAction(action.mediaActionId);
        const currentObject = this.mediaObject(action.mediaId);
        const commitNow = Date.now();
      if (currentAction !== null && currentAction.expires_at <= commitNow) {
        throw new Error("media_action_expired");
      }
        if (
          currentAction === null ||
          !this.sameFingerprintMediaMetadata(currentAction, row) ||
          currentAction.state !== "ready" ||
          currentAction.submission_event_sequence !== null ||
          currentObject === null ||
          !sameMediaObjectContentIdentity(currentObject, object) ||
          currentObject.state !== "READY_UNREFERENCED" ||
          currentObject.expires_at !== object.expires_at ||
          currentObject.revision !== object.revision ||
          currentObject.expires_at <= commitNow ||
          this.nextEventSequence() !== predictedSequence
        ) {
          throw new Error("media_action_conflict");
        }
      if (this.count("inbound_queue") >= MAX_INBOUND_QUEUE) {
        logMediaActionRefused("send", "inbound_queue");
        throw new Error("media_quota_exceeded");
      }
      if (!this.hasReceiptAdmissionRoom(0)) {
        logMediaActionRefused("send", "receipt_room");
        throw new Error("media_quota_exceeded");
      }
      this.assertMediaReferenceCapacity(currentObject.plaintext_size);
      this.assertEventAndByteCapacity(
        messageCopy.byteLength + queueCopy.byteLength + eventCopy.byteLength,
        action.channelId,
      );
      if (this.message(action.channelId, action.clientMessageId) !== null) {
        throw new Error("message_id_conflict");
      }
      this.insertMessage(action.channelId, action.clientMessageId, "user",
        sendFingerprint, messageCopy, expiresAt, now);
      this.insertQueue(bufferId, action.channelId, action.clientMessageId,
        queueCopy, expiresAt, now);
      const event = this.insertEvent("message_created", action.channelId,
        action.clientMessageId, eventId, eventCopy, "app_to_hermes", now,
        expiresAt, action.mediaId);
        if (event.sequence !== predictedSequence) {
          throw new Error("media_action_conflict");
        }
        this.mutateSql(
          `INSERT INTO user_submissions
         (channel_id,client_message_id,content_hash,fingerprint_key_version,buffer_id,event_id,event_sequence,expires_at)
         VALUES (?,?,?,?,?,?,?,?)`,
          action.channelId,
          action.clientMessageId,
          this.writeFingerprint(sendFingerprint).digest,
          this.writeFingerprint(sendFingerprint).keyVersion,
          bufferId,
          eventId,
          event.sequence,
          expiresAt,
        );
      this.mutateSql(
        "DELETE FROM media_links WHERE media_id=? AND link_kind='prepared_action'",
        action.mediaId,
      );
      for (const link of [["inbound_queue", bufferId], ["app_event", eventId]] as const) {
        this.mutateSql(
          "INSERT INTO media_links(media_id,link_kind,link_id,expires_at) VALUES (?,?,?,?)",
          action.mediaId, link[0], link[1], expiresAt,
        );
      }
      this.mutateSql(
        "UPDATE media_objects SET state='READY_REFERENCED',revision=revision+1 WHERE media_id=?",
        action.mediaId,
      );
      this.mutateSql(
        `UPDATE media_actions SET state='committed',aad_version=?,key_version=?,
         nonce=?,ciphertext=?,submission_event_sequence=?,revision=?
         WHERE media_action_id=? AND revision=?
           AND submission_event_sequence IS NULL`,
        statusCopy.aadVersion, statusCopy.keyVersion, statusCopy.nonce,
        statusCopy.ciphertext, event.sequence, row.revision + 1,
        action.mediaActionId, row.revision,
      );
        return acceptedResult;
      });
      } catch (error) {
        logMediaSendQuotaRefusal(error);
        throw error;
      }
      await this.deliverStoredEvent(lifecycle, result.sequence);
      await this.drainReadyHermesSockets();
      return result;
    });
  }

  private prompt(id: string): PromptRow | null {
    return this.ctx.storage.sql.exec<PromptRow>("SELECT * FROM app_prompts WHERE prompt_id = ? AND expires_at > ?", id, Date.now()).toArray()[0] ?? null;
  }

  private promptAnswer(id: string): AnswerRow | null {
    return this.ctx.storage.sql.exec<AnswerRow>("SELECT * FROM app_prompt_answers WHERE answer_id = ? AND expires_at > ?", id, Date.now()).toArray()[0] ?? null;
  }

  private answerForPrompt(id: string): AnswerRow | null {
    return this.ctx.storage.sql.exec<AnswerRow>("SELECT * FROM app_prompt_answers WHERE prompt_id = ? AND expires_at > ?", id, Date.now()).toArray()[0] ?? null;
  }

  private async promptPayload(row: PromptRow): Promise<StoredPromptPayloadV1> {
    if (row.key_version === null || row.nonce === null || row.ciphertext === null) throw new Error("prompt_unavailable");
    const decoded = this.richPayloadFromDecrypted(await this.decrypt({
      aad_version: row.aad_version, key_version: row.key_version, nonce: row.nonce, ciphertext: row.ciphertext,
    }, {
      kind: "prompt", recordId: row.prompt_id, direction: "hermes_to_app",
      channelId: row.channel_id, messageId: row.prompt_message_id, eventType: "prompt_snapshot",
      createdAt: row.snapshot_created_at, expiresAt: row.snapshot_expires_at, revision: row.snapshot_revision,
    }));
    if (!("contentKind" in decoded) || decoded.contentKind !== "prompt" ||
        decoded.prompt.promptId !== row.prompt_id) {
      throw new Error("retained_content_unavailable");
    }
    return { ...decoded, prompt: { ...decoded.prompt, state: row.state, ownerEvidence: row.owner_evidence, selectedOptionId: row.selected_option_id } };
  }

  private async preparePromptEdit(
    row: PromptRow,
    state: PromptState,
    evidence: OwnerEvidence,
    option: string | null,
    allowArchived = false,
  ): Promise<PromptEdit> {
    const message = this.message(row.channel_id, row.prompt_message_id);
    const authority = this.channelAuthority(row.channel_id);
    const channel = authority?.channel ?? null;
    if (message === null || channel === null || authority === null ||
        !allowArchived && this.channelIsEffectivelyArchived(authority)) {
      throw new Error("prompt_unavailable");
    }
    const payload = await this.promptPayload(row);
    payload.prompt = { ...payload.prompt, state, ownerEvidence: evidence, selectedOptionId: option };
    const now = Date.now();
    const expiresAt = now + this.cloudHistoryAge();
    const eventId = crypto.randomUUID();
    const encoded = encodeStoredRichPayload(payload);
    const [messageCopy, eventCopy] = await Promise.all([
      this.encrypt(encoded, { ...messageContentIdentity(message), revision: message.revision + 1 }),
      this.encrypt(encoded, { kind: "event", recordId: eventId, direction: "hermes_to_app",
        channelId: row.channel_id, messageId: row.prompt_message_id, eventType: "message_edited", createdAt: now, expiresAt, revision: 1 }),
    ]);
    return {
      row,
      message,
      channel,
      authority,
      payload,
      eventId,
      now,
      expiresAt,
      messageCopy,
      eventCopy,
      allowArchived,
    };
  }

  private assertPromptEditCurrent(edit: PromptEdit): void {
    const current = this.prompt(edit.row.prompt_id);
    const channel = this.channel(edit.channel.channel_id);
    const message = this.message(edit.row.channel_id, edit.row.prompt_message_id);
    if (current === null || current.revision !== edit.row.revision ||
        current.snapshot_revision !== edit.row.snapshot_revision || current.key_version === null ||
        channel === null || channel.revision !== edit.channel.revision ||
        !this.channelAuthorityMetadataIsCurrent(edit.authority) ||
        !edit.allowArchived && this.channelIsEffectivelyArchived(edit.authority) ||
        message === null || message.revision !== edit.message.revision) throw new Error("prompt_unavailable");
    // Final display ACK can scrub ciphertext without changing message identity.
  }

  private commitPromptEdit(edit: PromptEdit, release: boolean): number {
    this.retentionWriteChannel = edit.row.channel_id;
    this.retentionWriteMessage = edit.row.prompt_message_id;
    this.assertPromptEditCurrent(edit);
    const bytes = edit.messageCopy.byteLength + edit.eventCopy.byteLength;
    this.assertPromptCapacity(bytes - (release ? encryptedStoredBytes(edit.row) : 0), release ? -1 : 0,
      release ? -(encryptedStoredBytes(edit.row) * 2 + 512) : 0,edit.row.channel_id);
    const prompt = edit.payload.prompt;
    this.mutateSql(`UPDATE app_prompts SET state = ?, owner_evidence = ?, selected_option_id = ?, revision = revision + 1
      WHERE prompt_id = ?`, prompt.state, prompt.ownerEvidence, prompt.selectedOptionId, edit.row.prompt_id);
    if (release) {
      this.mutateSql("UPDATE app_prompts SET key_version = NULL, nonce = NULL, ciphertext = NULL WHERE prompt_id = ?", edit.row.prompt_id);
      this.cleanup().invalidatePressure(edit.row.channel_id);
      this.cleanup().admitEvent(edit.row.channel_id, edit.now);
    }
    // Evicting the last old event can scrub this message. Restore its final
    // encrypted revision after admission, in the same committing transaction.
    this.mutateSql(`UPDATE messages SET aad_version = ?, key_version = ?, nonce = ?, ciphertext = ?, revision = revision + 1
      WHERE channel_id = ? AND message_id = ?`, edit.messageCopy.aadVersion, edit.messageCopy.keyVersion,
      edit.messageCopy.nonce, edit.messageCopy.ciphertext, edit.row.channel_id, edit.row.prompt_message_id);
    return this.insertEvent("message_edited", edit.row.channel_id, edit.row.prompt_message_id, edit.eventId,
      edit.eventCopy, "hermes_to_app", edit.now, edit.expiresAt).sequence;
  }

  private promptReservations(): { slots: number; bytes: number } {
    return budgetSql(this.ctx.storage.sql).exec<{ slots: number; bytes: number }>(`SELECT COUNT(*) AS slots,
      COALESCE(SUM(2 * (LENGTH(nonce) + LENGTH(ciphertext)) + 512),0) AS bytes
      FROM app_prompts WHERE key_version IS NOT NULL`).one();
  }

  private history():RetainedHistory {return new RetainedHistory(this.ctx.storage.sql,this.testRetainedReceiptLimit);}
  private hasByteCapacity(additionalBytes:number):boolean{return this.history().hasActiveRoom(additionalBytes,0);}

  private hasReceiptAdmissionRoom(slots = 1): boolean {
    // SQL is the history authority: reaching its ceiling must enter the
    // atomic cleanup retry. The existing lower fixture ceiling is an extra
    // admission gate, independent of those SQL history guards.
    return this.testRetainedReceiptLimit === MAX_RETAINED_RECEIPTS || this.history().hasReceiptRoom(slots);
  }

  private hasOutboundCapacity(slots = 1): boolean {
    // Prompt IDs are retained receipts too; the ledger counts them once.
    return this.hasReceiptAdmissionRoom(slots);
  }

  private assertPromptCapacity(
    additionalBytes: number,
    slots = 0,
    reservedBytes = 0,
    channelId?:string,
  ): void {
    this.cleanup().releaseInactiveDispatch(Date.now(), channelId);
    if (!this.history().hasActiveRoom(0,1+slots,channelId)) {
      throw new Error("app_event_quota_exceeded");
    }
    if (!this.history().hasActiveRoom(additionalBytes+reservedBytes,1+slots,channelId)) throw new Error("undelivered_byte_quota_exceeded");
  }

  private replayAnswer(
    row: AnswerRow,
    fingerprint: TaggedFingerprint,
  ): PromptAnswerResult {
    if (
      !this.fingerprintMatches(
        row.fingerprint_hash,
        row.fingerprint_key_version,
        fingerprint,
      )
    ) throw new Error("action_id_conflict");
    return JSON.parse(row.result_json) as PromptAnswerResult;
  }

  private assertAnswerTarget(input: AnswerPromptAction): PromptRow {
    const row = this.prompt(input.promptId);
    if (row === null || row.channel_id !== input.channelId || row.prompt_message_id !== input.promptMessageId) throw new Error("prompt_unavailable");
    if (this.answerForPrompt(row.prompt_id) !== null) {
      throw new Error("prompt_already_answered");
    }
    const selected = this.readyControlSocket(true);
    if (row.state !== "open" || row.owner_evidence !== "matching" || row.snapshot_expires_at <= Date.now() || row.key_version === null ||
        selected === null || selected.attachment.connectionNonce !== row.owner_connection_nonce ||
        selected.attachment.promptOwnerNonce !== row.owner_nonce) throw new Error("prompt_unavailable");
    return row;
  }

  async submitPromptAnswer(
    input: ControlAdmission & AnswerPromptAction,
  ): Promise<PromptAnswerResult> {
    return this.withCloudWrite(async () => {
    const copied = { ...input, acceptedCapabilities: [...input.acceptedCapabilities] };
    for (let attempt = 0; attempt < 8; attempt += 1) {
      try {
        return await this.submitPromptAnswerAttempt(copied);
      } catch (error) {
        if (!(error instanceof Error) || error.message !== "control_identity_collision") throw error;
      }
    }
    throw new Error("control_identity_unavailable");
      });
  }

  private async submitPromptAnswerAttempt(
    input: ControlAdmission & AnswerPromptAction,
  ): Promise<PromptAnswerResult> {
    input = { ...input, acceptedCapabilities: [...input.acceptedCapabilities] };
    const body = { type: input.type, channelId: input.channelId, answerId: input.answerId,
      promptMessageId: input.promptMessageId, promptId: input.promptId, optionId: input.optionId };
    if (!isAnswerPromptAction(body)) throw new Error("invalid_request");
    const { meta, channel, authority } = this.assertControlAdmission(input, "interactive_prompts");
    this.purgeBeforeRetainedWrite(Date.now(), input.channelId);
    const fingerprint = await this.fingerprint(
      meta,
      "prompt_answer",
      stableJson(body),
      this.promptAnswer(input.answerId)?.fingerprint_key_version ??
        this.fingerprintWriterVersion(),
    );
    this.assertSameLifecycle(meta);
    this.assertControlAdmission(input, "interactive_prompts");
    const prior = this.promptAnswer(input.answerId);
    if (prior !== null) return this.replayAnswer(prior, fingerprint);
    const row = this.assertAnswerTarget(body);
    const payload = await this.promptPayload(row);
    if (!payload.prompt.options.some((o) => o.id === input.optionId)) {
      throw new Error("invalid_prompt_option");
    }
    const messageId = this.newControlMessageId();
    const bufferId = crypto.randomUUID();
    const now = Date.now();
    const [edit, queueCopy] = await Promise.all([
      this.preparePromptEdit(row, "submitted", "matching", input.optionId),
      this.encrypt(
        encodeStoredInboundPayload({
          storageVersion: 1,
          contentKind: "prompt_response",
          fallbackText: `/${input.optionId}`, promptResponse: {
          prompt_id: input.promptId, option_id: input.optionId, prompt_message_id: input.promptMessageId,
        },
        }), { kind: "inbound", recordId: bufferId, direction: "app_to_hermes", channelId: input.channelId,
        messageId, eventType: "inbound_message", createdAt: now, expiresAt: row.snapshot_expires_at, revision: 1 },
      ),
    ]);
    await this.waitAtCryptoBarrier("prompt_answer");
    const accepted = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(meta);
      const currentAdmission = this.assertControlAdmission(input, "interactive_prompts");
      const raced = this.promptAnswer(input.answerId);
      if (raced !== null) { return { result: this.replayAnswer(raced, fingerprint), fresh: false };
      }
      if (currentAdmission.channel.revision !== channel.revision ||
          !this.channelAuthorityIsCurrent(authority)) {
        throw new Error("channel_not_found");
      }
      const current = this.assertAnswerTarget(body);
      if (current.revision !== row.revision) {
        throw new Error("prompt_unavailable");
      }
      if (!this.controlIdentityAvailable(messageId)) {
        throw new Error("control_identity_collision");
      }
      this.assertPromptEditCurrent(edit);
      if (this.count("inbound_queue") >= MAX_INBOUND_QUEUE) {
        throw new Error("inbound_queue_quota_exceeded");
      }
      if (!this.hasReceiptAdmissionRoom()) {
        throw new Error("idempotency_quota_exceeded");
      }
      this.assertPromptCapacity(2*queueCopy.byteLength + edit.messageCopy.byteLength + edit.eventCopy.byteLength,0,0,row.channel_id);
      const writeFingerprint = this.writeFingerprint(fingerprint);
      this.insertQueue(bufferId, input.channelId, messageId, queueCopy, row.snapshot_expires_at, now);
      const sequence = this.commitPromptEdit(edit, false);
      const result: PromptAnswerResult = { protocolVersion: 2, gatewayId: meta.gateway_id,
        ...body, type: "prompt_answer_accepted", state: "submitted", bufferId, eventId: edit.eventId, sequence };
      this.retentionWriteChannel = input.channelId;
      this.mutateSql(
        `INSERT INTO app_prompt_answers
        (answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,fingerprint_key_version,device_id,device_generation,
         capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,acked_connection_nonce,state,
         result_json,created_at,expires_at,revision) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,'[]',NULL,'submitted',?,?,?,1)`,
        input.answerId,
        input.promptId,
        input.channelId,
        input.promptMessageId,
        input.optionId,
        writeFingerprint.digest,
        writeFingerprint.keyVersion,
        input.deviceId,
        input.deviceGeneration,
        input.capabilityRevision,
        messageId,
        bufferId,
        JSON.stringify(result),
        now,
        now + this.cloudHistoryAge(),
      );
      return { result, fresh: true };
    });
    await this.scheduleNextAlarm();
    if (accepted.fresh) {
      await this.deliverStoredEvent(meta, accepted.result.sequence);
      await this.drainReadyHermesSockets();
    }
    return accepted.result;
  }

  private assertControlAdmission(input: ControlAdmission & { channelId: string }, capability: "interactive_prompts" | "live_stop"): { meta: MetaRow; channel: ChannelRow; authority: ChannelAuthority } {
    const meta = this.assertAccess(input);
    const accepted = validateAcceptedCapabilityIntersection(input.acceptedCapabilities);
    const profile = this.assertRichDeviceProfile(input.deviceId, input.deviceGeneration, input.capabilityRevision, accepted);
    if (!effectiveAppCapabilities(profile.capabilities, accepted).includes(capability)) throw new Error("unsupported_action");
    const authority = this.assertAvailableChannel(input.channelId);
    return { meta, channel: authority.channel, authority };
  }

  private readyControlSocket(
    includeBuffered = false,
  ): { socket: WebSocket; attachment: SocketAttachment } | null {
    for (const socket of this.ctx.getWebSockets("hermes")) {
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
      if (attachment?.role === "hermes" && attachment.authenticated === true &&
          attachment.ready === true && (includeBuffered || attachment.bufferedOnly !== true) &&
          socket.readyState === WebSocket.OPEN && this.attachmentIsActive(attachment)) return { socket, attachment };
    }
    return null;
  }

  private controlIdentityAvailable(id: string): boolean {
    return this.ctx.storage.sql.exec<{ count: number }>(`SELECT (
      EXISTS(SELECT 1 FROM messages WHERE message_id = ?) +
      EXISTS(SELECT 1 FROM user_submissions WHERE client_message_id = ?) +
      EXISTS(SELECT 1 FROM inbound_queue WHERE client_message_id = ?) +
      EXISTS(SELECT 1 FROM app_prompt_answers WHERE control_message_id = ?) +
      EXISTS(SELECT 1 FROM app_control_actions WHERE control_message_id = ?)
    ) AS count`, id, id, id, id, id).one().count === 0;
  }

  private newControlMessageId(): string {
    for (let attempt = 0; attempt < 8; attempt += 1) {
      const id = crypto.randomUUID();
      if (this.controlIdentityAvailable(id)) return id;
    }
    throw new Error("control_identity_unavailable");
  }

  private controlAction(id: string): ControlRow | null {
    return this.ctx.storage.sql.exec<ControlRow>(
      "SELECT * FROM app_control_actions WHERE client_action_id = ? AND expires_at > ?", id, Date.now(),
    ).toArray()[0] ?? null;
  }

  private replayStop(
    row: ControlRow,
    fingerprint: TaggedFingerprint,
  ): StopResult {
    if (
      !this.fingerprintMatches(
        row.fingerprint_hash,
        row.fingerprint_key_version,
        fingerprint,
      )
    ) throw new Error("action_id_conflict");
    if (row.state !== "requested" || row.result_json === null) {
      throw new Error("stop_outcome_unknown");
    }
    return JSON.parse(row.result_json) as StopResult;
  }

  async requestLiveStop(
    input: ControlAdmission & StopRunAction,
  ): Promise<StopResult> {
    return this.withFingerprintOperation(async () => {
    input = { ...input, acceptedCapabilities: [...input.acceptedCapabilities] };
    const body = { type: input.type, channelId: input.channelId, clientActionId: input.clientActionId };
    if (!isStopRunAction(body)) throw new Error("invalid_request");
    const { meta, channel, authority } = this.assertControlAdmission(input, "live_stop");
      this.purgeBeforeRetainedWrite(Date.now(), input.channelId);
      const fingerprint = await this.fingerprint(
        meta,
        "stop_action",
        stableJson(body),
        this.controlAction(input.clientActionId)?.fingerprint_key_version ??
          this.fingerprintWriterVersion(),
      );
      this.assertSameLifecycle(meta);
      this.assertControlAdmission(input, "live_stop");
      const prior = this.controlAction(input.clientActionId);
    if (prior !== null) return this.replayStop(prior, fingerprint);
      const selected = this.readyControlSocket();
    if (selected === null) throw new Error("hermes_not_connected");
      const credentials = await this.gatewayCredentials(meta);
      await this.waitAtCryptoBarrier("stop_prepare");
      const reservation = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(meta);
      const current = this.assertControlAdmission(input, "live_stop");
        const raced = this.controlAction(input.clientActionId);
        if (raced !== null) {
          return { replay: this.replayStop(raced, fingerprint) };
        }
      if (current.channel.revision !== channel.revision ||
          !this.channelAuthorityIsCurrent(authority)) {
        throw new Error("channel_not_found");
      }
        const ready = this.readyControlSocket();
      if (ready === null || ready.socket !== selected.socket || ready.attachment.connectionNonce !== selected.attachment.connectionNonce) throw new Error("hermes_not_connected");
        if (!this.hasReceiptAdmissionRoom()) {
          throw new Error("idempotency_quota_exceeded");
        }
        const messageId = this.newControlMessageId();
        const now = Date.now();
        const writeFingerprint = this.writeFingerprint(fingerprint);
        this.fingerprintSideEffect();
        this.retentionWriteChannel = input.channelId;
        this.mutateSql(
          `INSERT INTO app_control_actions
        (client_action_id,fingerprint_hash,fingerprint_key_version,channel_id,device_id,device_generation,capability_revision,
         control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
        VALUES (?,?,?,?,?,?,?,?,?,'reserved',NULL,?,?)`,
          input.clientActionId,
          writeFingerprint.digest,
          writeFingerprint.keyVersion,
          input.channelId,
          input.deviceId,
          input.deviceGeneration,
          input.capabilityRevision,
          messageId,
          selected.attachment.connectionNonce,
          now,
          now + this.cloudHistoryAge(),
        );
        return { messageId };
      });
    if (reservation.replay !== undefined) return reservation.replay;
      await this.waitAtCryptoBarrier("stop_reserved");
      const ready = this.readyControlSocket();
      // A reservation is never retried, including a stale socket or a send throw.
      if (ready === null || ready.socket !== selected.socket || ready.attachment.connectionNonce !== selected.attachment.connectionNonce ||
        this.controlAction(input.clientActionId)?.control_message_id !== reservation.messageId) {
      await this.scheduleNextAlarm();
      throw new Error("stop_outcome_unknown");
    }
      this.assertSameLifecycle(meta);
    const current = this.assertControlAdmission(input, "live_stop");
    if (current.channel.revision !== channel.revision ||
        !this.channelAuthorityIsCurrent(authority)) {
      throw new Error("stop_outcome_unknown");
    }
    try {
      this.failAtOutboundPoint("stop_send");
      this.assertOperationServing();
      selected.socket.send(jsonLine({ ...hermesInboundFrame({
        route: authority.route, channelName: channel.display_name,
        chatTopic: authority.route.threadId === null ? null : this.conversations().get(input.channelId)?.title ?? null,
        ownerId: credentials.ownerId, messageId: reservation.messageId!, payload: { stop: true },
      }) }));
      this.failAtOutboundPoint("stop_after_send");
    } catch (error) {
      void error;
      await this.scheduleNextAlarm();
      throw new Error("stop_outcome_unknown");
    }
      await this.waitAtCryptoBarrier("stop_sent");
    const result: StopResult = {
      protocolVersion: 2, type: "stop_requested", gatewayId: meta.gateway_id,
      channelId: input.channelId, clientActionId: input.clientActionId, state: "requested",
    };
    this.commitAlarmMutation(() => {
      this.assertSameLifecycle(meta);
      const row = this.controlAction(input.clientActionId);
      if (row?.control_message_id !== reservation.messageId || row?.state !== "reserved") throw new Error("stop_outcome_unknown");
      this.mutateSql("UPDATE app_control_actions SET state = 'requested', result_json = ? WHERE client_action_id = ?", JSON.stringify(result), input.clientActionId);
    });
      await this.scheduleNextAlarm();
      return result;
    });
  }

  async readEvents(input: {
    accountId: string;
    accountGeneration: string;
    gatewayId: string;
    gatewayGeneration: string;
    deviceId?: string;
    afterCursor: number;
    limit?: number;
  }): Promise<EventPage> {
    return this.withOperationServing(async () => {
    const meta = this.assertAccess(input);
    const sweptExpiry=this.purgeExpiredRowsThrottled(Date.now());
    if (!Number.isSafeInteger(input.afterCursor) || input.afterCursor < 0) {
      throw new Error("invalid_cursor");
    }
    const limit = input.limit ?? 50;
    if (!Number.isInteger(limit) || limit < 1 || limit > 100) {
      throw new Error("invalid_page_limit");
    }
    if (input.deviceId !== undefined) this.touchDevice(this.assertActiveDevice(input.deviceId));
    const device=input.deviceId===undefined ? null : this.device(input.deviceId);
    // A real expiry sweep shares this read budget. Wider cached pages keep
    // V1 replay working across a recently removed dispatch window.
    const rows=sqlBudgetLabel("legacyHistoryPage",()=>legacyHistoryPage<EventRow>(budgetSql(this.ctx.storage.sql),this.ctx.storage.kv,
      input.deviceId,device?.device_generation ?? "",input.afterCursor,device?.last_ack_cursor ?? 0,limit,Date.now(),sweptExpiry ? 2000 : 6000)).filter(row => this.cloudRowAvailable(row));
    const events: AppEvent[] = [];
    for (const row of rows) {
      events.push(
        projectAppEvent(
          await this.eventFromRow(meta, row, input.deviceId),
          1,
        ),
      );
    }
    if (this.cryptoBarrier?.point === "read_page") {
      await this.waitAtCryptoBarrier("read_page");
    }
    await this.scheduleNextAlarm();
    if (
      rows.some((row) =>
        !this.eventMaySend(row.sequence, row, input.deviceId, meta)
      )
    ) {
      throw new Error("retained_content_unavailable");
    }
    const page = boundedLegacyEventPage(events, input.afterCursor);
    const deviceId = input.deviceId;
    if (deviceId !== undefined && device !== null && page.events.length > 0) {
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(meta);
        this.assertDeviceGeneration(deviceId, device.device_generation);
        this.rememberReadPage(deviceId, device.device_generation, page.nextCursor);
      });
    }
    return page;
      });
  }

  private previewIdentity(input: GatewayAccess & { deviceId: string }): PreviewIdentity {
    this.assertAccess(input);
    const device = this.assertActiveDevice(input.deviceId);
    const push = this.pushRegistrationRow(input.deviceId);
    if (push === null) throw new Error("preview_unauthorized");
    if (push.token_revision !== device.push_revision) throw new Error("preview_push_revision_changed");
    return {
      accountId: input.accountId, accountGeneration: input.accountGeneration,
      gatewayId: input.gatewayId, gatewayGeneration: input.gatewayGeneration,
      deviceId: input.deviceId, deviceGeneration: device.device_generation,
      pushRevision: device.push_revision,
    };
  }

  private async recheckPreviewAccount(input: GatewayAccess): Promise<void> {
    const current = await this.env.RELAY_ACCOUNT.getByName(input.accountId).getActiveGateway(input.accountId, input.gatewayId);
    if (current === null) throw new Error("preview_account_inactive");
    if (current.accountGeneration !== input.accountGeneration ||
        current.gatewayGeneration !== input.gatewayGeneration) throw new Error("preview_generation_changed");
  }

  async issuePreviewCredential(input: GatewayAccess & { deviceId: string }): Promise<{ credential: string; expiresAt: number }> {
    return this.withOperationServing(async () => {
      const rawKeys = this.env.RELAY_PREVIEW_KEYS;
      const keys = previewKeys(rawKeys);
      if (keys === null) throw new Error("preview_unavailable");
      const identity = this.previewIdentity(input);
      const expiresAt = Math.min(Date.now() + PREVIEW_MAX_AGE_MS, this.assertActiveDevice(input.deviceId).expires_at);
      const credential = await mintPreviewCredential(identity, expiresAt, keys);
      await this.recheckPreviewAccount(input);
      const current = this.previewIdentity(input);
      if (current.deviceGeneration !== identity.deviceGeneration || current.pushRevision !== identity.pushRevision ||
          expiresAt > this.assertActiveDevice(input.deviceId).expires_at || expiresAt <= Date.now()) throw new Error("preview_generation_changed");
      if (rawKeys !== this.env.RELAY_PREVIEW_KEYS) throw new Error("preview_unavailable");
      return { credential, expiresAt };
    }, "crypto");
  }

  private async consumePreviewRate(identity: PreviewIdentity): Promise<void> {
    const selection = selectAbuseBucketKeys(this.env);
    for (const [subject, limit] of [
      [`preview-account:${identity.accountId}`, 240],
      [`preview-device:${identity.accountId}:${identity.gatewayId}:${identity.deviceId}`, 60],
    ] as const) {
      const names = await deriveAbuseBucketNames(selection, "app_auth", subject);
      this.checkOperationContext();
      if (!abuseBucketSelectionIsCurrent(selection, this.env)) throw new Error("preview_unavailable");
      for (const name of names) {
        const result = await this.env.ABUSE_GUARD.getByName(name).consume({ limit, windowMs: 60_000 });
        this.checkOperationContext();
        if (!result.allowed) throw new Error("preview_rate_limited");
      }
    }
    if (!abuseBucketSelectionIsCurrent(selection, this.env)) throw new Error("preview_unavailable");
  }

  async readConversationPreview(input: ControlAdmission & {credential:string;channelId:string;conversationId:string;eventId:string;cursor:number}): Promise<NotificationPreview | PreviewReason> {
    this.assertAccess(input);
    this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
    this.conversations().require(input.channelId,input.conversationId);
    return this.readNotificationPreview({...input,channelId:input.conversationId,conversationAddress:{root:input.channelId,
      generation:input.deviceGeneration,revision:input.capabilityRevision,accepted:input.acceptedCapabilities}});
  }

  async readNotificationPreview(input: GatewayAccess & {
    deviceId: string; credential: string; channelId: string; eventId: string; cursor: number; invalidQuery?: boolean;
    conversationAddress?: {root:string;generation:string;revision:number;accepted:readonly AppProtocolCapability[]};
  }): Promise<NotificationPreview | PreviewReason> {
    const permit = this.operationControl.admission();
    return this.operationContext.run(permit, async () => {
      const rawKeys = this.env.RELAY_PREVIEW_KEYS;
      const keys = previewKeys(rawKeys);
      if (keys === null) throw new Error("preview_unavailable");
      const envelope = parsePreviewCredential(input.credential);
      const identity = this.previewIdentity(input);
      if (envelope === null) throw new Error("preview_credential_expired");
      if (!await verifyPreviewCredential(identity, envelope, keys)) throw new Error("preview_signature_invalid");
      this.operationControl.recheck(permit);
      await this.consumePreviewRate(identity);
      this.operationControl.recheck(permit);
      const recheck = () => {
        this.operationControl.recheck(permit);
        if (input.conversationAddress !== undefined) {
          const address=input.conversationAddress;
          this.assertRichDeviceProfile(input.deviceId,address.generation,address.revision,address.accepted,"conversation_threads");
          this.conversations().require(address.root,input.channelId);
        }
        if (rawKeys !== this.env.RELAY_PREVIEW_KEYS) throw new Error("preview_unavailable");
        const current = this.previewIdentity(input);
        const device = this.assertActiveDevice(input.deviceId);
        if (current.deviceGeneration !== identity.deviceGeneration || current.pushRevision !== identity.pushRevision ||
            envelope.expiresAt <= Date.now() || envelope.expiresAt > device.expires_at) throw new Error("preview_generation_changed");
      };
      const select = () => {
        const row = this.event(input.cursor);
        if (row === null) return { reason: "event_missing" as const };
        if (row.event_id !== input.eventId || row.channel_id !== input.channelId) return { reason: "event_mismatch" as const };
        if (row.event_type !== "message_created" || row.direction !== "hermes_to_app") return { reason: "event_ineligible" as const };
        if (row.expires_at <= Date.now()) return { reason: "event_expired" as const };
        const recipient = this.ctx.storage.sql.exec<EventRecipientRow>(
          "SELECT * FROM event_recipients WHERE event_sequence=? AND device_id=?", input.cursor, input.deviceId).toArray()[0];
        const dispatch = this.ctx.storage.sql.exec<{ expires_at: number }>(
          "SELECT expires_at FROM push_dispatches WHERE sequence=?", input.cursor).toArray()[0];
        const channel = this.channel(input.channelId);
        if (recipient === undefined) return { reason: "recipient_missing" as const };
        if (recipient.acknowledged !== 0 || this.assertActiveDevice(input.deviceId).last_ack_cursor >= input.cursor) return { reason: "recipient_acked" as const };
        if (recipient.device_generation !== identity.deviceGeneration) return { reason: "generation_changed" as const };
        if (dispatch === undefined) return { reason: "dispatch_missing" as const };
        if (dispatch.expires_at <= Date.now()) return { reason: "dispatch_expired" as const };
        if (channel === null) return { reason: "channel_missing" as const };
        return { row, channel };
      };
      recheck();
      if (input.invalidQuery) throw new Error("preview_invalid_request");
      const selected = select();
      if ("reason" in selected) return selected.reason!;
      const row = selected.row;
      const decrypted = await this.decrypt(row, {
        kind: "event", recordId: row.event_id, direction: row.direction, channelId: row.channel_id,
        messageId: row.message_id, eventType: row.event_type, createdAt: row.created_at,
        expiresAt: row.expires_at, revision: row.revision,
      });
      recheck();
      const payload = this.richPayloadFromDecrypted(decrypted);
      await this.recheckPreviewAccount(input);
      recheck();
      const current = select();
      if ("reason" in current) return current.reason!;
      if (!sameEventMetadata(row, current.row)) return "event_mismatch";
      return notificationPreview(row.event_id, current.channel.display_name, payload) ?? "content_silent";
    });
  }

  async readEventsV2(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    afterCursor: number;
    limit?: number;
    acceptedCapabilities?: AppProtocolCapability[];
    capabilityRevision?: number;
  },
  ): Promise<EventPageV2> {
    return this.withOperationServing(async () => {
    const acceptedCapabilities = validateAcceptedCapabilityIntersection(
      input.acceptedCapabilities,
    );
      const lifecycle = this.assertAccess(input);
      this.validateEventPageInput(input.afterCursor, input.limit);
      const limit = input.limit ?? 50;
      this.purgeExpiredRowsThrottled(Date.now());
    const optionalRequested =
      requestedOptionalCapabilities(acceptedCapabilities).length > 0;
    const profile = optionalRequested
      ? this.assertRichDeviceProfile(
          input.deviceId,
          input.deviceGeneration,
          input.capabilityRevision,
          acceptedCapabilities,
        )
      : null;
    if (!optionalRequested) {
      this.assertDeviceGeneration(input.deviceId, input.deviceGeneration);
    }
    const effectiveCapabilities = profile === null
      ? acceptedCapabilities
      : effectiveAppCapabilities(profile.capabilities, acceptedCapabilities);
      const highWatermark = this.appEventHighWatermark();
    if (input.afterCursor > highWatermark) throw new Error("cursor_ahead");
    const initial = this.selectEventPageV2(
      input.deviceId,
      input.afterCursor,
      limit,
      highWatermark,
      effectiveCapabilities.includes("conversation_threads"),
    );
    const decrypted = new Map<number, { row: EventRow; event: StoredAppEvent }>();
    if (initial.kind === "events") {
      for (const row of initial.rows) {
        decrypted.set(row.sequence, {
          row,
          event: await this.eventFromRow(lifecycle, row, input.deviceId),
        });
      }
    }
    if (this.cryptoBarrier?.point === "read_page") {
      await this.waitAtCryptoBarrier("read_page");
    }
      await this.scheduleNextAlarm();
      // Let queued socket work run between repeated event polls. Storage awaits
      // may resolve without an event-loop turn; recheck every fence after yielding.
      await scheduler.wait(0);
      return this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
      if (profile === null) {
        this.assertDeviceGeneration(input.deviceId, input.deviceGeneration);
      } else {
        this.assertRichDeviceProfile(
          input.deviceId,
          input.deviceGeneration,
          input.capabilityRevision,
          acceptedCapabilities,
        );
      }
      const current = this.selectEventPageV2(
        input.deviceId,
        input.afterCursor,
        limit,
        highWatermark,
        effectiveCapabilities.includes("conversation_threads"),
      );
      if (current.kind === "empty") {
        return {
          protocolVersion: 2,
          kind: "empty",
          deviceGeneration: input.deviceGeneration,
          events: [],
          nextCursor: input.afterCursor,
        };
      }
      if (current.kind === "gap") {
        const counted = effectiveCapabilities.includes("history_gap_counts");
        const through = counted ? this.cleanup().reportedGapThrough(input.deviceId,
          input.deviceGeneration, input.afterCursor, current.throughCursor) : current.throughCursor;
        const missed = counted
          ? this.cleanup().missed(input.deviceId, input.deviceGeneration, input.afterCursor, through) : [];
        return {
          protocolVersion: 2,
          kind: "gap",
          deviceGeneration: input.deviceGeneration,
          events: [],
          gap: {
            fromExclusive: input.afterCursor,
            throughCursor: through,
            reason: "history_unavailable",
            ...(missed.length > 0 ? { missed } : {}),
          },
          nextCursor: through,
        };
      }
      const events = current.rows.map((row) => {
        const prepared = decrypted.get(row.sequence);
        if (prepared === undefined || !sameEventMetadata(prepared.row, row)) {
          throw new Error("retained_content_unavailable");
        }
        return projectAppEvent(prepared.event, 2, effectiveCapabilities);
      });
        if (events.length === 0) {
          throw new Error("retained_content_unavailable");
        }
      const page = boundedV2EventPage({
        protocolVersion: 2,
        kind: "events",
        deviceGeneration: input.deviceGeneration,
        events: events as [typeof events[number], ...typeof events],
        nextCursor: events.at(-1)?.sequence ?? input.afterCursor,
      });
      this.rememberReadPage(input.deviceId, input.deviceGeneration, page.nextCursor);
      return page;
      });
    });
  }

  async readEventsV3(input: ControlAdmission & { afterCursor: number; limit?: number }): Promise<v3.EventPage> {
    const meta = this.assertAccess(input);
    const profile=this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
    const capabilities=effectiveAppCapabilities(profile.capabilities,input.acceptedCapabilities);
    const page = await this.readEventsV2({...input,acceptedCapabilities:[...input.acceptedCapabilities]});
    this.assertSameLifecycle(meta);
    this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
    if (page.kind === "gap") {
      const { missed: legacyMissed, ...range } = page.gap;
      void legacyMissed;
      const detail = capabilities.includes("history_gap_counts")
        ? this.commitAlarmMutation(() => this.cleanup().missedConversations(input.deviceId,input.deviceGeneration,input.afterCursor,range.throughCursor))
        : {countsComplete:true};
      const complete = detail.countsComplete && (detail.missed?.every(count => this.conversations().get(count.channelId) !== null) ?? true);
      return boundedConversationEventPage({...page,protocolVersion:3,events:[],gap:{...range,countsComplete:complete,
        ...(complete && capabilities.includes("history_gap_counts") ? {missed:(detail.missed ?? []).map(count => ({channelId:this.conversations().get(count.channelId)!.root_channel_id,conversationId:count.channelId,messageCount:count.messageCount}))} : {})}});
    }
    return boundedConversationEventPage({ ...page,protocolVersion:3,events:page.events.map(event => {
      const row = this.conversations().get(event.channelId);
      if (row === null || row.deleted_at !== null) throw new Error("retained_content_unavailable");
      const conversation = this.conversations().descriptor(input.gatewayId,row);
      return {...event,channelId:conversation.channelId,conversationId:conversation.conversationId,conversation};
    }) });
  }

  getCapabilityProfile(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    acceptedCapabilities?: readonly AppProtocolCapability[];
  }): DeviceCapabilityProfile {
    this.assertOperationServing();
    this.assertAccess(input);
    const accepted = input.acceptedCapabilities === undefined
      ? undefined
      : validateAcceptedCapabilityIntersection(input.acceptedCapabilities);
    const device = this.assertDeviceGeneration(
      input.deviceId,
      input.deviceGeneration,
    );
    const profile = capabilityProfileFromDevice(device);
    return accepted === undefined ? profile : {
      ...profile,
      capabilities: profile.capabilities.filter((name) => accepted.includes(name)),
    };
  }

  putCapabilityProfile(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    expectedRevision: number;
    capabilities: unknown;
  }): DeviceCapabilityProfile & { changed: boolean } {
    this.assertOperationServing();
    const lifecycle = this.assertAccess(input);
    const expectedRevision = validateCapabilityRevision(input.expectedRevision);
    const capabilities = validateOptionalCapabilities(input.capabilities);
    if (capabilities.includes("private_media") &&
        !mediaEnvironmentAvailable(this.env)) {
      throw new Error("invalid_capabilities");
    }
    const serialized = capabilities.join(",");
    const result = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const device = this.assertDeviceGeneration(
        input.deviceId,
        input.deviceGeneration,
      );
      if (device.capability_revision !== expectedRevision) {
        throw new Error("stale_capability_profile");
      }
      if (device.capability_names === serialized) {
        return { ...capabilityProfileFromDevice(device), changed: false };
      }
      if (device.capability_revision === Number.MAX_SAFE_INTEGER) {
        throw new Error("capability_revision_exhausted");
      }
      const nextRevision = device.capability_revision + 1;
      const changed = this.mutateSql(
        `UPDATE devices SET capability_revision = ?, capability_names = ?
         WHERE device_id = ? AND device_generation = ?
           AND capability_revision = ? AND revoked_at IS NULL
           AND expires_at > ?`,
        nextRevision,
        serialized,
        input.deviceId,
        input.deviceGeneration,
        expectedRevision,
        Date.now(),
      );
      changed.toArray();
      if (changed.affectedRows < 1) {
        throw new Error("stale_capability_profile");
      }
      return {
        deviceId: input.deviceId,
        deviceGeneration: input.deviceGeneration,
        capabilityRevision: nextRevision,
        capabilities,
        changed: true,
      };
    });
    if (result.changed) {
      for (const socket of this.ctx.getWebSockets("app")) {
        const attachment = socket.deserializeAttachment() as
          | SocketAttachment
          | null;
        if (
          attachment?.role === "app" &&
          attachment.appProtocol === "rich" &&
          attachment.deviceId === input.deviceId &&
          attachment.deviceGeneration === input.deviceGeneration &&
          attachment.accountId === lifecycle.account_id &&
          attachment.accountGeneration === lifecycle.account_generation &&
          attachment.gatewayId === lifecycle.gateway_id &&
          attachment.gatewayGeneration === lifecycle.gateway_generation
        ) {
          socket.close(4409, "stale_capability_profile");
        }
      }
    }
    refreshUiBlockDescriptors(this.ctx);
    return result;
  }

  async registerDevice(input: GatewayAccess & { deviceId: string; initialConversationThreads?: boolean }): Promise<{
    deviceId: string;
    createdAt: number;
    deviceGeneration: string;
  }> {
    return this.withOperationServing(async () => {
      const lifecycle = this.assertAccess(input);
    if (!isOpaqueUuid(input.deviceId)) throw new Error("invalid_device_id");
      const result = await this.cloudBudget().deviceMutation(async () => {
      const now = Date.now();
      await this.cloudBudget().reserve(64 * 1024);
      const deviceIds = this.cloudDeviceIds(now);
      await this.cloudBudget().devices([...new Set([...deviceIds, input.deviceId])], deviceIds);
      this.purgeExpiredRows(now);
      return this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        const active = this.device(input.deviceId);
      if (active !== null && active.revoked_at === null && active.expires_at > now) {
        this.mutateSql(
          `UPDATE devices SET expires_at = ?, revision = revision + 1
           WHERE device_id = ? AND revision = ? AND revoked_at IS NULL
             AND expires_at > ?`,
          now + DEVICE_RETENTION_MS,
          input.deviceId,
          active.revision,
          now,
        );
        if (active.expires_at <= now + DEVICE_RETENTION_MS - INACTIVE_DEVICE_MS) this.cleanup().refreshPressure(now);
        return {
          deviceId: input.deviceId,
          createdAt: active.created_at,
          deviceGeneration: active.device_generation,
        };
      }
      if (
        active === null &&
        this.count("devices") >= MAX_DEVICE_RECORDS_PER_GATEWAY
      ) {
        throw new Error("device_record_quota_exceeded");
      }
      const count = this.ctx.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM devices WHERE revoked_at IS NULL AND expires_at > ?",
          now,
        )
        .one().count;
        if (count >= this.cloudPlan().limits().devices) {
          this.cloudPlan().check("cloud_device_quota_exceeded", count);
        }
        if (this.cloudPlan().enforcement !== "on" && count >= MAX_DEVICES_PER_GATEWAY) {
          console.log(JSON.stringify({ code: "relay.quota.blocked", errorCode: "device_quota_exceeded", errorType: "Error", count }));
          throw new Error("device_quota_exceeded");
        }
      this.mutateSql("DELETE FROM retention_push_backfills WHERE device_id=?", input.deviceId);
      this.ctx.storage.kv.delete("retention-legacy-page:v1:"+input.deviceId);
      this.ctx.storage.kv.delete("retention-read-page:v1:"+input.deviceId);
      this.cleanup().forgetGaps("device_id",input.deviceId);
      this.mutateSql("DELETE FROM history_gap_counts WHERE device_id=?", input.deviceId);
      const lifecycleCreatedAt = active === null
        ? now
        : Math.max(now, active.created_at + 1);
      this.mutateSql(
        "DELETE FROM device_push_registrations WHERE device_id = ?",
        input.deviceId,
      );
      this.mutateSql(
        `DELETE FROM push_deliveries WHERE rowid IN (SELECT rowid FROM push_deliveries WHERE device_id=? LIMIT ${CLEANUP_BATCH_ROWS})`,
        input.deviceId,
      );
      this.mutateSql(
        "DELETE FROM push_terminal_failure_state WHERE device_id = ?",
        input.deviceId,
      );
        this.mutateSql(
          `INSERT INTO devices
         (device_id, created_at, expires_at, revoked_at, last_ack_cursor,
          revision, device_generation, capability_revision, capability_names)
         VALUES (?, ?, ?, NULL, 0, 1, ?, 0, ?)
         ON CONFLICT(device_id) DO UPDATE SET created_at = excluded.created_at,
           expires_at = excluded.expires_at, revoked_at = NULL,
           last_ack_cursor = 0, revision = devices.revision + 1,
           push_revision = devices.push_revision + 1,
           device_generation = excluded.device_generation,
           capability_revision = 0, capability_names = excluded.capability_names,
           app_socket_nonce = '', rich_app_socket_nonce = '',
           media_ack_replay_json = NULL, media_ack_fingerprint_key_version = 0, media_ack_replay_expires_at = 0`,
          input.deviceId,
          lifecycleCreatedAt,
          now + DEVICE_RETENTION_MS,
          crypto.randomUUID(),
          input.initialConversationThreads ? "conversation_threads" : "",
        );
        const meta = this.meta();
        if (meta === null) throw new Error("account_access_denied");
      if (meta.first_device_registered === 0) {
        const backlog = this.ctx.storage.sql
          .exec<{ sequence: number }>(
            `SELECT e.sequence FROM active_event_refs a CROSS JOIN app_events e ON e.sequence=a.sequence
             WHERE e.snapshot_count=0 AND e.expires_at>? AND EXISTS(SELECT 1 FROM relay_conversations c WHERE c.conversation_id=e.channel_id AND (c.legacy_channel_id IS NOT NULL OR ${input.initialConversationThreads ? 1 : 0}) AND c.deleted_at IS NULL) ORDER BY a.sequence`,
            now,
          )
          .toArray();
        for (const event of backlog) {
          this.mutateSql(
            `INSERT OR IGNORE INTO event_recipients
             (event_sequence, device_id, acknowledged, device_generation)
             SELECT ?,?,0,device_generation FROM devices WHERE device_id=?`,
            event.sequence,
            input.deviceId,
            input.deviceId,
          );
          this.mutateSql(
            `UPDATE app_events SET snapshot_count = (
               SELECT COUNT(*) FROM event_recipients
               WHERE event_sequence = app_events.sequence
             ) WHERE sequence = ?`,
            event.sequence,
          );
        }
        this.mutateSql(
          `UPDATE gateway_meta SET first_device_registered = 1
           WHERE singleton = 1 AND first_device_registered = 0`,
        );
      }
        this.cleanup().refreshPressure(now);
        const created = this.device(input.deviceId);
        if (created === null) throw new Error("device_not_found");
      return {
        deviceId: input.deviceId,
        createdAt: lifecycleCreatedAt,
        deviceGeneration: created.device_generation,
      };
      });
      });
      refreshUiBlockDescriptors(this.ctx);
      await this.scheduleNextAlarm();
    if (this.cryptoBarrier?.point === "device_register") {
      await this.waitAtCryptoBarrier("device_register");
    }
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const current = this.assertDeviceGeneration(
        input.deviceId,
        result.deviceGeneration,
      );
      return {
        deviceId: input.deviceId,
        createdAt: current.created_at,
        deviceGeneration: current.device_generation,
      };
    });
    });
  }

  async deleteDevice(
    input: GatewayAccess & { deviceId: string },
  ): Promise<boolean> {
    return this.withOperationMaintenance(async () => {
      if (isOperationQuarantine(this.env)) {
        throw new Error("operation_quarantined");
      }
      const lifecycle = this.assertAccess(input);
      const deleted = await this.cloudBudget().deviceMutation(async () => {
      const now = Date.now();
      this.purgeExpiredRows(now);
      const device = this.device(input.deviceId);
    if (device === null || device.revoked_at !== null || device.expires_at <= Date.now()) {
      await this.cloudBudget().devices(this.cloudDeviceIds(Date.now()));
      return false;
    }
      const result = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        const current = this.device(input.deviceId);
      if (
        current === null ||
        current.revoked_at !== null ||
        current.revision !== device.revision
      ) return false;
        const changed = this.mutateSql(
          `UPDATE devices SET revoked_at = ?, revision = revision + 1,
             push_revision = push_revision + 1,
             media_ack_replay_json = NULL, media_ack_fingerprint_key_version = 0, media_ack_replay_expires_at = 0
         WHERE device_id = ? AND revoked_at IS NULL AND revision = ?`,
          Date.now(),
          input.deviceId,
          device.revision,
        );
        changed.toArray();
        if (changed.affectedRows < 1) return false;
      this.mutateSql(
        "DELETE FROM device_push_registrations WHERE device_id = ?",
        input.deviceId,
      );
      this.mutateSql("DELETE FROM retention_push_backfills WHERE device_id=?", input.deviceId);
      this.ctx.storage.kv.delete("retention-legacy-page:v1:"+input.deviceId);
      this.ctx.storage.kv.delete("retention-read-page:v1:"+input.deviceId);
      this.cleanup().forgetGaps("device_id",input.deviceId);
      this.mutateSql("DELETE FROM history_gap_counts WHERE device_id=?", input.deviceId);
      this.mutateSql("DELETE FROM push_terminal_failure_state WHERE device_id=?", input.deviceId);
        this.deleteCompletedEvents(Date.now(), input.deviceId);
        this.cleanup().refreshPressure(now);
        return true;
      });
      await this.cloudBudget().devices(this.cloudDeviceIds(Date.now()));
      return result;
      });
      if (!deleted) return false;
      refreshUiBlockDescriptors(this.ctx);
      for (const socket of this.ctx.getWebSockets("app")) {
        const attachment = socket.deserializeAttachment() as
          | SocketAttachment
          | null;
      if (
        attachment?.role === "app" &&
        attachment.deviceId === input.deviceId &&
        attachment.accountId === lifecycle.account_id &&
        attachment.accountGeneration === lifecycle.account_generation &&
        attachment.gatewayId === lifecycle.gateway_id &&
        attachment.gatewayGeneration === lifecycle.gateway_generation
      ) socket.close(4404, "device_not_found");
      }
      await this.scheduleNextAlarm();
      return true;
    });
  }

  async registerPushToken(input: GatewayAccess & {
    deviceId: string;
    provider: string;
    token: string;
    environment?: string;
    topic?: string;
  }): Promise<void> {
    console.log(JSON.stringify({event:"push.register.started"}));
    return this.withOperationServing(async () => {
    const lifecycle = this.assertAccess(input);
    const device = this.assertActiveDevice(input.deviceId);
    const provider = validatePushProvider(input.provider);
    validatePushToken(provider, input.token);
    if (provider === "unifiedpush") {
      const target = parseWebPushTarget(input.token);
      const { decodeBase64url } = await import("./webpush-crypto");
      try {
        await crypto.subtle.importKey("raw", decodeBase64url(target.p256dh, 65), {name: "ECDH", namedCurve: "P-256"}, false, []);
      } catch (error) {
        throw new Error("invalid_push_token", { cause: error });
      }
    }
    let configuration: ApnsConfiguration | null = null;
    let payload: DevicePushPayload = { provider, token: input.token };
    const hasContext = input.environment !== undefined || input.topic !== undefined;
    if (hasContext) {
      configuration = readApnsConfiguration(this.env);
      if (provider !== "apns" || configuration === null ||
          input.environment !== configuration.environment || input.topic !== configuration.topic) {
        throw new Error("invalid_push_context");
      }
      payload = { provider, token: input.token, environment: configuration.environment, topic: configuration.topic };
    }
    const tokenRevision = device.push_revision + 1;
    const sealed = await sealOperationalJson(
      payload,
      devicePushOperationalIdentity(
        lifecycle,
        input.deviceId,
        device.device_generation,
        tokenRevision,
      ),
      this.env,
    );
    await this.waitAtCryptoBarrier("device_push");
    this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      if (configuration !== null && !sameApnsConfiguration(configuration, readApnsConfiguration(this.env))) {
        throw new Error("invalid_push_context");
      }
      const current = this.device(input.deviceId);
      if (
        current === null ||
        current.revoked_at !== null ||
        current.expires_at <= Date.now() ||
        current.device_generation !== device.device_generation ||
        current.push_revision !== device.push_revision
      ) {
        throw new Error("device_not_found");
      }
      this.touchDevice(current);
      const registeredAt = provider === "apns" && hasContext ? Date.now() : null;
      const changed = this.mutateSql(
        `UPDATE devices SET push_revision = push_revision + 1
         WHERE device_id = ? AND device_generation = ? AND push_revision = ?
           AND revoked_at IS NULL
           AND expires_at > ?`,
        input.deviceId,
        device.device_generation,
        device.push_revision,
        Date.now(),
      );
      changed.toArray();
      if (changed.affectedRows < 1) throw new Error("device_not_found");
      this.mutateSql(
        `INSERT INTO device_push_registrations
         (device_id, provider, token_nonce, token_ciphertext, token_revision, token_format_version, token_key_version, registered_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(device_id) DO UPDATE SET
           provider = excluded.provider,
           token_nonce = excluded.token_nonce,
           token_ciphertext = excluded.token_ciphertext,
           token_revision = excluded.token_revision,
           token_format_version = excluded.token_format_version,
           token_key_version = excluded.token_key_version,
           registered_at = excluded.registered_at`,
        input.deviceId,
        provider,
        sealed.nonce,
        sealed.ciphertext,
        tokenRevision,
        sealed.formatVersion,
        sealed.keyVersion,
        registeredAt,
      );
      if (provider !== "apns" || registeredAt !== null) {
        // Retarget through saved backfill pages. Old revision/lease checks
        // fence in-flight attempts immediately; a token rotation cannot rewrite
        // every historical job in this request.
        this.backfillPushDeliveries(Date.now(), input.deviceId);
      } else {
        this.mutateSql(
          `DELETE FROM push_deliveries WHERE rowid IN (SELECT rowid FROM push_deliveries WHERE device_id=? LIMIT ${CLEANUP_BATCH_ROWS})`,
          input.deviceId,
        );
      }
    });
    await this.scheduleNextAlarm();
      }).then(() => {
        console.log(JSON.stringify({event:"push.register.ok"}));
      }, (error: unknown) => {
        console.error(JSON.stringify({event:"push.register.failed",errorType:error instanceof Error ? error.name : "unknown",errorCode:"push_registration_failed"}));
        throw error;
      });
  }

  async revokePushToken(
    input: GatewayAccess & { deviceId: string },
  ): Promise<void> {
    return this.withOperationMaintenance(async () => {
      if (isOperationQuarantine(this.env)) {
        throw new Error("operation_quarantined");
      }
      const lifecycle = this.assertAccess(input);
      this.purgeExpiredRows(Date.now());
    this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const device = this.assertActiveDevice(input.deviceId);
      const changed = this.mutateSql(
        `UPDATE devices SET push_revision = push_revision + 1
         WHERE device_id = ? AND device_generation = ? AND push_revision = ?
           AND revoked_at IS NULL
           AND expires_at > ?`,
        input.deviceId,
        device.device_generation,
        device.push_revision,
        Date.now(),
      );
      changed.toArray();
      if (changed.affectedRows < 1) throw new Error("device_not_found");
      this.mutateSql("DELETE FROM retention_push_backfills WHERE device_id=?", input.deviceId);
      this.mutateSql(
        "DELETE FROM device_push_registrations WHERE device_id = ?",
        input.deviceId,
      );
      this.mutateSql(
        `DELETE FROM push_deliveries WHERE rowid IN (SELECT rowid FROM push_deliveries WHERE device_id=? LIMIT ${CLEANUP_BATCH_ROWS})`,
        input.deviceId,
      );
    });
      await this.scheduleNextAlarm();
    });
  }

  private rememberReadPage(deviceId: string, generation: string, through: number): void {
    // Retention may remove the page endpoint before its cumulative ACK. Keep
    // one content-free receipt per device, fenced and retired with its generation.
    const key = "retention-read-page:v1:" + deviceId;
    const saved = this.ctx.storage.kv.get<{ generation: string; through: number }>(key);
    if (saved?.generation !== generation || saved.through < through) {
      this.ctx.storage.kv.put(key, { generation, through });
    }
  }

  private requiredMediaAckRows(deviceId: string, after: number, through: number, supplied: number): Array<EventRecipientRow & {event_id:string}> {
    if(!Number.isSafeInteger(supplied) || supplied<0 || supplied>MAX_APP_EVENTS) throw new Error("invalid_media_dispositions");
    // One extra claim proves that receipts are missing. Page before joining
    // parents too: orphaned legacy rows cannot force a search of all debt.
    return sqlBudgetLabel("mediaAckDebt",()=>budgetSql(this.ctx.storage.sql).exec<EventRecipientRow & {event_id:string}>(
      `WITH page AS MATERIALIZED (
         SELECT rowid FROM event_recipients INDEXED BY event_recipients_media_ack
         WHERE device_id=? AND acknowledged=0 AND event_sequence>? AND event_sequence<=?
           AND responsibility='media_required' ORDER BY event_sequence LIMIT ?)
       SELECT r.*,e.event_id FROM page CROSS JOIN event_recipients r ON r.rowid=page.rowid
       LEFT JOIN app_events e ON e.sequence=r.event_sequence ORDER BY r.event_sequence`,
      deviceId,after,through,supplied+1).toArray());
  }

  async acknowledge(input: {
    accountId: string;
    accountGeneration: string;
    gatewayId: string;
    gatewayGeneration: string;
    deviceId: string;
    deviceGeneration?: string;
    capabilityRevision?: number;
    acceptedCapabilities?: readonly AppProtocolCapability[];
    throughCursor: number;
    mediaDispositions?: readonly MediaDispositionInput[];
  }): Promise<MediaAckResponse> {
    return this.withFingerprintOperation(async () => {
      const lifecycle = this.assertAccess(input);
    if (!Number.isSafeInteger(input.throughCursor) || input.throughCursor < 0) {
      throw new Error("invalid_ack_cursor");
    }
    const suppliedDispositions = normalizeMediaAckIntentDispositions(
      input.mediaDispositions,
    );
      const hasMediaIntent = suppliedDispositions.length > 0;
      this.purgeExpiredRows(Date.now());
      await this.scheduleNextAlarm();
      let before = this.assertActiveDevice(input.deviceId);
      this.assertSuppliedDeviceGeneration(input, before);
      this.touchDevice(before);
      let intentDigest: TaggedFingerprint | null = null;
      if (hasMediaIntent) {
        this.assertMediaAckAdmission(input);
        intentDigest = await this.fingerprint(
          lifecycle,
          "media_ack_intent",
        stableJson(mediaAckIntent(lifecycle, input, suppliedDispositions)),
          before.media_ack_replay_json !== null &&
            input.throughCursor <= before.last_ack_cursor
            ? before.media_ack_fingerprint_key_version
            : this.fingerprintWriterVersion(),
        );
        await this.waitAtClaimedCryptoBarrier("media_ack_intent");
      const replay = this.currentMediaAckReplayIfCommitted(
        lifecycle,
        input,
        intentDigest,
        suppliedDispositions,
      );
        if (replay !== null) return replay;
        before = this.assertActiveDevice(input.deviceId);
      }
    if (input.throughCursor <= before.last_ack_cursor) {
      this.commitAlarmMutation(() => this.cleanup().ackGap(input.deviceId, before.device_generation, before.last_ack_cursor));
      return input.deviceGeneration === undefined
        ? { throughCursor: before.last_ack_cursor }
        : { throughCursor: input.throughCursor, deviceGeneration: input.deviceGeneration };
    }
    const requiredRows = this.requiredMediaAckRows(input.deviceId,before.last_ack_cursor,input.throughCursor,suppliedDispositions.length);
    if (requiredRows.length > suppliedDispositions.length) {
      throw new Error("media_disposition_required");
    }
    const expectedMedia = new Map<string, {
      row: EventRecipientRow & { event_id: string };
      size: number;
      sha256: string;
    }>();
      const eventRows = new Map<number, EventRow>();
    for (const required of requiredRows) {
      const event = this.event(required.event_sequence);
      if (event === null) throw new Error("ack_event_not_owned");
      let stored: StoredAppEvent;
      try {
        stored = await this.eventFromRow(lifecycle, event, input.deviceId);
      } catch (error) {
        const replay = hasMediaIntent
          ? this.currentMediaAckReplayIfCommitted(
            lifecycle,
            input,
            intentDigest!,
            suppliedDispositions,
          )
          : null;
        if (replay !== null) return replay;
        throw error;
      }
      await this.waitAtClaimedCryptoBarrier("media_ack_decrypt");
      const replay = this.currentMediaAckReplayIfCommitted(
        lifecycle,
        input,
        intentDigest!,
        suppliedDispositions,
      );
      if (replay !== null) return replay;
      if (!("contentKind" in stored.payload) ||
          stored.payload.contentKind !== "media" ||
          stored.payload.media.mediaId !== required.media_id) {
        throw new Error("retained_content_unavailable");
      }
      eventRows.set(required.event_sequence, event);
      expectedMedia.set(required.event_id, {
        row: required,
        size: stored.payload.media.size,
        sha256: stored.payload.media.sha256,
      });
    }
    const validatedDispositions = validateMediaDispositions(
      suppliedDispositions,
      expectedMedia,
    );
    if (requiredRows.length > 0) {
      this.assertMediaAckAdmission(input);
    }
      const eventEvidenceDigest = validatedDispositions.length === 0
        ? null
        : await this.fingerprint(
          lifecycle,
          "media_ack_event_evidence",
        stableJson(requiredRows.map((row) => ({
          ...mediaRecipientFence(row),
          size: expectedMedia.get(row.event_id)!.size,
          sha256: expectedMedia.get(row.event_id)!.sha256,
        }))),
          intentDigest!.keyVersion,
        );
    if (hasMediaIntent) {
      const replay = this.currentMediaAckReplayIfCommitted(
        lifecycle,
        input,
        intentDigest!,
        suppliedDispositions,
      );
      if (replay !== null) return replay;
    }
    const responseDispositions = validatedDispositions.map((item) => ({
      eventId: item.eventId,
      mediaId: item.mediaId,
      disposition: item.disposition,
    }));
      let acknowledgedRemovedEndpoint = false;
      const response = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
      const admittedProfile = hasMediaIntent
        ? this.assertMediaAckAdmission(input)
        : null;
      const currentDevice = this.assertActiveDevice(input.deviceId);
        this.assertSuppliedDeviceGeneration(input, currentDevice);
      if (input.throughCursor <= currentDevice.last_ack_cursor) {
        if (hasMediaIntent) {
          return this.replayMediaAckReceipt(
            lifecycle,
            input,
            currentDevice,
            intentDigest!,
            suppliedDispositions,
            Date.now(),
            admittedProfile!,
          );
        }
        return input.deviceGeneration === undefined
          ? { throughCursor: currentDevice.last_ack_cursor }
          : {
              throughCursor: input.throughCursor,
              deviceGeneration: input.deviceGeneration,
            };
      }
      const maximum = this.appEventHighWatermark();
      if (input.throughCursor > maximum) throw new Error("invalid_ack_cursor");
      const owned = this.ctx.storage.sql.exec<{ present: number }>(
        `SELECT 1 AS present FROM event_recipients
         WHERE event_sequence=? AND device_id=? AND acknowledged=0`, input.throughCursor, input.deviceId,
      ).toArray()[0];
      if (owned === undefined) {
        const read = this.ctx.storage.kv.get<{ generation: string; through: number }>(
          "retention-read-page:v1:" + input.deviceId,
        );
        acknowledgedRemovedEndpoint = read?.generation === currentDevice.device_generation &&
          input.throughCursor <= read.through && this.event(input.throughCursor) === null;
        // A previously served page cumulatively ACKs its earlier retained debt
        // too. Without that proof, a gap ACK must stop before still-owed content.
        if (!acknowledgedRemovedEndpoint) {
          const page = this.selectEventPageV2(input.deviceId, currentDevice.last_ack_cursor, 1, maximum,input.acceptedCapabilities?.includes("conversation_threads"));
          if (input.deviceGeneration === undefined || !parseStoredOptionalCapabilities(currentDevice.capability_names).includes("history_gap_counts") || page.kind !== "gap" || input.throughCursor > page.throughCursor) {
            throw new Error("ack_event_not_owned");
          }
        }
      }
      const currentRequired = this.requiredMediaAckRows(input.deviceId,currentDevice.last_ack_cursor,input.throughCursor,suppliedDispositions.length);
      if (stableJson(currentRequired.map(mediaRecipientFence)) !==
          stableJson(requiredRows.map(mediaRecipientFence))) {
        throw new Error("media_disposition_required");
      }
      for (const required of currentRequired) {
        const originalEvent = eventRows.get(required.event_sequence);
        const currentEvent = this.event(required.event_sequence);
        if (originalEvent === undefined || currentEvent === null ||
            !sameEventMetadata(currentEvent, originalEvent) ||
            currentEvent.expires_at <= Date.now() ||
            this.channel(currentEvent.channel_id) === null) {
          throw new Error("retained_content_unavailable");
        }
      }
      for (const disposition of validatedDispositions) {
        const changed = this.mutateSql(
          `UPDATE event_recipients SET disposition=?,disposition_size=?,
           disposition_sha256=?,disposition_reason=?
           WHERE event_sequence=? AND device_id=? AND acknowledged=0
             AND media_id=? AND responsibility='media_required'`,
          disposition.disposition,
          disposition.disposition === "saved" ? disposition.size! : null,
          disposition.disposition === "saved" ? disposition.sha256! : null,
          disposition.disposition === "failed" ? "user_declined" : null,
          disposition.eventSequence,
          input.deviceId,
          disposition.mediaId,
        );
        changed.toArray();
        if (changed.affectedRows !== 1) {
          throw new Error("media_disposition_required");
        }
      }
      this.mutateSql(
        `UPDATE event_recipients SET acknowledged = 1
         WHERE rowid IN (SELECT rowid FROM event_recipients
           WHERE device_id=? AND acknowledged=0 AND event_sequence<=? LIMIT ${CLEANUP_BATCH_ROWS})`,
        input.deviceId,
        input.throughCursor,
      );
      this.mutateSql(
        `DELETE FROM push_deliveries
         WHERE rowid IN (SELECT rowid FROM push_deliveries WHERE device_id=? AND event_sequence<=? LIMIT ${CLEANUP_BATCH_ROWS})`,
        input.deviceId,
        input.throughCursor,
      );
        let deviceRowsWritten: number;
      if (validatedDispositions.length === 0) {
        const changed = this.mutateSql(
          `UPDATE devices SET last_ack_cursor = ?, revision = revision + 1
           WHERE device_id = ? AND last_ack_cursor < ? AND revision = ?`,
          input.throughCursor,
          input.deviceId,
          input.throughCursor,
          currentDevice.revision,
        );
        changed.toArray();
        deviceRowsWritten = changed.affectedRows;
      } else {
        deviceRowsWritten = this.storeMediaAckReplayReceipt(
          input,
          currentDevice,
          intentDigest!,
          eventEvidenceDigest!,
          responseDispositions,
          admittedProfile!.capabilityRevision,
        );
      }
      if (deviceRowsWritten < 1) throw new Error("device_not_found");
      const read = this.ctx.storage.kv.get<{ generation: string; through: number }>(
        "retention-read-page:v1:" + input.deviceId,
      );
      if (read?.generation === currentDevice.device_generation && read.through <= input.throughCursor) {
        this.ctx.storage.kv.delete("retention-read-page:v1:" + input.deviceId);
      }
      this.cleanup().ackGap(input.deviceId, currentDevice.device_generation, input.throughCursor);
      const demoted=this.history().demote(input.deviceId,currentDevice.device_generation,currentDevice.last_ack_cursor,input.throughCursor);
      this.deleteCompletedEvents(Date.now(), input.deviceId, input.throughCursor, currentDevice.last_ack_cursor);
      this.cleanup().invalidateAcknowledged(currentDevice.last_ack_cursor,input.throughCursor,demoted);
      return input.deviceGeneration === undefined
        ? {
            throughCursor: input.throughCursor,
            ...(responseDispositions.length === 0
              ? {}
              : { mediaDispositions: responseDispositions }),
          }
        : {
            throughCursor: input.throughCursor,
            deviceGeneration: input.deviceGeneration,
            ...(responseDispositions.length === 0
              ? {}
              : { mediaDispositions: responseDispositions }),
          };
      });
      await this.scheduleNextAlarm();
      if (acknowledgedRemovedEndpoint) {
        console.log(JSON.stringify({ code: "relay.ack.ok", reason: "retention_removed_endpoint", throughCursor: input.throughCursor }));
      }
      return response;
    });
  }

  private assertSuppliedDeviceGeneration(
    input: { deviceGeneration?: string },
    device: DeviceRow,
  ): void {
    if (input.deviceGeneration !== undefined &&
        device.device_generation !== input.deviceGeneration) {
      throw new Error("device_generation_mismatch");
    }
  }

  private currentMediaAckReplayIfCommitted(
    lifecycle: MetaRow,
    input: GatewayAccess & {
      deviceId: string;
      deviceGeneration?: string;
      capabilityRevision?: number;
      acceptedCapabilities?: readonly AppProtocolCapability[];
      throughCursor: number;
    },
    intentDigest: TaggedFingerprint,
    supplied: readonly MediaDispositionInput[],
  ): MediaAckResponse | null {
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const profile = this.assertMediaAckAdmission(input);
      const device = this.assertActiveDevice(input.deviceId);
      this.assertSuppliedDeviceGeneration(input, device);
      if (input.throughCursor > device.last_ack_cursor) return null;
      return this.replayMediaAckReceipt(
        lifecycle,
        input,
        device,
        intentDigest,
        supplied,
        Date.now(),
        profile,
      );
    });
  }

  private assertMediaAckAdmission(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration?: string;
    capabilityRevision?: number;
    acceptedCapabilities?: readonly AppProtocolCapability[];
  }): DeviceCapabilityProfile {
    if (input.deviceGeneration === undefined ||
        input.capabilityRevision === undefined) {
      throw new Error("media_disposition_required");
    }
    if (!mediaEnvironmentAvailable(this.env)) {
      throw new Error("media_unavailable");
    }
    const accepted = validateAcceptedCapabilityIntersection(
      input.acceptedCapabilities,
    );
    return this.assertRichDeviceProfile(
      input.deviceId,
      input.deviceGeneration,
      input.capabilityRevision,
      accepted,
      "private_media",
    );
  }

  private storeMediaAckReplayReceipt(
    input: {
      deviceId: string;
      deviceGeneration?: string;
      throughCursor: number;
    },
    device: DeviceRow,
    intentDigest: TaggedFingerprint,
    eventEvidenceDigest: TaggedFingerprint,
    responseDispositions: MediaAckReplayReceiptV1["responseDispositions"],
    originalAdmittedRevision: number,
  ): number {
    if (input.deviceGeneration === undefined) {
      throw new Error("media_disposition_required");
    }
    intentDigest = this.writeFingerprint(intentDigest);
    eventEvidenceDigest = this.fingerprintAtPreparedVersion(
      eventEvidenceDigest,
      intentDigest.keyVersion,
    );
    const commitTime = Date.now();
    const expiresAt = commitTime + MEDIA_ACK_REPLAY_TTL_MS;
    const receipt: MediaAckReplayReceiptV1 = {
      formatVersion: 1,
      deviceGeneration: input.deviceGeneration,
      originalAdmittedRevision,
      beforeCursor: device.last_ack_cursor,
      throughCursor: input.throughCursor,
      commitTime,
      intentDigest: intentDigest.digest,
      eventEvidenceDigest: eventEvidenceDigest.digest,
      responseDispositions,
    };
    const serialized = JSON.stringify(receipt);
    if (new TextEncoder().encode(serialized).byteLength >
        MAX_MEDIA_ACK_REPLAY_BYTES) {
      throw new Error("invalid_media_dispositions");
    }
    this.fingerprintSideEffect();
    const changed = this.mutateSql(
      `UPDATE devices SET last_ack_cursor = ?, revision = revision + 1,
           media_ack_replay_json = ?, media_ack_fingerprint_key_version = ?, media_ack_replay_expires_at = ?
       WHERE device_id = ? AND last_ack_cursor < ? AND revision = ?`,
      input.throughCursor,
      serialized,
      intentDigest.keyVersion,
      expiresAt,
      input.deviceId,
      input.throughCursor,
      device.revision,
    );
    changed.toArray();
    return changed.affectedRows;
  }

  private replayMediaAckReceipt(
    lifecycle: MetaRow,
    input: GatewayAccess & {
      deviceId: string;
      deviceGeneration?: string;
      capabilityRevision?: number;
      acceptedCapabilities?: readonly AppProtocolCapability[];
      throughCursor: number;
    },
    device: DeviceRow,
    intentDigest: TaggedFingerprint,
    supplied: readonly MediaDispositionInput[],
    now: number,
    profile: DeviceCapabilityProfile,
  ): MediaAckResponse {
    this.assertSameLifecycle(lifecycle);
    if (device.device_generation !== profile.deviceGeneration) {
      throw new Error("device_generation_mismatch");
    }
    const receipt = parseMediaAckReplayReceipt(device, now);
    if (receipt === null ||
        receipt.deviceGeneration !== profile.deviceGeneration ||
        receipt.originalAdmittedRevision > profile.capabilityRevision ||
        receipt.throughCursor !== input.throughCursor ||
      !this.fingerprintMatches(
        receipt.intentDigest,
        device.media_ack_fingerprint_key_version,
        intentDigest,
      ) ||
        !mediaAckResponseMatchesInput(
          receipt.responseDispositions,
          supplied,
        )
    ) {
      throw new Error("invalid_media_dispositions");
    }
    return {
      throughCursor: receipt.throughCursor,
      deviceGeneration: receipt.deviceGeneration,
      mediaDispositions: receipt.responseDispositions,
    };
  }

  async readPushDispatches(input: {
    accountId: string;
    accountGeneration: string;
    gatewayId: string;
    gatewayGeneration: string;
    afterSequence?: number;
  }): Promise<PushDispatchRecord[]> {
    return this.withOperationServing(async () => {
      this.assertAccess(input);
      this.purgeExpiredRows(Date.now());
      const after = input.afterSequence ?? 0;
      if (!Number.isSafeInteger(after) || after < 0) {
        throw new Error("invalid_cursor");
      }
    const rows = this.ctx.storage.sql
      .exec<{ sequence: number; payload_json: string }>(
        `SELECT p.sequence,p.payload_json FROM push_dispatches p
         JOIN app_events e ON e.sequence=p.sequence JOIN conversation_scopes c ON c.channel_id=e.channel_id
         WHERE p.sequence>? AND p.expires_at>? ORDER BY p.sequence`,
        after,
        Date.now(),
      )
      .toArray()
      .map((row) => ({
        sequence: row.sequence,
        payload: JSON.parse(row.payload_json) as PushDispatchRecord["payload"],
      }));
      await this.scheduleNextAlarm();
      return rows;
    });
  }

  async uploadStockMedia(input: GatewayAccess & {
    media: ParsedStockMediaHeaders;
    body: ReadableStream<Uint8Array> | null;
  },
  ): Promise<{ id: string; size: number }> {
    return this.withOperationServing(() => this.cloudBudget().run(input.media.size + 65536, async () => {
      if (!mediaEnvironmentAvailable(this.env)) {
        throw new Error("media_unavailable");
      }
      const lifecycle = this.assertAccess(input);
    const releaseStream = acquireMediaStream(lifecycle.gateway_generation);
    if (releaseStream === null) throw new Error("media_admission_busy");
      let primaryFailure: unknown = null;
      try {
        await this.ensureMediaAdmission(lifecycle);
        const mediaId = crypto.randomUUID();
        const mediaActionId = crypto.randomUUID();
        const markerWriteId = crypto.randomUUID();
        const payloadWriteId = crypto.randomUUID();
        const r2Key = randomMediaObjectKey();
        const now = Date.now();
        const expiresAt = now + MEDIA_STOCK_ORPHAN_MS;
      const intent: MediaUploadIntent = {
        accountGeneration: lifecycle.account_generation,
        gatewayGeneration: lifecycle.gateway_generation,
        deviceId: "stock",
        deviceGeneration: lifecycle.gateway_generation,
        channelId: "",
        clientMessageId: "",
        direction: "app_to_hermes",
        mediaKind: stockMediaKind(input.media.mime),
        mime: input.media.mime,
        filename: input.media.filename,
        size: input.media.size,
        declaredSha256: "0".repeat(64),
      };
      const pendingMetadata: MediaActionMetadata = {
        uploadIntent: intent,
        sendIntent: null,
        verifiedSha256: null,
        acceptedResult: null,
      };
      const sealed = await this.encrypt(JSON.stringify(pendingMetadata),
        mediaMetadataIdentity(mediaActionId, "", "", now, expiresAt, 1),
        "media_payload_v1");
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        if (!this.hasReceiptAdmissionRoom()) {
          throw new Error("media_quota_exceeded");
        }
        this.assertMediaPhysicalCapacity(1, input.media.size);
        this.assertMediaWriterCapacity();
        this.mutateSql(
          `INSERT INTO media_actions
           (media_action_id,media_id,intent_fingerprint,state,aad_version,key_version,
            nonce,ciphertext,device_id,device_generation,created_at,expires_at,revision)
           VALUES (?,?,NULL,'in_progress',?,?,?,?,'stock',?,?,?,1)`,
          mediaActionId, mediaId, sealed.aadVersion, sealed.keyVersion,
          sealed.nonce, sealed.ciphertext, lifecycle.gateway_generation,
          now, expiresAt,
        );
        this.mutateSql(
          `INSERT INTO media_objects
           (media_id,media_action_id,r2_key,state,direction,plaintext_size,
            encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
            created_at,expires_at,revision)
           VALUES (?,?,?,'PREPARING','hermes_to_app',?,?,?,?,NULL,?,?,1)`,
          mediaId, mediaActionId, r2Key, input.media.size,
          mediaEnvelopeEncodedSize(input.media.size), payloadWriteId,
          parseMediaKeyVersion(this.dataKeyEnvironment().RELAY_DATA_KEY_VERSION),
          now, expiresAt,
        );
        this.mutateSql(
          `INSERT INTO media_links(media_id,link_kind,link_id,expires_at)
           VALUES (?,'prepared_action',?,?)`,
          mediaId, mediaActionId, expiresAt,
        );
        if (!this.insertMediaWrite(
          lifecycle,
          markerWriteId,
          mediaId,
          r2Key,
          "INITIAL_MARKER",
          null,
          1,
        )) throw new Error("media_control_capacity_exhausted");
      });
        const attemptAction = this.mediaAction(mediaActionId)!;
        const attemptObject = this.mediaObject(mediaId)!;
        let marker: R2Object | null;
      try {
        marker = await this.runMediaPut(
          lifecycle,
          markerWriteId,
          r2Key,
          mediaMarkerBody("active", markerWriteId),
          { etagDoesNotMatch: "*" },
        );
      } catch (error) {
        const write = this.mediaWrite(markerWriteId);
        if (write?.state === "PREPARED") {
          this.forgetNeverOwnedMediaAttempt(attemptAction, attemptObject);
        } else if (write?.state === "SETTLED") {
          await this.progressKnownMediaAttempt(
            lifecycle,
            attemptAction,
            attemptObject,
          );
        } else {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "outcome_unknown",
          );
        }
        throw error;
      }
      if (marker === null) {
        this.forgetNeverOwnedMediaAttempt(attemptAction, attemptObject);
        throw new Error("media_outcome_unknown");
      }
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        this.assertMediaWriterCapacity();
        this.insertMediaWrite(lifecycle, payloadWriteId, mediaId, r2Key,
          "PAYLOAD", marker.etag, 1);
      });
      const upload = await createMediaEnvelopeUpload(
        input.body ?? new ReadableStream<Uint8Array>({ start(controller) { controller.close(); } }),
        input.media.size,
        {
          accountId: lifecycle.account_id,
          accountGeneration: lifecycle.account_generation,
          gatewayId: lifecycle.gateway_id,
          gatewayGeneration: lifecycle.gateway_generation,
          mediaId,
          direction: "hermes_to_app",
          physicalAttemptId: payloadWriteId,
        },
        this.dataKeyEnvironment(),
      );
        const bucket = this.currentMediaBucket();
        if (bucket === null) throw new Error("media_unavailable");
      this.mutateSql(
        `UPDATE media_object_writes SET state='IN_PROGRESS',writer_may_exist=1
         WHERE write_id=? AND state='PREPARED' AND writer_may_exist=0`,
        payloadWriteId,
      );
        let put: PromiseSettledResult<R2Object | null>;
      let completion: PromiseSettledResult<{
        plaintextSize: number;
        sha256: string;
      }>;
      try {
        const settlement = await settleMediaPayloadPut(
          bucket,
          r2Key,
          upload,
          { etagMatches: marker.etag },
          (result) => this.recordMediaPutOutcome(
            payloadWriteId,
            r2Key,
            result,
          ),
        );
        put = settlement.put;
        completion = settlement.completion;
      } catch (error) {
        const write = this.mediaWrite(payloadWriteId);
        if (write?.state === "SETTLED" ||
            write?.state === "CONDITION_FAILED") {
          await this.progressKnownMediaAttempt(
            lifecycle,
            attemptAction,
            attemptObject,
          );
        } else {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "outcome_unknown",
          );
        }
        throw error;
      }
      if (put.status !== "fulfilled" || put.value === null ||
          completion.status !== "fulfilled") {
        if (put.status === "rejected") {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "outcome_unknown",
          );
        } else {
          await this.progressKnownMediaAttempt(
            lifecycle,
            attemptAction,
            attemptObject,
          );
        }
        if (completion.status === "rejected" &&
            errorMessage(completion.reason) === "media_body_length_mismatch") {
          throw new Error("media_body_length_mismatch");
        }
        throw new Error("media_outcome_unknown");
      }
      const readyIntent = {
        ...intent,
        declaredSha256: completion.value.sha256,
      };
        const storedObject = put.value;
      const readyMetadata: MediaActionMetadata = {
        uploadIntent: readyIntent,
        sendIntent: null,
        verifiedSha256: completion.value.sha256,
        acceptedResult: null,
      };
        let readySealed: EncryptedContent;
      try {
        readySealed = await this.encrypt(
          JSON.stringify(readyMetadata),
          mediaMetadataIdentity(mediaActionId, "", "", now, expiresAt, 2),
          "media_payload_v1",
        );
      } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
        try {
          this.commitAlarmMutation(() => {
            this.assertSameLifecycle(lifecycle);
            const currentAction = this.mediaAction(mediaActionId);
            const currentObject = this.mediaObject(mediaId);
            const payloadWrite = this.mediaWrite(payloadWriteId);
            if (
              currentAction === null ||
              !this.sameFingerprintMediaMetadata(
                currentAction,
                attemptAction,
              ) ||
              currentAction.state !== "in_progress" ||
              currentObject === null ||
              !sameMediaObjectAttemptIdentity(currentObject, attemptObject) ||
              currentObject.state !== "PREPARING" ||
              currentObject.r2_etag !== storedObject.etag ||
              currentObject.expires_at <= Date.now() ||
              payloadWrite?.state !== "SETTLED" ||
              payloadWrite.r2_key !== r2Key ||
              payloadWrite.result_etag !== storedObject.etag ||
              payloadWrite.result_size !== storedObject.size
            ) {
            throw new Error("media_outcome_unknown");
          }
          const changedObject = this.mutateSql(
            `UPDATE media_objects SET state='READY_UNREFERENCED',revision=2
             WHERE media_id=? AND media_action_id=? AND r2_key=?
               AND state='PREPARING' AND physical_attempt_id=? AND revision=1
               AND r2_etag=? AND expires_at>?`,
            mediaId,
            mediaActionId,
            r2Key,
            payloadWriteId,
            storedObject.etag,
            Date.now(),
          );
            changedObject.toArray();
          const changedAction = this.mutateSql(
            `UPDATE media_actions SET state='ready',aad_version=?,key_version=?,
             nonce=?,ciphertext=?,revision=2 WHERE media_action_id=?
               AND media_id=? AND state='in_progress' AND revision=1
               AND expires_at>?`,
            readySealed.aadVersion,
            readySealed.keyVersion,
            readySealed.nonce,
            readySealed.ciphertext,
            mediaActionId,
            mediaId,
            Date.now(),
          );
            changedAction.toArray();
          if (changedObject.affectedRows < 1 || changedAction.affectedRows < 1) {
            throw new Error("media_outcome_unknown");
          }
          });
        } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
        return { id: mediaId, size: input.media.size };
      } catch (error) {
      primaryFailure = error;
      throw error;
    } finally {
      try {
        await this.scheduleNextAlarm();
      } catch (error) {
        if (primaryFailure === null) throw error;
      } finally {
        releaseStream();
      }
    }
    }));
  }

  async downloadStockMedia(input: GatewayAccess & {
    mediaId: string;
    rangeRequested: boolean;
  },
  ): Promise<Response> {
    return this.withOperationServing(async () => {
      if (!mediaEnvironmentAvailable(this.env)) {
        throw new Error("media_unavailable");
      }
      const lifecycle = this.assertAccess(input);
    if (input.rangeRequested) throw new Error("range_not_supported");
    if (!isOpaqueUuid(input.mediaId)) throw new Error("media_not_found");
      const downloadCurrent = await this.admitStockMediaDownload(lifecycle, input.mediaId);
      return this.mediaDownloadResponse(lifecycle, input.mediaId, { custodyCurrent: downloadCurrent });
    });
  }

  /** A bearer proves the gateway, while saved links prove custody of this object. */
  private async admitStockMediaDownload(lifecycle: MetaRow, mediaId: string): Promise<() => void> {
    const object = this.mediaObject(mediaId);
    const action = object === null ? null : this.mediaAction(object.media_action_id);
    if (object === null || action === null || action.media_id !== mediaId) throw new Error("media_not_found");
    this.assertMediaDownloadCurrent(lifecycle, object, action);
    const status = await this.mediaStatus(lifecycle, action);
    const intent = status.uploadIntent;
    if (intent === null || intent.accountGeneration !== lifecycle.account_generation ||
        intent.gatewayGeneration !== lifecycle.gateway_generation || intent.size !== object.plaintext_size ||
        intent.deviceId !== action.device_id || intent.deviceGeneration !== action.device_generation ||
        status.verifiedSha256 === null) throw new Error("media_not_found");
    const current = () => {
      this.assertMediaDownloadCurrent(lifecycle, object, action);
      if (object.direction === "app_to_hermes") {
        // Submission hands these bytes to the gateway. Later device rotation
        // cannot revoke an attachment while its caption remains in the queue.
        const link = this.ctx.storage.sql.exec<{ present: number }>(
          `SELECT 1 AS present FROM media_links l
           JOIN user_submissions s ON s.buffer_id=l.link_id
           WHERE l.media_id=? AND l.link_kind IN ('inbound_queue','stock_safety')
           AND l.expires_at>? AND s.expires_at>?
           AND s.channel_id=? AND s.client_message_id=?
           AND (l.link_kind='stock_safety' OR EXISTS
             (SELECT 1 FROM inbound_queue q WHERE q.buffer_id=l.link_id
              AND q.channel_id=s.channel_id AND q.client_message_id=s.client_message_id AND q.expires_at>?)) LIMIT 1`,
          mediaId, Date.now(), Date.now(), intent.channelId, intent.clientMessageId, Date.now(),
        ).toArray()[0];
        if (link === undefined || action.state !== "committed") throw new Error("media_not_found");
      } else if (object.direction !== "hermes_to_app" || action.device_id !== "stock" ||
          action.device_generation !== lifecycle.gateway_generation || intent.channelId !== "" || intent.clientMessageId !== "") {
        throw new Error("media_not_found");
      }
    };
    current();
    return current;
  }

  getMediaContext(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
  }): {
    protocolVersion: 2;
    type: "media_context";
    gatewayId: string;
    accountGeneration: string;
    gatewayGeneration: string;
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
  } {
    this.assertOperationServing();
    const lifecycle = this.assertPrivateMediaProfile(input);
    return {
      protocolVersion: 2,
      type: "media_context",
      gatewayId: lifecycle.gateway_id,
      accountGeneration: lifecycle.account_generation,
      gatewayGeneration: lifecycle.gateway_generation,
      deviceId: input.deviceId,
      deviceGeneration: input.deviceGeneration,
      capabilityRevision: input.capabilityRevision,
    };
  }

  async getMediaActionStatus(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
    mediaActionId: string;
  },
  ): Promise<MediaActionStatus> {
    return this.readMediaActionStatus(input,false);
  }

  private async readMediaActionStatus(input: ControlAdmission & {mediaActionId:string}, conversation: boolean): Promise<MediaActionStatus> {
    return this.withOperationServing(async () => {
      const lifecycle = this.assertPrivateMediaProfile(input);
      if (!isOpaqueUuid(input.mediaActionId)) {
        throw new Error("media_action_not_found");
      }
      const row = this.mediaAction(input.mediaActionId);
    if (row === null || row.device_id !== input.deviceId ||
        row.device_generation !== input.deviceGeneration) {
      throw new Error("media_action_not_found");
    }
    if (row.expires_at <= Date.now()) throw new Error("media_action_expired");
      const status = await this.mediaStatus(lifecycle, row);
      // Decryption yields: a revoked or downgraded device must not receive the
      // retained filename/caption, and a status read cannot extend its receipt.
      this.assertPrivateMediaProfile(input);
      const current = this.mediaAction(input.mediaActionId);
      if (
        current === null || !this.sameFingerprintMediaMetadata(current, row)
      ) {
      throw new Error("retained_content_unavailable");
    }
      if (current.expires_at <= Date.now()) {
        throw new Error("media_action_expired");
      }
      if (!conversation && status.uploadIntent !== null) {
        const scope=this.conversations().get(status.uploadIntent.channelId);
        if (scope?.legacy_channel_id === null || scope === null && status.uploadIntent.rootChannelId !== undefined) throw new Error("media_action_not_found");
        if (status.uploadIntent.rootChannelId !== undefined) {
          const {rootChannelId,...legacyIntent}=status.uploadIntent;
          void rootChannelId;
          return {...status,uploadIntent:legacyIntent};
        }
      }
      return status;
    });
  }

  async uploadAppMedia(
    input: AppMediaUploadInput,
  ): Promise<{ first: boolean; status: MediaActionStatus }> {
    return this.withCloudWrite(async () => {
      const lifecycle = this.assertPrivateMediaProfile(input);
    if (!isOpaqueUuid(input.media.mediaActionId) ||
        !isOpaqueUuid(input.media.channelId) ||
        !isValidMessageId(input.media.clientMessageId)) {
      throw new Error("invalid_media_request");
    }
    const authority = this.assertAvailableChannel(input.media.channelId);
      const intent = this.appMediaIntent(lifecycle, input);
    let priorAction = this.mediaAction(input.media.mediaActionId);
      let priorObject: MediaObjectRow | null = null;
      let first = priorAction === null;
      let mediaId = crypto.randomUUID();
      let createdAt = Date.now();
      let expiresAt = createdAt + this.cloudHistoryAge();

      if (priorAction !== null) {
      if (priorAction.expires_at <= Date.now()) {
        throw new Error("media_action_expired");
      }
      if (priorAction.media_id === null ||
          priorAction.intent_fingerprint === null ||
          priorAction.device_id !== input.deviceId ||
          priorAction.device_generation !== input.deviceGeneration) {
        throw new Error("media_action_conflict");
      }
        mediaId = priorAction.media_id;
        const fingerprint = await this.mediaUploadFingerprint(
          lifecycle,
          input.media.mediaActionId,
          mediaId,
          intent,
          priorAction.fingerprint_key_version,
        );
        this.assertSameLifecycle(lifecycle);
        this.assertPrivateMediaProfile(input);
      if (!this.channelAuthorityIsCurrent(authority)) {
        throw new Error("channel_not_found");
      }
        if (
          !this.fingerprintMatches(
            priorAction.intent_fingerprint,
            priorAction.fingerprint_key_version,
            fingerprint,
          )
        ) {
          throw new Error("media_action_conflict");
        }
        let status = await this.mediaStatus(lifecycle, priorAction);
        if (priorAction.state === "ready" || priorAction.state === "committed"
        ) {
        const replayObject = priorAction.state === "ready"
          ? this.mediaObject(mediaId)
          : null;
        if (priorAction.state === "ready" &&
            (replayObject === null ||
              replayObject.media_action_id !== priorAction.media_action_id ||
              replayObject.state !== "READY_UNREFERENCED" ||
              replayObject.expires_at <= Date.now())) {
          throw new Error("media_action_conflict");
        }
        const release = acquireMediaStream(lifecycle.gateway_generation);
        if (release === null) {
          logMediaActionRefused("upload", "stream_busy");
          throw new Error("media_admission_busy");
        }
          try {
          const actual = await hashExactMediaBody(input.body, input.media.size);
            this.assertSameLifecycle(lifecycle);
            this.assertPrivateMediaProfile(input);
          if (!this.channelAuthorityIsCurrent(authority)) {
            throw new Error("channel_not_found");
          }
          const currentAction = this.mediaAction(priorAction.media_action_id);
          if (currentAction !== null && currentAction.expires_at <= Date.now()) {
            throw new Error("media_action_expired");
          }
            if (
              currentAction === null ||
              !this.sameFingerprintMediaMetadata(currentAction, priorAction)
            ) {
            throw new Error("media_action_conflict");
          }
          if (replayObject !== null) {
            const currentObject = this.mediaObject(replayObject.media_id);
            if (currentObject === null ||
                !sameMediaObjectContentIdentity(currentObject, replayObject) ||
                currentObject.state !== "READY_UNREFERENCED" ||
                currentObject.revision !== replayObject.revision ||
                currentObject.expires_at !== replayObject.expires_at ||
                currentObject.expires_at <= Date.now()) {
              throw new Error("media_action_conflict");
            }
          }
          if (actual.sha256 !== input.media.declaredSha256 ||
              actual.sha256 !== status.verifiedSha256) {
            throw new Error("media_action_conflict");
          }
          } finally {
            release();
          }
          return { first: false, status };
        }

        priorObject = this.mediaObject(mediaId);
      if (priorObject === null ||
          priorObject.media_action_id !== priorAction.media_action_id ||
          priorObject.plaintext_size !== input.media.size ||
          priorObject.created_at !== priorAction.created_at ||
          priorObject.expires_at !== priorAction.expires_at) {
        throw new Error("media_action_conflict");
      }
      if (priorAction.state === "in_progress" &&
          this.mediaChainCanBeForgotten(mediaId, priorObject.r2_key)) {
        this.mutateSql(
          `UPDATE media_actions SET state='retryable'
           WHERE media_action_id=? AND media_id=? AND state='in_progress'
             AND revision=?`,
          priorAction.media_action_id,
          mediaId,
          priorAction.revision,
        );
        priorAction = this.mediaAction(priorAction.media_action_id);
        if (priorAction === null) throw new Error("media_action_conflict");
        status = await this.mediaStatus(lifecycle, priorAction);
      }
      if (priorAction.state === "cleanup_pending" ||
          (priorAction.state === "retryable" &&
            priorObject.state !== "FENCED" &&
            !this.mediaChainCanBeForgotten(mediaId, priorObject.r2_key))) {
        if (priorAction.state === "retryable") {
          this.mutateSql(
            `UPDATE media_actions SET state='cleanup_pending'
             WHERE media_action_id=? AND media_id=? AND state='retryable'
               AND revision=?`,
            priorAction.media_action_id,
            mediaId,
            priorAction.revision,
          );
        }
        const fenced = await this.fenceMediaObject(
          lifecycle,
          mediaId,
          priorAction.media_action_id,
          "retryable",
        );
        this.assertSameLifecycle(lifecycle);
        this.assertPrivateMediaProfile(input);
        if (!this.channelAuthorityIsCurrent(authority)) {
          throw new Error("channel_not_found");
        }
        priorAction = this.mediaAction(priorAction.media_action_id);
        priorObject = this.mediaObject(mediaId);
        if (priorAction === null || priorObject === null) {
          throw new Error("media_action_conflict");
        }
        if (priorAction.expires_at <= Date.now()) {
          throw new Error("media_action_expired");
        }
        status = await this.mediaStatus(lifecycle, priorAction);
        if (!fenced) return { first: false, status };
      }
      if (priorAction.state !== "retryable") {
        return { first: false, status };
      }
        priorObject = this.mediaObject(mediaId);
      if (priorObject === null ||
          (priorObject.state !== "FENCED" &&
            !this.mediaChainCanBeForgotten(mediaId, priorObject.r2_key))) {
        return { first: false, status };
      }
        status = await this.mediaStatus(lifecycle, priorAction);
        if (status.uploadIntent === null) {
          throw new Error("media_action_conflict");
        }
        createdAt = priorAction.created_at;
        expiresAt = priorAction.expires_at;
        first = false;
      }

      const fingerprint = priorAction?.intent_fingerprint != null
        ? {
          digest: priorAction.intent_fingerprint,
          keyVersion: priorAction.fingerprint_key_version,
        }
        :
        await this.mediaUploadFingerprint(
          lifecycle,
          input.media.mediaActionId,
          mediaId,
          intent,
        );
      await this.waitAtClaimedCryptoBarrier("media_upload_fingerprint");
      this.assertSameLifecycle(lifecycle);
      this.assertPrivateMediaProfile(input);
        if (!this.channelAuthorityIsCurrent(authority)) {
          throw new Error("channel_not_found");
        }
      // A row discovered while pure hash work was held can be compared again
      // before account admission, a stream read, or any R2 writer exists.
      if (
        priorAction === null &&
        this.mediaAction(input.media.mediaActionId) !== null
      ) throw new FingerprintPreparationRestart();

    const releaseStream = acquireMediaStream(lifecycle.gateway_generation);
    if (releaseStream === null) {
      logMediaActionRefused("upload", "stream_busy");
      throw new Error("media_admission_busy");
    }
      let primaryFailure: unknown = null;
      try {
        await this.ensureMediaAdmission(lifecycle);
        const markerWriteId = crypto.randomUUID();
        const payloadWriteId = crypto.randomUUID();
        const r2Key = randomMediaObjectKey();
      const actionRevision = priorAction === null
        ? 1
        : priorAction.revision + 1;
      const objectRevision = priorObject === null
        ? 1
        : priorObject.revision + 1;
      const metadata: MediaActionMetadata = {
        uploadIntent: intent,
        sendIntent: null,
        verifiedSha256: null,
        acceptedResult: null,
      };
      const encrypted = await this.encrypt(
        JSON.stringify(metadata),
        mediaMetadataIdentity(
          input.media.mediaActionId,
          input.media.channelId,
          input.media.clientMessageId,
          createdAt,
          expiresAt,
          actionRevision,
        ),
        "media_payload_v1",
      );
        let attemptAction!: MediaActionRow;
        let attemptObject!: MediaObjectRow;
        this.commitAlarmMutation(() => {
          this.assertSameLifecycle(lifecycle);
          this.assertPrivateMediaProfile(input);
        if (!this.channelAuthorityIsCurrent(authority)) {
          throw new Error("channel_not_found");
        }
        if (expiresAt <= Date.now()) throw new Error("media_action_expired");
          this.assertUnusedMediaObjectKey(r2Key);
          this.assertMediaWriterCapacity();
          if (priorAction === null || priorObject === null) {
            if (this.mediaAction(input.media.mediaActionId) !== null) {
              // Admission already crossed an RPC boundary: return retryable
              // unavailability rather than repeat admission or consume the body.
              throw new Error("outbound_temporarily_unavailable");
            }
          if (!this.hasReceiptAdmissionRoom()) {
            throw new Error("idempotency_quota_exceeded");
          }
            this.assertMediaPhysicalCapacity(1, input.media.size);
            this.mutateSql(
              `INSERT INTO media_actions
             (media_action_id,media_id,intent_fingerprint,fingerprint_key_version,state,aad_version,
              key_version,nonce,ciphertext,device_id,device_generation,
              created_at,expires_at,revision)
             VALUES (?,?,?,?,'in_progress',?,?,?,?,?,?,?,?,1)`,
              input.media.mediaActionId,
              mediaId,
              fingerprint.digest,
              fingerprint.keyVersion,
              encrypted.aadVersion,
              encrypted.keyVersion,
              encrypted.nonce,
              encrypted.ciphertext,
              input.deviceId,
              input.deviceGeneration,
              createdAt,
              expiresAt,
            );
          this.mutateSql(
            `INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
             VALUES (?,?,?,'PREPARING','app_to_hermes',?,?,?,?,NULL,?,?,1)`,
            mediaId,
            input.media.mediaActionId,
            r2Key,
            input.media.size,
            mediaEnvelopeEncodedSize(input.media.size),
            payloadWriteId,
            parseMediaKeyVersion(
              this.dataKeyEnvironment().RELAY_DATA_KEY_VERSION,
            ),
            createdAt,
            expiresAt,
          );
          this.mutateSql(
            `INSERT INTO media_links(media_id,link_kind,link_id,expires_at)
             VALUES (?,'prepared_action',?,?)`,
            mediaId,
            input.media.mediaActionId,
            expiresAt,
          );
          } else {
          const currentAction = this.mediaAction(priorAction.media_action_id);
          const currentObject = this.mediaObject(priorObject.media_id);
            if (
              currentAction === null ||
              !this.sameFingerprintMediaMetadata(currentAction, priorAction) ||
              currentAction.state !== "retryable" ||
              currentObject === null ||
              !sameMediaObjectContentIdentity(currentObject, priorObject) ||
              currentObject.state !== priorObject.state ||
              currentObject.revision !== priorObject.revision ||
              currentObject.expires_at !== priorObject.expires_at ||
              currentObject.expires_at <= Date.now()
            ) {
            throw new Error("media_action_conflict");
          }
          const preparedLink = this.ctx.storage.sql.exec<{ present: number }>(
            `SELECT 1 AS present FROM media_links
             WHERE media_id=? AND link_kind='prepared_action' AND link_id=?
               AND expires_at=? LIMIT 1`,
            mediaId,
            priorAction.media_action_id,
            expiresAt,
          ).toArray()[0];
            if (preparedLink === undefined) {
            throw new Error("media_action_conflict");
          }
          if (currentObject.state === "FENCED") {
            this.assertMediaPhysicalCapacity(1, input.media.size);
            if (this.settledMediaChain(lifecycle, mediaId, currentObject.r2_key)
                ?.deletion?.state === "SETTLED") {
              this.mutateSql(
                "DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?",
                mediaId, currentObject.r2_key,
              );
            }
          } else if (this.mediaChainCanBeForgotten(
            mediaId,
            currentObject.r2_key,
          )) {
            this.mutateSql(
              "DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?",
              mediaId,
              currentObject.r2_key,
            );
            this.assertMediaPhysicalCapacity(0, 0);
          } else {
            throw new Error("media_outcome_unknown");
          }
          const changedAction = this.mutateSql(
            `UPDATE media_actions SET state='in_progress',aad_version=?,
             key_version=?,nonce=?,ciphertext=?,revision=?
             WHERE media_action_id=? AND media_id=? AND state='retryable'
               AND revision=?`,
            encrypted.aadVersion,
            encrypted.keyVersion,
            encrypted.nonce,
            encrypted.ciphertext,
            actionRevision,
            priorAction.media_action_id,
            mediaId,
            priorAction.revision,
          );
            changedAction.toArray();
          const changedObject = this.mutateSql(
            `UPDATE media_objects SET r2_key=?,state='PREPARING',
             physical_attempt_id=?,envelope_key_version=?,r2_etag=NULL,
             revision=? WHERE media_id=? AND r2_key=? AND state=?
               AND revision=?`,
            r2Key,
            payloadWriteId,
            parseMediaKeyVersion(
              this.dataKeyEnvironment().RELAY_DATA_KEY_VERSION,
            ),
            objectRevision,
            mediaId,
            priorObject.r2_key,
            priorObject.state,
            priorObject.revision,
          );
            changedObject.toArray();
          if (changedAction.affectedRows < 1 ||
              changedObject.affectedRows < 1) {
            throw new Error("media_action_conflict");
          }
          }
        this.insertMediaWrite(
          lifecycle,
          markerWriteId,
          mediaId,
          r2Key,
          "INITIAL_MARKER",
          null,
          objectRevision,
        );
        attemptAction = this.mediaAction(input.media.mediaActionId)!;
          attemptObject = this.mediaObject(mediaId)!;
        });
        const bucket = this.currentMediaBucket();
      if (bucket === null) {
        this.markCurrentMediaAttempt(
          attemptAction,
          attemptObject,
          "retryable",
        );
        throw new Error("media_unavailable");
      }
        let marker: R2Object | null;
      try {
        marker = await this.runMediaPut(
          lifecycle,
          markerWriteId,
          r2Key,
          mediaMarkerBody("active", markerWriteId),
          { etagDoesNotMatch: "*" },
        );
      } catch (error) {
        const write = this.mediaWrite(markerWriteId);
        if (write?.state === "PREPARED") {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "retryable",
          );
        } else if (write?.state === "SETTLED") {
          await this.progressKnownMediaAttempt(
            lifecycle,
            attemptAction,
            attemptObject,
          );
        } else {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "outcome_unknown",
          );
        }
        throw error;
      }
      if (marker === null) {
        this.markCurrentMediaAttempt(
          attemptAction,
          attemptObject,
          "retryable",
        );
        throw new Error("media_outcome_unknown");
      }
      try {
        this.commitAlarmMutation(() => {
          this.assertCurrentMediaUploadAttempt(
            lifecycle,
            input,
            authority,
            attemptAction,
            attemptObject,
          );
          const currentObject = this.mediaObject(mediaId)!;
          if (currentObject.r2_etag !== marker.etag) {
            throw new Error("media_outcome_unknown");
          }
          this.assertMediaWriterCapacity();
          this.insertMediaWrite(
            lifecycle,
            payloadWriteId,
            mediaId,
            r2Key,
            "PAYLOAD",
            marker.etag,
            objectRevision,
          );
        });
      } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
      const identity: MediaEnvelopeIdentity = {
        accountId: lifecycle.account_id,
        accountGeneration: lifecycle.account_generation,
        gatewayId: lifecycle.gateway_id,
        gatewayGeneration: lifecycle.gateway_generation,
        mediaId,
        direction: "app_to_hermes",
        physicalAttemptId: payloadWriteId,
      };
        let upload: MediaEnvelopeUpload;
      try {
        upload = await createMediaEnvelopeUpload(
          input.body ?? new ReadableStream<Uint8Array>({
            start(controller) {
              controller.close();
            },
          }),
          input.media.size,
          identity,
          this.dataKeyEnvironment(),
          { beforePlaintext: () => { this.assertSameLifecycle(lifecycle); this.assertPrivateMediaProfile(input); } },
        );
      } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
      try {
        this.commitAlarmMutation(() => {
          this.assertCurrentMediaUploadAttempt(
            lifecycle,
            input,
            authority,
            attemptAction,
            attemptObject,
          );
          const changed = this.mutateSql(
            `UPDATE media_object_writes SET state='IN_PROGRESS',
             writer_may_exist=1 WHERE write_id=? AND media_id=? AND r2_key=?
               AND state='PREPARED' AND writer_may_exist=0
               AND object_revision=?`,
            payloadWriteId,
            mediaId,
            r2Key,
            objectRevision,
          );
          changed.toArray();
          if (changed.affectedRows < 1) {
            throw new Error("media_outcome_unknown");
          }
        });
      } catch (error) {
        await upload.cancel(error);
        await settled(upload.completion);
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
        let putResult: PromiseSettledResult<R2Object | null>;
      let completionResult: PromiseSettledResult<{
        plaintextSize: number;
        sha256: string;
      }>;
      try {
        const settlement = await settleMediaPayloadPut(
          bucket,
          r2Key,
          upload,
          { etagMatches: marker.etag },
          (result) => this.recordMediaPutOutcome(
            payloadWriteId,
            r2Key,
            result,
          ),
        );
        putResult = settlement.put;
        completionResult = settlement.completion;
      } catch (error) {
        const write = this.mediaWrite(payloadWriteId);
        if (write?.state === "SETTLED" ||
            write?.state === "CONDITION_FAILED") {
          await this.progressKnownMediaAttempt(
            lifecycle,
            attemptAction,
            attemptObject,
          );
        } else {
          this.markCurrentMediaAttempt(
            attemptAction,
            attemptObject,
            "outcome_unknown",
          );
        }
        throw error;
      }
      if (putResult.status === "rejected") {
        this.markCurrentMediaAttempt(
          attemptAction,
          attemptObject,
          "outcome_unknown",
        );
        throw new Error("media_outcome_unknown");
      }
      if (putResult.value === null || completionResult.status === "rejected") {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        if (completionResult.status === "rejected" &&
            errorMessage(completionResult.reason) ===
              "media_body_length_mismatch") {
          throw new Error("media_body_length_mismatch");
        }
        throw new Error("media_outcome_unknown");
      }
        const completion = completionResult.value;
        const storedObject = putResult.value;
      if (storedObject.size !== mediaEnvelopeEncodedSize(input.media.size) ||
          completion.plaintextSize !== input.media.size) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw new Error("media_body_length_mismatch");
      }
      if (completion.sha256 !== input.media.declaredSha256) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw new Error("media_sha256_mismatch");
      }
      const readyMetadata: MediaActionMetadata = {
        ...metadata,
        verifiedSha256: completion.sha256,
      };
        let readyEncrypted: EncryptedContent;
      try {
        readyEncrypted = await this.encrypt(
          JSON.stringify(readyMetadata),
          mediaMetadataIdentity(
            input.media.mediaActionId,
            input.media.channelId,
            input.media.clientMessageId,
            createdAt,
            expiresAt,
            actionRevision + 1,
          ),
          "media_payload_v1",
        );
      } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
      try {
        this.commitAlarmMutation(() => {
          this.assertCurrentMediaUploadAttempt(
            lifecycle,
            input,
            authority,
            attemptAction,
            attemptObject,
          );
          const currentObject = this.mediaObject(mediaId)!;
          const payloadWrite = this.mediaWrite(payloadWriteId);
          if (currentObject.r2_etag !== storedObject.etag ||
              payloadWrite?.state !== "SETTLED" ||
              payloadWrite.r2_key !== r2Key ||
              payloadWrite.result_etag !== storedObject.etag ||
              payloadWrite.result_size !== storedObject.size) {
            throw new Error("media_outcome_unknown");
          }
          const changedObject = this.mutateSql(
            `UPDATE media_objects SET state='READY_UNREFERENCED',revision=?
             WHERE media_id=? AND r2_key=? AND state='PREPARING'
               AND revision=? AND r2_etag=? AND expires_at>?`,
            objectRevision + 1,
            mediaId,
            r2Key,
            objectRevision,
            storedObject.etag,
            Date.now(),
          );
          changedObject.toArray();
          const changedAction = this.mutateSql(
            `UPDATE media_actions SET state='ready',aad_version=?,key_version=?,
             nonce=?,ciphertext=?,revision=? WHERE media_action_id=?
               AND media_id=? AND state='in_progress' AND revision=?
               AND expires_at>?`,
            readyEncrypted.aadVersion,
            readyEncrypted.keyVersion,
            readyEncrypted.nonce,
            readyEncrypted.ciphertext,
            actionRevision + 1,
            input.media.mediaActionId,
            mediaId,
            actionRevision,
            Date.now(),
          );
          changedAction.toArray();
          if (changedObject.affectedRows < 1 ||
              changedAction.affectedRows < 1) {
            throw new Error("media_outcome_unknown");
          }
        });
      } catch (error) {
        await this.progressKnownMediaAttempt(
          lifecycle,
          attemptAction,
          attemptObject,
        );
        throw error;
      }
      return {
        first,
        status: await this.mediaStatus(
          lifecycle,
          this.mediaAction(input.media.mediaActionId)!,
        ),
      };
      } catch (error) {
      // The stream slot is held here, so a busy refusal is the control slot.
      if (error instanceof Error && error.message === "media_admission_busy") {
        logMediaActionRefused("upload", "control_busy");
      }
      primaryFailure = error;
      throw error;
    } finally {
      try {
        await this.scheduleNextAlarm();
      } catch (error) {
        if (primaryFailure === null) throw error;
      } finally {
        releaseStream();
      }
    }
    });
  }

  async cancelMediaAction(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
    mediaActionId: string;
  },
  ): Promise<"cancelled" | "pending"> {
    return this.withOperationMaintenance(async () => {
      if (isOperationQuarantine(this.env)) {
        throw new Error("operation_quarantined");
      }
      const lifecycle = this.assertPrivateMediaProfile(input);
      if (!isOpaqueUuid(input.mediaActionId)) {
        throw new Error("invalid_media_action_id");
      }
      const row = this.mediaAction(input.mediaActionId);
    if (row === null) {
      const now = Date.now();
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        this.assertPrivateMediaProfile(input);
        if (this.mediaAction(input.mediaActionId) !== null) {
          throw new Error("media_action_conflict");
        }
        if (!this.hasReceiptAdmissionRoom()) {
          throw new Error("idempotency_quota_exceeded");
        }
        this.mutateSql(
          `INSERT INTO media_actions
           (media_action_id,media_id,intent_fingerprint,state,aad_version,key_version,
            nonce,ciphertext,device_id,device_generation,created_at,expires_at,revision)
           VALUES (?,NULL,NULL,'cancelled',NULL,NULL,NULL,NULL,?,?,?,?,1)`,
          input.mediaActionId,
          input.deviceId,
          input.deviceGeneration,
          now,
          now + this.cloudHistoryAge(),
        );
      });
      return "cancelled";
    }
    if (row.device_id !== input.deviceId ||
        row.device_generation !== input.deviceGeneration) {
      throw new Error("media_action_not_found");
    }
    if (row.expires_at <= Date.now()) throw new Error("media_action_expired");
      if (row.state === "committed") {
        throw new Error("media_action_already_committed");
      }
      if (row.state === "cancelled") return "cancelled";
      if (row.media_id === null) return "cancelled";
      this.markMediaAction(row.media_action_id, "cancel_pending");
    const fenced = await this.fenceMediaObject(
      lifecycle,
      row.media_id,
      row.media_action_id,
      "cancelled",
    );
      await this.scheduleNextAlarm();
      return fenced ? "cancelled" : "pending";
    });
  }

  async downloadAppMedia(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
    mediaId: string;
    eventId: string;
    rangeRequested: boolean;
  }): Promise<Response> {
    return this.withOperationServing(async () => {
    const lifecycle = this.assertPrivateMediaProfile(input);
    if (input.rangeRequested) throw new Error("range_not_supported");
    if (!isOpaqueUuid(input.mediaId) || !isOpaqueUuid(input.eventId)) {
      throw new Error("media_not_found");
    }
    const authority: AppMediaDownloadAuthority = {
      deviceId: input.deviceId,
      deviceGeneration: input.deviceGeneration,
      capabilityRevision: input.capabilityRevision,
      acceptedCapabilities: input.acceptedCapabilities,
      eventId: input.eventId,
    };
    this.assertAppMediaDownloadAuthority(lifecycle, input.mediaId, authority);
    return this.mediaDownloadResponse(lifecycle, input.mediaId, {
      appAuthority: authority,
    });
      });
  }

  private async downloadInternalAppMedia(
    request: Request,
    mediaId: string,
    eventId: string,
  ): Promise<Response> {
    const accountId = request.headers.get("x-unbound-account-id") ?? "";
    const accountGeneration = request.headers.get(
      "x-unbound-account-generation",
    ) ?? "";
    const gatewayId = request.headers.get("x-unbound-gateway-id") ?? "";
    const gatewayGeneration = request.headers.get(
      "x-unbound-gateway-generation",
    ) ?? "";
    const deviceId = request.headers.get("x-unbound-device-id") ?? "";
    const deviceGeneration = request.headers.get(
      "x-unbound-device-generation",
    ) ?? "";
    const revisionText = request.headers.get(
      "x-unbound-capability-revision",
    ) ?? "";
    const acceptedText = request.headers.get(
      "x-unbound-accepted-capabilities",
    );
    const expiresText = request.headers.get(
      "x-unbound-relay-internal-expires",
    ) ?? "";
    const proof = request.headers.get("x-unbound-relay-internal-proof") ?? "";
    if (
      request.headers.get("x-unbound-app-protocol") !== "rich" ||
      !/^\d+$/.test(revisionText) ||
      !/^\d{10}$/.test(expiresText) ||
      acceptedText === null
    ) {
      throw new Error("invalid_internal_proof");
    }
    const capabilityRevision = validateCapabilityRevision(
      Number(revisionText),
    );
    const acceptedCapabilities = validateAcceptedCapabilityIntersection(
      acceptedText === "" ? [] : acceptedText.split(","),
    );
    if (acceptedCapabilities.join(",") !== acceptedText) {
      throw new Error("invalid_internal_proof");
    }
    const expiresAt = Number(expiresText);
    const address = request.headers.get("x-unbound-app-protocol-version") === "3"
      ? {protocolVersion:3 as const,channelId:request.headers.get("x-unbound-channel-id") ?? "",conversationId:request.headers.get("x-unbound-conversation-id") ?? ""} : {};
    const access = {
      accountId,
      accountGeneration,
      gatewayId,
      gatewayGeneration,
    };
    const lifecycle = this.assertAccess(access);
    const path = urlPath(request.url);
    await this.requireInternalProof(this.richInternalProofIsValid(
      {
        ...access,
        deviceId,
        deviceGeneration,
        capabilityRevision,
        acceptedCapabilities,
        ...address,
        method: request.method,
        path,
        expiresAt,
      },
      proof,
    ));
    const authority: AppMediaDownloadAuthority = {
      deviceId,
      deviceGeneration,
      capabilityRevision,
      acceptedCapabilities,
      eventId,
      ...address,
    };
    this.assertPrivateMediaProfile({ ...access, ...authority });
    this.assertAppMediaDownloadAuthority(lifecycle, mediaId, authority);
    return this.mediaDownloadResponse(lifecycle, mediaId, {
      signal: request.signal,
      appAuthority: authority,
    });
  }

  async listDataKeyVersions(
    access: GatewayAccess,
  ): Promise<DataKeyVersionUsage[]> {
    return this.withOperationServing(async () => {
      this.assertAccess(access);
      this.purgeExpiredRows(Date.now());
      // This is an exact count for this gateway only. It is not evidence that a
      // key version is unused across the fleet, so it cannot authorize removal.
      const counts = new Map<number, number>();
      for (
        const [table, column, nullable] of [
      ["messages", "key_version", true],
      ["inbound_queue", "key_version", false],
      ["app_events", "key_version", false],
      ["app_prompts", "key_version", true],
      ["media_actions", "key_version", true],
      ["media_objects", "envelope_key_version", false],
    ] as const
      ) {
        const rows = this.ctx.storage.sql.exec<{
        key_version: number;
        row_count: number;
      }>(
        `SELECT ${column} AS key_version,COUNT(*) AS row_count FROM ${table}
         ${nullable ? `WHERE ${column} IS NOT NULL` : ""}
         GROUP BY ${column}`,
        ).toArray();
      for (const row of rows) {
        counts.set(
          row.key_version,
          (counts.get(row.key_version) ?? 0) + row.row_count,
        );
      }
      }
    const rows = [...counts.entries()].sort(([left], [right]) => left - right)
      .map(([keyVersion, rowCount]) => ({ keyVersion, rowCount }));
      await this.scheduleNextAlarm();
      return rows;
    });
  }

  async listDataKeyPurposeVersions(
    access: GatewayAccess,
  ): Promise<DataKeyPurposeUsage[]> {
    return this.withOperationServing(async () => {
      this.assertAccess(access);
      const totals = new Map<string, DataKeyPurposeUsage>();
      const add = (
        purpose: DataKeyPurposeUsage["purpose"],
        keyVersion: number,
        recordCount: number,
        byteCount: number,
      ): void => {
        if (recordCount <= 0) return;
        const key = `${purpose}:${keyVersion}`;
        const current = totals.get(key);
      totals.set(key, {
        purpose,
        keyVersion,
        recordCount: (current?.recordCount ?? 0) + recordCount,
        byteCount: (current?.byteCount ?? 0) + byteCount,
      });
      };
      for (
        const [table, column, nullable] of [
      ["messages", "key_version", true],
      ["inbound_queue", "key_version", false],
      ["app_events", "key_version", false],
      ["app_prompts", "key_version", true],
    ] as const
      ) {
        const rows = this.ctx.storage.sql.exec<{
        key_version: number;
        record_count: number;
        byte_count: number;
      }>(
        `SELECT ${column} AS key_version,COUNT(*) AS record_count,
                COALESCE(SUM(LENGTH(nonce)+LENGTH(ciphertext)),0) AS byte_count
           FROM ${table} ${nullable ? `WHERE ${column} IS NOT NULL` : ""}
          GROUP BY ${column}`,
        ).toArray();
      for (const row of rows) {
        add("content", row.key_version, row.record_count, row.byte_count);
      }
      }
    for (const row of this.ctx.storage.sql.exec<{
      key_version: number;
      record_count: number;
      byte_count: number;
    }>(
      `SELECT key_version,COUNT(*) AS record_count,
              COALESCE(SUM(LENGTH(nonce)+LENGTH(ciphertext)),0) AS byte_count
         FROM media_actions WHERE key_version IS NOT NULL GROUP BY key_version`,
    ).toArray()) {
      add("media_metadata", row.key_version, row.record_count, row.byte_count);
    }
    for (const row of this.ctx.storage.sql.exec<{
      key_version: number;
      record_count: number;
      byte_count: number;
    }>(
      `SELECT envelope_key_version AS key_version,COUNT(*) AS record_count,
              COALESCE(SUM(encoded_size),0) AS byte_count
         FROM media_objects GROUP BY envelope_key_version`,
    ).toArray()) {
      add("media_object", row.key_version, row.record_count, row.byte_count);
    }
      const fingerprintInventory = this.inspectFingerprintKeyUsage({
        kind: "gateway",
        accountId: access.accountId,
        accountGeneration: access.accountGeneration,
        gatewayId: access.gatewayId,
        gatewayGeneration: access.gatewayGeneration,
      });
      if (
        !fingerprintInventory.fingerprintKeysKnown ||
        fingerprintInventory.keyPurposes === null
      ) throw new Error("media_inventory_unknown");
      for (const group of fingerprintInventory.keyPurposes) {
        if (group.purpose === "media_upload") {
          add(
            "media_action_fingerprint",
            group.keyVersion,
            group.recordCount,
            group.byteCount,
          );
        }
      }
    const rows = [...totals.values()].sort((left, right) =>
      left.purpose.localeCompare(right.purpose) ||
      left.keyVersion - right.keyVersion
    );
      await this.scheduleNextAlarm();
      return rows;
    });
  }

  async revoke(access: GatewayAccess): Promise<{ revoked: true }> {
    this.assertAccess(access);
    if (!(await this.purge(access))) throw new Error("account_access_denied");
    return { revoked: true };
  }

  async purge(access: GatewayAccess): Promise<boolean> {
    return this.withOperationMaintenance(
      async () => {
        if (isOperationQuarantine(this.env)) {
          throw new Error(
            "operation_quarantined",
          );
        }
        if (!validGatewayAccess(access)) return false;
    if (this.tombstone !== null) {
      return this.purgeExact(access, null, null);
    }
        const lifecycle = this.meta();
    if (lifecycle !== null && !sameAccess(lifecycle, access)) return false;
        if (!this.ordinaryMediaAbsent()) return false;
    const fenced = await this.env.RELAY_ACCOUNT.getByName(access.accountId)
      .fenceOrdinaryGateway(access);
        if (!fenced || !this.ordinaryMediaAbsent()) return false;
        return this.purgeExact(access, null, null);
      },
      access,
      true,
    );
  }

  /** Read-only verdict on whether `purge` would refuse over retained media.
   * A deletion must be able to ask this BEFORE its first side effect, so this
   * takes no serving permit and no maintenance hold: it only reads local state
   * and never fences, tombstones, migrates or admits anything. It is advisory
   * — `purge` keeps every check, so media latched after this verdict is still
   * refused there. */
  ordinaryPurgePreflight(access: GatewayAccess): OrdinaryMediaVerdict {
    if (isOperationQuarantine(this.env)) {
      throw new Error("operation_quarantined");
    }
    if (!validGatewayAccess(access)) return "mismatch";
    // An erased gateway owes no media: `purge` answers from the tombstone.
    if (this.tombstone !== null) {
      return gatewayTombstoneMatches(this.tombstone, access)
        ? "clear"
        : "mismatch";
    }
    const lifecycle = this.meta();
    if (lifecycle !== null && !sameAccess(lifecycle, access)) return "mismatch";
    return this.ordinaryMediaAbsent() ? "clear" : "media_proof_required";
  }

  async purgeTerminal(
    input: GatewayAccess & TerminalGatewayCleanupInput,
  ): Promise<TerminalGatewayProof> {
    return this.withOperationMaintenance(
      async () => {
        if (isOperationQuarantine(this.env)) {
          throw new Error(
            "operation_quarantined",
          );
        }
    if (!validGatewayAccess(input) || !isUuidLike(input.operationId) ||
        !Number.isInteger(input.deadlineAt)) {
      throw new Error("invalid_terminal_gateway_cleanup");
    }
        assertTerminalDeadline(input.deadlineAt);
    if (this.tombstone !== null) {
      const outcome = gatewayTombstoneOutcome(
        this.tombstone,
        input,
        input.operationId,
      );
      if (outcome === "VERIFIED") await this.purgeExact(input, input.operationId, null);
      return gatewayTerminalProofFromTombstone(input, outcome, this.tombstone);
    }
        const lifecycle = this.meta();
    if (lifecycle === null) {
      const absence = this.erasedMetaMediaAbsence(input);
      if (absence === null) {
        return gatewayTerminalProof(input, "UNQUALIFIED", false, null);
      }
      const proof = gatewayTerminalProof(input, "VERIFIED", true, absence);
      const purged = await this.purgeExact(input, input.operationId, proof);
      return purged && this.tombstone !== null
        ? gatewayTerminalProofFromTombstone(input, "VERIFIED", this.tombstone)
        : gatewayTerminalProof(input, "MISMATCH", false, null);
    }
    if (!sameAccess(lifecycle, input)) {
      return gatewayTerminalProof(input, "MISMATCH", false, null);
    }
    // Heal a never-qualified ACTIVE gateway locally, before the proof is
    // prepared: without an epoch row `prepareTerminalMediaProof` answers null
    // and the account parks on `inventory_unqualified` forever. The adoption
    // deliberately never touches the account (see the helper).
    this.adoptTerminalMediaQualification(lifecycle, input.expectedMedia);
    const mediaAbsence = await this.prepareTerminalMediaProof(
      lifecycle,
      input.deadlineAt,
    );
        assertTerminalDeadline(input.deadlineAt);
    if (mediaAbsence === null) {
      return gatewayTerminalProof(input, "UNQUALIFIED", false, null);
    }
    const proof = gatewayTerminalProof(
      input,
      "VERIFIED",
      true,
      mediaAbsence,
    );
    const purged = await this.purgeExact(input, input.operationId, proof);
    if (!purged || this.tombstone === null) {
      return gatewayTerminalProof(input, "MISMATCH", false, null);
    }
    const outcome = gatewayTombstoneOutcome(
      this.tombstone,
      input,
      input.operationId,
    );
    return gatewayTerminalProofFromTombstone(input, outcome, this.tombstone);
      },
      input,
      false,
    );
  }

  private async purgeExact(
    access: GatewayAccess,
    operationId: string | null,
    terminalProof: TerminalGatewayProof | null,
  ): Promise<boolean> {
    if (this.tombstone !== null) {
      if (!gatewayTombstoneMatches(this.tombstone, access)) return false;
      await this.drainPurgeBudget();
      await this.settleAlarmReconciliation();
      return true;
    }
    const meta = this.meta();
    if (meta !== null && !sameAccess(meta, access)) return false;
    const tombstone: GatewayTombstone = {
      state: "TOMBSTONED",
      gatewayId: access.gatewayId,
      gatewayGeneration: access.gatewayGeneration,
      accountId: access.accountId,
      accountGeneration: access.accountGeneration,
      operationId,
      terminalProof,
    };
    this.closeAllSockets();
    const now = Date.now();
    // Terminal input may carry operation fields; the record identity is exactly four fields.
    const identity: AlarmIdentity = { accountId: access.accountId, accountGeneration: access.accountGeneration,
      gatewayId: access.gatewayId, gatewayGeneration: access.gatewayGeneration };
    this.commitAlarmMutation(() => {
      const raw = this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY);
      const prior = raw === undefined ? createAlarmEvidence(identity, now, false) : readAlarmEvidence(raw, identity);
      if (prior === null) throw new Error("alarm_evidence_invalid");
      this.putAlarmEvidence(projectAlarmEvidence(prior, emptyAlarmPlan(), now, true));
      if (this.schemaReady) {
        const current = this.meta();
        if (current !== null && !sameAccess(current, access)) {
          throw new Error("account_access_denied");
        }
        if (terminalProof !== null) {
          this.mutateSql("DELETE FROM media_admission_epochs");
        }
        for (const device of this.ctx.storage.sql.exec<{ device_id: string }>("SELECT device_id FROM devices")) {
          this.ctx.storage.kv.delete("retention-read-page:v1:" + device.device_id);
        }
        for (const table of GATEWAY_PAYLOAD_TABLES) {
          this.mutateSql(`DELETE FROM ${table}`);
        }
        this.cleanup().clearPressure();
        this.conversations().purgeMetadata();
        this.titleUserSamples.clear();
      } else {
        // A deletion wake needs only its exact-generation fence. Creating the
        // payload schema here would make an absent gateway look initialized.
        this.ctx.storage.sql.exec(`CREATE TABLE gateway_tombstones (
          singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
          gateway_id TEXT NOT NULL,
          gateway_generation TEXT NOT NULL,
          account_id TEXT,
          account_generation TEXT,
          operation_id TEXT,
          terminal_proof_json TEXT,
          tombstoned_at INTEGER NOT NULL
        )`);
      }
      this.mutateSql(
        `INSERT INTO gateway_tombstones
         (singleton, gateway_id, gateway_generation, account_id,
          account_generation, operation_id, terminal_proof_json, tombstoned_at)
         VALUES (1, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(singleton) DO UPDATE SET
           gateway_id = excluded.gateway_id,
           gateway_generation = excluded.gateway_generation,
           account_id = excluded.account_id,
           account_generation = excluded.account_generation,
           operation_id = excluded.operation_id,
           terminal_proof_json = excluded.terminal_proof_json,
           tombstoned_at = excluded.tombstoned_at`,
        access.gatewayId,
        access.gatewayGeneration,
        access.accountId,
        access.accountGeneration,
        operationId,
        terminalProof === null ? null : JSON.stringify(terminalProof),
        now,
      );
    });
    this.erased = true;
    this.tombstone = tombstone;
    this.serverAlerts().clear();
    await this.drainPurgeBudget();
    // The committed tombstone is the purge result. Physical deletion is
    // reconciled now and retried by recovery when it cannot settle yet.
    await this.settleAlarmReconciliation();
    return true;
  }

  private gatewayPayloadAbsent(): boolean {
    if (!this.conversations().metadataAbsent()) return false;
    for (const table of GATEWAY_PAYLOAD_TABLES) {
      if (!tableExists(this.ctx.storage.sql, table)) continue;
      const count = this.ctx.storage.sql
        .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
        .one().count;
      if (count !== 0) return false;
    }
    return true;
  }

  private ordinaryMediaAbsent(): boolean {
    // The account's known inventory and sticky latch supply provenance. Local
    // absence alone is never authority. Check every kind of retained media debt.
    for (
      const table of ["media_admission_epochs", "media_objects",
      "media_object_writes", "media_links", "media_actions"]
    ) {
      if (!tableExists(this.ctx.storage.sql, table)) {
        if (this.schemaReady) return false;
        continue;
      }
      if (
        this.ctx.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM ${table}`,
        ).one().count !== 0
      ) return false;
    }
    return true;
  }

  /** The settled publishing write that can supply a missing `r2_etag`, or null.
   * Pure: shared by the proof's fencing loop and its read-only precheck. */
  private settledMediaEtag(
    object: MediaObjectRow,
    qualificationId: string,
  ): string | null {
    const settled = this.ctx.storage.sql.exec<{ result_etag: string | null }>(
      `SELECT result_etag FROM media_object_writes
       WHERE media_id=? AND r2_key=? AND object_revision=?
         AND qualification_id=? AND state='SETTLED'
         AND writer_may_exist=0 AND result_etag IS NOT NULL
         AND (write_kind IN ('INITIAL_MARKER','PAYLOAD','ROTATION_PAYLOAD')
           OR (write_kind='TERMINAL_MARKER'
             AND condition_etag IS NOT NULL))
       ORDER BY CASE write_kind
         WHEN 'PAYLOAD' THEN 0 WHEN 'ROTATION_PAYLOAD' THEN 0 ELSE 1 END,
         created_at DESC LIMIT 1`,
      object.media_id,
      object.r2_key,
      object.revision,
      qualificationId,
    ).toArray()[0];
    return settled?.result_etag ?? null;
  }

  /** Whether any writer may still exist for this media id. Pure. */
  private mediaWriterMayExist(mediaId: string): boolean {
    return this.ctx.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE media_id=? AND writer_may_exist=1`,
      mediaId,
    ).one().count !== 0;
  }

  /** Every refusal of `prepareTerminalMediaProof` that is decidable without
   * performing the fencing that proof performs. `prepareTerminalMediaProof`
   * calls this before its first mutation and the read-only resolvability probe
   * calls the same method, so the two cannot drift.
   *
   * Every existing chain is checked through the same pure validator as the
   * final proof, including the prospective conditional terminal marker. R2
   * fencing failure remains a retryable outcome; preflight never claims that
   * an object was physically erased. */
  private terminalMediaProofPrecheck(
    lifecycle: MetaRow,
    epoch: { epoch_id: string; qualification_id: string; admitted: number },
  ): TerminalMediaAbsenceProof | "unresolvable" | "admitted" {
    const mediaRows = this.ctx.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_objects",
    ).one().count;
    const writeRows = this.ctx.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_object_writes",
    ).one().count;
    if (this.hasOrphanMediaWrite()) return "unresolvable";
    if (epoch.admitted === 0) {
      return mediaRows === 0 && writeRows === 0
        ? {
            type: "never_admitted",
            mediaAdmissionEpoch: epoch.epoch_id,
            qualificationId: epoch.qualification_id,
          }
        : "unresolvable";
    }
    if (epoch.admitted !== 1) return "unresolvable";
    const unknown = this.ctx.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE (write_kind IN ('PAYLOAD','ROTATION_PAYLOAD')
           AND writer_may_exist=1
           AND state IN ('PREPARED','IN_PROGRESS','WRITE_UNKNOWN'))
          OR (write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER','HEAD','DELETE')
           AND state IN ('IN_PROGRESS','WRITE_UNKNOWN'))`,
    ).one().count;
    if (unknown !== 0) return "unresolvable";
    // The fencing loop's own refusal, evaluated for every object up front. The
    // predicate is per-object, so fencing one object cannot change it for
    // another: deciding it here is exactly as accurate as deciding it in-loop,
    // and it is decided before anything is erased.
    const objects = this.ctx.storage.sql.exec<MediaObjectRow>(
      "SELECT * FROM media_objects WHERE state!='FENCED' ORDER BY created_at",
    ).toArray();
    for (const object of objects) {
      if (object.r2_etag !== null) continue;
      if (this.settledMediaEtag(object, epoch.qualification_id) === null &&
          this.mediaWriterMayExist(object.media_id)) return "unresolvable";
    }
    // The permanent half of the chain loop's refusal: a write chain whose
    // media object row is gone can never be judged, fenced or not.
    const chains = this.ctx.storage.sql.exec<{ media_id: string }>(
      `SELECT DISTINCT media_id FROM (
         SELECT media_id FROM media_objects
         UNION SELECT media_id FROM media_object_writes)`,
    ).toArray();
    for (const chain of chains) {
      if (this.mediaObject(chain.media_id) === null) return "unresolvable";
    }
    const keys = this.ctx.storage.sql.exec<{ media_id: string; r2_key: string }>(
      `SELECT media_id,r2_key FROM media_objects
       UNION SELECT media_id,r2_key FROM media_object_writes`,
    ).toArray();
    for (const chain of keys) {
      if (!this.terminalMediaChainResolvable(lifecycle, chain.media_id, chain.r2_key,
        epoch.qualification_id)) return "unresolvable";
    }
    return "admitted";
  }

  /** Validate every chain before erasing the first object. Old physical keys
   * and already-fenced objects must already prove settlement. For a live key,
   * validate the exact future chain after the existing conditional fence, with
   * an opaque result etag rather than inventing an observed R2 result. */
  private terminalMediaChainResolvable(
    lifecycle: MetaRow,
    mediaId: string,
    r2Key: string,
    qualification: string,
  ): boolean {
    const object = this.mediaObject(mediaId);
    if (object === null) return false;
    if (this.mediaChainCanBeForgotten(mediaId, r2Key)) return true;
    if (object.state === "FENCED" || object.r2_key !== r2Key) {
      return this.settledMediaChain(lifecycle, mediaId, r2Key) !== null;
    }
    const action = this.mediaAction(object.media_action_id);
    if (action === null || action.media_id !== mediaId) {
      return false;
    }
    const etag = object.r2_etag ?? this.settledMediaEtag(object, qualification);
    if (etag === null) return false;
    const rows = this.ctx.storage.sql.exec<MediaWriteRow>(
      "SELECT * FROM media_object_writes WHERE media_id=? AND r2_key=? ORDER BY created_at,write_id",
      mediaId, r2Key,
    ).toArray();
    const terminals = rows.filter((row) => row.write_kind === "TERMINAL_MARKER");
    if (terminals.length > 1) return false;
    const prior = terminals[0];
    if (prior !== undefined && (prior.qualification_id !== qualification ||
        prior.lifecycle_revision !== lifecycle.revision ||
        prior.condition_etag !== etag || prior.object_revision !== object.revision ||
        prior.writer_may_exist !== 0 ||
        (prior.state !== "PREPARED" && prior.state !== "SETTLED"))) return false;
    const now = Date.now();
    const terminal: MediaWriteRow = prior?.state === "SETTLED" ? prior : {
      write_id: prior?.write_id ?? "prospective-terminal-marker",
      media_id: mediaId,
      r2_key: r2Key,
      write_kind: "TERMINAL_MARKER",
      state: "SETTLED",
      condition_etag: etag,
      result_etag: "prospective-terminal-result",
      result_size: 24,
      writer_may_exist: 0,
      qualification_id: qualification,
      lifecycle_revision: lifecycle.revision,
      object_revision: object.revision,
      created_at: prior?.created_at ?? now,
      settled_at: Math.max(now, prior?.created_at ?? now),
    };
    const prospectiveObject: MediaObjectRow = {
      ...object, state: "FENCED", r2_etag: terminal.result_etag,
      revision: object.revision + 1,
    };
    const prospectiveRows = rows.filter((row) => row !== prior);
    prospectiveRows.push(terminal);
    return this.validateSettledMediaChain(lifecycle, prospectiveObject, r2Key,
      qualification, prospectiveRows) !== null;
  }

  /** The terminal gateway proof this object actually committed, read straight
   * from its tombstone, or null when it is not tombstoned for this access.
   *
   * Exists so the ACCOUNT can check a proof it is asked to record against the
   * gateway's own committed evidence instead of trusting its shape. Read-only
   * by construction: no maintenance hold, no permit, no writes, and — this is
   * what makes it safe to call from inside the account DO while a worker is
   * awaiting that account — no call back into any other object.
   *
   * It deliberately does NOT re-run `purgeTerminal`: that would take a
   * maintenance hold and, on a non-tombstoned gateway, start erasing. */
  readTerminalGatewayProof(
    input: GatewayAccess,
  ): TerminalGatewayProof | null {
    if (isOperationQuarantine(this.env)) {
      throw new Error("operation_quarantined");
    }
    if (!validGatewayAccess(input)) return null;
    const tombstone = this.tombstone;
    if (tombstone === null || !gatewayTombstoneMatches(tombstone, input)) {
      return null;
    }
    return tombstone.terminalProof;
  }

  /** Read-only verdict on whether `purgeTerminal` could ever produce a media
   * absence proof for this gateway. A single-gateway revoke asks this BEFORE
   * `purgeTerminal`, because `prepareTerminalMediaProof` erases as it walks and
   * may still refuse afterwards — acceptable for an account that is already
   * terminal, not for an agent the user still owns.
   *
   * Takes no serving permit and no maintenance hold and mutates nothing, like
   * `ordinaryPurgePreflight`. It answers `true` whenever the refusal is not
   * decidable here, so a `false` is always a real, permanent refusal. */
  terminalMediaProofResolvable(
    input: GatewayAccess & { expectedMedia?: TerminalMediaExpectation | null },
  ): boolean {
    if (isOperationQuarantine(this.env)) {
      throw new Error("operation_quarantined");
    }
    // An identity that does not match answers MISMATCH (503), not a refusal.
    if (!validGatewayAccess(input)) return true;
    if (this.tombstone !== null) return true;
    const lifecycle = this.meta();
    if (lifecycle === null) {
      // The erased-meta branch of `purgeTerminal`, through the same helper so
      // the two verdicts cannot drift. It mutates nothing (the epoch it would
      // mint for a never-initialised object is not written anywhere).
      return this.erasedMetaMediaAbsence(input) !== null;
    }
    if (!sameAccess(lifecycle, input)) return true;
    if (!tableExists(this.ctx.storage.sql, "media_admission_epochs") ||
        this.mediaQualification(lifecycle) === null) {
      // No local qualification: `purgeTerminal` would adopt the account's
      // expectation first. Mirror that decision without writing anything.
      return this.wouldAdoptTerminalMediaQualification(
        lifecycle,
        input.expectedMedia,
      );
    }
    const epoch = this.ctx.storage.sql.exec<{
      account_id: string;
      account_generation: string;
      gateway_id: string;
      gateway_generation: string;
      epoch_id: string;
      qualification_id: string;
      admitted: number;
    }>("SELECT * FROM media_admission_epochs WHERE singleton=1").toArray()[0];
    if (epoch === undefined || epoch.account_id !== lifecycle.account_id ||
        epoch.account_generation !== lifecycle.account_generation ||
        epoch.gateway_id !== lifecycle.gateway_id ||
        epoch.gateway_generation !== lifecycle.gateway_generation ||
        !isUuidLike(epoch.epoch_id) ||
        !/^[A-Za-z0-9._:-]{1,200}$/.test(epoch.qualification_id)) return false;
    return this.terminalMediaProofPrecheck(lifecycle, epoch) !== "unresolvable";
  }

  /** The media absence a gateway with NO meta row can prove, or null when it
   * can prove none. Two disjoint cases, both read-only, so the purge and the
   * read-only resolvability probe share one authority:
   *   - an erased ledger that still carries its qualification epoch: absence
   *     is proved from that epoch and an empty media ledger;
   *   - an object that never held a lifecycle at all.
   *     The account believes the gateway is activated but nothing was ever
   *     written here, so there is positively nothing to erase. Answering
   *     UNQUALIFIED there parks account deletion on `inventory_unqualified`
   *     for ever, with no state anywhere that could ever clear it. */
  private erasedMetaMediaAbsence(
    input: GatewayAccess & { expectedMedia?: TerminalMediaExpectation | null },
  ): TerminalMediaAbsenceProof | null {
    const qualification = this.readMediaQualification(input);
    if (qualification === null) {
      return this.neverInitialisedMediaAbsence(input.expectedMedia);
    }
    return !this.hasOrphanMediaWrite() &&
        this.ctx.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_objects",
        ).one().count === 0 &&
        this.ctx.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_object_writes",
        ).one().count === 0
      ? {
          type: "never_admitted",
          mediaAdmissionEpoch: qualification.mediaAdmissionEpoch,
          qualificationId: qualification.qualificationId,
        }
      : null;
  }

  /** The absence proof of an object that never held a gateway, or null.
   * Refuses on the same grounds as `adoptTerminalMediaQualification`: a caller
   * that attests nothing (`undefined`) gets no proof, and a latch naming
   * another deployment authority is never claimed. */
  private neverInitialisedMediaAbsence(
    expectedMedia: TerminalMediaExpectation | null | undefined,
  ): TerminalMediaAbsenceProof | null {
    if (expectedMedia === undefined) return null;
    const qualificationId = mediaQualificationId(this.env);
    if (qualificationId === null) return null;
    if (expectedMedia !== null &&
        expectedMedia.qualificationId !== qualificationId) return null;
    const mediaAdmissionEpoch = expectedMedia?.mediaAdmissionEpoch ??
      crypto.randomUUID();
    if (!isUuidLike(mediaAdmissionEpoch)) return null;
    return this.neverInitialisedGateway()
      ? { type: "never_admitted", mediaAdmissionEpoch, qualificationId }
      : null;
  }

  /** Positive proof that no gateway lifecycle has ever existed in this object:
   * no alarm record was ever written (the meta insert that activates a gateway
   * is its first writer), every payload table is empty, no qualification epoch
   * was ever minted, and the push-failure coverage row is still exactly the
   * one `migrate()` seeds for a database it created from nothing.
   *
   * An object that LOST its meta row but still holds content rows fails the
   * emptiness clauses and stays UNQUALIFIED — that is a real inconsistency and
   * must never be answered with "there was nothing to erase". */
  private neverInitialisedGateway(): boolean {
    if (this.tombstone !== null || this.erased) return false;
    const sql = this.ctx.storage.sql;
    if (this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY) !== undefined) return false;
    for (
      const table of [...GATEWAY_PAYLOAD_TABLES, "media_admission_epochs",
        "gateway_tombstones"]
    ) {
      if (!tableExists(sql, table)) continue;
      if (table === "push_failure_coverage") {
        const seeded = sql.exec<{
          history_complete: number;
          qualified_at: number | null;
          qualification_ref_sha256: string | null;
        }>(`SELECT history_complete, qualified_at, qualification_ref_sha256
            FROM push_failure_coverage`).toArray();
        if (seeded.length !== 1 || seeded[0]!.history_complete !== 1 ||
            seeded[0]!.qualified_at === null ||
            seeded[0]!.qualification_ref_sha256 !==
              PUSH_FAILURE_CREATION_QUALIFICATION_REF) return false;
        continue;
      }
      if (sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM ${table}`,
      ).one().count !== 0) return false;
    }
    return true;
  }

  /** The adoption decision of `adoptTerminalMediaQualification`, without its
   * write. Kept next to it: both must refuse on exactly the same grounds. */
  private wouldAdoptTerminalMediaQualification(
    lifecycle: MetaRow,
    expectedMedia: TerminalMediaExpectation | null | undefined,
  ): boolean {
    if (expectedMedia === undefined) return false;
    if (!mediaSelfServeAdmissionEnabled(this.env)) return false;
    const qualificationId = mediaQualificationId(this.env);
    if (expectedMedia !== null &&
        expectedMedia.qualificationId !== qualificationId) return false;
    if (!mediaEnvironmentAvailable(this.env) || qualificationId === null ||
        inventoryBaselineId(this.env) === null) return false;
    if (this.tombstone !== null || this.erased) return false;
    if (lifecycle.state !== "ACTIVE" || !this.schemaReady) return false;
    return this.ordinaryMediaAbsent() && !this.hasOrphanMediaWrite();
  }

  private async prepareTerminalMediaProof(
    lifecycle: MetaRow,
    deadlineAt: number,
  ): Promise<TerminalMediaAbsenceProof | null> {
    if (!tableExists(this.ctx.storage.sql, "media_admission_epochs") ||
        this.mediaQualification(lifecycle) === null) {
      return null;
    }
    const epoch = this.ctx.storage.sql.exec<{
      account_id: string;
      account_generation: string;
      gateway_id: string;
      gateway_generation: string;
      epoch_id: string;
      qualification_id: string;
      admitted: number;
    }>("SELECT * FROM media_admission_epochs WHERE singleton=1").toArray()[0];
    if (epoch === undefined || epoch.account_id !== lifecycle.account_id ||
        epoch.account_generation !== lifecycle.account_generation ||
        epoch.gateway_id !== lifecycle.gateway_id ||
        epoch.gateway_generation !== lifecycle.gateway_generation ||
        !isUuidLike(epoch.epoch_id) ||
        !/^[A-Za-z0-9._:-]{1,200}$/.test(epoch.qualification_id)) {
      return null;
    }
    // Every refusal this proof can decide WITHOUT fencing anything is decided
    // here, before the first mutation below (FIX 3): a single-gateway revoke
    // must be able to answer 409 with the agent's media untouched.
    const precheck = this.terminalMediaProofPrecheck(lifecycle, epoch);
    if (precheck === "unresolvable") return null;
    if (precheck !== "admitted") return precheck;

    const objects = this.ctx.storage.sql.exec<MediaObjectRow>(
      "SELECT * FROM media_objects WHERE state!='FENCED' ORDER BY created_at",
    ).toArray();
    for (const object of objects) {
      assertTerminalDeadline(deadlineAt);
      if (object.r2_etag === null) {
        const settledEtag = this.settledMediaEtag(
          object,
          epoch.qualification_id,
        );
        if (settledEtag === null) {
          // Same predicate the precheck already evaluated; kept as the
          // in-place guard so the loop is safe on its own terms.
          if (this.mediaWriterMayExist(object.media_id)) return null;
          this.commitAlarmMutation(() => {
            this.mutateSql(
              `UPDATE media_object_writes SET state='CONDITION_FAILED',settled_at=?
               WHERE media_id=? AND state='PREPARED' AND writer_may_exist=0`,
              Date.now(),
              object.media_id,
            );
            this.mutateSql(
              `UPDATE media_objects SET state='FENCED',revision=revision+1
               WHERE media_id=? AND r2_etag IS NULL`,
              object.media_id,
            );
            this.mutateSql(
              "DELETE FROM media_links WHERE media_id=?",
              object.media_id,
            );
            this.markMediaAction(object.media_action_id, "cancelled");
          });
          continue;
        }
        this.mutateSql(
          "UPDATE media_objects SET r2_etag=? WHERE media_id=? AND r2_etag IS NULL",
          settledEtag,
          object.media_id,
        );
      }
      if (!(await this.fenceMediaObject(
        lifecycle,
        object.media_id,
        object.media_action_id,
        "cancelled",
        true,
      ))) return null;
    }
    assertTerminalDeadline(deadlineAt);
    const chains = this.ctx.storage.sql.exec<{ media_id: string; r2_key: string }>(
      `SELECT media_id,r2_key FROM media_objects
       UNION SELECT media_id,r2_key FROM media_object_writes`,
    ).toArray();
    let retainedMarkerCount = 0;
    for (const chain of chains) {
      const object = this.mediaObject(chain.media_id);
      if (
        object === null ||
        (object.state !== "FENCED" && object.r2_key === chain.r2_key)
      ) {
        return null;
      }
      if (this.mediaChainCanBeForgotten(chain.media_id, chain.r2_key)) continue;
      const proof = this.settledMediaChain(lifecycle, chain.media_id, chain.r2_key);
      if (proof === null) return null;
      if (proof.deletion?.state !== "SETTLED") retainedMarkerCount++;
    }
    return {
      type: "qualified_inventory",
      mediaAdmissionEpoch: epoch.epoch_id,
      qualificationId: epoch.qualification_id,
      payloadObjectCount: 0,
      unresolvedWriterCount: 0,
      unresolvedControlCount: 0,
      retainedMarkerCount,
      matchedMarkerCount: retainedMarkerCount,
    };
  }

  async fetchGuestBoot(request: Request, admission: VerifiedBootAdmission): Promise<Response> {
    return this.fetch(request, admission);
  }

  async fetch(request: Request, admission?: VerifiedBootAdmission): Promise<Response> {
    if (new URL(request.url).pathname === "/e2e/v7/add-auto/ticket/read") return this.addAutoPublic(request);
    if (new URL(request.url).pathname.startsWith("/e2e/v7/add-auto/")) {
      if (this.getBindingMode() !== "e2e_v1") return Response.json({ error: "unavailable" }, { status: 404, headers: { "cache-control": "no-store" } });
      return this.mailbox().fetch(request);
    }
    if (new URL(request.url).pathname.startsWith("/e2e/v6/add-code/")) {
      if (this.getBindingMode() !== "e2e_v1") {
        console.log(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "MailboxError", errorCode: "unavailable" }));
        return Response.json({ error: "unavailable" }, { status: 404, headers: { "cache-control": "no-store" } });
      }
      return this.mailbox().fetch(request);
    }
    const witnessRoute = /^\/e2e\/v1\/witness\/(gw-[A-Za-z0-9_-]{1,80})$/.exec(new URL(request.url).pathname);
    if (witnessRoute) return this.witness().fetch(request, witnessRoute[1]!);
    if (this.getBindingMode() === "e2e_v1") {
      if (new URL(request.url).pathname.startsWith("/e2e/v1")) return this.mailbox().fetch(request, admission);
      return Response.json({ error: "downgrade_refused" }, { status: 409 });
    }
    if (new URL(request.url).pathname.startsWith("/e2e/v1")) {
      if (new URL(request.url).pathname === "/e2e/v1" && request.method === "POST") {
        if (!this.freshBootMailbox()) {
          console.log(JSON.stringify({ code: "boot_pairing_admission_failed", errorType: "MailboxError", errorCode: "downgrade_refused" }));
          return Response.json({ error: "downgrade_refused" }, { status: 409 });
        }
        return this.mailbox().fetch(request, admission);
      }
      return Response.json({ error: "downgrade_refused" }, { status: 409 });
    }
    return withSqlBudget("fetch", () => this.fetchWithBudget(request));
  }

  private freshBootMailbox(): boolean {
    return this.getBindingMode() !== "e2e_v1" &&
      !tableExists(this.ctx.storage.sql, "gateway_meta") && !this.erased && !this.tombstone;
  }

  private async admitBootMailbox(binding: string, account: string | undefined, grant: ServiceGrant | null, principal?: DevicePrincipal): Promise<void> {
    const owner = { binding, ...principal ? { principal } : { account } };
    if (this.getBindingMode() === "e2e_v1") { this.recordBootAllocation(owner); return; }
    const started = Date.now();
    console.log(JSON.stringify({ code: "boot_pairing_admission_started" }));
    try {
      if (!this.freshBootMailbox()) throw new MailboxError("downgrade_refused", 409);
      this.cloudBudgetValue ??= new CloudBudget(this.ctx.storage.kv, this.env, binding, principal ? `device:${principal.key}` : account!, () => this.cloudStoredBytes());
      await this.cloudPlan().admit(grant, () => this.cloudBudgetValue!.reserve(0));
      if (!await this.env.GATEWAY_DIRECTORY.getByName(binding).pinMailboxMode(binding)) {
        throw new MailboxError("downgrade_refused", 409);
      }
      if (!this.freshBootMailbox()) throw new MailboxError("downgrade_refused", 409);
      // Both pins are permanent, as in trusted provisioning. If interrupted
      // before the reservation write, a signed reserve retry can finish it.
      this.ctx.storage.transactionSync(() => {
        this.recordBootAllocation(owner);
        this.ctx.storage.kv.put("gateway-binding-mode:v1", "e2e_v1");
      });
      console.log(JSON.stringify({ code: "boot_pairing_admission_ok", elapsedMs: Date.now() - started }));
    } catch (error) {
      const errorCode = error instanceof MailboxError || error instanceof CloudPlanError ? error.code : "temporarily_unavailable";
      console.log(JSON.stringify({ code: "boot_pairing_admission_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode, elapsedMs: Date.now() - started }));
      if (error instanceof MailboxError || error instanceof CloudPlanError) throw error;
      throw new MailboxError("temporarily_unavailable", 503);
    }
  }

  private async fetchWithBudget(request: Request): Promise<Response> {
    return this.withOperationServing(async () => {
    const url = new URL(request.url);
    const internalDownload =
      /^\/v1\/media-internal\/([0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})\/([0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/i
        .exec(url.pathname);
    if (
      internalDownload !== null &&
      request.method === "GET" &&
      url.search === ""
    ) {
      try {
        return await this.downloadInternalAppMedia(
          request,
          internalDownload[1] ?? "",
          internalDownload[2] ?? "",
        );
      } catch (error) {
        return mediaErrorResponse(error);
      }
    }
    if (url.pathname.startsWith("/v1/media-internal/")) {
      return mediaJsonError("media_not_found", 404);
    }
    const stockUpload = url.pathname === "/relay/media";
    const stockDownload = /^\/relay\/media\/([^/]+)$/.exec(url.pathname);
    const websocket = request.headers.get("upgrade")?.toLowerCase() === "websocket";
    if (!websocket && !stockUpload && stockDownload === null) {
      return Response.json({ error: "not_found" }, { status: 404 });
    }
    if (websocket && url.pathname === "/v1/live-internal") {
      return this.acceptAppSocket(request);
    }
    if (websocket && url.pathname !== "/relay") {
      return Response.json({ error: "not_found" }, { status: 404 });
    }
    this.purgeExpiredRows(Date.now());
    const authorization = request.headers.get("authorization");
    const token = authorization?.match(/^Bearer ([^\s]+)$/)?.[1];
    const parsed = token === undefined ? null : parseGatewayToken(token);
    const meta = this.meta();
    const accountGeneration = request.headers.get(
      "x-unbound-account-generation",
    );
    const gatewayGeneration = request.headers.get(
      "x-unbound-gateway-generation",
    );
    let authenticated = false;
    if (
      parsed !== null &&
      meta !== null &&
      meta.state === "ACTIVE" &&
      accountGeneration === meta.account_generation &&
      gatewayGeneration === meta.gateway_generation
    ) {
      authenticated = await this.hermesTokenIsValid(meta, parsed);
    }
    if (!authenticated || meta === null) return unauthorizedHermes();
    if (stockUpload) {
      if (request.method !== "POST") {
        return mediaJsonError("method_not_allowed", 405, { allow: "POST" });
      }
      try {
        const result = await this.uploadStockMedia({
          accountId: meta.account_id,
          accountGeneration: meta.account_generation,
          gatewayId: meta.gateway_id,
          gatewayGeneration: meta.gateway_generation,
          media: parseStockMediaHeaders(request.headers),
          body: request.body,
        });
        return Response.json(result, {
          status: 201,
          headers: { "cache-control": "no-store" },
        });
      } catch (error) {
        return stockUploadErrorResponse(error);
      }
    }
    if (stockDownload !== null) {
      if (request.method !== "GET") {
        return mediaJsonError("method_not_allowed", 405, { allow: "GET" });
      }
      try {
        if (!mediaEnvironmentAvailable(this.env)) {
          throw new Error("media_unavailable");
        }
        const lifecycle = this.assertAccess({
          accountId: meta.account_id,
          accountGeneration: meta.account_generation,
          gatewayId: meta.gateway_id,
          gatewayGeneration: meta.gateway_generation,
        });
        if (request.headers.has("range")) {
          throw new Error("range_not_supported");
        }
        const mediaId = stockDownload[1] ?? "";
        if (!isOpaqueUuid(mediaId)) throw new Error("media_not_found");
        const downloadCurrent = await this.admitStockMediaDownload(lifecycle, mediaId);
        return await this.mediaDownloadResponse(lifecycle, mediaId, {
          signal: request.signal, custodyCurrent: downloadCurrent,
        });
      } catch (error) {
        return mediaErrorResponse(error);
      }
    }
    return this.acceptHermesSocket(meta);
      });
  }

  async webSocketMessage(socket: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if ((socket.deserializeAttachment() as { role?: string })?.role === "auto-ticket") { await this.autoTickets().message(socket, message, this.ctx.storage.kv.get<string>("add-code-origin")!, autoEnabled(this.env)); return; }
    if (this.getBindingMode() === "e2e_v1") {
      await this.mailbox().message(socket, message);
      if (this.serverAlerts().nextAlarm() !== null && this.serverAlertConnected()) this.serverAlerts().connection(true);
      return;
    }
    return withSqlBudget("webSocketMessage", () => this.webSocketMessageWithBudget(socket, message));
  }

  private async webSocketMessageWithBudget(
    socket: WebSocket,
    message: string | ArrayBuffer,
  ): Promise<void> {
    return this.withOperationServing(async () => {
    const initialAttachment = socket.deserializeAttachment() as
      | SocketAttachment
      | null;
    if (
      initialAttachment === null ||
      !this.attachmentIsActive(initialAttachment)
    ) {
      socket.close(4401, "unauthorized");
      return;
    }
    if (initialAttachment.role === "app") {
      this.touchDevice(this.assertActiveDevice(initialAttachment.deviceId!));
      this.rejectAppFrame(socket, message);
      return;
    }
    if (initialAttachment.authenticated !== true) return;
    const connectionNonce = initialAttachment.connectionNonce;
    const byteLength = frameByteLength(message);
    if (byteLength > MAX_FRAME_BYTES) {
      const allowed = this.consumeHermesFrameRate();
      socket.close(
        allowed ? 1009 : 4429,
        allowed ? "frame_too_large" : "rate_limited",
      );
      return;
    }
    let text: string;
    try {
      text = typeof message === "string"
        ? message
        : new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(
            message,
          );
    } catch (error) {
      void error;
      const allowed = this.consumeHermesFrameRate();
      socket.close(
        allowed ? 1007 : 4429,
        allowed ? "invalid_frame" : "rate_limited",
      );
      return;
    }
    const lines = text.split("\n").filter((line) => line.trim().length > 0);
    if (lines.length === 0) {
      if (!this.consumeHermesFrameRate()) socket.close(4429, "rate_limited");
      return;
    }
    // A mixed frame can run housekeeping before its outbound line. Reserve
    // admission's share before processing any line, not just inside the send.
    if (lines.some(line => {
      try {
        const frame: unknown = JSON.parse(line);
        return frame !== null && typeof frame === "object" && Reflect.get(frame, "type") === "outbound" && !isCosmeticHermesFrame(frame);
      } catch (error) {
        // The normal frame path below reports malformed input.
        void error;
        return false;
      }
    })) reserveCleanupForWrite();
    for (const line of lines) {
      const attachment = this.currentHermesConnection(
        socket,
        connectionNonce,
      );
      if (attachment === null) {
        socket.close(4401, "unauthorized");
        return;
      }
      // Parse before admission so a cosmetic frame is charged to its own
      // window. Unparseable lines still spend the real-frame budget.
      let frame: unknown;
      let parsed = false;
      try {
        frame = JSON.parse(line);
        parsed = true;
        sqlBudgetFrame(frame);
      } catch (error) {
        void error;
      }
      // Retained sends admit their target before unrelated expiry can spend
      // the socket request's shared 200-row cleanup allowance.
      const retainedWrite = parsed && frame !== null && typeof frame === "object"
        && Reflect.get(frame, "type") === "outbound" && !isCosmeticHermesFrame(frame);
      if (!retainedWrite) this.purgeExpiredRowsThrottled(Date.now());
      const typing = parsed && isCosmeticHermesFrame(frame);
      if (typing) {
        if (!this.consumeHermesCosmeticFrameRate()) {
          this.typingObservability.refuse("budget");
          // Drop only this indicator; the socket and real budget are untouched.
          this.rejectCosmeticHermesFrame(socket, attachment, frame);
          continue;
        }
      } else if (!this.consumeHermesFrameRate()) {
        socket.close(4429, "rate_limited");
        return;
      }
      if (!parsed) continue;
      const typingRecorded = this.typingObservability.recorded;
      try {
        if (retainedWrite) await this.cloudBudget().run(Math.min(MAX_FRAME_BYTES, byteLength) * 8 + 65536, () => this.handleHermesFrame(socket, attachment, frame));
        else await this.handleHermesFrame(socket, attachment, frame);
        // Frames dropped before reaching handleTyping record no outcome there.
        if (typing && this.typingObservability.recorded === typingRecorded) {
          this.typingObservability.refuse(
            attachment.ready === true ? "malformed" : "not_ready",
          );
        }
      } catch (error) {
        if (typing && this.typingObservability.recorded === typingRecorded) {
          this.typingObservability.refuse(typingRefusalForError(error));
        }
        const current = this.currentHermesConnection(socket, connectionNonce);
        socket.close(
          current === null ? 4401 : 1011,
          current === null
            ? "unauthorized"
            : "temporarily_unavailable",
        );
        return;
      }
    }
      });
  }

  async webSocketClose(
    socket: WebSocket,
    code: number,
    reason: string,
    wasClean: boolean,
  ): Promise<void> {
    if ((socket.deserializeAttachment() as { role?: string })?.role === "auto-ticket") { this.autoTickets().closed(socket); socket.close(1000, "peer_closed"); return; }
    if (this.getBindingMode() === "e2e_v1") { const agent = this.mailbox().agentSocket(socket); this.mailbox().close(socket); await this.mailbox().flushAutoControl(); if (agent) this.serverAlerts().connection(this.serverAlertConnected(socket)); socket.close(1000, "peer_closed"); return; }
    this.typingObservability.flush("close");
    await this.withOperationMaintenance(async () => {
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
    if (attachment?.role === "hermes" && this.schemaReady && !this.erased) {
      if (this.serverAlerts().nextAlarm() !== null) this.commitAlarmMutation(() => this.serverAlerts().connection(this.serverAlertConnected(socket)));
      await this.markPromptConnectionUnknown(attachment.connectionNonce);
    }
      void wasClean;
    });
    // Reciprocal Close follows the actual maintenance join. The runtime safely
    // ignores this on auto-closed sockets; local half-open peers still need it.
    const replyCode = Number.isInteger(code) && code >= 1000 && code < 5000 &&
      ![1004, 1005, 1006, 1015].includes(code) ? code : 1000;
    socket.close(replyCode, replyCode === code ? reason : "peer_closed");
  }

  async webSocketError(socket: WebSocket, error: unknown): Promise<void> {
    if ((socket.deserializeAttachment() as { role?: string })?.role === "auto-ticket") { this.autoTickets().closed(socket); socket.close(1000, "peer_closed"); return; }
    if (this.getBindingMode() === "e2e_v1") { const agent = this.mailbox().agentSocket(socket); this.mailbox().close(socket); await this.mailbox().flushAutoControl(); if (agent) this.serverAlerts().connection(this.serverAlertConnected(socket)); socket.close(1011, "socket_error"); return; }
    return this.withOperationMaintenance(async () => {
      void error;
      socket.close(1011, "socket_error");
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
      if (attachment?.role === "hermes") {
        if (this.serverAlerts().nextAlarm() !== null) this.commitAlarmMutation(() => this.serverAlerts().connection(this.serverAlertConnected(socket)));
        await this.markPromptConnectionUnknown(attachment.connectionNonce);
      }
    });
  }

  async alarm(): Promise<void> {
    if (this.ctx.storage.kv.get("add-code-origin")) {
      const box = this.addCodeStore();
      await box.observed("cleanup", () => box.sweep());
      await this.autoTickets().alarm();
      await this.addCodeSchedule(box); return;
    }
    if (this.getBindingMode() === "e2e_v1") {
      await this.drainAddCodeCleanup();
      await this.reapIdleMailbox();
      const budget = this.ctx.storage.kv.get("cloud:budget:v1") ? this.cloudBudget() : null;
      await this.retireBootMailboxAllocation();
      await this.mailbox().alarm();
      if (budget) {
        if (this.mailbox().box.storage.get("deleted")) {
          await budget.release();
          this.ctx.storage.kv.delete("cloud:budget:v1");
        } else await budget.reconcile();
      }
      if (operationDeploymentMode(this.env) === "serving") await this.serverAlerts().alarm();
      await this.scheduleMailboxAlarm(this.mailbox().box.nextAlarm(operationDeploymentMode(this.env) === "serving"));
      return;
    }
    // A grant has bounded public cancellation metadata but no permanent mode
    // pin. Sweep it through the mailbox without initializing a legacy relay.
    if (this.freshBootMailbox() && this.mailbox().box.storage.get("boot:grant")) {
      await this.mailbox().alarm();
      return;
    }
    this.typingObservability.flush("alarm");
    return withSqlBudget("alarm", () => this.alarmWithBudget());
  }

  private async alarmWithBudget(): Promise<void> {
    if (isOperationQuarantine(this.env)) throw new Error("operation_quarantined");
    let claim: AlarmClaim | null = null;
    this.alarmCallbackActive = true;
    try {
      await this.withOperationMaintenance(async () => {
        // Admission gates ran synchronously; this is still before the first await.
        claim = this.claimAlarm(Date.now());
        if (this.tombstone !== null) {
          await this.drainPurgeBudget();
          return;
        }
        const lifecycle = this.meta();
        if (lifecycle === null || lifecycle.state !== "ACTIVE") return;
        const housekeepingAt = Date.now();
        this.commitAlarmMutation(() => {
          this.pushCounts().advance();
          this.cleanup().drainDeletedChannels(housekeepingAt);
          this.cleanup().drainSupersededPushes(housekeepingAt);
          this.cleanup().drainGapGarbage();
        });
        this.touchConnectedDevices();
        this.commitAlarmMutation(() => this.cleanup().drainPressure(Date.now()));
        await this.expirePrompts();
        await this.reconcileKnownPromptOwner();
        const now = Date.now();
        this.purgeExpiredRows(now);
        await this.expireMediaObjects(lifecycle, now);
        this.commitAlarmMutation(() => {
          this.assertSameLifecycle(lifecycle);
          this.cleanup().drainPressure(now);
          this.cleanup().compact(now);
          this.cleanup().drainBackfills(now);
        });
        if (this.serverAlerts().nextAlarm() !== null && this.operationServingAvailable()) {
          await this.serverAlerts().alarm();
          this.commitAlarmMutation(() => {});
        }
        await this.deliverDuePushes(lifecycle, now);
        await this.drainReadyHermesSockets();
        if (this.ctx.storage.kv.get("cloud:budget:v1")) {
          const budget = this.cloudBudget();
          await budget.deviceMutation(() => budget.reconcile(this.cloudDeviceIds(Date.now())));
        }
      });
      this.mediaRearmAfterAttempt = true;
      try { this.settleAlarmClaim(claim, false); }
      finally { this.mediaRearmAfterAttempt = false; }
    } catch (error) {
      try { this.settleAlarmClaim(claim, true); } catch {
        // Evidence stays PENDING/UNKNOWN; the callback's own error is what the platform retries on.
      }
      throw error;
    } finally {
      this.alarmCallbackActive = false;
      if (this.tombstone !== null) await this.reconcileAlarm();
      else this.dispatchAlarmReconciliation();
    }
  }

  private pushDeliveryValue?: PushDelivery;
  private pushDeliveryCoordinator(): PushDelivery {
    const relay = this;
    return this.pushDeliveryValue ??= new PushDelivery({
      get apnsClient() { return relay.apnsClient; },
      apnsClientIsCurrent: (...args) => this.apnsClientIsCurrent(...args),
      get apnsSender() { return relay.apnsSender; },
      assertActiveDevice: (...args) => this.assertActiveDevice(...args),
      assertOperationServing: (...args) => this.assertOperationServing(...args),
      assertSameLifecycle: (...args) => this.assertSameLifecycle(...args),
      channel: (...args) => this.channel(...args),
      commitAlarmMutation: (...args) => this.commitAlarmMutation(...args),
      get ctx() { return relay.ctx; },
      device: (...args) => this.device(...args),
      get env() { return relay.env; },
      event: (...args) => this.event(...args),
      get fcmClient() { return relay.fcmClient; },
      fcmClientIsCurrent: (...args) => this.fcmClientIsCurrent(...args),
      get fcmSender() { return relay.fcmSender; },
      getApnsSender: (...args) => this.getApnsSender(...args),
      getFcmSender: (...args) => this.getFcmSender(...args),
      mutateSql: (...args) => this.mutateSql(...args),
      get operationControl() { return relay.operationControl; },
      operationServingAvailable: (...args) => this.operationServingAvailable(...args),
      pushAttemptAt: (...args) => this.pushAttemptAt(...args),
      pushCounts: (...args) => this.pushCounts(...args),
      pushDelivery: (...args) => this.pushDelivery(...args),
      pushProviderAdmission: (...args) => this.pushProviderAdmission(...args),
      pushRegistrationRow: (...args) => this.pushRegistrationRow(...args),
      readPushRegistration: (...args) => this.readPushRegistration(...args),
      withOperationServing: (...args) => this.withOperationServing(...args),
    });
  }

  private async deliverDuePushes(
    lifecycle: MetaRow,
    now: number,
  ): Promise<void> {
    return this.pushDeliveryCoordinator().deliverDuePushes(lifecycle, now);
  }

  private leaseDuePushes(lifecycle: MetaRow, now: number, defer = false): PushDeliveryRow[] {
    return this.pushDeliveryCoordinator().leaseDuePushes(lifecycle, now, defer);
  }

  private async deliverLeasedPush(
    lifecycle: MetaRow,
    delivery: PushDeliveryRow,
  ): Promise<void> {
    return this.pushDeliveryCoordinator().deliverLeasedPush(lifecycle, delivery);
  }

  private finishPushAttempt(input: {
    lifecycle: MetaRow;
    delivery: PushDeliveryRow;
    leaseId: string;
    snapshot: PushAttemptSnapshot;
    admissionRevision: number;
    senderLaunched: boolean;
    result: FcmSendResult | ApnsSendResult;
    now: number;
  }): void {
    return this.pushDeliveryCoordinator().finishPushAttempt(input);
  }

  private backOffPushConfiguration(
    delivery: PushDeliveryRow,
    leaseId: string,
    now: number,
    provider: "fcm" | "apns" | "unifiedpush",
  ): void {
    return this.pushDeliveryCoordinator().backOffPushConfiguration(delivery, leaseId, now, provider);
  }

  private preparePushLaunch(
    lifecycle: MetaRow,
    delivery: PushDeliveryRow,
    leaseId: string,
    snapshot: PushAttemptSnapshot,
  ): { admissionRevision: number } | null {
    return this.pushDeliveryCoordinator().preparePushLaunch(lifecycle, delivery, leaseId, snapshot);
  }

  private pushAttemptSnapshotIsCurrent(
    snapshot: PushAttemptSnapshot,
    delivery: PushDeliveryRow,
    event: EventRow,
    now: number,
  ): boolean {
    return this.pushDeliveryCoordinator().pushAttemptSnapshotIsCurrent(snapshot, delivery, event, now);
  }

  private releaseUnsentPush(
    delivery: PushDeliveryRow,
    leaseId: string,
  ): void {
    return this.pushDeliveryCoordinator().releaseUnsentPush(delivery, leaseId);
  }

  private retryLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    retryAt: number,
  ): void {
    return this.pushDeliveryCoordinator().retryLeasedPush(delivery, leaseId, retryAt);
  }

  private deferLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    retryAt: number,
  ): void {
    return this.pushDeliveryCoordinator().deferLeasedPush(delivery, leaseId, retryAt);
  }

  private recordProviderFailure(
    provider: "fcm" | "apns" | "unifiedpush",
    floor: PushRetryFloor,
    providerNotBefore: number | undefined,
    now: number,
  ): PushProviderAdmissionRow {
    return this.pushDeliveryCoordinator().recordProviderFailure(provider, floor, providerNotBefore, now);
  }

  private resetProviderAdmissionAfterSuccess(
    provider: "fcm" | "apns" | "unifiedpush",
    capturedRevision: number,
    now: number,
  ): void {
    return this.pushDeliveryCoordinator().resetProviderAdmissionAfterSuccess(provider, capturedRevision, now);
  }

  private pushProviderDue(deviceId: string, cache: Map<string,number>): number {
    return this.pushDeliveryCoordinator().pushProviderDue(deviceId, cache);
  }

  private pushServingDue(now: number): number {
    return this.pushDeliveryCoordinator().pushServingDue(now);
  }

  private refreshLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    now: number,
  ): void {
    return this.pushDeliveryCoordinator().refreshLeasedPush(delivery, leaseId, now);
  }

  private deleteLeasedPush(delivery: PushDeliveryRow, leaseId: string): void {
    return this.pushDeliveryCoordinator().deleteLeasedPush(delivery, leaseId);
  }

  private fcmCredentialSnapshot(): FcmCredentialSnapshot {
    return Object.freeze({
      revision: Reflect.get(this.env, "FCM_CREDENTIAL_REVISION"),
      source: Reflect.get(this.env, "FCM_SERVICE_ACCOUNT_JSON"),
      androidPackageName: Reflect.get(this.env, "FCM_ANDROID_PACKAGE"),
    });
  }

  private fcmClientIsCurrent(cached: GatewayFcmClient): boolean {
    const current = this.fcmCredentialSnapshot();
    if (cached.invalidated || this.fcmClient !== cached ||
        cached.snapshot.revision !== current.revision ||
        cached.snapshot.source !== current.source ||
        cached.snapshot.androidPackageName !== current.androidPackageName) {
      cached.invalidated = true;
      cached.client.invalidate();
      return false;
    }
    return true;
  }

  private getFcmSender(): FcmWakeSender {
    // Only assertTestMode-gated injection bypasses production credentials.
    if (this.fcmSender !== null) return this.fcmSender;
    const snapshot = this.fcmCredentialSnapshot();
    const current = this.fcmClient;
    if (current !== null) {
      if (current.snapshot.revision === snapshot.revision) {
        this.fcmClientIsCurrent(current);
        return current.client;
      }
      current.invalidated = true;
      current.client.invalidate();
      // Invalid input cannot count as a new issuer revision and reset the
      // same-revision fence when the previous value is restored.
      if (parseFcmCredentialRevision(snapshot.revision) === null) {
        return current.client;
      }
    }
    const client: FcmClient = new FcmClient({
      credentialRevision: snapshot.revision,
      serviceAccountJson: typeof snapshot.source === "string" ? snapshot.source : "",
      androidPackageName: snapshot.androidPackageName,
      isCurrent: (): boolean => {
        const cached = this.fcmClient;
        return cached !== null && cached.client === client &&
          this.fcmClientIsCurrent(cached) && this.operationServingAvailable();
      },
      // The immutable issuer snapshot and operation permit are checked at every
      // internal await by FcmClient; keep the physical-fetch fence as well.
      fetcher: (input, init) => {
        this.assertOperationServing();
        return fetch(input, init);
      },
    });
    this.fcmClient = { snapshot, client, invalidated: false };
    return client;
  }

  private apnsClientIsCurrent(cached: NonNullable<GatewayRelay["apnsClient"]>): boolean {
    if (cached.invalidated || this.apnsClient !== cached ||
        !sameApnsConfiguration(cached.configuration, readApnsConfiguration(this.env))) {
      cached.invalidated = true;
      cached.client.invalidate();
      return false;
    }
    return this.operationServingAvailable();
  }

  private async getApnsSender(): Promise<ApnsWakeSender | null> {
    if (this.apnsSender !== null) return this.apnsSender;
    const configuration = readApnsConfiguration(this.env);
    const old = this.apnsClient;
    if (old !== null) {
      if (configuration !== null && old.configuration.credentialRevision === configuration.credentialRevision) {
        return this.apnsClientIsCurrent(old) ? old.client : null;
      }
      old.invalidated = true;
      old.client.invalidate();
    }
    if (configuration === null) return null;
    const configurationHash = await apnsConfigurationHash(configuration);
    if (!sameApnsConfiguration(configuration, readApnsConfiguration(this.env))) return null;
    this.assertOperationServing();
    const client: ApnsClient = new ApnsClient({ environment: configuration.environment, topic: configuration.topic,
      configurationHash, isCurrent: (): boolean => {
        const cached = this.apnsClient;
        return cached !== null && cached.client === client && this.apnsClientIsCurrent(cached);
      },
      issue: async () => {
        this.assertOperationServing();
        const captured = this.apnsClient;
        if (captured === null || captured.client !== client || !this.apnsClientIsCurrent(captured)) throw new Error("apns_configuration_departed");
        const namespace = this.env.APNS_PROVIDER_CREDENTIALS;
        const owner = namespace.idFromName(APNS_PROVIDER_OWNER);
        const input = { ownerId: owner.toString(), configurationHash, operation: "issue" as const,
          nonce: randomSecret(), expiresAt: Date.now() + 10_000 };
        const proof = await signApnsProviderProof(input, this.env);
        this.assertOperationServing();
        if (!this.apnsClientIsCurrent(captured)) throw new Error("apns_configuration_departed");
        const result = await namespace.get(owner).issue(input, proof);
        this.assertOperationServing();
        if (!this.apnsClientIsCurrent(captured)) throw new Error("apns_configuration_departed");
        return result;
      },
      fetcher: (input, init) => {
        this.assertOperationServing();
        return fetch(input, init);
      },
    });
    this.apnsClient = { configuration, client, invalidated: false };
    return client;
  }

  private migrate(): void {
    if (this.getBindingMode() === "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    if (isOperationQuarantine(this.env)) throw new Error("operation_quarantined");
    const cloudMigration = !this.cloudHistorySchemaCurrent();
    if (cloudMigration) cloudLog("historyMigration", "started", { count: 4 });
    const ready = this.schemaReady;
    const cleanupReady = this.retentionCleanupReady;
    this.retentionCleanupReady = false;
    this.alarmMutationDepth++;
    try {
      this.ctx.storage.transactionSync(() => {
        const freshDatabase = !tableExists(this.ctx.storage.sql, "_sql_schema_migrations") &&
          this.ctx.storage.sql.exec<{ name: string }>(
            `SELECT name FROM sqlite_master
             WHERE type='table' AND name NOT GLOB 'sqlite_*'
               AND name NOT IN ('_cf_KV','_cf_METADATA') LIMIT 1`,
          ).toArray().length === 0;
        const installAdmission = !tableExists(this.ctx.storage.sql, "retention_admission");
        const createAdmission=()=>this.ctx.storage.sql.exec(`CREATE TABLE retention_admission(channel_id TEXT PRIMARY KEY NOT NULL,events INTEGER NOT NULL,receipts INTEGER NOT NULL,bytes INTEGER NOT NULL CHECK(bytes BETWEEN 0 AND CASE WHEN channel_id='' THEN ${GATEWAY_RANK_BYTE_RESERVE} ELSE ${CHANNEL_RANK_BYTE_RESERVE} END),CHECK(events BETWEEN 0 AND CASE WHEN channel_id='' THEN ${GATEWAY_RANK_RESERVE} ELSE ${CHANNEL_RANK_RESERVE} END),CHECK(receipts BETWEEN 0 AND CASE WHEN channel_id='' THEN ${GATEWAY_RANK_RESERVE} ELSE ${CHANNEL_RANK_RESERVE} END))`);
        let admissionMeterInstalled = false, byteDebt = false;
        if (!freshDatabase) {
          registerRetentionGuards(this.ctx.storage.sql,this.ctx.storage.kv);
          if (installAdmission) createAdmission();
          if (tableExists(this.ctx.storage.sql,"retained_totals")) {
            if (installAdmission) { this.history().addAdmissionMeter(); admissionMeterInstalled = true; }
            if (installAdmission || !tableExists(this.ctx.storage.sql,"retention_push_counts")) byteDebt = this.history().carryUpgradeByteDebt();
          }
        }
        this.migrateSql(freshDatabase);
        if (freshDatabase) {
          if (installAdmission) createAdmission();
          registerRetentionGuards(this.ctx.storage.sql,this.ctx.storage.kv);
        }
        this.ensureUndeliveredByteLedger();
        const now = Date.now();
        const version = this.ctx.storage.sql.exec<{ version: number }>(
          "SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version;
        // A private add-on owns its own version. Gateway/operator wire schema
        // stays19; exact table and meter coverage still fail closed on damage.
        const installCleanup = !tableExists(this.ctx.storage.sql, "retention_cleanup");
        if (version < 16) {
          const meta = this.meta();
          if (meta !== null) {
            const raw = this.ctx.storage.kv.get(ALARM_EVIDENCE_KEY);
            // Any pre-16 record is superseded as INCOMPLETE, readable or not.
            const previous = (raw === undefined ? null : readAlarmEvidence(raw, this.alarmIdentity(meta)))
              ?? createAlarmEvidence(this.alarmIdentity(meta), now, false);
            previous.coverage = "INCOMPLETE";
            previous.qualification = null;
            this.putAlarmEvidence(previous);
          }
          this.ctx.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (16,?)", now);
          this.commitAlarmProjection();
        }
        // Fresh ladders must add the column before the v17 meter compiles
        // current column SQL. Existing v17 ledgers retain their exact charges.
        if (version < 18) {
          this.ctx.storage.sql.exec("ALTER TABLE device_push_registrations ADD COLUMN registered_at INTEGER");
        }
        if (installCleanup) {
          this.ensurePushBackfillTable();
          this.ctx.storage.sql.exec("CREATE TABLE retention_push_supersessions(channel_id TEXT PRIMARY KEY,before_sequence INTEGER NOT NULL,next_at INTEGER NOT NULL)");
          this.ctx.storage.sql.exec("CREATE INDEX retention_supersessions_due ON retention_push_supersessions(next_at)");
          this.ctx.storage.sql.exec(`CREATE TABLE history_gap_counts(device_id TEXT NOT NULL,channel_id TEXT NOT NULL,device_generation TEXT NOT NULL,from_cursor INTEGER NOT NULL,through_cursor INTEGER NOT NULL,message_count INTEGER NOT NULL CHECK(message_count BETWEEN 1 AND 1000000),reported_count INTEGER NOT NULL DEFAULT 0 CHECK(reported_count BETWEEN 0 AND 1000000),reported_gap_cursor INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(device_id,channel_id))`);
          this.ctx.storage.sql.exec("CREATE TABLE retention_deleted_channels(channel_id TEXT PRIMARY KEY,parent_channel_id TEXT,next_at INTEGER NOT NULL)");
          this.ctx.storage.sql.exec("CREATE INDEX retention_deleted_due ON retention_deleted_channels(next_at)");
          // Channel-only indexes preserve implicit rowid order for ranking
          // pages. Compound message indexes cannot serve those saved cursors.
          for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) {
            this.ctx.storage.sql.exec(`CREATE INDEX IF NOT EXISTS retention_${table}_channel ON ${table}(channel_id)`);
          }
          this.ctx.storage.sql.exec("CREATE TABLE retention_cleanup(singleton INTEGER PRIMARY KEY CHECK(singleton=1),version INTEGER NOT NULL CHECK(version=1),cursor INTEGER NOT NULL,due INTEGER NOT NULL)");
          this.ctx.storage.sql.exec("INSERT INTO retention_cleanup VALUES(1,1,0,?)",
            this.ctx.storage.sql.exec("SELECT 1 FROM app_events LIMIT 1").toArray().length > 0 ? now : now + INACTIVE_DEVICE_MS);
        }
        // Protection probes run once per scanned event. A channel-only index
        // would multiply a bounded event page by every retained answer.
        this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS retention_answers_message ON app_prompt_answers(channel_id,prompt_message_id)");
        this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS retention_outbound_channel ON outbound_requests(channel_id)");
        this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS retention_gap_channel ON history_gap_counts(channel_id,device_id)");
        migrateCloudHistorySchema(this.ctx.storage.sql, version, this.ctx.storage.kv);
        if (version < 17) {
          this.history().migrate();
          this.ctx.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (17,?)",now);
        }
        if (version < 18) {
          if (version >= 17) this.history().refreshPushRegistrationMeter();
          this.ctx.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (18,?)", now);
        }
        // Push transport is a private schema extension, like retention cleanup.
        // The provider extension does not advance the gateway schema. Inspect both constraints on every
        // activation so a downgraded/partial fixture cannot skip this migration.
        this.migrateUnifiedPushProviders();
        if (installCleanup) {
          this.history().upgradePushFailureBound();
          if (version >= 17) this.history().addCleanupMeters();
        }
        if (installAdmission && version >= 17 && !admissionMeterInstalled) this.history().addAdmissionMeter();
        const privateVersion = this.ctx.storage.sql.exec<{ version: number }>("SELECT version FROM retention_cleanup WHERE singleton=1").one().version;
        if (privateVersion === 1) {
          byteDebt = byteDebt || this.history().carryUpgradeByteDebt();
          new RetentionPushCounts(this.ctx.storage.sql).install();
          this.history().upgradePushCounts();
        } else if (privateVersion !== 2 || !tableExists(this.ctx.storage.sql,"retention_push_counts")) {
          throw new Error("unsupported_retention_cleanup_schema");
        }
        this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS retention_usage_invalid ON retained_usage(channel_id) WHERE bytes<0 OR events<0 OR receipts<0 OR active_slots<0 OR active_bytes<0 OR queued<0");
        if (version < 19) {
          byteDebt=byteDebt || this.history().carryUpgradeByteDebt();
          this.conversations().migrate();
          this.history().addConversationMeters();
        }
        this.conversations().installGapCountMeter(installCleanup);
        this.history().assertCoverage();
        this.retentionCleanupReady = true;
        // Nested job triggers also create counter rows; upgrade their guards
        // before the first page, not only on a later direct table mutation.
        for (const table of ["retention_push_counts", "retention_cleanup"]) {
          ensureRetentionGuards(this.ctx.storage.sql,`UPDATE ${table}`);
        }
        if (byteDebt) this.cleanup().retainPressure("", now);
        withCleanupBudget(() => this.cleanup().drainBackfills(now));
        if (installCleanup || privateVersion === 1) {
          this.pushCounts().advance();
          this.commitAlarmProjection();
        }
        if (version < 19) this.ctx.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (19,?)",now);
      });
      this.undeliveredLedgerReady = true;
      if (cloudMigration) cloudLog("historyMigration", "ok", { count: 4 });
    } catch (error) {
      if (cloudMigration) cloudLog("historyMigration", "failed", { errorType: "CloudHistorySchemaError", errorCode: "cloud_history_migration_failed" });
      this.schemaReady = ready;
      this.retentionCleanupReady = cleanupReady;
      throw error;
    } finally { this.alarmMutationDepth--; }
  }

  private schema(): GatewaySchema {
    return new GatewaySchema({
      storage: this.ctx.storage,
      mutateSql: (query, ...bindings) => this.mutateSql(query, ...bindings),
      commitAlarmMutation: (work) => this.commitAlarmMutation(work),
      backfillPushDeliveries: (now) => this.backfillPushDeliveries(now),
      markSchemaReady: () => { this.schemaReady = true; },
    });
  }

  private migrateSql(freshDatabase: boolean): void {
    this.schema().migrateSql(freshDatabase);
  }

  private addOperationalKeyColumns(): void {
    this.schema().addOperationalKeyColumns();
  }

  private addFingerprintKeyColumns(): void {
    this.schema().addFingerprintKeyColumns();
  }

  private addGatewayTombstoneColumns(): void {
    this.schema().addGatewayTombstoneColumns();
  }

  private recordGatewayTombstoneSchema(): void {
    this.schema().recordGatewayTombstoneSchema();
  }

  private migrateUnifiedPushProviders(): void {
    this.schema().migrateUnifiedPushProviders();
  }

  private ensurePushBackfillTable(): void {
    this.schema().ensurePushBackfillTable();
  }

  private migrateMediaWrites(): void {
    this.schema().migrateMediaWrites();
  }

  private backfillPushDeliveries(now: number, deviceId?: string): void {
    withCleanupBudget(() => {
      if (!this.retentionCleanupReady) this.ensurePushBackfillTable();
      const devices = budgetSql(this.ctx.storage.sql).exec<{ device_id: string; device_generation: string; push_revision: number; last_ack_cursor: number }>(
        `SELECT d.device_id,d.device_generation,d.push_revision,d.last_ack_cursor FROM devices d JOIN device_push_registrations p ON p.device_id=d.device_id
         WHERE d.revoked_at IS NULL AND d.expires_at>? AND p.token_revision=d.push_revision
           ${deviceId === undefined ? "" : "AND d.device_id=?"}`, now, ...(deviceId === undefined ? [] : [deviceId])).toArray();
      const through = this.appEventHighWatermark();
      for (const device of devices) this.mutateSql(`INSERT INTO retention_push_backfills VALUES(?,?,?,?,?,?)
        ON CONFLICT(device_id) DO UPDATE SET device_generation=excluded.device_generation,target_revision=excluded.target_revision,
          cursor=excluded.cursor,through_cursor=excluded.through_cursor,next_at=excluded.next_at`,
        device.device_id, device.device_generation, device.push_revision, device.last_ack_cursor, through, now+1000);
      if (this.retentionCleanupReady) this.cleanup().drainBackfills(now);
    });
  }

  private async acceptHermesSocket(meta: MetaRow): Promise<Response> {
    // Admission runs here, not in `hello`, and before the nonce claim so the
    // revalidation below also covers the account round-trips it awaits. A new
    // connection's first descriptor therefore already advertises `send_media`;
    // an attached socket only learns of it when Hermes reconnects.
    await this.selfServeMediaQualification(meta);
    const connectionNonce = crypto.randomUUID();
    const existingSockets = this.ctx.getWebSockets("hermes");
    const changed = this.mutateSql(
      `UPDATE gateway_meta SET hermes_socket_nonce = ?
       WHERE singleton = 1 AND state = 'ACTIVE' AND revision = ?
         AND account_id = ? AND account_generation = ?
         AND gateway_id = ? AND gateway_generation = ?`,
      connectionNonce,
      meta.revision,
      meta.account_id,
      meta.account_generation,
      meta.gateway_id,
      meta.gateway_generation,
    );
    changed.toArray();
    if (changed.affectedRows < 1) return unauthorizedHermes();
    if (
      existingSockets.length > 0 &&
      this.cryptoBarrier?.point === "socket_replace"
    ) {
      await this.waitAtCryptoBarrier("socket_replace");
    }
    const current = this.meta();
    if (
      current === null ||
      current.state !== "ACTIVE" ||
      current.account_id !== meta.account_id ||
      current.account_generation !== meta.account_generation ||
      current.gateway_id !== meta.gateway_id ||
      current.gateway_generation !== meta.gateway_generation ||
      current.revision !== meta.revision ||
      current.hermes_socket_nonce !== connectionNonce
    ) {
      return unauthorizedHermes();
    }
    for (const socket of existingSockets) socket.close(1012, "reconnected");
    await this.markPromptConnectionUnknown(meta.hermes_socket_nonce);
    if (this.meta()?.hermes_socket_nonce !== connectionNonce) {
      return unauthorizedHermes();
    }
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    server.serializeAttachment({
      role: "hermes",
      authenticated: true,
      ready: false,
      bufferedOnly: false,
      accountId: meta.account_id,
      accountGeneration: meta.account_generation,
      gatewayId: meta.gateway_id,
      gatewayGeneration: meta.gateway_generation,
      descriptorProfile: this.newConnectionDescriptorProfile,
      connectionNonce,
    } satisfies SocketAttachment);
    this.assertOperationServing();
    this.ctx.acceptWebSocket(server, ["hermes"]);
    if (this.serverAlerts().nextAlarm() !== null) this.commitAlarmMutation(() => this.serverAlerts().connection(true));
    return new Response(null, {
      status: 101,
      webSocket: client,
      headers: { "cache-control": "no-store" },
    });
  }

  private async hermesTokenIsValid(
    meta: MetaRow,
    token: Pick<ParsedGatewayToken, "gatewayId" | "expiresAt" | "signature">,
  ): Promise<boolean> {
    const now = Math.floor(Date.now() / 1_000);
    if (
      token.gatewayId !== meta.gateway_id ||
      token.expiresAt <= now ||
      token.expiresAt > now + AUTH_TTL_SECONDS
    ) return false;
    try {
      const credentials = await this.gatewayCredentials(meta);
      const expected = await hmacHex(
        credentials.secret,
        `${token.gatewayId}:${token.expiresAt}`,
      );
      this.assertSameLifecycle(meta);
      const validSignature = constantTimeEqual(token.signature, expected);
      const stillValid = token.expiresAt > Math.floor(Date.now() / 1_000);
      return validSignature && stillValid;
    } catch (error) {
      void error;
      return false;
    }
  }

  private async acceptAppSocket(request: Request): Promise<Response> {
    const accountId = request.headers.get("x-unbound-account-id") ?? "";
    const accountGeneration = request.headers.get(
      "x-unbound-account-generation",
    ) ?? "";
    const gatewayId = request.headers.get("x-unbound-gateway-id") ?? "";
    const gatewayGeneration = request.headers.get(
      "x-unbound-gateway-generation",
    ) ?? "";
    const deviceId = request.headers.get("x-unbound-device-id") ?? "";
    const expiresText = request.headers.get(
      "x-unbound-relay-internal-expires",
    ) ?? "";
    const proof = request.headers.get("x-unbound-relay-internal-proof") ?? "";
    const connectionNonce = crypto.randomUUID();
    const appProtocol = request.headers.get("x-unbound-app-protocol") === "rich"
      ? "rich"
      : "base";
    const appProtocolVersion = request.headers.get("x-unbound-app-protocol-version") === "3" ? 3 : undefined;
    let pinnedProfile: DeviceCapabilityProfile | null = null;
    let acceptedCapabilities: readonly AppProtocolCapability[] = [];
    try {
      const access = { accountId, accountGeneration, gatewayId, gatewayGeneration };
      const meta = this.assertAccess(access);
      if (!/^\d{10}$/.test(expiresText)) {
        throw new Error("invalid_internal_proof");
      }
      const expiresAt = Number(expiresText);
      const deviceGeneration = request.headers.get(
        "x-unbound-device-generation",
      );
      const capabilityRevisionText = request.headers.get(
        "x-unbound-capability-revision",
      );
      const acceptedText = request.headers.get(
        "x-unbound-accepted-capabilities",
      );
      if (appProtocol === "rich") {
        if (
          deviceGeneration === null ||
          capabilityRevisionText === null ||
          !/^\d+$/.test(capabilityRevisionText) ||
          acceptedText === null
        ) {
          throw new Error("invalid_internal_proof");
        }
        const parsedRevision = validateCapabilityRevision(
          Number(capabilityRevisionText),
        );
        acceptedCapabilities = validateAcceptedCapabilityIntersection(
          acceptedText === "" ? [] : acceptedText.split(","),
        );
        if (requestedOptionalCapabilities(acceptedCapabilities).length === 0) {
          throw new Error("invalid_internal_proof");
        }
        await this.requireInternalProof(this.richInternalProofIsValid(
          {
            accountId,
            accountGeneration,
            gatewayId,
            gatewayGeneration,
            deviceId,
            deviceGeneration,
            capabilityRevision: parsedRevision,
            acceptedCapabilities,
            ...(appProtocolVersion === 3 ? {protocolVersion:3 as const} : {}),
            method: request.method,
            path: urlPath(request.url),
            expiresAt,
          },
          proof,
        ));
        pinnedProfile = this.assertRichDeviceProfile(
          deviceId,
          deviceGeneration,
          parsedRevision,
          acceptedCapabilities,
        );
        acceptedCapabilities = effectiveAppCapabilities(
          pinnedProfile.capabilities,
          acceptedCapabilities,
        );
      } else {
        await this.requireInternalProof(this.internalProofIsValid(
          {
            accountId,
            accountGeneration,
            gatewayId,
            gatewayGeneration,
            deviceId,
            method: request.method,
            path: urlPath(request.url),
            expiresAt,
          },
          proof,
        ));
      }
      this.assertSameLifecycle(meta);
      this.touchDevice(this.assertActiveDevice(deviceId));
      const nonceColumn = appProtocol === "rich"
        ? "rich_app_socket_nonce"
        : "app_socket_nonce";
      const changed = this.mutateSql(
        `UPDATE devices SET ${nonceColumn} = ?
         WHERE device_id = ? AND revoked_at IS NULL AND expires_at > ?`,
        connectionNonce,
        deviceId,
        Date.now(),
      );
      changed.toArray();
      if (changed.affectedRows < 1) throw new Error("device_not_found");
    } catch (error) {
      if (errorMessage(error) === "internal_proof_unavailable") {
        return mediaJsonError("temporarily_unavailable", 503, { "retry-after": "1" });
      }
      return Response.json(
        { error: "not_found" },
        { status: 404, headers: { "cache-control": "no-store" } },
      );
    }
    const existingSockets = this.ctx.getWebSockets("app").filter((socket) => {
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
      return (
        attachment?.role === "app" &&
        attachment.deviceId === deviceId &&
        attachment.accountId === accountId &&
        attachment.accountGeneration === accountGeneration &&
        attachment.gatewayId === gatewayId &&
        attachment.gatewayGeneration === gatewayGeneration &&
        (attachment.appProtocol ?? "base") === appProtocol
      );
    });
    if (
      existingSockets.length > 0 &&
      this.cryptoBarrier?.point === "socket_replace"
    ) {
      await this.waitAtCryptoBarrier("socket_replace");
    }
    try {
      const meta = this.assertAccess({
        accountId,
        accountGeneration,
        gatewayId,
        gatewayGeneration,
      });
      if (appProtocol === "rich" && pinnedProfile !== null) {
        this.assertRichDeviceProfile(
          deviceId,
          pinnedProfile.deviceGeneration,
          pinnedProfile.capabilityRevision,
          acceptedCapabilities,
        );
      }
      const currentDevice = this.assertActiveDevice(deviceId);
      const currentNonce = appProtocol === "rich"
        ? currentDevice.rich_app_socket_nonce
        : currentDevice.app_socket_nonce;
      if (currentNonce !== connectionNonce) {
        throw new Error("stale_connection");
      }
      this.assertSameLifecycle(meta);
    } catch (error) {
      void error;
      return Response.json(
        { error: "not_found" },
        { status: 404, headers: { "cache-control": "no-store" } },
      );
    }
    for (const socket of existingSockets) socket.close(1012, "reconnected");
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    server.serializeAttachment({
      role: "app",
      appProtocol,
      ...(appProtocolVersion === 3 ? {appProtocolVersion:3} : {}),
      deviceId,
      ...(pinnedProfile === null
        ? {}
        : {
            deviceGeneration: pinnedProfile.deviceGeneration,
            capabilityRevision: pinnedProfile.capabilityRevision,
            acceptedCapabilities: [...acceptedCapabilities],
          }),
      accountId,
      accountGeneration,
      gatewayId,
      gatewayGeneration,
      connectionNonce,
    } satisfies SocketAttachment);
    this.assertOperationServing();
    this.ctx.acceptWebSocket(server, ["app"]);
    if (appProtocol === "rich") {
      server.send(jsonLine({
        type: "live",
        event: { version: appProtocolVersion === 3 ? 2 : 1, type: "transient_status_reset" },
      }));
    }
    return new Response(null, {
      status: 101,
      webSocket: client,
      headers: { "cache-control": "no-store" },
    });
  }

  private async handleHermesFrame(
    socket: WebSocket,
    attachment: SocketAttachment,
    frame: unknown,
  ): Promise<void> {
    if (frame === null || typeof frame !== "object") return;
    const record = frame as Record<string, unknown>;
    if (record.type === "hello") {
      if (record.platform !== "relay" || typeof record.botId !== "string") {
        return;
      }
      const lifecycle = this.meta();
      const privateMedia = lifecycle?.state === "ACTIVE" &&
        mediaEnvironmentAvailable(this.env) &&
        this.mediaQualification(lifecycle)?.qualificationId ===
          mediaQualificationId(this.env);
      const blockLevel = uiBlocksLevel(this.ctx.storage.sql);
      attachment.uiBlocksLevel = blockLevel;
      socket.serializeAttachment(attachment);
      const descriptor = createDescriptorFrame(
        attachment.descriptorProfile ?? "base",
        privateMedia,
        blockLevel,
      );
      if (attachment.ready === true) {
        this.assertOperationServing();
        socket.send(jsonLine(descriptor));
        return;
      }
      attachment.ready = true;
      attachment.bufferedOnly = false;
      attachment.activeBufferId = undefined;
      socket.serializeAttachment(attachment);
      this.assertOperationServing();
      socket.send(jsonLine(descriptor));
      await this.reconcileKnownPromptOwner();
      await this.drainOne(socket);
      return;
    }
    if (attachment.ready !== true) return;
    if (record.type === "inbound_ack" && typeof record.bufferId === "string") {
      const bufferId = record.bufferId;
      const connectionNonce = attachment.connectionNonce;
      const beforeLookup = this.currentHermesAttachment(
        socket,
        connectionNonce,
      );
      if (beforeLookup === null) {
        socket.close(4401, "unauthorized");
        return;
      }
      if (beforeLookup.activeBufferId !== bufferId) return;
      const delivered = await this.queueItem(bufferId);
      await this.waitAtCryptoBarrier("inbound_ack");
      const current = this.currentHermesAttachment(socket, connectionNonce);
      if (current === null || current.activeBufferId !== bufferId) {
        return;
      }
      if (delivered !== null && "contentKind" in delivered.payload &&
          delivered.payload.contentKind === "prompt_response") {
        try { await this.acknowledgePrompt(delivered, socket, current); }
        catch (error) {
          if (!(error instanceof Error) || !/(?:channel_retention|retained_byte|retained_event|retained_receipt)_quota_exceeded/.test(error.message)) throw error;
          // Keep the durable answer and resend its unchanged buffer. A
          // capacity refusal is not an ACK and must not close the connection.
          this.releaseActiveBuffer(socket, connectionNonce, bufferId);
          await this.scheduleNextAlarm();
          await this.drainOne(socket);
          return;
        }
      } else if (delivered !== null) {
        const queued = this.ctx.storage.sql.exec<QueueMetadataRow>(
          `SELECT buffer_id, channel_id, client_message_id, aad_version,
                  direction, key_version, nonce, ciphertext, expires_at,
                  created_at, revision
           FROM inbound_queue WHERE buffer_id = ?`,
          bufferId,
        ).toArray()[0];
        if (queued !== undefined && sameQueueMetadata(queued, delivered)) {
          this.commitAlarmMutation(() => {
            this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id=?",queued.buffer_id);
            this.cleanup().invalidatePressure(queued.channel_id);
            this.advanceConversationDispatch(queued.channel_id);
            const payload = delivered.payload;
            if (payload.storageVersion === 2 && payload.contentKind === "media") {
              this.mutateSql(
                `DELETE FROM media_links WHERE media_id=?
                 AND link_kind='inbound_queue' AND link_id=?`,
                payload.media.mediaId,
                bufferId,
              );
              this.mutateSql(
                `INSERT OR IGNORE INTO media_links
                 (media_id,link_kind,link_id,expires_at)
                 VALUES (?,'stock_safety',?,?)`,
                payload.media.mediaId,
                bufferId,
                delivered.expires_at,
              );
            }
            this.scrubMessageIfUnneeded(
              delivered.channel_id,
              delivered.client_message_id,
            );
          });
        }
      }
      this.releaseActiveBuffer(socket, connectionNonce, bufferId);
      await this.scheduleNextAlarm();
      await this.drainOne(socket);
      return;
    }
    if (record.type === "going_idle") {
      attachment.bufferedOnly = true;
      socket.serializeAttachment(attachment);
      this.assertOperationServing();
      socket.send(jsonLine({ type: "going_idle_ack" }));
      return;
    }
    if (
      record.type === "outbound" &&
      typeof record.requestId === "string" &&
      record.requestId.length > 0 &&
      record.requestId.length <= MAX_CLIENT_MESSAGE_ID_LENGTH
    ) {
      if (record.action !== null && typeof record.action === "object" && Reflect.get(record.action, "op") === "prompt" &&
          (!exactObject(record, ["type", "requestId", "action"]) || !/^[0-9a-f]{32}$/.test(record.requestId))) {
        this.assertOperationServing();
        socket.send(hermesOutboundResultFrame(record.requestId, genericFailure));
        return;
      }
      let result: unknown;
      try {
        result=await this.handleOutbound(record.requestId,record.action,attachment);
      } catch(error) {
        if(!(error instanceof OutboundCapacityRefused))throw error;
        result=retryableCapacityFailure;
      }
      if (!this.attachmentIsActive(attachment)) return;
      this.assertOperationServing();
      socket.send(hermesOutboundResultFrame(record.requestId, result));
    }
  }

  private async requireInternalProof(verification: Promise<boolean>): Promise<void> {
    let valid = false;
    try {
      valid = await verification;
    } catch (error) {
      // Configuration and verification failures share the sanitized retry response.
      void error;
    }
    if (!valid) throw new Error("internal_proof_unavailable");
  }

  private internalProofIsValid(
    input: InternalProofInput,
    proof: string,
  ): Promise<boolean> {
    return verifyInternalProof(input, proof, this.env);
  }

  private richInternalProofIsValid(
    input: RichInternalProofInput,
    proof: string,
  ): Promise<boolean> {
    return verifyRichInternalProof(input, proof, this.env);
  }

  private async changePrompt(
    row: PromptRow,
    state: PromptState,
    evidence: OwnerEvidence,
    release: boolean,
    guard: () => boolean,
    ownerConnection?: string, ack?: { answer: AnswerRow; head: QueueHead; connection: string },
    allowArchived = false,
  ): Promise<boolean> {
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE") return false;
    if (row.state === state && row.owner_evidence === evidence) {
      if (release) { this.commitAlarmMutation(() => {
        if (!guard() || this.prompt(row.prompt_id)?.revision !== row.revision) return;
        this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id IN (SELECT buffer_id FROM app_prompt_answers WHERE prompt_id = ?)", row.prompt_id);
        this.mutateSql("UPDATE app_prompts SET key_version = NULL, nonce = NULL, ciphertext = NULL, revision = revision + 1 WHERE prompt_id = ?", row.prompt_id);
      });
      }
      return false;
    }
    const edit = await this.preparePromptEdit(
      row,
      state,
      evidence,
      row.selected_option_id,
      allowArchived,
    );
    await this.waitAtCryptoBarrier(ack === undefined ? "prompt_edit" : "prompt_ack");
    const sequence = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(meta);
      if (!guard() || this.prompt(row.prompt_id)?.revision !== row.revision) {
        return null;
      }
      this.assertPromptEditCurrent(edit);
      if (ack !== undefined) {
        const answer = this.promptAnswer(ack.answer.answer_id);
        const queue = this.ctx.storage.sql.exec<QueueMetadataRow>("SELECT * FROM inbound_queue WHERE buffer_id = ?", ack.head.buffer_id).toArray()[0];
        if (answer === null || answer.revision !== ack.answer.revision || queue === undefined ||
            !sameQueueMetadata(queue, ack.head) || row.snapshot_expires_at <= Date.now()) return null;
        this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id = ?", ack.head.buffer_id);
        this.advanceConversationDispatch(ack.head.channel_id);
        this.mutateSql(`UPDATE app_prompt_answers SET acked_connection_nonce = ?, state = ?, revision = revision + 1 WHERE answer_id = ?`,
          ack.connection, state === "acknowledged" ? "acknowledged" : "outcome_unknown", answer.answer_id);
      } else if (release || state === "outdated" || state === "outcome_unknown" && evidence === "different") {
        this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id IN (SELECT buffer_id FROM app_prompt_answers WHERE prompt_id = ?)", row.prompt_id);
        this.mutateSql("UPDATE app_prompt_answers SET state = ?, revision = revision + 1 WHERE prompt_id = ? AND state != 'acknowledged'",
          state === "acknowledged" ? "acknowledged" : "outcome_unknown", row.prompt_id);
      } else if (state === "acknowledged") {
        this.mutateSql("UPDATE app_prompt_answers SET state = 'acknowledged', revision = revision + 1 WHERE prompt_id = ?", row.prompt_id);
      }
      const sequence = this.commitPromptEdit(edit, release);
      if (ownerConnection !== undefined) { this.mutateSql("UPDATE app_prompts SET owner_connection_nonce = ? WHERE prompt_id = ?", ownerConnection, row.prompt_id);
      }
      return sequence;
    });
    if (sequence !== null) await this.deliverStoredEvent(meta, sequence);
    return sequence !== null;
  }

  private async reconcileKnownPromptOwner(): Promise<void> {
    const current = this.readyControlSocket(true);
    if (current?.attachment.promptOwnerNonce !== undefined) {
      await this.observePromptOwner(current.attachment, current.attachment.promptOwnerNonce);
    }
  }

  private async observePromptOwner(connection: SocketAttachment, nonce: string): Promise<void> {
    const selected = this.readyControlSocket(true);
    if (selected === null ||
        selected.attachment.connectionNonce !== connection.connectionNonce) return;
    const connectionNonce = selected.attachment.connectionNonce;
    selected.attachment.promptOwnerNonce = nonce;
    selected.socket.serializeAttachment(selected.attachment);
    const observationIsCurrent = () => {
      const current = this.readyControlSocket(true);
      return current !== null && current.socket === selected.socket &&
        current.attachment.connectionNonce === connectionNonce &&
        current.attachment.promptOwnerNonce === nonce;
    };
    if (!observationIsCurrent()) return;
    const rows = this.ctx.storage.sql.exec<PromptRow>("SELECT * FROM app_prompts WHERE key_version IS NOT NULL AND snapshot_expires_at > ?", Date.now()).toArray();
    for (const row of rows) {
      if (row.state === "acknowledged" || row.state === "outdated" || row.state === "response_window_closed") continue;
      const same = row.owner_nonce === nonce;
      const answer = this.answerForPrompt(row.prompt_id);
      const ackLinked = answer?.acked_connection_nonce === connectionNonce &&
        promptDeliveryConnections(answer.delivery_connection_nonces_json).includes(connectionNonce);
      const state: PromptState = same
        ? row.state === "outcome_unknown" && ackLinked ? "acknowledged" : row.state
        : row.state === "open" ? "outdated" : "outcome_unknown";
      const guard = () => row.snapshot_expires_at > Date.now() &&
        observationIsCurrent();
      await this.changePrompt(row, state, same ? "matching" : "different", !same || state === "acknowledged", guard,
        same ? connectionNonce : undefined);
    }
    await this.scheduleNextAlarm();
  }

  private async markPromptConnectionUnknown(connectionNonce: string): Promise<void> {
    const rows = this.ctx.storage.sql.exec<PromptRow>(`SELECT * FROM app_prompts WHERE owner_connection_nonce = ?
      AND owner_evidence = 'matching' AND state IN ('open','submitted','outcome_unknown') AND key_version IS NOT NULL
      AND snapshot_expires_at>?`, connectionNonce, Date.now()).toArray();
    for (const row of rows) {
      await this.changePrompt(row, row.state, "unknown", false,
        () => this.readyControlSocket()?.attachment.connectionNonce !== connectionNonce);
    }
    await this.scheduleNextAlarm();
  }

  private async expirePrompts(): Promise<void> {
    const rows = this.ctx.storage.sql.exec<PromptRow>(`SELECT p.* FROM app_prompts p
      JOIN conversation_scopes c ON c.channel_id = p.channel_id
      LEFT JOIN channels parent ON parent.channel_id = c.parent_channel_id
      WHERE p.key_version IS NOT NULL AND (p.snapshot_expires_at <= ? OR
        c.archived != 0 OR (c.parent_channel_id IS NOT NULL AND
          (parent.channel_id IS NULL OR parent.archived != 0))) LIMIT ?`, Date.now(), cleanupRemaining()).toArray();
    for (const row of rows) {
      const state = row.state === "open" ? "response_window_closed" : row.state === "submitted" ? "outcome_unknown" : row.state;
      await this.changePrompt(row, state, row.owner_evidence, true,
        () => row.snapshot_expires_at <= Date.now() || (() => {
          const authority = this.channelAuthority(row.channel_id);
          return authority === null || this.channelIsEffectivelyArchived(authority);
        })(), undefined, undefined, true);
    }
  }

  private async acknowledgePrompt(head: QueueHead, socket: WebSocket, attachment: SocketAttachment): Promise<void> {
    if (!("contentKind" in head.payload) ||
        head.payload.contentKind !== "prompt_response") return;
    const response = head.payload.promptResponse;
    const row = this.prompt(response.prompt_id);
    const answer = this.answerForPrompt(response.prompt_id);
    if (row === null || answer === null || row.snapshot_expires_at <= Date.now() ||
        answer.buffer_id !== head.buffer_id || answer.control_message_id !== head.client_message_id ||
        answer.option_id !== response.option_id || answer.prompt_message_id !== response.prompt_message_id ||
        !promptDeliveryConnections(answer.delivery_connection_nonces_json).includes(attachment.connectionNonce)) return;
    const matching = row.owner_evidence === "matching" && row.owner_connection_nonce === attachment.connectionNonce &&
      attachment.promptOwnerNonce === row.owner_nonce;
    await this.changePrompt(row, matching ? "acknowledged" : "outcome_unknown", row.owner_evidence, matching,
      () => this.attachmentIsActive(attachment) && (() => {
        const authority = this.channelAuthority(row.channel_id);
        return authority !== null && !this.channelIsEffectivelyArchived(authority);
      })() &&
        (socket.deserializeAttachment() as SocketAttachment | null)?.activeBufferId === head.buffer_id,
      undefined, { answer, head, connection: attachment.connectionNonce });
  }

  private async handlePromptOutbound(requestId: string, value: unknown, connection?: SocketAttachment): Promise<unknown> {
    try {
      return await this.handlePromptOutboundAttempt(requestId, value, connection);
    } catch (error) {
      if (error instanceof Error && /(?:active_dispatch|retained_byte|retained_event|retained_receipt|channel_retention)_quota_exceeded/.test(error.message)) throw new OutboundCapacityRefused();
      if (!isPromptOutboundRejection(error)) throw error;
      await this.scheduleNextAlarm();
      return genericFailure;
    }
  }

  private async handlePromptOutboundAttempt(
    requestId: string,
    value: unknown,
    connection?: SocketAttachment,
  ): Promise<unknown> {
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE" || connection === undefined || !this.attachmentIsActive(connection)) return genericFailure;
    const credentials = await this.gatewayCredentials(meta);
    this.assertSameLifecycle(meta);
    if (!this.attachmentIsActive(connection) || !isStockPromptAction(value, credentials.ownerId)) return genericFailure;
    const action: StockPromptAction = structuredClone(value);
    const options = canonicalStockPromptOptions(action.prompt_kind, action.options)!;
    this.purgeExpiredRowsThrottled(Date.now(), true);
    const authority = this.resolveStockActionAuthority(
      action as unknown as Record<string, unknown>,
      credentials.ownerId,
    );
    if (authority === null) return genericFailure;
    const channel = authority.channel;
    const localChannelId = channel.channel_id;
    const requestSnapshot = this.outboundRequest(requestId, Date.now());
    const promptSnapshot = requestSnapshot === null
      ? this.prompt(action.prompt_id)
      : null;
    const fingerprint = await this.fingerprint(
      meta,
      "prompt_action",
      stableJson(action),
      requestSnapshot?.fingerprint_key_version ??
        this.fingerprintWriterVersion(),
      promptSnapshot === null ? [] : [promptSnapshot.fingerprint_key_version],
    );
    await this.waitAtCryptoBarrier("prompt_fingerprint");
    this.assertOutboundPreparation(meta, authority, connection);
    const prior = this.outboundRequest(requestId, Date.now());
    if (prior !== null) {
      return this.fingerprintMatches(
          prior.fingerprint_hash,
          prior.fingerprint_key_version,
          fingerprint,
        )
        ? parseOutboundResult(prior.result_json)
        : genericFailure;
    }
    const existing = this.prompt(action.prompt_id);
    if (existing !== null) {
      if (
        !this.fingerprintMatches(
          existing.action_fingerprint_hash,
          existing.fingerprint_key_version,
          fingerprint,
        ) || existing.channel_id !== channel.channel_id
      ) return genericFailure;
      try {
        this.commitAlarmMutation(() => {
          this.assertOutboundPreparation(meta, authority, connection);
          const raced = this.outboundRequest(requestId, Date.now());
          if (raced !== null) {
            if (
              !this.fingerprintMatches(
                raced.fingerprint_hash,
                raced.fingerprint_key_version,
                fingerprint,
              )
            ) throw new Error("outbound_temporarily_unavailable");
            return;
          }
          if (!this.hasOutboundCapacity()) {
            throw new Error("outbound_temporarily_unavailable");
          }
          this.insertOutboundResult(requestId, localChannelId, fingerprint, { success: true, message_id: existing.prompt_message_id }, Date.now() + this.cloudHistoryAge());
        });
      } catch (error) {
        if (!isPromptOutboundRejection(error)) throw error;
        return genericFailure;
      }
      // A replay is not a fresh RAM registry observation.
      await this.scheduleNextAlarm();
      return { success: true, message_id: existing.prompt_message_id };
    }
    const now = Date.now();
    const expiresAt = now + this.cloudHistoryAge();
    this.failAtOutboundPoint("after_request_reservation");
    const snapshotExpiresAt = now + (action.timeout_s ?? 3600) * 1000;
    const messageId = crypto.randomUUID();
    const eventId = crypto.randomUUID();
    const payload: StoredPromptPayloadV1 = { storageVersion: 1, contentKind: "prompt",
      fallbackText: promptFallback(action.content, action.prompt_kind, options),
      prompt: { version: 1, body: action.content, promptId: action.prompt_id, kind: action.prompt_kind,
        options, state: "open", ownerEvidence: "matching", selectedOptionId: null } };
    const encoded = encodeStoredRichPayload(payload);
    const [messageCopy, eventCopy, snapshotCopy] = await Promise.all([
      this.encrypt(encoded, {
        kind: "message",
        recordId: `${localChannelId}:${messageId}`,
        direction: "hermes_to_app",
        channelId: localChannelId,
        messageId,
        eventType: "message_content",
        createdAt: now,
        expiresAt,
        revision: 1,
      }),
      this.encrypt(encoded, { kind: "event", recordId: eventId, direction: "hermes_to_app",
        channelId: localChannelId, messageId, eventType: "message_created", createdAt: now, expiresAt, revision: 1 }),
      this.encrypt(encoded, { kind: "prompt", recordId: action.prompt_id, direction: "hermes_to_app",
        channelId: localChannelId, messageId, eventType: "prompt_snapshot", createdAt: now, expiresAt: snapshotExpiresAt, revision: 1 }),
    ]);
    await this.waitAtCryptoBarrier("prompt_create");
    let committed: { result: unknown; sequence?: number };
    try {
      committed = this.commitAlarmMutation(() => {
        this.assertOutboundPreparation(meta, authority, connection);
        const racedRequest = this.outboundRequest(requestId, Date.now());
        if (racedRequest !== null) {
          return {
            result: this.fingerprintMatches(
                racedRequest.fingerprint_hash,
                racedRequest.fingerprint_key_version,
                fingerprint,
              )
              ? parseOutboundResult(racedRequest.result_json)
              : genericFailure,
          };
        }
        if (!this.hasOutboundCapacity(2)) {
          throw new Error("outbound_temporarily_unavailable");
        }
        const raced = this.prompt(action.prompt_id);
        if (raced !== null) {
          const result = this.fingerprintMatches(
              raced.action_fingerprint_hash,
              raced.fingerprint_key_version,
              fingerprint,
            ) && raced.channel_id === channel.channel_id
            ? { success: true, message_id: raced.prompt_message_id }
            : genericFailure;
          this.insertOutboundResult(requestId, localChannelId, fingerprint, result, expiresAt);
          return { result };
        }
        const current = this.readyControlSocket(true);
        if (current?.attachment.connectionNonce !== connection.connectionNonce) {
          throw new Error("stale_connection");
        }
        if (snapshotExpiresAt <= Date.now()) return { result: genericFailure };
        this.assertPromptCapacity(messageCopy.byteLength + eventCopy.byteLength + snapshotCopy.byteLength, 1, snapshotCopy.byteLength * 2 + 512,localChannelId);
        this.insertMessage(localChannelId, messageId, "hermes", fingerprint, messageCopy, expiresAt, now);
        this.failAtOutboundPoint("during_business_commit");
        this.mutateSql(
          `INSERT INTO app_prompts
          (prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,fingerprint_key_version,prompt_kind,owner_nonce,owner_connection_nonce,
           state,owner_evidence,selected_option_id,aad_version,key_version,nonce,ciphertext,snapshot_created_at,
           snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
          VALUES (?,?,?,?,?,?,?,?,'open','matching',NULL,?,?,?,?,?,?,1,?,?,1)`,
          action.prompt_id,
          localChannelId,
          messageId,
          this.writeFingerprint(fingerprint).digest,
          this.writeFingerprint(fingerprint).keyVersion,
          action.prompt_kind,
          action.prompt_id.slice(0, 6),
          connection.connectionNonce,
          snapshotCopy.aadVersion,
          snapshotCopy.keyVersion,
          snapshotCopy.nonce,
          snapshotCopy.ciphertext,
          now,
          snapshotExpiresAt,
          now,
          expiresAt,
        );
        const event = this.insertEvent("message_created", localChannelId, messageId, eventId, eventCopy, "hermes_to_app", now, expiresAt, undefined, "needs_input");
        const result = { success: true, message_id: messageId };
        this.insertOutboundResult(requestId, localChannelId, fingerprint, result, expiresAt);
        current.attachment.promptOwnerNonce = action.prompt_id.slice(0, 6);
        current.socket.serializeAttachment(current.attachment);
        return { result, sequence: event.sequence };
      });
    } catch (error) {
      if (!isPromptOutboundRejection(error)) throw error;
      await this.scheduleNextAlarm();
      return genericFailure;
    }
    await this.scheduleNextAlarm();
    if (committed.sequence !== undefined) {
      this.failAtOutboundPoint("after_business_commit");
      await this.deliverStoredEvent(meta, committed.sequence);
      await this.observePromptOwner(connection, action.prompt_id.slice(0,6));
    }
    return committed.result;
  }

  private async handleOutbound(
    requestId: string,
    value: unknown,
    connection?: SocketAttachment,
  ): Promise<unknown> {
    // Frame admission/rate consumption happened before this preparation scope.
    return withCleanupBudget(() => this.withFingerprintPreparation(async () => {
      const lifecycle = this.meta();
    if (lifecycle === null || lifecycle.state !== "ACTIVE") {
      throw new Error("account_access_denied");
    }
    const action = value !== null && typeof value === "object"
      ? value as Record<string, unknown>
      : {};
      if (action.op === "prompt") { return this.handlePromptOutbound(requestId, value, connection);
      }
    if (action.op === "thread_create" || action.op === "thread_rename") {
      return this.handleLinkedThreadOutbound(
        lifecycle,
        requestId,
        action,
        connection,
      );
    }
    const credentials = await this.gatewayCredentials(lifecycle);
      this.assertSameLifecycle(lifecycle);
    if (connection !== undefined && !this.attachmentIsActive(connection)) {
      throw new Error("stale_connection");
    }
    if (action.op === "typing") {
      return this.handleTyping(
        lifecycle,
        action,
        credentials.ownerId,
        connection,
      );
    }
      const fingerprint = await this.fingerprint(
        lifecycle,
        "outbound_action",
        stableJson(value),
        this.outboundRequest(requestId, Date.now())?.fingerprint_key_version ??
          this.fingerprintWriterVersion(),
      );
      this.assertSameLifecycle(lifecycle);
    if (connection !== undefined && !this.attachmentIsActive(connection)) {
      throw new Error("stale_connection");
    }
      const startedAt = Date.now();
      if (typeof action.chat_id === "string") this.purgeBeforeRetainedWrite(startedAt, action.chat_id, true);
      else this.purgeExpiredRowsThrottled(startedAt, true);
      const prior = this.outboundRequest(requestId, startedAt);
    if (prior !== null) {
      try {
        return await this.resolvePriorOutbound(
          lifecycle,
          requestId,
          action,
          fingerprint,
          prior,
          credentials.ownerId,
          connection,
        );
      } finally {
        await this.scheduleNextAlarm();
      }
    }
    if (!this.hasOutboundCapacity()) {
      throw new OutboundCapacityRefused();
    }
      // This is the old reservation boundary. The test fault remains here to
      // prove that a crash now leaves no durable pending row to misread later.
      this.failAtOutboundPoint("after_request_reservation");
      let prepared: PreparedOutbound;
      try {
      prepared = await this.prepareOutbound(
        lifecycle,
        requestId,
        action,
        credentials.ownerId,
        connection,
      );
    } catch (error) {
        if (error instanceof FingerprintPreparationRestart) throw error;
        void error;
        this.assertSameLifecycle(lifecycle);
        throw new Error("outbound_temporarily_unavailable");
      }
      if (typeof action.chat_id === "string") this.purgeBeforeRetainedWrite(Date.now(), action.chat_id, true);
      else this.purgeExpiredRowsThrottled(Date.now(), true);
      let committed: CommittedOutbound;
      try {
      committed = this.commitOutbound(
        lifecycle,
        requestId,
        fingerprint,
        startedAt + this.cloudHistoryAge(),
        prepared,
        classifyOutboundNotification(action),
        connection,
      );
    } catch (error) {
        if (error instanceof FingerprintPreparationRestart) throw error;
        this.assertSameLifecycle(lifecycle);
        if(error instanceof Error && /(?:active_dispatch|retained_byte|retained_event|retained_receipt|channel_retention)_quota_exceeded/.test(error.message))throw new OutboundCapacityRefused();
        throw new Error("outbound_temporarily_unavailable");
      }
    if (committed.businessCommitted) {
      if (prepared.kind === "create" || prepared.kind === "create_media") {
        this.scheduleAutoTitle(lifecycle, prepared.chatId, prepared.messageId);
      }
      this.failAtOutboundPoint("after_business_commit");
    }
    if (!committed.stored) {
      if(committed.admissionRefused===true)throw new OutboundCapacityRefused();
      throw new Error("outbound_temporarily_unavailable");
    }
      await this.scheduleNextAlarm();
    if (committed.eventSequence !== undefined) {
      await this.deliverStoredEvent(lifecycle, committed.eventSequence);
    }
    if (committed.liveEvent !== undefined) {
      this.sendLive(lifecycle, committed.liveEvent);
    }
      return committed.result;
    }));
  }

  private async handleLinkedThreadOutbound(
    lifecycle: MetaRow,
    requestId: string,
    action: Record<string, unknown>,
    connection?: SocketAttachment,
  ): Promise<unknown> {
    if (!this.linkedConnectionIsCurrent(connection)) return genericFailure;
    const credentials = await this.gatewayCredentials(lifecycle);
    this.assertSameLifecycle(lifecycle);
    if (!this.linkedConnectionIsCurrent(connection)) return genericFailure;
    if (action.op === "thread_create") {
      if (!isStockThreadCreateAction(action, credentials.ownerId)) {
        return genericFailure;
      }
    } else if (!isStockThreadRenameAction(action, credentials.ownerId)) {
      return genericFailure;
    }
    const fingerprint = await this.fingerprint(
      lifecycle,
      "outbound_action",
      stableJson(action),
      this.outboundRequest(requestId, Date.now())?.fingerprint_key_version ??
        this.fingerprintWriterVersion(),
    );
    this.assertSameLifecycle(lifecycle);
    if (!this.linkedConnectionIsCurrent(connection)) return genericFailure;
    this.purgeExpiredRowsThrottled(Date.now(), true);
    const prior = this.outboundRequest(requestId, Date.now());
    if (prior !== null) {
      return this.fingerprintMatches(
          prior.fingerprint_hash,
          prior.fingerprint_key_version,
          fingerprint,
        )
        ? parseOutboundResult(prior.result_json)
        : genericFailure;
    }
    return action.op === "thread_create"
      ? this.createLinkedThread(
          lifecycle,
          requestId,
          action,
          fingerprint,
          connection!,
        )
      : this.renameLinkedThread(
          lifecycle,
          requestId,
          action,
          fingerprint,
          connection!,
        );
  }

  private async createLinkedThread(
    lifecycle: MetaRow,
    requestId: string,
    action: StockThreadCreateAction,
    fingerprint: TaggedFingerprint,
    connection: SocketAttachment,
  ): Promise<unknown> {
    const parent = this.rootAuthority(action.chat_id);
    if (
      parent === null ||
      parent.channel.parent_channel_id !== null ||
      this.channelIsEffectivelyArchived(parent)
    ) return genericFailure;
    const childId = crypto.randomUUID();
    const createdAt = Date.now();
    const expiresAt = createdAt + this.cloudHistoryAge();
    await this.waitAtCryptoBarrier("thread_create");
    const committed = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const raced = this.outboundRequest(requestId, Date.now());
      if (raced !== null) {
        return {
          result: this.fingerprintMatches(
              raced.fingerprint_hash,
              raced.fingerprint_key_version,
              fingerprint,
            )
            ? parseOutboundResult(raced.result_json)
            : genericFailure,
          childId: null,
        };
      }
      if (
        !this.linkedConnectionIsCurrent(connection) ||
        !this.channelAuthorityIsCurrent(parent) ||
        !this.conversations().hasCreationRoom() ||
        !this.hasOutboundCapacity()
      ) {
        return { result: genericFailure, childId: null };
      }
      const result = { success: true, thread_id: childId } as const;
      this.conversations().create({ id:childId,root:parent.channel.channel_id,origin:"agent_thread",now:createdAt,title:action.thread_name });
      this.insertOutboundResult(
        requestId,
        parent.channel.channel_id,
        fingerprint,
        result,
        expiresAt,
      );
      return { result, childId };
    });
    await this.scheduleNextAlarm();
    if (committed.childId !== null) {
      this.sendLive(lifecycle, topologyChangedEvent);
    }
    await this.waitAtCryptoBarrier("thread_create_result");
    const current = this.outboundRequest(requestId, Date.now());
    return current !== null &&
        this.fingerprintMatches(
          current.fingerprint_hash,
          current.fingerprint_key_version,
          fingerprint,
        )
      ? parseOutboundResult(current.result_json)
      : genericFailure;
  }

  private async renameLinkedThread(
    lifecycle: MetaRow,
    requestId: string,
    action: StockThreadRenameAction,
    fingerprint: TaggedFingerprint,
    connection: SocketAttachment,
  ): Promise<unknown> {
    const child = this.channelAuthority(action.message_id);
    if (
      child === null ||
      child.channel.parent_channel_id === null ||
      child.route.chatType !== "thread" ||
      (action.chat_id !== child.route.chatId &&
        action.chat_id !== child.channel.channel_id) ||
      (action.metadata.thread_id !== undefined &&
        action.metadata.thread_id !== child.channel.channel_id) ||
      this.channelIsEffectivelyArchived(child)
    ) return genericFailure;
    await this.waitAtCryptoBarrier("thread_rename");
    const result = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const raced = this.outboundRequest(requestId, Date.now());
      if (raced !== null) {
        return {
          result: this.fingerprintMatches(
              raced.fingerprint_hash,
              raced.fingerprint_key_version,
              fingerprint,
            )
            ? parseOutboundResult(raced.result_json)
            : genericFailure,
          changed: false,
        };
      }
      if (
        !this.linkedConnectionIsCurrent(connection) ||
        !this.channelAuthorityIsCurrent(child) ||
        !this.hasOutboundCapacity()
      ) return { result: genericFailure, changed: false };
      const current = this.channel(child.channel.channel_id);
      if (current === null) return { result: genericFailure, changed: false };
      if (
        action.only_if_connector_created === true &&
        (current.connector_title_owned !== 1 ||
          current.connector_initial_name !== current.display_name)
      ) return { result: genericFailure, changed: false };
      if (
        action.only_if_current_name !== undefined &&
        action.only_if_current_name !== current.display_name
      ) return { result: genericFailure, changed: false };
      const ownershipInvalidated = action.only_if_connector_created !== true;
      const changed = action.thread_name !== current.display_name ||
        ownershipInvalidated && current.connector_title_owned !== 0;
      if (changed) {
        const conversation = this.conversations().get(current.channel_id)!;
        this.conversations().setTitle(conversation.root_channel_id,current.channel_id,conversation.revision,action.thread_name,Date.now(),!ownershipInvalidated);

      }
      const accepted = { success: true } as const;
      this.insertOutboundResult(
        requestId,
        current.channel_id,
        fingerprint,
        accepted,
        Date.now() + this.cloudHistoryAge(),
      );
      return { result: accepted, changed };
    });
    await this.scheduleNextAlarm();
    if (result.changed) this.sendLive(lifecycle, topologyChangedEvent);
    return result.result;
  }

  private linkedConnectionIsCurrent(
    connection: SocketAttachment | undefined,
  ): connection is SocketAttachment {
    if (
      connection?.role !== "hermes" ||
      connection.ready !== true ||
      connection.descriptorProfile !== "linked" ||
      !this.attachmentIsActive(connection)
    ) return false;
    const selected = this.readyControlSocket(true);
    return selected !== null &&
      selected.attachment.connectionNonce === connection.connectionNonce &&
      selected.attachment.descriptorProfile === "linked";
  }

  private resolveStockActionAuthority(
    action: Record<string, unknown>,
    ownerId: string,
  ): ChannelAuthority | null {
    const followUp = action.op === "follow_up";
    const session = followUp
      ? parseHermesRelaySessionRoute(action.session_key)
      : null;
    if (followUp && session === null) return null;
    const chatId = session?.chatId ??
      (typeof action.chat_id === "string" ? action.chat_id : null);
    if (chatId === null) return null;
    const metadata = stockRoutingMetadata(action.metadata ?? {}, ownerId);
    if (metadata === null) return null;
    const metadataThread = metadata.thread_id;
    const threadId = session === null
      ? typeof metadataThread === "string" ? metadataThread : null
      : session.threadId;
    if (
      session !== null &&
      (session.ownerId !== null && session.ownerId !== ownerId ||
        metadataThread !== undefined && metadataThread !== session.threadId ||
        typeof action.chat_id === "string" && action.chat_id !== session.chatId)
    ) return null;
    const conversation = threadId === null ? null : this.conversations().route(chatId,threadId);
    const authority = action.op === "get_chat_info" && threadId === null ? this.rootAuthority(chatId)
      : threadId === null ? this.channelAuthority(chatId)
      : conversation === null || conversation.deleted_at !== null ? null : this.channelAuthority(conversation.conversation_id);
    if (authority === null || this.channelIsEffectivelyArchived(authority)) {
      return null;
    }
    if (threadId === null) {
      return authority.channel.parent_channel_id === null &&
          authority.route.chatId === chatId &&
          (session === null || authority.route.chatType === session.kind)
        ? authority
        : null;
    }
    return authority.route.chatType === "thread" &&
        (session === null || session.kind === "thread") &&
        authority.route.chatId === chatId &&
        authority.route.threadId === threadId
      ? authority
      : null;
  }

  private resolveReactionAuthority(
    action: Record<string, unknown>,
    ownerId: string,
  ): ChannelAuthority | null {
    if (!isStockReactionAction(action, ownerId)) return null;
    const supplied = this.channelAuthority(action.chat_id);
    if (supplied === null || this.channelIsEffectivelyArchived(supplied)) {
      return null;
    }
    const familyId = supplied.channel.parent_channel_id ??
      supplied.channel.channel_id;
    const candidates = this.ctx.storage.sql.exec<{ channel_id: string }>(
      `SELECT m.channel_id FROM messages m
       JOIN conversation_scopes c ON c.channel_id = m.channel_id
       WHERE m.message_id = ? AND
         (c.channel_id = ? OR c.parent_channel_id = ?)
       ORDER BY c.ordinal`,
      action.message_id,
      familyId,
      familyId,
    ).toArray();
    if (candidates.length !== 1) return null;
    const authority = this.channelAuthority(candidates[0]!.channel_id);
    return authority !== null && !this.channelIsEffectivelyArchived(authority)
      ? authority
      : null;
  }

  private reactionResolutionIsCurrent(
    resolution: ReactionResolution,
  ): boolean {
    const candidates = this.ctx.storage.sql.exec<{ channel_id: string }>(
      `SELECT m.channel_id FROM messages m
       JOIN conversation_scopes c ON c.channel_id = m.channel_id
       WHERE m.message_id = ? AND
         (c.channel_id = ? OR c.parent_channel_id = ?)
       ORDER BY c.ordinal`,
      resolution.messageId,
      resolution.familyId,
      resolution.familyId,
    ).toArray();
    return candidates.length === 1 &&
      candidates[0]!.channel_id === resolution.channelId;
  }

  private async prepareOutbound(
    lifecycle: MetaRow,
    requestId: string,
    action: Record<string, unknown>,
    ownerId: string,
    connection?: SocketAttachment,
  ): Promise<PreparedOutbound> {
    const operation = action.op;
    const resolvedAuthority = operation === "react"
      ? this.resolveReactionAuthority(action, ownerId)
      : this.resolveStockActionAuthority(action, ownerId);
    const metadataValid = operation === "react"
      ? true
      : isStockOutboundOperationMetadata(action, ownerId, resolvedAuthority?.route.chatType);
    const authority = metadataValid ? resolvedAuthority : null;
    const chatId = authority?.channel.channel_id ?? null;
    const channel = authority?.channel ?? null;
    const rejected = {
      kind: "result" as const,
      chatId,
      channel,
      authority,
      result: genericFailure,
    };
    // Preparation refusals keep wire failures indistinguishable across authority
    // boundaries. Log only fixed reason/key tokens and conservative request IDs.
    const rejectMedia = (reason: "metadata" | "authority" | "shape" | "source" |
      "object_or_recipient" | "upload_action" | "upload_intent" | "message_conflict",
      result: unknown = genericFailure) => {
      cloudLog("mediaAdmission", "blocked", {
        requestId: requestId.length >= 1 && requestId.length <= 64 &&
          !/[^A-Za-z0-9_.-]/.test(requestId) ? requestId : "nonstandard",
        errorType: "Error",
        ...(reason === "metadata" ? { metadataKey: refusedStockMediaMetadataKey(action, ownerId, resolvedAuthority?.route.chatType) } : {}),
        errorCode: result === genericFailure ? "invalid_action" : "unsupported_media_source",
        phase: "preparation", reason,
      });
      return { ...rejected, result };
    };
    if (
      typeof operation !== "string" ||
      chatId === null ||
      channel === null ||
      authority === null
    ) return operation === "send_media"
      ? rejectMedia(metadataValid ? "authority" : "metadata")
      : rejected;
    const reactionResolution = operation === "react"
      ? {
          familyId: authority.channel.parent_channel_id ??
            authority.channel.channel_id,
          messageId: action.message_id as string,
          channelId: authority.channel.channel_id,
        }
      : undefined;
    if (operation === "get_chat_info") {
      return {
        kind: "result",
        chatId,
        channel,
        authority,
        result: {
          success: true,
          chat_info: { name: channel.display_name, type: authority.route.chatType },
        },
      };
    }
    if (operation === "send_media") {
      if (!isStockSendMediaAction(action)) return rejectMedia("shape");
      const sourceMediaId = parseStockMediaSource(
        action.source_url,
        mediaPublicOrigin(this.env),
      );
      const caption = action.content;
      const mediaKind = action.media_kind;
      const messageId = typeof action.message_id === "string"
        ? action.message_id
        : requestId;
      if (!mediaEnvironmentAvailable(this.env) || sourceMediaId === null ||
          typeof caption !== "string" || Array.from(caption).length > MAX_MESSAGE_LENGTH ||
          // `audio` is what stock sends for a non-voice audio file; storage,
          // projection and the app already carry that kind.
          (mediaKind !== "image" && mediaKind !== "video" &&
            mediaKind !== "document" && mediaKind !== "voice" &&
            mediaKind !== "audio") ||
          !isValidMessageId(messageId) ||
          (action.filename !== undefined && typeof action.filename !== "string") ||
          (action.reply_to !== undefined && action.reply_to !== null &&
            !isValidMessageId(action.reply_to))) {
        return rejectMedia("source", { success: false, error: "unsupported_media_source" });
      }
      const object = this.mediaObject(sourceMediaId);
      if (object === null || object.state !== "READY_UNREFERENCED" ||
          object.direction !== "hermes_to_app" || object.expires_at <= Date.now() ||
          !this.hasActivePrivateMediaRecipient(chatId)) {
        return rejectMedia("object_or_recipient", { success: false, error: "unsupported_media_source" });
      }
      const stockAction = this.mediaAction(object.media_action_id);
      if (stockAction === null) return rejectMedia("upload_action");
      const status = await this.mediaStatus(lifecycle, stockAction);
      const intent = status.uploadIntent;
      if (intent === null || status.verifiedSha256 === null ||
          (action.filename !== undefined && action.filename !== intent.filename)) {
        return rejectMedia("upload_intent", { success: false, error: "unsupported_media_source" });
      }
      const ref: StoredMediaRefV1 = {
        mediaId: sourceMediaId,
        kind: mediaKind,
        mime: intent.mime,
        filename: intent.filename,
        size: intent.size,
        sha256: status.verifiedSha256,
      };
      const fallbackText = caption.length === 0
        ? mediaFallbackText(mediaKind)
        : caption;
      const payload: StoredMediaEventPayloadV2 = {
        storageVersion: 2,
        contentKind: "media",
        caption,
        fallbackText,
        rich: {
          textFormat: "plain",
          replyToMessageId: typeof action.reply_to === "string"
            ? action.reply_to
            : null,
          reactions: [],
        },
        media: ref,
      };
      const contentHash = await this.fingerprint(
        lifecycle,
        "message_content",
        stableJson(payload),
        this.message(chatId, messageId)?.fingerprint_key_version ??
          this.fingerprintWriterVersion(),
      );
      this.assertOutboundPreparation(lifecycle, authority, connection);
      const existing = this.message(chatId, messageId);
      const result = { success: true, message_id: messageId };
      if (existing !== null) {
        return existing.direction === "hermes" &&
            this.fingerprintMatches(
              existing.content_hash,
              existing.fingerprint_key_version,
              contentHash,
            )
          ? { kind: "message_match", chatId, channel, authority,
              message: existing, result }
          : rejectMedia("message_conflict");
      }
      const createdAt = Date.now();
      const expiresAt = createdAt + this.cloudHistoryAge();
      const eventId = crypto.randomUUID();
      const encoded = encodeStoredRichPayload(payload);
      const [messageCopy, eventCopy, mediaActionCopy] = await Promise.all([
        this.encrypt(encoded, {
          kind: "message",
          recordId: `${chatId}:${messageId}`,
          direction: "hermes_to_app",
          channelId: chatId,
          messageId,
          eventType: "message_content",
          createdAt,
          expiresAt,
          revision: 1,
        }, "media_payload_v1"),
        this.encrypt(encoded, {
          kind: "event", recordId: eventId, direction: "hermes_to_app",
          channelId: chatId, messageId, eventType: "message_created",
          createdAt, expiresAt, revision: 1,
        }, "media_payload_v1"),
        this.encrypt(JSON.stringify({
          uploadIntent: status.uploadIntent,
          sendIntent: status.sendIntent,
          verifiedSha256: status.verifiedSha256,
          acceptedResult: status.acceptedResult,
        } satisfies MediaActionMetadata), mediaMetadataIdentity(
          stockAction.media_action_id,
          "",
          "",
          stockAction.created_at,
          expiresAt,
          stockAction.revision + 1,
        ), "media_payload_v1"),
      ]);
      return {
        kind: "create_media",
        chatId,
        channel,
        authority,
        messageId,
        mediaId: sourceMediaId,
        mediaObjectRevision: object.revision,
        mediaAction: stockAction,
        mediaActionCopy,
        contentHash,
        messageCopy,
        eventCopy,
        eventId,
        createdAt,
        expiresAt,
      };
    }
    if (
      operation === "send" ||
      (operation === "follow_up" &&
        typeof action.kind === "string" &&
        action.kind.length > 0)
    ) {
      const content = action.content;
      if (typeof content !== "string") return rejected;
      const validContent = operation === "send"
        ? isValidStockOutboundTextContent(content)
        : isValidMessageContent(content);
      if (!validContent) return rejected;
      const messageId = typeof action.message_id === "string"
        ? action.message_id
        : requestId;
      if (
        messageId.length < 1 ||
        messageId.length > MAX_CLIENT_MESSAGE_ID_LENGTH
      ) return rejected;
      const contentHash = await this.fingerprint(
        lifecycle,
        "message_content",
        content,
        this.message(chatId, messageId)?.fingerprint_key_version ??
          this.fingerprintWriterVersion(),
      );
      this.assertOutboundPreparation(lifecycle, authority, connection);
      const existing = this.message(chatId, messageId);
      const result = { success: true, message_id: messageId };
      if (existing !== null) {
        return existing.direction === "hermes" &&
            this.fingerprintMatches(
              existing.content_hash,
              existing.fingerprint_key_version,
              contentHash,
            )
          ? {
              kind: "message_match",
              chatId,
              channel,
              authority,
              message: existing,
              result,
            }
          : rejected;
      }
      const createdAt = Date.now();
      const expiresAt = createdAt + this.cloudHistoryAge();
      const eventId = crypto.randomUUID();
      const payload = encodeStoredRichPayload(
        richPayload(
          content,
          sourceTextFormat(connection),
          { replyToMessageId: null, reactions: [] },
        ),
      );
      const [messageCopy, eventCopy] = await Promise.all([
        this.encrypt(payload, {
          kind: "message",
          recordId: `${chatId}:${messageId}`,
          direction: "hermes_to_app",
          channelId: chatId,
          messageId,
          eventType: "message_content",
          createdAt,
          expiresAt,
          revision: 1,
        }),
        this.encrypt(payload, {
          kind: "event",
          recordId: eventId,
          direction: "hermes_to_app",
          channelId: chatId,
          messageId,
          eventType: "message_created",
          createdAt,
          expiresAt,
          revision: 1,
        }),
      ]);
      await this.waitAtCryptoBarrier("create");
      return {
        kind: "create",
        ...(operation === "send" && typeof Reflect.get((action.metadata ?? {}) as object,"job_id") === "string" ? {jobId:Reflect.get((action.metadata ?? {}) as object,"job_id") as string} : {}),
        chatId,
        channel,
        authority,
        messageId,
        contentHash,
        messageCopy,
        eventCopy,
        eventId,
        createdAt,
        expiresAt,
      };
    }
    if (operation === "react") {
      if (!isStockReactionAction(action, ownerId)) return rejected;
      const existing = this.message(chatId, action.message_id);
      if (!messageHasAvailableContent(existing)) return rejected;
      let currentPayload: StoredRichPayloadV1;
      try {
        currentPayload = this.richPayloadFromDecrypted(await this.decrypt(
          {
            aad_version: existing.aad_version,
            key_version: existing.key_version,
            nonce: existing.nonce,
            ciphertext: existing.ciphertext,
          },
          messageContentIdentity(existing),
        ));
      } catch (error) {
        void error;
        return rejected;
      }
      this.assertOutboundPreparation(lifecycle, authority, connection);
      const afterDecrypt = this.message(chatId, action.message_id);
      if (
        afterDecrypt === null ||
        !this.sameFingerprintMessageMetadata(afterDecrypt, existing) ||
        "contentKind" in currentPayload ||
        currentPayload.rich === null ||
        !Object.hasOwn(currentPayload.rich, "reactions")
      ) return rejected;
      const reactions = [...(currentPayload.rich.reactions ?? [])];
      const present = reactions.some((item) => item.emoji === action.emoji);
      const result = { success: true };
      if ((!action.remove && present) || (action.remove && !present)) {
        return {
          kind: "message_match",
          chatId,
          channel,
          authority,
          message: existing,
          result,
          reactionResolution,
        };
      }
      if (!action.remove && reactions.length >= 32) return rejected;
      const nextReactions = action.remove
        ? reactions.filter((item) => item.emoji !== action.emoji)
        : [...reactions, { actor: "hermes" as const, emoji: action.emoji }]
          .sort((left, right) => left.emoji < right.emoji ? -1 : 1);
      const nextRich: StoredRichSnapshotV1 = {
        ...currentPayload.rich,
        reactions: nextReactions,
      };
      const nextPayload = encodeStoredRichPayload({
        storageVersion: 1,
        fallbackText: currentPayload.fallbackText,
        rich: nextRich,
      });
      const createdAt = Date.now();
      const messageExpiresAt = Math.min(
        existing.expires_at,
        createdAt + this.cloudHistoryAge(),
      );
      const eventExpiresAt = createdAt + this.cloudHistoryAge();
      const eventId = crypto.randomUUID();
      const [messageCopy, eventCopy] = await Promise.all([
        this.encrypt(nextPayload, {
          ...messageContentIdentity(existing),
          expiresAt: messageExpiresAt,
          revision: existing.revision + 1,
        }),
        this.encrypt(nextPayload, {
          kind: "event",
          recordId: eventId,
          direction: existing.direction === "hermes"
            ? "hermes_to_app"
            : "app_to_hermes",
          channelId: chatId,
          messageId: existing.message_id,
          eventType: "message_edited",
          createdAt,
          expiresAt: eventExpiresAt,
          revision: 1,
        }),
      ]);
      await this.waitAtCryptoBarrier("reaction");
      return {
        kind: "edit",
        chatId,
        channel,
        authority,
        message: existing,
        messageId: existing.message_id,
        contentHash: {
          keyVersion: existing.fingerprint_key_version,
          digest: existing.content_hash,
        },
        messageCopy,
        eventCopy,
        eventId,
        createdAt,
        messageExpiresAt,
        eventExpiresAt,
        result,
        direction: existing.direction,
        reactionResolution,
      };
    }
    const editContent = action.content;
    if (
      operation !== "edit" ||
      typeof action.message_id !== "string" ||
      !isValidStockOutboundTextContent(editContent)
    ) return rejected;
    const messageId = action.message_id;
    if (this.ctx.storage.sql.exec("SELECT 1 FROM app_prompts WHERE channel_id = ? AND prompt_message_id = ?", chatId, messageId).toArray().length > 0) return rejected;
    const existing = this.message(chatId, messageId);
    if (existing === null || existing.direction !== "hermes") return rejected;
    const contentHash = await this.fingerprint(
      lifecycle,
      "message_content",
      editContent,
      this.fingerprintWriterVersion(),
      [existing.fingerprint_key_version],
    );
    this.assertOutboundPreparation(lifecycle, authority, connection);
    const afterHash = this.message(chatId, messageId);
    if (
      afterHash === null ||
      !this.sameFingerprintMessageMetadata(afterHash, existing)
    ) {
      return rejected;
    }
    const result = { success: true, message_id: messageId };
    const createdAt = Date.now();
    const messageExpiresAt = Math.min(
      existing.expires_at,
      createdAt + this.cloudHistoryAge(),
    );
    const eventExpiresAt = createdAt + this.cloudHistoryAge();
    const eventId = crypto.randomUUID();
    let priorPayload: StoredRichPayloadV1 | null = null;
    if (messageHasAvailableContent(existing)) {
      const decrypted = await this.decrypt(
        {
          aad_version: existing.aad_version,
          key_version: existing.key_version,
          nonce: existing.nonce,
          ciphertext: existing.ciphertext,
        },
        messageContentIdentity(existing),
      );
      this.assertOutboundPreparation(lifecycle, authority, connection);
      const afterDecrypt = this.message(chatId, messageId);
      if (
        afterDecrypt === null ||
        !this.sameFingerprintMessageMetadata(afterDecrypt, existing)
      ) {
        return rejected;
      }
      priorPayload = this.richPayloadFromDecrypted(decrypted);
      if ("contentKind" in priorPayload) return rejected;
    }
    const nextTextFormat = sourceTextFormat(connection);
    if (
      this.fingerprintMatches(
        existing.content_hash,
        existing.fingerprint_key_version,
        contentHash,
      ) &&
      priorPayload !== null &&
      ((priorPayload.rich === null && nextTextFormat === "plain") ||
        priorPayload.rich?.textFormat === nextTextFormat)
    ) {
      return {
        kind: "message_match",
        chatId,
        channel,
        authority,
        message: existing,
        result,
      };
    }
    const priorRich = priorPayload?.rich ?? null;
    const nextRich: StoredRichSnapshotV1 = {
      textFormat: nextTextFormat,
      ...(priorRich !== null && Object.hasOwn(priorRich, "replyToMessageId")
        ? { replyToMessageId: priorRich.replyToMessageId }
        : {}),
      ...(priorRich !== null && Object.hasOwn(priorRich, "reactions")
        ? { reactions: priorRich.reactions }
        : {}),
    };
    const nextPayload = encodeStoredRichPayload({
      storageVersion: 1,
      fallbackText: editContent,
      rich: nextRich,
    });
    const [messageCopy, eventCopy] = await Promise.all([
      this.encrypt(nextPayload, {
        kind: "message",
        recordId: `${chatId}:${messageId}`,
        direction: "hermes_to_app",
        channelId: chatId,
        messageId,
        eventType: "message_content",
        createdAt: existing.created_at,
        expiresAt: messageExpiresAt,
        revision: existing.revision + 1,
      }),
      this.encrypt(nextPayload, {
        kind: "event",
        recordId: eventId,
        direction: "hermes_to_app",
        channelId: chatId,
        messageId,
        eventType: "message_edited",
        createdAt,
        expiresAt: eventExpiresAt,
        revision: 1,
      }),
    ]);
    await this.waitAtCryptoBarrier("edit");
    return {
      kind: "edit",
      chatId,
      channel,
      authority,
      message: existing,
      messageId,
      contentHash,
      messageCopy,
      eventCopy,
      eventId,
      createdAt,
      messageExpiresAt,
      eventExpiresAt,
      result,
      direction: existing.direction,
    };
  }

  private handleTyping(
    lifecycle: MetaRow,
    action: Record<string, unknown>,
    ownerId: string,
    connection?: SocketAttachment,
  ): unknown {
    const validMetadata = isStockOutboundOperationMetadata(action, ownerId);
    const authority = validMetadata
      ? this.resolveStockActionAuthority(action, ownerId)
      : null;
    const chatId = authority?.channel.channel_id ?? null;
    if (
      chatId === null ||
      authority === null ||
      (action.content !== undefined && typeof action.content !== "string")
    ) {
      this.typingObservability.refuse(
        !validMetadata
          ? "malformed"
          : chatId === null || authority === null
          ? "unknown_channel"
          : "invalid_content",
      );
      return genericFailure;
    }
    // Scope resolution and delivery have no intervening await. Re-reading the
    // same scope adds work without creating a newer authority boundary.
    this.assertSameLifecycle(lifecycle);
    if (connection !== undefined && !this.attachmentIsActive(connection)) throw new Error("stale_connection");
    const event = action.content === ""
      ? {
          version: 1,
          type: "transient_status_clear",
          channelId: chatId,
        }
      : {
          version: 1,
          type: "transient_status",
          channelId: chatId,
          status: typeof action.content === "string" ? "working" : "typing",
          expiresAt: Date.now() + 6_000,
        };
    this.typingObservability.delivered(this.sendLive(lifecycle, event,authority.channel));
    return { success: true };
  }

  private commitOutbound(
    lifecycle: MetaRow,
    requestId: string,
    fingerprint: TaggedFingerprint,
    expiresAt: number,
    prepared: PreparedOutbound,
    notifyClass: NotifyClass,
    connection?: SocketAttachment,
  ): CommittedOutbound {
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      if (connection !== undefined && !this.attachmentIsActive(connection)) {
        return {
          result: genericFailure,
          stored: false,
          businessCommitted: false,
        };
      }
      this.retentionWriteChannel = prepared.chatId;
      this.retentionWriteMessage = "messageId" in prepared ? prepared.messageId : null;
      const now = Date.now();
      const prior = this.outboundRequest(requestId, now);
      if (prior !== null) {
        return {
          result: this.fingerprintMatches(
              prior.fingerprint_hash,
              prior.fingerprint_key_version,
              fingerprint,
            )
            ? parseOutboundResult(prior.result_json)
            : genericFailure,
          stored: true,
          businessCommitted: false,
        };
      }
      this.mutateSql(
        "DELETE FROM outbound_requests WHERE request_id = ? AND expires_at <= ?",
        requestId,
        now,
      );
      if (
        expiresAt <= now ||
        !this.hasOutboundCapacity()
      ) {
        return {
          result: genericFailure,
          stored: false,
          businessCommitted: false,
          ...(!this.hasOutboundCapacity()?{admissionRefused:true as const}:{}),
        };
      }
      let result: unknown = genericFailure;
      let businessCommitted = false;
      let eventSequence: number | undefined;
      let liveEvent: unknown;
      const channelUnchanged = prepared.authority === null ||
        this.channelAuthorityIsCurrent(prepared.authority);
      const reactionUnchanged = prepared.reactionResolution === undefined ||
        this.reactionResolutionIsCurrent(prepared.reactionResolution);
      if (channelUnchanged && reactionUnchanged) {
        if (prepared.kind === "result") {
          result = prepared.result;
          liveEvent = prepared.liveEvent;
        } else if (prepared.kind === "message_match") {
          const current = this.message(
            prepared.message.channel_id,
            prepared.message.message_id,
          );
          if (
            current !== null &&
            this.sameFingerprintMessageMetadata(current, prepared.message)
          ) {
            result = prepared.result;
          }
        } else if (prepared.kind === "create") {
          const current = this.message(prepared.chatId, prepared.messageId);
          if (current !== null) {
            if (
              current.direction === "hermes" &&
              this.fingerprintMatches(
                current.content_hash,
                current.fingerprint_key_version,
                prepared.contentHash,
              )
            ) {
              result = { success: true, message_id: prepared.messageId };
            }
          } else {
            if (!this.hasEventAndByteCapacity(prepared.messageCopy.byteLength + prepared.eventCopy.byteLength, prepared.chatId)) {
              return {result:genericFailure,stored:false,businessCommitted:false,admissionRefused:true};
            }
            if (prepared.jobId !== undefined) this.conversations().attributeFirstCronDelivery(prepared.chatId,prepared.jobId,now);
            this.insertMessage(
              prepared.chatId,
              prepared.messageId,
              "hermes",
              prepared.contentHash,
              prepared.messageCopy,
              prepared.expiresAt,
              prepared.createdAt,
            );
            this.failAtOutboundPoint("during_business_commit");
            const event = this.insertEvent(
              "message_created",
              prepared.chatId,
              prepared.messageId,
              prepared.eventId,
              prepared.eventCopy,
              "hermes_to_app",
              prepared.createdAt,
              prepared.expiresAt,
              undefined,
              notifyClass,
            );
            result = { success: true, message_id: prepared.messageId };
            eventSequence = event.sequence;
            businessCommitted = true;
          }
        } else if (prepared.kind === "create_media") {
          const current = this.message(prepared.chatId, prepared.messageId);
          const media = this.mediaObject(prepared.mediaId);
          const mediaAction = this.mediaAction(
            prepared.mediaAction.media_action_id,
          );
          const mediaRecipientAvailable = this.hasActivePrivateMediaRecipient(prepared.chatId);
          if (!mediaRecipientAvailable) cloudLog("mediaAdmission", "blocked", {
            requestId, errorType: "Error", errorCode: "unsupported_media_source", phase: "commit",
          });
          if (current === null && media !== null &&
              media.revision === prepared.mediaObjectRevision &&
              media.state === "READY_UNREFERENCED" &&
              mediaAction !== null &&
            this.sameFingerprintMediaMetadata(
              mediaAction,
              prepared.mediaAction,
            ) &&
            mediaAction.state === "ready" &&
            mediaRecipientAvailable
          ) {
            if (!this.hasMediaReferenceCapacity(media.plaintext_size)) {
              console.warn(JSON.stringify({event:"outbound_admission_refused",reason:"media_capacity"}));
              return {result:genericFailure,stored:false,businessCommitted:false,admissionRefused:true};
            }
            if (!this.hasEventAndByteCapacity(prepared.messageCopy.byteLength + prepared.eventCopy.byteLength, prepared.chatId)) {
              return {result:genericFailure,stored:false,businessCommitted:false,admissionRefused:true};
            }
            this.insertMessage(prepared.chatId, prepared.messageId, "hermes",
              prepared.contentHash, prepared.messageCopy, prepared.expiresAt,
              prepared.createdAt);
            this.failAtOutboundPoint("during_business_commit");
            const event = this.insertEvent("message_created", prepared.chatId,
              prepared.messageId, prepared.eventId, prepared.eventCopy,
              "hermes_to_app", prepared.createdAt, prepared.expiresAt,
              prepared.mediaId, notifyClass);
            this.mutateSql(
              "DELETE FROM media_links WHERE media_id=? AND link_kind='prepared_action'",
              prepared.mediaId,
            );
            this.mutateSql(
              `INSERT INTO media_links(media_id,link_kind,link_id,expires_at)
               VALUES (?,'app_event',?,?)`,
              prepared.mediaId,
              prepared.eventId,
              prepared.expiresAt,
            );
            this.mutateSql(
              `UPDATE media_objects SET state='READY_REFERENCED',expires_at=?,
               revision=revision+1 WHERE media_id=? AND revision=?`,
              prepared.expiresAt,
              prepared.mediaId,
              prepared.mediaObjectRevision,
            );
            this.mutateSql(
              `UPDATE media_actions SET expires_at=?,aad_version=?,key_version=?,
               nonce=?,ciphertext=?,revision=revision+1
               WHERE media_id=? AND revision=? AND state='ready'`,
              prepared.expiresAt,
              prepared.mediaActionCopy.aadVersion,
              prepared.mediaActionCopy.keyVersion,
              prepared.mediaActionCopy.nonce,
              prepared.mediaActionCopy.ciphertext,
              prepared.mediaId,
              prepared.mediaAction.revision,
            );
            result = { success: true, message_id: prepared.messageId };
            eventSequence = event.sequence;
            businessCommitted = true;
          }
        } else {
          const current = this.message(prepared.chatId, prepared.messageId);
          if (
            current !== null &&
            this.sameFingerprintMessageMetadata(current, prepared.message)
          ) {
            if (!this.hasEventAndByteCapacity(prepared.messageCopy.byteLength + prepared.eventCopy.byteLength - encryptedStoredBytes(current), prepared.chatId)) {
              return {result:genericFailure,stored:false,businessCommitted:false,admissionRefused:true};
            }
            const changed = this.mutateSql(
              `UPDATE messages SET content_hash = ?, fingerprint_key_version = ?, key_version = ?, nonce = ?,
                   ciphertext = ?, aad_version = ?, expires_at = ?, revision = ?
               WHERE channel_id = ? AND message_id = ? AND direction = ?
                 AND revision = ? AND content_hash = ? AND fingerprint_key_version = ?`,
              prepared.contentHash.digest,
              prepared.contentHash.keyVersion,
              prepared.messageCopy.keyVersion,
              prepared.messageCopy.nonce,
              prepared.messageCopy.ciphertext,
              prepared.messageCopy.aadVersion,
              prepared.messageExpiresAt,
              prepared.message.revision + 1,
              prepared.chatId,
              prepared.messageId,
              prepared.direction,
              prepared.message.revision,
              prepared.message.content_hash,
              prepared.message.fingerprint_key_version,
            );
            changed.toArray();
            if (changed.affectedRows > 0) {
              this.failAtOutboundPoint("during_business_commit");
              const event = this.insertEvent(
                "message_edited",
                prepared.chatId,
                prepared.messageId,
                prepared.eventId,
                prepared.eventCopy,
                prepared.direction === "hermes"
                  ? "hermes_to_app"
                  : "app_to_hermes",
                prepared.createdAt,
                prepared.eventExpiresAt,
              );
              result = prepared.result;
              eventSequence = event.sequence;
              businessCommitted = true;
            }
          }
        }
      }
      this.insertOutboundResult(
        requestId,
        prepared.chatId,
        fingerprint,
        result,
        expiresAt,
      );
      return {
        result,
        stored: true,
        businessCommitted,
        eventSequence,
        liveEvent,
      };
    });
  }

  private assertOutboundPreparation(
    lifecycle: MetaRow,
    authority: ChannelAuthority,
    connection?: SocketAttachment,
  ): void {
    this.assertSameLifecycle(lifecycle);
    if (connection !== undefined && !this.attachmentIsActive(connection)) {
      throw new Error("stale_connection");
    }
    if (!this.channelAuthorityIsCurrent(authority)) {
      throw new Error("channel_not_found");
    }
  }

  private async resolvePriorOutbound(
    lifecycle: MetaRow,
    requestId: string,
    action: Record<string, unknown>,
    fingerprint: TaggedFingerprint,
    prior: OutboundRequestRow,
    ownerId: string,
    connection?: SocketAttachment,
  ): Promise<unknown> {
    if (
      !this.fingerprintMatches(
        prior.fingerprint_hash,
        prior.fingerprint_key_version,
        fingerprint,
      )
    ) return genericFailure;
    if (!isLegacyOutboundPlaceholder(prior)) {
      return parseOutboundResult(prior.result_json);
    }
    if (!isStockOutboundOperationMetadata(action, ownerId)) {
      throw new Error("legacy_outbound_outcome_unknown");
    }
    const operation = action.op;
    const content = action.content;
    if (typeof content !== "string") {
      throw new Error("legacy_outbound_outcome_unknown");
    }
    const chatId = operation === "follow_up"
      ? this.resolveStockActionAuthority(action, ownerId)?.channel.channel_id ??
        null
      : typeof action.chat_id === "string"
        ? action.chat_id
        : null;
    if (!(
      (operation === "send" ||
        (operation === "follow_up" &&
          typeof action.kind === "string" &&
          action.kind.length > 0)) &&
      chatId !== null &&
      (operation === "send"
        ? isValidStockOutboundTextContent(content)
        : isValidMessageContent(content))
    )) throw new Error("legacy_outbound_outcome_unknown");
    const messageId = typeof action.message_id === "string"
      ? action.message_id
      : requestId;
    if (
      messageId.length < 1 ||
      messageId.length > MAX_CLIENT_MESSAGE_ID_LENGTH
    ) throw new Error("legacy_outbound_outcome_unknown");
    const contentHash = await this.fingerprint(
      lifecycle,
      "message_content",
      content,
      this.message(chatId, messageId)?.fingerprint_key_version ??
        this.fingerprintWriterVersion(),
    );
    this.assertSameLifecycle(lifecycle);
    if (connection !== undefined && !this.attachmentIsActive(connection)) {
      throw new Error("stale_connection");
    }
    const existing = this.message(chatId, messageId);
    if (
      existing === null ||
      existing.direction !== "hermes" ||
      !this.fingerprintMatches(
        existing.content_hash,
        existing.fingerprint_key_version,
        contentHash,
      )
    ) throw new Error("legacy_outbound_outcome_unknown");
    const result = { success: true, message_id: messageId };
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      if (connection !== undefined && !this.attachmentIsActive(connection)) {
        throw new Error("stale_connection");
      }
      const currentRequest = this.outboundRequest(requestId, Date.now());
      const currentMessage = this.message(chatId, messageId);
      if (
        currentRequest === null ||
        !this.fingerprintMatches(
          currentRequest.fingerprint_hash,
          currentRequest.fingerprint_key_version,
          fingerprint,
        ) ||
        !isLegacyOutboundPlaceholder(currentRequest) ||
        currentMessage === null ||
        !this.sameFingerprintMessageMetadata(currentMessage, existing)
      ) {
        if (
          currentRequest !== null &&
          this.fingerprintMatches(
            currentRequest.fingerprint_hash,
            currentRequest.fingerprint_key_version,
            fingerprint,
          ) &&
          !isLegacyOutboundPlaceholder(currentRequest)
        ) return parseOutboundResult(currentRequest.result_json);
        throw new Error("legacy_outbound_outcome_unknown");
      }
      const changed = this.mutateSql(
        `UPDATE outbound_requests SET channel_id = ?, result_json = ?
         WHERE request_id = ? AND fingerprint_hash = ? AND fingerprint_key_version = ? AND result_json = ?
           AND channel_id IS NULL AND expires_at > ?`,
        chatId,
        JSON.stringify(result),
        requestId,
        currentRequest.fingerprint_hash,
        currentRequest.fingerprint_key_version,
        currentRequest.result_json,
        Date.now(),
      );
      changed.toArray();
      if (changed.affectedRows < 1) {
        throw new Error("legacy_outbound_outcome_unknown");
      }
      return result;
    });
  }

  private outboundRequest(
    requestId: string,
    now: number,
  ): OutboundRequestRow | null {
    const row = this.ctx.storage.sql
      .exec<OutboundRequestRow>(
        `SELECT channel_id, fingerprint_hash, fingerprint_key_version, result_json, expires_at
         FROM outbound_requests WHERE request_id = ? AND expires_at > ?`,
        requestId,
        now,
      )
      .toArray()[0] ?? null;
    if (row !== null) {
      const result = parseOutboundResult(row.result_json);
      if (result !== null && typeof result === "object" && Object.keys(result).length === 2 &&
          Reflect.get(result, "success") === true && typeof Reflect.get(result, "thread_id") === "string" &&
          this.channel(Reflect.get(result, "thread_id") as string) === null) {
        return { ...row, result_json: JSON.stringify(genericFailure) };
      }
    }
    return row;
  }

  private outboundRequestCount(): number {
    return budgetSql(this.ctx.storage.sql)
      .exec<{ count: number }>(
        `SELECT (SELECT COUNT(*) FROM outbound_requests) + (SELECT COUNT(*) FROM app_prompts) AS count`,
      )
      .one().count;
  }

  private insertOutboundResult(
    requestId: string,
    channelId: string | null,
    fingerprint: TaggedFingerprint,
    result: unknown,
    expiresAt: number,
  ): void {
    this.retentionWriteChannel = channelId;
    fingerprint = this.writeFingerprint(fingerprint);
    this.fingerprintSideEffect();
    // Old provisional rows used NULL before they knew a channel. Final rows use
    // an empty value when there is no channel, so legacy uncertainty stays clear.
    this.mutateSql(
      `INSERT INTO outbound_requests
       (request_id, channel_id, fingerprint_hash, fingerprint_key_version, result_json, expires_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
      requestId,
      channelId ?? "",
      fingerprint.digest,
      fingerprint.keyVersion,
      JSON.stringify(result),
      expiresAt,
    );
    this.cleanup().recordOutbound(channelId ?? "",requestId,Date.now());
  }

  private insertMessage(
    channelId: string,
    messageId: string,
    direction: "user" | "hermes",
    contentHash: TaggedFingerprint,
    encrypted: EncryptedContent,
    expiresAt: number,
    createdAt: number,
  ): void {
    let conversation = this.conversations().get(channelId);
    const createdConversation = conversation === null;
    const context = this.conversationContext.getStore();
    if (context?.id === channelId && conversation === null && context.allowCreate) {
      this.assertRootMessageIdentityAvailable(context.root,channelId,messageId);
      this.assertConversationProfileContext();
      const root = this.transportChannel(context.root);
      if (root === null || root.parent_channel_id !== null || root.archived !== 0) throw new Error("channel_not_found");
      conversation = this.conversations().create({ id:channelId,root:context.root,origin:"user",now:context.createdAt });
    }
    if (conversation !== null && conversation.deleted_at !== null) throw new Error("conversation_deleted");
    if (createdConversation && conversation !== null && direction === "user") {
      const enabled = context?.chatNamingEnabled !== false;
      this.conversations().rememberAutoTitleUser(channelId,messageId,enabled);
      autoTitleLog("observed", "app_preference", undefined, enabled);
    }
    if (direction === "user" && conversation !== null) this.assertRootMessageIdentityAvailable(conversation.root_channel_id,channelId,messageId);
    this.retentionWriteChannel = channelId;
    this.retentionWriteMessage = messageId;
    contentHash = this.writeFingerprint(contentHash);
    this.fingerprintSideEffect();
    this.mutateSql(
      `INSERT INTO messages
       (channel_id, message_id, direction, content_hash, fingerprint_key_version, aad_version, key_version, nonce,
        ciphertext, expires_at, created_at, revision)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)`,
      channelId,
      messageId,
      direction,
      contentHash.digest,
      contentHash.keyVersion,
      encrypted.aadVersion,
      encrypted.keyVersion,
      encrypted.nonce,
      encrypted.ciphertext,
      expiresAt,
      createdAt,
    );
  }

  private insertQueue(
    bufferId: string,
    channelId: string,
    messageId: string,
    encrypted: EncryptedContent,
    expiresAt: number,
    createdAt: number,
  ): void {
    this.retentionWriteChannel = channelId;
    this.retentionWriteMessage = messageId;
    this.history().assertQueueRoom(channelId);
    this.mutateSql(
      `INSERT INTO inbound_queue
       (buffer_id, channel_id, client_message_id, aad_version, direction,
        key_version, nonce,
        ciphertext, expires_at, created_at, revision)
       VALUES (?, ?, ?, ?, 'app_to_hermes', ?, ?, ?, ?, ?, 1)`,
      bufferId,
      channelId,
      messageId,
      encrypted.aadVersion,
      encrypted.keyVersion,
      encrypted.nonce,
      encrypted.ciphertext,
      expiresAt,
      createdAt,
    );
  }

  private insertEvent(
    type: AppEventType,
    channelId: string,
    messageId: string,
    eventId: string,
    encrypted: EncryptedContent,
    direction: "app_to_hermes" | "hermes_to_app",
    createdAt: number,
    expiresAt: number,
    mediaId?: string,
    notifyClass: NotifyClass = "final",
  ): { sequence: number } {
    this.retentionWriteChannel = channelId;
    this.retentionWriteMessage = messageId;
    if (direction === "app_to_hermes" || type === "message_edited") {
      notifyClass = "silent";
    }
    const now = Date.now();

    const recipients = this.ctx.storage.sql
      .exec<{
        device_id: string;
        device_generation: string;
        capability_revision: number;
        capability_names: string;
      }>(
        `SELECT device_id,device_generation,capability_revision,capability_names FROM devices
         WHERE revoked_at IS NULL AND expires_at > ? ORDER BY created_at, device_id`,
        createdAt,
      )
      .toArray().filter(device => this.conversations().get(channelId)?.legacy_channel_id !== null ||
        parseStoredOptionalCapabilities(device.capability_names).includes("conversation_threads"));
    this.mutateSql(
      `INSERT INTO app_events
       (event_id, created_at, event_type, channel_id, message_id, key_version,
        nonce, ciphertext, expires_at, snapshot_count, revision, direction,
        aad_version)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)`,
      eventId,
      createdAt,
      type,
      channelId,
      messageId,
      encrypted.keyVersion,
      encrypted.nonce,
      encrypted.ciphertext,
      expiresAt,
      recipients.length,
      direction,
      encrypted.aadVersion,
    );
    const sequence = this.ctx.storage.sql
      .exec<{ sequence: number }>("SELECT last_insert_rowid() AS sequence")
      .one().sequence;
    const storedMessage = this.message(channelId,messageId);
    this.history().add(sequence,channelId,encrypted.byteLength+(storedMessage===null?0:encryptedStoredBytes(storedMessage)));
    for (const recipient of recipients) {
      this.mutateSql(
        `INSERT INTO event_recipients
         (event_sequence,device_id,acknowledged,device_generation,
          capability_revision_at_event,responsibility,disposition,media_id,
          disposition_size,disposition_sha256,disposition_reason)
         VALUES (?,?,0,?,?,?,NULL,?,NULL,NULL,NULL)`,
        sequence,
        recipient.device_id,
        recipient.device_generation,
        recipient.capability_revision,
        mediaId !== undefined && parseStoredOptionalCapabilities(
          recipient.capability_names,
        ).includes("private_media") ? "media_required" : "fallback_only",
        mediaId ?? null,
      );
      if (notifyClass !== "silent") this.mutateSql(
        `INSERT INTO push_deliveries
         (event_sequence, device_id, attempt_count, next_attempt_at,
          expires_at, target_revision, lease_id, lease_until)
         SELECT ?, r.device_id, 0, MIN(?, MAX(?, COALESCE((SELECT not_before FROM push_provider_admission WHERE provider=r.provider),0))), ?, r.token_revision, NULL, 0
         FROM device_push_registrations r
         JOIN devices d ON d.device_id = r.device_id
         WHERE r.device_id = ? AND (r.provider IN ('fcm','unifiedpush') OR (r.provider='apns' AND r.registered_at IS NOT NULL))
           AND r.token_revision = d.push_revision
           AND d.revoked_at IS NULL AND d.expires_at > ?`,
        sequence,
        expiresAt,
        now + (notifyClass === "final" ? FINAL_WAKE_DEBOUNCE_MS : 0),
        expiresAt,
        recipient.device_id,
        createdAt,
      );
    }
    if (direction === "hermes_to_app" && type === "message_created") {
      if (this.pendingPushSupersessions === null) throw new Error("retention_transaction_missing");
      if (sequence > (this.pendingPushSupersessions.get(channelId)?.sequence ?? 0)) {
        this.pendingPushSupersessions.set(channelId, { sequence, messageId });
      }
    }
    if (recipients.length > 0 && !recipients.some(recipient => {
      const device = this.device(recipient.device_id);
      return device !== null && device.expires_at > now + DEVICE_RETENTION_MS - INACTIVE_DEVICE_MS;
    })) this.cleanup().wake(now + 1000);
    if (notifyClass === "silent") return { sequence };
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE") {
      throw new Error("gateway_not_initialized");
    }
    const payload = buildWakePayload({
      gatewayId: meta.gateway_id,
      channelId,
      eventId,
      sequence,
    });
    this.mutateSql(
      `INSERT INTO push_dispatches (sequence, payload_json, expires_at)
       VALUES (?, ?, ?)`,
      sequence,
      JSON.stringify(payload),
      expiresAt,
    );
    return { sequence };
  }

  private async deliverStoredEvent(
    meta: MetaRow,
    sequence: number,
  ): Promise<void> {
    if (!this.operationServingAvailable()) return;
    return this.withOperationServing(async () => {
    try {
      this.assertSameLifecycle(meta);
    } catch (error) {
      void error;
      return;
    }
    const row = this.ctx.storage.sql
      .exec<EventRow>(
        `SELECT sequence, created_at, event_id, event_type, channel_id,
                message_id, direction, aad_version, key_version, nonce,
                ciphertext, expires_at, snapshot_count, revision
         FROM app_events WHERE sequence = ? AND expires_at > ?`,
        sequence,
        Date.now(),
      )
      .toArray()[0];
      if (row === undefined) return;
      let stored: StoredAppEvent;
    try {
      stored = await this.eventFromRow(meta, row);
    } catch (error) {
      void error;
      return;
    }
      for (const socket of this.ctx.getWebSockets("app")) {
        const attachment = socket.deserializeAttachment() as
          | SocketAttachment
          | null;
      if (
        attachment?.role !== "app" ||
        attachment?.deviceId === undefined ||
        attachment.accountId !== meta.account_id ||
        attachment.accountGeneration !== meta.account_generation ||
        attachment.gatewayId !== meta.gateway_id ||
        attachment.gatewayGeneration !== meta.gateway_generation ||
        !this.attachmentIsActive(attachment) ||
        !this.eventMaySend(sequence, row, attachment.deviceId, meta)
      ) {
        continue;
      }
      if (attachment.appProtocolVersion !== 3 && this.conversations().get(row.channel_id)?.legacy_channel_id === null) continue;
      try {
        const socketStored = "contentKind" in stored.payload &&
            stored.payload.contentKind === "media"
          ? await this.eventFromRow(meta, row, attachment.deviceId)
          : stored;
        const event = attachment.appProtocol === "rich"
          ? projectAppEvent(
              socketStored,
              2,
              attachment.acceptedCapabilities ?? [],
            )
          : projectAppEvent(socketStored, 1);
        this.assertOperationServing();
        socket.send(boundedAppJsonLine({ type: "event", event:attachment.appProtocolVersion === 3 ? projectConversationEvent(socketStored,attachment.acceptedCapabilities ?? [],this.conversations().descriptor(meta.gateway_id,this.conversations().get(row.channel_id)!)) : event }));
      } catch (error) {
        void error;
        socket.close(1011, "socket_error");
      }
      }
    }, "delivery");
  }

  /** Returns how many app sockets received the event and how many current
   * sockets could not render it, for typing observability. */
  private sendLive(meta: MetaRow, event: unknown, resolvedChannel?: ChannelRow): TypingDelivery {
    const delivery = { recipients: 0, filtered: 0 };
    try {
      this.assertSameLifecycle(meta);
    } catch (error) {
      void error;
      return delivery;
    }
    for (const socket of this.ctx.getWebSockets("app")) {
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
      if (
        attachment?.role !== "app" ||
        attachment?.deviceId === undefined ||
        attachment.accountId !== meta.account_id ||
        attachment?.accountGeneration !== meta.account_generation ||
        attachment.gatewayId !== meta.gateway_id ||
        attachment.gatewayGeneration !== meta.gateway_generation ||
        !this.attachmentIsActive(attachment) ||
        !this.deviceIsActive(attachment.deviceId)
      ) {
        continue;
      }
      try {
        this.assertSameLifecycle(meta);
        this.assertActiveDevice(attachment.deviceId);
      } catch (error) {
        void error;
        socket.close(4404, "device_not_found");
        continue;
      }
      try {
        const topology = event !== null && typeof event === "object" &&
          Reflect.get(event, "type") === "topology_changed";
        const scopeId = event !== null && typeof event === "object" ? Reflect.get(event,"channelId") : undefined;
        // Typing already resolved this scope synchronously, with no intervening await.
        const conversation = typeof scopeId !== "string" ? null
          : resolvedChannel !== undefined && resolvedChannel.channel_id === scopeId && resolvedChannel.conversation_root_channel_id != null
            ? {root_channel_id:resolvedChannel.conversation_root_channel_id,conversation_id:scopeId,
                legacy_channel_id:resolvedChannel.conversation_legacy_channel_id,deleted_at:null}
            : this.conversations().get(scopeId);
        const virtual = conversation?.legacy_channel_id === null;
        const projected = attachment.appProtocolVersion === 3
          ? topology ? {version:2,type:"topology_changed",topologyRevision:this.conversations().topologyRevision()}
            : conversation === null || conversation.deleted_at !== null || !attachment.acceptedCapabilities?.includes("transient_status") ? null
              : {...event as object,version:2,channelId:conversation.root_channel_id,conversationId:conversation.conversation_id}
          : virtual ? null : attachment.appProtocol === "rich"
          ? topology
            ? attachment.acceptedCapabilities?.includes("linked_threads")
              ? event
              : null
            : attachment.acceptedCapabilities?.includes("transient_status")
              ? event
              : null
          : topology ? null : legacyTypingProjection(event);
        if (projected !== null) {
          this.assertOperationServing();
          socket.send(boundedAppJsonLine({ type: "live", event: projected }));
          delivery.recipients++;
        } else {
          delivery.filtered++;
        }
      } catch (error) {
        void error;
        socket.close(1011, "socket_error");
      }
    }
    return delivery;
  }

  private async drainReadyHermesSockets(): Promise<void> {
    if (!this.operationServingAvailable()) return;
    return this.withOperationServing(async () => {
      for (const socket of this.ctx.getWebSockets("hermes")) {
        const attachment = socket.deserializeAttachment() as
          | SocketAttachment
          | null;
      if (attachment?.ready === true && attachment.bufferedOnly !== true) {
        await this.drainOne(socket);
      }
      }
    }, "delivery");
  }

  private currentHermesAttachment(
    socket: WebSocket,
    connectionNonce: string,
  ): SocketAttachment | null {
    const current = this.currentHermesConnection(socket, connectionNonce);
    return current?.ready === true ? current : null;
  }

  private currentHermesConnection(
    socket: WebSocket,
    connectionNonce: string,
  ): SocketAttachment | null {
    const current = socket.deserializeAttachment() as SocketAttachment | null;
    return current?.role === "hermes" &&
        current.authenticated === true &&
        current.connectionNonce === connectionNonce &&
        this.attachmentIsActive(current)
      ? current
      : null;
  }

  private releaseActiveBuffer(
    socket: WebSocket,
    connectionNonce: string,
    bufferId: string,
  ): boolean {
    const current = this.currentHermesAttachment(socket, connectionNonce);
    if (current === null || current.activeBufferId !== bufferId) return false;
    current.activeBufferId = undefined;
    socket.serializeAttachment(current);
    return true;
  }

  private queueItemExists(bufferId: string): boolean {
    return this.ctx.storage.sql.exec<{ present: number }>(
      `SELECT 1 AS present FROM inbound_queue
       WHERE buffer_id = ? AND expires_at > ?`,
      bufferId,
      Date.now(),
    ).toArray()[0] !== undefined;
  }

  private async drainOne(socket: WebSocket): Promise<void> {
    let attachment = socket.deserializeAttachment() as SocketAttachment | null;
    if (attachment?.ready !== true || attachment.bufferedOnly === true) return;
    if (!this.attachmentIsActive(attachment)) return;
    if (attachment.activeBufferId !== undefined) {
      if (this.queueItemExists(attachment.activeBufferId)) return;
      if (!this.releaseActiveBuffer(
        socket,
        attachment.connectionNonce,
        attachment.activeBufferId,
      )) return;
      attachment = socket.deserializeAttachment() as SocketAttachment | null;
      if (attachment?.ready !== true || attachment.bufferedOnly === true ||
          !this.attachmentIsActive(attachment)) return;
    }
    const head = await this.queueHead();
    const meta = this.meta();
    if (
      head === null ||
      meta === null ||
      meta.state !== "ACTIVE" ||
      !this.attachmentIsActive(attachment)
    ) return;
    if (attachment.activeBufferId === head.buffer_id) return;
    const credentials = await this.gatewayCredentials(meta);
    const currentHead = this.ctx.storage.sql
      .exec<{ revision: number; expires_at: number }>(
        `SELECT revision, expires_at FROM inbound_queue WHERE buffer_id = ?`,
        head.buffer_id,
      )
      .toArray()[0];
    const currentAuthority = this.channelAuthority(head.channel_id);
    const currentChannel = currentAuthority?.channel ?? null;
    const currentAttachment = socket.deserializeAttachment() as
      | SocketAttachment
      | null;
    if (
      currentHead === undefined ||
      currentHead.revision !== head.revision ||
      currentHead.expires_at !== head.expires_at ||
      currentHead.expires_at <= Date.now() ||
      currentChannel === null ||
      currentChannel.revision !== head.channel_revision ||
      currentAuthority === null ||
      !this.channelAuthorityIsCurrent(currentAuthority) ||
      currentAttachment?.role !== "hermes" ||
      currentAttachment.ready !== true ||
      currentAttachment.bufferedOnly === true ||
      currentAttachment.activeBufferId !== undefined ||
      !this.attachmentIsActive(currentAttachment)
    ) return;
    const mediaUrl = "contentKind" in head.payload && head.payload.contentKind === "media"
      ? this.mediaUrlForQueue(head.payload.media.mediaId, head.buffer_id) : undefined;
    if ("contentKind" in head.payload &&
        head.payload.contentKind === "prompt_response") {
      const response = head.payload.promptResponse;
      const row = this.prompt(response.prompt_id);
      const answer = this.answerForPrompt(response.prompt_id);
      if (row === null || row.snapshot_expires_at <= Date.now() || row.state !== "submitted" ||
          row.owner_evidence === "different" ||
          (currentAttachment.promptOwnerNonce !== undefined && currentAttachment.promptOwnerNonce !== row.owner_nonce) ||
          answer === null || answer.buffer_id !== head.buffer_id ||
          answer.control_message_id !== head.client_message_id || answer.option_id !== response.option_id ||
          answer.prompt_message_id !== response.prompt_message_id) return;
      const deliveries = promptDeliveryConnections(answer.delivery_connection_nonces_json);
      const nextDeliveries = [...deliveries.filter((nonce) => nonce !== currentAttachment.connectionNonce),
        currentAttachment.connectionNonce].slice(-MAX_PROMPT_DELIVERY_CONNECTIONS);
      const changed = this.mutateSql(`UPDATE app_prompt_answers SET delivery_connection_nonces_json = ?, revision = revision + 1
        WHERE answer_id = ? AND revision = ?`, JSON.stringify(nextDeliveries), answer.answer_id, answer.revision);
      changed.toArray();
      if (changed.affectedRows !== 1) return;
    }
    currentAttachment.activeBufferId = head.buffer_id;
    socket.serializeAttachment(currentAttachment);

    this.assertOperationServing();
    this.rememberAutoTitleSample(head.channel_id, head.client_message_id, head.payload.fallbackText, head.expires_at);

    socket.send(jsonLine(hermesInboundFrame({
      route: currentAuthority.route, channelName: currentChannel.display_name,
      chatTopic: currentAuthority.route.threadId === null ? null : this.conversations().get(head.channel_id)?.title ?? null,
      ownerId: credentials.ownerId, messageId: head.client_message_id,
      payload: head.payload, bufferId: head.buffer_id,
      mediaUrl,
    })));
  }

  private mediaUrlForQueue(mediaId: string, bufferId: string): string {
    const present = this.ctx.storage.sql.exec<{ present: number }>(
      `SELECT 1 AS present FROM media_links l JOIN media_objects o
       ON o.media_id=l.media_id WHERE l.media_id=?
       AND l.link_kind='inbound_queue' AND l.link_id=?
       AND o.state='READY_REFERENCED' AND o.expires_at>?`,
      mediaId,
      bufferId,
      Date.now(),
    ).toArray()[0];
    const origin = mediaPublicOrigin(this.env);
    if (present === undefined || origin === null) {
      throw new Error("media_source_unavailable");
    }
    return `${origin}/relay/media/${mediaId}`;
  }

  private advanceConversationDispatch(id: string): void {
    const bucket = this.conversations().bucket(id);
    this.mutateSql("UPDATE dispatch_fairness SET last_channel_id=? WHERE singleton=1",bucket);
    this.mutateSql("INSERT INTO conversation_dispatch_cursors VALUES(?,?) ON CONFLICT(channel_id) DO UPDATE SET last_conversation_id=excluded.last_conversation_id",bucket,id);
  }

  private async queueHead(): Promise<QueueHead | null> {
    const lifecycle = this.meta();
    if (lifecycle === null || lifecycle.state !== "ACTIVE") return null;
    const row =
      this.conversations().queueHead<QueueRow>(Date.now());
    if (row === null) return null;
    const decrypted = await this.decrypt(row, {
      kind: "inbound",
      recordId: row.buffer_id,
      direction: row.direction,
      channelId: row.channel_id,
      messageId: row.client_message_id,
      eventType: "inbound_message",
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      revision: row.revision,
    });
    this.assertSameLifecycle(lifecycle);
    const current = this.ctx.storage.sql
      .exec<QueueMetadataRow>(
        `SELECT buffer_id, channel_id, client_message_id, aad_version,
                direction, key_version, nonce, ciphertext, expires_at,
                created_at, revision
         FROM inbound_queue WHERE buffer_id = ?`,
        row.buffer_id,
      )
      .toArray()[0];
    const authority = this.channelAuthority(row.channel_id);
    const channel = authority?.channel ?? null;
    if (
      current === undefined ||
      !sameQueueMetadata(current, row) ||
      current.expires_at <= Date.now() ||
      channel === null ||
      channel.revision !== row.channel_revision ||
      authority === null ||
      !this.channelAuthorityIsCurrent(authority)
    ) {
      return null;
    }
    return { ...row, payload: this.inboundPayloadFromDecrypted(decrypted) };
  }

  private async queueItem(bufferId: string): Promise<QueueHead | null> {
    const lifecycle = this.meta();
    if (lifecycle === null || lifecycle.state !== "ACTIVE") return null;
    const row = this.conversations().queueItem<QueueRow>(bufferId,Date.now());
    if (row === null) return null;
    const decrypted = await this.decrypt(row, {
      kind: "inbound",
      recordId: row.buffer_id,
      direction: row.direction,
      channelId: row.channel_id,
      messageId: row.client_message_id,
      eventType: "inbound_message",
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      revision: row.revision,
    });
    this.assertSameLifecycle(lifecycle);
    const current = this.ctx.storage.sql.exec<QueueMetadataRow>(
      `SELECT buffer_id, channel_id, client_message_id, aad_version,
              direction, key_version, nonce, ciphertext, expires_at,
              created_at, revision
       FROM inbound_queue WHERE buffer_id = ?`,
      row.buffer_id,
    ).toArray()[0];
    if (
      current === undefined ||
      !sameQueueMetadata(current, row) ||
      current.expires_at <= Date.now()
    ) return null;
    return { ...row, payload: this.inboundPayloadFromDecrypted(decrypted) };
  }

  private async eventFromRow(
    meta: MetaRow,
    row: EventRow,
    deviceId?: string,
  ): Promise<StoredAppEvent> {
    const decrypted = await this.decrypt(row, {
      kind: "event",
      recordId: row.event_id,
      direction: row.direction,
      channelId: row.channel_id,
      messageId: row.message_id,
      eventType: row.event_type,
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      revision: row.revision,
    });
    this.assertSameLifecycle(meta);
    const current = this.event(row.sequence);
    if (
      current === null ||
      !sameEventMetadata(current, row) ||
      current.expires_at <= Date.now() ||
      this.channel(row.channel_id) === null
    ) {
      throw new Error("retained_content_unavailable");
    }
    if (deviceId !== undefined) {
      this.assertActiveDevice(deviceId);
      const recipient = this.ctx.storage.sql
        .exec<EventRecipientRow>(
          `SELECT * FROM event_recipients
           WHERE event_sequence = ? AND device_id = ? AND acknowledged = 0
             AND event_sequence>(SELECT last_ack_cursor FROM devices WHERE device_id=event_recipients.device_id)`,
          row.sequence,
          deviceId,
        )
        .toArray()[0];
      if (recipient === undefined) {
      throw new Error("retained_content_unavailable");
    }
      const payload = this.richPayloadFromDecrypted(decrypted);
      return {
        event: {
          eventId: row.event_id,
          sequence: row.sequence,
          createdAt: row.created_at,
          type: row.event_type as AppEventType,
          direction: row.direction,
          gatewayId: meta.gateway_id,
          channelId: row.channel_id,
          messageId: row.message_id,
          content: payload.fallbackText,
        },
        payload,
        recipient: {
          deviceId: recipient.device_id,
          deviceGeneration: recipient.device_generation,
          capabilityRevisionAtEvent: recipient.capability_revision_at_event,
          responsibility: recipient.responsibility,
        },
      };
    }
    const payload = this.richPayloadFromDecrypted(decrypted);
    return {
      event: {
        eventId: row.event_id,
        sequence: row.sequence,
        createdAt: row.created_at,
        type: row.event_type as AppEventType,
        direction: row.direction,
        gatewayId: meta.gateway_id,
        channelId: row.channel_id,
        messageId: row.message_id,
        content: payload.fallbackText,
      },
      payload,
    };
  }

  private eventMaySend(
    sequence: number,
    decrypted: EventRow,
    deviceId: string | undefined,
    meta: MetaRow,
  ): boolean {
    try {
      this.assertSameLifecycle(meta);
      if (deviceId !== undefined) {
        const device = this.assertActiveDevice(deviceId);
        if (this.conversations().get(decrypted.channel_id)?.legacy_channel_id === null && !parseStoredOptionalCapabilities(device.capability_names).includes("conversation_threads")) return false;
      }
    } catch (error) {
      void error;
      return false;
    }
    const current = this.event(sequence);
    if (
      current === null ||
      !sameEventMetadata(current, decrypted) ||
      !this.cloudRowAvailable(current) ||
      this.channel(current.channel_id) === null
    ) return false;
    if (deviceId === undefined) return true;
    return this.ctx.storage.sql
      .exec<{ present: number }>(
        `SELECT 1 AS present FROM event_recipients
         WHERE event_sequence = ? AND device_id = ? AND acknowledged = 0
             AND event_sequence>(SELECT last_ack_cursor FROM devices WHERE device_id=event_recipients.device_id)`,
        sequence,
        deviceId,
      )
      .toArray()[0] !== undefined;
  }

  private validateEventPageInput(afterCursor: number, limit?: number): void {
    if (!Number.isSafeInteger(afterCursor) || afterCursor < 0) {
      throw new Error("invalid_cursor");
    }
    const pageLimit = limit ?? 50;
    if (!Number.isInteger(pageLimit) || pageLimit < 1 || pageLimit > 100) {
      throw new Error("invalid_page_limit");
    }
  }

  private appEventHighWatermark(): number {
    const maximum = this.ctx.storage.sql
      .exec<{ maximum: number }>(
        `SELECT COALESCE(
           (SELECT seq FROM sqlite_sequence WHERE name = 'app_events'), 0
         ) AS maximum`,
      )
      .one().maximum;
    if (!Number.isSafeInteger(maximum) || maximum < 0) {
      throw new Error("retained_content_unavailable");
    }
    return maximum;
  }

  private selectEventPageV2(
    deviceId: string,
    afterCursor: number,
    limit: number,
    highWatermark: number,
    includeVirtual = false,
  ): EventPageV2Selection {
    const page = this.ctx.storage.sql
      .exec<EventRow & {eligible:number}>(
        `WITH page AS MATERIALIZED (
           SELECT event_sequence FROM event_recipients
           WHERE device_id=? AND acknowledged=0 AND event_sequence>? AND event_sequence<=?
           ORDER BY event_sequence LIMIT ?)
         SELECT page.event_sequence AS sequence,e.created_at,e.event_id,e.event_type,e.channel_id,e.message_id,
                e.direction,e.aad_version,e.key_version,e.nonce,e.ciphertext,e.expires_at,e.snapshot_count,e.revision,
                (e.sequence IS NOT NULL AND e.expires_at>? AND EXISTS(SELECT 1 FROM conversation_scopes c JOIN relay_conversations r ON r.conversation_id=c.channel_id WHERE c.channel_id=e.channel_id AND (r.legacy_channel_id IS NOT NULL OR ?))) AS eligible
         FROM page LEFT JOIN app_events e ON e.sequence=page.event_sequence ORDER BY page.event_sequence`,
        deviceId, Math.max(afterCursor,this.device(deviceId)?.last_ack_cursor ?? 0),highWatermark,limit,Date.now(),includeVirtual ? 1 : 0,
      ).toArray();
    const rows=page.filter(row=>row.eligible && this.cloudRowAvailable(row));
    const first = rows[0];
    if (first === undefined) {
      return highWatermark > afterCursor
        ? { kind: "gap", throughCursor: page.at(-1)?.sequence ?? highWatermark }
        : { kind: "empty" };
    }
    if (first.sequence !== afterCursor + 1) {
      return { kind: "gap", throughCursor: first.sequence - 1 };
    }
    const contiguous: EventRow[] = [first];
    for (const row of rows.slice(1)) {
      const prior = contiguous.at(-1);
      if (prior === undefined || row.sequence !== prior.sequence + 1) break;
      contiguous.push(row);
    }
    return { kind: "events", rows: contiguous };
  }

  private event(sequence: number): EventRow | null {
    return this.ctx.storage.sql
      .exec<EventRow>(
        `SELECT sequence, created_at, event_id, event_type, channel_id,
                message_id, direction, aad_version, key_version, nonce,
                ciphertext, expires_at, snapshot_count, revision
         FROM app_events WHERE sequence = ?`,
        sequence,
      )
      .toArray()[0] ?? null;
  }

  private nextEventSequence(): number {
    const current = this.ctx.storage.sql.exec<{ seq: number }>(
      `SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='app_events'),0) AS seq`,
    ).one().seq;
    if (!Number.isSafeInteger(current) || current >= Number.MAX_SAFE_INTEGER) {
      throw new Error("event_sequence_exhausted");
    }
    return current + 1;
  }

  private assertPrivateMediaProfile(input: GatewayAccess & {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
    acceptedCapabilities: readonly AppProtocolCapability[];
  },
  ): MetaRow {
    if (!mediaEnvironmentAvailable(this.env)) {
      throw new Error("media_unavailable");
    }
    const lifecycle = this.assertAccess(input);
    const accepted = validateAcceptedCapabilityIntersection(
      input.acceptedCapabilities,
    );
    this.assertRichDeviceProfile(
      input.deviceId,
      input.deviceGeneration,
      input.capabilityRevision,
      accepted,
      "private_media",
    );
    return lifecycle;
  }

  async uploadConversationMedia(input: ControlAdmission & { media: ParsedAppMediaHeaders; body: ReadableStream<Uint8Array> | null }): Promise<{ first: boolean; status: v3.MediaActionStatus }> {
    const id = input.media.conversationId;
    if (!isUuid(id ?? null)) throw new Error("invalid_conversation_id");
    return this.conversationContext.run({root:input.media.channelId,id:id!,allowCreate:true,createdAt:Date.now()},async () => {
      this.assertAccess(input);
      this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
      this.assertConversationProfileContext();
      const root = this.transportChannel(input.media.channelId);
      if (root === null || root.parent_channel_id !== null || root.archived !== 0) throw new Error("channel_not_found");
      const uploaded = await this.uploadAppMedia({...input,media:{...input.media,channelId:id!}});
      return {...uploaded,status:this.projectConversationMediaStatus(uploaded.status)};
    });
  }

  async getConversationMediaStatus(input: ControlAdmission & { mediaActionId: string }): Promise<v3.MediaActionStatus> {
    this.assertAccess(input);
    this.assertRichDeviceProfile(input.deviceId,input.deviceGeneration,input.capabilityRevision,input.acceptedCapabilities,"conversation_threads");
    return this.projectConversationMediaStatus(await this.readMediaActionStatus(input,true));
  }

  private projectConversationMediaStatus(status: MediaActionStatus): v3.MediaActionStatus {
    const address = (id: string) => {
      const row = this.conversations().get(id);
      if (row?.deleted_at !== null && row !== null) throw new Error("conversation_deleted");
      return {channelId:row?.root_channel_id ?? status.uploadIntent?.rootChannelId ?? id,conversationId:id};
    };
    const upload = status.uploadIntent;
    return { ...status,protocolVersion:3,
      uploadIntent:upload === null ? null : (() => { const {rootChannelId,...intent}=upload;return {...intent,...address(upload.channelId)}; })(),
      sendIntent:status.sendIntent === null ? null : {...status.sendIntent,...address(status.sendIntent.channelId)},
      acceptedResult:status.acceptedResult === null ? null : {...status.acceptedResult,protocolVersion:3,...address(status.acceptedResult.channelId)} };
  }

  private appMediaIntent(
    lifecycle: MetaRow,
    input: {
      deviceId: string;
      deviceGeneration: string;
      media: ParsedAppMediaHeaders;
    },
  ): MediaUploadIntent {
    return {
      ...(this.conversationContext.getStore() === undefined ? {} : {rootChannelId:this.conversationContext.getStore()!.root}),
      accountGeneration: lifecycle.account_generation,
      gatewayGeneration: lifecycle.gateway_generation,
      deviceId: input.deviceId,
      deviceGeneration: input.deviceGeneration,
      channelId: input.media.channelId,
      clientMessageId: input.media.clientMessageId,
      direction: "app_to_hermes",
      mediaKind: input.media.mediaKind,
      mime: input.media.mime,
      filename: input.media.filename,
      size: input.media.size,
      declaredSha256: input.media.declaredSha256,
    };
  }

  private async mediaUploadFingerprint(
    lifecycle: MetaRow,
    mediaActionId: string,
    mediaId: string,
    intent: MediaUploadIntent,
    keyVersion = this.fingerprintWriterVersion(),
  ): Promise<TaggedFingerprint> {
    return this.fingerprint(
      lifecycle,
      "media_upload", stableJson({
      accountId: lifecycle.account_id,
      gatewayId: lifecycle.gateway_id,
      mediaActionId,
      mediaId,
      ...intent,
    }),
      keyVersion,
    );
  }

  private mediaAction(mediaActionId: string): MediaActionRow | null {
    return budgetSql(this.ctx.storage.sql).exec<MediaActionRow>(
      "SELECT * FROM media_actions WHERE media_action_id=?",
      mediaActionId,
    ).toArray()[0] ?? null;
  }

  private mediaObject(mediaId: string): MediaObjectRow | null {
    return budgetSql(this.ctx.storage.sql).exec<MediaObjectRow>(
      "SELECT * FROM media_objects WHERE media_id=?",
      mediaId,
    ).toArray()[0] ?? null;
  }

  private mediaWrite(writeId: string): MediaWriteRow | null {
    return this.ctx.storage.sql.exec<MediaWriteRow>(
      "SELECT * FROM media_object_writes WHERE write_id=?",
      writeId,
    ).toArray()[0] ?? null;
  }

  private assertCurrentMediaUploadAttempt(
    lifecycle: MetaRow,
    input: AppMediaUploadInput,
    authority: ChannelAuthority,
    action: MediaActionRow,
    object: MediaObjectRow,
  ): void {
    this.assertSameLifecycle(lifecycle);
    this.assertPrivateMediaProfile(input);
    if (!this.channelAuthorityIsCurrent(authority)) {
      throw new Error("channel_not_found");
    }
    const currentAction = this.mediaAction(action.media_action_id);
    const currentObject = this.mediaObject(object.media_id);
    const now = Date.now();
    if (currentAction !== null && currentAction.expires_at <= now) {
      throw new Error("media_action_expired");
    }
    if (
      currentAction === null ||
      !this.sameFingerprintMediaMetadata(currentAction, action) ||
      currentAction.state !== "in_progress" ||
      currentObject === null ||
      !sameMediaObjectAttemptIdentity(currentObject, object) ||
      currentObject.state !== "PREPARING" ||
      currentObject.expires_at <= now
    ) {
      throw new Error("media_action_conflict");
    }
  }

  private markCurrentMediaAttempt(
    action: MediaActionRow,
    object: MediaObjectRow,
    state: "retryable" | "cleanup_pending" | "outcome_unknown",
  ): boolean {
    const changed = this.mutateSql(
      `UPDATE media_actions SET state=?
       WHERE media_action_id=? AND media_id=? AND state='in_progress'
         AND revision=? AND EXISTS (
           SELECT 1 FROM media_objects
           WHERE media_id=? AND media_action_id=? AND r2_key=?
             AND physical_attempt_id=? AND revision=?
         )`,
      state,
      action.media_action_id,
      object.media_id,
      action.revision,
      object.media_id,
      action.media_action_id,
      object.r2_key,
      object.physical_attempt_id,
      object.revision,
    );
    changed.toArray();
    return changed.affectedRows > 0;
  }

  private async progressKnownMediaAttempt(
    lifecycle: MetaRow,
    action: MediaActionRow,
    object: MediaObjectRow,
  ): Promise<boolean> {
    const marked = this.markCurrentMediaAttempt(
      action,
      object,
      "cleanup_pending",
    );
    const currentAction = this.mediaAction(action.media_action_id);
    const currentObject = this.mediaObject(object.media_id);
    if (currentAction === null || currentObject === null ||
        currentAction.media_id !== object.media_id ||
        !sameMediaObjectAttemptIdentity(currentObject, object) ||
        (!marked && currentAction.state !== "cancel_pending" &&
          currentAction.expires_at > Date.now())) {
      return false;
    }
    try {
      return await this.fenceMediaObject(
        lifecycle,
        object.media_id,
        action.media_action_id,
        "retryable",
      );
    } catch (error) {
      void error;
      return false;
    }
  }

  private async mediaStatus(
    lifecycle: MetaRow,
    row: MediaActionRow,
  ): Promise<MediaActionStatus> {
    let metadata: MediaActionMetadata = {
      uploadIntent: null,
      sendIntent: null,
      verifiedSha256: null,
      acceptedResult: null,
    };
    if (row.aad_version !== null && row.key_version !== null &&
        row.nonce !== null && row.ciphertext !== null) {
      const decrypted = await this.decrypt(
        {
          aad_version: row.aad_version,
          key_version: row.key_version,
          nonce: row.nonce,
          ciphertext: row.ciphertext,
        },
        mediaMetadataIdentity(
          row.media_action_id,
          "",
          "",
          row.created_at,
          row.expires_at,
          row.revision,
        ),
      );
      if (decrypted.storageFormat !== "media_payload_v1") {
        throw new Error("retained_content_unavailable");
      }
      metadata = parseMediaActionMetadata(decrypted.plaintext);
    }
    this.assertSameLifecycle(lifecycle);
    const current = this.mediaAction(row.media_action_id);
    if (current === null || !this.sameFingerprintMediaMetadata(current, row)) {
      throw new Error("retained_content_unavailable");
    }
    return {
      protocolVersion: 2,
      type: "media_action_status",
      gatewayId: lifecycle.gateway_id,
      mediaActionId: row.media_action_id,
      mediaId: row.media_id,
      state: row.state,
      uploadIntent: metadata.uploadIntent,
      sendIntent: metadata.sendIntent,
      verifiedSha256: metadata.verifiedSha256,
      acceptedResult: metadata.acceptedResult,
    };
  }

  /** Private owner bootstrap from saved columns; never initializes or repairs. */
  getMediaOwnerIdentity(gatewayId: unknown): GatewayMediaIdentity | null {
    if (typeof gatewayId !== "string" || !isGatewayId(gatewayId) ||
        !this.schemaReady || this.erased || this.tombstone !== null) return null;
    const rows = this.ctx.storage.sql.exec<
      Pick<
        MetaRow,
        | "account_id"
        | "account_generation"
        | "gateway_id"
        | "gateway_generation"
        | "state"
      >
    >(
      `SELECT account_id, account_generation, gateway_id, gateway_generation, state
       FROM gateway_meta WHERE singleton=1 AND gateway_id=?`,
      gatewayId,
    ).toArray();
    if (rows.length !== 1) return null;
    const row = rows[0]!;
    if (!isUuid(row.account_id) || !isUuid(row.account_generation) ||
        !isUuid(row.gateway_generation) || row.state !== "ACTIVE") return null;
    return { accountId: row.account_id, accountGeneration: row.account_generation,
      gatewayId: row.gateway_id, gatewayGeneration: row.gateway_generation,
      lifecycle: row.state, terminal: false };
  }

  /** Private saved identity only; never reads or decrypts gateway credentials. */
  getMediaIdentity(input: MediaIdentityInput): GatewayMediaIdentity | null {
    if (!validMediaIdentityInput(input) || !this.schemaReady || this.erased) {
      return null;
    }
    const rows = this.ctx.storage.sql.exec<
      Pick<
        MetaRow,
        | "account_id"
        | "account_generation"
        | "gateway_id"
        | "gateway_generation"
        | "state"
      >
    >(
      `SELECT account_id, account_generation, gateway_id, gateway_generation, state
       FROM gateway_meta WHERE singleton=1 AND account_id=? AND account_generation=? AND gateway_id=?`,
      input.accountId,
      input.accountGeneration,
      input.gatewayId,
    ).toArray();
    if (rows.length !== 1 || !isUuid(rows[0]!.gateway_generation)) return null;
    const row = rows[0]!;
    return { ...input, gatewayGeneration: row.gateway_generation, lifecycle: row.state,
      terminal: this.tombstone !== null || row.state === "TOMBSTONED" };
  }

  getMediaQualification(access: GatewayAccess): {
    lifecycle: string; qualification: MediaInventoryQualification | null;
  } | null {
    const lifecycle = this.meta();
    if (lifecycle === null || !sameAccess(lifecycle, access)) return null;
    return {
      lifecycle: this.erased || this.tombstone !== null ? "ERASED" : lifecycle.state,
      qualification: this.readMediaQualification(access),
    };
  }

  /** Trusted binding RPC. The operator must qualify this exact inventory first. */
  async qualifyMediaInventory(
    input: MediaInventoryQualification,
  ): Promise<boolean> {
    return this.withOperationMaintenance(
      async () => {
        if (isOperationQuarantine(this.env)) {
          throw new Error(
            "operation_quarantined",
          );
        }
        return this.applyMediaQualification(input);
      },
      input,
      true,
    );
  }

  /** The qualification body shared by the operator RPC and self-serve
   * admission. Every guard, the deliberate two-read account stability check
   * and the epoch write are exactly as `qualifyMediaInventory` ran them. */
  private async applyMediaQualification(
    input: MediaInventoryQualification,
  ): Promise<boolean> {
        if (!validMediaInventoryQualification(input)) return false;
        const lifecycle = this.meta();
    if ((lifecycle !== null && (!sameAccess(lifecycle, input) ||
        (lifecycle.state !== "PREPARED" && lifecycle.state !== "ACTIVE") ||
        this.erased)) || this.tombstone !== null) return false;
    const existing = !tableExists(this.ctx.storage.sql, "media_admission_epochs")
      ? undefined : this.ctx.storage.sql.exec<{
      account_id: string; account_generation: string; gateway_id: string;
      gateway_generation: string; epoch_id: string; qualification_id: string;
      inventory_baseline_id: string | null;
    }>("SELECT * FROM media_admission_epochs WHERE singleton=1").toArray()[0];
    if (existing !== undefined && (
      existing.account_id !== input.accountId ||
      existing.account_generation !== input.accountGeneration ||
      existing.gateway_id !== input.gatewayId ||
      existing.gateway_generation !== input.gatewayGeneration ||
      existing.epoch_id !== input.mediaAdmissionEpoch ||
      existing.qualification_id !== input.qualificationId ||
      (existing.inventory_baseline_id !== null &&
        existing.inventory_baseline_id !== input.inventoryBaselineId)
    )) return false;
    if (this.schemaReady && this.hasOrphanMediaWrite()) return false;
    const account = this.env.RELAY_ACCOUNT.getByName(input.accountId);
        const recorded = await account.recordMediaAdmission(input);
        if (!recorded || !await account.recordMediaAdmission(input)) {
          return false;
        }
    return this.writeMediaAdmissionEpoch(input, lifecycle);
  }

  /** The transactional epoch write. `priorLifecycle` is the caller's meta read
   * from before its account round-trip: a meta row that vanished across that
   * await must still refuse the write, exactly as the inline body did. */
  private writeMediaAdmissionEpoch(
    input: MediaInventoryQualification,
    priorLifecycle: MetaRow | null,
  ): boolean {
    const lifecycle = priorLifecycle;
    return this.commitAlarmMutation(() => {
      const currentLifecycle = this.meta();
      if (this.tombstone !== null || this.erased ||
          (currentLifecycle !== null && (!sameAccess(currentLifecycle, input) ||
            (currentLifecycle.state !== "PREPARED" && currentLifecycle.state !== "ACTIVE"))) ||
          (lifecycle !== null && currentLifecycle === null)) return false;
      if (!this.schemaReady) this.migrate();
      if (this.hasOrphanMediaWrite()) return false;
      this.mutateSql(
        `INSERT OR IGNORE INTO media_admission_epochs
         (singleton,account_id,account_generation,gateway_id,gateway_generation,
          epoch_id,qualification_id,inventory_baseline_id,admitted,created_at)
         VALUES (1,?,?,?,?,?,?,?,0,?)`,
        input.accountId, input.accountGeneration, input.gatewayId,
        input.gatewayGeneration, input.mediaAdmissionEpoch, input.qualificationId,
        input.inventoryBaselineId, Date.now(),
      );
      this.mutateSql(
        `UPDATE media_admission_epochs SET inventory_baseline_id=?
         WHERE singleton=1 AND account_id=? AND account_generation=?
           AND gateway_id=? AND gateway_generation=? AND epoch_id=?
           AND qualification_id=? AND inventory_baseline_id IS NULL`,
        input.inventoryBaselineId, input.accountId, input.accountGeneration,
        input.gatewayId, input.gatewayGeneration, input.mediaAdmissionEpoch,
        input.qualificationId,
      );
      const current = this.readMediaQualification(input);
      return current !== null && current.mediaAdmissionEpoch === input.mediaAdmissionEpoch &&
        current.qualificationId === input.qualificationId &&
        current.inventoryBaselineId === input.inventoryBaselineId;
    });
  }

  /** Self-serve admission for an ACTIVE gateway whose media ledger is provably
   * empty, so stock Hermes can use media without an operator in the loop.
   *
   * It never throws and callers must not branch on it: failing to admit has to
   * degrade to exactly today's unqualified behaviour (no `send_media`,
   * `media_unavailable` on upload) rather than break a socket accept, an upload
   * error or a purge. It takes no operation wrapper of its own either — every
   * call site already runs inside one, `withOperationServing` would only add a
   * redundant hold, and `withOperationMaintenance` would both misreport
   * admission as cleanup and throw on quarantine. */
  private async selfServeMediaQualification(lifecycle: MetaRow): Promise<void> {
    try {
      if (!mediaSelfServeAdmissionEnabled(this.env)) return;
      const qualificationId = mediaQualificationId(this.env);
      if (!mediaEnvironmentAvailable(this.env) || qualificationId === null) {
        return;
      }
      if (this.tombstone !== null || this.erased) return;
      // `qualifyMediaInventory` also admits PREPARED; self-serve must not,
      // because a PREPARED gateway has no activation the account can attest.
      if (lifecycle.state !== "ACTIVE" || !this.schemaReady) return;
      // A legacy epoch row with a NULL inventory_baseline_id reads as "no
      // qualification" (`readMediaQualification`) but is not an empty ledger.
      // `ordinaryMediaAbsent` already refuses any epoch row; this explicit
      // return keeps the legacy row safe if that helper is ever narrowed.
      if (tableExists(this.ctx.storage.sql, "media_admission_epochs") &&
          this.ctx.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_admission_epochs",
          ).one().count !== 0) return;
      // Admission must prove exactly the emptiness `purge` proves, so it reuses
      // that one table list. The two must stay identical: a gateway admitted
      // over media debt would carry a `never_admitted` proof it cannot honour.
      if (!this.ordinaryMediaAbsent() || this.hasOrphanMediaWrite()) return;
      // The cheap guard that is a no-op without a permit. `assertOperationServing`
      // would throw at a call site (`purgeTerminal`) that holds no permit.
      this.checkOperationContext();
      const access: GatewayAccess = {
        accountId: lifecycle.account_id,
        accountGeneration: lifecycle.account_generation,
        gatewayId: lifecycle.gateway_id,
        gatewayGeneration: lifecycle.gateway_generation,
      };
      const identityInput: MediaIdentityInput = {
        accountId: access.accountId,
        accountGeneration: access.accountGeneration,
        gatewayId: access.gatewayId,
      };
      const account = this.env.RELAY_ACCOUNT.getByName(access.accountId);
      const identity = await account.getMediaIdentity(identityInput);
      if (!validAccountMediaIdentity(identity, identityInput) ||
          identity.gatewayGeneration !== lifecycle.gateway_generation ||
          identity.inventory?.state !== "COMPLETE" ||
          identity.inventory.baselineId === null) return;
      // The account round-trip released the input gate: the lifecycle may have
      // moved under us, so the admission must re-prove its exact target.
      const current = this.meta();
      if (current === null || current.state !== "ACTIVE" ||
          !sameAccess(current, access)) return;
      // Adopt, never mint, when the account already holds a latch: its
      // `media_proof_required` flag is immutable, so a second, different epoch
      // would be refused forever and strand the gateway with no media and a
      // 409 on "remove agent". Adoption is the only exit from a lost reply.
      const latched = await account.getMediaQualification(access);
      const adopted = latched?.qualification ?? null;
      // A latch naming another deployment authority is the existing
      // "authority changed" state; leave it alone.
      if (adopted !== null && adopted.qualificationId !== qualificationId) return;
      await this.applyMediaQualification({
        ...access,
        mediaAdmissionEpoch: adopted?.mediaAdmissionEpoch ?? crypto.randomUUID(),
        qualificationId,
        inventoryBaselineId: identity.inventory.baselineId,
      });
    } catch (error) {
      void error;
    }
  }

  /** Terminal-purge heal for an ACTIVE gateway that was never qualified: it
   * would otherwise answer UNQUALIFIED forever and park account deletion on
   * `inventory_unqualified`.
   *
   * LOCAL ONLY, deliberately, and the reason is RE-ENTRANCY, not the identity
   * validator: `purgeTerminal` is called by `runTerminalPurgeRound` from inside
   * the account DO, which is awaiting this very RPC, so any call back into that
   * account would deadlock or observe a mid-round account. The account's
   * expectation therefore has to arrive as an input, `expectedMedia`:
   *   - an object — the account is latched; adopt EXACTLY that epoch. Minting a
   *     different one would be refused for ever (`reservation_prepared_immutable`
   *     can never clear the latch, and every cross-check compares the pair), so
   *     the erase-and-tombstone below would leave the agent gone AND the account
   *     permanently undeletable.
   *   - `null` — the caller attests there is no latch; mint, as before.
   *   - `undefined` — no attestation (e.g. the enrollment token's
   *     `cleanupPreparedForProof`, which knows nothing about the account's
   *     latch). Fail closed: no adoption, so the gateway answers UNQUALIFIED
   *     exactly as it did before self-serve admission existed.
   *
   * The local epoch is sound: the resulting proof is `never_admitted`, which
   * carries only the epoch and qualification ids, and `purgeExact` deletes the
   * row again. */
  private adoptTerminalMediaQualification(
    lifecycle: MetaRow,
    expectedMedia: TerminalMediaExpectation | null | undefined,
  ): boolean {
    try {
      if (expectedMedia === undefined) return false;
      if (!mediaSelfServeAdmissionEnabled(this.env)) return false;
      const qualificationId = mediaQualificationId(this.env);
      // A latch naming another deployment authority is the existing
      // "authority changed" state: adopting it would claim an epoch this
      // deployment cannot honour, so refuse and stay UNQUALIFIED.
      if (expectedMedia !== null &&
          expectedMedia.qualificationId !== qualificationId) return false;
      // The baseline cannot come from the account here: its media identity
      // validator refuses an account with a terminal deletion in flight.
      const baselineId = inventoryBaselineId(this.env);
      if (!mediaEnvironmentAvailable(this.env) || qualificationId === null ||
          baselineId === null) return false;
      if (this.tombstone !== null || this.erased) return false;
      if (lifecycle.state !== "ACTIVE" || !this.schemaReady) return false;
      if (!this.ordinaryMediaAbsent() || this.hasOrphanMediaWrite()) {
        return false;
      }
      const input: MediaInventoryQualification = {
        accountId: lifecycle.account_id,
        accountGeneration: lifecycle.account_generation,
        gatewayId: lifecycle.gateway_id,
        gatewayGeneration: lifecycle.gateway_generation,
        mediaAdmissionEpoch: expectedMedia?.mediaAdmissionEpoch ??
          crypto.randomUUID(),
        qualificationId,
        inventoryBaselineId: baselineId,
      };
      if (!validMediaInventoryQualification(input)) return false;
      return this.writeMediaAdmissionEpoch(input, lifecycle);
    } catch (error) {
      void error;
      return false;
    }
  }

  private mediaQualification(
    lifecycle: MediaInventoryLifecycle,
  ): MediaInventoryQualification | null {
    return this.readMediaQualification({
      accountId: lifecycle.account_id, accountGeneration: lifecycle.account_generation,
      gatewayId: lifecycle.gateway_id, gatewayGeneration: lifecycle.gateway_generation,
    });
  }

  private readMediaQualification(
    access: GatewayAccess,
  ): MediaInventoryQualification | null {
    if (!tableExists(this.ctx.storage.sql, "media_admission_epochs")) {
      return null;
    }
    const row = budgetSql(this.ctx.storage.sql).exec<{
      account_id: string; account_generation: string; gateway_id: string;
      gateway_generation: string; epoch_id: string; qualification_id: string;
      inventory_baseline_id: string | null;
    }>("SELECT * FROM media_admission_epochs WHERE singleton=1").toArray()[0];
    if (row === undefined || row.inventory_baseline_id === null) return null;
    const qualification: MediaInventoryQualification = {
      accountId: row.account_id, accountGeneration: row.account_generation,
      gatewayId: row.gateway_id, gatewayGeneration: row.gateway_generation,
      mediaAdmissionEpoch: row.epoch_id, qualificationId: row.qualification_id,
      inventoryBaselineId: row.inventory_baseline_id,
    };
    return validMediaInventoryQualification(qualification) &&
      qualification.accountId === access.accountId &&
      qualification.accountGeneration === access.accountGeneration &&
      qualification.gatewayId === access.gatewayId &&
      qualification.gatewayGeneration === access.gatewayGeneration ? qualification : null;
  }

  private async ensureMediaAdmission(lifecycle: MetaRow): Promise<void> {
    // A gateway that never opened a socket must still be able to upload, so
    // admission is attempted before the `media_unavailable` verdict is read.
    await this.selfServeMediaQualification(lifecycle);
    const qualification = this.mediaQualification(lifecycle);
    if (qualification === null ||
        qualification.qualificationId !== mediaQualificationId(this.env)) {
      throw new Error("media_unavailable");
    }
    this.fingerprintSideEffect();
    const recorded = await this.env.RELAY_ACCOUNT.getByName(lifecycle.account_id)
      .recordMediaAdmission(qualification);
    this.assertSameLifecycle(lifecycle);
    if (!recorded) throw new Error("media_qualification_mismatch");
    this.mutateSql(
      `UPDATE media_admission_epochs SET admitted=1
       WHERE singleton=1 AND epoch_id=? AND qualification_id=? AND inventory_baseline_id=?`,
      qualification.mediaAdmissionEpoch, qualification.qualificationId,
      qualification.inventoryBaselineId,
    );
  }

  private hasOrphanMediaWrite(): boolean {
    return budgetSql(this.ctx.storage.sql).exec<{ present: number }>(
      `SELECT 1 AS present FROM media_object_writes AS write
       LEFT JOIN media_objects AS object ON object.media_id=write.media_id
       WHERE object.media_id IS NULL LIMIT 1`,
    ).toArray()[0] !== undefined;
  }

  private assertMediaPhysicalCapacity(
    additionalObjects: number,
    additionalBytes: number,
  ): void {
    const inventory = this.mediaPhysicalInventory();
    if (inventory === null ||
        inventory.unreferenced_count + additionalObjects >
          MAX_UNREFERENCED_MEDIA_OBJECTS ||
        inventory.unreferenced_bytes + additionalBytes >
          MAX_UNREFERENCED_MEDIA_BYTES ||
        inventory.referenced_count > MAX_REFERENCED_MEDIA_OBJECTS ||
        inventory.referenced_bytes > MAX_REFERENCED_MEDIA_BYTES) {
      throw new Error("media_quota_exceeded");
    }
  }

  private assertMediaReferenceCapacity(additionalBytes: number): void {
    const inventory = this.mediaPhysicalInventory();
    const reason = inventory === null ? "inventory_unavailable"
      : inventory.referenced_count + 1 > MAX_REFERENCED_MEDIA_OBJECTS ? "referenced_count"
      : inventory.referenced_bytes + additionalBytes > MAX_REFERENCED_MEDIA_BYTES ? "referenced_bytes"
      : null;
    if (reason !== null) {
      logMediaActionRefused("send", reason);
      throw new Error("media_quota_exceeded");
    }
  }

  private hasMediaReferenceCapacity(additionalBytes: number): boolean {
    const inventory = this.mediaPhysicalInventory();
    return inventory !== null &&
      inventory.referenced_count + 1 <= MAX_REFERENCED_MEDIA_OBJECTS &&
      inventory.referenced_bytes + additionalBytes <= MAX_REFERENCED_MEDIA_BYTES;
  }

  private mediaPhysicalInventory(
    lifecycle: MediaInventoryLifecycle | null = this.meta(),
  ): MediaPhysicalInventory | null {
    if (this.hasOrphanMediaWrite()) return null;
    const inventory = this.ctx.storage.sql.exec<{
      unreferenced_count: number;
      unreferenced_bytes: number;
      referenced_count: number;
      referenced_bytes: number;
    }>(`WITH retired_owned AS (
      SELECT write.media_id,write.r2_key,object.plaintext_size
      FROM media_object_writes AS write
      JOIN media_objects AS object ON object.media_id=write.media_id
      WHERE write.r2_key!=object.r2_key
        AND (write.write_kind IN ('INITIAL_MARKER','PAYLOAD','ROTATION_PAYLOAD')
          OR (write.write_kind='TERMINAL_MARKER'
            AND write.condition_etag IS NOT NULL))
        AND ((write.state='SETTLED' AND write.result_etag IS NOT NULL
              AND write.result_size IS NOT NULL)
          OR (write.state IN ('IN_PROGRESS','WRITE_UNKNOWN')
              AND write.writer_may_exist=1))
      GROUP BY write.media_id,write.r2_key,object.plaintext_size
    ), physical_chains AS (
      SELECT object.media_id,object.r2_key,object.plaintext_size,
             CASE WHEN object.state='READY_REFERENCED' THEN 1 ELSE 0 END
               AS referenced
      FROM media_objects AS object
      WHERE object.state!='FENCED' OR object.r2_etag IS NOT NULL OR EXISTS (
        SELECT 1 FROM media_object_writes AS write
        WHERE write.media_id=object.media_id AND write.r2_key=object.r2_key
          AND ((write.state='SETTLED' AND write.result_etag IS NOT NULL
                AND write.result_size IS NOT NULL
                AND (write.write_kind IN
                  ('INITIAL_MARKER','PAYLOAD','ROTATION_PAYLOAD')
                  OR (write.write_kind='TERMINAL_MARKER'
                    AND write.condition_etag IS NOT NULL)))
            OR (write.state IN ('IN_PROGRESS','WRITE_UNKNOWN')
                AND write.writer_may_exist=1))
      )
      UNION ALL
      SELECT media_id,r2_key,plaintext_size,0 AS referenced
      FROM retired_owned
    ) SELECT
      COALESCE(SUM(CASE WHEN referenced=0 THEN 1 ELSE 0 END),0)
        AS unreferenced_count,
      COALESCE(SUM(CASE WHEN referenced=0 THEN plaintext_size ELSE 0 END),0)
        AS unreferenced_bytes,
      COALESCE(SUM(CASE WHEN referenced=1 THEN 1 ELSE 0 END),0)
        AS referenced_count,
      COALESCE(SUM(CASE WHEN referenced=1 THEN plaintext_size ELSE 0 END),0)
        AS referenced_bytes
      FROM physical_chains`).one();
    if (lifecycle !== null) {
      const closed = this.ctx.storage.sql.exec<{
        media_id: string; r2_key: string; plaintext_size: number;
      }>(`SELECT DISTINCT deletion.media_id,deletion.r2_key,object.plaintext_size
        FROM media_object_writes deletion JOIN media_objects object
          ON object.media_id=deletion.media_id
        WHERE deletion.write_kind='DELETE' AND deletion.state='SETTLED'`).toArray();
      for (const row of closed) {
        if (this.settledMediaChain(lifecycle, row.media_id, row.r2_key)
            ?.deletion?.state !== "SETTLED") continue;
        inventory.unreferenced_count--;
        inventory.unreferenced_bytes -= row.plaintext_size;
      }
    }
    return inventory;
  }

  private mediaChainCanBeForgotten(mediaId: string, r2Key: string): boolean {
    const evidence = this.ctx.storage.sql.exec<{
      unresolved_count: number;
      published_count: number;
    }>(`SELECT
      COALESCE(SUM(CASE WHEN state IN ('IN_PROGRESS','WRITE_UNKNOWN')
        THEN 1 ELSE 0 END),0) AS unresolved_count,
      COALESCE(SUM(CASE
        WHEN state='SETTLED' AND result_etag IS NOT NULL
          AND result_size IS NOT NULL
          AND (write_kind IN ('INITIAL_MARKER','PAYLOAD','ROTATION_PAYLOAD')
            OR (write_kind='TERMINAL_MARKER'
              AND condition_etag IS NOT NULL))
        THEN 1 ELSE 0 END),0) AS published_count
      FROM media_object_writes WHERE media_id=? AND r2_key=?`,
    mediaId, r2Key).one();
    return evidence.unresolved_count === 0 && evidence.published_count === 0;
  }

  private forgetNeverOwnedMediaAttempt(
    action: MediaActionRow,
    object: MediaObjectRow,
  ): boolean {
    return this.commitAlarmMutation(() => {
      const currentAction = this.mediaAction(action.media_action_id);
      const currentObject = this.mediaObject(object.media_id);
      if (
        currentAction === null ||
        !this.sameFingerprintMediaMetadata(currentAction, action) ||
        currentAction.state !== "in_progress" ||
        currentObject === null ||
        !sameMediaObjectAttemptIdentity(currentObject, object) ||
          !this.mediaChainCanBeForgotten(object.media_id, object.r2_key)
      ) {
        return false;
      }
      this.mutateSql(
        "DELETE FROM media_links WHERE media_id=?",
        object.media_id,
      );
      this.mutateSql(
        "DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?",
        object.media_id,
        object.r2_key,
      );
      const deletedObject = this.mutateSql(
        `DELETE FROM media_objects WHERE media_id=? AND media_action_id=?
           AND r2_key=? AND physical_attempt_id=? AND revision=?`,
        object.media_id,
        action.media_action_id,
        object.r2_key,
        object.physical_attempt_id,
        object.revision,
      );
      deletedObject.toArray();
      const deletedAction = this.mutateSql(
        `DELETE FROM media_actions WHERE media_action_id=? AND media_id=?
           AND state='in_progress' AND revision=?`,
        action.media_action_id,
        object.media_id,
        action.revision,
      );
      deletedAction.toArray();
      return deletedObject.affectedRows > 0 && deletedAction.affectedRows > 0;
    });
  }

  private assertUnusedMediaObjectKey(r2Key: string): void {
    const used = this.ctx.storage.sql.exec<{ present: number }>(
      `SELECT 1 AS present FROM media_objects WHERE r2_key=?
       UNION ALL
       SELECT 1 AS present FROM media_object_writes WHERE r2_key=? LIMIT 1`,
      r2Key,
      r2Key,
    ).toArray()[0];
    if (used !== undefined) throw new Error("media_outcome_unknown");
  }

  private hasActivePrivateMediaRecipient(channelId: string): boolean {
    const conversation = this.conversations().get(channelId);
    return this.ctx.storage.sql.exec<{ names: string }>(
      `SELECT capability_names AS names FROM devices
       WHERE revoked_at IS NULL AND expires_at>?`,
      Date.now(),
    ).toArray().some((row) => {
      const capabilities = parseStoredOptionalCapabilities(row.names);
      return capabilities.includes("private_media") &&
        (conversation?.legacy_channel_id !== null || capabilities.includes("conversation_threads"));
    });
  }

  private assertMediaWriterCapacity(): void {
    const count = this.ctx.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind IN ('PAYLOAD','ROTATION_PAYLOAD')
         AND state IN ('PREPARED','IN_PROGRESS','WRITE_UNKNOWN')`,
    ).one().count;
    if (count >= MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY) {
      throw new Error("media_writer_capacity_exhausted");
    }
  }

  private insertMediaWrite(
    lifecycle: MetaRow,
    writeId: string,
    mediaId: string,
    r2Key: string,
    kind: MediaWriteRow["write_kind"],
    conditionEtag: string | null,
    objectRevision: number,
  ): boolean {
    // Existing object debt keeps its original authority across deployments.
    // Fresh payload admission separately requires the current environment.
    const qualificationId = this.mediaQualification(lifecycle)?.qualificationId ?? null;
    if (qualificationId === null) throw new Error("media_unavailable");
    this.mutateSql(
      `INSERT INTO media_object_writes
       (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,
        result_size,writer_may_exist,qualification_id,lifecycle_revision,
        object_revision,created_at,settled_at)
       VALUES (?,?,?,?,'PREPARED',?,NULL,NULL,0,?,?,?,?,NULL)`,
      writeId,
      mediaId,
      r2Key,
      kind,
      conditionEtag,
      qualificationId,
      lifecycle.revision,
      objectRevision,
      Date.now(),
    );
    return true;
  }

  private async runMediaPut(
    lifecycle: MetaRow,
    writeId: string,
    r2Key: string,
    body: ReadableStream<Uint8Array> | Uint8Array,
    onlyIf: R2Conditional,
  ): Promise<R2Object | null> {
    const bucket = this.currentMediaBucket();
    if (bucket === null) throw new Error("media_unavailable");
    const releaseControl = this.beginMediaControl(
      lifecycle,
      writeId,
      r2Key,
      true,
    );
    try {
      let object: R2Object | null;
      try {
        object = await bucket.put(r2Key, body, { onlyIf });
      } catch (error) {
        this.recordMediaPutOutcome(writeId, r2Key, {
          status: "rejected",
          reason: error,
        });
        throw error;
      }
      this.recordMediaPutOutcome(writeId, r2Key, {
        status: "fulfilled",
        value: object,
      });
      this.assertSameLifecycle(lifecycle);
      return object;
    } finally {
      releaseControl();
    }
  }

  private recordMediaPutOutcome(
    writeId: string,
    r2Key: string,
    result: PromiseSettledResult<R2Object | null>,
  ): void {
    this.commitAlarmMutation(() => {
      const write = this.ctx.storage.sql.exec<MediaWriteRow>(
        `SELECT * FROM media_object_writes
         WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS' LIMIT 1`,
        writeId,
        r2Key,
      ).toArray()[0];
      if (write === undefined) return;
      if (result.status === "rejected") {
        this.mutateSql(
          `UPDATE media_object_writes SET state='WRITE_UNKNOWN',writer_may_exist=1
           WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
          writeId,
          r2Key,
        );
        return;
      }
      const settledAt = Date.now();
      if (result.value === null) {
        this.mutateSql(
          `UPDATE media_object_writes SET state='CONDITION_FAILED',
           writer_may_exist=0,settled_at=?
           WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
          settledAt,
          writeId,
          r2Key,
        );
        return;
      }
      this.mutateSql(
        `UPDATE media_object_writes SET state='SETTLED',writer_may_exist=0,
         result_etag=?,result_size=?,settled_at=?
         WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
        result.value.etag,
        result.value.size,
        settledAt,
        writeId,
        r2Key,
      );
      if (write.write_kind === "INITIAL_MARKER" ||
          write.write_kind === "PAYLOAD" ||
          write.write_kind === "ROTATION_PAYLOAD") {
        this.mutateSql(
          `UPDATE media_objects SET r2_etag=?
           WHERE media_id=? AND r2_key=? AND revision=?`,
          result.value.etag,
          write.media_id,
          r2Key,
          write.object_revision,
        );
      }
    });
  }

  private async runMediaHead(
    lifecycle: MetaRow,
    writeId: string,
    r2Key: string,
  ): Promise<R2Object | null> {
    const bucket = this.currentMediaBucket();
    if (bucket === null) throw new Error("media_unavailable");
    const releaseControl = this.beginMediaControl(
      lifecycle,
      writeId,
      r2Key,
      false,
    );
    try {
      let object: R2Object | null;
      try {
        object = await bucket.head(r2Key);
      } catch (error) {
        this.recordMediaHeadOutcome(writeId, r2Key, {
          status: "rejected",
          reason: error,
        });
        throw error;
      }
      this.recordMediaHeadOutcome(writeId, r2Key, {
        status: "fulfilled",
        value: object,
      });
      this.assertSameLifecycle(lifecycle);
      return object;
    } finally {
      releaseControl();
    }
  }

  private recordMediaHeadOutcome(
    writeId: string,
    r2Key: string,
    result: PromiseSettledResult<R2Object | null>,
  ): void {
    if (result.status === "rejected") {
      this.mutateSql(
        `UPDATE media_object_writes SET state='WRITE_UNKNOWN',writer_may_exist=0
         WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
        writeId,
        r2Key,
      );
      return;
    }
    if (result.value === null) {
      this.mutateSql(
        `UPDATE media_object_writes SET state='CONDITION_FAILED',
         writer_may_exist=0,settled_at=?
         WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
        Date.now(),
        writeId,
        r2Key,
      );
      return;
    }
    this.mutateSql(
      `UPDATE media_object_writes SET state='SETTLED',writer_may_exist=0,
       result_etag=?,result_size=?,settled_at=?
       WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
      result.value.etag,
      result.value.size,
      Date.now(),
      writeId,
      r2Key,
    );
  }

  private beginMediaControl(
    lifecycle: MetaRow,
    writeId: string,
    r2Key: string,
    writerMayExist: boolean,
  ): () => void {
    const releaseControl = acquireMediaControl(lifecycle.gateway_generation);
    if (releaseControl === null) throw new Error("media_admission_busy");
    try {
      const admitted = this.commitAlarmMutation<
        "admitted" | "capacity" | "not_prepared"
      >(() => {
        this.assertSameLifecycle(lifecycle);
        const prepared = this.ctx.storage.sql.exec<{ present: number }>(
          `SELECT 1 AS present FROM media_object_writes
           WHERE write_id=? AND r2_key=? AND state='PREPARED'
             AND writer_may_exist=0 LIMIT 1`,
          writeId,
          r2Key,
        ).toArray()[0];
        if (prepared === undefined) return "not_prepared";
        const budget = this.ctx.storage.sql.exec<{
          gateway_count: number;
          key_count: number;
        }>(
          `SELECT
            (SELECT COUNT(*) FROM media_object_writes
             WHERE write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER','HEAD','DELETE')
               AND state IN ('IN_PROGRESS','WRITE_UNKNOWN'))
              AS gateway_count,
            (SELECT COUNT(*) FROM media_object_writes WHERE r2_key=?
             AND write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER','HEAD','DELETE')
               AND state IN ('IN_PROGRESS','WRITE_UNKNOWN'))
              AS key_count`,
          r2Key,
        ).one();
        if (budget.gateway_count >= MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY ||
            budget.key_count >= MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY) {
          return "capacity";
        }
        this.mutateSql(
          `UPDATE media_object_writes
           SET state='IN_PROGRESS',writer_may_exist=?
           WHERE write_id=? AND r2_key=? AND state='PREPARED'
             AND writer_may_exist=0`,
          writerMayExist ? 1 : 0,
          writeId,
          r2Key,
        );
        return "admitted";
      });
      if (admitted === "capacity") {
        throw new Error("media_control_capacity_exhausted");
      }
      if (admitted === "not_prepared") {
        throw new Error("media_control_not_prepared");
      }
      return releaseControl;
    } catch (error) {
      releaseControl();
      throw error;
    }
  }

  private markMediaAction(mediaActionId: string, state: MediaActionState): void {
    this.mutateSql(
      "UPDATE media_actions SET state=? WHERE media_action_id=?",
      state,
      mediaActionId,
    );
  }

  private finalizeFencedMediaAction(
    mediaId: string,
    mediaActionId: string,
    requestedState: "retryable" | "cancelled",
    terminalErasure = false,
  ): boolean {
    const action = this.mediaAction(mediaActionId);
    const object = this.mediaObject(mediaId);
    if (action === null || action.media_id !== mediaId || object === null ||
        object.media_action_id !== mediaActionId || object.state !== "FENCED") {
      return false;
    }
    if (action.state === "cancelled") return true;
    if (action.state === "committed" && !terminalErasure) return false;
    const cancelled = action.state === "cancel_pending" ||
      action.expires_at <= Date.now() || requestedState === "cancelled";
    if (!cancelled &&
        action.state !== "cleanup_pending" && action.state !== "retryable") {
      return false;
    }
    const nextState: "retryable" | "cancelled" = cancelled
      ? "cancelled"
      : "retryable";
    const changed = this.mutateSql(
      `UPDATE media_actions SET state=?
       WHERE media_action_id=? AND media_id=? AND state=? AND revision=?`,
      nextState,
      mediaActionId,
      mediaId,
      action.state,
      action.revision,
    );
    changed.toArray();
    if (changed.affectedRows < 1) return false;
    if (nextState === "cancelled") {
      this.cleanup().removeFencedMediaLinks(mediaId);
    }
    return true;
  }

  private retireNeverOwnedMediaAction(
    lifecycle: MetaRow,
    action: MediaActionRow,
    object: MediaObjectRow,
  ): boolean {
    return this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const currentAction = this.mediaAction(action.media_action_id);
      const currentObject = this.mediaObject(object.media_id);
      if (
        currentAction === null || currentObject === null ||
        !this.sameFingerprintMediaMetadata(currentAction, action) ||
        !sameMediaObjectAttemptIdentity(currentObject, object) ||
        currentObject.state === "FENCED" ||
        currentObject.r2_etag !== null ||
          (currentAction.state !== "cancel_pending" &&
            currentAction.expires_at > Date.now()) ||
          !this.mediaChainCanBeForgotten(object.media_id, object.r2_key)
      ) {
        return false;
      }
      this.mutateSql(
        "DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?",
        object.media_id,
        object.r2_key,
      );
      const changed = this.mutateSql(
        `UPDATE media_objects SET state='FENCED',revision=revision+1
         WHERE media_id=? AND media_action_id=? AND r2_key=?
           AND physical_attempt_id=? AND state=? AND r2_etag IS NULL
           AND revision=?`,
        object.media_id,
        action.media_action_id,
        object.r2_key,
        object.physical_attempt_id,
        object.state,
        object.revision,
      );
      changed.toArray();
      if (changed.affectedRows < 1) return false;
      return this.finalizeFencedMediaAction(
        object.media_id,
        action.media_action_id,
        "cancelled",
      );
    });
  }

  private async fenceMediaObject(
    lifecycle: MetaRow,
    mediaId: string,
    mediaActionId: string,
    finalActionState: "retryable" | "cancelled",
    terminalErasure = false,
  ): Promise<boolean> {
    let object = this.mediaObject(mediaId);
    if (object === null) return false;
    if (object.state === "FENCED") {
      return this.commitAlarmMutation(() =>
        this.finalizeFencedMediaAction(
          mediaId,
          mediaActionId,
          finalActionState,
          terminalErasure,
        )
      );
    }
    if (object.r2_etag === null) {
      const possibleWriter = this.ctx.storage.sql.exec<{ present: number }>(
        `SELECT 1 AS present FROM media_object_writes
         WHERE media_id=? AND r2_key=? AND writer_may_exist=1
           AND state IN ('IN_PROGRESS','WRITE_UNKNOWN') LIMIT 1`,
        mediaId,
        object.r2_key,
      ).toArray()[0];
      if (possibleWriter === undefined) {
        const action = this.mediaAction(mediaActionId);
        return action !== null && action.media_id === mediaId &&
          this.retireNeverOwnedMediaAction(lifecycle, action, object);
      }

      // Read observations stay separate from conditional publishing proof.
      const observation = this.ctx.storage.sql.exec<MediaWriteRow>(
        `SELECT * FROM media_object_writes
         WHERE media_id=? AND r2_key=? AND write_kind='HEAD'
           AND condition_etag IS NULL AND object_revision=?
         ORDER BY created_at LIMIT 1`,
        mediaId,
        object.r2_key,
        object.revision,
      ).toArray()[0];
      let observed: R2Object | null = null;
      if (observation === undefined) {
        const headWriteId = crypto.randomUUID();
        const reserved = this.commitAlarmMutation(() => {
          this.assertSameLifecycle(lifecycle);
          const current = this.mediaObject(mediaId);
          if (current === null || current.state === "FENCED" ||
              current.r2_key !== object!.r2_key || current.r2_etag !== null ||
              current.revision !== object!.revision) {
            return false;
          }
          this.insertMediaWrite(
            lifecycle,
            headWriteId,
            mediaId,
            object!.r2_key,
            "HEAD",
            null,
            object!.revision,
          );
          return true;
        });
        if (!reserved) return false;
        try {
          observed = await this.runMediaHead(
            lifecycle,
            headWriteId,
            object.r2_key,
          );
        } catch (error) {
          void error;
          return false;
        }
        if (observed === null) return false;
      } else if (observation.state === "PREPARED" &&
          observation.writer_may_exist === 0) {
        try {
          observed = await this.runMediaHead(
            lifecycle,
            observation.write_id,
            object.r2_key,
          );
        } catch (error) {
          void error;
          return false;
        }
        if (observed === null) return false;
      } else if (observation.state === "SETTLED" &&
          observation.writer_may_exist === 0 &&
          observation.result_etag !== null &&
          observation.result_size !== null) {
        observed = {
          key: object.r2_key,
          etag: observation.result_etag,
          size: observation.result_size,
        } as R2Object;
      } else {
        return false;
      }
      this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        this.mutateSql(
          `UPDATE media_objects SET r2_etag=?
           WHERE media_id=? AND r2_key=? AND r2_etag IS NULL AND revision=?`,
          observed.etag,
          mediaId,
          object!.r2_key,
          object!.revision,
        );
      });
      object = this.mediaObject(mediaId);
      if (object === null || object.r2_etag === null) return false;
    }
    const qualificationId = this.mediaQualification(lifecycle)?.qualificationId ?? null;
    if (qualificationId === null) return false;
    const pending = this.ctx.storage.sql.exec<MediaWriteRow>(
      `SELECT * FROM media_object_writes
       WHERE media_id=? AND r2_key=? AND write_kind='TERMINAL_MARKER'
         AND condition_etag=? AND object_revision=?
       ORDER BY created_at LIMIT 1`,
      mediaId,
      object.r2_key,
      object.r2_etag,
      object.revision,
    ).toArray()[0];
    let writeId: string;
    let settledMarker: R2Object | null = null;
    if (pending !== undefined) {
      if (pending.qualification_id !== qualificationId ||
          pending.lifecycle_revision !== lifecycle.revision) {
        return false;
      }
      if (pending.state === "SETTLED" && pending.writer_may_exist === 0 &&
          pending.result_etag !== null && pending.result_size !== null) {
        writeId = pending.write_id;
        settledMarker = {
          key: object.r2_key,
          etag: pending.result_etag,
          size: pending.result_size,
        } as R2Object;
      } else if (pending.state === "PREPARED" &&
          pending.writer_may_exist === 0) {
        writeId = pending.write_id;
      } else {
        return false;
      }
    } else {
      writeId = crypto.randomUUID();
      const reserved = this.commitAlarmMutation(() => {
        this.assertSameLifecycle(lifecycle);
        const current = this.mediaObject(mediaId);
        if (current === null || current.state === "FENCED" ||
            current.r2_key !== object.r2_key ||
            current.r2_etag !== object.r2_etag ||
            current.revision !== object.revision) {
          return false;
        }
        if (!this.insertMediaWrite(
          lifecycle,
          writeId,
          mediaId,
          object.r2_key,
          "TERMINAL_MARKER",
          object.r2_etag,
          object.revision,
        )) return false;
        this.mutateSql(
          "UPDATE media_objects SET state='DELETE_PENDING' WHERE media_id=?",
          mediaId,
        );
        return true;
      });
      if (!reserved) return false;
    }
    let marker: R2Object | null;
    if (settledMarker !== null) {
      marker = settledMarker;
    } else {
      try {
        marker = await this.runMediaPut(
          lifecycle,
          writeId,
          object.r2_key,
          mediaMarkerBody("terminal", writeId),
          { etagMatches: object.r2_etag },
        );
      } catch (error) {
        void error;
        return false;
      }
    }
    if (marker === null) return false;
    const committed = this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const changed = this.mutateSql(
        `UPDATE media_objects SET state='FENCED',r2_etag=?,revision=revision+1
         WHERE media_id=? AND state='DELETE_PENDING' AND r2_key=?
           AND r2_etag=? AND revision=?`,
        marker.etag,
        mediaId,
        object.r2_key,
        object.r2_etag,
        object.revision,
      );
      changed.toArray();
      if (changed.affectedRows < 1) return false;
      return this.finalizeFencedMediaAction(
        mediaId,
        mediaActionId,
        finalActionState,
        terminalErasure,
      );
    });
    return committed;
  }

  /** A stored media object's retention is the retention of its links. Once the
   * caller removed the last link the bytes are unreachable, so the object
   * becomes due immediately and the ordinary expiry-driven fence/reclaim path
   * owns it from here; no second deletion path is introduced.
   *
   * Two objects are deliberately left alone. A still-linked object keeps the
   * due it already has, and an object with a writer that may still exist is
   * skipped entirely, because bringing its due forward would race an in-flight
   * upload's CAS. Both keep their unchanged expiry and are collected normally.
   * This only ever shortens a due time. */
  private expireUnlinkedMedia(mediaIds: Iterable<string>, now: number): void {
    // An orphan write is a physical write record with no object row: the stored
    // inventory cannot be read as a complete picture of what exists in the
    // bucket. `reclaimSettledMedia`, media qualification and maintenance
    // coverage all decline to start new media lifecycle work in that state, and
    // scheduling a reclaim against an inventory that cannot be trusted would be
    // the one case where shortening a due does more than shorten a due. The
    // per-media writer check below cannot substitute: it asks about this
    // object's writes, while an orphan is by definition a write whose object is
    // unknown. Retention is unaffected — the skipped objects keep their
    // original horizon and are collected by it.
    let inventoryChecked = false;
    for (const mediaId of mediaIds) {
      // An empty expiry sweep has no media work to authorize.
      if (!inventoryChecked) {
        if (this.hasOrphanMediaWrite()) return;
        inventoryChecked = true;
      }
      const linked = budgetSql(this.ctx.storage.sql).exec<{ present: number }>(
        "SELECT 1 AS present FROM media_links WHERE media_id=? LIMIT 1",
        mediaId,
      ).toArray()[0];
      if (linked !== undefined) continue;
      const writing = budgetSql(this.ctx.storage.sql).exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE media_id=? AND writer_may_exist=1
           AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')`,
        mediaId,
      ).one().count;
      if (writing !== 0) continue;
      this.mutateSql(
        `UPDATE media_objects SET expires_at=?
         WHERE media_id=? AND state!='FENCED' AND expires_at>?`,
        now - 1,
        mediaId,
        now - 1,
      );
    }
  }

  private mediaRetryKey(family: "mediaFence" | "mediaDelete", mediaId: string, r2Key: string): string {
    return JSON.stringify([family, mediaId, r2Key]);
  }

  private mediaProgressSignature(mediaId: string, r2Key: string): string {
    return JSON.stringify([
      this.mediaObject(mediaId),
      budgetSql(this.ctx.storage.sql).exec(
        `SELECT action.state,action.revision FROM media_actions action
         JOIN media_objects object ON object.media_action_id=action.media_action_id
         WHERE object.media_id=?`, mediaId).toArray(),
      budgetSql(this.ctx.storage.sql).exec(
        `SELECT * FROM media_object_writes WHERE r2_key=? ORDER BY write_id`, r2Key).toArray(),
    ]);
  }

  private mediaRetryDue(family: "mediaFence" | "mediaDelete", mediaId: string, r2Key: string, now: number): number {
    const key = this.mediaRetryKey(family, mediaId, r2Key);
    const retry = this.mediaRetries.get(key);
    if (retry === undefined) return now + 1_000;
    if (retry.signature !== this.mediaProgressSignature(mediaId, r2Key)) {
      this.mediaRetries.delete(key);
      return now + 1_000;
    }
    return Math.max(now + 1_000, retry.nextAt);
  }

  /** A completed attempt earns backoff only if no stored chain fact changed. */
  private beginMediaRetry(family: "mediaFence" | "mediaDelete", mediaId: string, r2Key: string): (() => void) | null {
    const key = this.mediaRetryKey(family, mediaId, r2Key);
    const before = this.mediaProgressSignature(mediaId, r2Key);
    const retry = this.mediaRetries.get(key);
    if (retry?.signature === before && retry.nextAt > Date.now()) return null;
    return () => {
      const after = this.mediaProgressSignature(mediaId, r2Key);
      if (before !== after) { this.mediaRetries.delete(key); return; }
      const delay = Math.min(60_000, retry?.signature === before ? retry.delay * 2 : 2_000);
      this.mediaRetries.set(key, { signature: after, delay, nextAt: Date.now() + delay });
    };
  }

  private async expireMediaObjects(lifecycle: MetaRow, now: number): Promise<void> {
    const expired = this.ctx.storage.sql.exec<MediaObjectRow & {
      action_state: MediaActionState;
    }>(
      `SELECT object.*,action.state AS action_state
       FROM media_objects AS object JOIN media_actions AS action
         ON action.media_action_id=object.media_action_id
       WHERE object.state!='FENCED'
         AND (object.expires_at<=?
           OR action.state IN ('cleanup_pending','cancel_pending'))
       ORDER BY object.expires_at,object.created_at`,
      now,
    ).toArray();
    let progressed = 0;
    for (const object of expired) {
      if (progressed === 8) break;
      const unknown = this.ctx.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE media_id=? AND r2_key=? AND writer_may_exist=1
           AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')`,
        object.media_id,
        object.r2_key,
      ).one().count;
      if (unknown !== 0) continue;
      if (!this.mediaFenceCanProgress(lifecycle, object)) continue;
      const finishAttempt = this.beginMediaRetry("mediaFence", object.media_id, object.r2_key);
      if (finishAttempt === null) continue;
      progressed++;
      try { await this.fenceMediaObject(
        lifecycle,
        object.media_id,
        object.media_action_id,
        object.action_state === "cleanup_pending" && object.expires_at > now
          ? "retryable"
          : "cancelled",
      ); } finally { finishAttempt(); }
    }
    // Unbound actions have a created-at partial index. Bound actions are
    // reached from the finite object inventory, never historical receipts.
    const sql=budgetSql(this.ctx.storage.sql);
    const unbound=sql.exec<{media_action_id:string}>(`SELECT media_action_id FROM media_actions
      WHERE media_id IS NULL AND created_at<=? ORDER BY created_at LIMIT ?`,now-ABSOLUTE_MAX_RETENTION_MS,cleanupRemaining()).toArray();
    for(const row of unbound) if(spendCleanupRow()) this.mutateSql("DELETE FROM media_actions WHERE media_action_id=?",row.media_action_id);
    const bound=sql.exec<{media_action_id:string}>(`SELECT a.media_action_id FROM media_objects o
      CROSS JOIN media_actions a ON a.media_id=o.media_id WHERE o.state='FENCED' AND a.created_at<=? LIMIT ?`,
      now-ABSOLUTE_MAX_RETENTION_MS,cleanupRemaining()).toArray();
    for(const row of bound) if(spendCleanupRow()) this.mutateSql("DELETE FROM media_actions WHERE media_action_id=?",row.media_action_id);
    await this.reclaimSettledMedia(lifecycle, 8 - progressed);
  }

  private mediaFenceCanProgress(lifecycle: MetaRow, object: MediaObjectRow): boolean {
    const qualification = this.mediaQualification(lifecycle);
    if (qualification === null) return false;
    return budgetSql(this.ctx.storage.sql).exec<{ present: number }>(
      `SELECT 1 AS present FROM media_object_writes WHERE media_id=? AND r2_key=?
       AND (qualification_id!=? OR state IN ('IN_PROGRESS','WRITE_UNKNOWN')
         OR (write_kind IN ('HEAD','TERMINAL_MARKER','DELETE') AND
           (state='CONDITION_FAILED' OR lifecycle_revision!=?))) LIMIT 1`,
      object.media_id, object.r2_key, qualification.qualificationId, lifecycle.revision,
    ).toArray()[0] === undefined;
  }

  private settledMediaChain(
    lifecycle: MediaInventoryLifecycle,
    mediaId: string,
    r2Key: string,
  ): { terminal: MediaWriteRow; deletion: MediaWriteRow | null } | null {
    const object = this.mediaObject(mediaId);
    if (object === null || (object.r2_key === r2Key && object.state !== "FENCED")) {
      return null;
    }
    const authority = this.mediaQualification(lifecycle);
    if (authority === null) return null;
    const qualification = authority.qualificationId;
    const rows = budgetSql(this.ctx.storage.sql).exec<MediaWriteRow>(
      "SELECT * FROM media_object_writes WHERE media_id=? AND r2_key=? ORDER BY created_at,write_id",
      mediaId, r2Key,
    ).toArray();
    return this.validateSettledMediaChain(lifecycle, object, r2Key, qualification, rows);
  }

  /** Pure ledger validation, also used by terminal preflight with the one
   * conditional marker the existing fence would publish. Prospective success
   * is permission to attempt fencing, never evidence of physical erasure. */
  private validateSettledMediaChain(
    lifecycle: MediaInventoryLifecycle,
    object: MediaObjectRow,
    r2Key: string,
    qualification: string,
    rows: MediaWriteRow[],
  ): { terminal: MediaWriteRow; deletion: MediaWriteRow | null } | null {
    if (rows.length === 0 || rows.some((row) =>
      row.qualification_id !== qualification ||
      !Number.isSafeInteger(row.lifecycle_revision) || row.lifecycle_revision < 1 ||
      row.lifecycle_revision > lifecycle.revision ||
      !Number.isSafeInteger(row.object_revision) || row.object_revision < 1 ||
      row.object_revision > object.revision || row.writer_may_exist !== 0 ||
      row.state === "IN_PROGRESS" || row.state === "WRITE_UNKNOWN" ||
      (row.state === "PREPARED" && (row.settled_at !== null ||
        row.result_etag !== null || row.result_size !== null)) ||
      (row.state !== "PREPARED" && (!Number.isSafeInteger(row.settled_at) ||
        row.settled_at === null || row.settled_at < row.created_at)) ||
      (row.state === "CONDITION_FAILED" &&
        (row.result_etag !== null || row.result_size !== null))
    )) return null;
    const initial = rows.filter((row) => row.write_kind === "INITIAL_MARKER");
    if (initial.length !== 1 || initial[0]!.state !== "SETTLED" ||
        initial[0]!.condition_etag !== null || initial[0]!.result_etag === null ||
        initial[0]!.result_size !== 24) return null;
    const terminals = rows.filter((row) => row.write_kind === "TERMINAL_MARKER");
    if (terminals.length !== 1) return null;
    const terminal = terminals[0]!;
    if (terminal.state !== "SETTLED" || terminal.condition_etag === null ||
        terminal.result_etag === null || terminal.result_size !== 24 ||
        terminal.settled_at === null ||
        (object.r2_key === r2Key &&
          (terminal.result_etag !== object.r2_etag ||
            terminal.object_revision + 1 !== object.revision))) return null;
    const publishers = rows.filter((row) =>
      row.write_kind === "INITIAL_MARKER" || row.write_kind === "PAYLOAD" ||
      row.write_kind === "ROTATION_PAYLOAD"
    );
    if (publishers.some((row) => row.object_revision > terminal.object_revision ||
        (row.write_kind !== "INITIAL_MARKER" && (row.condition_etag === null ||
          !publishers.some((previous) => previous.write_id !== row.write_id &&
            previous.state === "SETTLED" && previous.result_etag === row.condition_etag &&
            previous.object_revision <= row.object_revision)))) ||
        !publishers.some((row) => row.state === "SETTLED" &&
          row.result_etag === terminal.condition_etag && row.result_size !== null)) {
      return null;
    }
    // A current payload operation must belong to this exact physical attempt.
    if (object.r2_key === r2Key && publishers.some((row) =>
      row.write_kind === "PAYLOAD" && row.write_id !== object.physical_attempt_id
    )) return null;
    const deletes = rows.filter((row) => row.write_kind === "DELETE");
    if (deletes.length > 1 || deletes.some((row) =>
      row.condition_etag !== terminal.result_etag ||
      row.object_revision !== terminal.object_revision ||
      row.result_etag !== null || row.result_size !== null ||
      (row.state !== "PREPARED" && row.state !== "SETTLED") ||
      (row.state === "SETTLED" && row.settled_at === null)
    )) return null;
    if (rows.some((row) => row.state === "PREPARED" &&
        row.write_kind !== "DELETE" && !publishers.includes(row))) return null;
    return { terminal, deletion: deletes[0] ?? null };
  }

  private settledMediaCandidates(): { media_id: string; r2_key: string }[] {
    // Filter unresolved chains before the batch limit so they cannot starve work.
    return budgetSql(this.ctx.storage.sql).exec<{ media_id: string; r2_key: string }>(
      `SELECT DISTINCT terminal.media_id,terminal.r2_key
       FROM media_object_writes terminal JOIN media_objects object
         ON object.media_id=terminal.media_id
       WHERE terminal.write_kind='TERMINAL_MARKER' AND terminal.state='SETTLED'
         AND terminal.condition_etag IS NOT NULL
         AND (object.r2_key!=terminal.r2_key OR object.state='FENCED')
         AND NOT EXISTS (SELECT 1 FROM media_object_writes pending
           WHERE pending.media_id=terminal.media_id AND pending.r2_key=terminal.r2_key
             AND pending.state IN ('IN_PROGRESS','WRITE_UNKNOWN'))
       ORDER BY terminal.media_id,terminal.r2_key`,
    ).toArray();
  }

  private async reclaimSettledMedia(
    lifecycle: MetaRow,
    limit = 8,
  ): Promise<void> {
    if (this.hasOrphanMediaWrite()) return;
    const candidates = this.settledMediaCandidates();
    let actionable = 0;
    for (const candidate of candidates) {
      if (actionable === limit) break;
      const proof = this.settledMediaChain(lifecycle, candidate.media_id, candidate.r2_key);
      if (proof === null) continue;
      if (proof.deletion?.state === "SETTLED") {
        this.pruneClosedMediaChain(lifecycle, candidate.media_id, candidate.r2_key);
        continue;
      }
      const finishAttempt = this.beginMediaRetry("mediaDelete", candidate.media_id, candidate.r2_key);
      if (finishAttempt === null) continue;
      actionable++;
      try {
        const writeId = proof.deletion?.write_id ?? crypto.randomUUID();
        const reserved = this.commitAlarmMutation(() => {
          this.assertSameLifecycle(lifecycle);
          const current = this.settledMediaChain(lifecycle, candidate.media_id, candidate.r2_key);
          if (current === null || current.terminal.write_id !== proof.terminal.write_id ||
              current.deletion?.write_id !== proof.deletion?.write_id) return false;
          // No later begin can find these never-started publishing records.
          this.mutateSql(
            `DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?
             AND state='PREPARED' AND writer_may_exist=0
             AND write_kind IN ('INITIAL_MARKER','PAYLOAD','ROTATION_PAYLOAD')`,
            candidate.media_id, candidate.r2_key,
          );
          if (current.deletion === null) { this.insertMediaWrite(
            lifecycle, writeId, candidate.media_id, candidate.r2_key, "DELETE",
            current.terminal.result_etag, current.terminal.object_revision,
          );
          }
          return true;
        });
        if (!reserved) continue;
        const bucket = this.currentMediaBucket();
        if (bucket === null) return;
        let release: () => void;
        try {
          release = this.beginMediaControl(lifecycle, writeId, candidate.r2_key, false);
        } catch (error) {
          if (error instanceof Error &&
              (error.message === "media_admission_busy" ||
                error.message === "media_control_capacity_exhausted")) return;
          throw error;
        }
        try {
          try {
            await bucket.delete(candidate.r2_key);
          } catch (error) {
            // Unknown delete outcomes stay owned, even if a later HEAD is absent.
            this.mutateSql(
              `UPDATE media_object_writes SET state='WRITE_UNKNOWN'
               WHERE write_id=? AND r2_key=? AND state='IN_PROGRESS'`,
              writeId, candidate.r2_key,
            );
            void error;
            continue;
          }
          // Record physical fact before checking whether the caller is still current.
          this.mutateSql(
            `UPDATE media_object_writes SET state='SETTLED',settled_at=?
             WHERE write_id=? AND r2_key=? AND write_kind='DELETE' AND state='IN_PROGRESS'`,
            Date.now(), writeId, candidate.r2_key,
          );
          this.assertSameLifecycle(lifecycle);
          this.pruneClosedMediaChain(lifecycle, candidate.media_id, candidate.r2_key);
        } finally {
          release();
        }
      } finally { finishAttempt(); }
    }
  }

  private pruneClosedMediaChain(lifecycle: MetaRow, mediaId: string, r2Key: string): void {
    this.commitAlarmMutation(() => {
      this.assertSameLifecycle(lifecycle);
      const proof = this.settledMediaChain(lifecycle, mediaId, r2Key);
      const object = this.mediaObject(mediaId);
      if (proof?.deletion?.state !== "SETTLED" || object === null) return;
      const liveAction = this.mediaAction(object.media_action_id);
      if (object.r2_key === r2Key && liveAction !== null &&
          liveAction.state !== "cancelled" && liveAction.expires_at > Date.now()) return;
      this.mutateSql(
        "DELETE FROM media_object_writes WHERE media_id=? AND r2_key=?", mediaId, r2Key,
      );
      if (object.r2_key === r2Key) {
        this.mutateSql(
          "UPDATE media_objects SET r2_etag=NULL WHERE media_id=? AND r2_key=? AND state='FENCED'",
          mediaId, r2Key,
        );
      }
      this.mutateSql(
        `DELETE FROM media_objects WHERE media_id=? AND state='FENCED' AND r2_etag IS NULL
         AND NOT EXISTS (SELECT 1 FROM media_object_writes WHERE media_id=?)
         AND NOT EXISTS (SELECT 1 FROM media_links WHERE media_id=?)`,
        mediaId, mediaId, mediaId,
      );
    });
  }

  private async mediaDownloadResponse(
    lifecycle: MetaRow,
    mediaId: string,
    options: {
      signal?: AbortSignal;
      appAuthority?: AppMediaDownloadAuthority;
      custodyCurrent?: () => void;
    } = {},
  ): Promise<Response> {
    options.custodyCurrent?.();
    if (options.signal?.aborted) throw new Error("media_not_found");
    const object = this.mediaObject(mediaId);
    if (object === null || object.r2_etag === null ||
        (object.state !== "READY_UNREFERENCED" &&
          object.state !== "READY_REFERENCED") ||
        !this.cloudRowAvailable(object)) {
      throw new Error("media_not_found");
    }
    const action = this.mediaAction(object.media_action_id);
    if (action === null || action.media_id !== mediaId ||
        (action.state !== "ready" && action.state !== "committed") ||
        action.expires_at <= Date.now()) {
      throw new Error("media_not_found");
    }
    const status = await this.mediaStatus(lifecycle, action);
    options.custodyCurrent?.();
    if (options.signal?.aborted) throw new Error("media_not_found");
    const intent = status.uploadIntent;
    if (intent === null || status.verifiedSha256 === null ||
        intent.size !== object.plaintext_size) {
      throw new Error("media_not_found");
    }
    this.assertMediaDownloadCurrent(
      lifecycle,
      object,
      action,
      options.appAuthority,
    );
    const releaseSlot = acquireMediaStream(lifecycle.gateway_generation);
    if (releaseSlot === null) throw new Error("media_admission_busy");
    let streamHold;
    try { streamHold = this.operationControl.beginIo("media_get"); }
    catch (error) { releaseSlot(); throw error; }
    const streamPermit = this.operationContext.getStore() ?? streamHold;
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      releaseSlot();
      this.operationControl.settleIo(streamHold);
    };
    const bucket = this.currentMediaBucket();
    if (bucket === null) {
      release();
      throw new Error("media_unavailable");
    }
    let stored: R2Object | R2ObjectBody | null;
    try {
      stored = await bucket.get(object.r2_key, {
        onlyIf: { etagMatches: object.r2_etag },
      });
    } catch (error) {
      release();
      throw error;
    }
    const failure = new Error("media_not_found");
    if (stored === null || !("body" in stored)) {
      release();
      throw failure;
    }
    if (options.signal?.aborted || stored.size !== object.encoded_size ||
        stored.etag !== object.r2_etag || stored.key !== object.r2_key) {
      await cancelOwnedMediaBody(stored.body, failure);
      release();
      throw failure;
    }
    try {
      options.custodyCurrent?.();
      this.assertMediaDownloadCurrent(
        lifecycle,
        object,
        action,
        options.appAuthority,
      );
    } catch (error) {
      await cancelOwnedMediaBody(stored.body, error);
      release();
      throw error;
    }
    let download;
    try {
      download = await createMediaEnvelopeDownload(
        stored.body,
        object.encoded_size,
        object.plaintext_size,
        status.verifiedSha256,
        {
          accountId: lifecycle.account_id,
          accountGeneration: lifecycle.account_generation,
          gatewayId: lifecycle.gateway_id,
          gatewayGeneration: lifecycle.gateway_generation,
          mediaId,
          direction: object.direction,
          physicalAttemptId: object.physical_attempt_id,
        },
        this.dataKeyEnvironment(),
        {
          signal: options.signal,
          beforePlaintext: () => {
            this.operationControl.recheck(streamPermit);
            options.custodyCurrent?.();
            this.assertMediaDownloadCurrent(lifecycle, object, action, options.appAuthority);
          },
        },
      );
    } catch (error) {
      await cancelOwnedMediaBody(stored.body, error);
      release();
      throw error;
    }
    const cleanup = download.completion.then(
      () => undefined,
      () => undefined,
    ).finally(release);
    try {
      options.custodyCurrent?.();
      this.assertMediaDownloadCurrent(
        lifecycle,
        object,
        action,
        options.appAuthority,
      );
      const response = new Response(download.body, {
        headers: {
          // Preserve the verified plaintext length and encoding at the edge.
          "cache-control": "no-store, no-transform",
          "content-type": intent.mime,
          "content-length": String(intent.size),
          "content-disposition":
            `attachment; filename="${safeMediaDispositionFilename(intent.mime, intent.filename)}"`,
        },
      });
      this.ctx.waitUntil(cleanup);
      return response;
    } catch (error) {
      await download.cancel(error);
      await cleanup;
      throw error;
    }
  }

  private assertMediaDownloadCurrent(
    lifecycle: MetaRow,
    object: MediaObjectRow,
    action: MediaActionRow,
    appAuthority?: AppMediaDownloadAuthority,
  ): void {
    this.assertSameLifecycle(lifecycle);
    const currentObject = this.mediaObject(object.media_id);
    const currentAction = this.mediaAction(action.media_action_id);
    if (
      currentObject === null ||
      !sameMediaObjectContentIdentity(currentObject, object) ||
      (currentObject.state !== "READY_UNREFERENCED" &&
        currentObject.state !== "READY_REFERENCED") ||
      !this.cloudRowAvailable(currentObject) ||
      currentAction === null ||
      !sameMediaActionDownloadIdentity(currentAction, action) ||
      (currentAction.state !== "ready" &&
        currentAction.state !== "committed") ||
      currentAction.expires_at <= Date.now()
    ) {
      throw new Error("media_not_found");
    }
    if (appAuthority !== undefined) {
      this.assertAppMediaDownloadAuthority(
        lifecycle,
        object.media_id,
        appAuthority,
      );
    }
  }

  private assertAppMediaDownloadAuthority(
    lifecycle: MetaRow,
    mediaId: string,
    authority: AppMediaDownloadAuthority,
  ): void {
    this.assertSameLifecycle(lifecycle);
    this.assertPrivateMediaProfile({
      accountId: lifecycle.account_id,
      accountGeneration: lifecycle.account_generation,
      gatewayId: lifecycle.gateway_id,
      gatewayGeneration: lifecycle.gateway_generation,
      deviceId: authority.deviceId,
      deviceGeneration: authority.deviceGeneration,
      capabilityRevision: authority.capabilityRevision,
      acceptedCapabilities: authority.acceptedCapabilities,
    });
    if (authority.protocolVersion !== 3) {
      const route=this.ctx.storage.sql.exec<{legacy_channel_id:string|null}>("SELECT c.legacy_channel_id FROM app_events e JOIN relay_conversations c ON c.conversation_id=e.channel_id WHERE e.event_id=?",authority.eventId).toArray()[0];
      if (route === undefined || route.legacy_channel_id === null) throw new Error("media_not_found");
    }
    if (authority.protocolVersion === 3) {
      this.assertRichDeviceProfile(authority.deviceId,authority.deviceGeneration,authority.capabilityRevision,authority.acceptedCapabilities,"conversation_threads");
      const event = this.ctx.storage.sql.exec<{channel_id:string}>("SELECT channel_id FROM app_events WHERE event_id=?",authority.eventId).toArray()[0];
      if (event === undefined || event.channel_id !== authority.conversationId) throw new Error("media_not_found");
      this.conversations().require(authority.channelId!,authority.conversationId!);
    }
    const now = Date.now();
    const authorized = this.ctx.storage.sql.exec<{ present: number }>(
      `SELECT 1 AS present FROM media_links l
       JOIN app_events e ON e.event_id=l.link_id
       JOIN conversation_scopes c ON c.channel_id=e.channel_id
       JOIN event_recipients r ON r.event_sequence=e.sequence
       WHERE l.media_id=? AND l.link_kind='app_event' AND l.link_id=?
         AND l.expires_at>? AND e.expires_at>?
         AND r.device_id=? AND r.device_generation=? AND r.media_id=?
         AND r.responsibility='media_required' AND r.acknowledged=0
         AND r.event_sequence>(SELECT last_ack_cursor FROM devices WHERE device_id=r.device_id)`,
      mediaId,
      authority.eventId,
      now,
      now,
      authority.deviceId,
      authority.deviceGeneration,
      mediaId,
    ).toArray()[0];
    if (authorized === undefined) throw new Error("media_not_found");
  }

  private async encrypt(
    plaintext: string,
    identity: StoredContentIdentity,
    storageFormat: ContentStorageFormat = "rich_payload_v1",
  ): Promise<EncryptedContent> {
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE") {
      throw new Error("gateway_not_initialized");
    }
    return encryptContent(
      plaintext,
      {
        accountId: meta.account_id,
        accountGeneration: meta.account_generation,
        gatewayId: meta.gateway_id,
        gatewayGeneration: meta.gateway_generation,
        ...identity,
      },
      this.dataKeyEnvironment(),
      storageFormat,
    );
  }

  private withFingerprintOperation<T>(work: () => Promise<T>): Promise<T> {
    return this.withOperationServing(() => this.withFingerprintPreparation(work));
  }
  private withCloudWrite<T>(work: () => Promise<T>): Promise<T> {
    return this.withFingerprintOperation(async () => {
      try { return await this.cloudBudget().run(32 * 1024 * 1024, work); }
      finally {
        // Returning shared credit is another I/O boundary. An immediate alarm
        // may have fired there; settle the durable cleanup intent afterwards.
        await this.settleAlarmReconciliation();
      }
    });
  }

  private async withFingerprintPreparation<T>(
    work: () => Promise<T>,
  ): Promise<T> {
    if (this.fingerprintContext.getStore() !== undefined) return work();
    let writerVersion: number | Error;
    try {
      writerVersion = selectFingerprintVersion(this.env);
    } catch {
      writerVersion = new Error("outbound_temporarily_unavailable");
    }
    const preparation: FingerprintPreparation = {
      writerVersion,
      sideEffects: false,
      requested: new Map(),
      comparisons: new Map(),
      inputs: new WeakMap(),
    };
    return this.fingerprintContext.run(preparation, async () => {
      for (let restart = 0;; restart++) {
        // This flag belongs to the logical request, not the object's global SQL
        // change count: other requests may commit while its crypto is held.
        try {
          return await work();
        } catch (error) {
          if (!(error instanceof FingerprintPreparationRestart)) throw error;
          if (restart >= 3 || preparation.sideEffects) {
            throw new Error("outbound_temporarily_unavailable");
          }
          this.assertOperationServing();
        }
      }
    });
  }

  private fingerprintSideEffect(): void {
    const preparation = this.fingerprintContext.getStore();
    if (preparation !== undefined) preparation.sideEffects = true;
  }

  private fingerprintWriterVersion(): number {
    const version = this.fingerprintContext.getStore()?.writerVersion;
    if (version instanceof Error) throw version;
    return version ?? selectFingerprintVersion(this.env);
  }

  private async fingerprint(
    meta: MetaRow,
    purpose: FingerprintPurpose,
    value: string,
    keyVersion = this.fingerprintWriterVersion(),
    comparisonVersions: readonly number[] = [],
  ): Promise<TaggedFingerprint> {
    if (!validFingerprintVersion(keyVersion)) {
      throw new Error("outbound_temporarily_unavailable");
    }
    const identity = {
      accountId: meta.account_id,
      accountGeneration: meta.account_generation,
      gatewayId: meta.gateway_id,
      gatewayGeneration: meta.gateway_generation,
    };
    const key = JSON.stringify([identity, purpose, value]);
    const context = this.fingerprintContext.getStore();
    const versions = new Set([
      keyVersion,
      ...comparisonVersions,
      ...(context?.requested.get(key) ?? []),
    ]);
    let selected!: TaggedFingerprint;
    for (const version of versions) {
      // Only the exact stored versions requested by comparison snapshots are
      // prepared; the configured ring is never searched for a matching hash.
      const tagged = await fingerprintAtVersion(
        identity,
        purpose,
        value,
        version,
        this.env,
      );
      context?.comparisons.set(JSON.stringify([key, version]), tagged);
      context?.inputs.set(tagged, { meta, purpose, value, key });
      if (version === keyVersion) selected = tagged;
    }
    return selected;
  }

  private fingerprintAtPreparedVersion(
    tagged: TaggedFingerprint,
    version: number,
  ): TaggedFingerprint {
    if (!validFingerprintVersion(version)) {
      throw new Error("outbound_temporarily_unavailable");
    }
    if (tagged.keyVersion === version) return tagged;
    const context = this.fingerprintContext.getStore();
    const input = context?.inputs.get(tagged);
    if (context === undefined || input === undefined) {
      throw new Error("outbound_temporarily_unavailable");
    }
    const prepared = context.comparisons.get(
      JSON.stringify([input.key, version]),
    );
    if (prepared !== undefined) return prepared;
    const requested = context.requested.get(input.key) ?? new Set<number>();
    requested.add(version);
    context.requested.set(input.key, requested);
    throw new FingerprintPreparationRestart();
  }

  private sameFingerprintMessageMetadata(
    left: MessageRow,
    right: MessageRow,
  ): boolean {
    if (left.fingerprint_key_version !== right.fingerprint_key_version) {
      if (this.fingerprintContext.getStore() !== undefined) {
        throw new FingerprintPreparationRestart();
      }
      throw new Error("outbound_temporarily_unavailable");
    }
    return sameMessageMetadata(left, right);
  }

  private sameFingerprintMediaMetadata(
    left: MediaActionRow,
    right: MediaActionRow,
  ): boolean {
    // Media comparisons may follow a body read; they cannot restart that stream.
    if (left.fingerprint_key_version !== right.fingerprint_key_version) {
      throw new Error("outbound_temporarily_unavailable");
    }
    return sameMediaActionMetadata(left, right);
  }

  private fingerprintMatches(
    hash: string,
    version: number,
    tagged: TaggedFingerprint,
  ): boolean {
    const prepared = this.fingerprintAtPreparedVersion(tagged, version);
    return constantTimeEqual(hash, prepared.digest);
  }

  private writeFingerprint(tagged: TaggedFingerprint): TaggedFingerprint {
    // Fresh retained records always use the captured positive writer. Unchanged
    // content edits preserve their old digest directly and never call this helper.
    return this.fingerprintAtPreparedVersion(tagged, this.fingerprintWriterVersion());
  }

  private async decrypt(
    row: {
      aad_version: number;
      key_version: number;
      nonce: ArrayBuffer;
      ciphertext: ArrayBuffer;
    },
    input: StoredContentIdentity,
  ): Promise<DecryptedContent> {
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE") {
      throw new Error("gateway_not_initialized");
    }
    const decrypted = await decryptContent(
      {
        aadVersion: row.aad_version,
        keyVersion: row.key_version,
        nonce: row.nonce,
        ciphertext: row.ciphertext,
      },
      {
        accountId: meta.account_id,
        accountGeneration: meta.account_generation,
        gatewayId: meta.gateway_id,
        gatewayGeneration: meta.gateway_generation,
        ...input,
        expiresAt: cloudAuthenticatedExpiry(this.ctx.storage.sql, input),
      },
      this.dataKeyEnvironment(),
    );
    await this.waitAtCryptoBarrier("decrypt", input);
    this.assertSameLifecycle(meta);
    return decrypted;
  }

  private richPayloadFromDecrypted(
    decrypted: DecryptedContent,
  ): StoredRichPayloadV1 {
    try {
      return decodeStoredRichPayload(decrypted);
    } catch (error) {
      void error;
      throw new Error("retained_content_unavailable");
    }
  }

  private inboundPayloadFromDecrypted(
    decrypted: DecryptedContent,
  ): StoredInboundPayloadV1 {
    try {
      return decodeStoredInboundPayload(decrypted);
    } catch (error) {
      void error;
      throw new Error("retained_content_unavailable");
    }
  }

  private async waitAtCryptoBarrier(
    point: CryptoBarrierPoint,
    target?: Pick<StoredContentIdentity, "kind" | "recordId">,
  ): Promise<void> {
    const barrier = this.cryptoBarrier;
    if (barrier === null || barrier.point !== point) return;
    // Push alarms also decrypt. A content-scoped test must observe its own
    // record, rather than whichever background operation reaches crypto first.
    if (barrier.target !== undefined &&
        (barrier.target.kind !== target?.kind || barrier.target.recordId !== target?.recordId)) return;
    barrier.markEntered();
    await barrier.release;
    if (this.cryptoBarrier === barrier) this.cryptoBarrier = null;
  }

  private async waitAtClaimedCryptoBarrier(
    point: CryptoBarrierPoint,
  ): Promise<void> {
    const barrier = this.cryptoBarrier;
    if (barrier === null || barrier.point !== point || barrier.claimed) return;
    barrier.claimed = true;
    barrier.markEntered();
    await barrier.release;
    if (this.cryptoBarrier === barrier) this.cryptoBarrier = null;
  }

  private failAtOutboundPoint(point: OutboundFaultPoint): void {
    if (this.outboundFault !== point) return;
    this.outboundFault = null;
    throw new Error(`test_outbound_fault_${point}`);
  }

  private dataKeyEnvironment(): DataKeyEnvironment {
    return this.testDataKeys ?? this.env;
  }

  private assertTestMode(): void {
    if (Reflect.get(this.env, "RELAY_TEST_MODE") !== "true") {
      throw new Error("test_rpc_unavailable");
    }
  }

  private rememberAutoTitleSample(id: string, messageId: string, text: string, expiresAt: number): void {
    try {
      if (this.getBindingMode() === "e2e_v1" || !(this.titleEnabledOverride ?? this.env.RELAY_AUTO_TITLE_ENABLED === "true")) return;
      const now = Date.now();
      for (const [key, sample] of this.titleUserSamples) if (sample.expiresAt <= now) this.titleUserSamples.delete(key);
      const conversation = this.conversations().get(id);
      if (conversation?.revision !== 1 || conversation.title !== null && conversation.title !== "" ||
          this.conversations().autoTitleUserId(id) !== messageId || this.titleUserSamples.has(id)) return;
      // The existing queue may be ACKed before the reply. Keep only a bounded RAM
      // sample, never a new persisted copy or a WebSocket attachment payload.
      if (this.titleUserSamples.size < v3.MAX_LIVE_CONVERSATIONS_PER_GATEWAY) {
        this.titleUserSamples.set(id,{messageId,text:[...text].slice(0,600).join(""),expiresAt});
      }
    } catch { autoTitleLog("failed", "sample_unavailable"); }
  }

  private scheduleAutoTitle(lifecycle: MetaRow, id: string, replyId: string): void {
    // This check precedes all legacy storage and content access.
    if (this.getBindingMode() === "e2e_v1") { autoTitleLog("skipped", "encrypted_gateway"); return; }
    try {
      const store = this.conversations();
      const sample = this.titleUserSamples.get(id);
      this.titleUserSamples.delete(id);
      const claim = this.commitAlarmMutation(() => store.claimAutoTitle(id, replyId));
      if (claim === null) { autoTitleLog("skipped", "ineligible"); return; }
      this.ctx.waitUntil(runAutoTitle({
        store, claim, model: this.titleModel ?? (typeof this.env.AI?.run === "function" ? this.env.AI : undefined),
        modelName: this.env.RELAY_TITLE_MODEL || DEFAULT_TITLE_MODEL,
        enabled: () => this.titleEnabledOverride ?? this.env.RELAY_AUTO_TITLE_ENABLED === "true",
        current: () => {
          if (this.getBindingMode() === "e2e_v1" || !this.operationServingAvailable()) return false;
          const current = this.meta();
          return current !== null && current.state === "ACTIVE" && current.revision === lifecycle.revision &&
            current.account_id === lifecycle.account_id && current.account_generation === lifecycle.account_generation &&
            current.gateway_id === lifecycle.gateway_id && current.gateway_generation === lifecycle.gateway_generation;
        },
        transaction: work => this.commitAlarmMutation(work),
        read: async messageId => {
          if (sample?.messageId === messageId && sample.expiresAt > Date.now()) return sample.text;
          const row = this.message(id, messageId);
          if (row === null || row.key_version === null || row.nonce === null || row.ciphertext === null || row.expires_at <= Date.now()) throw new Error("input_unavailable");
          const decrypted = await this.decrypt({ aad_version:row.aad_version,key_version:row.key_version,
            nonce:row.nonce,ciphertext:row.ciphertext }, {
            kind:"message",recordId:`${id}:${messageId}`,channelId:id,messageId,
            direction:row.direction === "user" ? "app_to_hermes" : "hermes_to_app",
            eventType:"message_content",createdAt:row.created_at,expiresAt:row.expires_at,revision:row.revision,
          });
          return this.richPayloadFromDecrypted(decrypted).fallbackText;
        },
        notify: () => this.sendLive(lifecycle, topologyChangedEvent),
      }).catch(() => { autoTitleLog("failed", "background_error"); }));
    } catch { autoTitleLog("failed", "admission_error"); }
  }

  private conversations(): ConversationStore { return new ConversationStore(this.ctx.storage.sql,this.ctx.storage.kv); }

  private assertRootMessageIdentityAvailable(rootId: string, conversationId: string, messageId: string): void {
    this.conversations().assertRootMessageIdentityAvailable(rootId,conversationId,messageId);
  }

  private submission(
    channelId: string,
    messageId: string,
  ): {
    content_hash: string;
    fingerprint_key_version: number;
    buffer_id: string;
    event_id: string;
    event_sequence: number;
  } | null {
    return (
      this.ctx.storage.sql
        .exec<{
          content_hash: string;
          fingerprint_key_version: number;
          buffer_id: string;
          event_id: string;
          event_sequence: number;
        }>(
          `SELECT content_hash, fingerprint_key_version, buffer_id, event_id, event_sequence
           FROM user_submissions
           WHERE channel_id = ? AND client_message_id = ? AND expires_at > ?`,
          channelId,
          messageId,
          Date.now(),
        )
        .toArray()[0] ?? null
    );
  }

  private duplicateSubmission(
    meta: MetaRow,
    input: SubmitUserMessageInput,
    duplicate: {
      content_hash: string;
      fingerprint_key_version: number;
      buffer_id: string;
      event_id: string;
      event_sequence: number;
    },
    contentHash: TaggedFingerprint,
  ): SubmitUserMessageResult {
    if (
      !this.fingerprintMatches(
        duplicate.content_hash,
        duplicate.fingerprint_key_version,
        contentHash,
      )
    ) throw new Error("idempotency_conflict");
    return {
      gatewayId: meta.gateway_id,
      channelId: input.channelId,
      messageId: input.clientMessageId,
      bufferId: duplicate.buffer_id,
      eventId: duplicate.event_id,
      sequence: duplicate.event_sequence,
    };
  }

  private assertEventAndByteCapacity(additionalBytes: number, channelId?: string): void {
    if (!Number.isSafeInteger(additionalBytes)) {
      throw new Error("undelivered_byte_quota_exceeded");
    }
    this.assertPromptCapacity(additionalBytes, 0, 0, channelId);
  }

  private hasEventAndByteCapacity(additionalBytes: number, channelId?: string): boolean {
    this.commitAlarmMutation(() => this.cleanup().releaseInactiveDispatch(Date.now(), channelId));
    return Number.isSafeInteger(additionalBytes) && this.hasByteCapacity(additionalBytes);
  }

  private undeliveredBytes(): number {
    return sqlBudgetLabel("undeliveredBytes", () => this.undeliveredBytesMeasured());
  }

  private undeliveredBytesMeasured(): number {
    const sql = budgetSql(this.ctx.storage.sql);
    if (this.undeliveredLedgerReady) {
      const ledger = sql.exec<{ bytes: number | null }>(
        "SELECT undelivered_bytes AS bytes FROM gateway_meta WHERE singleton = 1",
      ).toArray()[0]?.bytes;
      if (typeof ledger === "number") return ledger;
    }
    // Unknown ledger (not yet migrated, or no meta row): the exact scan is
    // the contract. Reads never repair; migration and activation do.
    return sql.exec<{ bytes: number }>(`${UNDELIVERED_BYTES_SCAN_SQL} AS bytes`)
      .one().bytes;
  }

  /** Installs the byte ledger and rebuilds it whenever its coverage could have
   * lapsed. A missing trigger means some payload table was (re)created without
   * one, so the stored total may have missed writes and is recomputed. */
  private ensureUndeliveredByteLedger(): void {
    const sql = this.ctx.storage.sql;
    if (!columnExists(sql, "gateway_meta", "undelivered_bytes")) {
      sql.exec("ALTER TABLE gateway_meta ADD COLUMN undelivered_bytes INTEGER");
    }
    const names = UNDELIVERED_BYTE_TRIGGERS.map((trigger) => trigger.name);
    const present = sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM sqlite_master
       WHERE type = 'trigger' AND name IN (${names.map(() => "?").join(",")})`,
      ...names,
    ).one().count;
    if (present !== names.length) {
      for (const trigger of UNDELIVERED_BYTE_TRIGGERS) {
        sql.exec(`CREATE TRIGGER IF NOT EXISTS ${trigger.name} ${trigger.sql}
          BEGIN
            UPDATE gateway_meta
            SET undelivered_bytes = undelivered_bytes + (${trigger.delta})
            WHERE singleton = 1 AND undelivered_bytes IS NOT NULL;
          END`);
      }
      sql.exec("UPDATE gateway_meta SET undelivered_bytes = NULL");
    }
    // Do not even prepare a historical recount once the ledger is known.
    if(sql.exec("SELECT 1 FROM gateway_meta WHERE singleton=1 AND undelivered_bytes IS NULL").toArray().length>0) {
      sql.exec(`UPDATE gateway_meta SET undelivered_bytes = (${UNDELIVERED_BYTES_SCAN_SQL}) WHERE undelivered_bytes IS NULL`);
    }
  }

  private deleteCompletedEvents(now: number, deviceId?: string, throughCursor?: number, afterCursor = 0): void {
    return sqlBudgetLabel("deleteCompletedEvents", () => this.deleteCompletedEventsMeasured(now, deviceId, throughCursor, afterCursor));
  }

  private pushCounts(): RetentionPushCounts { return new RetentionPushCounts(this.ctx.storage.sql); }

  private cleanup(): RetentionCleanup {
    return new RetentionCleanup(this.ctx.storage.sql, (row, now, countMissed) => this.removeRetainedEvent(row, now, countMissed),
      (bufferId, now) => this.removeRetainedQueue(bufferId, now), JSON.stringify(genericFailure), this.ctx.storage.kv, this.retentionLimits);
  }

  private deleteCompletedEventsMeasured(now: number, _deviceId?: string, _throughCursor?: number, _afterCursor = 0): void {
    this.touchConnectedDevices();
    if (_deviceId !== undefined && _throughCursor !== undefined) {
      this.cleanup().compactAcknowledged(now, _afterCursor, _throughCursor);
    } else {
      this.cleanup().wake(now);
      this.cleanup().compact(now);
    }
  }

  private removeRetainedEvent(row: CleanupEvent, now: number, countMissed = true): void {
    const missed = countMissed ? this.cleanup().unacknowledgedMessages(row, now) : [];
    const freedMedia = new Set(budgetSql(this.ctx.storage.sql).exec<{ media_id: string }>(
      "SELECT media_id FROM media_links WHERE link_kind='app_event' AND link_id=?", row.event_id,
    ).toArray().map(link => link.media_id));
    this.mutateSql("DELETE FROM media_links WHERE link_kind='app_event' AND link_id=?", row.event_id);
    this.mutateSql("DELETE FROM event_recipients WHERE event_sequence=?", row.sequence);
    this.mutateSql("DELETE FROM push_dispatches WHERE sequence=?", row.sequence);
    this.mutateSql("DELETE FROM push_deliveries WHERE event_sequence=?", row.sequence);
    this.mutateSql("DELETE FROM app_events WHERE sequence=?", row.sequence);
    this.scrubMessageIfUnneeded(row.channel_id, row.message_id);
    this.cleanup().recordMissed(row, missed);
    this.expireUnlinkedMedia(freedMedia, now);
  }

  private removeRetainedQueue(bufferId: string, now: number): void {
    const media = new Set(budgetSql(this.ctx.storage.sql).exec<{ media_id: string }>(
      "SELECT media_id FROM media_links WHERE link_kind='inbound_queue' AND link_id=?", bufferId,
    ).toArray().map(row => row.media_id));
    this.mutateSql("DELETE FROM media_links WHERE link_kind='inbound_queue' AND link_id=?", bufferId);
    this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id=?", bufferId);
    this.cleanup().invalidatePressure();
    this.expireUnlinkedMedia(media, now);
  }

  private scrubMessageIfUnneeded(channelId: string, messageId: string): void {
    const event = budgetSql(this.ctx.storage.sql)
      .exec<{ present: number }>(
        `SELECT 1 AS present FROM app_events
         WHERE channel_id = ? AND message_id = ? LIMIT 1`,
        channelId,
        messageId,
      )
      .toArray()[0];
    if (event === undefined) {
      this.mutateSql(
        `UPDATE messages SET key_version = NULL, nonce = NULL,
             ciphertext = NULL
         WHERE channel_id = ? AND message_id = ? AND direction = 'hermes'`,
        channelId,
        messageId,
      );
      this.mutateSql(
        `DELETE FROM messages
         WHERE channel_id = ? AND message_id = ? AND direction = 'user'`,
        channelId,
        messageId,
      );
    }
  }

  private purgeExpiredRowsThrottled(now: number, beforeWrite = false): boolean {
    if (now >= this.lastPurgeAt && now < this.lastPurgeAt + 60_000) {
      if (!beforeWrite) return false;
      // A send must still be able to reuse an expired key or freed quota slot.
      // Indexed minima avoid a sweep unless retained data actually expired.
      const expired = ["messages", "inbound_queue", "app_events", "user_submissions",
        "app_prompts", "app_prompt_answers", "app_control_actions", "outbound_requests",
        "push_dispatches", "push_deliveries", "devices"].some((table) => {
        const row = budgetSql(this.ctx.storage.sql).exec<{ expires_at: number }>(
          `SELECT expires_at FROM ${table} ORDER BY expires_at LIMIT 1`,
        ).toArray()[0];
        return row !== undefined && row.expires_at <= now;
      });
      if (!expired) return false;
    }
    this.purgeExpiredRows(now);
    return true;
  }

  private purgeExpiredQueueForWrite(now: number, channelId: string): void {
    // Most sends have no expired queue debt. Keep those on an indexed read;
    // an empty cleanup transaction would still rewrite the whole alarm plan.
    const sql = budgetSql(this.ctx.storage.sql);
    if (sql.exec("SELECT 1 FROM inbound_queue WHERE expires_at<=? LIMIT 1", now).toArray().length === 0) return;
    this.commitAlarmMutation(() => {
      // The channel owns at most 64 queue slots. Reserve this much of the
      // shared batch before history can consume it, including global pressure.
      let remaining = Math.min(MAX_CHANNEL_INBOUND_QUEUE, withCleanupAdmission(cleanupRemaining));
      for (const local of [true, false]) {
        if (remaining === 0) break;
        const drain = () => {
          const rows = sql.exec<{ buffer_id: string }>(local
            ? `SELECT buffer_id FROM inbound_queue WHERE channel_id=? AND expires_at<=? ORDER BY sequence LIMIT ?`
            : `SELECT buffer_id FROM inbound_queue WHERE expires_at<=? ORDER BY expires_at LIMIT ?`,
            ...(local ? [channelId, now, Math.min(remaining, cleanupRemaining())] : [now, Math.min(remaining, cleanupRemaining())])).toArray();
          for (const row of rows) if (spendCleanupRow()) {
            this.removeRetainedQueue(row.buffer_id, now);
            remaining--;
          }
        };
        if (local) withCleanupAdmission(drain); else drain();
      }
    });
  }

  private purgeBeforeRetainedWrite(now: number, channelId: string, throttled = false): void {
    reserveCleanupForWrite();
    this.touchConnectedDevices();
    this.purgeExpiredQueueForWrite(now, channelId);
    if (this.cleanup().hasPressure(channelId)) this.commitAlarmMutation(() => {
      // Commit safe dispatch demotions before ranking and payload retries.
      // A quota rollback must not repeat this same bounded scan per attempt.
      this.cleanup().releaseInactiveDispatch(now, channelId);
      this.cleanup().advanceAdmission(channelId, now);
    });
    sqlBudgetLabel("retentionAdmissionCleanup", () => {
      const usage = budgetSql(this.ctx.storage.sql).exec<{ bytes: number; events: number; receipts: number }>(
        "SELECT bytes,events,receipts FROM retained_usage WHERE channel_id=?", channelId).toArray()[0];
      // Admission gets the shared batch before unrelated housekeeping. The
      // margin covers a whole batch or a frame's encrypted copies/metadata;
      // expiry still has its indexed alarm deadline and durable scan cursor.
      if (usage !== undefined && (usage.events >= MAX_CHANNEL_RETAINED_EVENTS-CLEANUP_BATCH_ROWS ||
          usage.receipts >= MAX_CHANNEL_RETAINED_RECEIPTS-CLEANUP_BATCH_ROWS ||
          usage.bytes >= MAX_CHANNEL_RETAINED_BYTES-4*MAX_FRAME_BYTES)) {
        this.commitAlarmMutation(() => this.cleanup().wake(now+1000));
        return;
      }
      if (throttled) this.purgeExpiredRowsThrottled(now, true);
      else this.purgeExpiredRows(now);
    });
  }

  private purgeExpiredRows(now: number): void {
    return sqlBudgetLabel("purgeExpiredRows", () => this.purgeExpiredRowsMeasured(now));
  }

  private purgeExpiredRowsMeasured(now: number): void {
    if (!this.schemaReady || this.erased) return;
    this.ctx.storage.transactionSync(() => reconcileCloudHistory(this.ctx.storage.sql, this.ctx.storage.kv, this.cloudPlan(), now));
    this.touchConnectedDevices();
    // Logical deletion is immediate in live state. Separate provider recovery
    // history ages out under the provider's own retention policy.
    let expiredDeviceIds: string[] = [];
    this.commitAlarmMutation(() => {
      // Media freed by this sweep. An object whose last link the sweep removed
      // is unreachable from that instant; leaving it on its own horizon is the
      // stranding this collects instead.
      const freedMedia = new Set<string>();
      const unlinkExpired = (
        kind: "app_event" | "inbound_queue",
        id: string,
      ): void => {
        for (
          const link of budgetSql(this.ctx.storage.sql)
            .exec<{ media_id: string }>(
              "SELECT media_id FROM media_links WHERE link_kind=? AND link_id=?",
              kind,
              id,
            ).toArray()
        ) freedMedia.add(link.media_id);
        this.mutateSql(
          "DELETE FROM media_links WHERE link_kind=? AND link_id=?",
          kind,
          id,
        );
      };
      const expiredEvents = budgetSql(this.ctx.storage.sql).exec<CleanupEvent>(
        `SELECT sequence,event_id,channel_id,message_id,snapshot_count FROM app_events
         WHERE expires_at<=? ORDER BY expires_at,sequence LIMIT ?`, now, cleanupRemaining(),
      ).toArray();
      for (const event of expiredEvents) {
        if (!spendCleanupRow(eventCleanupCost(event))) break;
        this.removeRetainedEvent(event, now);
      }
      const expiredQueue = budgetSql(this.ctx.storage.sql).exec<{ buffer_id: string }>(
        "SELECT buffer_id FROM inbound_queue WHERE expires_at<=? ORDER BY expires_at LIMIT ?", now, cleanupRemaining(),
      ).toArray();
      for (const row of expiredQueue) {
        if (!spendCleanupRow()) break;
        unlinkExpired("inbound_queue", row.buffer_id);
        this.mutateSql("DELETE FROM inbound_queue WHERE buffer_id=?", row.buffer_id);
      }
      this.expireUnlinkedMedia(freedMedia, now);
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions", "messages",
        "user_submissions", "outbound_requests", "push_dispatches", "push_deliveries"]) {
        if(table==="app_prompts") {
          if(cleanupRemaining()===0) continue;
          const key="retention-prompt-expiry-page:v1";
          const saved=this.ctx.storage.kv.get<{expiry:number;rowid:number}>(key) ?? {expiry:0,rowid:0};
          const sql=budgetSql(this.ctx.storage.sql);
          const physical=retentionExpiryPage(sql,"app_prompts",saved.expiry,saved.rowid,cleanupRemaining(),now);
          const due=physical.filter(row=>row.expires_at<=now);
          for(const row of due) {
            const linked=sql.exec(`SELECT 1 FROM app_prompts p JOIN app_events e
              ON e.channel_id=p.channel_id AND e.message_id=p.prompt_message_id WHERE p.rowid=? LIMIT 1`,row.rowid).toArray().length>0;
            if(!linked && spendCleanupRow()) this.mutateSql("DELETE FROM app_prompts WHERE rowid=?",row.rowid);
          }
          const last=due.at(-1);
          if(last!==undefined && due.length===physical.length) this.ctx.storage.kv.put(key,{expiry:last.expires_at,rowid:last.rowid});
          else this.ctx.storage.kv.delete(key);
          continue;
        }
        const rows = budgetSql(this.ctx.storage.sql).exec<{ rowid: number }>(
          `SELECT rowid FROM ${table} WHERE expires_at<=?
            ORDER BY expires_at LIMIT ?`, now, cleanupRemaining(),
        ).toArray();
        for (const row of rows) {
          if (!spendCleanupRow()) break;
          this.mutateSql(`DELETE FROM ${table} WHERE rowid=?`, row.rowid);
        }
      }
      this.mutateSql(
        `UPDATE devices SET media_ack_replay_json = NULL, media_ack_fingerprint_key_version = 0,
             media_ack_replay_expires_at = 0, revision = revision + 1
         WHERE media_ack_replay_expires_at != 0
           AND media_ack_replay_expires_at <= ?`,
        now,
      );
      const orphanPushes = budgetSql(this.ctx.storage.sql).exec<{ rowid: number }>(
        `SELECT p.rowid FROM devices d CROSS JOIN push_deliveries p ON p.device_id=d.device_id
         WHERE (d.revoked_at IS NOT NULL OR d.expires_at<=? OR NOT EXISTS (SELECT 1 FROM device_push_registrations r WHERE r.device_id=d.device_id)) LIMIT ?`, now, cleanupRemaining(),
      ).toArray();
      for (const row of orphanPushes) {
        if (spendCleanupRow()) this.mutateSql("DELETE FROM push_deliveries WHERE rowid=?", row.rowid);
      }
      const expiredDevices = budgetSql(this.ctx.storage.sql)
        .exec<{ device_id: string }>(
          "SELECT device_id FROM devices WHERE expires_at <= ?",
          now,
        )
        .toArray();
      expiredDeviceIds = expiredDevices.map((device) => device.device_id);
      for (const device of expiredDevices) {
        this.mutateSql("DELETE FROM retention_push_backfills WHERE device_id=?", device.device_id);
        this.ctx.storage.kv.delete("retention-legacy-page:v1:"+device.device_id);
        this.ctx.storage.kv.delete("retention-read-page:v1:"+device.device_id);
        this.cleanup().forgetGaps("device_id",device.device_id);
        this.mutateSql("DELETE FROM history_gap_counts WHERE device_id=?", device.device_id);
        this.mutateSql(
          "DELETE FROM device_push_registrations WHERE device_id = ?",
          device.device_id,
        );
        this.mutateSql(
          "DELETE FROM push_terminal_failure_state WHERE device_id=?", device.device_id,
        );
      }
      this.mutateSql(`DELETE FROM devices WHERE expires_at<=? AND NOT EXISTS
        (SELECT 1 FROM push_deliveries p WHERE p.device_id=devices.device_id)`, now);
      if (expiredDeviceIds.length > 0) {
        const cursor = budgetSql(this.ctx.storage.sql).exec<{ cursor: number }>("SELECT cursor FROM retention_cleanup WHERE singleton=1").one().cursor;
        if (cursor === 0 && this.cleanup().due() > now) this.cleanup().wake(now);
      }
    });
    this.lastPurgeAt = now;
    if (expiredDeviceIds.length === 0) return;
    refreshUiBlockDescriptors(this.ctx);
    const expired = new Set(expiredDeviceIds);
    for (const socket of this.ctx.getWebSockets("app")) {
      const attachment = socket.deserializeAttachment() as
        | SocketAttachment
        | null;
      if (attachment?.role === "app" && attachment.deviceId !== undefined &&
          expired.has(attachment.deviceId)) {
        socket.close(4404, "device_not_found");
      }
    }
  }

  private projectAlarmPlan(now: number): AlarmPlan {
    return sqlBudgetLabel("projectAlarmPlan", () => this.projectAlarmPlanMeasured(now));
  }

  private projectAlarmPlanMeasured(now: number): AlarmPlan {
    const meta = this.meta();
    const plan = emptyAlarmPlan();
    if (meta === null || meta.state !== "ACTIVE") return plan;
    const alertAt = this.serverAlerts().nextAlarm();
    if (alertAt !== null) plan.serverAlerts = { due: alertAt, count: 1, generation: 0 };
    for (const table of [
      "messages",
      "inbound_queue",
      "app_events",
      "user_submissions",
      "app_prompts",
      "app_prompt_answers",
      "app_control_actions",
      "outbound_requests",
      "push_dispatches",
      "push_deliveries",
      "devices",
    ] as const) {
      const row = budgetSql(this.ctx.storage.sql).exec<{ due: number }>(
        `SELECT expires_at AS due FROM ${table} ORDER BY expires_at LIMIT 1`).toArray()[0];
      // Evidence counts occupied obligation families, not retained payload rows.
      // The same first-row probe proves presence and the exact earliest due.
      plan[table] = { due: row?.due ?? null, count: row === undefined ? 0 : 1, generation: 0 };
    }
    if (this.retentionCleanupReady) {
      if (this.pushCounts().pending()) plan.app_events = { due: Math.min(plan.app_events.due ?? now+1000,now+1000),count: 1,generation: 0 };
      const cleanupDue = this.cleanup().pendingDue(plan.app_events.count>0);
      if (cleanupDue !== null) plan.app_events = { due: Math.min(plan.app_events.due ?? cleanupDue, cleanupDue), count: 1, generation: 0 };
      const backfillDue = this.cleanup().backfillDue();
      if (backfillDue !== null) plan.app_events = { due: Math.min(plan.app_events.due ?? backfillDue, backfillDue), count: 1, generation: 0 };
      const deletedDue = this.cleanup().deletedChannelDue();
      if (deletedDue !== null) plan.app_events = { due: Math.min(plan.app_events.due ?? deletedDue, deletedDue), count: 1, generation: 0 };
      const supersessionDue = this.cleanup().supersessionDue();
      if (supersessionDue !== null) plan.app_events = { due: Math.min(plan.app_events.due ?? supersessionDue, supersessionDue), count: 1, generation: 0 };
      const pressureDue = this.cleanup().pressureDue();
      if (pressureDue !== null) plan.app_events = { due: Math.min(plan.app_events.due ?? pressureDue, pressureDue), count: 1, generation: 0 };
    }
    const orphanPush = budgetSql(this.ctx.storage.sql).exec(`SELECT 1 FROM devices d
      CROSS JOIN push_deliveries p ON p.device_id=d.device_id
      WHERE d.revoked_at IS NOT NULL OR d.expires_at<=? OR NOT EXISTS (SELECT 1 FROM device_push_registrations r WHERE r.device_id=d.device_id) LIMIT 1`, now).toArray()[0];
    if (orphanPush !== undefined) plan.push_deliveries.due = Math.min(plan.push_deliveries.due ?? now+1000, now+1000);
    // Filter expiry and lease state only within fixed index pages. A residual
    // SQL predicate before LIMIT can otherwise read all historical jobs. When
    // an expired prefix fills a page, its own expiry alarm already runs first.
    const pushSql=budgetSql(this.ctx.storage.sql), pageSize=80;
    const unleased=pushSql.exec<{device_id:string;next_attempt_at:number;expires_at:number}>(`SELECT device_id,next_attempt_at,expires_at FROM push_deliveries
      WHERE lease_id IS NULL ORDER BY next_attempt_at LIMIT ?`,pageSize).toArray();
    const leased=pushSql.exec<{device_id:string;next_attempt_at:number;lease_until:number;expires_at:number}>(`SELECT device_id,next_attempt_at,lease_until,expires_at FROM push_deliveries
      WHERE lease_id IS NOT NULL ORDER BY next_attempt_at LIMIT ?`,pageSize).toArray();
    const future=pushSql.exec<{device_id:string;lease_until:number;expires_at:number}>(`SELECT device_id,lease_until,expires_at FROM push_deliveries
      WHERE lease_id IS NOT NULL AND lease_until>? ORDER BY lease_until LIMIT ?`,now,pageSize).toArray();
    const providerDues=new Map<string,number>();
    const pushDues=[...unleased.filter(row=>row.expires_at>now).map(row=>Math.max(row.next_attempt_at,this.pushProviderDue(row.device_id,providerDues))),
      ...leased.filter(row=>row.expires_at>now && row.lease_until<=now).map(row=>Math.max(row.next_attempt_at,this.pushProviderDue(row.device_id,providerDues))),
      ...future.filter(row=>row.expires_at>now).map(row=>Math.max(row.lease_until,this.pushProviderDue(row.device_id,providerDues)))];
    if(leased.length===pageSize && !leased.some(row=>row.expires_at>now && row.lease_until<=now) &&
      pushSql.exec("SELECT 1 FROM push_deliveries WHERE lease_id IS NOT NULL AND lease_until<=? LIMIT 1",now).toArray().length>0) pushDues.push(Math.max(now+1000,this.pushServingDue(now)));
    if(this.ctx.storage.kv.get("retention-push-delivery-page:v1")!==undefined) pushDues.push(Math.max(now+1000,this.pushServingDue(now)));
    if(pushDues.length>0) plan.pushAttempt={due:Math.min(...pushDues),count:1,generation:0};
    const promptExpiry = budgetSql(this.ctx.storage.sql).exec<{ next_at: number | null }>(
      "SELECT MIN(snapshot_expires_at) AS next_at FROM app_prompts WHERE key_version IS NOT NULL",
    ).one().next_at;
    if (promptExpiry !== null) plan.promptSnapshot = { due: promptExpiry, count: 1, generation: 0 };
    const mediaAckReplayExpiry = budgetSql(this.ctx.storage.sql).exec<{
      next_at: number | null;
    }>(
      `SELECT MIN(media_ack_replay_expires_at) AS next_at FROM devices
       WHERE media_ack_replay_expires_at > 0`,
    ).one().next_at;
    if (mediaAckReplayExpiry !== null) plan.mediaAck = { due: mediaAckReplayExpiry, count: 1, generation: 0 };
    const mediaExpiry = budgetSql(this.ctx.storage.sql).exec<{ next_at: number | null }>(
      `SELECT MIN(expires_at) AS next_at FROM media_objects
       WHERE state!='FENCED' AND expires_at>?`,
      now,
    ).one().next_at;
    if (mediaExpiry !== null) plan.mediaExpiry = { due: mediaExpiry, count: 1, generation: 0 };
    const mediaProgression = budgetSql(this.ctx.storage.sql).exec<MediaObjectRow>(
      `SELECT object.* FROM media_objects AS object
       JOIN media_actions AS action ON action.media_action_id=object.media_action_id
       WHERE object.state!='FENCED' AND object.expires_at<=?
       UNION
       SELECT object.* FROM media_actions AS action
       CROSS JOIN media_objects AS object ON object.media_action_id=action.media_action_id
       WHERE action.state IN ('cleanup_pending','cancel_pending') AND object.state!='FENCED'`,
      now,
    ).toArray();
    for (const object of mediaProgression) {
      if (!this.mediaFenceCanProgress(meta, object)) continue;
      const due = this.mediaRetryDue("mediaFence", object.media_id, object.r2_key, now);
      if (plan.mediaFence.due === null || due < plan.mediaFence.due) {
        plan.mediaFence = { due, count: 1, generation: 0 };
      }
      if (due === now + 1_000) break;
    }
    // No terminal candidate means no deletion work to authorize. Keep the
    // full orphan proof whenever a candidate actually needs that authority.
    const settledCandidates = this.settledMediaCandidates();
    if (settledCandidates.length > 0 && !this.hasOrphanMediaWrite()) for (const chain of settledCandidates) {
      const proof = this.settledMediaChain(meta, chain.media_id, chain.r2_key);
      if (proof === null || proof.deletion?.state === "SETTLED") continue;
      const due = this.mediaRetryDue("mediaDelete", chain.media_id, chain.r2_key, now);
      if (plan.mediaDelete.due === null || due < plan.mediaDelete.due) {
        plan.mediaDelete = { due, count: 1, generation: 0 };
      }
      if (due === now + 1_000) break;
    }
    // Early exits leave other live chains unvisited. Retire only old retries;
    // their wait has elapsed, so forgetting them cannot extend a delay.
    for (const [key, retry] of this.mediaRetries) {
      if (retry.nextAt + 60_000 < now) this.mediaRetries.delete(key);
    }
    const mediaCeilings = [
      budgetSql(this.ctx.storage.sql).exec<{ next_at: number }>(
        // Without the hint SQLite prefers the nullable UNIQUE(media_id)
        // index and sorts every unbound receipt before applying LIMIT 1.
        `SELECT created_at+? AS next_at FROM media_actions INDEXED BY media_actions_unbound_created
         WHERE media_id IS NULL ORDER BY created_at LIMIT 1`,
        ABSOLUTE_MAX_RETENTION_MS,
      ).toArray()[0]?.next_at,
      // Drive the join from the bounded object inventory, not all retained actions.
      budgetSql(this.ctx.storage.sql).exec<{ next_at: number | null }>(
        `SELECT MIN(action.created_at+?) AS next_at FROM media_objects AS object
         CROSS JOIN media_actions AS action ON action.media_id=object.media_id
         WHERE object.state='FENCED'`,
        ABSOLUTE_MAX_RETENTION_MS,
      ).one().next_at,
    ].filter((due): due is number => due !== undefined && due !== null);
    const mediaActionCeiling = mediaCeilings.length === 0 ? null : Math.min(...mediaCeilings);
    if (mediaActionCeiling !== null) plan.mediaCeiling = { due: mediaActionCeiling, count: 1, generation: 0 };
    return plan;
  }

  /** Every mutation already projected intent; this only settles the physical alarm. */
  private async scheduleNextAlarm(): Promise<void> {
    await this.settleAlarmReconciliation();
  }

  private ensureActiveHome(): void {
    const existing = this.ctx.storage.sql
      .exec<{ present: number }>(
        `SELECT 1 AS present FROM channels
         WHERE home = 1 AND archived = 0 AND parent_channel_id IS NULL`,
      )
      .toArray()[0];
    if (existing !== undefined) return;
    this.mutateSql(
      "UPDATE channels SET home = 0, revision = revision + 1 WHERE home = 1",
    );
    const next = this.ctx.storage.sql
      .exec<{ channel_id: string }>(
        `SELECT channel_id FROM channels
         WHERE archived = 0 AND parent_channel_id IS NULL
         ORDER BY ordinal LIMIT 1`,
      )
      .toArray()[0];
    if (next !== undefined) {
      this.mutateSql(
        `UPDATE channels SET home = 1, revision = revision + 1
         WHERE channel_id = ?`,
        next.channel_id,
      );
    }
  }

  private closeAllSockets(): void {
    for (const socket of this.ctx.getWebSockets()) {
      socket.close(4401, "unauthorized");
    }
  }

  private async gatewayCredentials(meta: MetaRow): Promise<GatewayCredentials> {
    if (meta.credential_ciphertext.byteLength > GATEWAY_CREDENTIAL_MAX_BYTES + 16) throw new Error("operational_decryption_failed");
    const value = await openOperationalJson<GatewayCredentials>(
      {
        formatVersion: meta.credential_format_version,
        keyVersion: meta.credential_key_version,
        nonce: meta.credential_nonce,
        ciphertext: meta.credential_ciphertext,
      },
      gatewayOperationalIdentity(meta, meta.credential_revision),
      this.env,
    );
    await this.waitAtCryptoBarrier("credential");
    this.assertSameEnrollmentLifecycle(meta);
    if (
      typeof value.secret !== "string" ||
      typeof value.deliveryKey !== "string" ||
      typeof value.tenant !== "string" ||
      typeof value.ownerId !== "string"
    ) {
      throw new Error("operational_decryption_failed");
    }
    // Old sealed credentials may contain policy data. Ordinary writes drop it.
    const ordinary = { secret: value.secret, deliveryKey: value.deliveryKey, tenant: value.tenant, ownerId: value.ownerId };
    for (const [key, field] of Object.entries(ordinary)) {
      if (field.length === 0 || field.length > (key === "secret" || key === "deliveryKey" ? 4096 : 200)) {
        throw new Error("operational_decryption_failed");
      }
    }
    return ordinary;
  }

  private assertSameEnrollmentLifecycle(expected: MetaRow): MetaRow {
    this.checkOperationContext();
    const current = this.meta();
    if (
      current === null ||
      current.state !== expected.state ||
      current.revision !== expected.revision ||
      current.created_at !== expected.created_at ||
      !sameAccess(current, {
        accountId: expected.account_id,
        accountGeneration: expected.account_generation,
        gatewayId: expected.gateway_id,
        gatewayGeneration: expected.gateway_generation,
      }) ||
      current.activation_id !== expected.activation_id ||
      current.credential_revision !== expected.credential_revision ||
      current.credential_format_version !== expected.credential_format_version ||
      current.credential_key_version !== expected.credential_key_version ||
      !buffersEqual(current.credential_nonce, expected.credential_nonce) ||
      !buffersEqual(
        current.credential_ciphertext,
        expected.credential_ciphertext,
      )
    ) {
      throw new Error("operational_decryption_failed");
    }
    return current;
  }

  private meta(): MetaRow | null {
    if (this.erased || !this.schemaReady) return null;
    return (
      budgetSql(this.ctx.storage.sql)
        .exec<MetaRow>(
          `SELECT account_id, account_generation, gateway_id,
                  gateway_generation, activation_id, credential_nonce,
                  credential_ciphertext, credential_revision, credential_format_version, credential_key_version,
                  first_device_registered, state, revision, created_at,
                  hermes_socket_nonce
           FROM gateway_meta WHERE singleton = 1`,
        )
        .toArray()[0] ?? null
    );
  }

  private assertAccess(access: GatewayAccess): MetaRow {
    if (this.getBindingMode() === "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    this.checkOperationContext();
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE" || !sameAccess(meta, access)) {
      throw new Error("account_access_denied");
    }
    return meta;
  }

  private assertSameLifecycle(expected: MetaRow): MetaRow {
    this.checkOperationContext();
    const current = this.meta();
    if (
      current === null ||
      current.state !== "ACTIVE" ||
      current.account_id !== expected.account_id ||
      current.account_generation !== expected.account_generation ||
      current.gateway_id !== expected.gateway_id ||
      current.gateway_generation !== expected.gateway_generation ||
      current.revision !== expected.revision
    ) {
      throw new Error("account_access_denied");
    }
    return current;
  }

  private attachmentIsActive(attachment: SocketAttachment): boolean {
    if (!this.operationServingAvailable()) return false;
    const meta = this.meta();
    if (!(
      meta !== null &&
      meta.state === "ACTIVE" &&
      attachment.accountId === meta.account_id &&
      attachment.accountGeneration === meta.account_generation &&
      attachment.gatewayId === meta.gateway_id &&
      attachment.gatewayGeneration === meta.gateway_generation
    )) return false;
    if (attachment.role === "hermes") {
      return attachment.authenticated === true &&
        attachment.connectionNonce === meta.hermes_socket_nonce;
    }
    if (attachment.deviceId === undefined) return false;
    const device = this.device(attachment.deviceId);
    if (
      device === null ||
      device.revoked_at !== null ||
      device.expires_at <= Date.now()
    ) return false;
    if (attachment.appProtocol === "rich") {
      return attachment.deviceGeneration === device.device_generation &&
        attachment.capabilityRevision === device.capability_revision &&
        attachment.connectionNonce === device.rich_app_socket_nonce;
    }
    return attachment.connectionNonce === device.app_socket_nonce;
  }

  private listChannelRows(): ChannelRow[] {
    return this.conversations().physicalRows<ChannelRow>();
  }

  private rootAuthority(channelId: string): ChannelAuthority | null {
    const channel=this.transportChannel(channelId);
    if (channel === null || channel.parent_channel_id !== null) return null;
    return {channel,parent:null,route:hermesChannelSourceRoute({channelId,parentChannelId:null,rootRoutingMode:channel.root_routing_mode}),transportOnly:true};
  }

  private channelAuthority(channelId: string): ChannelAuthority | null {
    const channel = this.channel(channelId);
    if (channel === null) return null;
    const parent = channel.parent_channel_id === null
      ? null
      : this.transportChannel(channel.parent_channel_id);
    let route: HermesChannelSourceRoute;
    const stored=channel.conversation_root_channel_id != null;
    try {
      const pending = this.conversationContext.getStore();
      route = (stored ? channel.conversation_legacy_channel_id === null : pending?.id === channelId)
        ? hermesConversationSourceRoute({conversationId:channelId,rootChannelId:channel.conversation_root_channel_id ?? pending!.root,threadId:channel.conversation_thread_id ?? channelId,legacyChannelId:null},channel.root_routing_mode)
        : hermesChannelSourceRoute({
        channelId: channel.channel_id,
        parentChannelId: channel.parent_channel_id,
        rootRoutingMode: channel.root_routing_mode,
      });
    } catch (error) {
      void error;
      return null;
    }
    return { channel, parent, route, provisional:!stored };
  }

  private channelIsEffectivelyArchived(authority: ChannelAuthority): boolean {
    return authority.channel.archived !== 0 ||
      (authority.channel.parent_channel_id !== null &&
        (authority.parent === null || authority.parent.archived !== 0));
  }

  private assertAvailableChannel(channelId: string): ChannelAuthority {
    const scope = this.conversations().get(channelId);
    const context = this.conversationContext.getStore();
    if (scope?.legacy_channel_id === null && context?.id !== channelId) throw new Error("channel_not_found");
    if (context?.id === channelId) {
      if (scope !== null) this.conversations().require(context.root,channelId);
      else if (!context.allowCreate) throw new Error("conversation_not_found");
    }
    const authority = this.channelAuthority(channelId);
    if (authority === null) throw new Error("channel_not_found");
    if (this.channelIsEffectivelyArchived(authority)) {
      throw new Error("channel_archived");
    }
    return authority;
  }

  private channelAuthorityIsCurrent(expected: ChannelAuthority): boolean {
    return this.channelAuthorityMetadataIsCurrent(expected) &&
      !this.channelIsEffectivelyArchived(expected);
  }

  private channelAuthorityMetadataIsCurrent(
    expected: ChannelAuthority,
  ): boolean {
    const current = expected.transportOnly ? this.rootAuthority(expected.channel.channel_id) : this.channelAuthority(expected.channel.channel_id);
    return current !== null &&
      sameChannelMetadata(expected.provisional ? {...current.channel,created_at:expected.channel.created_at} : current.channel, expected.channel) &&
      ((current.parent === null && expected.parent === null) ||
        (current.parent !== null && expected.parent !== null &&
          sameChannelMetadata(current.parent, expected.parent)));
  }

  private projectChannel(gatewayId: string, row: ChannelRow): Channel {
    const authority = this.channelAuthority(row.channel_id);
    return channelFromRow(
      gatewayId,
      row,
      authority === null || this.channelIsEffectivelyArchived(authority),
    );
  }

  private channel(channelId: string): ChannelRow | null {
    const activeContext = this.conversationContext.getStore();
    if (activeContext?.id === channelId && this.conversations().get(channelId) !== null) this.conversations().require(activeContext.root,channelId);
    const stored = this.storedScope(channelId);
    if (stored !== null) return stored;
    const context = this.conversationContext.getStore();
    if (context?.id !== channelId || !context.allowCreate || this.conversations().get(channelId) !== null) return null;
    const root = this.transportChannel(context.root);
    if (root === null || root.parent_channel_id !== null) return null;
    return { ...root,channel_id:channelId,display_name:"",home:0,created_at:context.createdAt,revision:1,
      parent_channel_id:context.root,connector_initial_name:null,connector_title_owned:0 };
  }

  private transportChannel(channelId: string): ChannelRow | null {
    return this.conversations().physicalScope<ChannelRow>(channelId);
  }

  private storedScope(channelId: string): ChannelRow | null {
    return this.conversations().scope<ChannelRow>(channelId);
  }

  private message(channelId: string, messageId: string): MessageRow | null {
    return (
      this.ctx.storage.sql
        .exec<MessageRow>(
          `SELECT channel_id, message_id, direction, content_hash, fingerprint_key_version, aad_version,
                  key_version, nonce, ciphertext, expires_at, created_at,
                  revision
           FROM messages WHERE channel_id = ? AND message_id = ?`,
          channelId,
          messageId,
        )
        .toArray()[0] ?? null
    );
  }

  private device(deviceId: string): DeviceRow | null {
    return (
      this.ctx.storage.sql
        .exec<DeviceRow>(
          `SELECT device_id, created_at, expires_at, revoked_at, last_ack_cursor,
                  revision, push_revision, device_generation, app_socket_nonce,
                  rich_app_socket_nonce, capability_revision, capability_names,
                  media_ack_replay_json, media_ack_fingerprint_key_version, media_ack_replay_expires_at
           FROM devices WHERE device_id = ?`,
          deviceId,
        )
        .toArray()[0] ?? null
    );
  }

  private assertActiveDevice(deviceId: string): NonNullable<
    ReturnType<GatewayRelay["device"]>
  > {
    if (!isOpaqueUuid(deviceId)) throw new Error("device_not_found");
    const device = this.device(deviceId);
    if (
      device === null ||
      device.revoked_at !== null ||
      device.expires_at <= Date.now()
    ) {
      throw new Error("device_not_found");
    }
    return device;
  }

  private touchConnectedDevices(): void {
    // Hibernating sockets still prove presence. Nonces/generations must remain
    // current; a closing, replaced or revoked socket cannot renew a device.
    const seen = new Set<string>();
    for (const socket of this.ctx.getWebSockets("app")) {
      const attachment = socket.deserializeAttachment() as SocketAttachment | null;
      if (socket.readyState !== WebSocket.OPEN || attachment?.role !== "app" ||
          attachment.deviceId === undefined || seen.has(attachment.deviceId) ||
          !this.attachmentIsActive(attachment)) continue;
      seen.add(attachment.deviceId);
      this.touchDevice(this.assertActiveDevice(attachment.deviceId));
    }
  }

  private touchDevice(device: DeviceRow): void {
    const now = Date.now();
    if (device.expires_at < now + DEVICE_RETENTION_MS - 60_000) {
      const wasInactive = device.expires_at <= now + DEVICE_RETENTION_MS - INACTIVE_DEVICE_MS;
      this.commitAlarmMutation(() => {
        this.mutateSql("UPDATE devices SET expires_at=? WHERE device_id=? AND device_generation=?",
          now + DEVICE_RETENTION_MS, device.device_id, device.device_generation);
        if (wasInactive) this.cleanup().refreshPressure(now);
      });
      device.expires_at = now + DEVICE_RETENTION_MS;
    }
  }

  private assertDeviceGeneration(
    deviceId: string,
    deviceGeneration: string,
  ): NonNullable<ReturnType<GatewayRelay["device"]>> {
    const device = this.assertActiveDevice(deviceId);
    if (device.device_generation !== deviceGeneration) {
      throw new Error("device_generation_mismatch");
    }
    this.touchDevice(device);
    return device;
  }

  private assertRichDeviceProfile(
    deviceId: string,
    deviceGeneration: string,
    capabilityRevision: unknown,
    requestedCapabilities: readonly AppProtocolCapability[],
    requiredCapability?: OptionalAppCapability,
  ): DeviceCapabilityProfile {
    const revision = validateCapabilityRevision(capabilityRevision);
    const device = this.assertDeviceGeneration(deviceId, deviceGeneration);
    if (device.capability_revision !== revision) {
      throw new Error("stale_capability_profile");
    }
    const profile = capabilityProfileFromDevice(device);
    const effective = effectiveAppCapabilities(
      profile.capabilities,
      requestedCapabilities,
    );
    if (
      requiredCapability !== undefined &&
      !effective.includes(requiredCapability)
    ) {
      throw new Error("unsupported_capabilities");
    }
    return profile;
  }

  private pushRegistrationRow(deviceId: string): DevicePushRegistrationRow | null {
    return this.ctx.storage.sql
      .exec<DevicePushRegistrationRow>(
        `SELECT device_id, provider, token_nonce, token_ciphertext,
                token_revision, token_format_version, token_key_version, registered_at
         FROM device_push_registrations WHERE device_id = ?`,
        deviceId,
      )
      .toArray()[0] ?? null;
  }

  private pushDelivery(
    eventSequence: number,
    deviceId: string,
  ): PushDeliveryRow | null {
    return this.ctx.storage.sql
      .exec<PushDeliveryRow>(
        `SELECT event_sequence, device_id, attempt_count, next_attempt_at,
                expires_at, target_revision, lease_id, lease_until
         FROM push_deliveries WHERE event_sequence = ? AND device_id = ?`,
        eventSequence,
        deviceId,
      )
      .toArray()[0] ?? null;
  }

  private pushProviderAdmission(
    provider: "fcm" | "apns" | "unifiedpush",
  ): PushProviderAdmissionRow | null {
    return this.ctx.storage.sql
      .exec<PushProviderAdmissionRow>(
        `SELECT provider, not_before, failure_count, revision
         FROM push_provider_admission WHERE provider = ?`,
        provider,
      )
      .toArray()[0] ?? null;
  }

  private pushAttemptAt(
    provider: "fcm" | "apns" | "unifiedpush",
    now: number,
    expiresAt: number,
  ): number {
    const admission = this.pushProviderAdmission(provider);
    return Math.min(expiresAt, Math.max(now, admission?.not_before ?? 0));
  }

  private async readPushRegistration(
    lifecycle: MetaRow,
    deviceId: string,
  ): Promise<{
    provider: "fcm" | "apns" | "unifiedpush";
    token: string;
    tokenRevision: number;
    environment?: ApnsEnvironment;
    topic?: string;
  } | null> {
    const device = this.assertActiveDevice(deviceId);
    const row = this.pushRegistrationRow(deviceId);
    if (row === null) return null;
    const value = await openOperationalJson<unknown>(
      { formatVersion: row.token_format_version, keyVersion: row.token_key_version, nonce: row.token_nonce, ciphertext: row.token_ciphertext },
      devicePushOperationalIdentity(
        lifecycle,
        deviceId,
        device.device_generation,
        row.token_revision,
      ),
      this.env,
    );
    await this.waitAtCryptoBarrier("decrypt");
    this.assertSameLifecycle(lifecycle);
    const currentDevice = this.assertActiveDevice(deviceId);
    const current = this.pushRegistrationRow(deviceId);
    if (
      current === null ||
      currentDevice.device_generation !== device.device_generation ||
      currentDevice.push_revision !== device.push_revision ||
      row.token_revision !== device.push_revision ||
      current.device_id !== row.device_id ||
      current.provider !== row.provider ||
      current.token_revision !== row.token_revision ||
      current.token_format_version !== row.token_format_version ||
      current.token_key_version !== row.token_key_version ||
      current.registered_at !== row.registered_at ||
      !buffersEqual(current.token_nonce, row.token_nonce) ||
      !buffersEqual(current.token_ciphertext, row.token_ciphertext) ||
      !isExactPushPayload(value) ||
      value.provider !== row.provider
    ) {
      throw new Error("push_registration_invalid");
    }
    try {
      validatePushToken(value.provider, value.token);
    } catch (error) {
      void error;
      throw new Error("push_registration_invalid");
    }
    return {
      provider: value.provider,
      token: value.token,
      tokenRevision: row.token_revision,
      ...(value.environment === undefined ? {} : { environment: value.environment, topic: value.topic }),
    };
  }

  private deviceIsActive(deviceId: string): boolean {
    const device = this.device(deviceId);
    return device !== null &&
      device.revoked_at === null &&
      device.expires_at > Date.now();
  }

  private count(
    table: "channels" | "devices" | "inbound_queue" | "app_events",
  ): number {
    if(table==="app_events" || table==="inbound_queue") return budgetSql(this.ctx.storage.sql)
      .exec<{count:number}>(`SELECT ${table==="app_events" ? "events" : "queued"} AS count FROM retained_totals WHERE singleton=1`).one().count;
    return budgetSql(this.ctx.storage.sql)
      .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
      .one().count;
  }

  private countLogicalUserActions(now: number): number {
    return this.ctx.storage.sql
      .exec<{ count: number }>(
        `SELECT
           (SELECT COUNT(*) FROM user_submissions WHERE expires_at > ?) +
           (SELECT COUNT(*) FROM app_prompt_answers WHERE expires_at > ?) +
           (SELECT COUNT(*) FROM app_control_actions WHERE expires_at > ?) +
           (SELECT COUNT(*) FROM media_actions AS action
            WHERE action.expires_at > ?
              AND NOT EXISTS (
                SELECT 1 FROM user_submissions AS submission
                WHERE submission.event_sequence = action.submission_event_sequence
                  AND submission.expires_at > ?
              )) AS count`,
        now,
        now,
        now,
        now,
        now,
      )
      .one().count;
  }

  private consumeWindow(
    scope: string,
    now: number,
    windowMs: number,
    limit: number,
  ): { allowed: boolean; retryAfter: number } {
    const windowStart = Math.floor(now / windowMs) * windowMs;
    const row = this.ctx.storage.sql
      .exec<{ window_start: number; request_count: number }>(
        "SELECT window_start, request_count FROM rate_windows WHERE scope = ?",
        scope,
      )
      .toArray()[0];
    if (row === undefined || row.window_start !== windowStart) {
      this.fingerprintSideEffect();
      this.ctx.storage.sql.exec(
        `INSERT INTO rate_windows (scope, window_start, request_count)
         VALUES (?, ?, 1) ON CONFLICT(scope) DO UPDATE SET
           window_start = excluded.window_start,
           request_count = excluded.request_count`,
        scope,
        windowStart,
      );
      return { allowed: true, retryAfter: 0 };
    }
    if (row.request_count >= limit) {
      return {
        allowed: false,
        retryAfter: Math.max(
          1,
          Math.ceil((windowStart + windowMs - now) / 1_000),
        ),
      };
    }
    this.fingerprintSideEffect();
    this.ctx.storage.sql.exec(
      `UPDATE rate_windows SET request_count = request_count + 1
       WHERE scope = ?`,
      scope,
    );
    return { allowed: true, retryAfter: 0 };
  }

  private consumeHermesFrameRate(): boolean {
    return this.ctx.storage.transactionSync(() =>
      this.consumeWindow(
        "authenticated_hermes_frames",
        Date.now(),
        AUTHENTICATED_HERMES_FRAME_RATE_WINDOW_MS,
        AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
      )
    ).allowed;
  }

  private consumeHermesCosmeticFrameRate(): boolean {
    return this.ctx.storage.transactionSync(() =>
      this.consumeWindow(
        "authenticated_hermes_cosmetic_frames",
        Date.now(),
        AUTHENTICATED_HERMES_FRAME_RATE_WINDOW_MS,
        AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT,
      )
    ).allowed;
  }

  private rejectCosmeticHermesFrame(
    socket: WebSocket,
    attachment: SocketAttachment,
    frame: unknown,
  ): void {
    // Answer the request id so the sender does not wait on it; the frame is
    // never handled, so no indicator is projected to apps.
    const requestId = Reflect.get(frame as object, "requestId");
    if (
      attachment.ready !== true ||
      typeof requestId !== "string" ||
      requestId.length < 1 ||
      requestId.length > MAX_CLIENT_MESSAGE_ID_LENGTH
    ) return;
    this.assertOperationServing();
    socket.send(hermesOutboundResultFrame(requestId, genericFailure));
  }

  private consumeAppFrameRate(): boolean {
    return this.ctx.storage.transactionSync(() =>
      this.consumeWindow(
        "authenticated_app_frames",
        Date.now(),
        AUTHENTICATED_HERMES_FRAME_RATE_WINDOW_MS,
        AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
      )
    ).allowed;
  }

  private rejectAppFrame(
    socket: WebSocket,
    message: string | ArrayBuffer,
  ): void {
    const byteLength = frameByteLength(message);
    if (!this.consumeAppFrameRate()) {
      socket.close(4429, "rate_limited");
      return;
    }
    if (byteLength > MAX_FRAME_BYTES) {
      socket.close(1009, "frame_too_large");
      return;
    }
    socket.close(1008, "client_frames_unsupported");
  }

  private assertMessageInput(
    channelId: string,
    messageId: string,
    text: string,
  ): void {
    if (
      typeof channelId !== "string" ||
      typeof messageId !== "string" ||
      messageId.length < 1 ||
      messageId.length > MAX_CLIENT_MESSAGE_ID_LENGTH ||
      !isValidMessageContent(text)
    ) {
      throw new Error("invalid_message");
    }
  }
}

function assertTerminalDeadline(deadlineAt: number): void {
  if (Date.now() > deadlineAt) throw new Error("terminal_cleanup_timed_out");
}

function messageHasAvailableContent(
  row: MessageRow | null,
): row is MessageRow & {
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
} {
  return row !== null &&
    row.key_version !== null &&
    row.nonce !== null &&
    row.ciphertext !== null &&
    row.expires_at > Date.now();
}

async function settleMediaPayloadPut(
  bucket: R2Bucket,
  r2Key: string,
  upload: MediaEnvelopeUpload,
  onlyIf: R2Conditional,
  recordPut: (result: PromiseSettledResult<R2Object | null>) => void,
): Promise<{
  put: PromiseSettledResult<R2Object | null>;
  completion: PromiseSettledResult<{
    plaintextSize: number;
    sha256: string;
  }>;
}> {
  let putPromise: PromiseLike<R2Object | null>;
  try {
    putPromise = bucket.put(r2Key, upload.body, { onlyIf });
  } catch (error) {
    putPromise = Promise.reject(error);
  }
  const completionPromise = settled(upload.completion);
  const put = await settled(putPromise);
  let recordError: unknown = null;
  try {
    recordPut(put);
  } catch (error) {
    recordError = error;
  }
  let cancelResult: PromiseSettledResult<void> | null = null;
  if (put.status === "rejected" || put.value === null ||
      recordError !== null) {
    cancelResult = await settled(upload.cancel(
      recordError !== null
        ? recordError
        : put.status === "rejected"
        ? put.reason
        : new Error("media_put_condition_failed"),
    ));
  }
  const completion = await completionPromise;
  if (recordError !== null) throw recordError;
  if (cancelResult?.status === "rejected") throw cancelResult.reason;
  return { put, completion };
}

async function settled<T>(
  promise: PromiseLike<T>,
): Promise<PromiseSettledResult<T>> {
  try {
    return { status: "fulfilled", value: await promise };
  } catch (reason) {
    return { status: "rejected", reason };
  }
}

function randomMediaObjectKey(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return `m1/${btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "")}`;
}

async function cancelOwnedMediaBody(
  body: ReadableStream<Uint8Array>,
  reason: unknown,
): Promise<void> {
  try {
    await body.cancel(reason);
  } catch (error) {
    void error;
  }
}

type MediaActionRefusalReason =
  | "stream_busy"
  | "control_busy"
  | "inbound_queue"
  | "channel_inbound_queue"
  | "receipt_room"
  | "inventory_unavailable"
  | "referenced_count"
  | "referenced_bytes"
  | "conversation_live"
  | "conversation_identity"
  | "app_event"
  | "undelivered_bytes"
  | "active_dispatch"
  | "retained_receipts"
  | "retained_events"
  | "retained_bytes"
  | "channel_retention"
  | "cloud_history"
  | "cloud_storage"
  | "other_quota";

const MEDIA_SEND_QUOTA_REASONS: ReadonlyMap<string, MediaActionRefusalReason> = new Map([
  ["inbound_queue_quota_exceeded", "channel_inbound_queue"],
  ["conversation_quota_exceeded", "conversation_live"],
  ["conversation_identity_quota_exceeded", "conversation_identity"],
  ["app_event_quota_exceeded", "app_event"],
  ["undelivered_byte_quota_exceeded", "undelivered_bytes"],
  // RetainedHistory.add: the event's conversation bucket, or the gateway's
  // active dispatch total, is full once the event row exists.
  ["active_dispatch_quota_exceeded", "active_dispatch"],
  ["retained_receipt_quota_exceeded", "retained_receipts"],
  ["retained_event_quota_exceeded", "retained_events"],
  ["retained_byte_quota_exceeded", "retained_bytes"],
  ["channel_retention_quota_exceeded", "channel_retention"],
  ["cloud_history_capacity_exceeded", "cloud_history"],
  ["cloud_storage_quota_exceeded", "cloud_storage"],
]);

/** One line per refused app media action, so a 429 says which limit refused
 * it. Fixed tokens only: no identifiers, sizes, content or exception text. */
function logMediaActionRefused(
  stage: "upload" | "send",
  reason: MediaActionRefusalReason,
): void {
  console.warn(JSON.stringify({ event: "media_action_refused", stage, reason }));
}

/** Classifies the quota refusals of the send commit that were not already
 * logged where `media_quota_exceeded` is thrown. A retained-history trigger
 * reports its code with SQLite's constraint suffix; anything else must be the
 * bare code. Other errors stay silent. */
function logMediaSendQuotaRefusal(error: unknown): void {
  if (!(error instanceof Error)) return;
  const code = /^([a-z_]+)(?:: SQLITE_CONSTRAINT \(extended: SQLITE_CONSTRAINT_TRIGGER\))?$/.exec(error.message)?.[1];
  if (code === undefined || code === "media_quota_exceeded") return;
  const reason = MEDIA_SEND_QUOTA_REASONS.get(code) ??
    (code.endsWith("_quota_exceeded") ? "other_quota" : null);
  if (reason !== null) logMediaActionRefused("send", reason);
}
