// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);
  group('conversation pull characterization', () {
    test(
      'mixed page updates, detaches missing folder, and clamps below poison',
      () async {
        final f = PullCharacterizationFixture();
        await f.initialize('conversation');
        final localId = await f.db
            .into(f.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Before',
                syncId: const Value('existing'),
              ),
            );
        Map<String, dynamic> payload(String title) => {
          'title': title,
          'is_agentic': true,
          'is_bookmarked': true,
          'created_at': PullCharacterizationFixture.epoch.toIso8601String(),
          'updated_at': PullCharacterizationFixture.epoch.toIso8601String(),
        };
        await f.seed(
          'sync_conversations',
          'new',
          10,
          payload('private-canary-new'),
        );
        await f.seed('sync_conversations', 'bad', 20, {
          ...payload('private-canary-bad'),
          'agent_settings': 42,
        });
        await f.seed(
          'sync_conversations',
          'existing',
          30,
          payload('private-canary-updated'),
        );
        await f.seed('sync_conversations', 'orphan', 40, {
          ...payload('private-canary-orphan'),
          'folder_sync_id': 'missing-folder',
        });

        final result = await f.pipeline.apply();

        final rows = {
          for (final row in await f.db.select(f.db.conversations).get())
            row.syncId: row,
        };
        expect(rows.keys, unorderedEquals(['existing', 'new', 'orphan']));
        expect(rows['existing']!.id, localId);
        for (final id in ['existing', 'new', 'orphan']) {
          final row = rows[id]!;
          expect(
            row.title,
            'private-canary-${id == 'existing' ? 'updated' : id}',
          );
          expect(row.isAgentic, isTrue);
          expect(row.isBookmarked, isTrue);
          expect(row.folderId, isNull);
          expect(row.localRevision, 1);
          expect(row.pendingSync, isFalse);
          expect(row.isDeleted, isFalse);
        }
        expect(
          rows['existing']!.syncedAt!.toUtc(),
          PullCharacterizationFixture.epoch.add(const Duration(seconds: 30)),
        );
        await f.expectMixedWindow(
          result,
          entity: 'conversation',
          step: 'insert',
          total: 4,
        );
        f.expectEvent('sync.parent_resolution.degraded', {
          'entityType': 'conversation',
          'relation': 'folder',
          'phase': 'create',
        });
        f.expectEvent('sync.entity_apply.trace', {
          'entityType': 'conversation',
          'phase': 'update',
          'revision': 1,
        });
        f.expectEvent('sync.entity_apply.trace', {
          'entityType': 'conversation',
          'phase': 'insert',
          'revision': 1,
        }, count: 2);
      },
    );
  });
}
