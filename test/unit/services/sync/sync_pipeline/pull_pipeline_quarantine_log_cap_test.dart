// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_log.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);

  for (final scenario in [
    'tool_data',
    'conversation_memory',
    'project_memory',
  ]) {
    test(
      '$scenario caps deferred quarantine logs per entity per cycle',
      () async {
        final memory = scenario != 'tool_data';
        final project = scenario == 'project_memory';
        final entity = memory ? 'agent_memory' : 'tool_data';
        final table = memory ? 'sync_agent_memories' : 'sync_tool_data';
        final step = project ? 'deferred_parent' : 'parent-quarantined';
        final f = PullCharacterizationFixture();
        await f.initialize(entity);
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
            () => f.encryption.decryptToolData(
              any(),
              context: any(named: 'context'),
            ),
          ).thenAnswer(decrypt);
        }
        // The fake's canonical projection omits memory conversation references.
        // Supply the actual wire field through its existing projection hook.
        if (memory && !project) {
          f.adapter.selectProjectionTransform = (table, row) =>
              table == 'sync_agent_memories'
              ? {...row, 'conversation_sync_id': 'parent'}
              : row;
        }
        // A malformed parent is quarantined before its children are pulled.
        await f.seed(
          project ? 'sync_folders' : 'sync_conversations',
          'parent',
          5,
          project ? {'name': 42} : {'title': 42},
        );
        for (var i = 0; i < 21; i++) {
          await f.seed(
            table,
            'child-$i',
            10 + i,
            memory
                ? {
                    'memory_uuid': 'uuid-$i',
                    'scope': project ? 'project' : 'conversation',
                    'title': 'private-canary-$i',
                    'summary': 'summary',
                  }
                : {'category': 'category', 'data': 'private-canary-$i'},
            parent: project ? null : 'parent',
            columns: {if (project) 'project_sync_id': 'parent'},
          );
        }
        // A new cycle must get a fresh entity budget too.
        for (var cycle = 0; cycle < 2; cycle++) {
          f.logs.clear();
          final result = await f.pipeline.apply();
          expect(result.success, isTrue, reason: result.error);
          expect(result.pulledCount, 0);
          expect(result.conflictCount, 0);
          final children = result.quarantined
              .where((r) => r.entityType == entity)
              .toList();
          expect(children, hasLength(21));
          for (var i = 0; i < 21; i++) {
            expect(children[i].syncRef, SyncLog.ref('child-$i'));
            expect(children[i].step, step);
            expect(children[i].summary, isNotEmpty);
            expect(
              children[i].serverUpdatedAt,
              PullCharacterizationFixture.epoch.add(Duration(seconds: 10 + i)),
            );
          }
          expect(
            (await f.cursors.getLastSync(entity))!.toUtc(),
            PullCharacterizationFixture.epoch,
          );
          final cursor = await f.cursors.getCursor(entity);
          expect(cursor.version, 1);
          expect(cursor.changeSeq, isNull);
          expect(await f.db.select(f.db.toolData).get(), isEmpty);
          expect(await f.db.select(f.db.agentMemories).get(), isEmpty);
          f.expectEvent('sync.pull.degraded', {
            'entityType': entity,
            'reason': 'row_quarantined',
            'step': project ? step : 'parent_quarantined',
          }, count: 20);
          f.expectEvent('sync.pull.degraded', {
            'entityType': entity,
            'reason': 'quarantine_cap',
            'count': 20,
          });
          final events = f.logs
              .where(
                (line) =>
                    line.contains('event=sync.pull.degraded ') &&
                    line.contains('entityType=$entity '),
              )
              .toList();
          expect(events, hasLength(21));
          expect(events.last, contains('reason=quarantine_cap'));
          expect(f.logs.join('\n'), isNot(contains('private-canary')));
        }
      },
    );
  }
}
