// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_workspace_inventory.dart';

void main() {
  test('retained row inventory tolerates pre-mapping workspace schemas', () async {
    final root = await Directory.systemTemp.createTemp('old-workspace-backup-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'old.sqlite'));
    final old = sqlite3.open(file.path);
    old.execute(
      'CREATE TABLE workspace_files ('
      'id INTEGER PRIMARY KEY,file_uuid TEXT,storage_path TEXT,size_bytes INTEGER,'
      'content_hash TEXT,is_deleted INTEGER)',
    );
    old.execute(
      'CREATE TABLE workspace_file_revisions ('
      'id INTEGER PRIMARY KEY,file_id INTEGER,storage_path TEXT,size_bytes INTEGER,'
      'content_hash TEXT)',
    );
    old.execute(
      "INSERT INTO workspace_files VALUES (1,'44444444-4444-4444-8444-444444444444','old.blob',3,NULL,0)",
    );
    old.execute(
      "INSERT INTO workspace_file_revisions VALUES (1,1,'old.blob',3,NULL)",
    );
    old.close();
    await AppDatabase.editBackupSnapshot(file, (database) async {
      final rows = await BackupWorkspaceRow.read(database);
      expect(rows.map((row) => row.key), ['file-1', 'revision-1']);
      expect(rows.every((row) => !row.oldProject && !row.oldAgent), isTrue);
      expect(rows.every((row) => row.fileId == 1), isTrue);
    });
  });

  test(
    'repair exclusion is confined to current and its exact revision',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final id = await database
          .into(database.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: '44444444-4444-4444-8444-444444444444',
              scope: 'home',
              path: 'notes.md',
              name: 'notes.md',
              kind: 'document',
              sizeBytes: 3,
              storagePath: 'current.blob',
              origin: 'user',
              currentRevision: const Value(2),
              syncDisposition: const Value('repairRequired'),
              pendingSync: const Value(true),
            ),
          );
      for (var revision = 1; revision <= 3; revision++) {
        await database
            .into(database.workspaceFileRevisions)
            .insert(
              WorkspaceFileRevisionsCompanion.insert(
                fileId: id,
                revisionNumber: revision,
                storagePath: revision == 3 ? 'other.blob' : 'current.blob',
                sizeBytes: 3,
                actor: 'user',
              ),
            );
      }
      final rows = await BackupWorkspaceRow.read(database);
      expect(rows.where((row) => row.repairRequired).map((row) => row.key), [
        'file-1',
        'revision-2',
      ]);
      expect(rows.where((row) => !row.repairRequired).map((row) => row.key), [
        'revision-1',
        'revision-3',
      ]);
    },
  );

  test(
    'workspace inventory validates exclusions and rejects malformed promises',
    () {
      final bytes = Uint8List.fromList([1, 2, 3]);
      final digest = sha256.convert(bytes).toString();
      final included = BackupWorkspaceEntry(digest: digest, size: 3);
      BackupWorkspaceEntry.validate(
        5,
        {'file-1': included, 'revision-1': included},
        {digest: bytes},
      );
      BackupWorkspaceEntry.validate(5, const {
        'file-1': BackupWorkspaceEntry(digest: null, size: 3),
      }, {});
      for (final entries in [
        {'arbitrary/path': included},
        {'file-1': BackupWorkspaceEntry(digest: digest, size: 2)},
        const {'file-1': BackupWorkspaceEntry(digest: 'not-a-hash', size: 3)},
        const {'file-1': BackupWorkspaceEntry(digest: null, size: -1)},
      ]) {
        expect(
          () => BackupWorkspaceEntry.validate(5, entries, {digest: bytes}),
          throwsA(isA<BackupException>()),
        );
      }
      expect(
        () => BackupWorkspaceEntry.validate(
          4,
          {'file-1': included},
          {digest: bytes},
        ),
        throwsA(isA<BackupException>()),
      );
      expect(() => BackupWorkspaceEntry.parse(null), throwsFormatException);
    },
  );
}
