// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart' show SqliteException;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_types.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'cache mutation timeout retains its deadline reason and mutation code',
    () {
      final diagnostic = FailureDiagnostic.subscription(
        TimeoutException('synthetic'),
        cache: true,
        fallbackCode: AppErrorCode.subscriptionCacheMutationFailed,
      );
      expect(diagnostic.reason, 'deadline_exceeded');
      expect(
        diagnostic.errorCode,
        AppErrorCode.subscriptionCacheMutationFailed,
      );
      expect(diagnostic.outcome, LogOutcome.timedOut);
    },
  );

  test('device registration refused while the account partition is still '
      'switching is an observed identity transition, not a fault', () {
    for (final failure in [
      SyncOwnershipFailure.guestPartition,
      SyncOwnershipFailure.partitionNotReady,
    ]) {
      final error = SyncOwnershipException(failure);
      final diagnostic = FailureDiagnostic.subscription(
        error,
        fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
      );
      expect(diagnostic.reason, 'identity_transition', reason: failure.name);
      expect(diagnostic.errorCode, error.errorCode, reason: failure.name);
      expect(diagnostic.outcome, LogOutcome.observed, reason: failure.name);
      expect(diagnostic.cause, same(error), reason: failure.name);
      expect(
        diagnostic.deviceRegistrationEvent,
        LogEvents.subscriptionDeviceRegistrationObserved,
        reason: failure.name,
      );
    }
  });

  test('device registration refused by a real ownership failure stays a '
      'degraded fault with the registration code', () {
    for (final failure in [
      SyncOwnershipFailure.identityMismatch,
      SyncOwnershipFailure.noAuthenticatedSession,
      SyncOwnershipFailure.explicitConfirmationRequired,
    ]) {
      final diagnostic = FailureDiagnostic.subscription(
        SyncOwnershipException(failure),
        fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
      );
      expect(
        diagnostic.reason,
        'subscription_read_rejected',
        reason: failure.name,
      );
      expect(
        diagnostic.errorCode,
        AppErrorCode.subscriptionDeviceRegistrationFailed,
        reason: failure.name,
      );
      expect(diagnostic.outcome, LogOutcome.failed, reason: failure.name);
      expect(
        diagnostic.deviceRegistrationEvent,
        LogEvents.subscriptionDeviceRegistrationDegraded,
        reason: failure.name,
      );
    }
  });

  for (final entry in {
    GoogleAuthErrorCode.canceled: (
      LogOutcome.cancelled,
      AppErrorCode.syncAuthCancelled,
    ),
    GoogleAuthErrorCode.interrupted: (
      LogOutcome.cancelled,
      AppErrorCode.syncGoogleInterrupted,
    ),
    GoogleAuthErrorCode.clientConfigurationError: (
      LogOutcome.failed,
      AppErrorCode.syncGoogleClientConfiguration,
    ),
    GoogleAuthErrorCode.providerConfigurationError: (
      LogOutcome.failed,
      AppErrorCode.syncGoogleProviderConfiguration,
    ),
    GoogleAuthErrorCode.uiUnavailable: (
      LogOutcome.blocked,
      AppErrorCode.syncGoogleUiUnavailable,
    ),
    GoogleAuthErrorCode.userMismatch: (
      LogOutcome.blocked,
      AppErrorCode.syncGoogleUserMismatch,
    ),
    GoogleAuthErrorCode.unknownError: (
      LogOutcome.failed,
      AppErrorCode.syncGoogleProviderFailed,
    ),
  }.entries) {
    test('native ${entry.key.name} retains its declared outcome and code', () {
      final diagnostic = FailureDiagnostic.authentication(
        GoogleAuthException(code: entry.key),
      );
      expect(diagnostic.outcome, entry.value.$1);
      expect(diagnostic.errorCode, entry.value.$2);
      expect(diagnostic.authenticationEvent.outcome, entry.value.$1);
      expect(diagnostic.googleSignInEvent.outcome, entry.value.$1);
      expect(diagnostic.fields['reason']!.encoded, isNotEmpty);
    });
  }

  test('cloud status propagation retains the original failure evidence', () {
    final cause = FailureDiagnostic.cloudAccount(
      const PostgrestException(message: 'PRIVATE_BODY', code: '42501'),
    );
    final wrapped = SyncReasonException(
      SyncStatusReason.accountValidityCheckFailed,
      cause: cause,
    );
    expect(wrapped.errorCode, AppErrorCode.syncCloudPermissionDenied);
    expect(wrapped.fields['reason']!.encoded, 'permission_denied');
    expect(FailureDiagnostic.cloudAccount(wrapped), same(cause));
  });

  test('a busy cloud database is degraded and retried, not rejected', () {
    const sentinel = 'PRIVATE_BUSY_BODY_SENTINEL';
    const busy = PostgrestException(message: sentinel, code: '55P03');
    // The exact shape cloud_account_state_service.dart produces: the
    // classified diagnostic travels as the wrapper's cause.
    final wrapped = SyncReasonException(
      SyncStatusReason.accountValidityCheckFailed,
      cause: FailureDiagnostic.cloudAccount(busy),
    );
    const rewrapped = SyncReasonException(
      SyncStatusReason.accountValidityCheckFailed,
      cause: busy,
    );
    for (final diagnostic in [
      FailureDiagnostic.cloudAccount(busy),
      FailureDiagnostic.cloudAccount(wrapped),
      FailureDiagnostic.cloudAccount(rewrapped),
    ]) {
      expect(diagnostic.outcome, LogOutcome.degraded);
      expect(diagnostic.errorCode, AppErrorCode.remoteDatabaseBusy);
      expect(diagnostic.fields['reason']!.encoded, 'remote_database_busy');
      expect(diagnostic.fields['providerCode']!.encoded, '55_p03');
      expect(diagnostic.cloudAccountEvent, LogEvents.syncCloudAccountDegraded);
      expect(
        diagnostic.fields.values.map((value) => value.encoded).join(),
        isNot(contains(sentinel)),
      );
    }
  });

  test('store timeout and cancellation never become confirmed failures', () {
    for (final entry in {
      PlatformStatus.timedOut:
          LogEvents.subscriptionCustomerInfoRefreshTimedOut,
      PlatformStatus.cancelled:
          LogEvents.subscriptionCustomerInfoRefreshCancelled,
      PlatformStatus.unavailable:
          LogEvents.subscriptionCustomerInfoRefreshBlocked,
    }.entries) {
      final diagnostic = FailureDiagnostic.subscription(
        BillingException(entry.key, code: 'PRIVATE_CODE'),
      );
      expect(diagnostic.customerInfoEvent, entry.value);
      expect(diagnostic.fields['providerCode']!.encoded, 'unrecognized');
    }
  });

  test('auth wrappers preserve their typed transport cause', () {
    final diagnostic = FailureDiagnostic.authentication(
      AuthUnknownException(
        message: 'PRIVATE_TEXT',
        originalError: const SocketException('PRIVATE_HOST'),
      ),
    );
    expect(diagnostic.outcome, LogOutcome.degraded);
    expect(diagnostic.errorCode, AppErrorCode.syncAuthNetworkUnavailable);
  });

  test(
    'export and remote envelope retain causes without provider content',
    () async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      });
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      final lines = <String>[];
      logger.clearEventTrailForTesting();
      logger.installRemoteSink(analytics);
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearRemoteSink);
      addTearDown(logger.clearSessionSink);

      const sentinel = 'PRIVATE_USER_CONTENT_TOKEN_URL';
      final cases = [
        (
          FailureDiagnostic.authentication(
            const AuthException(sentinel, code: sentinel),
          ),
          LogEvents.syncAuthenticationFailed,
        ),
        (
          FailureDiagnostic.cloudAccount(
            const PostgrestException(
              message: sentinel,
              code: sentinel,
              details: sentinel,
              hint: sentinel,
            ),
          ),
          LogEvents.syncCloudAccountFailed,
        ),
        (
          FailureDiagnostic.subscription(
            const BillingException(
              PlatformStatus.failed,
              code: sentinel,
              message: sentinel,
            ),
          ),
          LogEvents.subscriptionCustomerInfoRefreshFailed,
        ),
        (
          FailureDiagnostic.subscription(
            SqliteException(
              extendedResultCode: 787,
              message: sentinel,
              causingStatement: sentinel,
              parametersToStatement: [sentinel],
            ),
            cache: true,
          ),
          LogEvents.subscriptionSyncFailed,
        ),
        (
          FailureDiagnostic.subscription(TimeoutException(sentinel)),
          LogEvents.subscriptionSyncTimedOut,
        ),
      ];
      for (final (diagnostic, event) in cases) {
        logger.event(event, fields: diagnostic.fields, error: diagnostic);
      }
      await Future<void>.delayed(Duration.zero);
      expect(calls, hasLength(cases.length));
      for (var i = 0; i < calls.length; i++) {
        expect(calls[i]['p_error_code'], cases[i].$1.errorCode);
        final fields = calls[i]['p_fields'] as Map;
        expect(fields['reason'], cases[i].$1.reason);
        expect(fields['errorCode'], cases[i].$1.errorCode);
      }
      expect((calls[3]['p_fields'] as Map)['sqliteCode'], '787');
      expect(lines.join('\n'), isNot(contains(sentinel)));
      expect(calls.toString(), isNot(contains(sentinel)));
      expect(calls.toString(), isNot(contains('unknown_general')));
    },
  );
}
