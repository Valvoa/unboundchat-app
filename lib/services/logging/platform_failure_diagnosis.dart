// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/exceptions.dart';
import 'failure_diagnosis.dart';

/// Install synchronously at each Flutter entry point before logging. The core
/// remains usable by Dart-only storage consumers without importing these SDKs.
void installPlatformFailureClassifier() {
  platformFailureClassifier = _classifyPlatformFailure;
  platformServerErrorCodeClassifier = _serverErrorCode;
}

String? _serverErrorCode(Object error) {
  if (error is ProviderException) return failureServerCode(error.exception);
  return error is PostgrestException ? error.code : null;
}

FailureDiagnosis? _classifyPlatformFailure(
  Object error, {
  required String fallbackCode,
}) {
  if (error is ProviderException) {
    return diagnoseFailure(error.exception, fallbackCode: fallbackCode);
  }
  if (error is FunctionException) {
    return httpFailureDiagnosis(error.status);
  }
  if (error is AuthSessionMissingException) {
    return (
      reason: 'signed_out',
      code: AppErrorCode.syncAuthenticatedSessionMissing,
    );
  }
  if (error is AuthException) {
    final rejection = authCallbackRejectionDiagnosis(error.code);
    if (rejection != null) return rejection;
    return (
      reason: switch (error.code) {
        'refresh_token_not_found' ||
        'refresh_token_already_used' ||
        'session_expired' => 'auth_session_expired',
        'over_request_rate_limit' => 'auth_rate_limited',
        _ =>
          error is AuthRetryableFetchException
              ? 'auth_transport_error'
              : 'auth_rejected',
      },
      code: AppErrorCode.authFailed,
    );
  }
  if (error is PostgrestException) {
    return switch (error.code) {
      '42P01' || 'PGRST205' => (
        reason: 'remote_schema_unavailable',
        code: AppErrorCode.remoteSchemaUnavailable,
      ),
      '55P03' => (
        reason: 'remote_database_busy',
        code: AppErrorCode.remoteDatabaseBusy,
      ),
      '42501' => (
        reason: 'remote_permission_denied',
        code: AppErrorCode.remotePermissionDenied,
      ),
      '23505' => (
        reason: 'remote_unique_constraint',
        code: AppErrorCode.remoteUniqueViolation,
      ),
      '23503' => (
        reason: 'remote_foreign_key_constraint',
        code: AppErrorCode.remoteForeignKeyViolation,
      ),
      '23514' => (
        reason: 'remote_check_constraint',
        code: AppErrorCode.remoteCheckViolation,
      ),
      '23502' => (
        reason: 'remote_not_null_constraint',
        code: AppErrorCode.remoteNotNullViolation,
      ),
      'PGRST301' || 'PGRST302' => (
        reason: 'remote_auth_rejected',
        code: AppErrorCode.authFailed,
      ),
      _ => (
        reason: 'remote_database_rejected',
        code: AppErrorCode.remoteDatabaseRejected,
      ),
    };
  }
  if (error is MissingPluginException) {
    return (
      reason: 'platform_plugin_missing',
      code: AppErrorCode.platformPluginMissing,
    );
  }
  if (error is PlatformException) {
    // A native deadline leaves registration unknown, just like a Dart deadline.
    if (error.code == 'fcm_timeout') {
      return (reason: 'push_timeout', code: AppErrorCode.operationTimedOut);
    }
    return (
      reason: switch (error.code) {
        'fcm_registration_unavailable' => 'push_registration_unavailable',
        'fcm_sdk_state_invalid' => 'push_sdk_state_invalid',
        'fcm_registration_rejected' => 'push_registration_rejected',
        'fcm_installation_id_failed' => 'push_installation_id_failed',
        'fcm_installation_id_empty' => 'push_installation_id_empty',
        'fcm_bad_config' => 'push_bad_config',
        'fcm_service_unavailable' => 'push_service_unavailable',
        'fcm_too_many_requests' => 'push_rate_limited',
        'fcm_request_invalid' => 'push_request_invalid',
        'fcm_instance_reset' => 'push_instance_reset',
        'fcm_missing_installation_id' => 'push_missing_installation_id',
        'fcm_authentication_failed' => 'push_authentication_failed',
        'fcm_too_many_registrations' => 'push_too_many_registrations',
        'fcm_play_services_missing' => 'push_play_services_missing',
        'fcm_play_services_outdated' => 'push_play_services_outdated',
        'fcm_play_services_disabled' => 'push_play_services_disabled',
        'fcm_play_services_invalid' => 'push_play_services_invalid',
        'fcm_play_services_unavailable' => 'push_play_services_unavailable',
        'fcm_io_exception' => 'push_io_exception',
        'fcm_security_exception' => 'push_security_exception',
        'fcm_illegal_argument_exception' => 'push_illegal_argument_exception',
        'fcm_illegal_state_exception' => 'push_illegal_state_exception',
        'permission_denied' || 'permission-denied' => 'permission_denied',
        'SERVICE_NOT_AVAILABLE' ||
        'service_not_available' => 'push_service_unavailable',
        _ => 'platform_error',
      },
      // A native refusal under the generic bounded fallback still needs a
      // stable class; a domain caller's own code stays more precise.
      code: typedFallbackCode(fallbackCode, AppErrorCode.platformCallFailed),
    );
  }
  return null;
}
