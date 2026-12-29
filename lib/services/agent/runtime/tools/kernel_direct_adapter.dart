// SPDX-License-Identifier: MIT
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/tool_surface.dart';
import 'media/image_result.dart';

/// Sends a model call to one existing kernel capability unchanged.
class KernelDirectAdapter implements ToolAdapter {
  const KernelDirectAdapter(this.kernelName, {this.files});
  final String kernelName;
  final WorkspaceFileStore Function()? files;

  @override
  String get adapterId => 'direct:$kernelName';

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    PlannedKernelInvocation(kernelName, ctx.arguments),
  ];

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      _outcome(ctx, await ctx.kernel.call(kernelName, ctx.arguments));

  Future<ToolExecutionOutcome> _outcome(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    final attachments = result.result.imageAttachments;
    if (attachments.isEmpty) return ToolExecutionOutcome.fromKernel(result);
    final store = files?.call();
    if (store == null) {
      return ToolExecutionOutcome.error(
        'Image result storage unavailable.',
        effect:
            result.dispatched &&
                result.purity == AgentCapabilityPurity.sideEffecting
            ? SessionEffect.unknown
            : SessionEffect.none,
      );
    }
    return imageToolOutcome(ctx, result, () => store);
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => _outcome(ctx, pausedResult);
}

/// Preserves a frozen schema while refusing a binding lost after restart.
class MissingToolAdapter implements ToolAdapter {
  const MissingToolAdapter(this.adapterId);
  @override
  final String adapterId;
  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) => null;
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      ToolExecutionOutcome.error(
        'This tool is no longer available on this device.',
      );
  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => execute(ctx);
}
