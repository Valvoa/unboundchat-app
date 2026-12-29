// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/sync/sync_conflict_handler.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  late AppDatabase db;
  late SyncConflictHandler handler;
  setUp(() {
    db = createTestDatabase();
    handler = SyncConflictHandler(db);
  });
  tearDown(() => db.close());

  for (final entity in ['conversation', 'message']) {
    test('query failure propagates with diagnostics: $entity', () async {
      final logs = captureServiceFailureLogs();
      await db.customSelect('SELECT 1').get();
      await db.customStatement(
        'ALTER TABLE ${entity == 'conversation' ? 'conversations' : 'messages'} RENAME TO unavailable_rows',
      );
      await expectLater(handler.getAllConflicts(), throwsA(anything));
      expect(
        logs.any(
          (line) =>
              line.contains('event=sync.conflict_load.failed') &&
              line.contains('entity=$entity') &&
              line.contains('errorCode=async_read_failed') &&
              line.contains('errorRuntimeType='),
        ),
        isTrue,
        reason: logs.join('\n'),
      );
    });
  }

  test(
    'structural origins project actual versions, stale IDs use sync ID',
    () async {
      final source = await insertTestConversation(
        db,
        title: 'Actual cloud title',
        syncId: 'source-conversation',
        updatedAt: DateTime.utc(2026, 10, 1),
      );
      final message = await insertTestMessage(
        db,
        conversationId: source.id,
        content: 'Actual cloud message',
        syncId: 'source-message',
      );
      final conversationCopy = await insertTestConversation(
        db,
        title: '[Sync Conflict] old title',
      );
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(conversationCopy.id))).write(
        ConversationsCompanion(
          agentSettings: Value(
            SyncConflictHandler.markConflictMetadata(
              null,
              sourceLocalId: -1,
              sourceSyncId: source.syncId,
            ),
          ),
        ),
      );
      await insertTestMessage(
        db,
        conversationId: source.id,
        content: '[Sync Conflict] old message',
        requestMetadata: SyncConflictHandler.markConflictMetadata(
          null,
          sourceLocalId: -1,
          sourceSyncId: message.syncId,
        ),
      );
      final conflicts = await handler.getAllConflicts();
      expect(conflicts, hasLength(2));
      expect(conflicts[0].remoteTitle, source.title);
      expect(conflicts[0].remoteUpdatedAt, source.updatedAt);
      expect(conflicts[1].remoteTitle, message.content);
      expect(conflicts[1].remoteUpdatedAt, message.createdAt);
    },
  );

  test('missing structural source never fabricates a remote version', () async {
    final logs = captureServiceFailureLogs();
    final copy = await insertTestConversation(
      db,
      title: '[Sync Conflict] private draft',
    );
    await (db.update(
      db.conversations,
    )..where((t) => t.id.equals(copy.id))).write(
      ConversationsCompanion(
        agentSettings: Value(
          SyncConflictHandler.markConflictMetadata(
            null,
            sourceLocalId: -1,
            sourceSyncId: null,
          ),
        ),
      ),
    );
    final conflict = (await handler.getAllConflicts()).single;
    expect(conflict.remoteTitle, isNull);
    expect(conflict.remoteUpdatedAt, isNull);
    expect(logs, contains(contains('state=source_unavailable')));
    expect(logs.join('\n'), isNot(contains('private draft')));
  });
}
