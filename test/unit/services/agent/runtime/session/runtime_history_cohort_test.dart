// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/session_row_codec.dart';

class _ReadMetrics extends QueryInterceptor {
  int rows = 0;
  int maximumRows = 0;
  int contentChars = 0;

  void reset() {
    rows = 0;
    maximumRows = 0;
    contentChars = 0;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    if (statement.contains('agent_session_messages')) {
      rows += result.length;
      maximumRows = math.max(maximumRows, result.length);
      for (final row in result) {
        final content = row['content_json'];
        if (content is String) contentChars += content.length;
      }
    }
    return result;
  }
}

void main() {
  test(
    'visible-answer import leaves a large tool archive outside its repair cohort',
    () async {
      final metrics = _ReadMetrics();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(metrics),
      );
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final runs = AgentRunRepository(db);
      final store = DriftSessionStore(db);
      final chat = await conversations.createConversation(
        title: 'Large historical cohort',
      );
      final answer = (await messages.createMessage(
        conversationId: chat.id,
        content: 'Synthetic visible answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ))!;
      final run = await runs.createRun(
        query: 'Synthetic query',
        title: 'Owned turn',
        runType: 'agent_v2',
        conversationId: chat.id,
        assistantMessageId: answer.id,
      );
      await messages.updateRequestMetadata(
        answer.id,
        jsonEncode({'agentRuntimeVersion': 2, 'agentRunSyncId': run.syncId}),
      );
      final session = await store.openChatSession(chat.id);
      final owned = await store.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(answer.content)],
          turnRunId: run.id,
        ),
      ]);
      const archiveRows = 5000;
      const codec = SessionRowCodec();
      final archivedText = 'x' * 2048;
      await db.batch((batch) {
        batch.insertAll(db.agentSessionMessages, [
          for (var i = 0; i < archiveRows; i++)
            codec.encode(
              session.id,
              i + 2,
              SessionMessageDraft(
                role: SessionRole.tool,
                kind: SessionMessageKind.normal,
                content: [SessionTextPart(archivedText)],
                toolCallId: 'historical-$i',
                toolName: 'read_file',
              ),
            ),
        ]);
      });
      metrics.reset();
      final baseline = await (db.select(
        db.agentSessionMessages,
      )..where((row) => row.sessionId.equals(session.id))).get();
      expect(baseline.length, archiveRows + 1);
      final oldRows = metrics.rows;
      final oldChars = metrics.contentChars;
      metrics.reset();
      final timer = Stopwatch()..start();
      expect(await store.importChatHistory(session.id, chat.id), 0);
      timer.stop();
      expect(metrics.maximumRows, lessThanOrEqualTo(128));
      expect(metrics.rows, lessThanOrEqualTo(128));
      expect(metrics.contentChars, 0);
      final cohortRows = metrics.rows;
      expect(
        (await (db.select(
              db.agentSessionMessages,
            )..where((row) => row.id.equals(owned.single.id))).getSingle())
            .chatMessageId,
        answer.id,
      );
      final toolCount = db.agentSessionMessages.id.count();
      final tools =
          await (db.selectOnly(db.agentSessionMessages)
                ..addColumns([toolCount])
                ..where(
                  db.agentSessionMessages.role.equals('tool') &
                      db.agentSessionMessages.active.equals(true),
                ))
              .getSingle();
      expect(tools.read(toolCount), archiveRows);
      // Fixture measurement contains only counts and elapsed time.
      debugPrint(
        jsonEncode({
          'historyArchiveRows': archiveRows,
          'baselineRows': oldRows,
          'baselineContentChars': oldChars,
          'cohortRows': cohortRows,
          'cohortContentChars': 0,
          'importMicros': timer.elapsedMicroseconds,
        }),
      );
    },
  );
}
