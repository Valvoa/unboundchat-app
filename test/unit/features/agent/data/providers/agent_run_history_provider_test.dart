// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late AgentRunRepository repository;
  late ProviderContainer container;

  setUp(() {
    db = createTestDatabase();
    repository = AgentRunRepository(db);
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  test(
    'conversation history stream maps active runs and filters deleted rows',
    () async {
      final conversation = await insertTestConversation(db);
      final other = await insertTestConversation(db, title: 'Other');
      final values = <AsyncValue<List<AgentRunHistoryEntry>>>[];
      final subscription = container.listen(
        agentConversationRunHistoryProvider(conversation.id),
        (_, next) => values.add(next),
        fireImmediately: true,
      );

      await _waitFor(() => _entries(values)?.isEmpty ?? false);
      final run = await repository.createRun(
        query: 'Agent request (24 bytes)',
        title: 'Visible run',
        conversationId: conversation.id,
        metadata: {'queryByteCount': 24},
      );
      await repository.createRun(
        query: 'Other request',
        title: 'Other run',
        conversationId: other.id,
      );
      final deleted = await repository.createRun(
        query: 'Deleted request',
        title: 'Deleted run',
        conversationId: conversation.id,
      );
      await (db.update(db.agentRuns)..where((t) => t.id.equals(deleted.id)))
          .write(const AgentRunsCompanion(isDeleted: Value(true)));

      await _waitFor(() => _entries(values)?.length == 1);
      final entry = _entries(values)!.single;

      expect(entry.id, run.id);
      expect(entry.title, 'Visible run');
      expect(entry.queryByteCount, 24);
      expect(entry.status, AgentRunFeatureStatus.queued);
      subscription.close();
    },
  );

  test(
    'run detail stream exposes bounded continuation metadata safely',
    () async {
      final conversation = await insertTestConversation(db);
      final run = await repository.createRun(
        query: r'C:\Users\example\secret.txt',
        title: 'Child run',
        conversationId: conversation.id,
        metadata: {
          'queryByteCount': 44,
          AgentRunLifecycle.parentRunSyncId: 'parent-sync',
          AgentRunLifecycle.continuationKind:
              AgentRunLifecycle.continuationKindRefine,
          AgentRunLifecycle.refinementSummary:
              'Focus on [local path] and https://example.com/report',
          AgentRunLifecycle.continuationTextByteCount: 88,
          'copiedWorkspaceFileCount': 2,
          'copiedSourceCount': 3,
        },
      );

      final values = <AsyncValue<AgentRunDetailState?>>[];
      final subscription = container.listen(
        agentRunDetailProvider(run.id),
        (_, next) => values.add(next),
        fireImmediately: true,
      );

      await _waitFor(() => _detail(values) != null);
      final detail = _detail(values);
      expect(detail != null, isTrue);
      expect(detail!.querySummary == null, isTrue);
      expect(detail.queryByteCount, 44);
      expect(detail.parentRunSyncId, 'parent-sync');
      expect(detail.isRefinement, isTrue);
      expect(detail.continuationDisplaySummary, contains('[local path]'));
      expect(detail.continuationDisplaySummary, isNot(contains(r'C:\Users')));
      expect(detail.continuationTextByteCount, 88);
      expect(detail.copiedWorkspaceFileCount, 2);
      expect(detail.copiedSourceCount, 3);
      subscription.close();
    },
  );
}

List<AgentRunHistoryEntry>? _entries(
  List<AsyncValue<List<AgentRunHistoryEntry>>> values,
) {
  for (final value in values.reversed) {
    final entries = value.when(
      data: (items) => items,
      error: (_, _) => null,
      loading: () => null,
    );
    if (entries != null) return entries;
  }
  return null;
}

AgentRunDetailState? _detail(List<AsyncValue<AgentRunDetailState?>> values) {
  for (final value in values.reversed) {
    final detail = value.when(
      data: (item) => item,
      error: (_, _) => null,
      loading: () => null,
    );
    if (detail != null) return detail;
  }
  return null;
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition was not met before timeout');
}
