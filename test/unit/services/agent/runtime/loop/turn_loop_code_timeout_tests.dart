// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

void codeTimeoutTurnTests() {
  test(
    'model gets timed_out then answers in the same completed turn',
    () async {
      const spec = RuntimeToolSpec(
        name: 'execute_code',
        functionSchema: {},
        binding: KernelAdapterBinding('execute_code'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.external,
        kernelNames: {'v2_execute_code'},
        familyId: 'code',
      );
      final rig = _Rig(
        [
          const StreamingChunk(
            finishReason: 'tool_calls',
            toolCalls: [
              {
                'id': 'cell',
                'function': {
                  'name': 'execute_code',
                  'arguments': '{"code":"while(true){}"}',
                },
              },
            ],
          ),
          const StreamingChunk(
            content: 'That code ran too long. I can continue.',
          ),
        ],
        specs: [spec],
      );
      final contexts = InMemoryRuntimeRunContextRegistry();
      final bridge = CodeRpcBridgeImpl(
        _ExpiredCellSandbox(),
        rig.dispatcher,
        loadStdlib: () async => '',
      );
      rig.gateway.invokeCell = (request) async {
        contexts.bind(request.turn.run.id, request.turn);
        return KernelInvocationResult(
          kernelName: request.kernelName,
          result: await RuntimeExecuteCodeExecutor(contexts, bridge).execute(
            AgentCapabilityCall(
              run: request.turn.run,
              name: request.kernelName,
              arguments: Map<String, dynamic>.from(request.arguments),
              executionScope: null,
            ),
          ),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        );
      };
      final outcome = await rig.start().outcome;
      expect(outcome.reason, TurnStopReason.completed);
      expect(outcome.finalText, 'That code ran too long. I can continue.');
      expect(rig.service.calls, 2);
      final result = rig.service.seen.last.singleWhere(
        (row) => row.role == 'tool',
      );
      expect(jsonDecode(result.content)['error_type'], 'timed_out');
      expect(result.content, isNot(contains('cancelled')));
      final saved = rig.store.rows.singleWhere(
        (row) => row.role == SessionRole.tool,
      );
      expect(saved.effect, SessionEffect.none);
      expect(saved.display.extra['codeTimedOut'], true);
      expect(
        rig.store.rows.any(
          (r) =>
              r.display.extra['runtimeNoticeKey'] ==
              'agentRuntimeTurnCancelled',
        ),
        false,
      );
    },
  );
}

class _ExpiredCellSandbox implements AgentCodeRpcSandbox {
  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    request.onWorkTimeout?.call();
    return CodeRunResult.timedOut(request.timeoutMs);
  }
}
