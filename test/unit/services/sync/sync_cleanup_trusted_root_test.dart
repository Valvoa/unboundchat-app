// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/sync/sync_generation_reconciliation.dart';

void main() {
  for (final linkBelowRoot in [false, true]) {
    test(
      'retired cleanup ${linkBelowRoot ? 'refuses a child link' : 'trusts the app root below a linked ancestor'}',
      () async {
        final temp = await Directory.systemTemp.createTemp('cleanup-alias-');
        addTearDown(() => temp.delete(recursive: true));
        final real = await Directory(p.join(temp.path, 'real')).create();
        final alias = await Link(p.join(temp.path, 'alias')).create(real.path);
        final app = await Directory(p.join(alias.path, 'app')).create();
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final storage = WorkspaceStoragePaths(
          Directory(p.join(app.path, 'workspace_v2', 'guest')),
          isolatedRoot: false,
          trustedAppDataRoot: app,
        );
        const uuid = '11111111-1111-4111-8111-111111111111';
        final blob = File(storage.pathFor(uuid, 1));
        await blob.parent.create(recursive: true);
        await blob.writeAsString('retired');
        final outside = await File(
          p.join(temp.path, 'outside.blob'),
        ).writeAsString('outside bytes');
        if (linkBelowRoot) {
          await blob.delete();
          await Link(blob.path).create(outside.path);
        }
        await db.customStatement(
          'INSERT INTO runtime_v2_file_cleanup_intents (file_uuid) VALUES (?)',
          [uuid],
        );
        Future<void> cleanup() => deleteRetiredWorkspaceCleanupIntents(
          db,
          storage: storage,
          requireCurrent: () {},
        );
        if (linkBelowRoot) {
          await expectLater(cleanup(), throwsA(isA<FormatException>()));
          expect(
            await db.select(db.runtimeV2FileCleanupIntents).get(),
            hasLength(1),
          );
          expect(await Link(blob.path).exists(), isTrue);
        } else {
          await cleanup();
          expect(await blob.exists(), isFalse);
          expect(
            await db.select(db.runtimeV2FileCleanupIntents).get(),
            isEmpty,
          );
        }
        expect(await outside.readAsString(), 'outside bytes');
      },
    );
  }
}
