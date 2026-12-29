// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';

void main() {
  testWidgets('launch in background starts one attempt on foreground', (
    tester,
  ) async {
    var calls = 0;
    final owner = StartupRecoveryController(
      attempt: (_) async {
        calls++;
        return const StartupRecoveryResult.ready();
      },
    );
    owner.setForeground(false);
    unawaited(owner.retry());
    await tester.pump();
    expect(calls, 0);
    owner.setForeground(true);
    await tester.pump();
    expect(calls, 1);
    expect(owner.isReady, isTrue);
    owner.dispose();
  });

  testWidgets('readiness gates consumers until full completion', (
    tester,
  ) async {
    final pending = Completer<StartupRecoveryResult>();
    final owner = StartupRecoveryController(
      deadline: const Duration(seconds: 1),
      attempt: (_) => pending.future,
    );
    var consumers = 0;
    unawaited(
      owner.whenReady.then((ready) {
        if (ready) consumers++;
      }),
    );
    unawaited(owner.retry());
    await tester.pump(const Duration(seconds: 2));
    owner.pause();
    await tester.pump();
    expect(consumers, 0);
    pending.complete(const StartupRecoveryResult.ready());
    await tester.pump();
    expect(consumers, 1);
    owner.dispose();
  });

  testWidgets('new identity cannot inherit the retired readiness wait', (
    tester,
  ) async {
    final oldReply = Completer<StartupRecoveryResult>();
    final newReply = Completer<StartupRecoveryResult>();
    final oldOwner = StartupRecoveryController(attempt: (_) => oldReply.future);
    final newOwner = StartupRecoveryController(attempt: (_) => newReply.future);
    var oldConsumers = 0;
    var newConsumers = 0;
    bool? oldReadiness;
    unawaited(
      oldOwner.whenReady.then((ready) {
        oldReadiness = ready;
        if (ready) oldConsumers++;
      }),
    );
    unawaited(
      newOwner.whenReady.then((ready) {
        if (ready) newConsumers++;
      }),
    );
    unawaited(oldOwner.retry());
    oldOwner.invalidate();
    unawaited(newOwner.retry());
    oldReply.complete(const StartupRecoveryResult.ready());
    await tester.pump();
    expect(oldReadiness, isFalse);
    expect(oldConsumers, 0);
    expect(newConsumers, 0);
    newReply.complete(const StartupRecoveryResult.ready());
    await tester.pump();
    expect(newConsumers, 1);
    oldOwner.dispose();
    newOwner.dispose();
  });

  testWidgets('retiring from a state listener never invokes old dependencies', (
    tester,
  ) async {
    var calls = 0;
    final owner = StartupRecoveryController(
      attempt: (_) async {
        calls++;
        return const StartupRecoveryResult.ready();
      },
    );
    owner.addListener(owner.invalidate);
    unawaited(owner.retry());
    await tester.pump();
    expect(calls, 0);
    expect(owner.isReady, isFalse);
    owner.dispose();
  });

  testWidgets('deadline retains live ownership and late success can finish', (
    tester,
  ) async {
    final pending = Completer<StartupRecoveryResult>();
    var calls = 0;
    final owner = StartupRecoveryController(
      deadline: const Duration(seconds: 1),
      attempt: (_) {
        calls++;
        return pending.future;
      },
    );
    final first = owner.retry();
    expect(identical(first, owner.retry()), isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(owner.state.status, StartupRecoveryStatus.unresolved);
    expect(owner.isBusy, isTrue);
    unawaited(owner.retry());
    owner.pause();
    unawaited(owner.retry());
    expect(calls, 1);
    pending.complete(const StartupRecoveryResult.ready());
    await tester.pump();
    expect(owner.isReady, isTrue);
    expect(owner.isBusy, isFalse);
    owner.dispose();
  });

  testWidgets(
    'attempt tokens retire after each poll and settlement outlives timeout',
    (tester) async {
      final replies = <Completer<StartupRecoveryResult>>[];
      final attempts = <StartupRecoveryAttempt>[];
      final owner = StartupRecoveryController(
        deadline: const Duration(seconds: 1),
        clock: tester.binding.clock.now,
        attempt: (attempt) {
          attempts.add(attempt);
          final reply = Completer<StartupRecoveryResult>();
          replies.add(reply);
          return reply.future;
        },
      );
      unawaited(owner.retry());
      var settled = false;
      unawaited(owner.whenSettled.then((_) => settled = true));
      await tester.pump(const Duration(seconds: 2));
      expect(settled, isFalse);
      replies.first.complete(
        const StartupRecoveryResult(
          StartupRecoveryStatus.retrying,
          retryDelay: Duration(seconds: 1),
        ),
      );
      await tester.pump();
      expect(settled, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(attempts, hasLength(2));
      expect(attempts.first.isCurrent(), isFalse);
      expect(attempts.last.isCurrent(), isTrue);
      replies.last.complete(const StartupRecoveryResult.ready());
      await tester.pump();
      owner.dispose();
    },
  );

  testWidgets('one day timer respects pause, foreground and server delay', (
    tester,
  ) async {
    var calls = 0;
    final owner = StartupRecoveryController(
      clock: tester.binding.clock.now,
      attempt: (_) async {
        calls++;
        return const StartupRecoveryResult(
          StartupRecoveryStatus.retrying,
          retryDelay: Duration(days: 1),
        );
      },
    );
    unawaited(owner.retry());
    await tester.pump();
    expect(owner.hasScheduledRetry, isTrue);
    unawaited(owner.retry());
    expect(calls, 1);
    owner.setForeground(false);
    expect(owner.hasScheduledRetry, isFalse);
    await tester.pump(const Duration(hours: 12));
    owner.setForeground(true);
    expect(owner.hasScheduledRetry, isTrue);
    owner.pause();
    owner.setForeground(false);
    owner.setForeground(true);
    await tester.pump(const Duration(days: 2));
    expect(calls, 1);
    expect(owner.hasScheduledRetry, isFalse);
    unawaited(owner.retry());
    await tester.pump();
    expect(calls, 2);
    expect(owner.hasScheduledRetry, isTrue);
    owner.dispose();
    await tester.pump(const Duration(days: 3));
    expect(calls, 2);
  });

  for (final dispose in [false, true]) {
    for (final fails in [false, true]) {
      testWidgets('late settlement inert: dispose=$dispose error=$fails', (
        tester,
      ) async {
        final pending = Completer<StartupRecoveryResult>();
        late StartupRecoveryAttempt attempt;
        final owner = StartupRecoveryController(
          attempt: (value) {
            attempt = value;
            return pending.future;
          },
        );
        unawaited(owner.retry());
        await tester.pump();
        if (dispose) {
          owner.dispose();
        } else {
          owner.invalidate();
        }
        expect(owner.epoch, greaterThan(1));
        expect(attempt.isCurrent(), isFalse);
        if (fails) {
          pending.completeError(StateError('late'));
        } else {
          pending.complete(const StartupRecoveryResult.ready());
        }
        await tester.pump();
        expect(owner.isReady, isFalse);
        expect(owner.hasScheduledRetry, isFalse);
        if (!dispose) owner.dispose();
      });
    }
  }

  for (final reason in [
    StartupRecoveryPausedReason.inventoryUnqualified,
    StartupRecoveryPausedReason.automaticRetriesExhausted,
  ]) {
    testWidgets(
      'server pause $reason needs manual retry with one-shot intent',
      (tester) async {
        final requests = <bool>[];
        final owner = StartupRecoveryController(
          clock: tester.binding.clock.now,
          attempt: (attempt) async {
            requests.add(attempt.retryHermesCleanup);
            if (requests.length == 1) {
              return StartupRecoveryResult(
                StartupRecoveryStatus.paused,
                pausedReason: reason,
              );
            }
            return const StartupRecoveryResult(
              StartupRecoveryStatus.retrying,
              retryDelay: Duration(seconds: 5),
            );
          },
        );
        unawaited(owner.retry());
        await tester.pump();
        owner.setForeground(false);
        owner.setForeground(true);
        await tester.pump(const Duration(days: 2));
        expect(requests, [false]);
        unawaited(owner.retry());
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(requests, [
          false,
          reason == StartupRecoveryPausedReason.automaticRetriesExhausted,
          false,
        ]);
        owner.dispose();
      },
    );
  }
}
