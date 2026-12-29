// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import '../../../../../helpers/test_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/session_tail_repair.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Gateway extends Fake implements RuntimeCapabilityGateway {}

void main() {
  test(
    'restart repairs tools before attaching and acknowledging a scheduled pair',
    () async {
      final root = await Directory('build').createTemp('delivery-recovery-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/app.sqlite');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      await db.customStatement(
        "INSERT INTO conversations(id,title) VALUES(1,'chat')",
      );
      await db.customStatement(
        "INSERT INTO agent_schedule_jobs(id,job_uuid,prompt,schedule_expr,schedule_kind,time_zone) VALUES(1,'00000000-0000-0000-0000-000000000001','prompt','every 1h','interval','UTC')",
      );
      await db.customStatement(
        "INSERT INTO agent_schedule_occurrences(id,job_id,due_at,status) VALUES(1,1,100,'completed')",
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status) VALUES(1,1,'output','assistant','sent')",
      );
      final store = DriftSessionStore(db);
      final chat = await store.openChatSession(1);
      await store.append(chat.id, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(
              id: 'pending',
              name: 'read_file',
              argumentsJson: '{}',
            ),
          ],
        ),
      ]);
      await store.enqueueScheduledDelivery(
        sessionId: chat.id,
        occurrenceId: 1,
        messageId: 1,
        prompt: 'prompt',
        output: 'output',
      );
      expect(
        (await db.select(db.agentScheduledDeliveries).getSingle()).attachedAt,
        isNull,
      );
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      final restarted = DriftSessionStore(db);
      await restarted.importChatHistory(chat.id, 1);
      expect(await restarted.activeMessages(chat.id), hasLength(1));
      final repaired = await SessionTailRepair(
        restarted,
      ).repair(chat.id, _Gateway());
      expect(repaired.first.toolCallId, 'pending');
      expect(repaired.first.effect, SessionEffect.unknown);
      final rows = await restarted.activeMessages(chat.id);
      expect(rows.map((r) => r.role), [
        SessionRole.assistant,
        SessionRole.tool,
        SessionRole.notice,
        SessionRole.user,
        SessionRole.assistant,
      ]);
      expect(rows.last.text, 'output');
      expect(
        (await db.select(db.agentScheduledDeliveries).getSingle()).attachedAt,
        isNotNull,
      );
      await restarted.importChatHistory(chat.id, 1);
      expect(await restarted.activeMessages(chat.id), hasLength(5));
    },
  );

  test(
    'active turn keeps delivery queued until its final answer is persisted',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations(id,title) VALUES(1,'chat')",
      );
      await db.customStatement(
        "INSERT INTO agent_runs(id,title,query,status) VALUES(1,'run','q','running')",
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status) VALUES(1,1,'scheduled','assistant','sent')",
      );
      final store = DriftSessionStore(db);
      final chat = await store.openChatSession(1);
      await store.patchSession(
        chat.id,
        const AgentSessionStatePatch(activeTurnRunId: 1),
      );
      // The optional occurrence can be detached without losing the hand-off.
      await db.customStatement(
        "INSERT INTO agent_schedule_jobs(id,job_uuid,prompt,schedule_expr,schedule_kind,time_zone) VALUES(1,'00000000-0000-0000-0000-000000000001','prompt','every 1h','interval','UTC')",
      );
      await db.customStatement(
        "INSERT INTO agent_schedule_occurrences(id,job_id,due_at,status) VALUES(1,1,100,'completed')",
      );
      await store.enqueueScheduledDelivery(
        sessionId: chat.id,
        occurrenceId: 1,
        messageId: 1,
        prompt: 'prompt',
        output: 'scheduled',
      );
      await db.customStatement('DELETE FROM agent_schedule_occurrences');
      expect(
        (await db.select(db.agentScheduledDeliveries).getSingle()).occurrenceId,
        isNull,
      );
      expect(await store.activeMessages(chat.id), isEmpty);
      await store.append(chat.id, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('final')],
        ),
      ]);
      expect(await store.activeMessages(chat.id), hasLength(1));
      await store.patchSession(
        chat.id,
        const AgentSessionStatePatch(clearActiveTurn: true),
      );
      expect((await store.activeMessages(chat.id)).map((r) => r.text), [
        'final',
        'prompt',
        'scheduled',
      ]);
      await db.customStatement('DELETE FROM messages');
      expect(await db.select(db.agentScheduledDeliveries).get(), isEmpty);
    },
  );

  test(
    'failed attachment acknowledges nothing and logs the database cause',
    () async {
      final root = await Directory('build').createTemp('delivery-failure-');
      addTearDown(() => root.delete(recursive: true));
      final db = AppDatabase.forTesting(
        NativeDatabase(File('${root.path}/app.sqlite')),
      );
      addTearDown(db.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await db.customStatement(
        "INSERT INTO conversations(id,title) VALUES(1,'chat')",
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status) VALUES(1,1,'private_output','assistant','sent')",
      );
      final store = DriftSessionStore(db);
      final chat = await store.openChatSession(1);
      await db
          .into(db.agentScheduledDeliveries)
          .insert(
            AgentScheduledDeliveriesCompanion.insert(
              sessionId: chat.id,
              messageId: 1,
              prompt: 'private_prompt',
              output: 'private_output',
            ),
          );
      await db.customStatement(
        "CREATE TEMP TRIGGER fail_ack BEFORE UPDATE ON agent_scheduled_deliveries BEGIN SELECT RAISE(ABORT,'synthetic_ack_failure'); END",
      );
      await expectLater(
        store.patchSession(
          chat.id,
          const AgentSessionStatePatch(clearActiveTurn: true),
        ),
        throwsA(isA<SessionPersistenceException>()),
      );
      expect(await store.activeMessages(chat.id), isEmpty);
      expect(
        (await db.select(db.agentScheduledDeliveries).getSingle()).attachedAt,
        isNull,
      );
      expect(logs.join(), contains('event=agent.runtime_session_write.failed'));
      expect(logs.join(), contains('errorCode=agent_session_sql_failed'));
      expect(logs.join(), isNot(contains('private_output')));
      expect(logs.join(), isNot(contains('private_prompt')));
    },
  );
}
