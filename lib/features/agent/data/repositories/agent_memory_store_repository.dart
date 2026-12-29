// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/agent/runtime/contracts/prompt_types.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../domain/memory_store/memory_store.dart';
import '../../domain/runtime/learning_receipt.dart';

enum MemoryWriteActor {
  foregroundAgent,
  backgroundReview,
  explicitReview,
  user,
  migration,
}

/// The before and after entries needed to undo one memory write safely.
class MemoryUndoToken {
  const MemoryUndoToken({
    required this.target,
    required this.before,
    required this.after,
  });

  final HermesMemoryTarget target;
  final List<String> before;
  final List<String> after;

  Map<String, Object?> toJson() => {
    'target': target.name,
    'before': before,
    'after': after,
  };

  factory MemoryUndoToken.fromJson(Map<String, Object?> json) =>
      MemoryUndoToken(
        target: HermesMemoryTarget.values.byName(json['target'] as String),
        before: (json['before'] as List).cast<String>(),
        after: (json['after'] as List).cast<String>(),
      );
}

/// The saved state and tool response from a memory write attempt.
class MemoryWriteOutcome {
  const MemoryWriteOutcome({
    required this.response,
    required this.state,
    required this.changed,
    this.undo,
    this.stagedProposal,
  });

  final Map<String, dynamic> response;
  final MemoryStoreState state;
  final bool changed;
  final MemoryUndoToken? undo;
  final MemoryProposal? stagedProposal;
}

abstract interface class MemoryRepository implements MemorySnapshotSource {
  Future<MemoryStoreState> loadState();
  Future<MemoryWriteOutcome> apply(
    MemoryToolRequest request, {
    required MemoryBatchApplier applier,
    required MemoryWriteActor actor,
    int? runId,
    int? conversationId,
  });

  /// Returns `success: false` and leaves state untouched if the target changed.
  /// Callers must inspect [MemoryWriteOutcome.response] for this conflict.
  Future<MemoryWriteOutcome> undo(
    MemoryUndoToken token, {
    required MemoryWriteActor actor,
  });
  Future<MemoryWriteOutcome> applyProposal(MemoryProposal proposal);
  Future<MemoryWriteOutcome> addFromArchive(
    String text, {
    required HermesMemoryTarget target,
  });
  Stream<MemoryStoreState> watchState();
}

/// The database is the source of truth; every batch reads and writes in one
/// transaction so another turn cannot change the target between those steps.
class DriftMemoryRepository implements MemoryRepository {
  DriftMemoryRepository(this._db, [this._syncQueue]);

  final AppDatabase _db;

  /// An atomic caller must use this exact connection, not merely its namespace.
  bool ownsDatabase(AppDatabase database) => identical(_db, database);

  final SyncQueueManager? _syncQueue;
  static const _uuid = Uuid();

  Expression<bool> _active($AgentMemoriesTable table) =>
      table.isDeleted.equals(false) &
      table.status.equalsValue(AgentMemoryStatus.active) &
      table.scope.equalsValue(AgentMemoryScope.global) &
      (table.type.equalsValue(AgentMemoryType.memory) |
          table.type.equalsValue(AgentMemoryType.user));

  Future<List<AgentMemory>> _rows() =>
      (_db.select(_db.agentMemories)
            ..where(_active)
            ..orderBy([
              (table) => OrderingTerm.asc(table.createdAt),
              (table) => OrderingTerm.asc(table.id),
            ]))
          .get();

  MemoryStoreState _state(List<AgentMemory> rows) => MemoryStoreState(
    memoryEntries: [
      for (final row in rows)
        if (row.type == AgentMemoryType.memory) row.summary,
    ],
    userEntries: [
      for (final row in rows)
        if (row.type == AgentMemoryType.user) row.summary,
    ],
  );

  @override
  Future<MemoryStoreState> loadState() async => _state(await _rows());

  @override
  Stream<MemoryStoreState> watchState() =>
      (_db.select(_db.agentMemories)
            ..where(_active)
            ..orderBy([
              (table) => OrderingTerm.asc(table.createdAt),
              (table) => OrderingTerm.asc(table.id),
            ]))
          .watch()
          .map(_state);

