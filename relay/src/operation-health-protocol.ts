// SPDX-License-Identifier: MIT
import type { AlarmProjection } from "./gateway-alarm-evidence";
import type {
  OperationDrainStatus,
  OperationIdentity,
} from "./operation-protocol";
import {
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY,
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY,
  MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY,
  MAX_REFERENCED_MEDIA_OBJECTS,
  MAX_UNREFERENCED_MEDIA_OBJECTS,
} from "./limits";

export const OPERATION_HEALTH_MAX_BYTES = 16 * 1024;

/**
 * Observer-only materialization bounds. The chain ceiling covers every normal
 * object slot plus the existing gateway-wide unresolved media debt budgets.
 */
export const OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS =
  MAX_REFERENCED_MEDIA_OBJECTS + MAX_UNREFERENCED_MEDIA_OBJECTS +
  MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY +
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY;

/**
 * A single retained journal may use twice the combined existing writer,
 * gateway-control, and per-key control budgets before observation fails closed.
 */
export const OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN = 2 * (
  MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY +
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY +
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY
);

export const GATEWAY_HEALTH_SCHEMA_COLUMNS = {
  _sql_schema_migrations: ["version", "applied_at"],
  retention_push_supersessions: ["channel_id", "before_sequence", "next_at"],
  retention_push_backfills: ["device_id", "device_generation", "target_revision", "cursor", "through_cursor", "next_at"],
  retention_deleted_channels: ["channel_id", "parent_channel_id", "next_at"],
  history_gap_counts: ["device_id", "channel_id", "device_generation", "from_cursor", "through_cursor", "message_count", "reported_count", "reported_gap_cursor"],
  retention_admission: ["channel_id", "events", "receipts", "bytes"],
  retention_cleanup: ["singleton", "version", "cursor", "due"],
  active_event_refs:["sequence","channel_id","byte_cost"],
  dispatch_fairness:["singleton","last_channel_id"],
  retained_totals:["singleton","bytes","events","receipts","active_slots","active_bytes","queued"],
  retained_usage:["channel_id","bytes","events","receipts","active_slots","active_bytes","queued"],
  app_control_actions: [
    "client_action_id", "fingerprint_hash", "channel_id", "device_id",
    "device_generation", "capability_revision", "control_message_id",
    "hermes_connection_nonce", "state", "result_json", "created_at",
    "expires_at", "fingerprint_key_version",
  ],
  app_events: [
    "sequence", "event_id", "created_at", "event_type", "channel_id",
    "message_id", "direction", "aad_version", "key_version", "nonce",
    "ciphertext", "expires_at", "snapshot_count", "revision",
    "aad_expires_at",
  ],
  app_prompt_answers: [
    "answer_id", "prompt_id", "channel_id", "prompt_message_id", "option_id",
    "fingerprint_hash", "device_id", "device_generation",
    "capability_revision", "control_message_id", "buffer_id",
    "delivery_connection_nonces_json", "acked_connection_nonce", "state",
    "result_json", "created_at", "expires_at", "revision",
    "fingerprint_key_version",
  ],
  app_prompts: [
    "prompt_id", "channel_id", "prompt_message_id", "action_fingerprint_hash",
    "prompt_kind", "owner_nonce", "owner_connection_nonce", "state",
    "owner_evidence", "selected_option_id", "aad_version", "key_version",
    "nonce", "ciphertext", "snapshot_created_at", "snapshot_expires_at",
    "snapshot_revision", "created_at", "expires_at", "revision",
    "fingerprint_key_version",
  ],
  relay_conversations: ["conversation_id", "root_channel_id", "thread_id", "legacy_channel_id", "parent_conversation_id", "title", "origin", "job_id", "connector_initial_title", "connector_title_owned", "created_at", "updated_at", "revision", "deleted_at"],
  conversation_bucket_usage: ["channel_id", "active_slots", "active_bytes", "queued", "missed_count_rows", "live_conversations", "known_conversations"],
  conversation_dispatch_cursors: ["channel_id", "last_conversation_id"],
  channels: [
    "channel_id", "display_name", "ordinal", "archived", "home",
    "created_at", "revision", "parent_channel_id", "connector_initial_name",
    "connector_title_owned", "root_routing_mode",
  ],
  device_push_registrations: [
    "device_id", "provider", "token_nonce", "token_ciphertext",
    "token_revision", "token_format_version", "token_key_version", "registered_at",
  ],
  devices: [
    "device_id", "created_at", "expires_at", "revoked_at", "last_ack_cursor",
    "revision", "push_revision", "device_generation", "app_socket_nonce",
    "rich_app_socket_nonce", "capability_revision", "capability_names",
    "media_ack_replay_json", "media_ack_replay_expires_at",
    "media_ack_fingerprint_key_version",
  ],
  event_recipients: [
    "event_sequence", "device_id", "acknowledged", "device_generation",
    "capability_revision_at_event", "responsibility", "disposition", "media_id",
    "disposition_size", "disposition_sha256", "disposition_reason",
  ],
  gateway_meta: [
    "singleton", "account_id", "account_generation", "gateway_id",
    "gateway_generation", "activation_id", "credential_nonce",
    "credential_ciphertext", "credential_revision", "first_device_registered",
    "state", "revision", "created_at", "hermes_socket_nonce",
    "credential_format_version", "credential_key_version",
    "undelivered_bytes",
  ],
  gateway_tombstones: [
    "singleton", "gateway_id", "gateway_generation", "account_id",
    "account_generation", "operation_id", "terminal_proof_json",
    "tombstoned_at",
  ],
  inbound_queue: [
    "sequence", "buffer_id", "channel_id", "client_message_id", "aad_version",
    "direction", "key_version", "nonce", "ciphertext", "expires_at",
    "created_at", "revision",
    "aad_expires_at",
  ],
  media_actions: [
    "media_action_id", "media_id", "intent_fingerprint", "state", "aad_version",
    "key_version", "nonce", "ciphertext", "device_id", "device_generation",
    "submission_event_sequence", "created_at", "expires_at", "revision",
    "fingerprint_key_version",
    "aad_expires_at",
  ],
  media_admission_epochs: [
    "singleton", "account_id", "account_generation", "gateway_id",
    "gateway_generation", "epoch_id", "qualification_id", "admitted",
    "created_at", "inventory_baseline_id",
  ],
  media_links: ["media_id", "link_kind", "link_id", "expires_at"],
  media_object_writes: [
    "write_id", "media_id", "r2_key", "write_kind", "state",
    "condition_etag", "result_etag", "result_size", "writer_may_exist",
    "qualification_id", "lifecycle_revision", "object_revision", "created_at",
    "settled_at",
  ],
  media_objects: [
    "media_id", "media_action_id", "r2_key", "state", "direction",
    "plaintext_size", "encoded_size", "physical_attempt_id",
    "envelope_key_version", "r2_etag", "created_at", "expires_at", "revision",
  ],
  messages: [
    "channel_id", "message_id", "direction", "content_hash", "aad_version",
    "key_version", "nonce", "ciphertext", "expires_at", "created_at",
    "revision", "fingerprint_key_version",
    "aad_expires_at",
  ],
  outbound_requests: [
    "request_id", "channel_id", "fingerprint_hash", "result_json", "expires_at",
    "fingerprint_key_version",
  ],
  push_deliveries: [
    "event_sequence", "device_id", "attempt_count", "next_attempt_at",
    "expires_at", "target_revision", "lease_id", "lease_until",
  ],
  push_dispatches: ["sequence", "payload_json", "expires_at"],
  push_provider_admission: [
    "provider", "not_before", "failure_count", "revision",
  ],
  push_failure_coverage: [
    "singleton", "coverage_started_at", "history_complete", "qualified_at",
    "qualification_ref_sha256",
  ],
  push_terminal_failure_state: [
    "device_id", "device_generation", "failed_target_revision",
    "failed_rows", "last_failure_at", "cleared_at",
    "clear_target_revision",
  ],
  rate_windows: ["scope", "window_start", "request_count"],
  user_submissions: [
    "channel_id", "client_message_id", "content_hash", "buffer_id", "event_id",
    "event_sequence", "expires_at", "fingerprint_key_version",
  ],
} as const;

