// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/research_evaluation/evaluation_two_user_turns.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  test(
    'actual second user turn grants a new pending write with one ledger',
    () async {
      var call = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'controlled-two-user-turns',
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        reasoner: (_) async {
          call++;
          // Model completion may arrive after the old shared 15-second budget.
          // Delay inside this process instead of adding host CPU contention.
          if (call == 3) {
            await Future<void>.delayed(const Duration(seconds: 16));
          }
          return {
            'content': call.isEven ? 'Controlled turn completed.' : '',
            'complete': call.isEven,
            'tool_calls': [
              if (call.isOdd)
                {
                  'name': 'write_file',
                  'arguments_json': jsonEncode({
                    'path': '/chat/report.md',
                    'content': 'Controlled persisted artifact.',
                  }),
                },
            ],
            'usage': {
              'input_tokens': 3,
              'output_tokens': 2,
              'cached_input_tokens': 0,
            },
          };
        },
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      final driver = EvaluationTwoUserTurns(h, chat);
      final scope = WorkspaceScopeBinding(conversationId: chat);
      final path = WorkspacePath.parse('/chat/report.md');
      final first = await driver.run(
        text: 'Inspect and save the requested artifact.',
        deny: true,
      );
      expect(await h.files.stat(scope, path), isNull);
      final firstMetadata = (await h.runs.getRun(first)).metadata;
      expect(
        AgentPermissionState.fromRunMetadata(
          h.runs.decodeMetadata(firstMetadata),
        ).decisionFor(AgentPermissionCategory.workspaceArtifactWrite),
        AgentPermissionDecision.deny,
      );
      final session = (await h.sessions.getChatSession(chat))!;
      final prefix = await h.sessions.activeMessages(session.id);
      final second = await driver.run(
        text: 'Continue the requested work.',
        deny: false,
      );
      expect(second, isNot(first));
      expect((await h.runs.getRun(first)).metadata, firstMetadata);
      expect(
        (await h.files.readText(scope, path)).text,
        'Controlled persisted artifact.',
      );
      final rows = await h.sessions.activeMessages(session.id);
      expect(
        rows.take(prefix.length).map((r) => (r.id, r.role, r.text)),
        prefix.map((r) => (r.id, r.role, r.text)),
      );
      expect(rows.where((r) => r.role == SessionRole.user), hasLength(2));
      expect(h.model.requests.map((r) => r['sequence']), [1, 2, 3, 4]);
      expect(driver.receipts, hasLength(2));
      expect(driver.receipts.first['run_id'], first);
      expect(driver.receipts.last['run_id'], second);
      expect(
        driver.receipts.first['tool_call_id'],
        isNot(driver.receipts.last['tool_call_id']),
      );
      expect(h.model.usageReceipts, hasLength(4));
      expect(
        h.model.usageReceipts.fold<int>(
          0,
          (sum, row) => sum + (row['input_tokens'] as int),
        ),
        12,
      );
      expect(
        h.model.usageReceipts.fold<int>(
          0,
          (sum, row) => sum + (row['output_tokens'] as int),
        ),
        8,
      );
      expect(call, 4);
    },
  );
}
