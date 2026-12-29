// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

enum _ExampleStatus { waitingForSync, camelCase }

final class _UnsupportedAppException implements Exception {
  const _UnsupportedAppException();
}

void main() {
  test('card answers use fixed codes and a closed option vocabulary', () {
    for (final option in [
      'once',
      'session',
      'always',
      'deny',
      'cancel',
      'c0',
      'c1',
      'c2',
      'c3',
      'other',
      'PRIVATE_OPTION',
    ]) {
      final fields = hermesPromptAnswerFields(
        promptId: 'abcdef.12345678',
        optionId: option,
      );
      expect(fields['stage']!.encoded, 'answer');
      expect(fields['transport']!.encoded, 'card');
      expect(
        fields['option']!.encoded,
        option == 'PRIVATE_OPTION' ? 'unrecognized' : option,
      );
      expect(
        fields.values.map((value) => value.encoded).join(' '),
        isNot(contains('PRIVATE_OPTION')),
      );
    }
  });

  for (final entry in {
    AppErrorCode.syncAuthNetworkUnavailable: 'network_unavailable',
    AppErrorCode.syncAuthServiceUnavailable: 'auth_service_unavailable',
    AppErrorCode.syncAuthOutcomeUnknown: 'deadline_exceeded',
    AppErrorCode.syncAuthLaunchTimedOut: 'browser_launch_timed_out',
    AppErrorCode.syncAuthCallbackTimedOut: 'callback_timed_out',
    AppErrorCode.syncAuthLaunchFailed: 'browser_launch_failed',
    AppErrorCode.syncAuthCancelled: 'cancelled',
    AppErrorCode.syncAuthInProgress: 'authentication_in_progress',
    AppErrorCode.syncAuthListenerFailed: 'callback_unavailable',
  }.entries) {
    test('auth diagnostics classify ${entry.key}', () {
      final fields = authFailureFields(
        StateError('private-canary'),
        errorCode: entry.key,
        elapsed: const Duration(milliseconds: 25),
      );
      expect(fields['reason']!.encoded, entry.value);
      expect(fields['errorCode']!.encoded, entry.key);
      expect(
        fields.values.map((v) => v.encoded).join(),
        isNot(contains('private-canary')),
      );
    });
  }

  test('auth failures retain declared causes without provider content', () {
    const marker = 'private.person@example.com?token=private-token';
    final fields = authFailureFields(
      StateError(marker),
      errorCode: AppErrorCode.authEmailNotConfirmed,
      elapsed: const Duration(milliseconds: 23),
    );
    expect(fields['reason']!.encoded, 'email_not_confirmed');
    expect(fields['errorRuntimeType']!.encoded, 'StateError');
    expect(fields['errorCode']!.encoded, AppErrorCode.authEmailNotConfirmed);
    expect(fields['elapsedMs']!.encoded, '23');
    expect(
      fields.values.map((v) => v.encoded).join(' '),
      isNot(contains(marker)),
    );

    final unclassified = authFailureFields(
      const _UnsupportedAppException(),
      elapsed: Duration.zero,
    );
    expect(unclassified['reason']!.encoded, 'authentication_failed');
    expect(unclassified['errorRuntimeType']!.encoded, 'ApplicationError');
    expect(unclassified['errorCode']!.encoded, AppErrorCode.authFailed);
  });

  test('shared failure builders discard prose even in the token alphabet', () {
    const sentinel = 'private_content';
    final error = StateError(sentinel);
    final maps = [
      migrationBoundaryFields(
        fromVersion: 1,
        toVersion: 2,
        step: 1,
        error: error,
      ),
      restoreValidationFields(
        check: 'schema',
        expectedVersion: 1,
        actualVersion: 2,
        error: error,
      ),
      backupIsolateErrorFields(
        taskName: 'backup',
        phase: 'archive',
        errorCode: AppErrorCode.backupFailureUnclassified,
        errorRuntimeType: sentinel,
        occurredAt: DateTime.utc(2026),
      ),
    ];
    for (final fields in maps) {
      expect(
        fields.values.map((v) => v.encoded).join(' '),
        isNot(contains(sentinel)),
      );
      expect(fields, contains('errorCode'));
    }
  });

  test('auth flow labels retain their fixed codes without accepting prose', () {
    for (final entry in {
      'Email sign up': 'email_sign_up',
      'Email sign in': 'email_sign_in',
      'Desktop Google sign in': 'desktop_google_sign_in',
      'Google sign in': 'google_sign_in',
      'Apple sign in': 'apple_sign_in',
      'Password recovery': 'password_recovery',
      'email_sign_in': 'email_sign_in',
      'private human prose': 'invalid_token',
    }.entries) {
      expect(authenticationFlowFields(entry.key)['flow']!.encoded, entry.value);
    }
  });

  test('version fields preserve release and build numbers without prose', () {
    final fields = appVersionFields('1.5.196+581', prefix: 'current');
    expect(fields.map((key, value) => MapEntry(key, value.encoded)), {
      'currentMajor': '1',
      'currentMinor': '5',
      'currentPatch': '196',
      'currentBuild': '581',
    });
    final invalid = appVersionFields('private_content');
    expect(invalid.values.map((value) => value.encoded), everyElement('0'));
  });

  test('throttle buckets validate the full signature before bounding it', () {
    const code = AppErrorCode.subscriptionDeviceRegistrationCheckOutcomeUnknown;
    expect(
      throttleBucketValue('platform_error:$code').encoded,
      recoveryToken('platform_error:$code'),
    );
    for (final signature in [
      'private prose:other',
      '/home/person:other',
      'error:sk-project-key',
      'error:${'a' * 65}',
      'error:other\n',
    ]) {
      expect(throttleBucketValue(signature).encoded, 'invalid_token');
    }
  });

  test('recovery stages use the established snake_case spelling', () {
    for (final entry in {
      'waitingForExports': 'waiting_for_exports',
      'replacingDatabaseFile': 'replacing_database_file',
      'cutover_waitingForExports': 'cutover_waiting_for_exports',
      'privateStage': 'private_stage',
      'cutover_privateStage': 'cutover_private_stage',
      'private stage': 'invalid_token',
    }.entries) {
      final fields = recoveryCheckpointFields(
        operation: RecoveryDiagnosticOperation.databaseReplacement,
        stage: entry.key,
        status: RecoveryDiagnosticStatus.started,
        elapsed: Duration.zero,
      );
      expect(fields['stage']!.encoded, entry.value);
    }
  });

  group('LogValue', () {
    test('encodes typed scalar values', () {
      expect(LogValue.count(7).encoded, '7');
      expect(LogValue.count(-5).encoded, '0');
      expect(LogValue.number(-7).encoded, '-7');
      expect(LogValue.flag(true).encoded, 'true');
      expect(LogValue.flag(false).encoded, 'false');
      expect(
        LogValue.elapsed(const Duration(milliseconds: 1500)).encoded,
        '1500',
      );
      expect(LogValue.ratio(2 / 3).encoded, '0.667');
      expect(
        LogValue.name(_ExampleStatus.waitingForSync).encoded,
        'waiting_for_sync',
      );
    });

    test('projects error types through the support allowlist', () {
      expect(LogValue.errorType(null).encoded, 'none');
      expect(LogValue.errorType(StateError('x')).encoded, 'StateError');
      expect(
        LogValue.errorType(const _UnsupportedAppException()).encoded,
        'ApplicationError',
      );
    });

    test('encodes only typed identifier references', () {
      final ref = LogRef.uuid('123e4567-e89b-12d3-a456-426614174000');

      expect(LogValue.ref(ref).encoded, ref.token);
    });

    test('rejects tokens outside the bounded diagnostic alphabet', () {
      for (final value in [
        '',
        'Private conversation',
        'private@example.com',
        '/home/person/notes',
        'vendor/model',
        'café',
        'sk-project-key',
        'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'a' * 65,
        'ok\n',
      ]) {
        expect(LogValue.token(value).encoded, 'invalid_token', reason: value);
      }
      expect(LogValue.token('pull_v2_123').encoded, 'pull_v2_123');
      expect(LogValue.token('a' * 64).encoded, 'a' * 64);
      for (final entry in {
        'BAD_STATE': 'bad_state',
        'appleSignIn': 'apple_sign_in',
        'A0_z': 'a0_z',
        '_': '_',
        '9': '9',
        'has.dot': 'has_dot',
        'has-dash': 'has_dash',
        '1.5.90': '1_5_90',
        'kernel.executor': 'kernel_executor',
        'fixed.camelCase-label': 'fixed_camel_case_label',
        'aB' * 32: ('a_b' * 32).substring(0, 64),
      }.entries) {
        expect(LogValue.token(entry.key).encoded, entry.value);
      }
    });

    test('enum names use the established snake_case spelling', () {
      expect(LogValue.name(_ExampleStatus.camelCase).encoded, 'camel_case');
    });

    test(
      'model ids reject paths, whitespace, non-ASCII and oversized values',
      () {
        for (final value in [
          '/home/private/file',
          'vendor/model name',
          'vendor/modèle',
          'vendor/model\n',
          'm' * 161,
        ]) {
          expect(LogValue.modelId(value).encoded, 'unknown', reason: value);
        }
      },
    );

    test('redacts and bounds caller-supplied tokens', () {
      const email = 'private.person@example.com';
      const blob =
          'Zt4KpX9wQm2LrN7vBd5HsJc8YeU6aG1oMi3fNw0pTrAb'
          'Xz7Qa2Ws9Ed4Rf6Tg8Yh';

      final encoded = LogValue.token('owner=$email credential=$blob').encoded;

      expect(encoded.length, lessThanOrEqualTo(64));
      expect(encoded, isNot(contains(email)));
      expect(encoded, isNot(contains(blob)));
    });

    test('checkpoint fields preserve legacy bounds and redaction', () {
      const secret = 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      final recovery = recoveryCheckpointFields(
        operation: _ExampleStatus.waitingForSync,
        stage: 'waiting/$secret',
        status: _ExampleStatus.waitingForSync,
        elapsed: const Duration(milliseconds: 15),
        count: -4,
        errorCode: 'HTTP 429/$secret',
      );
      final sync = syncCheckpointFields(
        stage: 'upload/$secret',
        status: _ExampleStatus.waitingForSync,
        elapsed: const Duration(milliseconds: 20),
        completed: -1,
        total: -2,
        failed: -3,
      );

      expect(recovery['stage']!.encoded.length, lessThanOrEqualTo(64));
      expect(recovery['stage']!.encoded, isNot(contains(secret)));
      expect(recovery['errorCode']!.encoded.length, lessThanOrEqualTo(80));
      expect(recovery['errorCode']!.encoded, isNot(contains(secret)));
      expect(recovery['count']!.encoded, '0');
      expect(sync['completed']!.encoded, '0');
      expect(sync['total']!.encoded, '0');
      expect(sync['failed']!.encoded, '0');
    });
  });

  test('request fields preserve classified routes and fixed methods', () {
    final fields = apiRequestFailureFields(
      method: 'PROPFIND',
      host: 'user_configured',
      path: 'endpoint.other',
      statusCode: 503,
      elapsed: const Duration(milliseconds: 7),
      dioExceptionType: _ExampleStatus.waitingForSync,
    );
    expect(fields['method']!.encoded, 'propfind');
    expect(fields['host']!.encoded, 'user_configured');
    expect(fields['path']!.encoded, 'endpoint_other');
  });

  test('provider fields retain public model ids only when supplied', () {
    Map<String, LogValue> fields(String? model) => apiProviderFailureFields(
      operation: 'chat',
      provider: 'openrouter',
      errorCode: AppErrorCode.providerApiError,
      modelId: model,
    );
    expect(
      fields('vendor/model:variant')['modelId']!.encoded,
      'vendor/model:variant',
    );
    expect(fields(null).keys, isNot(contains('modelId')));
    expect(fields(null).keys, isNot(contains('modelProvided')));
    expect(fields('/home/private/file')['modelId']!.encoded, 'unknown');
    expect(fields('sk-project-key')['modelId']!.encoded, 'unknown');
  });

  group('moved sanitizer regressions', () {
    test('preserves exact encodings', () {
      expect(
        enumToken('legacyGuestSyncConfirmation'),
        'legacy_guest_sync_confirmation',
      );
      expect(recoveryToken('Waiting for exports/v2'), 'waiting_for_exports_v2');
      expect(
        recoveryErrorCode('HTTP 429/provider:key'),
        'HTTP_429_provider_key',
      );
    });
  });

  test('auth and local data timings have independent phase names', () {
    final fields = loggerPhaseTimingFields(const {
      'auth_restore': Duration(seconds: 5),
      'local_data': Duration(seconds: 7),
      'auth_callbacks': Duration(milliseconds: 3),
    });
    expect(fields['authRestoreMs']?.encoded, '5000');
    expect(fields['localDataRecoveryMs']?.encoded, '7000');
    expect(fields['authCallbacksMs']?.encoded, '3');
    expect(fields.keys.any((key) => key.startsWith('logger')), isFalse);
  });

  test('startup timing observation is single, bounded, and plausible', () {
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fields = startupTimingFields(
      logger: const Duration(milliseconds: 8),
      independentServices: const Duration(milliseconds: 21),
      engagementAnalytics: const Duration(milliseconds: 3),
      desktopServices: Duration.zero,
      total: const Duration(milliseconds: 40),
    );

    AppLogger.instance.event(
      LogEvents.performanceStartupObserved,
      fields: fields,
    );

    expect(fields.length, lessThanOrEqualTo(16));
    final elapsed = fields.values
        .map((value) => int.parse(value.encoded))
        .toList();
    expect(elapsed, everyElement(isNonNegative));
    expect(
      int.parse(fields['totalMs']!.encoded),
      greaterThanOrEqualTo(elapsed.take(4).reduce((a, b) => a > b ? a : b)),
    );
    expect(
      logLines.where(
        (line) => line.contains('event=performance.startup.observed'),
      ),
      hasLength(1),
    );
  });

  test('plan cohort allowlist is closed', () {
    for (final allowed in ['free', 'trial', 'pro', 'unknown']) {
      expect(planCohortValue(allowed), allowed);
    }
    for (final canonicalProPlan in ['promo', 'pro_monthly', 'pro_yearly']) {
      expect(planCohortValue(canonicalProPlan), 'pro');
    }
    expect(planCohortValue('enterprise'), 'unknown');
    expect(planCohortValue(null), 'unknown');
  });

  test('settings snapshot stays shape-safe as fields evolve', () {
    final fields = settingsSnapshotFields(
      syncEnabled: true,
      appLockEnabled: true,
      appLockMode: 'biometric',
      lockOnBackground: true,
      analyticsEnabled: false,
      backupConfigured: true,
      scheduledBackupEnabled: false,
      agentNotificationsEnabled: true,
      agentSemanticMemoryEnabled: false,
      themeMode: 'dark',
      dynamicColorEnabled: true,
      plan: 'trial',
    );

    expect(fields.length, 21);
    final unsafeValue = RegExp(
      r'(?:https?://|(?:^|[\\/])(?:home|users?|var|tmp|data)[\\/]|'
      r'(?:sk-|AIza|ghp_|eyJ)[A-Za-z0-9_.-]{6,})',
      caseSensitive: false,
    );
    for (final entry in fields.entries) {
      final value = entry.value.encoded;
      expect(
        value == 'true' ||
            value == 'false' ||
            RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(value),
        isTrue,
        reason: '${entry.key} must be boolean or token',
      );
      expect(value, isNot(matches(unsafeValue)), reason: entry.key);
    }
  });
}
