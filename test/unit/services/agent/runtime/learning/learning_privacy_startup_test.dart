// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/runtime/learning/review_fork_runner.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'learning_rig.dart';

void main() {
  test(
    'closed startup registration leaves queued intent and no live debt',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic answer.'));
      await rig.liveTurn('Synthetic question');
      final barrier = LocalDataWorkAdmissionBarrier(rig.db.localDataIdentity);
      await barrier.closeAndWait();
      var authorityReads = 0;
      final coordinator = rig.buildCoordinator(
        authoritySource: () async {
          authorityReads++;
          return rig.authority;
        },
        registerStartOwner: (cancel, completion) {
          final lease = barrier.acquire(rig.db.localDataIdentity);
          try {
            return barrier.addCloseHook(() {
              cancel();
              return completion;
            });
          } finally {
            lease.release();
          }
        },
      );
      await expectLater(
        coordinator.refine(
          conversationId: rig.conversationId,
          focus: 'Synthetic refinement',
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await coordinator.idle().timeout(const Duration(seconds: 2));
      final queued = await rig.onlyJob();
      expect(queued.status, LearningJobStatus.pending);
      expect(queued.attempts, 0);
      expect(authorityReads, 0);
      expect(rig.model.reviewRequests, isEmpty);
      final fresh = rig.buildCoordinator();
      await fresh.resumePendingJobs();
      await fresh.idle().timeout(const Duration(seconds: 2));
      final settled = await rig.onlyJob();
      expect(settled.id, queued.id);
      expect(settled.attempts, 1);
      expect(settled.status, LearningJobStatus.completed);
      expect(rig.model.reviewRequests, hasLength(1));
    },
  );
  test(
    'terminal write refusal retains auxiliary owner debt and blocks partition drain',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic answer.'));
      await rig.liveTurn('Synthetic question');
      final barrier = LocalDataWorkAdmissionBarrier(rig.db.localDataIdentity);
      final entered = Completer<void>();
      final authority = Completer<LearningRunAuthority?>();
      late Future<void> completion;
      final coordinator = rig.buildCoordinator(
        authoritySource: () {
          entered.complete();
          return authority.future;
        },
        registerStartOwner: (cancel, ownedCompletion) {
          final registration = barrier.acquire(rig.db.localDataIdentity);
          try {
            completion = ownedCompletion;
            return barrier.addCloseHook(() {
              cancel();
              return completion;
            });
          } finally {
            registration.release();
          }
        },
      );
      await coordinator.refine(
        conversationId: rig.conversationId,
        focus: 'Synthetic refinement',
      );
      await entered.future.timeout(const Duration(seconds: 2));
      await rig.db.customStatement('''
      CREATE TRIGGER synthetic_learning_terminal_refusal
      BEFORE UPDATE OF status ON agent_learning_jobs
      WHEN NEW.status IN ('completed', 'failed', 'cancelled')
      BEGIN SELECT RAISE(ABORT, 'synthetic_terminal_refusal'); END
    ''');
      final failedCompletion = expectLater(
        completion,
        throwsA(isA<Exception>()),
      );
      await expectLater(
        barrier.closeAndWait().timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      await failedCompletion;
      await expectLater(coordinator.idle(), throwsA(isA<Exception>()));
      expect((await rig.onlyJob()).status, LearningJobStatus.running);
      expect(rig.model.reviewRequests, isEmpty);
      authority.completeError(StateError('Synthetic late authority failure'));
      await Future<void>.delayed(Duration.zero);
      expect(rig.model.reviewRequests, isEmpty);
    },
  );
  for (final closePartition in [false, true]) {
    test(
      'held auxiliary authority settles ${closePartition ? 'partition closure' : 'user cancellation'} before late error',
      () async {
        final rig = await LearningRig.create();
        rig.model.live.add((_) => text('Synthetic answer.'));
        await rig.liveTurn('Synthetic question');
        final barrier = LocalDataWorkAdmissionBarrier(rig.db.localDataIdentity);
        final entered = Completer<void>();
        final gate = Completer<LearningRunAuthority?>();
        final coordinator = rig.buildCoordinator(
          authoritySource: () {
            entered.complete();
            return gate.future;
          },
          registerStartOwner: (cancel, completion) {
            final registration = barrier.acquire(rig.db.localDataIdentity);
            try {
              return barrier.addCloseHook(() {
                cancel();
                return completion;
              });
            } finally {
              registration.release();
            }
          },
        );
        await coordinator.refine(
          conversationId: rig.conversationId,
          focus: 'Synthetic refinement',
        );
        await entered.future.timeout(const Duration(seconds: 2));
        if (closePartition) {
          await barrier.closeAndWait().timeout(const Duration(seconds: 2));
        } else {
          await coordinator
              .cancelForConversation(rig.conversationId)
              .timeout(const Duration(seconds: 2));
        }
        await coordinator.idle().timeout(const Duration(seconds: 2));
        expect((await rig.onlyJob()).status, LearningJobStatus.cancelled);
        expect(rig.model.reviewRequests, isEmpty);
        gate.completeError(StateError('Synthetic late authority failure'));
        await Future<void>.delayed(Duration.zero);
        expect(rig.model.reviewRequests, isEmpty);
      },
    );
  }
}
