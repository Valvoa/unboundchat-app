// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() async {
    db = createTestDatabase();
    await db.customSelect('SELECT 1').get();
    // Direct-call tests seed legacy rows after the initial open.
    await db.customStatement('DELETE FROM legacy_migration_stash');
  });

  tearDown(() async {
    await db.close();
  });

  Future<Conversation> insertConversation() {
    return db
        .into(db.conversations)
        .insertReturning(ConversationsCompanion.insert(title: 'Backfill test'));
  }

  Future<Message> insertAssistantMessage(
    int conversationId, {
    String? requestMetadata,
    MessageRole role = MessageRole.assistant,
  }) {
    return db
        .into(db.messages)
        .insertReturning(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: '',
            role: role,
            status: MessageStatus.sent,
            requestMetadata: Value(requestMetadata),
          ),
        );
  }

  Future<AgentRun> insertRun({
    required int messageId,
    AgentRunStatus status = AgentRunStatus.completed,
    String? syncId,
    int localRevision = 0,
    bool pendingSync = false,
    bool isDeleted = false,
  }) {
    return db
        .into(db.agentRuns)
        .insertReturning(
          AgentRunsCompanion.insert(
            assistantMessageId: Value(messageId),
            title: 'Legacy run',
            query: 'Backfill request',
            status: status,
            syncId: Value(syncId),
            localRevision: Value(localRevision),
            pendingSync: Value(pendingSync),
            isDeleted: Value(isDeleted),
          ),
        );
  }

  test('failed repair rolls back and leaves no completion marker', () async {
    final conversation = await insertConversation();
    final message = await insertAssistantMessage(conversation.id);
    await insertRun(messageId: message.id);
    await db.customStatement('''
      CREATE TRIGGER reject_relink BEFORE UPDATE OF request_metadata ON messages
      BEGIN SELECT RAISE(ABORT, 'forced relink failure'); END
    ''');

    await expectLater(
      db.backfillAgentRunSyncState(),
      throwsA(
        predicate<Object>(
          (error) => error.toString().contains('forced relink failure'),
        ),
      ),
    );
    expect((await db.select(db.agentRuns).getSingle()).syncId, isNull);
    expect(
      await (db.select(db.legacyMigrationStash)..where(
            (row) => row.stashKey.equals('repair.agent_run_sync_state.v1'),
          ))
          .get(),
      isEmpty,
    );

    await db.customStatement('DROP TRIGGER reject_relink');
    await db.backfillAgentRunSyncState();
    final run = await db.select(db.agentRuns).getSingle();
    expect(run.syncId, isNotEmpty);
    expect(
      jsonDecode(
        (await db.select(db.messages).getSingle()).requestMetadata!,
      )['agentRunSyncId'],
      run.syncId,
    );
    expect(
      await (db.select(db.legacyMigrationStash)..where(
            (row) => row.stashKey.equals('repair.agent_run_sync_state.v1'),
          ))
          .get(),
      hasLength(1),
    );
  });

  test('second direct call skips re-violated rows', () async {
    final conversation = await insertConversation();
    final message = await insertAssistantMessage(conversation.id);
    await insertRun(messageId: message.id);
    await db.backfillAgentRunSyncState();
    expect((await db.select(db.agentRuns).getSingle()).syncId, isNotEmpty);

    await db.customStatement(
      'UPDATE agent_runs SET sync_id = NULL, pending_sync = 0, local_revision = 0',
    );
    await db.backfillAgentRunSyncState();
    expect((await db.select(db.agentRuns).getSingle()).syncId, isNull);
  });

  test('missing stash table still allows repair', () async {
    final conversation = await insertConversation();
    final message = await insertAssistantMessage(conversation.id);
    await insertRun(messageId: message.id);
    await db.customStatement('DROP TABLE legacy_migration_stash');

    await db.backfillAgentRunSyncState();

    final run = await db.select(db.agentRuns).getSingle();
    expect(run.syncId, isNotEmpty);
    expect(run.pendingSync, isTrue);
    expect(
      jsonDecode(
        (await db.select(db.messages).getSingle()).requestMetadata!,
      )['agentRunSyncId'],
      run.syncId,
    );
  });

  test('guest import stash wipe re-arms the repair', () async {
    final conversation = await insertConversation();
    final message = await insertAssistantMessage(conversation.id);
    await insertRun(messageId: message.id);
    await db.backfillAgentRunSyncState();
    final firstSyncId = (await db.select(db.agentRuns).getSingle()).syncId;
    expect(firstSyncId, isNotEmpty);

    await db.customStatement('DELETE FROM legacy_migration_stash');
    await db.customStatement(
      'UPDATE agent_runs SET sync_id = NULL, pending_sync = 0, local_revision = 0',
    );
    await db.customStatement('UPDATE messages SET request_metadata = NULL');
    await db.backfillAgentRunSyncState();

    final run = await db.select(db.agentRuns).getSingle();
    expect(run.syncId, isNotEmpty);
    expect(run.syncId, isNot(firstSyncId));
    expect(run.pendingSync, isTrue);
    expect(
      jsonDecode(
        (await db.select(db.messages).getSingle()).requestMetadata!,
      )['agentRunSyncId'],
      run.syncId,
    );
    expect(
      await (db.select(db.legacyMigrationStash)..where(
            (row) => row.stashKey.equals('repair.agent_run_sync_state.v1'),
          ))
          .get(),
      hasLength(1),
    );
  });

  test(
    'assigns sync id, flags terminal run, and relinks exactly once',
    () async {
      final conversation = await insertConversation();
      final message = await insertAssistantMessage(conversation.id);
      final run = await insertRun(messageId: message.id);

      await db.backfillAgentRunSyncState();

      final repairedRun = await (db.select(
        db.agentRuns,
      )..where((row) => row.id.equals(run.id))).getSingle();
      final repairedMessage = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(message.id))).getSingle();
      final repairedMetadata =
          jsonDecode(repairedMessage.requestMetadata!) as Map<String, dynamic>;

      expect(repairedRun.syncId, isNotEmpty);
      expect(repairedRun.pendingSync, isTrue);
      expect(repairedRun.localRevision, 1);
      expect(repairedMetadata['agentRunSyncId'], repairedRun.syncId);
      expect(repairedMessage.pendingSync, isTrue);
      expect(repairedMessage.localRevision, 1);

      await db.backfillAgentRunSyncState();

      final secondRun = await (db.select(
        db.agentRuns,
      )..where((row) => row.id.equals(run.id))).getSingle();
      final secondMessage = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(message.id))).getSingle();
      expect(secondRun.syncId, repairedRun.syncId);
      expect(secondRun.localRevision, 1);
      expect(secondMessage.requestMetadata, repairedMessage.requestMetadata);
      expect(secondMessage.localRevision, 1);
    },
  );

  test('replaces malformed message metadata with a valid run link', () async {
    final conversation = await insertConversation();
    final message = await insertAssistantMessage(
      conversation.id,
      requestMetadata: '{malformed',
    );
    await insertRun(
      messageId: message.id,
      syncId: 'run-malformed-metadata',
      localRevision: 1,
    );

    await db.backfillAgentRunSyncState();

    final repaired = await (db.select(
      db.messages,
    )..where((row) => row.id.equals(message.id))).getSingle();
    expect(jsonDecode(repaired.requestMetadata!), {
      'agentRunSyncId': 'run-malformed-metadata',
    });
    expect(repaired.pendingSync, isTrue);
    expect(repaired.localRevision, 1);
  });

  test('leaves non-matching runs and messages untouched', () async {
    final conversation = await insertConversation();

    final activeMessage = await insertAssistantMessage(conversation.id);
    final activeRun = await insertRun(
      messageId: activeMessage.id,
      status: AgentRunStatus.running,
      syncId: 'run-active',
    );

    final linkedMessage = await insertAssistantMessage(
      conversation.id,
      requestMetadata: '{"agentRunSyncId":"existing-link","keep":true}',
    );
    final linkedRun = await insertRun(
      messageId: linkedMessage.id,
      syncId: 'run-newer-but-ignored',
      localRevision: 1,
    );

    final deletedMessage = await insertAssistantMessage(conversation.id);
    final deletedRun = await insertRun(
      messageId: deletedMessage.id,
      syncId: 'run-deleted',
      isDeleted: true,
    );

    final userMessage = await insertAssistantMessage(
      conversation.id,
      role: MessageRole.user,
    );
    await insertRun(
      messageId: userMessage.id,
      syncId: 'run-user-message',
      localRevision: 1,
    );

    await db.backfillAgentRunSyncState();

    final runs = {
      for (final row in await db.select(db.agentRuns).get()) row.id: row,
    };
    final messages = {
      for (final row in await db.select(db.messages).get()) row.id: row,
    };

    expect(runs[activeRun.id]!.pendingSync, isFalse);
    expect(runs[activeRun.id]!.localRevision, 0);
    expect(jsonDecode(messages[activeMessage.id]!.requestMetadata!), {
      'agentRunSyncId': 'run-active',
    });
    expect(messages[activeMessage.id]!.pendingSync, isTrue);

    expect(runs[linkedRun.id]!.pendingSync, isFalse);
    expect(runs[linkedRun.id]!.localRevision, 1);
    expect(
      messages[linkedMessage.id]!.requestMetadata,
      '{"agentRunSyncId":"existing-link","keep":true}',
    );
    expect(messages[linkedMessage.id]!.pendingSync, isFalse);
    expect(messages[linkedMessage.id]!.localRevision, 0);

    expect(runs[deletedRun.id]!.pendingSync, isFalse);
    expect(runs[deletedRun.id]!.localRevision, 0);
    expect(messages[deletedMessage.id]!.requestMetadata, isNull);
    expect(messages[deletedMessage.id]!.pendingSync, isFalse);

    expect(messages[userMessage.id]!.requestMetadata, isNull);
    expect(messages[userMessage.id]!.pendingSync, isFalse);
  });
}
