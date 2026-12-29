// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

const _marker = 'repair.agent_run_sync_state.v1';

void main() {
  late Directory directory;
  late File file;
  late AppDatabase db;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('one_time_repair_');
    file = File('${directory.path}/test.sqlite');
    db = AppDatabase.forTesting(NativeDatabase(file));
    await db.customSelect('SELECT 1').get();
    // Seed the state of an old database, before this repair had a marker.
    await db.customStatement('DELETE FROM legacy_migration_stash');
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> reopen() async {
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    await db.customSelect('SELECT 1').get();
  }

  Future<void> insertLegacyRun() async {
    final conversation = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Legacy conversation'));
    final message = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversation,
            content: 'Legacy result',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Legacy run',
            query: 'Legacy request',
            status: AgentRunStatus.completed,
            assistantMessageId: Value(message),
          ),
        );
  }

  Future<void> expectMarker() async {
    expect(
      await (db.select(
        db.legacyMigrationStash,
      )..where((row) => row.stashKey.equals(_marker))).getSingleOrNull(),
      isNotNull,
    );
  }

  test('second open leaves re-violated runs unrepaired', () async {
    await insertLegacyRun();
    await reopen();
    expect((await db.select(db.agentRuns).getSingle()).syncId, isNotEmpty);
    final markerAfterRepair = await (db.select(
      db.legacyMigrationStash,
    )..where((row) => row.stashKey.equals(_marker))).getSingleOrNull();

    await db.customStatement(
      'UPDATE agent_runs SET sync_id = NULL, pending_sync = 0, local_revision = 0',
    );
    await reopen();

    expect((await db.select(db.agentRuns).getSingle()).syncId, isNull);
    expect(markerAfterRepair, isNotNull);
    await expectMarker();
  });

  test('restored older database repairs and relinks its message', () async {
    await insertLegacyRun();
    await db.close();
    final backup = await file.copy('${directory.path}/older.sqlite');
    db = AppDatabase.forTesting(NativeDatabase(file));
    await db.customSelect('SELECT 1').get();
    expect((await db.select(db.agentRuns).getSingle()).syncId, isNotEmpty);
    await db.close();

    file = backup;
    db = AppDatabase.forTesting(NativeDatabase(file));
    final run = await db.select(db.agentRuns).getSingle();
    final message = await db.select(db.messages).getSingle();
    expect(run.syncId, isNotEmpty);
    expect(jsonDecode(message.requestMetadata!)['agentRunSyncId'], run.syncId);
    await expectMarker();
  });

  test('placeholder title repair still runs on each open', () async {
    await reopen();
    for (var index = 0; index < 2; index++) {
      final conversation = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'New Chat',
              isAgentic: const Value(true),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation,
              content: 'Give this chat a title $index',
              role: MessageRole.user,
              status: MessageStatus.sent,
            ),
          );
      await reopen();
      expect(
        (await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(conversation))).getSingle()).title,
        'Give this chat a title $index',
      );
    }

    final ordinary = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'New Chat'));
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: ordinary,
            content: 'Leave this title alone',
            role: MessageRole.user,
            status: MessageStatus.sent,
          ),
        );
    // A trigger makes an unnecessary heavy UPDATE observable even when it
    // would match no rows: the missing table is resolved when SQL is prepared.
    await db.customStatement('''
      CREATE TRIGGER reject_title_update BEFORE UPDATE OF title ON conversations
      BEGIN SELECT * FROM missing_title_probe_sentinel; END
    ''');
    await reopen();
    expect(
      (await (db.select(
        db.conversations,
      )..where((row) => row.id.equals(ordinary))).getSingle()).title,
      'New Chat',
    );
    await expectMarker();
  });
}
