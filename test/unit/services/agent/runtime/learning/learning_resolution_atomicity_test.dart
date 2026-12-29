// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';

import 'learning_rig.dart';

Future<LearningReceipt> _seedProposals(LearningRig rig, int count) async {
  await rig.jobs.insertPending(
    kind: 'memoryReview',
    conversationId: rig.conversationId,
    status: LearningJobStatus.completed,
    result: {
      'resolved': <int>[],
      'actions': [
        for (var i = 0; i < count; i++)
          LearningAction(
            kind: LearningActionKind.memoryProposalStaged,
            label: 'Synthetic proposal $i',
            proposalJson: MemoryProposal(
              target: 'memory',
              summary: 'Synthetic addition $i',
              operations: [
                {'action': 'add', 'content': 'Synthetic fact $i'},
              ],
            ).toJson(),
          ).toJson(),
      ],
    },
  );
  return (await rig.coordinator.watchReceipts(rig.conversationId).first).single;
}

void main() {
  test(
    'departing owner waits real receipt SQL then rolls back before commit',
    () async {
      final rig = await LearningRig.create();
      final barrier = LocalDataWorkAdmissionBarrier(rig.db.localDataIdentity);
      var current = true;
      final entered = Completer<void>();
      final release = Completer<void>();
      final completed = Completer<void>();
      final lease = barrier.acquire(rig.db.localDataIdentity);
      final remove = barrier.addCloseHook(() {
        current = false;
        return completed.future;
      });
      lease.release();
      final mutation = rig.jobs.atomicReceipt(
        memory: rig.memory,
        skills: rig.skills,
        requireCurrent: () {
          if (!current) throw const AgentRunCancelledException();
        },
        action: () async {
          await rig.memory.applyProposal(
            const MemoryProposal(
              target: 'memory',
              summary: 'Synthetic change',
              operations: [
                {'action': 'add', 'content': 'Synthetic fact'},
              ],
            ),
          );
          entered.complete();
          await release.future;
        },
      );
      final observed =
          expectLater(
            mutation,
            throwsA(isA<AgentRunCancelledException>()),
          ).whenComplete(() {
            remove();
            completed.complete();
          });
      await entered.future;
      var drained = false;
      final departure = barrier.closeAndWait().then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      release.complete();
      await observed;
      await departure;
      expect((await rig.memory.loadState()).memoryEntries, isEmpty);
    },
  );

  test('receipt transaction refuses stores from another database', () async {
    final first = await LearningRig.create();
    final second = await LearningRig.create();
    var entered = false;
    expect(
      () => first.jobs.atomicReceipt(
        memory: second.memory,
        skills: first.skills,
        requireCurrent: () {},
        action: () async {
          entered = true;
        },
      ),
      throwsStateError,
    );
    expect(entered, isFalse);
  });

  test(
    'concurrent approvals preserve both resolutions and undo tokens',
    () async {
      final rig = await LearningRig.create();
      final receipt = await _seedProposals(rig, 2);
      await Future.wait([
        for (final action in receipt.actions)
          rig.coordinator.approveProposal(receipt, action),
      ]);
      final result = rig.jobs.decodeResult(await rig.onlyJob());
      expect(result['resolved'], unorderedEquals([0, 1]));
      final after =
          (await rig.coordinator.watchReceipts(rig.conversationId).first)
              .single;
      expect(after.actions, hasLength(2));
      expect(
        after.actions.every((action) => action.memoryUndoJson != null),
        isTrue,
      );
      expect((await rig.memory.loadState()).memoryEntries, hasLength(2));
    },
  );

  test(
    'concurrent approval and discard claim the same action exactly once',
    () async {
      final rig = await LearningRig.create();
      final receipt = await _seedProposals(rig, 1);
      var accepted = 0;
      var refused = 0;
      Future<void> observe(Future<void> operation) async {
        try {
          await operation;
          accepted++;
        } on LearningActionException {
          refused++;
        }
      }

      await Future.wait([
        observe(
          rig.coordinator.approveProposal(receipt, receipt.actions.single),
        ),
        observe(rig.coordinator.undo(receipt, receipt.actions.single)),
      ]);
      expect(accepted, 1);
      expect(refused, 1);
      expect(rig.jobs.decodeResult(await rig.onlyJob())['resolved'], [0]);
    },
  );

  test(
    'receipt write refusal rolls back the same-database proposal effect',
    () async {
      final rig = await LearningRig.create();
      final receipt = await _seedProposals(rig, 1);
      await rig.db.customStatement('''
      CREATE TRIGGER synthetic_receipt_refusal
      BEFORE UPDATE OF result_json ON agent_learning_jobs
      BEGIN SELECT RAISE(ABORT, 'synthetic_receipt_refusal'); END
    ''');
      await expectLater(
        rig.coordinator.approveProposal(receipt, receipt.actions.single),
        throwsA(isA<Exception>()),
      );
      expect((await rig.memory.loadState()).memoryEntries, isEmpty);
      expect(rig.jobs.decodeResult(await rig.onlyJob())['resolved'], isEmpty);
      await rig.db.customStatement('DROP TRIGGER synthetic_receipt_refusal');
      await rig.coordinator.approveProposal(receipt, receipt.actions.single);
      expect((await rig.memory.loadState()).memoryEntries, [
        'Synthetic fact 0',
      ]);
    },
  );
}
