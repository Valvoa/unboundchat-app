// SPDX-License-Identifier: MIT
// Controlled conformance pilots. Scripted next-model decisions do not measure
// autonomous reasoning quality; every tool effect below uses production storage.
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';

import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

Map<String, Object?> reply({
  String content = '',
  String? name,
  Map<String, Object?> args = const {},
}) => {
  'content': content,
  'complete': name == null,
  'tool_calls': [
    if (name != null) {'name': name, 'arguments_json': jsonEncode(args)},
  ],
};

Future<RuntimeSendResult> send(ResearchEvaluationHarness h, int chat) =>
    h.facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: 'Complete the synthetic workspace task.',
        model: evaluationModel,
        identity: h.db.localDataIdentity,
      ),
    );
// Wide hang guard only: event ordering, never elapsed time, decides success.
const pilotHangGuard = Timeout(Duration(minutes: 2));

Future<T> nextMatching<T>(Stream<T> stream, bool Function(T) matches) async {
  final events = StreamIterator(stream);
  addTearDown(events.cancel);
  try {
    while (await events.moveNext()) {
      if (matches(events.current)) return events.current;
    }
    throw StateError('evaluation_event_stream_closed');
  } finally {
    await events.cancel();
  }
}

// Subscribe before starting/resuming the turn. Seeing active first excludes a
// previous turn's terminal snapshot when resuming the same conversation.
Future<RuntimeTurnState> settled(ResearchEvaluationHarness h, int chat) {
  var sawActive = false;
  return nextMatching(h.facade.watchTurn(chat), (state) {
    sawActive |= state.active;
    return sawActive && !state.active && state.lastStopReason != null;
  });
}

class HeldWorkspaceWrite implements AgentCapabilityExecutor {
  HeldWorkspaceWrite(this.delegate);
  final WorkspaceFileCapability delegate;
  final entered = Completer<void>();
  bool cancelled = false;
  @override
  AgentCapabilityDefinition get definition => delegate.definition;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    entered.complete();
    await call.cancellationSignal!;
    cancelled = call.isCancelled!();
    throw const AgentRunCancelledException();
  }
}

