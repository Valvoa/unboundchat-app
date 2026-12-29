// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  test(
    'whole-word SQL score keeps an older match inside the 200 rows',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentMemoryRepository(db);
      final older = await repository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.decision,
          title: 'foo',
          summary: 'Exact word.',
          scope: AgentMemoryScope.global,
        ),
      );
      final base = DateTime.utc(2026, 9, 8);
      await (db.update(db.agentMemories)
            ..where((row) => row.id.equals(older.id)))
          .write(AgentMemoriesCompanion(updatedAt: Value(base)));
      for (var i = 0; i < AgentMemoryLimits.maxListLimit; i++) {
        final recent = await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.record,
            title: 'foobar $i',
            summary: 'Unrelated.',
            scope: AgentMemoryScope.global,
          ),
        );
        await (db.update(
          db.agentMemories,
        )..where((row) => row.id.equals(recent.id))).write(
          AgentMemoriesCompanion(
            updatedAt: Value(base.add(Duration(minutes: i + 1))),
          ),
        );
      }

      final matches = await repository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 1),
        relevanceQuery: 'foo',
      );
      expect(matches.map((entry) => entry.title), ['foo']);
    },
  );

  test(
    'SQL word boundaries agree with Unicode and punctuation ranking',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentMemoryRepository(db);
      for (final title in ['приветствие', 'привет!', 'foobar', '(foo)']) {
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.record,
            title: title,
            summary: 'Unrelated.',
            scope: AgentMemoryScope.global,
          ),
        );
      }

      final cyrillic = await repository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 1),
        relevanceQuery: 'привет',
      );
      expect(cyrillic.map((entry) => entry.title), ['привет!']);
      final latin = await repository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 1),
        relevanceQuery: 'foo',
      );
      expect(latin.map((entry) => entry.title), ['(foo)']);
    },
  );

  test(
    'SQL keeps CJK bigrams inside a run and single characters whole',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentMemoryRepository(db);
      for (final title in ['東京都', '東京', '東']) {
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.record,
            title: title,
            summary: 'Unrelated.',
            scope: AgentMemoryScope.global,
          ),
        );
      }

      final bigram = await repository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 2),
        relevanceQuery: '東京',
      );
      expect(bigram.map((entry) => entry.title), containsAll(['東京都', '東京']));
      final single = await repository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 1),
        relevanceQuery: '東',
      );
      expect(single.map((entry) => entry.title), ['東']);
    },
  );

  test('SQL finds a two-letter bigram from a mixed-script word', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = AgentMemoryRepository(db);
    await repository.createApprovedMemory(
      const AgentMemoryDraft(
        type: AgentMemoryType.record,
        title: 'ab字',
        summary: 'Unrelated.',
        scope: AgentMemoryScope.global,
      ),
    );

    final matches = await repository.hydrateForAgent(
      const AgentMemoryHydrationScope.global(),
      const AgentMemoryHydrationLimits(limit: 1),
      relevanceQuery: 'ab漢',
    );
    expect(matches.map((entry) => entry.title), ['ab字']);
  });
}
