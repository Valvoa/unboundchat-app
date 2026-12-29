// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

import 'pull_pipeline_characterization_fixture.dart';

void main() {
  setUpAll(PullCharacterizationFixture.registerFallbacks);
  group('folder pull characterization', () {
    test('mixed flat page updates and clamps below an invalid name', () async {
      final f = PullCharacterizationFixture();
      await f.initialize('folder');
      final localId = await f.db
          .into(f.db.folders)
          .insert(
            FoldersCompanion.insert(
              name: 'Before',
              icon: const Value('old'),
              syncId: const Value('existing'),
            ),
          );
      Map<String, dynamic> payload(String name) => {
        'name': name,
        'icon': 'star',
        'created_at': PullCharacterizationFixture.epoch.toIso8601String(),
        'updated_at': PullCharacterizationFixture.epoch
            .add(const Duration(seconds: 5))
            .toIso8601String(),
      };
      await f.seed('sync_folders', 'new', 10, payload('private-canary-new'));
      await f.seed('sync_folders', 'bad', 20, {'name': 42});
      await f.seed(
        'sync_folders',
        'existing',
        30,
        payload('private-canary-updated'),
      );
      // Folders are roots, not a hierarchy: a legacy/unknown parent field
      // has no effect and must not invent a dependency or quarantine.
      await f.seed('sync_folders', 'orphan', 40, {
        ...payload('private-canary-orphan'),
        'parent_sync_id': 'missing-folder',
      });

      final result = await f.pipeline.apply();

      final rows = {
        for (final row in await f.db.select(f.db.folders).get())
          row.syncId: row,
      };
      expect(rows.keys, unorderedEquals(['existing', 'new', 'orphan']));
      expect(rows['existing']!.id, localId);
      for (final id in ['existing', 'new', 'orphan']) {
        final row = rows[id]!;
        expect(row.name, 'private-canary-${id == 'existing' ? 'updated' : id}');
        expect(row.icon, 'star');
        expect(
          row.updatedAt.toUtc(),
          PullCharacterizationFixture.epoch.add(const Duration(seconds: 5)),
        );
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
        entity: 'folder',
        step: 'insert',
        total: 4,
      );
      f.expectEvent('sync.entity_apply.trace', {
        'entityType': 'folder',
        'phase': 'update',
        'revision': 1,
      });
      f.expectEvent('sync.entity_apply.observed', {
        'entityType': 'folder',
        'phase': 'create',
        'revision': 1,
      }, count: 2);
      f.expectEvent('sync.parent_resolution.degraded', {
        'entityType': 'folder',
      }, count: 0);
    });
  });
}
