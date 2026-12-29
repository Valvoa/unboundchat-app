// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../logging/log_event.dart' show LogEvent;
import '../../logging/log_events.dart';
import '../sync_auth_failure.dart';
import 'sync_reset_dispatch_journal.dart';

typedef SyncResetRefusal = ({
  SyncResetDispatchStatus status,
  LogEvent event,
  String reason,
  String errorCode,
});

/// Converts a reset response to a content-free diagnostic and outcome.
SyncResetRefusal? classifySyncResetResponse(
  Object error, {
  required bool cleanup,
}) => switch ((cleanup, error)) {
  (true, final FunctionException failure) => _edgeRefusal(failure),
  (false, final PostgrestException failure) => _rpcRefusal(failure),
  (false, final AuthException failure) => _refreshRefusal(failure),
  _ => null,
};

SyncResetRefusal? _rpcRefusal(PostgrestException error) =>
    switch ((error.code, error.message)) {
      ('PT426' || '426', 'sync_reset_update_required') => _updateRequired,
      ('PT423' || '423', 'sync_reset_account_deleting') ||
      ('55000', 'account_deletion_in_progress') => _accountDeleting,
      // The matching guard returns before either stale-generation check.
      ('P0001', 'Stale sync reset generation') => _blocked(
        SyncResetDispatchStatus.staleGeneration,
        'stale_generation',
        AppErrorCode.remoteDatabaseRejected,
      ),
      // A guard mismatch excludes this tuple. The nested decoder's refusal
      // rolls back the guard inserted by this call.
      ('P0001', 'Reset capability does not match the pending wipe') => _blocked(
        SyncResetDispatchStatus.capabilityMismatch,
        'capability_mismatch',
        AppErrorCode.remoteDatabaseRejected,
      ),
      ('55P03', _) => _blocked(
        SyncResetDispatchStatus.retryLater,
        'owner_busy',
        AppErrorCode.remoteDatabaseBusy,
      ),
      ('57014', _) => _timedOut('statement_timeout'),
      ('PT401', _) => _signIn('session_revoked'),
      ('22P02', final message)
          when message.startsWith('invalid input syntax for type uuid:') =>
        _signIn('session_identity_invalid'),
      ('40001' || '40P01', _) => _blocked(
        SyncResetDispatchStatus.retryLater,
        'transaction_conflict',
        AppErrorCode.remoteDatabaseBusy,
      ),
      // PostgREST preserves SQLSTATE for both the anonymous 401 and JWT 403.
      ('42501', _) => _blocked(
        SyncResetDispatchStatus.permissionDenied,
        'rpc_permission_denied',
        AppErrorCode.remotePermissionDenied,
      ),
      ('401' || 'PGRST301' || 'PGRST302' || 'PGRST303', _) => _signIn(
        'session_rejected',
      ),
      ('PGRST300', _) => _blocked(
        SyncResetDispatchStatus.serviceMisconfigured,
        'authentication_misconfigured',
        AppErrorCode.syncAuthServiceUnavailable,
      ),
      ('PGRST202' || '42883' || '42P01', _) => _endpointUnavailable,
      ('PGRST000' || 'PGRST001' || 'PGRST002', _) => _serviceUnavailable(
        'database_unavailable',
      ),
      ('PGRST003', _) => _timedOut('connection_pool_timeout'),
      (final String code, _) when code.startsWith('53') && code.length == 5 =>
        _serviceUnavailable('database_resources_exhausted'),
      ('25006', _) => _blocked(
        SyncResetDispatchStatus.serviceMisconfigured,
        'read_only_transaction',
        AppErrorCode.remoteDatabaseRejected,
      ),
      // Connection loss or an unidentified response leaves commit unconfirmed.
      _ => null,
    };

