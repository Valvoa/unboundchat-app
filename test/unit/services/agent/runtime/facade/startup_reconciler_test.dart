// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/facade/startup_reconciler.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}
}

void main() {
  test(
    'startup marks a live v2 run interrupted and keeps a resume pointer',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Interrupted'));
      final sessions = DriftSessionStore(db);
      final session = await sessions.openChatSession(conversationId);
      final runs = AgentRunRepository(db);
      final messages = MessageRepositoryImpl(db);
      final assistant = (await messages.createMessage(
        conversationId: conversationId,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
      ))!;
      final run = await runs.createRun(
        query: 'request',
        title: 'Interrupted',
        conversationId: conversationId,
        assistantMessageId: assistant.id,
        runType: 'agent_v2',
        metadata: {
          'agentRuntimeVersion': 2,
          'sessionUuid': session.sessionUuid,
          'lastStage': 'tool:web_extract',
        },
      );
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      await sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('done')],
          toolCallId: 'tool-1',
          toolName: 'read_file',
          turnRunId: run.id,
        ),
      ]);
      await sessions.patchSession(
        session.id,
        AgentSessionStatePatch(activeTurnRunId: run.id),
      );

      final reconciler = RuntimeStartupReconciler(
        runs: runs,
        sessions: sessions,
        gateway: _Gateway(),
        messages: messages,
        interruptedNotice: () => 'Interrupted; resume to continue.',
      );
      await reconciler.reconcile();

      final settled = await runs.getRun(run.id);
      expect(settled.status, AgentRunStatus.failed);
      expect(
        runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
        'interrupted',
      );
      final metadata = runs.decodeMetadata(settled.metadata);
      expect(metadata['interruptionSource'], 'process_death');
      expect(metadata['v2ToolCallCount'], 1);
      final repairedAssistant = (await messages.getMessage(assistant.id))!;
      expect(repairedAssistant.status, MessageStatus.interrupted);
      expect(
        repairedAssistant.content,
        'Interrupted; resume to continue.\n\ntool:web_extract',
      );
      expect(metadata['interruptedStage'], 'tool:web_extract');
      final repaired = (await sessions.getSession(session.id))!;
      expect(repaired.activeTurnRunId, isNull);
      expect(repaired.state['interruptedRunSyncId'], run.syncId);
      await reconciler.reconcile();
      expect(
        (await sessions.getSession(session.id))!.state['interruptedRunSyncId'],
        run.syncId,
      );
    },
  );
}
