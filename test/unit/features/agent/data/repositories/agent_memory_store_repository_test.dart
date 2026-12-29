// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftMemoryRepository repository;

  setUp(() {
    db = createTestDatabase();
    repository = DriftMemoryRepository(db, SyncQueueManager(db));
  });
  tearDown(() => db.close());

  Future<MemoryWriteOutcome> apply(
    HermesMemoryTarget target,
    List<MemoryOperation> operations, {
    MemoryWriteActor actor = MemoryWriteActor.foregroundAgent,
  }) => repository.apply(
    MemoryToolRequest(target, operations, isBatch: true),
    applier: MemoryBatchApplier(),
    actor: actor,
  );

  test('maps rows, sorts them, and keeps replacement row in place', () async {
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'earlier',
            type: AgentMemoryType.memory,
            title: 'First',
            summary: 'First',
            scope: AgentMemoryScope.global,
            createdAt: Value(DateTime.utc(2020)),
          ),
        );
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'later',
            type: AgentMemoryType.memory,
            title: 'Second',
            summary: 'Second',
            scope: AgentMemoryScope.global,
            createdAt: Value(DateTime.utc(2021)),
          ),
        );
    expect((await repository.loadState()).memoryEntries, ['First', 'Second']);
    final result = await apply(HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('First', 'Changed'),
    ]);
    expect(result.changed, isTrue);
    final rows =
        await (db.select(db.agentMemories)
              ..where((t) => t.isDeleted.equals(false))
              ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
            .get();
    expect(rows.map((row) => row.memoryUuid), ['earlier', 'later']);
    expect(rows.map((row) => row.summary), ['Changed', 'Second']);
  });

  test('a failed write rolls back the whole batch', () async {
    await apply(HermesMemoryTarget.memory, [
      const AddMemoryOperation('One'),
      const AddMemoryOperation('Two'),
    ]);
    await db.customStatement(
      "CREATE TRIGGER reject_second BEFORE UPDATE ON agent_memories "
      "WHEN OLD.summary = 'Two' BEGIN SELECT RAISE(ABORT, 'blocked'); END",
    );
    await expectLater(
      apply(HermesMemoryTarget.memory, [
        const ReplaceMemoryOperation('One', 'Changed one'),
        const ReplaceMemoryOperation('Two', 'Changed two'),
      ]),
      throwsA(isA<Exception>()),
    );
    expect((await repository.loadState()).memoryEntries, ['One', 'Two']);
  });

  test('background delete stages a pinned proposal with zero writes', () async {
    await apply(HermesMemoryTarget.memory, [const AddMemoryOperation('Fact')]);
    final staged = await apply(HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('Fact', 'New fact'),
    ], actor: MemoryWriteActor.backgroundReview);
    expect(staged.changed, isFalse);
    expect(staged.response['proposal_staged'], isTrue);
    expect(staged.stagedProposal!.operations.single['matched_entry'], 'Fact');
    expect((await repository.loadState()).memoryEntries, ['Fact']);
    final approved = await repository.applyProposal(staged.stagedProposal!);
    expect(approved.changed, isTrue);
    expect((await repository.loadState()).memoryEntries, ['New fact']);
  });

  test('stale proposal is refused and undo checks its before image', () async {
    final first = await apply(HermesMemoryTarget.memory, [
      const AddMemoryOperation('First'),
    ]);
    final proposal = await apply(HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('First', 'Second'),
    ], actor: MemoryWriteActor.backgroundReview);
    await apply(HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('First', 'Changed'),
    ]);
    expect(
      (await repository.applyProposal(proposal.stagedProposal!)).changed,
      isFalse,
    );
    final conflict = await repository.undo(
      first.undo!,
      actor: MemoryWriteActor.user,
    );
    expect(conflict.changed, isFalse);
    expect(conflict.response['success'], isFalse);
    expect((await repository.loadState()).memoryEntries, ['Changed']);
  });

  test('approval pins each step of a chained batch', () async {
    await apply(HermesMemoryTarget.memory, [const AddMemoryOperation('First')]);
    final staged = await apply(HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('First', 'Second'),
      const ReplaceMemoryOperation('Second', 'Third'),
    ], actor: MemoryWriteActor.backgroundReview);
    expect(staged.stagedProposal!.operations[1]['matched_entry'], 'Second');
    expect(
      (await repository.applyProposal(staged.stagedProposal!)).changed,
      isTrue,
    );
    expect((await repository.loadState()).memoryEntries, ['Third']);
  });

  test('undo restores entries and sync queue receives new types', () async {
    final result = await apply(HermesMemoryTarget.user, [
      const AddMemoryOperation('User fact'),
    ]);
    expect(isSyncableAgentMemoryType(AgentMemoryType.user), isTrue);
    expect(isSyncableAgentMemoryType(AgentMemoryType.memory), isTrue);
    expect(
      (await db.select(db.syncQueue).get()).single.entityType,
      'agent_memory',
    );
    expect(
      (await db.select(db.agentMemories).get()).single.pendingSync,
      isTrue,
    );
    final undone = await repository.undo(
      result.undo!,
      actor: MemoryWriteActor.user,
    );
    expect(undone.changed, isTrue);
    expect((await repository.loadState()).userEntries, isEmpty);
  });

  test('undo of a removal restores the original entry order', () async {
    await apply(HermesMemoryTarget.memory, [
      const AddMemoryOperation('First'),
      const AddMemoryOperation('Second'),
    ]);
    final removed = await apply(HermesMemoryTarget.memory, [
      const RemoveMemoryOperation('First'),
    ]);
    expect((await repository.loadState()).memoryEntries, ['Second']);
    await repository.undo(removed.undo!, actor: MemoryWriteActor.user);
    expect((await repository.loadState()).memoryEntries, ['First', 'Second']);
  });

  test('one entry over the row limit fails without any row', () async {
    final result = await apply(HermesMemoryTarget.memory, [
      AddMemoryOperation('a' * 2001),
    ]);
    expect(result.response['success'], isFalse);
    expect(result.changed, isFalse);
    expect(await db.select(db.agentMemories).get(), isEmpty);
  });

  test('snapshot honors both switches and private-chat call flags', () async {
    await apply(HermesMemoryTarget.memory, [const AddMemoryOperation('Memo')]);
    await apply(HermesMemoryTarget.user, [const AddMemoryOperation('Person')]);
    final snapshot = await repository.snapshot(
      memoryEnabled: true,
      userProfileEnabled: false,
    );
    expect(snapshot!.memoryBlock, contains('Memo'));
    expect(snapshot.userBlock, isNull);
    // Private chats pass both flags as false at prompt assembly.
    expect(
      await repository.snapshot(
        memoryEnabled: false,
        userProfileEnabled: false,
      ),
      isNull,
    );
  });

  test(
    'undo and proposal conflicts retain a state cause without writes',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftMemoryRepository(db);
      final undo = await repository.undo(
        const MemoryUndoToken(
          target: HermesMemoryTarget.memory,
          before: [],
          after: ['changed'],
        ),
        actor: MemoryWriteActor.user,
      );
      final proposal = await repository.applyProposal(
        const MemoryProposal(
          target: 'memory',
          operations: [
            {'action': 'remove', 'old_text': 'old', 'matched_entry': 'old'},
          ],
          summary: 'test',
        ),
      );
      for (final result in [undo, proposal]) {
        expect(result.response['error_code'], 'tool_state_invalid');
        expect(result.changed, false);
      }
      expect((await repository.loadState()).memoryEntries, isEmpty);
    },
  );

  test(
    'entry limit and applier rejection retain causes without writes',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftMemoryRepository(db);
      for (final (operation, code) in <(MemoryOperation, String)>[
        (AddMemoryOperation(List.filled(2001, 'x').join()), 'too_large'),
        (const RemoveMemoryOperation('absent'), 'not_found'),
      ]) {
        final result = await repository.apply(
          MemoryToolRequest(HermesMemoryTarget.memory, [
            operation,
          ], isBatch: false),
          applier: MemoryBatchApplier(),
          actor: MemoryWriteActor.foregroundAgent,
        );
        expect(result.response['error_code'], code);
        expect(result.changed, false);
        expect((await repository.loadState()).memoryEntries, isEmpty);
      }
    },
  );
}