  @override
  Future<FrozenMemorySnapshot?> snapshot({
    required bool memoryEnabled,
    required bool userProfileEnabled,
  }) async {
    if (!memoryEnabled && !userProfileEnabled) return null;
    final state = await loadState();
    return FrozenMemorySnapshot(
      MemoryStoreState(
        memoryEntries: memoryEnabled ? state.memoryEntries : const [],
        userEntries: userProfileEnabled ? state.userEntries : const [],
      ),
    );
  }

  @override
  Future<MemoryWriteOutcome> apply(
    MemoryToolRequest request, {
    required MemoryBatchApplier applier,
    required MemoryWriteActor actor,
    int? runId,
    int? conversationId,
  }) => _db.transaction(() async {
    final rows = await _rows();
    final state = _state(rows);
    final before = state.entriesFor(request.target);
    final result = applier.applyRequest(state, request);
    if (result.response['success'] != true) {
      return MemoryWriteOutcome(
        response: result.response,
        state: state,
        changed: false,
      );
    }
    if (result.state
        .entriesFor(request.target)
        .any((entry) => entry.runes.length > 2000)) {
      return MemoryWriteOutcome(
        response: {
          'success': false,
          'error_code': 'too_large',
          'error':
              'A memory entry cannot exceed 2,000 characters. No operations were applied.',
        },
        state: state,
        changed: false,
      );
    }
    if (actor == MemoryWriteActor.backgroundReview &&
        request.operations.any(
          (operation) =>
              operation is ReplaceMemoryOperation ||
              operation is RemoveMemoryOperation,
        )) {
      final proposal = MemoryProposal(
        target: request.target.name,
        operations: _pinOperations(before, request.operations),
        summary: 'Background review memory change',
      );
      return MemoryWriteOutcome(
        response: {
          'success': true,
          'staged': true,
          'proposal_staged': true,
          'message':
              'Background review may not delete memory entries unattended. The proposed batch was staged for your approval — review it with Memory → Pending (approve to apply, discard to drop).',
        },
        state: state,
        changed: false,
        stagedProposal: proposal,
      );
    }
    final after = result.state.entriesFor(request.target);
    final changed = !_same(before, after);
    if (changed) {
      await _persist(rows, request.target, after, actor: actor, runId: runId);
    }
    return MemoryWriteOutcome(
      response: result.response,
      state: result.state,
      changed: changed,
      undo: changed
          ? MemoryUndoToken(
              target: request.target,
              before: before,
              after: after,
            )
          : null,
    );
  });

  static String? _matched(List<String> entries, String oldText) {
    final exact = entries.where((entry) => entry == oldText).toList();
    if (exact.isNotEmpty) return exact.first;
    final partial = entries.where((entry) => entry.contains(oldText)).toList();
    return partial.length == 1 ? partial.first : null;
  }

  static List<Map<String, Object?>> _pinOperations(
    List<String> before,
    List<MemoryOperation> operations,
  ) {
    final working = [...before];
    final pinned = <Map<String, Object?>>[];
    for (final operation in operations) {
      switch (operation) {
        case AddMemoryOperation(:final content):
          pinned.add({'action': 'add', 'content': content});
          if (!working.contains(content.trim())) working.add(content.trim());
        case ReplaceMemoryOperation(:final oldText, :final content):
          final match = _matched(working, oldText.trim());
          pinned.add({
            'action': 'replace',
            'old_text': oldText,
            'content': content,
            'matched_entry': match,
          });
          if (match != null) working[working.indexOf(match)] = content.trim();
        case RemoveMemoryOperation(:final oldText):
          final match = _matched(working, oldText.trim());
          pinned.add({
            'action': 'remove',
            'old_text': oldText,
            'matched_entry': match,
          });
          if (match != null) working.remove(match);
      }
    }
    return pinned;
  }

