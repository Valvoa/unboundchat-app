// SPDX-License-Identifier: MIT
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import 'transcribe_audio_executor.dart';

/// The model-facing schema for audio that is already in the workspace.
const transcribeAudioSchema = <String, dynamic>{
  'name': 'transcribe_audio',
  'description':
      'Use transcribe_audio for speech in an attached or workspace audio file; '
      'returns the transcript using the configured transcription helper.',
  'parameters': transcribeAudioParameters,
};

/// Available even without a helper so the model gets a typed configuration error.
class AudioRuntimeToolFamily implements RuntimeToolFamily {
  const AudioRuntimeToolFamily();
  @override
  String get familyId => 'audio';
  @override
  Map<String, ToolAdapter> get adapters => const {
    'transcribe_audio': TranscribeAudioAdapter(),
  };
  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'transcribe_audio',
      functionSchema: schemas.functionSchema('transcribe_audio'),
      binding: const KernelAdapterBinding('transcribe_audio'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.external,
      kernelNames: const {'v2_transcribe_audio', 'v2_project_transcribe_audio'},
      familyId: familyId,
      untrustedOutput: true,
    ),
  ];
}

/// Chooses the existing chat/home or project read permission boundary.
class TranscribeAudioAdapter implements ToolAdapter {
  const TranscribeAudioAdapter();
  @override
  String get adapterId => 'transcribe_audio';
  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    final raw = ctx.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    return path == null
        ? null
        : PlannedKernelInvocation(
            path.mount == WorkspaceMount.project
                ? 'v2_project_transcribe_audio'
                : 'v2_transcribe_audio',
            {...ctx.arguments, 'path': path.display},
          );
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    if (call == null) return ToolExecutionOutcome.error('Invalid audio path.');
    return ToolExecutionOutcome.fromKernel(
      await ctx.kernel.call(call.kernelName, call.arguments),
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => ToolExecutionOutcome.fromKernel(pausedResult);
}
