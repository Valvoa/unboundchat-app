// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

/// Real upgrade-path test for migration v42: the no-op enum widening advances
/// the migration ladder without changing existing message data.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v42_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('v41 data survives the v42 enum widening', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Existing chat'));
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: 'Existing answer',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );

    await db.customStatement('PRAGMA user_version = 41');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final message = await (db.select(
      db.messages,
    )..where((table) => table.id.equals(messageId))).getSingle();

    expect(message.content, 'Existing answer');
    expect(message.role, MessageRole.assistant);
    expect(message.status, MessageStatus.sent);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), AppDatabase.currentSchemaVersion);
    await db.close();
  });
}
