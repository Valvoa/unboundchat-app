// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show SocketException;

import 'package:drift/native.dart' show SqliteException;
import 'package:dio/dio.dart';
// Drift does not publicly export the typed IPC closure discriminator.
// ignore: implementation_imports
import 'package:drift/src/remote/communication.dart'
    show ConnectionClosedException;
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../core/errors/exceptions.dart';
import '../sync/bounded_postgrest.dart';
import '../sync/sync_identity_guard.dart';
import '../sync/sync_auth_service.dart' show AuthAnonymousSetupContextChanged;
import '../sync/sync_log.dart';
import '../sync/sync_types.dart';
import 'failure_diagnosis.dart' show authCallbackRejectionDiagnosis;
import 'log_event.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// Typed failure evidence survives obfuscation. Provider messages, URLs, SQL,
/// credentials and arbitrary provider codes never enter the field map.
final class FailureDiagnostic with LoggableError implements Exception {
  const FailureDiagnostic({
    required this.reason,
    required this.errorCode,
    this.outcome = LogOutcome.failed,
    this.cause,
    this.providerCode,
    this.statusCode,
    this.sqliteCode,
  });

  final String reason;
  @override
  final String errorCode;
  final LogOutcome outcome;
  final Object? cause;
  final String? providerCode;
  final int? statusCode;
  final int? sqliteCode;

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token(reason),
    'errorCode': LogValue.errorCode(errorCode),
    'errorRuntimeType': LogValue.errorType(cause ?? this),
    if (providerCode != null) 'providerCode': LogValue.token(providerCode!),
    if (statusCode != null) 'statusCode': LogValue.number(statusCode!),
    if (sqliteCode != null) 'sqliteCode': LogValue.number(sqliteCode!),
  };

  LogEvent get anonymousAccountCreationEvent => switch (outcome) {
    LogOutcome.timedOut => LogEvents.authAnonymousAccountCreationTimedOut,
    LogOutcome.cancelled => LogEvents.authAnonymousAccountCreationCancelled,
    LogOutcome.blocked => LogEvents.authAnonymousAccountCreationBlocked,
    LogOutcome.degraded => LogEvents.authAnonymousAccountCreationDegraded,
    _ => LogEvents.authAnonymousAccountCreationFailed,
  };

  /// A returned auth failure has no exception. Only declared codes may cross
  /// this boundary; its display message can contain provider or account data.
  factory FailureDiagnostic.anonymousAccountResult(String? errorCode) {
    final (reason, code, outcome) = switch (errorCode) {
      AppErrorCode.syncAuthOutcomeUnknown => (
        'deadline_exceeded',
        AppErrorCode.syncAuthOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      AppErrorCode.syncAuthCancelled => (
        'user_cancelled',
        AppErrorCode.syncAuthCancelled,
        LogOutcome.cancelled,
      ),
      AppErrorCode.syncAuthAccountExists => (
        'account_exists',
        AppErrorCode.syncAuthAccountExists,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthInProgress => (
        'authentication_in_progress',
        AppErrorCode.syncAuthInProgress,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthSessionRejected => (
        'session_rejected',
        AppErrorCode.syncAuthSessionRejected,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthRateLimited => (
        'rate_limited',
        AppErrorCode.syncAuthRateLimited,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthWeakPassword => (
        'weak_password',
        AppErrorCode.syncAuthWeakPassword,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthInvalidCredentials => (
        'invalid_credentials',
        AppErrorCode.syncAuthInvalidCredentials,
        LogOutcome.blocked,
      ),
      AppErrorCode.syncAuthNetworkUnavailable => (
        'network_unavailable',
        AppErrorCode.syncAuthNetworkUnavailable,
        LogOutcome.degraded,
      ),
      AppErrorCode.syncAuthServiceUnavailable => (
        'auth_service_unavailable',
        AppErrorCode.syncAuthServiceUnavailable,
        LogOutcome.degraded,
      ),
      AppErrorCode.syncAuthProviderRejected ||
      AppErrorCode.syncAuthProfileUnavailable ||
      AppErrorCode.syncAuthProfilePermissionDenied ||
      AppErrorCode.syncAuthStateInvalid ||
      AppErrorCode.syncAuthUnexpectedException ||
      AppErrorCode.syncAuthProviderResponseInvalid ||
      AppErrorCode.syncAuthPartitionUnavailable ||
      AppErrorCode.syncAuthCleanupPending => (
        errorCode!,
        errorCode,
        LogOutcome.failed,
      ),
      _ => (
        'account_creation_unclassified',
        AppErrorCode.anonymousAccountCreationFailed,
        LogOutcome.failed,
      ),
    };
    return FailureDiagnostic(reason: reason, errorCode: code, outcome: outcome);
  }

  LogEvent get authenticationEvent => switch (outcome) {
    LogOutcome.cancelled => LogEvents.syncAuthenticationCancelled,
    LogOutcome.timedOut => LogEvents.syncAuthenticationTimedOut,
    LogOutcome.blocked => LogEvents.syncAuthenticationBlocked,
    LogOutcome.degraded => LogEvents.syncAuthenticationDegraded,
    _ => LogEvents.syncAuthenticationFailed,
  };

  LogEvent get googleSignInEvent => switch (outcome) {
    LogOutcome.cancelled => LogEvents.authGoogleSignInCancelled,
    LogOutcome.timedOut => LogEvents.authGoogleSignInTimedOut,
    LogOutcome.blocked => LogEvents.authGoogleSignInBlocked,
    LogOutcome.degraded => LogEvents.authGoogleSignInDegraded,
    _ => LogEvents.authGoogleSignInFailed,
  };

  LogEvent get cloudAccountEvent => switch (outcome) {
    LogOutcome.observed => LogEvents.syncCloudAccountObserved,
    LogOutcome.blocked ||
    LogOutcome.cancelled => LogEvents.syncCloudAccountBlocked,
    LogOutcome.timedOut => LogEvents.syncCloudAccountTimedOut,
    LogOutcome.degraded => LogEvents.syncCloudAccountDegraded,
    _ => LogEvents.syncCloudAccountFailed,
  };

  LogEvent get subscriptionSyncEvent => switch (outcome) {
    LogOutcome.timedOut => LogEvents.subscriptionSyncTimedOut,
    LogOutcome.degraded => LogEvents.subscriptionSyncDegraded,
    LogOutcome.blocked => LogEvents.subscriptionSyncBlocked,
    LogOutcome.cancelled => LogEvents.subscriptionSyncCancelled,
    _ => LogEvents.subscriptionSyncFailed,
  };

  LogEvent get offeringsEvent => switch (outcome) {
    LogOutcome.timedOut => LogEvents.subscriptionOfferingsLoadTimedOut,
    LogOutcome.degraded => LogEvents.subscriptionOfferingsLoadDegraded,
    LogOutcome.blocked => LogEvents.subscriptionOfferingsLoadBlocked,
    LogOutcome.cancelled => LogEvents.subscriptionOfferingsLoadCancelled,
    _ => LogEvents.subscriptionOfferingsLoadFailed,
  };

  LogEvent get restoreEvent => switch (outcome) {
    LogOutcome.timedOut => LogEvents.subscriptionRestoreTimedOut,
    LogOutcome.degraded => LogEvents.subscriptionRestoreDegraded,
    LogOutcome.blocked => LogEvents.subscriptionRestoreBlocked,
    LogOutcome.cancelled => LogEvents.subscriptionRestoreCancelled,
    _ => LogEvents.subscriptionRestoreFailed,
  };

  LogEvent get deviceRegistrationEvent => switch (outcome) {
    LogOutcome.blocked => LogEvents.subscriptionDeviceRegistrationBlocked,
    LogOutcome.observed => LogEvents.subscriptionDeviceRegistrationObserved,
    LogOutcome.timedOut => LogEvents.subscriptionDeviceRegistrationTimedOut,
    _ => LogEvents.subscriptionDeviceRegistrationDegraded,
  };

  LogEvent get deviceSessionProbeEvent => switch (outcome) {
    LogOutcome.blocked => LogEvents.subscriptionDeviceSessionProbeBlocked,
    LogOutcome.observed => LogEvents.subscriptionDeviceSessionProbeObserved,
    _ => LogEvents.subscriptionDeviceSessionProbeDegraded,
  };

  /// SQLSTATE 55000 alone also covers real backend defects. Only the exact
  /// public deletion sentinel proves this expected refusal; never export text.
  static bool isAccountDeletion(Object error) =>
      error is PostgrestException &&
      error.code == '55000' &&
      error.message == 'account_deletion_in_progress';

  static FailureDiagnostic? lifecycle(Object error, {bool signedOut = false}) {
    if (isAccountDeletion(error)) {
      return FailureDiagnostic(
        reason: 'account_deletion_in_progress',
        errorCode: AppErrorCode.accountDeletionInProgress,
        outcome: LogOutcome.blocked,
        cause: error,
        providerCode: '55000',
      );
    }
    final authRejected =
        error is FunctionException &&
            (error.status == 401 || error.status == 403) ||
        error is PostgrestException &&
            (error.code == 'PGRST301' ||
                error.code == 'PGRST302' ||
                error.code == 'PT401' ||
                error.code == '401') ||
        error is AuthSessionMissingException ||
        error is AuthException &&
            const {
              'bad_jwt',
              'session_not_found',
              'refresh_token_not_found',
              'refresh_token_already_used',
              'user_not_found',
            }.contains(error.code);
    if (signedOut && authRejected) {
      return FailureDiagnostic(
        reason: 'signed_out',
        errorCode: AppErrorCode.subscriptionSignedOut,
        outcome: LogOutcome.observed,
        cause: error,
      );
    }
    return null;
  }

  LogEvent get customerInfoEvent => switch (outcome) {
    LogOutcome.timedOut => LogEvents.subscriptionCustomerInfoRefreshTimedOut,
    LogOutcome.degraded => LogEvents.subscriptionCustomerInfoRefreshDegraded,
    LogOutcome.cancelled => LogEvents.subscriptionCustomerInfoRefreshCancelled,
    LogOutcome.blocked => LogEvents.subscriptionCustomerInfoRefreshBlocked,
    _ => LogEvents.subscriptionCustomerInfoRefreshFailed,
  };

  factory FailureDiagnostic.authentication(Object error) {
    if (error is FailureDiagnostic) return error;
    // SDK wrappers retain their typed cause; never infer it from message text.
    if (error is AuthUnknownException) {
      return FailureDiagnostic.authentication(error.originalError);
    }
    if (error is AuthException) {
      final rejection = authCallbackRejectionDiagnosis(error.code);
      if (rejection != null) {
        return FailureDiagnostic(
          reason: rejection.reason,
          errorCode: rejection.code,
          outcome: LogOutcome.blocked,
          cause: error,
          providerCode: _authProviderCode(error.code),
          statusCode: int.tryParse(error.statusCode ?? ''),
        );
      }
    }
    final (reason, code, outcome) = switch (error) {
      TimeoutException() || BoundedRemoteTimeout() => (
        'deadline_exceeded',
        AppErrorCode.syncAuthOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      SocketException() || ClientException() => (
        'network_unavailable',
        AppErrorCode.syncAuthNetworkUnavailable,
        LogOutcome.degraded,
      ),
      AuthRetryableFetchException() => (
        'auth_service_unavailable',
        AppErrorCode.syncAuthServiceUnavailable,
        LogOutcome.degraded,
      ),
      GoogleAuthException(:final code) => switch (code) {
        GoogleAuthErrorCode.canceled => (
          'user_cancelled',
          AppErrorCode.syncAuthCancelled,
          LogOutcome.cancelled,
        ),
        GoogleAuthErrorCode.interrupted => (
          'provider_interrupted',
          AppErrorCode.syncGoogleInterrupted,
          LogOutcome.cancelled,
        ),
        GoogleAuthErrorCode.clientConfigurationError => (
          'client_configuration',
          AppErrorCode.syncGoogleClientConfiguration,
          LogOutcome.failed,
        ),
        GoogleAuthErrorCode.providerConfigurationError => (
          'provider_configuration',
          AppErrorCode.syncGoogleProviderConfiguration,
          LogOutcome.failed,
        ),
        GoogleAuthErrorCode.uiUnavailable => (
          'ui_unavailable',
          AppErrorCode.syncGoogleUiUnavailable,
          LogOutcome.blocked,
        ),
        GoogleAuthErrorCode.userMismatch => (
          'account_mismatch',
          AppErrorCode.syncGoogleUserMismatch,
          LogOutcome.blocked,
        ),
        GoogleAuthErrorCode.unknownError => (
          'provider_unclassified',
          AppErrorCode.syncGoogleProviderFailed,
          LogOutcome.failed,
        ),
      },
      AuthException(:final code) => switch (code) {
        'invalid_credentials' => (
          'invalid_credentials',
          AppErrorCode.syncAuthInvalidCredentials,
          LogOutcome.blocked,
        ),
        'email_not_confirmed' => (
          'email_not_confirmed',
          AppErrorCode.authEmailNotConfirmed,
          LogOutcome.blocked,
        ),
        'weak_password' => (
          'weak_password',
          AppErrorCode.syncAuthWeakPassword,
          LogOutcome.blocked,
        ),
        'user_already_exists' || 'email_exists' => (
          'account_exists',
          AppErrorCode.syncAuthAccountExists,
          LogOutcome.blocked,
        ),
        'over_request_rate_limit' ||
        'over_email_send_rate_limit' ||
        'over_sms_send_rate_limit' => (
          'rate_limited',
          AppErrorCode.syncAuthRateLimited,
          LogOutcome.blocked,
        ),
        'session_not_found' ||
        'refresh_token_not_found' ||
        'refresh_token_already_used' ||
        'bad_jwt' ||
        'user_banned' => (
          'session_rejected',
          AppErrorCode.syncAuthSessionRejected,
          LogOutcome.blocked,
        ),
        _ => (
          'provider_rejected',
          AppErrorCode.syncAuthProviderRejected,
          LogOutcome.failed,
        ),
      },
      PostgrestException(code: '42501') => (
        'profile_permission_denied',
        AppErrorCode.syncAuthProfilePermissionDenied,
        LogOutcome.failed,
      ),
      PostgrestException() => (
        'profile_request_rejected',
        AppErrorCode.syncAuthProfileUnavailable,
        LogOutcome.failed,
      ),
      FormatException() || TypeError() => (
        'invalid_response',
        AppErrorCode.syncAuthProviderResponseInvalid,
        LogOutcome.failed,
      ),
      StateError() => (
        'local_state_invalid',
        AppErrorCode.syncAuthStateInvalid,
        LogOutcome.failed,
      ),
      AuthAnonymousSetupContextChanged() => (
        'setup_context_changed',
        AppErrorCode.anonymousAccountSetupContextChanged,
        LogOutcome.blocked,
      ),
      AsyncOperationCancelledException() => (
        'operation_cancelled',
        AppErrorCode.syncAuthCancelled,
        LogOutcome.cancelled,
      ),
      LoggableError(:final errorCode) => (
        errorCode,
        errorCode,
        LogOutcome.failed,
      ),
      _ => (
        'unexpected_exception',
        AppErrorCode.syncAuthUnexpectedException,
        LogOutcome.failed,
      ),
    };
    return FailureDiagnostic(
      reason: reason,
      errorCode: code,
      outcome: outcome,
      cause: error,
      providerCode: error is GoogleAuthException
          ? error.code.name
          : error is AuthException
          ? _authProviderCode(error.code)
          : _postgrestCode(error),
      statusCode: error is AuthException
          ? int.tryParse(error.statusCode ?? '')
          : null,
    );
  }

  factory FailureDiagnostic.cloudAccount(
    Object error, {
    bool signedOut = false,
  }) {
    if (error is FailureDiagnostic) return error;
    final state = lifecycle(error, signedOut: signedOut);
    if (state != null) return state;
    if (error is SyncReasonException && error.cause != null) {
      return FailureDiagnostic.cloudAccount(error.cause!, signedOut: signedOut);
    }
    if (error is SyncOwnershipException) {
      return FailureDiagnostic(
        reason: switch (error.failure) {
          SyncOwnershipFailure.partitionNotReady => 'partition_not_ready',
          SyncOwnershipFailure.guestPartition => 'guest_partition',
          SyncOwnershipFailure.noAuthenticatedSession => 'signed_out',
          SyncOwnershipFailure.identityMismatch => 'identity_mismatch',
          SyncOwnershipFailure.explicitConfirmationRequired =>
            'confirmation_required',
        },
        errorCode: error.errorCode,
        outcome: LogOutcome.blocked,
        cause: error,
      );
    }
    final (reason, code, outcome) = switch (error) {
      BoundedRemoteTimeout() || TimeoutException() => (
        'deadline_exceeded',
        AppErrorCode.syncCloudReadOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      SocketException() ||
      ClientException() ||
      SyncReasonException(reason: SyncStatusReason.networkErrorWillRetry) => (
        'network_unavailable',
        AppErrorCode.syncCloudNetworkUnavailable,
        LogOutcome.degraded,
      ),
      // Another transaction holds the owner lock: a temporary condition the
      // sync retry paths already handle, not a rejection of the read.
      PostgrestException(code: '55P03') => (
        'remote_database_busy',
        AppErrorCode.remoteDatabaseBusy,
        LogOutcome.degraded,
      ),
      PostgrestException(code: '42501') => (
        'permission_denied',
        AppErrorCode.syncCloudPermissionDenied,
        LogOutcome.failed,
      ),
      FormatException() || TypeError() => (
        'invalid_response',
        AppErrorCode.syncCloudResponseInvalid,
        LogOutcome.failed,
      ),
      StateError() => (
        'local_state_invalid',
        AppErrorCode.syncCloudReadFailed,
        LogOutcome.failed,
      ),
      _ => (
        'cloud_read_rejected',
        AppErrorCode.syncCloudReadFailed,
        LogOutcome.failed,
      ),
    };
    return FailureDiagnostic(
      reason: reason,
      errorCode: code,
      outcome: outcome,
      cause: error,
      providerCode: _postgrestCode(error),
    );
  }

  factory FailureDiagnostic.subscription(
    Object error, {
    bool cache = false,
    bool retired = false,
    bool signedOut = false,
    String fallbackCode = AppErrorCode.subscriptionReadFailed,
  }) {
    final cause = SyncLog.unwrapCause(error);
    if (cause is FailureDiagnostic) return cause;
    final state = lifecycle(cause, signedOut: signedOut);
    if (state != null) return state;
    if (cache) {
      final closed =
          cause is ConnectionClosedException ||
          cause is StateError &&
              (cause.message ==
                      "Can't re-open a database after closing it. Please create a new "
                          'database connection and open that instead.' ||
                  cause.message.toString().startsWith(
                    'This database or transaction runner has already been closed '
                    'and may not be used\nanymore.',
                  ) ||
                  cause.message.toString().startsWith('Tried to send ') &&
                      cause.message.toString().endsWith(
                        'over isolate channel, but the connection was closed!',
                      ));
      if (retired && closed) {
        return FailureDiagnostic(
          reason: 'cache_retired',
          errorCode: AppErrorCode.subscriptionCacheRetired,
          outcome: LogOutcome.cancelled,
          cause: cause,
        );
      }
      if (cause is TimeoutException) {
        return FailureDiagnostic(
          reason: 'deadline_exceeded',
          errorCode: fallbackCode == AppErrorCode.subscriptionReadFailed
              ? AppErrorCode.subscriptionCacheReadFailed
              : fallbackCode,
          outcome: LogOutcome.timedOut,
          cause: cause,
        );
      }
      return FailureDiagnostic(
        reason: cause is SqliteException
            ? 'database_error'
            : cause is ConnectionClosedException
            ? 'cache_connection_closed'
            : cause is StateError
            ? 'cache_state_invalid'
            : cause is ArgumentError ||
                  cause is FormatException ||
                  cause is TypeError
            ? 'cache_value_invalid'
            : 'cache_read_unclassified',
        errorCode: fallbackCode == AppErrorCode.subscriptionReadFailed
            ? AppErrorCode.subscriptionCacheReadFailed
            : fallbackCode,
        cause: cause,
        sqliteCode: cause is SqliteException ? cause.extendedResultCode : null,
      );
    }
    // The Guest-to-account switch refuses remote work until the account
    // partition is ready. That refusal is the guard working, not a fault.
    if (cause is SyncOwnershipException &&
        (cause.failure == SyncOwnershipFailure.guestPartition ||
            cause.failure == SyncOwnershipFailure.partitionNotReady)) {
      return FailureDiagnostic(
        reason: 'identity_transition',
        errorCode: cause.errorCode,
        outcome: LogOutcome.observed,
        cause: cause,
      );
    }
    final (reason, code, outcome) = switch (cause) {
      TimeoutException() ||
      BoundedRemoteTimeout() ||
      BillingException(status: PlatformStatus.timedOut) ||
      DioException(
        type: DioExceptionType.connectionTimeout ||
            DioExceptionType.sendTimeout ||
            DioExceptionType.receiveTimeout ||
            DioExceptionType.transformTimeout,
      ) => (
        'deadline_exceeded',
        AppErrorCode.subscriptionReadOutcomeUnknown,
        LogOutcome.timedOut,
      ),
      SocketException() ||
      ClientException() ||
      AuthRetryableFetchException() ||
      BillingException(code: 'networkError' || 'offlineConnectionError') ||
      DioException(type: DioExceptionType.connectionError) => (
        'network_unavailable',
        AppErrorCode.subscriptionNetworkUnavailable,
        LogOutcome.degraded,
      ),
      BillingException(status: PlatformStatus.cancelled) ||
      DioException(type: DioExceptionType.cancel) => (
        'user_cancelled',
        AppErrorCode.subscriptionReadCancelled,
        LogOutcome.cancelled,
      ),
      BillingException(code: 'purchaseNotAllowedError') ||
      BillingException(
        status: PlatformStatus.unsupported || PlatformStatus.unavailable,
      ) => (
        'store_unavailable',
        AppErrorCode.subscriptionStoreUnavailable,
        LogOutcome.blocked,
      ),
      BillingException(code: 'invalidCredentialsError') => (
        'store_credentials_invalid',
        AppErrorCode.subscriptionStoreCredentialsInvalid,
        LogOutcome.failed,
      ),
      BillingException(code: 'configurationError') => (
        'store_configuration',
        AppErrorCode.subscriptionStoreConfiguration,
        LogOutcome.failed,
      ),
      PostgrestException(code: '42501') => (
        'permission_denied',
        AppErrorCode.subscriptionPermissionDenied,
        LogOutcome.failed,
      ),
      FormatException() || TypeError() => (
        'invalid_response',
        AppErrorCode.subscriptionResponseInvalid,
        LogOutcome.failed,
      ),
      _ => ('subscription_read_rejected', fallbackCode, LogOutcome.failed),
    };
    return FailureDiagnostic(
      reason: reason,
      errorCode: code,
      outcome: outcome,
      cause: cause,
      providerCode: cause is BillingException
          ? _billingCode(cause.code)
          : _postgrestCode(cause),
    );
  }
}

// Provider codes have a protocol grammar; accept all valid SQLSTATE/PostgREST
// identifiers so newly introduced rejections remain actionable without text.
String? _postgrestCode(Object error) => error is PostgrestException
    ? RegExp(
            r'^(?:[0-9A-Z]{5}|PGRST[0-9]{3}|[1-5][0-9]{2})$',
          ).hasMatch(error.code ?? '')
          ? error.code
          : 'unrecognized'
    : null;

String _billingCode(String code) => switch (code) {
  'networkError' ||
  'offlineConnectionError' ||
  'invalidCredentialsError' ||
  'configurationError' ||
  'storeProblemError' ||
  'unexpectedBackendResponseError' ||
  'invalidAppUserIdError' ||
  'operationAlreadyInProgressError' ||
  'customerInfoError' ||
  'unknownBackendError' ||
  'unknownError' ||
  'purchaseCancelledError' ||
  'purchaseNotAllowedError' ||
  'timedOut' ||
  'unsupported' ||
  'unavailable' ||
  'storeOperationError' => code,
  _ => 'unrecognized',
};

String _authProviderCode(String? code) => switch (code) {
  'invalid_credentials' ||
  'email_not_confirmed' ||
  'weak_password' ||
  'user_already_exists' ||
  'email_exists' ||
  'over_request_rate_limit' ||
  'over_email_send_rate_limit' ||
  'over_sms_send_rate_limit' ||
  'session_not_found' ||
  'refresh_token_not_found' ||
  'refresh_token_already_used' ||
  'bad_jwt' ||
  'user_banned' ||
  'validation_failed' ||
  'captcha_failed' ||
  'bad_oauth_state' ||
  'bad_oauth_callback' ||
  'provider_disabled' ||
  'oauth_provider_not_supported' ||
  'unexpected_failure' ||
  'email_provider_disabled' ||
  'email_address_invalid' ||
  'email_address_not_authorized' ||
  'signup_disabled' ||
  'hook_timeout' ||
  'bad_json' ||
  'bad_code_verifier' ||
  'otp_expired' ||
  'flow_state_not_found' ||
  'flow_state_expired' => code!,
  null => 'not_supplied',
  _ => 'unrecognized',
};
