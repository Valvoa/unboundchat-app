// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';

class _Learning extends Fake implements LearningCoordinatorImpl {
  final watched = <int>[];
  final undone = <LearningAction>[];

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) {
    watched.add(conversationId);
    return Stream.value([
      LearningReceipt(
        jobUuid: 'job-1',
        conversationId: conversationId,
        turnRunId: 3,
        status: 'completed',
        actions: const [],
        createdAt: DateTime.utc(2026),
      ),
    ]);
  }

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) async {
    undone.add(action);
  }
}

void main() {
  test(
    'v2 receipt source forwards the conversation and undo to learning',
    () async {
      final learning = _Learning();
      final container = ProviderContainer(
        overrides: [
          agentLearningCoordinatorProvider.overrideWith(
            (ref) async => learning,
          ),
        ],
      );
      addTearDown(container.dispose);
      final source = container.read(runtimeLearningReceiptSourceProvider);
      final receipts = await source.watchReceipts(7).first;
      expect(learning.watched, [7]);
      expect(receipts.single.jobUuid, 'job-1');
      const action = LearningAction(
        kind: LearningActionKind.memoryAdded,
        label: 'Saved memory',
      );
      await source.undo(receipts.single, action);
      expect(learning.undone, [action]);
    },
  );
}
