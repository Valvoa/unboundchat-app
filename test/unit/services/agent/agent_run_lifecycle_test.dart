// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

class _MockBackgroundStreamingLease extends Mock
    implements BackgroundStreamingLease {}

class _ConsentPersistence extends Mock
    implements AiTransferConsentPersistence {}

final class _RealConsentPersistence implements AiTransferConsentPersistence {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  for (final change in [
    'revoke',
    'reconfigure',
    'foreign identity',
    'missing identity',
  ]) {
    test(
      'captured transfer currentness refuses $change with typed context failure',
      () async {
        final identity = LocalDataIdentity.authenticated(
          'controlled-token-consent',
        );
        final service = AiTransferConsentService(
          identity: identity,
          store: AiTransferConsentStore(_RealConsentPersistence()),
          identityIsCurrent: () => true,
        )..configure('controlled-v1');
        final scope = AiTransferConsentScope(
          destination: 'controlled-local',
          purpose: AiTransferPurpose.agent,
          data: {AiTransferData.text},
          disclosureRevision: 1,
          configurationGeneration: 'controlled-v1',
        );
        expect(await service.approve(service.beginReview(scope)), true);
        final operation = service.beginOperation();
        final token = AgentRunCancellationToken(
          runId: 1,
          syncId: 'controlled-token',
          localDataIdentity: change == 'missing identity'
              ? null
              : change == 'foreign identity'
              ? LocalDataIdentity.authenticated('controlled-other')
              : identity,
          transferOperation: operation,
        );
        try {
          if (change == 'revoke' || change == 'reconfigure') {
            expect(token.requestIsCurrent, true);
            token.requirePrivacyCurrent();
          }
          if (change == 'revoke') await service.revoke(scope: scope);
          if (change == 'reconfigure') service.configure('controlled-v2');
          expect(token.requestIsCurrent, false);
          expect(
            () => token.requirePrivacyCurrent(),
            throwsA(
              isA<AiTransferAdmissionException>().having(
                (failure) => failure.reason,
                'reason',
                AiTransferAdmissionFailure.contextChanged,
              ),
            ),
          );
          expect(
            token.isCancelled,
            false,
            reason: 'Consent refusal does not retire accounting owner',
          );
          expect(token.accountWritesAllowed, true);
        } finally {
          await token.dispose();
          service.close();
        }
      },
    );
  }
  test('unbound non-Apple transfer currentness remains unchanged', () async {
    final token = AgentRunCancellationToken(runId: 1, syncId: 'unbound');
    try {
      expect(token.requestIsCurrent, true);
      token.requirePrivacyCurrent();
    } finally {
      await token.dispose();
    }
  });