  static bool _same(List<String> a, List<String> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((index) => a[index] == b[index]);

  @override
  Future<MemoryWriteOutcome> undo(
    MemoryUndoToken token, {
    required MemoryWriteActor actor,
  }) => _db.transaction(() async {
    final rows = await _rows();
    final state = _state(rows);
    final current = state.entriesFor(token.target);
    if (!_same(current, token.after)) {
      return MemoryWriteOutcome(
        response: {
          'success': false,
          'error_code': 'tool_state_invalid',
          'error': 'Memory changed since this edit. Undo was not applied.',
        },
        state: state,
        changed: false,
      );
    }
    await _persist(
      rows,
      token.target,
      token.before,
      actor: actor,
      restoreDeleted: true,
    );
    return MemoryWriteOutcome(
      response: {'success': true, 'done': true},
      state: state.withEntries(token.target, token.before),
      changed: true,
    );
  });

  @override
  Future<MemoryWriteOutcome> applyProposal(MemoryProposal proposal) =>
      _db.transaction(() async {
        final target = HermesMemoryTarget.values.byName(proposal.target);
        // The approval is valid only for the exact entry shown to the user.
        final state = await loadState();
        final working = [...state.entriesFor(target)];
        for (final operation in proposal.operations) {
          if (operation['action'] == 'add') {
            final content = (operation['content'] as String).trim();
            if (!working.contains(content)) working.add(content);
            continue;
          }
          final pinned = operation['matched_entry'];
          if (pinned is! String ||
              _matched(working, (operation['old_text'] as String).trim()) !=
                  pinned) {
            return MemoryWriteOutcome(
              response: {
                'success': false,
                'error_code': 'tool_state_invalid',
                'error': 'The memory entry changed. Nothing was applied.',
              },
              state: state,
              changed: false,
            );
          }
          if (operation['action'] == 'replace') {
            working[working.indexOf(pinned)] = (operation['content'] as String)
                .trim();
          } else {
            working.remove(pinned);
          }
        }
        return apply(
          MemoryToolRequest.fromJson({
            'target': proposal.target,
            'operations': proposal.operations,
          }),
          applier: MemoryBatchApplier(),
          actor: MemoryWriteActor.user,
        );
      });

  @override
  Future<MemoryWriteOutcome> addFromArchive(
    String text, {
    required HermesMemoryTarget target,
  }) => apply(
    MemoryToolRequest(target, [AddMemoryOperation(text)], isBatch: false),
    applier: MemoryBatchApplier(),
    actor: MemoryWriteActor.user,
  );

  Future<void> _persist(
    List<AgentMemory> allRows,
    HermesMemoryTarget target,
    List<String> after, {
    required MemoryWriteActor actor,
    int? runId,
    bool restoreDeleted = false,
  }) async {
    final rows = allRows.where((row) => row.type.name == target.name).toList();
    final before = rows.map((row) => row.summary).toList();
    // Longest common subsequence anchors unchanged rows. Unmatched spans are
    // paired as replacements, which keeps a replaced row in its old position.
    final lengths = List.generate(
      before.length + 1,
      (_) => List<int>.filled(after.length + 1, 0),
    );
    for (var i = before.length - 1; i >= 0; i--) {
      for (var j = after.length - 1; j >= 0; j--) {
        lengths[i][j] = before[i] == after[j]
            ? 1 + lengths[i + 1][j + 1]
            : lengths[i + 1][j] >= lengths[i][j + 1]
            ? lengths[i + 1][j]
            : lengths[i][j + 1];
      }
    }
    final anchors = <(int, int)>[];
    var i = 0;
    var j = 0;
    while (i < before.length && j < after.length) {
      if (before[i] == after[j]) {
        anchors.add((i, j));
        i++;
        j++;
      } else if (lengths[i + 1][j] >= lengths[i][j + 1]) {
        i++;
      } else {
        j++;
      }
    }
    final actorName = switch (actor) {
      MemoryWriteActor.foregroundAgent => 'agent',
      MemoryWriteActor.backgroundReview ||
      MemoryWriteActor.explicitReview => 'review',
      MemoryWriteActor.user => 'user',
      MemoryWriteActor.migration => 'migration',
    };
    final now = DateTime.now();
    Future<void> update(int index, String text) async {
      final row = rows[index];
      await (_db.update(
        _db.agentMemories,
      )..where((t) => t.id.equals(row.id))).write(
        AgentMemoriesCompanion(
          summary: Value(text),
          title: Value(_title(text)),
          updatedAt: Value(now),
          updatedBy: Value(actorName),
          sourceAgentRunId: Value(runId ?? row.sourceAgentRunId),
          localRevision: Value(row.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
      await _syncQueue?.enqueueAgentMemory(
        agentMemoryId: row.id,
        operation: SyncOperation.update,
      );
    }

    Future<void> remove(int index) async {
      final row = rows[index];
      await (_db.update(
        _db.agentMemories,
      )..where((t) => t.id.equals(row.id))).write(
        AgentMemoriesCompanion(
          isDeleted: const Value(true),
          deletedAt: Value(now),
          deletedBy: Value(actorName),
          updatedAt: Value(now),
          updatedBy: Value(actorName),
          localRevision: Value(row.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
      await _syncQueue?.enqueueAgentMemory(
        agentMemoryId: row.id,
        operation: SyncOperation.delete,
      );
    }

    Future<void> add(String text) async {
      if (restoreDeleted) {
        final deleted =
            await (_db.select(_db.agentMemories)
                  ..where(
                    (table) =>
                        table.type.equalsValue(
                          target == HermesMemoryTarget.memory
                              ? AgentMemoryType.memory
                              : AgentMemoryType.user,
                        ) &
                        table.summary.equals(text) &
                        table.isDeleted.equals(true),
                  )
                  ..orderBy([(table) => OrderingTerm.desc(table.id)])
                  ..limit(1))
                .getSingleOrNull();
        if (deleted != null) {
          await (_db.update(
            _db.agentMemories,
          )..where((table) => table.id.equals(deleted.id))).write(
            AgentMemoriesCompanion(
              isDeleted: const Value(false),
              deletedAt: const Value(null),
              deletedBy: const Value(null),
              updatedAt: Value(now),
              updatedBy: Value(actorName),
              localRevision: Value(deleted.localRevision + 1),
              pendingSync: const Value(true),
            ),
          );
          await _syncQueue?.enqueueAgentMemory(
            agentMemoryId: deleted.id,
            operation: SyncOperation.update,
          );
          return;
        }
      }
      final id = await _db
          .into(_db.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: _uuid.v4(),
              type: target == HermesMemoryTarget.memory
                  ? AgentMemoryType.memory
                  : AgentMemoryType.user,
              title: _title(text),
              summary: text,
              scope: AgentMemoryScope.global,
              sourceKind: Value(
                actor == MemoryWriteActor.user ||
                        actor == MemoryWriteActor.migration
                    ? AgentMemorySourceKind.user
                    : AgentMemorySourceKind.agentRun,
              ),
              sourceAgentRunId: Value(runId),
              createdBy: Value(actorName),
              updatedBy: Value(actorName),
              createdAt: Value(now),
              updatedAt: Value(now),
              localRevision: const Value(1),
              pendingSync: const Value(true),
            ),
          );
      await _syncQueue?.enqueueAgentMemory(
        agentMemoryId: id,
        operation: SyncOperation.create,
      );
    }

    var oldStart = 0;
    var newStart = 0;
    for (final (oldEnd, newEnd) in [
      ...anchors,
      (before.length, after.length),
    ]) {
      final pairCount = (oldEnd - oldStart) < (newEnd - newStart)
          ? oldEnd - oldStart
          : newEnd - newStart;
      for (var offset = 0; offset < pairCount; offset++) {
        await update(oldStart + offset, after[newStart + offset]);
      }
      for (var old = oldStart + pairCount; old < oldEnd; old++) {
        await remove(old);
      }
      for (var next = newStart + pairCount; next < newEnd; next++) {
        await add(after[next]);
      }
      oldStart = oldEnd + 1;
      newStart = newEnd + 1;
    }
  }

  static String _title(String text) =>
      String.fromCharCodes(text.runes.take(80));
}
