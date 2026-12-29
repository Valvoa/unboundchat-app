// SPDX-License-Identifier: MIT
import 'dart:io' show FileSystemException;

import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/exceptions.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/log_event.dart';
import 'sync_types.dart';
import '../storage/secure_storage_service.dart';
import '../storage/secure_supabase_auth_storage.dart';

import '../../core/errors/sync_auth_context_changed.dart';

export '../../core/errors/sync_auth_context_changed.dart';

/// Auth needs actionable OS-storage diagnoses before opening a browser. Match
/// typed causes and reviewed native codes; messages and arbitrary channel codes
/// can contain credentials and must never become diagnostic fields.
FailureDiagnostic syncAuthenticationFailure(Object error) {
  if (error is SyncAuthContextChanged) {
    return FailureDiagnostic(
      reason: 'auth_context_changed',
      errorCode: AppErrorCode.syncAuthCancelled,
      outcome: LogOutcome.cancelled,
      cause: error,
    );
  }
  if (error is SyncReasonException && error.cause != null) {
    return syncAuthenticationFailure(error.cause!);
  }
  if (error is SyncReasonException &&
      error.reason == SyncStatusReason.networkErrorWillRetry) {
    return FailureDiagnostic(
      reason: 'network_unavailable',
      errorCode: AppErrorCode.syncAuthNetworkUnavailable,
      outcome: LogOutcome.degraded,
      cause: error,
    );
  }
  if (error is AuthUnknownException) {
    return syncAuthenticationFailure(error.originalError);
  }
  if (error is SecureStorageException) {
    final cause = error.cause;
    if (cause != null) {
      final diagnostic = syncAuthenticationFailure(cause);
      if (diagnostic.errorCode != AppErrorCode.syncAuthUnexpectedException) {
        return diagnostic;
      }
    }
    return FailureDiagnostic(
      reason: 'secure_storage_failed',
      errorCode: AppErrorCode.syncAuthSecureStorageFailed,
      cause: error,
    );
  }
  if (error is AuthCallbackStorageUnavailable) {
    return FailureDiagnostic(
      reason: 'callback_storage_unavailable',
      errorCode: AppErrorCode.syncAuthListenerFailed,
      cause: error,
    );
  }
  if (error is PlatformException) {
    final (reason, code, channel) = switch (error.code) {
      'KeyringLocked' => (
        'keyring_locked',
        AppErrorCode.syncAuthKeyringLocked,
        'KeyringLocked',
      ),
      'KeyringUnavailable' => (
        'secret_service_unavailable',
        AppErrorCode.syncAuthKeyringUnavailable,
        'KeyringUnavailable',
      ),
      'StorageError' => (
        'secure_storage_failed',
        AppErrorCode.syncAuthSecureStorageFailed,
        'StorageError',
      ),
      _ => (
        'platform_channel_error',
        AppErrorCode.syncAuthUnexpectedException,
        'other',
      ),
    };
    return FailureDiagnostic(
      reason: reason,
      errorCode: code,
      cause: error,
      providerCode: channel,
    );
  }
  final diagnostic = FailureDiagnostic.authentication(error);
  if (error is PostgrestException) {
    final classification = switch (error.code) {
      // PT401 is the live-session pre-request guard: the server already
      // ended this JWT's session, so it is a revoked session, not a profile.
      '401' || 'PGRST301' || 'PGRST302' || 'PGRST303' || 'PT401' => (
        'session_rejected',
        AppErrorCode.syncAuthSessionRejected,
        LogOutcome.blocked,
      ),
      // Owner admission never waits server-side: another transaction of the
      // same account holds it and nothing was applied, so it is retryable.
      '55P03' => (
        'remote_database_busy',
        AppErrorCode.syncAuthServiceUnavailable,
        LogOutcome.degraded,
      ),
      '429' => (
        'rate_limited',
        AppErrorCode.syncAuthRateLimited,
        LogOutcome.blocked,
      ),
      '408' || '504' || '57014' || 'PGRST003' => (
        'deadline_exceeded',
        AppErrorCode.syncAuthOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      '500' ||
      '502' ||
      '503' ||
      '53300' ||
      '57P01' ||
      '57P02' ||
      '57P03' ||
      'PGRST000' ||
      'PGRST001' ||
      'PGRST002' => (
        'auth_service_unavailable',
        AppErrorCode.syncAuthServiceUnavailable,
        LogOutcome.degraded,
      ),
      _ => null,
    };
    if (classification != null) {
      return FailureDiagnostic(
        reason: classification.$1,
        errorCode: classification.$2,
        outcome: classification.$3,
        cause: error,
        providerCode: diagnostic.providerCode,
      );
    }
  }
  if (diagnostic.errorCode != AppErrorCode.syncAuthUnexpectedException) {
    return diagnostic;
  }
  return FailureDiagnostic(
    reason: switch (error) {
      MissingPluginException() => 'platform_plugin_missing',
      FileSystemException() => 'file_system_error',
      UnsupportedError() => 'unsupported_operation',
      ArgumentError() => 'invalid_argument',
      Error() => 'runtime_error',
      Exception() => 'other_exception',
      _ => 'other_object',
    },
    errorCode: diagnostic.errorCode,
    cause: error,
  );
}

/// Wipe RPC refusals are distinct from profile creation or sign-in failures.
/// Match only the server's exact sentinels; arbitrary SQL text stays private.
FailureDiagnostic syncRemoteWipeFailure(Object error) {
  if (error is PostgrestException && error.code == 'P0001') {
    final (reason, code) = switch (error.message) {
      'Not authenticated' => (
        'signed_out',
        AppErrorCode.syncAuthenticatedSessionMissing,
      ),
      'Stale sync reset generation' => (
        'stale_reset_generation',
        AppErrorCode.syncAuthSessionRejected,
      ),
      'A sync encryption reset is already pending' => (
        'reset_already_pending',
        AppErrorCode.syncAuthCleanupPending,
      ),
      'Reset capability does not match the pending wipe' => (
        'reset_capability_mismatch',
        AppErrorCode.syncAuthStateInvalid,
      ),
      'No matching reset is pending' => (
        'reset_not_pending',
        AppErrorCode.syncAuthStateInvalid,
      ),
      _ => ('remote_database_rejected', AppErrorCode.remoteDatabaseRejected),
    };
    return FailureDiagnostic(
      reason: reason,
      errorCode: code,
      cause: error,
      providerCode: 'P0001',
    );
  }
  return syncAuthenticationFailure(error);
}
