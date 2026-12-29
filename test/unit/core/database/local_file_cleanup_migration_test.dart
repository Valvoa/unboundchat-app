// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

void main() {
  test(
    'v68 data survives v69 and the local cleanup ledger has no parents',
    () async {
      final root = await Directory('build').createTemp('cleanup-v69-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/v68.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      await before.customStatement(
        "INSERT INTO conversations(id,title,sync_id) VALUES (1,'retained','c')",
      );
      await before.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status) "
        "VALUES(1,1,'retained','assistant','sent')",
      );
      await before.customStatement(
        "INSERT INTO attachments(message_id,file_path,file_name,type,file_size) "
        "VALUES(1,'/old/attachment','old.bin','document',17)",
      );
      // v68 is exactly the pre-ledger schema; no historical snapshots are
      // rewritten when extending the repository's live-schema fixture pattern.
      await before.customStatement('DROP TABLE local_file_cleanup_intents');
      final snapshot = await before
          .customSelect(
            "SELECT type,name,tbl_name,sql FROM sqlite_master "
            "WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name",
          )
          .get();
      await before.customStatement('PRAGMA user_version = 68');
      await before.close();

      final after = AppDatabase.forTesting(NativeDatabase(file));
      expect((await after.select(after.attachments).getSingle()).fileSize, 17);
      expect(
        (await after.select(after.messages).getSingle()).content,
        'retained',
      );
      expect((await after.select(after.conversations).getSingle()).syncId, 'c');
      expect(
        (await after.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      final upgraded = await after
          .customSelect(
            "SELECT type,name,tbl_name,sql FROM sqlite_master "
            "WHERE name NOT LIKE 'sqlite_%' AND tbl_name != 'local_file_cleanup_intents' "
            "ORDER BY type,name",
          )
          .get();
      expect(upgraded.map((r) => r.data), snapshot.map((r) => r.data));
      expect(
        await after
            .customSelect('PRAGMA foreign_key_list(local_file_cleanup_intents)')
            .get(),
        isEmpty,
      );
      final columns = await after
          .customSelect('PRAGMA table_info(local_file_cleanup_intents)')
          .get();
      expect(columns.map((r) => r.read<String>('name')), [
        'owner_namespace',
        'root_kind',
        'relative_path',
        'created_at',
        'attempt_count',
        'next_attempt_at',
        'last_error_code',
      ]);
      expect(
        columns
            .where((r) => r.read<int>('pk') > 0)
            .map((r) => r.read<String>('name')),
        ['owner_namespace', 'root_kind', 'relative_path'],
      );
      expect(await after.select(after.localFileCleanupIntents).get(), isEmpty);
      await after.customStatement(
        "INSERT INTO local_file_cleanup_intents(owner_namespace,root_kind,relative_path) "
        "VALUES('foreign-owner','attachments','deferred.bin')",
      );
      await after.close();
      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(reopened.close);
      final debt = await reopened
          .select(reopened.localFileCleanupIntents)
          .getSingle();
      expect(debt.relativePath, 'deferred.bin');
      expect(debt.attemptCount, 0);
      expect(debt.lastErrorCode, isNull);
      expect(debt.createdAt, isNotNull);
    },
  );
}
