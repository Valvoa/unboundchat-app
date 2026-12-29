// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/models/data/repositories/model_repository.dart';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/tool_surface.dart';
import 'code_rpc_bridge.dart';
import '../research/research_completion.dart';

/// Kernel executor for a JavaScript cell with bounded, approved tool RPC.
class RuntimeExecuteCodeExecutor implements AgentCapabilityExecutor {
  const RuntimeExecuteCodeExecutor(this.contexts, this.bridge);
  final RuntimeRunContextRegistry contexts;
  final CodeRpcBridge bridge;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_execute_code',
    description: 'Run JavaScript with approved tool RPC.',
    parameters: {
      'type': 'object',
      'properties': {
        'code': {'type': 'string', 'maxLength': 40000},
        'timeout_seconds': {'type': 'integer'},
        '_executeCodeCallId': {'type': 'string'},
      },
      'required': ['code'],
    },
    requiredPermissionCategory: AgentPermissionCategory.codeExecution,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final turn = contexts.lookup(call.run.id);
    final code = call.arguments['code'];
    if (turn == null) {
      return const AgentCapabilityResult(
        data: {
          'error': 'Runtime context missing.',
          'error_type': 'runtime_context_missing',
        },
        error: 'Runtime context missing.',
      );
    }
    if (code is! String || code.trim().isEmpty || code.length > 40000) {
      return AgentCapabilityResult.failure('Invalid JavaScript request.');
    }
    final timeout = call.arguments['timeout_seconds'];
    if (timeout != null &&
        (timeout is! num ||
            !timeout.isFinite ||
            timeout != timeout.roundToDouble())) {
      return AgentCapabilityResult.failure(
        'timeout_seconds must be an integer.',
      );
    }
    final seconds = timeout == null
        ? 30
        : (timeout as num).clamp(5, 300).toInt();
    final research = ResearchCompletion.forTurn(turn);
    final executionTurn =
        research?.bindInvocation(turn, cancelled: call.cancellationSignal) ??
        turn;
    final result = await bridge.run(
      turn: executionTurn,
      executeCodeCallId:
          call.arguments['_executeCodeCallId'] as String? ??
          'execute_code:${call.run.id}',
      code: code,
      wallClock: Duration(seconds: seconds),
    );
    return AgentCapabilityResult.ok({
      ...result.toToolData(),
      'rpcCalls': result.rpcCalls,
    });
  }
}

/// Publishes execute_code only where the platform has a code sandbox.
class CodeRuntimeToolFamily implements RuntimeToolFamily {
  const CodeRuntimeToolFamily(this.available);
  final bool available;

  @override
  String get familyId => 'code';

  @override
  Map<String, ToolAdapter> get adapters => const {
    'execute_code': ExecuteCodeToolAdapter(),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => available
      ? [
          RuntimeToolSpec(
            name: 'execute_code',
            functionSchema: schemas.functionSchema(
              'execute_code',
              dynamicContext: {
                'nativeWebSearchAvailable':
                    request.platform.name != 'fuchsia' &&
                    !(request.modelProfile.supportsServerWebSearch &&
                        {
                          ApiProviderType.openRouter,
                          ApiProviderType.chatGpt,
                        }.contains(request.model.provider)),
              },
            ),
            binding: const KernelAdapterBinding('execute_code'),
            parallelClass: ToolParallelClass.barrier,
            effectClass: ToolEffectClass.external,
            kernelNames: const {'v2_execute_code'},
            familyId: familyId,
          ),
        ]
      : const [];
}

/// Keeps the RPC audit in display metadata, outside the model's tool text.
class ExecuteCodeToolAdapter implements ToolAdapter {
  const ExecuteCodeToolAdapter();
  @override
  String get adapterId => 'execute_code';

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    PlannedKernelInvocation('v2_execute_code', _arguments(ctx)),
  ];

  Map<String, Object?> _arguments(ToolInvocationContext ctx) => {
    'code': ctx.arguments['code'],
    if (ctx.arguments.containsKey('timeout_seconds'))
      'timeout_seconds': _integerTimeout(ctx.arguments['timeout_seconds']),
    '_executeCodeCallId': ctx.toolCallId,
  };

  // JSON numbers may arrive as doubles. Normalize before the kernel's integer
  // schema check while leaving fractional values invalid.
  Object? _integerTimeout(Object? value) =>
      value is double && value.isFinite && value == value.roundToDouble()
      ? value.toInt()
      : value;

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      _format(await ctx.kernel.call('v2_execute_code', _arguments(ctx)));

  ToolExecutionOutcome _format(KernelInvocationResult result) {
    final data = Map<String, Object?>.from(result.result.data);
    final rpcCalls = data.remove('rpcCalls');
    final base = ToolExecutionOutcome.fromKernel(result);
    return ToolExecutionOutcome(
      content: jsonEncode(data),
      outcome: base.outcome,
      // A pure loop has no admitted tool or output-file effect to be uncertain.
      effect: data['error_type'] == 'timed_out' && data['tool_calls_made'] == 0
          ? SessionEffect.none
          : base.effect,
      display: {
        if (rpcCalls is List) 'rpcCalls': rpcCalls,
        if (data['error_type'] == 'timed_out') 'codeTimedOut': true,
      },
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => _format(pausedResult);
}