SyncResetRefusal? _edgeRefusal(FunctionException error) =>
    switch ((error.status, error.details)) {
      (426, _) => _updateRequired,
      (423, _) => _accountDeleting,
      (403, {'error': 'sync_delete_denied'}) => _blocked(
        SyncResetDispatchStatus.cleanupDenied,
        'sync_delete_denied',
        AppErrorCode.syncCloudPermissionDenied,
      ),
      (500, {'error': 'blob_operation_failed'}) => (
        status: SyncResetDispatchStatus.cleanupPending,
        event: LogEvents.syncRemoteBlobCleanupDegraded,
        reason: 'blob_operation_failed',
        errorCode: AppErrorCode.syncAuthCleanupPending,
      ),
      (401, {'error': 'invalid_token'}) => _signIn('invalid_token'),
      (401, _) => _signIn('session_rejected'),
      (404, _) => _endpointUnavailable,
      (429, _) => _blocked(
        SyncResetDispatchStatus.retryLater,
        'rate_limited',
        AppErrorCode.syncAuthRateLimited,
      ),
      (503, {'error': 'authentication_unavailable'}) => _serviceUnavailable(
        'authentication_unavailable',
      ),
      (400, {'error': 'invalid_json'}) => _requestRejected(
        'invalid_json',
        AppErrorCode.operationInvalidFormat,
      ),
      (400, {'error': 'invalid_reset_capability'}) => _requestRejected(
        'invalid_reset_capability',
        AppErrorCode.operationInvalidArgument,
      ),
      (400, {'error': 'unknown_action'}) => _requestRejected(
        'unknown_action',
        AppErrorCode.operationInvalidArgument,
      ),
      (405, {'error': 'method_not_allowed'}) => _requestRejected(
        'method_not_allowed',
        AppErrorCode.operationInvalidState,
      ),
      (413, {'error': 'request_too_large'}) => _requestRejected(
        'request_too_large',
        AppErrorCode.operationInvalidArgument,
      ),
      (415, {'error': 'invalid_content_type'}) => _requestRejected(
        'invalid_content_type',
        AppErrorCode.operationInvalidFormat,
      ),
      // An unidentified reply leaves reconciliation of cleanup to the caller.
      _ => null,
    };

SyncResetRefusal? _refreshRefusal(AuthException error) {
  if (error is AuthSessionMissingException ||
      error is AuthInvalidJwtException) {
    return _signIn('session_rejected');
  }
  final diagnostic = syncAuthenticationFailure(error);
  return switch (diagnostic.errorCode) {
    AppErrorCode.syncAuthSessionRejected => _signIn('session_rejected'),
    AppErrorCode.syncAuthServiceUnavailable => _serviceUnavailable(
      'authentication_unavailable',
    ),
    AppErrorCode.syncAuthNetworkUnavailable => _blocked(
      SyncResetDispatchStatus.retryLater,
      'authentication_network_unavailable',
      AppErrorCode.syncAuthNetworkUnavailable,
    ),
    AppErrorCode.syncAuthRateLimited => _blocked(
      SyncResetDispatchStatus.retryLater,
      'authentication_rate_limited',
      AppErrorCode.syncAuthRateLimited,
    ),
    AppErrorCode.syncAuthOutcomeUnknown => _timedOut('authentication_timeout'),
    _ => null,
  };
}

SyncResetRefusal _signIn(String reason) => _blocked(
  SyncResetDispatchStatus.signInRequired,
  reason,
  AppErrorCode.syncAuthSessionRejected,
);

SyncResetRefusal _serviceUnavailable(String reason) => _blocked(
  SyncResetDispatchStatus.retryLater,
  reason,
  AppErrorCode.syncAuthServiceUnavailable,
);

SyncResetRefusal _requestRejected(String reason, String errorCode) =>
    _blocked(SyncResetDispatchStatus.requestRejected, reason, errorCode);

SyncResetRefusal _timedOut(String reason) => (
  status: SyncResetDispatchStatus.retryLater,
  event: LogEvents.syncRemoteWipeTimedOut,
  reason: reason,
  errorCode: AppErrorCode.operationTimedOut,
);

SyncResetRefusal _blocked(
  SyncResetDispatchStatus status,
  String reason,
  String errorCode,
) => (
  status: status,
  event: LogEvents.syncRemoteWipeBlocked,
  reason: reason,
  errorCode: errorCode,
);

const SyncResetRefusal _updateRequired = (
  status: SyncResetDispatchStatus.updateRequired,
  event: LogEvents.syncRemoteWipeBlocked,
  reason: 'update_required',
  errorCode: AppErrorCode.operationInvalidState,
);

const SyncResetRefusal _accountDeleting = (
  status: SyncResetDispatchStatus.accountDeleting,
  event: LogEvents.syncRemoteWipeBlocked,
  reason: 'account_deleting',
  errorCode: AppErrorCode.accountDeletionInProgress,
);

const SyncResetRefusal _endpointUnavailable = (
  status: SyncResetDispatchStatus.endpointUnavailable,
  event: LogEvents.syncRemoteWipeBlocked,
  reason: 'endpoint_unavailable',
  errorCode: AppErrorCode.remoteSchemaUnavailable,
);
