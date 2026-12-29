// SPDX-License-Identifier: MIT
part of 'hermes_e2e_gateway.dart';

/// The verified reply still owns settlement. Generic send failure handling
/// must leave the original attempt available to the durable reader.
final class HermesE2eDurableReplyFailure implements Exception {
  const HermesE2eDurableReplyFailure(this.cause);
  final Object cause;
}

/// An authenticated connector refused an application request. Wire text is never
/// retained unless it is a known, source-declared diagnostic token.
final class HermesE2eRemoteRefusal with LoggableError implements Exception {
  HermesE2eRemoteRefusal(
    dynamic code, {
    required String operation,
    required String requestId,
    this.durablySettled = false,
  }) : connectorCode = _connectorRefusalCodes.contains(code)
           ? code as String
           : 'other',
       operation =
           _resultFor.containsKey(operation) ||
               operation == 'pair_offer' ||
               operation == 'agent_profile_v1'
           ? operation
           : 'other',
       requestId = LogRef.opaque(requestId);

  final String connectorCode;
  final String operation;
  final LogRef requestId;
  final bool durablySettled;

  /// Retrying the identical payload cannot repair these application refusals.
  /// Capacity, ownership epochs and unknown outcomes retain the retry path.
  bool get isDeterministic => const {
    'action_not_found',
    'agent_profile_invalid',
    'blob_transport_refused',
    'device_profiles_peers_upgrade_required',
    'downgrade_refused',
    'forbidden',
    'idempotency_conflict',
    'import_not_found',
    'import_read_only',
    'import_too_large',
    'invalid_ack',
    'invalid_checkpoint',
    'invalid_checksum',
    'invalid_encoding',
    'invalid_import',
    'invalid_key',
    'invalid_shape',
    'invalid_signature',
    'limit_exceeded',
    'openclaw_rpc_rejected',
    'openclaw_placement_changed',
    'openclaw_approval_not_applied',
    'openclaw_prompt_closed',
    'openclaw_prompt_not_found',
    'media_hash_mismatch',
    'media_not_found',
    'pair_expired',
    'pair_used',
    'prompt_outdated',
    'recipient_mismatch',
    'replay_rejected',
    'seed_too_large',
    'unsupported_operation',
    'unsupported_version',
    'upgrade_required',
    'history_schema_unsupported',
    'history_source_invalid',
    'history_profile_invalid',
    'history_inventory_limit',
    'history_message_limit',
    'history_chain_invalid',
    'history_cursor_invalid',
    'history_import_cancelled',
  }.contains(connectorCode);

  @override
  String get errorCode => connectorCode == 'upgrade_required'
      ? AppErrorCode.e2eAddCodeUpgradeRequired
      : AppErrorCode.hermesConnectorRefused;

  @override
  Map<String, LogValue> get fields => {
    'connectorCode': LogValue.token(connectorCode),
    'operation': LogValue.token(operation),
    'requestId': LogValue.ref(requestId),
  };
}

const _connectorRefusalCodes = {
  'upgrade_required',
  'native_recovery_request_changed',
  'native_recovery_unowned',
  'native_recovery_unavailable',
  'native_connection_changed',
  'stale_device',
  'action_not_found',
  'agent_profile_invalid',
  'agent_profile_peers_upgrade_required',
  'blob_transport_refused',
  'device_quota_exceeded',
  'device_profiles_peers_upgrade_required',
  'downgrade_refused',
  'forbidden',
  'history_peers_upgrade_required',
  'idempotency_conflict',
  'import_not_found',
  'import_read_only',
  'import_timeout_unknown',
  'import_too_large',
  'import_unavailable',
  'invalid_ack',
  'invalid_checkpoint',
  'invalid_checksum',
  'invalid_encoding',
  'invalid_import',
  'invalid_key',
  'invalid_shape',
  'invalid_signature',
  'limit_exceeded',
  'list_rollback',
  'media_hash_mismatch',
  'media_incomplete',
  'media_not_found',
  'openclaw_rpc_rejected',
  'openclaw_placement_changed',
  'openclaw_approval_not_applied',
  'openclaw_prompt_closed',
  'openclaw_prompt_not_found',
  'openclaw_action_unknown',
  'openclaw_not_connected',
  'outcome_unknown',
  'pair_expired',
  'pair_used',
  'prompt_outdated',
  'prompt_review_required',
  'quota_exceeded',
  'recipient_mismatch',
  'recovery_blocked',
  'replay_rejected',
  'request_failed',
  'revision_conflict',
  'rotation_required',
  'secure_integration_required',
  'seed_too_large',
  'sequence_exhausted',
  'sequence_gap',
  'stale_epoch',
  'storage_overflow',
  'unauthenticated',
  'untrusted_signer',
  'unsupported_operation',
  'unsupported_version',
  'witness_required',
  'witness_unavailable',
  'witness_timeout_unknown',
  'work_budget_exhausted',
  'work_busy',
  'work_lease_expired',
  'history_schema_unsupported',
  'history_source_unavailable',
  'history_source_invalid',
  'history_profile_invalid',
  'history_inventory_limit',
  'history_chain_invalid',
  'history_message_limit',
  'history_source_changed',
  'history_job_unavailable',
  'history_cursor_invalid',
  'history_session_unavailable',
  'history_job_limit',
  'history_import_cancelled',
};
