// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';

import 'learning_rig.dart';

/// Assistant hub → Memory → Pending reads `watchPendingProposals` (R9c).
Future<void> _stageReplace(LearningRig rig) async {
  await rig.memory.addFromArchive(
    'Uses imperial units.',
    target: HermesMemoryTarget.user,
  );
  await rig.memory.addFromArchive(
    'Likes long answers.',
    target: HermesMemoryTarget.memory,
  );
  rig.model.review
    ..add(
      (_) => toolCall('memory', {
        'action': 'replace',
        'target': 'user',
        'old_text': 'imperial',
        'content': 'Uses metric units.',
      }),
    )
    ..add(
      (_) => toolCall('memory', {
        'action': 'add',
        'target': 'memory',
        'content': 'Ships on Fridays.',
      }),
    )
    ..add((_) => text('Done.'));
  rig.model.live.add((_) => text('Answer.'));
  final parent = await rig.liveTurn('Please help.');
  await rig.coordinator.onTurnFinished(
    turn: parent.scope,
    outcome: parent.withTriggers(memory: true),
    prompt: parent.prompt,
  );
  await rig.coordinator.idle();
}

void main() {
  test(
    'resolved newest 50 jobs do not hide an older pending proposal',
    () async {
      final rig = await LearningRig.create();
      await _stageReplace(rig);
      final original =
          (await rig.coordinator.watchPendingProposals().first).single;
      final result = {
        'actions': [
          original.actions.single.toJson(),
          const LearningAction(
            kind: LearningActionKind.memoryAdded,
            label: 'Added',
          ).toJson(),
        ],
        'resolved': [0],
      };
      for (var i = 0; i < 50; i++) {
        await rig.jobs.insertPending(
          kind: 'memoryReview',
          status: LearningJobStatus.completed,
          result: result,
          now: original.createdAt.add(Duration(seconds: i + 1)),
        );
      }
      final pending = await rig.coordinator.watchPendingProposals().first;
      expect(pending.map((receipt) => receipt.jobUuid), [original.jobUuid]);
      final rows = await rig.jobs.watchStagedMemoryProposals(limit: 1).first;
      expect(rows.map((row) => row.jobUuid), [original.jobUuid]);
      final newest = await rig.jobs.byId(rows.single.id + 50);
      expect(
        jsonDecode(newest.resultJson!),
        result,
        reason: 'Resolution and undo history stay durable',
      );
      await rig.coordinator.undo(pending.single, pending.single.actions.single);
      expect(await rig.coordinator.watchPendingProposals().first, isEmpty);
    },
  );

  test(
    'pending query preserves tolerance for non-object receipt actions',
    () async {
      final rig = await LearningRig.create();
      await _stageReplace(rig);
      final original =
          (await rig.coordinator.watchPendingProposals().first).single;
      final job = (await rig.jobs.byUuid(original.jobUuid))!;
      await rig.jobs.writeResult(job.id, {
        'actions': [
          null,
          'legacy non-object action',
          original.actions.single.toJson(),
        ],
        'resolved': [0, 1],
      });
      final pending = await rig.coordinator.watchPendingProposals().first;
      expect(pending.map((receipt) => receipt.jobUuid), [original.jobUuid]);
      expect(pending.single.actions, hasLength(1));
    },
  );

  test('lists only unresolved staged proposals, from any chat', () async {
    final rig = await LearningRig.create();
    await _stageReplace(rig);

    final pending = await rig.coordinator.watchPendingProposals().first;

    expect(pending, hasLength(1));
    final receipt = pending.single;
    expect(receipt.conversationId, rig.conversationId);
    // The applied add is a normal receipt row, not a pending proposal.
    expect(receipt.actions, hasLength(1));
    expect(
      receipt.actions.single.kind,
      LearningActionKind.memoryProposalStaged,
    );
    final all = await rig.coordinator.watchReceipts(rig.conversationId).first;
    expect(all.single.actions, hasLength(2));
  });

  test('approving from the pending list applies it and clears it', () async {
    final rig = await LearningRig.create();
    await _stageReplace(rig);
    final receipt =
        (await rig.coordinator.watchPendingProposals().first).single;

    await rig.coordinator.approveProposal(receipt, receipt.actions.single);

    expect((await rig.memory.loadState()).userEntries, ['Uses metric units.']);
    expect(await rig.coordinator.watchPendingProposals().first, isEmpty);
  });

  test('discarding from the pending list changes nothing', () async {
    final rig = await LearningRig.create();
    await _stageReplace(rig);
    final receipt =
        (await rig.coordinator.watchPendingProposals().first).single;

    await rig.coordinator.undo(receipt, receipt.actions.single);

    expect((await rig.memory.loadState()).userEntries, [
      'Uses imperial units.',
    ]);
    expect(await rig.coordinator.watchPendingProposals().first, isEmpty);
  });
}
