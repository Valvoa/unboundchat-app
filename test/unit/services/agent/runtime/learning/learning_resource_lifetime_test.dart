// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';

import 'learning_rig.dart';

void main() {
  test(
    'fork terminal SQL refusal retains actual learning cleanup owner',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic parent answer'));
      await rig.liveTurn('Synthetic parent request');
      final barrier = LocalDataWorkAdmissionBarrier(rig.db.localDataIdentity);
      final generation = barrier.captureGeneration(rig.db.localDataIdentity);
      late Future<void> completion;
      final coordinator = rig.buildCoordinator(
        registerStartOwner: (cancel, settled) {
          barrier.requireGeneration(rig.db.localDataIdentity, generation);
          final registration = barrier.acquire(rig.db.localDataIdentity);
          try {
            completion = settled;
            return barrier.addCloseHook(() {
              cancel();
              return settled;
            });
          } finally {
            registration.release();
          }
        },
      );
      await rig.db.customStatement('''
      CREATE TRIGGER synthetic_review_terminal_refusal
      BEFORE UPDATE OF status ON agent_runs
      WHEN OLD.run_type='agent_v2_review' AND NEW.status<>'running'
      BEGIN SELECT RAISE(ABORT,'synthetic_review_terminal_refusal'); END
    ''');
      rig.model.review.add((_) => text('Synthetic review answer'));
      await coordinator.refine(conversationId: rig.conversationId);
      // The actual fork model and terminal UPDATE have run. A job-only failed
      // status cannot prove the still-running fork's cleanup was successful.
      await expectLater(completion, throwsA(isA<Exception>()));
      final job = await rig.onlyJob();
      expect(job.status, LearningJobStatus.failed);
      expect(job.reviewRunId, isNotNull);
      expect((await rig.runs.getRun(job.reviewRunId!)).status.name, 'running');
      expect(rig.model.reviewRequests, hasLength(1));
      await expectLater(coordinator.idle(), throwsA(isA<Exception>()));
      await expectLater(
        barrier.closeAndWait(),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(
        () => barrier.open(rig.db.localDataIdentity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
    },
  );

  test(
    'review link is durable before the first model request settles',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic answer.'));
      await rig.liveTurn('Synthetic question');
      final entered = Completer<void>();
      final release = Completer<void>();
      rig.model.review.add((_) async {
        entered.complete();
        await release.future;
        return text('Nothing to save.');
      });
      await rig.coordinator.refine(conversationId: rig.conversationId);
      await entered.future.timeout(const Duration(seconds: 2));
      try {
        final job = await rig.onlyJob();
        expect(job.reviewRunId, isNotNull);
        final run = await rig.runs.getRun(job.reviewRunId!);
        expect(run, isNotNull);
        expect(run.metadata, contains(job.jobUuid));
      } finally {
        release.complete();
        await rig.coordinator.idle();
      }
    },
  );

  test(
    'fork deadline cancels the actual transport and settles the job',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic answer.'));
      await rig.liveTurn('Synthetic question');
      final entered = Completer<void>();
      final release = Completer<void>();
      var transportCancelled = false;
      rig.model.review.add((request) async {
        entered.complete();
        await Future.any<void>([
          release.future,
          request.cancellation!.whenCancel.then<void>((error) {
            transportCancelled = true;
            throw error;
          }),
        ]);
        return text('Late synthetic response.');
      });
      final coordinator = rig.buildCoordinator(
        forkDeadline: const Duration(milliseconds: 20),
      );
      await coordinator.refine(conversationId: rig.conversationId);
      await entered.future.timeout(const Duration(seconds: 2));
      try {
        await coordinator.idle().timeout(const Duration(milliseconds: 500));
        expect(transportCancelled, isTrue);
        expect((await rig.onlyJob()).status, LearningJobStatus.cancelled);
      } finally {
        release.complete();
        await coordinator.cancelForConversation(rig.conversationId);
        await coordinator.idle();
      }
    },
  );
  test(
    'distinct eligible review is admitted after expired fork and late transport join',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic original parent'));
      await rig.liveTurn('Synthetic original history');
      final entered = Completer<void>();
      final release = Completer<void>();
      rig.model.review.add((request) async {
        entered.complete();
        await release.future;
        // This tool call arrives after the deadline; it must never mutate memory.
        return toolCall('memory', {
          'action': 'add',
          'target': 'memory',
          'content': 'Synthetic forbidden late effect',
        });
      });
      final coordinator = rig.buildCoordinator(
        forkDeadline: const Duration(milliseconds: 20),
      );
      final first = await coordinator.refine(
        conversationId: rig.conversationId,
      );
      await entered.future;
      final oldRequest = rig.model.reviewRequests.single;
      try {
        await oldRequest.cancellation!.whenCancel;
        var settled = false;
        final retirement = coordinator.idle().then((_) => settled = true);
        expect(settled, isFalse);
        release.complete();
        await retirement;
        final expired = await rig.onlyJob();
        expect(expired.status, LearningJobStatus.cancelled);
        expect(rig.gateway.invoked, isNot(contains('v2_memory')));
        final originalReviewId = expired.reviewRunId;

        rig.model.live.add((_) => text('Synthetic newly requested parent'));
        final newParent = await rig.liveTurn('Synthetic new history request');
        rig.model.review.add((_) => text('Synthetic eligible review complete'));
        final second = await coordinator.refine(
          conversationId: rig.conversationId,
          focus: 'Synthetic distinct user-requested review',
        );
        expect(second.jobUuid, isNot(first.jobUuid));
        await coordinator.idle();
        final jobs = await rig.db.select(rig.db.agentLearningJobs).get();
        expect(jobs, hasLength(2));
        final newJob = jobs.singleWhere((job) => job.jobUuid == second.jobUuid);
        final oldJob = jobs.singleWhere((job) => job.jobUuid == first.jobUuid);
        expect(oldJob.status, LearningJobStatus.cancelled);
        expect(oldJob.reviewRunId, originalReviewId);
        expect(newJob.turnRunId, newParent.scope.run.id);
        expect(newJob.reviewRunId, isNot(originalReviewId));
        expect(newJob.status, LearningJobStatus.completed);
        expect(rig.model.reviewRequests, hasLength(2));
        expect(rig.gateway.invoked, isNot(contains('v2_memory')));
      } finally {
        if (!release.isCompleted) release.complete();
        await coordinator.cancelForConversation(rig.conversationId);
        await coordinator.idle();
      }
    },
  );
  test(
    'deadline signals cancellation but cannot credit an unjoined transport',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Synthetic answer'));
      await rig.liveTurn('Synthetic question');
      final entered = Completer<void>();
      final dispatched = Completer<void>();
      rig.model.review.add((request) async {
        entered.complete();
        // Models a native/provider operation which does not acknowledge cancel
        // until its original Future finishes, including a late failure.
        await dispatched.future;
        return text('Late response');
      });
      final coordinator = rig.buildCoordinator(
        forkDeadline: const Duration(milliseconds: 20),
      );
      await coordinator.refine(conversationId: rig.conversationId);
      await entered.future.timeout(const Duration(seconds: 2));
      var drained = false;
      final idle = coordinator.idle().then((_) => drained = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(drained, isFalse);
      expect(rig.model.reviewRequests.single.cancellation!.isCancelled, isTrue);
      dispatched.completeError(StateError('Synthetic late transport failure'));
      await idle.timeout(const Duration(seconds: 2));
      expect((await rig.onlyJob()).status, LearningJobStatus.cancelled);
      expect(
        rig.jobs.decodeResult(await rig.onlyJob())['deadlineExceeded'],
        isTrue,
      );
    },
  );

  for (final exhausted in [false, true]) {
    test(
      'tagged older skill effect survives empty latest attempt ${exhausted ? 'at retry exhaustion' : 'on retry'}',
      () async {
        final rig = await LearningRig.create();
        await rig.seedSkill(
          'web-research',
          body: 'Original synthetic guidance.',
        );
        rig.model.live.add((_) => text('Synthetic answer'));
        await rig.liveTurn('Synthetic improvement');
        rig.model.review
          ..add((_) => toolCall('skill_view', {'name': 'web-research'}))
          ..add(
            (_) => toolCall('skill_manage', {
              'operations': [
                {
                  'action': 'patch',
                  'name': 'web-research',
                  'old_string': 'Original synthetic guidance.',
                  'new_string': 'Changed synthetic guidance.',
                },
              ],
            }),
          )
          ..add((_) => text('Synthetic update'));
        await rig.coordinator.refine(conversationId: rig.conversationId);
        await rig.coordinator.idle();
        final job = await rig.onlyJob();
        final oldRun = await rig.runs.getRun(job.reviewRunId!);
        final oldMetadata = rig.runs.decodeMetadata(oldRun.metadata);
        // Persisted crash fixture: a later attempt overwrote the scalar link
        // before any tools, while the older tagged run's SQL effect survives.
        final emptySession = await rig.sessions.createSession(
          kind: AgentSessionKind.review,
          conversationId: rig.conversationId,
        );
        final emptyRun = await rig.runs.createRun(
          query: 'Synthetic retry',
          title: 'Synthetic retry',
          runType: 'agent_v2_review',
          metadata: {...oldMetadata, 'sessionUuid': emptySession.sessionUuid},
        );
        await rig.jobs.setReviewRun(job.id, emptyRun.id);
        await rig.db.customStatement(
          "UPDATE agent_learning_jobs SET status='running', result_json=NULL, attempts=? WHERE id=?",
          [exhausted ? 2 : 1, job.id],
        );
        final restarted = rig.buildCoordinator();
        rig.model.review.add((_) => text('Nothing else to change'));
        await restarted.resumePendingJobs();
        await restarted.idle();
        final result = rig.jobs.decodeResult(await rig.onlyJob());
        expect((result['skillBase'] as Map)['web-research'], 1);
        expect(result['actions'] as List, hasLength(1));
        final receipt =
            (await restarted.watchReceipts(rig.conversationId).first).single;
        expect(receipt.actions.single.versionNumber, 2);
        await restarted.undo(receipt, receipt.actions.single);
        await rig.skills.refresh();
        expect(
          rig.skills.getPackage('web-research')!.body,
          contains('Original synthetic guidance.'),
        );
        if (exhausted) {
          expect((await rig.onlyJob()).status, LearningJobStatus.failed);
        }
      },
    );
  }
}
