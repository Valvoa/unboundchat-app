// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  testWidgets(
    'settled unresolved recovery offers retry without restarting startup',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = Completer<StartupRecoveryResult>();
      var attempts = 0;
      final recovery = StartupRecoveryController(
        deadline: const Duration(seconds: 1),
        attempt: (_) => ++attempts == 1
            ? first.future
            : Future.value(const StartupRecoveryResult.ready()),
      );
      addTearDown(recovery.dispose);
      final owner = StartupWaitController()..observeRecovery(recovery);
      addTearDown(owner.dispose);
      final states = <StartupWaitState>[];
      owner.addListener(() => states.add(owner.state));
      var starts = 0;
      final completion = owner.wait(
        'local_data',
        () {
          starts++;
          unawaited(recovery.retry());
          return recovery.whenReady;
        },
        within: const Duration(seconds: 1),
        onRetry: () => unawaited(recovery.retry()),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(recovery.state.status, StartupRecoveryStatus.unresolved);
      expect(recovery.isBusy, isTrue);
      expect(owner.state, StartupWaitState.slow);

      first.complete(
        const StartupRecoveryResult(StartupRecoveryStatus.unresolved),
      );
      await tester.pump();
      expect(recovery.isBusy, isFalse);
      expect(owner.state, StartupWaitState.failed);
      expect(states.last, StartupWaitState.failed);

      owner.retry();
      await tester.pump();
      expect(await completion, isTrue);
      expect(attempts, 2);
      expect(starts, 1);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_retry.ok'),
            contains('step=local_data'),
          ),
        ),
      );
    },
  );

  testWidgets('exposes retryUnavailable only while recovery carries it', (
    tester,
  ) async {
    final results = [
      const StartupRecoveryResult(
        StartupRecoveryStatus.unresolved,
        retryUnavailable: true,
      ),
      const StartupRecoveryResult(StartupRecoveryStatus.unresolved),
      const StartupRecoveryResult.ready(),
    ];
    var attempts = 0;
    final recovery = StartupRecoveryController(
      deadline: const Duration(seconds: 1),
      attempt: (_) async => results[attempts++],
    );
    addTearDown(recovery.dispose);
    final owner = StartupWaitController()..observeRecovery(recovery);
    addTearDown(owner.dispose);
    expect(owner.retryUnavailable, isFalse);
    final completion = owner.wait(
      'local_data',
      () {
        unawaited(recovery.retry());
        return recovery.whenReady;
      },
      within: const Duration(seconds: 1),
      onRetry: () => unawaited(recovery.retry()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(owner.state, StartupWaitState.failed);
    expect(owner.attempt, 1);
    expect(owner.retryUnavailable, isTrue);

    owner.retry();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(owner.state, StartupWaitState.failed);
    expect(owner.retryUnavailable, isFalse);

    owner.retry();
    await tester.pump();
    expect(await completion, isTrue);
    expect(attempts, 3);
    expect(owner.retryUnavailable, isFalse);
  });

  test('a retry timeout is unknown rather than a failed retry', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final owner = StartupWaitController();
    addTearDown(owner.dispose);
    var calls = 0;
    final completion = owner.wait<void>('local_data', () async {
      calls++;
      if (calls == 1) {
        throw StateError('synthetic startup failure');
      }
      if (calls == 2) {
        throw TimeoutException('synthetic startup timeout');
      }
    });
    await Future<void>.delayed(Duration.zero);
    owner.retry();
    await Future<void>.delayed(Duration.zero);
    expect(owner.state, StartupWaitState.failed);
    expect(owner.attempt, 2);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.startup_retry.timed_out'),
          contains('attempt=2'),
          contains('errorCode=operation_timed_out'),
          contains('errorRuntimeType=TimeoutException'),
        ),
      ),
    );
    expect(
      logs.where((line) => line.contains('event=ui.startup_retry.failed')),
      isEmpty,
    );
    owner.retry();
    await completion;
  });

  test(
    'failed retry retains count and changed reason before a successful retry',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = StartupWaitController();
      addTearDown(owner.dispose);
      var calls = 0;
      final completion = owner.wait('local_data', () async {
        calls++;
        if (calls <= 2) {
          throw DatabaseEncryptionException(
            'synthetic failure',
            reason: calls == 1
                ? DatabaseEncryptionReason.missingKey
                : DatabaseEncryptionReason.decryptFailed,
          );
        }
      });
      await Future<void>.delayed(Duration.zero);
      expect(owner.state, StartupWaitState.failed);
      expect(owner.attempt, 1);
      expect(owner.errorCode, 'missing_key');
      owner.retry();
      await Future<void>.delayed(Duration.zero);
      expect(owner.state, StartupWaitState.failed);
      expect(owner.attempt, 2);
      expect(owner.errorCode, 'decrypt_failed');
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_retry.failed'),
            contains('reason=decrypt_failed'),
            contains('attempt=2'),
            contains('errorRuntimeType=ApplicationError'),
          ),
        ),
      );
      owner.retry();
      await completion;
      expect(calls, 3);
      expect(owner.attempt, 3);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_retry.ok'),
            contains('step=local_data'),
            contains('attempt=3'),
            contains('elapsedMs='),
          ),
        ),
      );
    },
  );
}
