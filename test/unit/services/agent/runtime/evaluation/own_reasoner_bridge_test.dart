// SPDX-License-Identifier: MIT
// Opt-in autonomous evaluation: only the model transport leaves this process.
// The reasoner must use its supplied schemas; all effects execute in the app.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  final bridgePath = Platform.environment['UNBOUND_RESEARCH_BRIDGE_DIRECTORY'];
  test(
    'own reasoner uses actual app tools to calculate and persist a report',
    () async {
      final transport = AtomicEvaluationReasoner(Directory(bridgePath!));
      final h = await ResearchEvaluationHarness.create(
        reasoner: transport.call,
        runId: 'app-workspace-completion',
      );
      try {
        final chat = await h.createChat();
        final other = await h.createChat();
        final scope = WorkspaceScopeBinding(conversationId: chat);
        await h.files.writeBytes(
          scope,
          WorkspacePath.parse('/chat/source.csv'),
          Uint8List.fromList(
            utf8.encode('item,units\nalpha,17\nbeta,9\ngamma,16\n'),
          ),
          mimeType: 'text/csv',
          actor: WorkspaceActor.user,
        );
        await transport.publish('ready.json', {
          'version': 1,
          'run_id': 'app-workspace-completion',
          'operation': 'ready',
          'payload': {
            'installed_kernel_names': h.kernel.definitions
                .map((d) => d.name)
                .toList(),
            'model_calls_max': 24,
            'model_call_seconds': 90,
            'coverage':
                'actual isolated Drift/workspace; account and native integrations unavailable',
          },
        });
        final started = await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text:
                'Use only the app tools. Read /chat/source.csv, compute the total units, and write /chat/report.md with a short Markdown report that names every item and the total. Then read the report back to verify it. No web or unavailable tools are needed.',
            model: evaluationModel,
            identity: h.db.localDataIdentity,
          ),
        );
        expect(started.status, RuntimeSendStatus.started);
        final state = await h.facade
            .watchTurn(chat)
            .firstWhere((s) => !s.active && s.lastStopReason != null)
            .timeout(const Duration(minutes: 5));
        expect(state.lastStopReason, TurnStopReason.completed);
        final report = await h.files.readText(
          scope,
          WorkspacePath.parse('/chat/report.md'),
        );
        // Independent synthetic source oracle, not the model's explanation.
        expect(report.text, contains('42'));
        for (final item in ['alpha', 'beta', 'gamma']) {
          expect(report.text.toLowerCase(), contains(item));
        }
        expect(
          await h.files.stat(
            WorkspaceScopeBinding(conversationId: other),
            WorkspacePath.parse('/chat/report.md'),
          ),
          isNull,
        );
        expect(h.model.requests.length, greaterThanOrEqualTo(3));
        final session = (await h.sessions.getChatSession(chat))!;
        expect(h.model.usageReceipts, hasLength(h.model.requests.length));
        expect(
          session.lastPromptTokens,
          h.model.usageReceipts.last['input_tokens'],
        );
        await transport.publish('inventory.json', {
          'version': 1,
          'run_id': 'app-workspace-completion',
          'operation': 'inventory',
          'payload': await h.inventoryForChat(chat),
        });
        await transport.publish('terminal.json', {
          'version': 1,
          'run_id': 'app-workspace-completion',
          'operation': 'terminal',
          'payload': {
            'status': 'passed',
            'model_calls': h.model.requests.length,
            'other_chat_isolated': true,
          },
        });
      } catch (_) {
        // The runtime emits its own diagnostics; protocol never copies task data.
        await transport.publish('terminal.json', {
          'version': 1,
          'run_id': 'app-workspace-completion',
          'operation': 'terminal',
          'payload': {'status': 'failed'},
        });
        rethrow;
      } finally {
        await h.close();
      }
    },
    skip: bridgePath == null
        ? 'Requires an explicit own-auth external reasoner directory.'
        : false,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