/** Frozen source order; H2b projects these names into H1 selectors. */
export const GATEWAY_QUOTA_METRICS = [
  "retained_events",
  "retained_receipts",
  "retained_bytes",
  "inbound_queue_rows",
  "logical_user_actions",
  "app_event_slots",
  "undelivered_bytes",
  "unreferenced_media_objects",
  "unreferenced_media_bytes",
  "referenced_media_objects",
  "referenced_media_bytes",
  "outbound_requests",
  "channels",
  "device_records",
  "active_devices",
] as const;

export type GatewayQuotaMetric = typeof GATEWAY_QUOTA_METRICS[number];

export interface GatewayQuotaHealth {
  metric: GatewayQuotaMetric;
  state: "KNOWN" | "UNKNOWN";
  used: number | null;
  limit: number;
}

export type GatewayAlarmHealth = {
  storedAt: number | null; readAt: number; controlDrain: OperationDrainStatus;
  coverage: "UNAVAILABLE"; reason: "expected_alarm_evidence_unavailable";
} | {
  version: 2; storedAt: number | null; readAt: number; controlDrain: OperationDrainStatus;
  coverage: "COMPLETE" | "INCOMPLETE";
  reason: null | "alarm_evidence_missing";
  state: "HEALTHY" | "FAILED" | "UNKNOWN";
  projection: AlarmProjection | null;
};

export interface GatewayHealthEvidenceV1 {
  alarm: GatewayAlarmHealth;
  quotas: readonly GatewayQuotaHealth[];
  push: {
    pendingCount: number;
    attemptSum: number;
    attemptMax: number;
    oldestEventCreatedAt: number | null;
    leaseCount: number;
    admissionFailureCount: number;
    admissionNotBefore: number;
    failureEvidence: {
      coverage: "COMPLETE" | "INCOMPLETE";
      reason: null | "push_failure_evidence_unavailable";
      failedRows: number;
      lastFailureAt: number | null;
    };
  };
  mediaWriters: {
    unresolvedCount: number;
    oldestCreatedAt: number | null;
  };
}

export interface AccountHealthEvidenceV1 {
  deletion: { purgingCount: 0 | 1; oldestStartedAt: number | null };
  reservations: {
    pendingCount: number;
    pendingOldestCreatedAt: number | null;
    cleanupCount: number;
    cleanupOldestCreatedAt: number | null;
  };
}

export interface OperationHealthEnvelope<T> {
  version: 1;
  objectKind: "gateway" | "account";
  state: "KNOWN" | "UNKNOWN";
  identity: OperationIdentity | null;
  schemaVersion: number | null;
  schemaStatus: "SUPPORTED" | "UNSUPPORTED";
  sourceObservationAt: number;
  evidence: T | null;
  inventoryQualified: false;
  providerProof: false;
}

export function isSaneHealthInteger(value: unknown): value is number {
  return Number.isSafeInteger(value) && (value as number) >= 0;
}
export function boundedHealthEnvelope<T>(
  value: OperationHealthEnvelope<T>,
): boolean {
  return new TextEncoder().encode(JSON.stringify(value)).byteLength <=
    OPERATION_HEALTH_MAX_BYTES;
}