  test(
    'parked transfer binding preserves exact current identity and binds once',
    () async {
      final identity = LocalDataIdentity.authenticated('synthetic-binding-a');
      final store = AiTransferConsentStore(_ConsentPersistence());
      final service = AiTransferConsentService(
        identity: identity,
        store: store,
        identityIsCurrent: () => true,
      )..configure('synthetic-config');
      final operation = service.beginOperation(expectedIdentity: identity);
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'binding',
        localDataIdentity: identity,
      );
      token.bindTransferOperation(operation);
      expect(() => token.bindTransferOperation(operation), throwsStateError);
      expect(token.transferOperation, same(operation));
      await token.dispose();
    },
  );

  for (final invalid in [
    'cancelled',
    'foreign identity',
    'stale operation',
    'transfer started',
    'budget started',
    'missing identity',
  ]) {
    test('parked transfer binding refuses $invalid', () async {
      final identity = LocalDataIdentity.authenticated('synthetic-binding-a');
      final store = AiTransferConsentStore(_ConsentPersistence());
      final service = AiTransferConsentService(
        identity: identity,
        store: store,
        identityIsCurrent: () => true,
      )..configure('synthetic-config');
      final operation = service.beginOperation(expectedIdentity: identity);
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'binding',
        localDataIdentity: invalid == 'missing identity'
            ? null
            : invalid == 'foreign identity'
            ? LocalDataIdentity.authenticated('synthetic-binding-b')
            : identity,
      );
      if (invalid == 'cancelled') token.cancel();
      if (invalid == 'stale operation') service.invalidatePendingReviews();
      if (invalid == 'transfer started') {
        expect(token.transferOperation, isNull);
      }
      if (invalid == 'budget started') {
        expect(token.budgetAdmissionReservation, isNull);
      }
      expect(
        () => token.bindTransferOperation(operation),
        invalid == 'cancelled'
            ? throwsA(isA<AgentRunCancelledException>())
            : throwsStateError,
      );
      await token.dispose();
    });
  }

  test('overlapping approval waits keep one lease until both end', () async {
    final lease = _MockBackgroundStreamingLease();
    final waiting = <bool>[];
    when(() => lease.setWaitingForApproval(any())).thenAnswer((call) async {
      waiting.add(call.positionalArguments.single as bool);
    });
    when(
      () => lease.release(showCompletionNotification: false),
    ).thenAnswer((_) async {});
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'run',
      backgroundLease: lease,
    );
    await token.beginBackgroundApprovalWait();
    await token.beginBackgroundApprovalWait();
    await token.endBackgroundApprovalWait();
    expect(waiting, [true, true]);
    expect(token.backgroundLease, same(lease));
    await token.endBackgroundApprovalWait();
    expect(waiting, [true, true, false]);
    verifyNever(() => lease.release(showCompletionNotification: false));
    await token.dispose();
  });

  test('failed background release keeps cleanup retryable', () async {
    final lease = _MockBackgroundStreamingLease();
    when(
      () => lease.release(showCompletionNotification: false),
    ).thenThrow(StateError('stop failed'));
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'run',
      backgroundLease: lease,
    );
    await expectLater(token.releaseBackgroundLease(), throwsStateError);
    expect(token.backgroundLease, same(lease));
    when(
      () => lease.release(showCompletionNotification: false),
    ).thenAnswer((_) async {});
    await token.dispose();
    expect(token.backgroundLease, isNull);
  });

  test('paused streaming lease does not release cost admission', () async {
    final lease = _MockBackgroundStreamingLease();
    var releases = 0;
    var costReleases = 0;
    when(() => lease.release(showCompletionNotification: false)).thenAnswer((
      _,
    ) async {
      releases++;
    });
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'run',
      backgroundLease: lease,
      budgetAdmissionReservation: GenerationAdmissionReservation(
        identity: const LocalDataIdentity.guest(),
        reservationId: 'held',
        release: () => costReleases++,
      ),
    );
    await token.releaseBackgroundLease();
    await token.releaseBackgroundLease();
    expect(releases, 1);
    expect(costReleases, 0);
    expect(token.budgetAdmissionReservation, isNotNull);
    await token.dispose();
    expect(releases, 1);
  });

  test(
    'late background acquisition is released once after cancellation',
    () async {
      final lease = _MockBackgroundStreamingLease();
      var releases = 0;
      var acquisitions = 0;
      when(() => lease.release(showCompletionNotification: false)).thenAnswer((
        _,
      ) async {
        releases++;
      });
      final ready = Completer<void>();
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'run',
        acquireBackgroundLease: () async {
          acquisitions++;
          await ready.future;
          return lease;
        },
      );
      final first = token.resumeBackgroundLease();
      final second = token.resumeBackgroundLease();
      final checked = expectLater(
        first,
        throwsA(isA<AgentRunCancelledException>()),
      );
      expect(identical(first, second), isTrue);
      token.cancel();
      ready.complete();
      await checked;
      await token.dispose();
      expect(acquisitions, 1);
      expect(releases, 1);
    },
  );

  group('AgentIterationAllowance', () {
    test('debits to zero and refuses further work', () {
      final allowance = AgentIterationAllowance(2);
      expect(allowance.tryDebit(), isTrue);
      expect(allowance.remaining, 1);
      expect(allowance.tryDebit(), isTrue);
      expect(allowance.remaining, 0);
      expect(allowance.tryDebit(), isFalse);
      expect(allowance.remaining, 0);
      expect(AgentIterationAllowance(-1).remaining, 0);
    });

    test('overlapping child debits cannot spend the same slot twice', () async {
      final allowance = AgentIterationAllowance(7);
      final results = await Future.wait(
        List.generate(30, (_) async {
          await Future<void>.delayed(Duration.zero);
          return allowance.tryDebit();
        }),
      );
      expect(results.where((spent) => spent), hasLength(7));
      expect(allowance.remaining, 0);
    });

    test('positive extensions restore exhausted capacity', () {
      final allowance = AgentIterationAllowance(0);
      allowance.extend(0);
      allowance.extend(-1);
      expect(allowance.tryDebit(), isFalse);
      allowance.extend(1);
      expect(allowance.tryDebit(), isTrue);
      expect(allowance.tryDebit(), isFalse);
    });

    test('parent and descendants share debits and extensions', () async {
      final parent = AgentRunCancellationToken(
        runId: 1,
        syncId: 'parent',
        initialMaxToolIterations: 2,
      );
      final child = AgentRunCancellationToken(
        runId: 2,
        syncId: 'child',
        initialMaxToolIterations: 1,
        iterationAllowance: parent.iterationAllowance,
      );
      final grandchild = AgentRunCancellationToken(
        runId: 3,
        syncId: 'grandchild',
        initialMaxToolIterations: 1,
        iterationAllowance: child.iterationAllowance,
      );
      expect(parent.iterationAllowance.tryDebit(), isTrue);
      expect(child.iterationAllowance.tryDebit(), isTrue);
      expect(grandchild.iterationAllowance.tryDebit(), isFalse);
      parent.extendIterations(1);
      expect(grandchild.iterationAllowance.tryDebit(), isTrue);
      expect(parent.iterationAllowance.tryDebit(), isFalse);
      await parent.dispose();
      await child.dispose();
      await grandchild.dispose();
    });
  });

  group('AgentRunCancellationToken iteration extension', () {
    test('raises the initial cap cumulatively', () {
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'run-1',
        initialMaxToolIterations: 20,
      );

      expect(token.extendedMaxToolIterations, isNull);
      token.extendIterations(10);
      expect(token.extendedMaxToolIterations, 30);
      token.extendIterations(5);
      expect(token.extendedMaxToolIterations, 35);
    });

    test('ignores non-positive extensions', () {
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'run-1',
        initialMaxToolIterations: 20,
      );

      token.extendIterations(0);
      token.extendIterations(-10);
      expect(token.extendedMaxToolIterations, isNull);
    });
  });

  test(
    'disposing a terminal run releases its active budget admission',
    () async {
      var releaseCount = 0;
      final token = AgentRunCancellationToken(
        runId: 1,
        syncId: 'run-1',
        budgetAdmissionReservation: GenerationAdmissionReservation(
          identity: const LocalDataIdentity.guest(),
          reservationId: 'agent-terminal',
          release: () => releaseCount++,
        ),
      );

      await token.dispose();

      expect(releaseCount, 1);
    },
  );

  group('AgentRunCancellationToken feedback pause', () {
    AgentRunCancellationToken token() =>
        AgentRunCancellationToken(runId: 1, syncId: 'run-1');

    test('a repeat submit for the same pause is alreadySubmitted', () async {
      final run = token();
      expect(run.requestFeedbackPause(), isTrue);

      expect(run.submitFeedback('done'), AgentFeedbackSubmission.accepted);
      expect(
        run.submitFeedback('done'),
        AgentFeedbackSubmission.alreadySubmitted,
      );
      expect(await run.takeFeedback(), 'done');
      // The resumed run cleared the pause; a late tap still answered it.
      expect(
        run.submitFeedback('done'),
        AgentFeedbackSubmission.alreadySubmitted,
      );

      expect(run.requestFeedbackPause(), isTrue);
      expect(run.submitFeedback('next'), AgentFeedbackSubmission.accepted);
      expect(await run.takeFeedback(), 'next');
    });

    test('a run that is not waiting refuses feedback', () async {
      final idle = token();
      expect(idle.submitFeedback('early'), AgentFeedbackSubmission.notWaiting);

      // Cancelling an armed pause nobody awaits yet must not leak an
      // uncaught error, and must not read as an answer.
      final cancelled = token()..requestFeedbackPause();
      cancelled.cancel();
      await pumpEventQueue();
      expect(
        cancelled.submitFeedback('late'),
        AgentFeedbackSubmission.notWaiting,
      );

      final answered = token()..requestFeedbackPause();
      expect(answered.submitFeedback(''), AgentFeedbackSubmission.accepted);
      answered.cancel();
      expect(answered.submitFeedback(''), AgentFeedbackSubmission.notWaiting);

      var writesAllowed = true;
      final fenced = AgentRunCancellationToken(
        runId: 1,
        syncId: 'run-1',
        accountWriteAllowed: (_) => writesAllowed,
      )..requestFeedbackPause();
      writesAllowed = false;
      expect(fenced.submitFeedback(''), AgentFeedbackSubmission.notWaiting);
    });

    test('a withdrawn pause is no longer requested or answerable', () {
      final run = token()..requestFeedbackPause();
      expect(run.isFeedbackPauseRequested, isTrue);

      run.withdrawFeedbackPause();

      expect(run.isFeedbackPauseRequested, isFalse);
      expect(run.submitFeedback(''), AgentFeedbackSubmission.notWaiting);
    });
  });
}
