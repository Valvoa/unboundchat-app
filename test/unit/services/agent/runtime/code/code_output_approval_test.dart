// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';

import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

// Capture the original throw before the real dispatcher returns a safe error.
// This lets the red test name the precise missing-parent failure.
class _CapturingRegistry extends Fake implements ToolRegistry {
  _CapturingRegistry(this.actual, this.errors);
  final ToolRegistry actual;
  final List<Object> errors;
  @override
  ToolAdapter? adapter(String id) {
    final adapter = actual.adapter(id);
    return adapter == null ? null : _CapturingAdapter(adapter, errors);
  }
}

class _CapturingAdapter implements ToolAdapter {
  _CapturingAdapter(this.actual, this.errors);
  final ToolAdapter actual;
  final List<Object> errors;
  @override
  String get adapterId => actual.adapterId;
  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) =>
      actual.preview(ctx);
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    try {
      return await actual.execute(ctx);
    } catch (error) {
      errors.add(error);
      rethrow;
    }
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => actual.completeAfterRestart(
    ctx,
    pausedInvocationIndex: pausedInvocationIndex,
    pausedResult: pausedResult,
    earlierInvocationResults: earlierInvocationResults,
  );
}

class _RejectUnexpectedResume extends Fake implements RuntimeCapabilityGateway {
  int calls = 0;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    calls++;
    throw StateError('unrelated_id_reached_kernel');
  }
}

class _CaptureContinuation extends Fake implements RuntimeCapabilityGateway {
  KernelInvocationRequest? request;
  @override
  AgentPermissionDecision preview(
    _,
    String name,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.needsConfirmation;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    this.request = request;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.failure('Permission denied.'),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: false,
    );
  }
}

class _OutputSandbox implements AgentCodeRpcSandbox {
  int calls = 0;
  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    calls++;
    return CodeRunResult(
      ok: true,
      result: null,
      console: const [],
      stdout: 'finished',
      elapsedMs: 1,
      timedOut: false,
      outputFiles: [
        CodeOutputFile(
          name: 'approval.txt',
          mimeType: 'text/plain',
          data: Uint8List.fromList(utf8.encode('approved output')),
          isText: true,
        ),
      ],
    );
  }
}

Future<AgentPauseRecord> _pause(
  ResearchEvaluationHarness h,
  int chat, {
  bool codeOnly = false,
}) async {
  // The initial snapshot also covers a pause saved before this subscription.
  // Wait for committed pause changes; host scheduling is not approval latency.
  await for (final _ in h.db.select(h.db.agentPermissionPauses).watch()) {
    final runId = (await h.sessions.getChatSession(chat))?.activeTurnRunId;
    final pause = runId == null ? null : await h.runs.pauses.get(runId);
    if (!codeOnly && pause != null && pause.capability == 'v2_write_file') {
      return pause;
    }
    if (pause != null && pause.capability == 'v2_execute_code') {
      if (codeOnly) return pause;
      await h.permissions.allowOnceForRun(
        runId: pause.runId,
        category: AgentPermissionCategory.codeExecution,
        scope: pause.permissionScope,
      );
      await h.orchestrator.recheckPermissionWaits();
    }
  }
  fail('Pause observation closed before the expected approval');
}

class _SavedModel extends EvaluationModelService {
  _SavedModel({required super.reasoner, required super.runId});
  @override
  AiTransferClientAdmission? get consentAdmission => null;
}

