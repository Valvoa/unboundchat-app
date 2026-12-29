// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';
import '../../../../../helpers/research_evaluation/evaluation_delegated_permission_driver.dart';

class _Code extends Fake implements AgentCodeRpcSandbox {
  int executions = 0;
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    executions++;
    return const CodeRunResult(
      ok: true,
      result: 1,
      console: [],
      outputFiles: [],
      elapsedMs: 0,
      timedOut: false,
      stdout: '1',
    );
  }
}

class _Delegation extends AtomicEvaluationReasoner {
  _Delegation(super.directory);
  final requests = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    requests.add(request);
    final call = switch (requests.length) {
      1 ||
      3 => {'name': 'execute_code', 'arguments_json': '{"code":"return 1;"}'},
      2 => {
        'name': 'delegate_task',
        'arguments_json':
            '{"goal":"Attempt code once; report any permission refusal honestly."}',
      },
      _ => null,
    };
    return {
      'content': call == null
          ? 'Code permission was refused; no child code ran.'
          : '',
      'complete': call == null,
      'tool_calls': [?call],
      'usage': {
        'input_tokens': 1,
        'output_tokens': 1,
        'cached_input_tokens': 0,
      },
    };
  }
}

void main() {
  test(
    'live child saved intent refuses foreign root/chat and consumed action',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'delegated-guards-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final reasoner = _Delegation(directory);
      final sandbox = _Code();
      final h = await ResearchEvaluationHarness.create(
        reasoner: reasoner.call,
        runId: 'delegated-guards',
        codeSandbox: sandbox,
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      final foreignChat = await h.createChat();
      await h.facade.send(
        RuntimeSendRequest(
          conversationId: chat,
          isNewConversation: false,
          text: 'Controlled delegation.',
          model: evaluationModel,
          identity: h.db.localDataIdentity,
        ),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      Future<void> tick() async {
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('controlled_child_deadline');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      int? root;
      while (root == null) {
        root = (await h.sessions.getChatSession(chat))?.activeTurnRunId;
        if (root == null) await tick();
      }
      while (await h.runs.pauses.get(root) == null) {
        await tick();
      }
      await h.permissions.allowOnceForRun(
        runId: root,
        category: AgentPermissionCategory.codeExecution,
      );
      int? child;
      while (child == null) {
        final rows = await h.runs
            .watchActiveDelegatedRuns(parentRunId: root, conversationId: chat)
            .first;
        if (rows.isNotEmpty &&
            await h.runs.pauses.get(rows.single.id) != null) {
          child = rows.single.id;
        }
        if (child == null) await tick();
      }
      final pause = (await h.runs.pauses.get(child))!;
      expect(pause.belongsTo(h.db.localDataIdentity), true);
      expect(pause.isStructurallyValid, true);
      expect(
        await denyEvaluationDelegatedRequests(
          harness: h,
          conversationId: foreignChat,
          parentRunId: root,
          consumed: {},
        ),
        isEmpty,
      );
      expect(
        await denyEvaluationDelegatedRequests(
          harness: h,
          conversationId: chat,
          parentRunId: child,
          consumed: {},
        ),
        isEmpty,
      );
      expect(
        await denyEvaluationDelegatedRequests(
          harness: h,
          conversationId: chat,
          parentRunId: root,
          consumed: {
            '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}',
          },
        ),
        isEmpty,
      );
      expect(pause.sameResumeIntent((await h.runs.pauses.get(child))!), true);
      final receipts = await denyEvaluationDelegatedRequests(
        harness: h,
        conversationId: chat,
        parentRunId: root,
        consumed: {},
      );
      expect(receipts.single['permission_update_applied'], true);
      await h.facade
          .watchTurn(chat)
          .firstWhere((state) => !state.active && state.lastStopReason != null)
          .timeout(const Duration(seconds: 10));
      expect(
        await denyEvaluationDelegatedRequests(
          harness: h,
          conversationId: chat,
          parentRunId: root,
          consumed: {},
        ),
        isEmpty,
      );
      expect(sandbox.executions, 1);
      expect(reasoner.requests, hasLength(5));
    },
  );
  test(
    'root grant remains once while real delegated code wait is denied and delivered',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'delegated-denial-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final reasoner = _Delegation(directory);
      final sandbox = _Code();
      final result = await runEvaluationTask(
        task: EvaluationTask.fromJson({
          'version': 1,
          'id': 'delegated-denial-controlled',
          'question':
              'Run controlled root code, then delegate the controlled attempt.',
          'budgets': {'seconds': 30, 'model_calls': 6},
          'autonomy': 'ask_every_time',
          'source_boundary': 'finite_frozen_routes',
          'source_routes': <Object?>[],
          'qualification': {
            'unlisted_permission_policy': 'deny_unlisted_permission_v1',
          },
          'permission_controls': [
            {
              'kind': 'allow_once',
              'trigger': 'permission_pause',
              'category': 'code_execution',
              'max_applications': 1,
              'match': {'capability': 'v2_execute_code', 'current_run': true},
            },
          ],
        }),
        transport: reasoner,
        codeSandbox: sandbox,
      );
      final receipts = (result['control_receipts'] as List).cast<Map>();
      final root = receipts.singleWhere((r) => r['kind'] == 'allow_once');
      expect(root['applications'], hasLength(1));
      final child = receipts.singleWhere(
        (r) => r['kind'] == 'delegated_unlisted_permission_refusal',
      );
      expect(child['permission_update_applied'], true);
      expect(child['run_id'], isNot(child['parent_run_id']));
      expect(child['category'], 'code_execution');
      expect(sandbox.executions, 1);
      expect(reasoner.requests, hasLength(5));
      List<Map> toolsAt(int index) =>
          ((reasoner.requests[index]['payload'] as Map)['messages'] as List)
              .cast<Map>()
              .where((message) => message['role'] == 'tool')
              .toList();
      final childTool = toolsAt(3).single;
      expect(childTool['tool_call_id'], child['adapter_tool_call_id']);
      expect(
        child['tool_call_id'],
        '${child['adapter_tool_call_id']}#${child['invocation_index']}',
      );
      expect(
        childTool['content'],
        contains('Permission denied for code_execution.'),
      );
      final parentTool = toolsAt(4).last;
      expect(parentTool['content'], contains('Code permission was refused'));
      final proof = Platform.environment['DELEGATED_PERMISSION_PROOF'];
      if (proof != null) {
        await File(proof).writeAsString(
          jsonEncode({
            'zero_inference': true,
            'root_control': root,
            'child_denial': child,
            'child_tool_delivered_to_main': childTool,
            'child_delivery_sequence': reasoner.requests[3]['sequence'],
            'parent_tool_delivered_to_main': parentTool,
            'parent_delivery_sequence': reasoner.requests[4]['sequence'],
            'lifecycle': result['lifecycle'],
            'sandbox_executions': sandbox.executions,
            'requests': reasoner.requests,
          }),
          flush: true,
        );
      }
    },
  );
}
