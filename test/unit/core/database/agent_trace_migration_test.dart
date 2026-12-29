// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

void main() {
  test('v65 upgrade adds private trace storage and preserves chats', () async {
    final root = await Directory('build').createTemp('trace-migration-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/old.sqlite');
    final before = AppDatabase.forTesting(NativeDatabase(file));
    await before.customStatement(
      "INSERT INTO conversations (title) VALUES ('keep this chat')",
    );
    await before.customStatement('DROP TABLE IF EXISTS agent_trace_records');
    await before.customStatement('PRAGMA user_version = 65');
    await before.close();

    final after = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(after.close);
    expect(await after.tableExists('agent_trace_records'), isTrue);
    expect(
      (await after.select(after.conversations).getSingle()).title,
      'keep this chat',
    );
    final columns = await after
        .customSelect('PRAGMA table_info(agent_trace_records)')
        .get();
    expect(
      columns
          .where((row) => row.read<int>('pk') > 0)
          .map((row) => row.read<String>('name')),
      ['run_id', 'seq'],
    );
    final indexes = await after
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='index' "
          "AND tbl_name='agent_trace_records'",
        )
        .get();
    expect(
      indexes.map((row) => row.read<String>('name')),
      containsAll(['idx_agent_trace_conversation', 'idx_agent_trace_at']),
    );
  });
}
