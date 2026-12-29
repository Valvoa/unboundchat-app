// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';

void main() {
  for (final target in HermesMemoryTarget.values) {
    test(
      'decodes exact ${target.name} undo snapshots without changing contents',
      () {
        const before = ['  First entry\ncontinued  ', '', 'Second entry\n'];
        const after = ['  Changed entry\ncontinued  ', '', 'Second entry\n'];
        final token = MemoryUndoToken(
          target: target,
          before: before,
          after: after,
        );
        final action = LearningAction(
          kind: target == HermesMemoryTarget.memory
              ? LearningActionKind.memoryAdded
              : LearningActionKind.userProfileAdded,
          label: 'Memory updated',
          memoryUndoJson: token.toJson(),
        );
        final change = runtimeLearningChangeFromAction(action);
        expect(change, isNotNull);
        expect(change!.title, target.name.toUpperCase());
        expect(change.before, before.join('\n'));
        expect(change.after, after.join('\n'));
        expect(action.memoryUndoJson, token.toJson());
      },
    );
  }

  for (final removal in [false, true]) {
    test('previews a memory ${removal ? 'removal' : 'addition'}', () {
      final change = runtimeLearningChangeFromAction(
        LearningAction(
          kind: LearningActionKind.memoryAdded,
          label: 'Memory updated',
          memoryUndoJson: MemoryUndoToken(
            target: HermesMemoryTarget.memory,
            before: removal ? ['Old entry'] : [],
            after: removal ? [] : ['New entry'],
          ).toJson(),
        ),
      );
      expect(change, isNotNull);
      expect(change!.before, removal ? 'Old entry' : null);
      expect(change.after, removal ? null : 'New entry');
    });
  }

  test('staged proposals retain their separate operation decoder', () {
    final change = runtimeLearningChangeFromAction(
      const LearningAction(
        kind: LearningActionKind.memoryProposalStaged,
        label: 'Suggested memory',
        proposalJson: {
          'target': 'user',
          'operations': [
            {
              'action': 'replace',
              'old_text': ' Tea ',
              'content': ' Green tea ',
            },
            {'action': 'add', 'content': 'Coffee'},
          ],
        },
      ),
    );
    expect(change!.before, ' Tea ');
    expect(change.after, ' Green tea \nCoffee');
  });
}
