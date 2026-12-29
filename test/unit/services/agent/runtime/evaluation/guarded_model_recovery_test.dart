// SPDX-License-Identifier: MIT
// Controlled model transport decisions qualify runtime recovery, not reasoning.
// The shipped completion guard remains intact; malformed JSON never dispatches.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  for (final malformedCompletion in [true, false]) {
    test(
      malformedCompletion
          ? 'three malformed completions exhaust bounded retries without mutations'
          : 'ordinary FormatException remains nonretryable',
      () async {
        var calls = 0;
        final h = await ResearchEvaluationHarness.create(
          runId: 'guard-exhaust-$malformedCompletion',
          reasoner: (_) async {
            calls++;
            if (!malformedCompletion) {
              throw const FormatException('evaluation_ordinary_format_error');
            }
            return {
              'content': '',
              'complete': false,
              'tool_calls': [
                {
                  'name': 'write_file',
                  'arguments_json': '{"path":"/chat/absent.md"',
                },
              ],
            };
          },
        );
        addTearDown(h.close);
        final chat = await h.createChat();
        await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: 'Bounded malformed completion qualification.',
            model: evaluationModel,
            identity: h.db.localDataIdentity,
          ),
        );
        final state = await h.facade
            .watchTurn(chat)
            .firstWhere((s) => !s.active && s.lastStopReason != null)
            .timeout(const Duration(seconds: 15));
        expect(state.lastStopReason, TurnStopReason.modelFailed);
        expect(calls, malformedCompletion ? 3 : 1);
        expect(
          await h.files.stat(
            WorkspaceScopeBinding(conversationId: chat),
            WorkspacePath.parse('/chat/absent.md'),
          ),
          isNull,
        );
        final session = (await h.sessions.getChatSession(chat))!;
        expect(
          (await h.sessions.activeMessages(
            session.id,
          )).where((r) => r.role == SessionRole.tool),
          isEmpty,
        );
      },
    );
  }

  test(
    'malformed completed arguments retry without dispatch then recover',
    () async {
      late ResearchEvaluationHarness harness;
      late int chat;
      var calls = 0;
      harness = await ResearchEvaluationHarness.create(
        runId: 'guarded-malformed-recovery',
        reasoner: (_) async {
          calls++;
          final path = WorkspacePath.parse('/chat/guarded.md');
          if (calls == 2) {
            // A provider completion error must not leave a partial mutation.
            expect(
              await harness.files.stat(
                WorkspaceScopeBinding(conversationId: chat),
                path,
              ),
              isNull,
            );
          }
          return {
            'content': calls == 3 ? 'Recovered' : '',
            'complete': calls == 3,
            'usage': {
              'input_tokens': calls * 1000,
              'output_tokens': calls * 10,
              'cached_input_tokens': calls * 100,
            },
            'tool_calls': [
              if (calls < 3)
                {
                  'name': 'write_file',
                  'arguments_json': calls == 1
                      ? '{"path":"/chat/guarded.md","content":"invalid"'
                      : jsonEncode({
                          'path': path.display,
                          'content': 'verified',
                        }),
                },
            ],
          };
        },
      );
      addTearDown(harness.close);
      chat = await harness.createChat();
      final other = await harness.createChat();
      await harness.facade.send(
        RuntimeSendRequest(
          conversationId: chat,
          isNewConversation: false,
          text: 'Write the synthetic verification artifact.',
          model: evaluationModel,
          identity: harness.db.localDataIdentity,
        ),
      );
      final state = await harness.facade
          .watchTurn(chat)
          .firstWhere((state) => !state.active && state.lastStopReason != null)
          .timeout(const Duration(seconds: 15));
      expect(state.lastStopReason, TurnStopReason.completed);
      expect(calls, 3);
      expect(harness.model.usageReceipts, hasLength(3));
      final run = (await harness.db.select(harness.db.agentRuns).get()).single;
      final usage = AgentRunUsage.fromMetadata(
        (jsonDecode(run.metadata!) as Map).cast<String, dynamic>(),
      );
      expect(usage.promptTokens, 6000);
      expect(usage.completionTokens, 60);
      expect(usage.totalTokens, 6060);
      expect(usage.cost, 0);
      expect(await harness.db.select(harness.db.costEvents).get(), isEmpty);

      final path = WorkspacePath.parse('/chat/guarded.md');
      expect(
        (await harness.files.readText(
          WorkspaceScopeBinding(conversationId: chat),
          path,
        )).text,
        'verified',
      );
      expect(
        await harness.files.stat(
          WorkspaceScopeBinding(conversationId: other),
          path,
        ),
        isNull,
      );
      final session = (await harness.sessions.getChatSession(chat))!;
      final rows = await harness.sessions.activeMessages(session.id);
      final results = rows.where((row) => row.role == SessionRole.tool);
      expect(results, hasLength(1));
      expect(results.single.toolName, 'write_file');
      expect(results.single.display.outcome, SessionToolOutcome.ok);
      expect(
        (await harness.files.stat(
          WorkspaceScopeBinding(conversationId: chat),
          path,
        ))!.revision,
        1,
      );
    },
  );
}
