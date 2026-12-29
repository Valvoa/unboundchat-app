// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);
  for (final memory in [false, true]) {
    final entity = memory ? 'agent_memory' : 'tool_data';
    final table = memory ? 'sync_agent_memories' : 'sync_tool_data';
    test('$entity mixed rows preserve writes, quarantine and cursor', () async {
      final f = await _fixture(memory);
      final parent = await f.db
          .into(f.db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'parent',
              syncId: const Value('parent'),
            ),
          );
      await f.seed('sync_conversations', 'parent', -10, {'title': 'parent'});
      await f.cursors.setLastSync(
        'conversation',
        PullCharacterizationFixture.epoch,
      );
      Map<String, dynamic> payload(String id) => memory
          ? {
              'memory_uuid': 'uuid-$id',
              'scope': 'global',
              'title': 'private-canary-$id',
              'summary': 'summary',
            }
          : {'category': 'category', 'data': 'private-canary-$id'};
      await f.seed(table, 'new', 10, payload('new'), parent: 'parent');
      await f.seed(table, 'bad', 20, {
        ...payload('bad'),
        if (memory) 'memory_uuid': 42 else 'data': 42,
      }, parent: 'parent');
      await f.seed(table, 'later', 30, payload('later'), parent: 'parent');
      final result = await f.pipeline.apply();
      expect(result.success, isTrue, reason: result.error);
      expect(result.pulledCount, 2);
      expect(result.conflictCount, 0);
      expect(result.quarantined, hasLength(1));
      expect(result.quarantined.single.entityType, entity);
      expect(
        result.quarantined.single.step,
        memory ? 'identity-bind' : 'insert',
      );
      if (memory) {
        final rows = await f.db.select(f.db.agentMemories).get();
        expect(rows.map((r) => r.syncId), unorderedEquals(['new', 'later']));
        expect(
          rows.every((r) => r.conversationId == null && !r.pendingSync),
          isTrue,
        );
      } else {
        final rows = await f.db.select(f.db.toolData).get();
        expect(rows.map((r) => r.syncId), unorderedEquals(['new', 'later']));
        expect(
          rows.every((r) => r.conversationId == parent && !r.pendingSync),
          isTrue,
        );
      }
      expect(
        (await f.cursors.getLastSync(entity))!.toUtc(),
        PullCharacterizationFixture.epoch.add(const Duration(seconds: 19)),
      );
      f.expectEvent('sync.entity_pull.trace', {
        'entityType': entity,
        'phase': 'query',
        'mode': 'timestamp',
      });
      f.expectEvent('sync.entity_pull.trace', {
        'entityType': entity,
        'phase': 'complete',
        'pulled': 2,
        'conflicts': 0,
      });
      f.expectEvent('sync.pull.degraded', {
        'entityType': entity,
        'reason': 'row_quarantined',
      });
      expect(f.logs.join('\n'), isNot(contains('private-canary')));
    });

    for (final tombstone in [false, true]) {
      test(
        '$entity preserves pending edits before remote ${tombstone ? 'delete' : 'update'}',
        () async {
          final f = await _fixture(memory);
          final parent = await _parent(f);
          if (memory) {
            await f.db
                .into(f.db.agentMemories)
                .insert(
                  AgentMemoriesCompanion.insert(
                    memoryUuid: 'stable-uuid',
                    type: AgentMemoryType.record,
                    title: 'local title',
                    summary: 'local summary',
                    scope: AgentMemoryScope.global,
                    syncId: const Value('existing'),
                    pendingSync: const Value(true),
                  ),
                );
          } else {
            await f.db
                .into(f.db.toolData)
                .insert(
                  ToolDataCompanion.insert(
                    conversationId: parent,
                    category: 'local',
                    data: 'local data',
                    syncId: const Value('existing'),
                    pendingSync: const Value(true),
                  ),
                );
          }
          await f.seed(
            table,
            'existing',
            10,
            memory
                ? {
                    'memory_uuid': 'stable-uuid',
                    'scope': 'global',
                    'title': 'remote title',
                    'summary': 'remote summary',
                  }
                : {'category': 'remote', 'data': 'remote data'},
            parent: memory ? null : 'parent',
            columns: {'is_deleted': tombstone},
          );
          final result = await f.pipeline.apply();
          expect(result.success, isTrue, reason: result.error);
          expect(result.pulledCount, 1);
          expect(result.conflictCount, 1);
          if (memory) {
            final rows = await f.db.select(f.db.agentMemories).get();
            expect(rows, hasLength(2));
            final winner = rows.singleWhere((r) => r.syncId == 'existing');
            expect(winner.isDeleted, tombstone);
            expect(winner.pendingSync, isFalse);
            expect(winner.title, tombstone ? '' : 'remote title');
            expect(winner.summary, tombstone ? '' : 'remote summary');
            final copy = rows.singleWhere((r) => r.syncId == null);
            expect(copy.summary, 'local summary');
            expect(copy.pendingSync, isTrue);
          } else {
            final rows = await f.db.select(f.db.toolData).get();
            expect(rows, hasLength(tombstone ? 1 : 2));
            final copy = rows.singleWhere((r) => r.syncId == null);
            expect(copy.data, 'local data');
            expect(copy.pendingSync, isTrue);
            if (!tombstone) {
              final winner = rows.singleWhere((r) => r.syncId == 'existing');
              expect(winner.data, 'remote data');
              expect(winner.pendingSync, isFalse);
            }
          }
          f.expectEvent('sync.entity_pull.trace', {
            'entityType': entity,
            'phase': 'complete',
            'pulled': 1,
            'conflicts': 1,
          });
        },
      );
    }
    test(
      '$entity decrypt failure preserves cursor and emits failure event',
      () async {
        final f = await _fixture(memory);
        await _parent(f);
        await f.seed(
          table,
          'bad-key',
          10,
          {},
          parent: memory ? null : 'parent',
        );
        if (memory) {
          when(
            () => f.encryption.decryptAgentMemory(
              any(),
              context: any(named: 'context'),
            ),
          ).thenThrow(const SyncEncryptionException('bad key'));
        } else {
          when(
            () => f.encryption.decryptToolData(
              any(),
              context: any(named: 'context'),
            ),
          ).thenThrow(const SyncEncryptionException('bad key'));
        }
        final result = await f.pipeline.apply();
        expect(result.success, isFalse);
        expect(result.error, contains('passphrase'));
        expect(
          (await f.cursors.getLastSync(entity))!.toUtc(),
          PullCharacterizationFixture.epoch,
        );
        f.expectEvent('sync.row_decryption.degraded', {'entityType': entity});
        f.expectEvent('sync.entity_pull.trace', {
          'entityType': entity,
          'phase': 'complete',
        }, count: 0);
      },
    );
  }
  test('agent memory binds stable UUID before live update', () async {
    final f = await _fixture(true);
    final id = await f.db
        .into(f.db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'stable-uuid',
            type: AgentMemoryType.record,
            title: 'local',
            summary: 'local',
            scope: AgentMemoryScope.global,
          ),
        );
    await f.seed('sync_agent_memories', 'bound', 10, {
      'memory_uuid': 'stable-uuid',
      'scope': 'global',
      'title': 'remote',
      'summary': 'remote',
    });
    final result = await f.pipeline.apply();
    expect(result.success, isTrue, reason: result.error);
    final rows = await f.db.select(f.db.agentMemories).get();
    expect(rows, hasLength(1));
    expect(rows.single.id, id);
    expect(rows.single.syncId, 'bound');
    expect(rows.single.title, 'remote');
    f.expectEvent('sync.entity_apply.trace', {
      'entityType': 'agent_memory',
      'phase': 'identity_repair',
    });
  });
}

Future<PullCharacterizationFixture> _fixture(bool memory) async {
  final f = PullCharacterizationFixture();
  await f.initialize(memory ? 'agent_memory' : 'tool_data');
  Future<Map<String, dynamic>> decrypt(Invocation call) async =>
      f.payloads[(call.positionalArguments.first as EncryptedSyncData)
          .encryptedContent]!;
  if (memory) {
    when(
      () => f.encryption.decryptAgentMemory(
        any(),
        context: any(named: 'context'),
      ),
    ).thenAnswer(decrypt);
  } else {
    when(
      () => f.encryption.decryptToolData(any(), context: any(named: 'context')),
    ).thenAnswer(decrypt);
  }
  return f;
}

Future<int> _parent(PullCharacterizationFixture f) async {
  final id = await f.db
      .into(f.db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'parent',
          syncId: const Value('parent'),
        ),
      );
  await f.seed('sync_conversations', 'parent', -10, {'title': 'parent'});
  await f.cursors.setLastSync(
    'conversation',
    PullCharacterizationFixture.epoch,
  );
  return id;
}
