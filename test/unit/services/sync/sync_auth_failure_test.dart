// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_failure.dart';
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';

void main() {
  for (final error in [
    SecureStorageException('private-canary'),
    SecureStorageException(
      'private-canary',
      cause: Exception('private-canary'),
    ),
  ]) {
    test(
      'unclassified storage cause retains storage action ${error.cause != null}',
      () {
        final diagnostic = syncAuthenticationFailure(error);
        expect(diagnostic.errorCode, 'sync_auth_secure_storage_failed');
        expect(diagnostic.fields.toString(), isNot(contains('private-canary')));
      },
    );
  }
  test('bootstrap transport wrapper preserves retry action', () {
    final diagnostic = syncAuthenticationFailure(
      const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
    );
    expect(diagnostic.errorCode, 'sync_auth_network_unavailable');
    expect(diagnostic.outcome, LogOutcome.degraded);
  });
  test('wrapped deadline retains unknown outcome', () {
    final diagnostic = syncAuthenticationFailure(
      SyncReasonException(
        SyncStatusReason.networkErrorWillRetry,
        cause: TimeoutException('private-canary'),
      ),
    );
    expect(diagnostic.errorCode, 'sync_auth_outcome_unknown');
    expect(diagnostic.outcome, LogOutcome.timedOut);
  });
  for (final entry in [
    (
      error: const FormatException('private-canary'),
      code: 'sync_auth_provider_response_invalid',
      outcome: LogOutcome.failed,
    ),
    (
      error: TypeError(),
      code: 'sync_auth_provider_response_invalid',
      outcome: LogOutcome.failed,
    ),
    (
      error: StateError('private-canary'),
      code: 'sync_auth_state_invalid',
      outcome: LogOutcome.failed,
    ),
    (
      error: const AuthCallbackStorageUnavailable(),
      code: 'sync_auth_listener_failed',
      outcome: LogOutcome.failed,
    ),
    (
      error: BoundedRemoteTimeout(
        eventId: 'sync.pull.timed_out',
        budget: const Duration(seconds: 1),
        cause: TimeoutException('private-canary'),
      ),
      code: 'sync_auth_outcome_unknown',
      outcome: LogOutcome.timedOut,
    ),
  ]) {
    test(
      'typed auth failure ${entry.error.runtimeType} remains actionable',
      () {
        final diagnostic = syncAuthenticationFailure(entry.error);
        expect(diagnostic.errorCode, entry.code);
        expect(diagnostic.outcome, entry.outcome);
        expect(diagnostic.fields.toString(), isNot(contains('private-canary')));
      },
    );
  }
  for (final entry in [
    (
      codes: ['PGRST302', 'PGRST303'],
      code: 'sync_auth_session_rejected',
      outcome: LogOutcome.blocked,
    ),
    (
      codes: ['408', 'PGRST003'],
      code: 'sync_auth_outcome_unknown',
      outcome: LogOutcome.timedOut,
    ),
    (
      codes: [
        '500',
        '502',
        '57P01',
        '57P02',
        '57P03',
        'PGRST000',
        'PGRST001',
        'PGRST002',
      ],
      code: 'sync_auth_service_unavailable',
      outcome: LogOutcome.degraded,
    ),
  ]) {
    for (final code in entry.codes) {
      test(
        'profile provider code $code retains action and sanitized evidence',
        () {
          final diagnostic = syncAuthenticationFailure(
            PostgrestException(message: 'private-canary', code: code),
          );
          expect(diagnostic.errorCode, entry.code);
          expect(diagnostic.outcome, entry.outcome);
          expect(diagnostic.providerCode, code);
          expect(
            diagnostic.fields.toString(),
            isNot(contains('private-canary')),
          );
        },
      );
    }
  }
  test('revoked device session PT401 is a session rejection', () {
    final diagnostic = syncAuthenticationFailure(
      const PostgrestException(message: 'private-canary', code: 'PT401'),
    );
    expect(diagnostic.reason, 'session_rejected');
    expect(diagnostic.errorCode, 'sync_auth_session_rejected');
    expect(diagnostic.outcome, LogOutcome.blocked);
    expect(diagnostic.providerCode, 'PT401');
    expect(diagnostic.fields.toString(), isNot(contains('private-canary')));
  });
  test('busy owner admission 55P03 is a retryable service refusal', () {
    final diagnostic = syncAuthenticationFailure(
      const PostgrestException(message: 'sync_owner_busy', code: '55P03'),
    );
    expect(diagnostic.reason, 'remote_database_busy');
    expect(diagnostic.errorCode, 'sync_auth_service_unavailable');
    expect(diagnostic.outcome, LogOutcome.degraded);
    expect(diagnostic.providerCode, '55P03');
    expect(diagnostic.fields.toString(), isNot(contains('sync_owner_busy')));
  });
  test('signed-out PT401 is a lifecycle sign-out for subscription reads', () {
    final diagnostic = FailureDiagnostic.subscription(
      const PostgrestException(message: 'private-canary', code: 'PT401'),
      signedOut: true,
    );
    expect(diagnostic.reason, 'signed_out');
    expect(diagnostic.errorCode, 'subscription_signed_out');
    expect(diagnostic.outcome, LogOutcome.observed);
  });
  test('arbitrary provider code never escapes diagnostics', () {
    final diagnostic = syncAuthenticationFailure(
      const PostgrestException(
        message: 'private-canary',
        code: 'private-canary',
      ),
    );
    expect(diagnostic.errorCode, 'sync_auth_profile_unavailable');
    expect(diagnostic.providerCode, 'unrecognized');
    expect(diagnostic.fields.toString(), isNot(contains('private-canary')));
  });
  for (final entry in [
    (
      code: 'PGRST301',
      expected: 'sync_auth_session_rejected',
      outcome: LogOutcome.blocked,
    ),
    (
      code: '401',
      expected: 'sync_auth_session_rejected',
      outcome: LogOutcome.blocked,
    ),
    (
      code: '429',
      expected: 'sync_auth_rate_limited',
      outcome: LogOutcome.blocked,
    ),
    (
      code: '53300',
      expected: 'sync_auth_service_unavailable',
      outcome: LogOutcome.degraded,
    ),
    (
      code: '503',
      expected: 'sync_auth_service_unavailable',
      outcome: LogOutcome.degraded,
    ),
    (
      code: '57014',
      expected: 'sync_auth_outcome_unknown',
      outcome: LogOutcome.timedOut,
    ),
    (
      code: '504',
      expected: 'sync_auth_outcome_unknown',
      outcome: LogOutcome.timedOut,
    ),
    (
      code: '42501',
      expected: 'sync_auth_profile_permission_denied',
      outcome: LogOutcome.failed,
    ),
    (
      code: '23505',
      expected: 'sync_auth_profile_unavailable',
      outcome: LogOutcome.failed,
    ),
    (
      code: 'PGRST116',
      expected: 'sync_auth_profile_unavailable',
      outcome: LogOutcome.failed,
    ),
  ]) {
    test('profile SQL/HTTP ${entry.code} has an actionable diagnosis', () {
      final diagnosis = syncAuthenticationFailure(
        PostgrestException(message: 'private-canary', code: entry.code),
      );
      expect(diagnosis.errorCode, entry.expected);
      expect(diagnosis.outcome, entry.outcome);
      expect(diagnosis.providerCode, entry.code);
      expect(diagnosis.fields.toString(), isNot(contains('private-canary')));
    });
  }

  for (final entry in [
    (
      error: MissingPluginException('private-canary'),
      family: 'platform_plugin_missing',
    ),
    (
      error: const FileSystemException('private-canary', '/private-canary'),
      family: 'file_system_error',
    ),
    (
      error: UnsupportedError('private-canary'),
      family: 'unsupported_operation',
    ),
    (error: ArgumentError('private-canary'), family: 'invalid_argument'),
    (error: Exception('private-canary'), family: 'other_exception'),
  ]) {
    test('unexpected ${entry.family} survives without runtime names', () {
      final diagnosis = syncAuthenticationFailure(entry.error);
      expect(diagnosis.errorCode, 'sync_auth_unexpected_exception');
      expect(diagnosis.reason, entry.family);
      expect(diagnosis.fields.toString(), isNot(contains('private-canary')));
    });
  }

  test('SDK and secure-store wrappers preserve the native keyring cause', () {
    final error = AuthUnknownException(
      message: 'private-canary',
      originalError: SecureStorageException(
        'private-canary',
        cause: PlatformException(
          code: 'KeyringLocked',
          message: 'private-canary',
        ),
      ),
    );
    final diagnosis = syncAuthenticationFailure(error);
    expect(diagnosis.errorCode, 'sync_auth_keyring_locked');
    expect(diagnosis.providerCode, 'KeyringLocked');
    expect(diagnosis.fields.toString(), isNot(contains('private-canary')));
  });

  test('timeouts and provider refusals retain existing classifications', () {
    final timedOut = syncAuthenticationFailure(
      TimeoutException('private-canary'),
    );
    expect(timedOut.errorCode, 'sync_auth_outcome_unknown');
    expect(timedOut.outcome, LogOutcome.timedOut);
    final diagnosis = syncAuthenticationFailure(
      const AuthException(
        'private-canary',
        code: 'invalid_credentials',
        statusCode: '400',
      ),
    );
    expect(diagnosis.errorCode, 'sync_auth_invalid_credentials');
    expect(diagnosis.outcome, LogOutcome.blocked);
  });
}
