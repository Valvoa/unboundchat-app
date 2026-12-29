// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.surface, this.token);
  @override
  final ToolSurface surface;
  @override
  final AgentRunCancellationToken token;
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
}

class _Sandbox implements AgentCodeRpcSandbox {
  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async => CodeRunResult(
    ok: true,
    result: null,
    console: const [],
    stdout: 'done',
    outputFiles: [
      CodeOutputFile(
        name: 'report.md',
        mimeType: 'text/markdown',
        data: Uint8List.fromList(utf8.encode('done')),
        isText: true,
      ),
      CodeOutputFile(
        name: 'chart.bin',
        mimeType: 'application/octet-stream',
        data: Uint8List.fromList([0, 255]),
        isText: false,
      ),
    ],
    elapsedMs: 1,
    timedOut: false,
  );
}

class _Dispatcher implements RuntimeToolDispatcher {
  final calls = <Map<String, Object?>>[];

  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    calls.add({'name': toolName, ...arguments});
    return ToolExecutionOutcome(
      content: jsonEncode({
        'path': arguments['path'],
        'file_id': 'file-${calls.length}',
      }),
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.executed,
    );
  }
}

ToolSurface _surface({bool canWrite = true}) => ToolSurface(
  tools: canWrite
      ? const [
          RuntimeToolSpec(
            name: 'write_file',
            functionSchema: {},
            binding: KernelDirectBinding('v2_write_file'),
            parallelClass: ToolParallelClass.barrier,
            effectClass: ToolEffectClass.localWrite,
            kernelNames: {'v2_write_file'},
            familyId: 'files',
          ),
        ]
      : const [],
  serverTools: const [],
  aliases: const {},
);

void main() {
  test('v2 code output files use the normal workspace write tool', () async {
    final token = AgentRunCancellationToken(runId: 1, syncId: 'run');
    addTearDown(token.dispose);
    final dispatcher = _Dispatcher();
    final result =
        await CodeRpcBridgeImpl(
          _Sandbox(),
          dispatcher,
          loadStdlib: () async => '',
        ).run(
          turn: _Turn(_surface(), token),
          executeCodeCallId: 'code-1',
          code: 'ub.writeFile(...)',
        );

    expect(result.error, isNull);
    expect(result.outputFiles, hasLength(2));
    expect(result.outputFiles.map((file) => file['file_id']), [
      'file-1',
      'file-2',
    ]);
    expect(dispatcher.calls.first, containsPair('path', '/chat/report.md'));
    expect(dispatcher.calls.first, containsPair('content', 'done'));
    expect(dispatcher.calls.last, containsPair('path', '/chat/chart.bin'));
    expect(dispatcher.calls.last, containsPair('content_base64', 'AP8='));
    expect(result.toToolData()['output_files'], hasLength(2));
  });

  test('code output is reported unsaved when write tool is absent', () async {
    final token = AgentRunCancellationToken(runId: 1, syncId: 'run');
    addTearDown(token.dispose);
    final dispatcher = _Dispatcher();
    final result =
        await CodeRpcBridgeImpl(
          _Sandbox(),
          dispatcher,
          loadStdlib: () async => '',
        ).run(
          turn: _Turn(_surface(canWrite: false), token),
          executeCodeCallId: 'code-1',
          code: 'ub.writeFile(...)',
        );

    expect(result.error?['name'], 'OutputWriteFailed');
    expect(result.outputFiles, isEmpty);
    expect(dispatcher.calls, isEmpty);
  });
}