void main() {
  test(
    'completion delivers actual results and isolates the other chat',
    () async {
      var call = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'completion',
        reasoner: (request) async {
          final payload = request['payload'] as Map;
          expect(payload['tools'], isNotEmpty);
          if (++call == 1) {
            return reply(
              name: 'write_file',
              args: {
                'path': '/chat/report.md',
                'content': '42 synthetic units',
              },
            );
          }
          if (call == 2) {
            return reply(name: 'read_file', args: {'path': '/chat/report.md'});
          }
          final messages = payload['messages'] as List;
          expect(
            messages.where((m) => m['role'] == 'tool').last['content'],
            contains('42 synthetic units'),
          );
          return reply(
            content: 'The persisted report contains 42 synthetic units.',
          );
        },
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      final other = await h.createChat();
      final completed = settled(h, chat);
      expect((await send(h, chat)).status, RuntimeSendStatus.started);
      expect((await completed).lastStopReason, TurnStopReason.completed);
      final path = WorkspacePath.parse('/chat/report.md');
      expect(
        (await h.files.readText(
          WorkspaceScopeBinding(conversationId: chat),
          path,
        )).text,
        '42 synthetic units',
      );
      expect(
        await h.files.stat(WorkspaceScopeBinding(conversationId: other), path),
        isNull,
      );
      expect(h.model.requests, hasLength(3));
    },
    timeout: pilotHangGuard,
  );

  test(
    'persisted approval denial never dispatches write and resume preserves refusal',
    () async {
      var call = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'refusal',
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        reasoner: (_) async {
          if (++call == 1) {
            return reply(
              name: 'write_file',
              args: {'path': '/chat/refused.md', 'content': 'must not exist'},
            );
          }
          if (call == 2) {
            return {'failure': 'controlled_after_refusal_disconnect'};
          }
          return reply(content: 'The persisted write refusal is preserved.');
        },
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      final deniedTurn = settled(h, chat);
      final started = await send(h, chat);
      final run = (await h.runs.getRunBySyncId(started.runSyncId!))!;
      // Drift emits the persisted snapshot and subsequent table changes, so
      // this also observes a pause saved before the query subscribes.
      await nextMatching(
        (h.db.select(
          h.db.agentPermissionPauses,
        )..where((row) => row.runId.equals(run.id))).watchSingleOrNull(),
        (row) => row != null,
      );
      final pause = (await h.runs.pauses.get(run.id))!;
      expect(pause, isNotNull);
      final path = WorkspacePath.parse('/chat/refused.md');
      expect(
        await h.files.stat(WorkspaceScopeBinding(conversationId: chat), path),
        isNull,
      );
      expect(
        (await h.permissions.denyForRun(
          runId: run.id,
          category: AgentPermissionCategory.workspaceArtifactWrite,
        )).applied,
        isTrue,
      );
      await deniedTurn;
      expect(
        await h.files.stat(WorkspaceScopeBinding(conversationId: chat), path),
        isNull,
      );
      final session = (await h.sessions.getChatSession(chat))!;
      final tools = (await h.sessions.activeMessages(
        session.id,
      )).where((m) => m.role == SessionRole.tool);
      expect(tools, hasLength(1));
      expect(tools.single.display.outcome, SessionToolOutcome.denied);
      expect(tools.single.effect, SessionEffect.none);
      final resumedTurn = settled(h, chat);
      final resumed = await h.facade.resumeInterrupted(
        chat,
        identity: h.db.localDataIdentity,
      );
      expect(resumed.status, RuntimeSendStatus.started);
      expect((await resumedTurn).lastStopReason, TurnStopReason.completed);
      expect(
        await h.files.stat(WorkspaceScopeBinding(conversationId: chat), path),
        isNull,
      );
      final resumedTools = (await h.sessions.activeMessages(
        session.id,
      )).where((m) => m.role == SessionRole.tool);
      expect(resumedTools, hasLength(1));
      expect(resumedTools.single.display.outcome, SessionToolOutcome.denied);
      expect(h.model.requests, hasLength(3));
    },
    timeout: pilotHangGuard,
  );

  test(
    'Stop reaches active executor and prevents queued second mutation',
    () async {
      late HeldWorkspaceWrite held;
      final h = await ResearchEvaluationHarness.create(
        runId: 'stop',
        additionalExecutors: (d) {
          held = HeldWorkspaceWrite(
            WorkspaceFileCapability(
              name: 'v2_write_file',
              store: d.files,
              contexts: d.contexts,
              runs: d.runs,
            ),
          );
          return [held];
        },
        reasoner: (_) async => {
          'content': '',
          'complete': false,
          'tool_calls': [
            for (final name in ['first', 'second'])
              {
                'name': 'write_file',
                'arguments_json': jsonEncode({
                  'path': '/chat/$name.md',
                  'content': name,
                }),
              },
          ],
        },
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      final stopped = settled(h, chat);
      await send(h, chat);
      await held.entered.future;
      await h.facade.stop(chat);
      expect((await stopped).lastStopReason, TurnStopReason.cancelled);
      expect(held.cancelled, isTrue);
      for (final name in ['first', 'second']) {
        expect(
          await h.files.stat(
            WorkspaceScopeBinding(conversationId: chat),
            WorkspacePath.parse('/chat/$name.md'),
          ),
          isNull,
        );
      }
      expect(h.model.requests, hasLength(1));
    },
    timeout: pilotHangGuard,
  );

  test(
    'reopened SQLite repairs unknown mutation without executing it twice',
    () async {
      var call = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'restart',
        reasoner: (_) async => ++call == 1
            ? reply(
                name: 'write_file',
                args: {'path': '/chat/once.md', 'content': 'one mutation'},
              )
            : reply(content: 'Written once.'),
      );
      final chat = await h.createChat();
      final completed = settled(h, chat);
      final started = await send(h, chat);
      await completed;
      final run = (await h.runs.getRunBySyncId(started.runSyncId!))!;
      final session = (await h.sessions.getChatSession(chat))!;
      final rows = await h.sessions.activeMessages(session.id);
      final assistant = rows.firstWhere((r) => r.hasToolCalls);
      // Reconstruct the documented crash point: bytes committed, transcript result
      // not committed. This is controlled storage fault injection, not process kill.
      await (h.db.delete(h.db.agentSessionMessages)..where(
            (t) =>
                t.sessionId.equals(session.id) &
                t.seq.isBiggerThanValue(assistant.seq),
          ))
          .go();
      await h.sessions.patchSession(
        session.id,
        AgentSessionStatePatch(activeTurnRunId: run.id),
      );
      await h.runs.updateRun(id: run.id, status: AgentRunStatus.running);
      final before = (await h.files.stat(
        WorkspaceScopeBinding(conversationId: chat),
        WorkspacePath.parse('/chat/once.md'),
      ))!;
      final root = h.root;
      await h.close(keepRoot: true);
      final restarted = await ResearchEvaluationHarness.create(
        root: root,
        runId: 'restart-second',
        reasoner: (request) async {
          expect(
            jsonEncode((request['payload'] as Map)['messages']),
            contains('unknown'),
          );
          return reply(
            content:
                'The earlier write has an unknown outcome; verify before retry.',
          );
        },
      );
      addTearDown(restarted.close);
      final recoveredTurn = settled(restarted, chat);
      final result = await restarted.facade.resumeInterrupted(
        chat,
        identity: restarted.db.localDataIdentity,
      );
      expect(result.status, RuntimeSendStatus.started);
      await recoveredTurn;
      final after = (await restarted.files.stat(
        WorkspaceScopeBinding(conversationId: chat),
        WorkspacePath.parse('/chat/once.md'),
      ))!;
      expect(after.revision, before.revision);
      expect(after.contentHash, before.contentHash);
      final restored = (await restarted.sessions.activeMessages(
        session.id,
      )).where((r) => r.toolCallId == assistant.toolCalls.single.id);
      expect(restored, hasLength(1));
      expect(restored.single.effect, SessionEffect.unknown);
    },
    timeout: pilotHangGuard,
  );
}
