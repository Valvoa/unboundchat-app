// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);
  group('cost event pull characterization', () {
    test(
      'mixed ledger page keeps existing cost and accepts unresolved references',
      () async {
        final f = PullCharacterizationFixture();
        await f.initialize('cost_event');
        final localId = await f.db
            .into(f.db.costEvents)
            .insert(
              CostEventsCompanion.insert(
                apiKeyHash: 'original-hash',
                modelId: 'original-model',
                cost: 9,
                syncId: const Value('existing'),
                pendingSync: const Value(false),
              ),
            );
        Map<String, dynamic> columns(String id, Object cost) => {
          'api_key_hash': 'remote-hash',
          'model_id': 'remote-model',
          'cost': cost,
          'search_cost': 0.1,
          'prompt_tokens': 11,
          'completion_tokens': 6,
          'generation_id': 'generation-$id',
          'event_created_at': PullCharacterizationFixture.epoch
              .subtract(const Duration(days: 30))
              .toIso8601String(),
        };
        await f.seed(
          'sync_cost_events',
          'new',
          10,
          {},
          columns: columns('new', 0.25),
        );
        await f.seed(
          'sync_cost_events',
          'bad',
          20,
          {},
          columns: columns('bad', -1),
        );
        // The ledger is append-only: an "update" is an already-present row,
        // not permission to overwrite its original cost or metadata.
        await f.seed(
          'sync_cost_events',
          'existing',
          30,
          {},
          columns: columns('existing', 99),
        );
        await f.seed(
          'sync_cost_events',
          'orphan',
          40,
          {},
          columns: {
            ...columns('orphan', 0),
            'conversation_sync_id': 'missing-conversation',
            'message_sync_id': 'missing-message',
          },
        );

        // The shared adapter omits optional cost-event references from its
        // canonical projection. Its existing projection hook supplies the fixed
        // wire row without adding a new interface double.
        f.adapter.selectProjectionTransform = (table, row) =>
            table == 'sync_cost_events' && row['sync_id'] == 'orphan'
            ? {
                ...row,
                'conversation_sync_id': 'missing-conversation',
                'message_sync_id': 'missing-message',
              }
            : row;
        final result = await f.pipeline.apply();

        final rows = {
          for (final row in await f.db.select(f.db.costEvents).get())
            row.syncId: row,
        };
        expect(rows.keys, unorderedEquals(['existing', 'new', 'orphan']));
        final existing = rows['existing']!;
        expect(existing.id, localId);
        expect(existing.cost, 9);
        expect(existing.apiKeyHash, 'original-hash');
        expect(existing.modelId, 'original-model');
        expect(existing.generationId, isNull);
        for (final id in ['new', 'orphan']) {
          final row = rows[id]!;
          expect(row.cost, id == 'new' ? 0.25 : 0);
          expect(row.apiKeyHash, 'remote-hash');
          expect(row.modelId, 'remote-model');
          expect(row.searchCost, 0.1);
          expect(row.promptTokens, 11);
          expect(row.completionTokens, 6);
          expect(row.generationId, 'generation-$id');
          expect(
            row.createdAt.toUtc(),
            PullCharacterizationFixture.epoch.subtract(
              const Duration(days: 30),
            ),
          );
        }
        expect(rows['new']!.conversationSyncId, isNull);
        expect(rows['new']!.messageSyncId, isNull);
        expect(rows['orphan']!.conversationSyncId, 'missing-conversation');
        expect(rows['orphan']!.messageSyncId, 'missing-message');
        expect(rows.values.every((row) => !row.pendingSync), isTrue);
        expect(await f.db.select(f.db.conversations).get(), isEmpty);
        expect(await f.db.select(f.db.messages).get(), isEmpty);
        await f.expectMixedWindow(
          result,
          entity: 'cost_event',
          step: 'lookup',
          total: 2,
        );
        f.expectEvent('sync.parent_resolution.degraded', {
          'entityType': 'cost_event',
        }, count: 0);
      },
    );
  });
}