void main() {
  test('output continuation keeps its execute_code parent', () async {
    final h = await ResearchEvaluationHarness.create(
      root: await Directory('build').createTemp('output-parent-'),
      runId: 'output-parent',
      codeSandbox: _OutputSandbox(),
      chatSettings: AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime),
      reasoner: (_) async => {
        'content': '',
        'complete': false,
        'tool_calls': [
          {
            'id': 'output-cell',
            'name': 'execute_code',
            'arguments_json': '{"code":"console.log(1)"}',
          },
        ],
        'usage': {
          'input_tokens': 1,
          'output_tokens': 1,
          'cached_input_tokens': 0,
        },
      },
    );
    addTearDown(h.close);
    final chat = await h.createChat();
    await h.facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: 'Controlled output.',
        model: evaluationModel,
        identity: h.db.localDataIdentity,
      ),
    );
    final pause = await _pause(h, chat, codeOnly: true);
    final turn = h.contexts.lookup(pause.runId)!;
    final errors = <Object>[];
    final gateway = _CaptureContinuation();
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _CapturingRegistry(h.registry, errors),
      gateway: gateway,
      store: h.sessions,
      files: h.files,
    );
    await CodeRpcBridgeImpl(
      _OutputSandbox(),
      dispatcher,
      loadStdlib: () async => '',
    ).run(turn: turn, executeCodeCallId: 'output-cell', code: 'console.log(1)');
    expect(errors, isEmpty);
    expect(gateway.request!.toolCallId, 'output-cell:output:1');
    final continuation = gateway.request!.pauseContinuation();
    expect(continuation['toolCallId'], 'output-cell:output:1');
    expect(continuation['toolName'], 'write_file');
    final rows = await h.sessions.activeMessages(turn.session.id);
    expect(
      rows
          .singleWhere((row) => row.id == continuation['assistantRowId'])
          .toolCalls
          .single
          .id,
      'output-cell',
    );
  });

  for (final restart in [false, true]) {
    for (final allow in [true, false]) {
      test(
        'output write pauses then ${allow ? 'Allow' : 'Deny'} resumes restart=$restart',
        () async {
          final sandbox = _OutputSandbox();
          var modelCalls = 0;
          final modelRequests = <Map<String, Object?>>[];
          var h = await ResearchEvaluationHarness.create(
            root: await Directory('build').createTemp('output-approval-'),
            runId: 'output-approval',
            codeSandbox: sandbox,
            chatSettings: AgentChatSettings(
              permissionModes: {
                AgentPermissionCategory.codeExecution:
                    AgentPermissionMode.automatic,
                AgentPermissionCategory.workspaceArtifactWrite:
                    AgentPermissionMode.askFirst,
              },
            ),
            reasoner: (request) async {
              modelRequests.add(request);
              return {
                'content': modelCalls++ == 0 ? '' : 'Done',
                'complete': modelCalls > 1,
                'tool_calls': [
                  if (modelCalls == 1)
                    {
                      'id': 'output-cell',
                      'name': 'execute_code',
                      'arguments_json': '{"code":"console.log(1)"}',
                    },
                ],
                'usage': {
                  'input_tokens': 1,
                  'output_tokens': 1,
                  'cached_input_tokens': 0,
                },
              };
            },
          );
          addTearDown(() => h.close());
          final chat = await h.createChat();
          final sent = await h.facade.send(
            RuntimeSendRequest(
              conversationId: chat,
              isNewConversation: false,
              text: 'Write the output file.',
              model: evaluationModel,
              identity: h.db.localDataIdentity,
            ),
          );
          expect(sent.status, RuntimeSendStatus.started);
          final pause = await _pause(h, chat);
          expect(pause.toolCallId, 'output-cell:output:1#0');
          final turn = h.contexts.lookup(pause.runId)!;
          final unexpected = _RejectUnexpectedResume();
          final resume = RuntimeTurnResume(
            store: h.sessions,
            gateway: unexpected,
            dispatcher: RuntimeToolDispatcherImpl(
              registry: h.registry,
              gateway: h.facade.gateway,
              store: h.sessions,
              files: h.files,
            ),
          );
          for (final unrelated in [
            'other:output:1',
            'output-cell:output:999',
            'output-cell:output:bad',
            'output-cell:foreign:1',
          ]) {
            expect(
              await resume.resumeParked(
                turn,
                RuntimeV2ResumeTicket(
                  run: turn.run,
                  pause: pause,
                  continuation: {
                    ...pause.continuation!,
                    'toolCallId': unrelated,
                  },
                  token: turn.token,
                  model: evaluationModel,
                  service: h.model,
                ),
              ),
              false,
            );
          }
          expect(unexpected.calls, 0);
          final scope = WorkspaceScopeBinding(conversationId: chat);
          final path = WorkspacePath.parse('/chat/approval.txt');
          expect(await h.files.stat(scope, path), isNull);
          if (restart) {
            final root = await Directory('build').createTemp('output-restart-');
            await h.db.customStatement('VACUUM INTO ?', [
              '${root.path}/evaluation.sqlite',
            ]);
            await h.close();
            Future<Map<String, Object?>> finish(
              Map<String, Object?> request,
            ) async {
              modelRequests.add(request);
              modelCalls++;
              return {
                'content': 'Done',
                'complete': true,
                'tool_calls': [],
                'usage': {
                  'input_tokens': 1,
                  'output_tokens': 1,
                  'cached_input_tokens': 0,
                },
              };
            }

            h = await ResearchEvaluationHarness.create(
              root: root,
              runId: 'output-restored',
              codeSandbox: sandbox,
              reasoner: finish,
            );
            h.orchestrator.runtimeV2ModelResolver = (_) async =>
                _SavedModel(reasoner: finish, runId: 'output-resume-model');
          }
          if (allow) {
            expect(
              (await h.permissions.allowOnceForRun(
                runId: pause.runId,
                category: AgentPermissionCategory.workspaceArtifactWrite,
                scope: pause.permissionScope,
              )).applied,
              true,
            );
          } else {
            await h.permissions.denyForRun(
              runId: pause.runId,
              category: AgentPermissionCategory.workspaceArtifactWrite,
              scope: pause.permissionScope,
            );
          }
          await h.orchestrator.recheckPermissionWaits();
          final terminal = await h.facade
              .watchTurn(chat)
              .firstWhere(
                (state) => !state.active && state.lastStopReason != null,
              );
          expect(terminal.lastStopReason, TurnStopReason.completed);
          expect(sandbox.calls, 1);
          final session = (await h.sessions.getChatSession(chat))!;
          final rows = await h.sessions.activeMessages(session.id);
          final result = rows.singleWhere(
            (row) =>
                row.role == SessionRole.tool && row.toolCallId == 'output-cell',
          );
          if (allow) {
            expect(
              (await h.files.readText(scope, path)).text,
              'approved output',
            );
            expect(
              result.text,
              contains(restart ? 'resumed_output' : 'output_files'),
            );
          } else {
            expect(await h.files.stat(scope, path), isNull);
            expect(result.text.toLowerCase(), contains('denied'));
            final payload = modelRequests.last['payload'] as Map;
            final tools = (payload['messages'] as List).where(
              (message) => message is Map && message['role'] == 'tool',
            );
            expect(
              jsonEncode(tools.toList()).toLowerCase(),
              contains('denied'),
            );
          }
          if (restart) {
            expect(result.text, contains('remaining_output_files_unknown'));
            expect(result.text, isNot(contains('remaining_code_not_run')));
          }
          expect(await h.runs.pauses.get(pause.runId), isNull);
          expect(modelCalls, 2);
        },
      );
    }
  }
}
