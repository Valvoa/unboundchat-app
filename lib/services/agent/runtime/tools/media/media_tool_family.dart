// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import 'image_result.dart';

/// Connects Hermes vision, image and speech tools to device capabilities.
class MediaRuntimeToolFamily implements RuntimeToolFamily {
  MediaRuntimeToolFamily(
    this.files,
    this.runFiles, {
    required this.imageAvailable,
    required this.speechAvailable,
  });

  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;
  final bool Function() imageAvailable;
  final bool Function() speechAvailable;

  @override
  String get familyId => 'media';

  @override
  Map<String, ToolAdapter> get adapters => {
    'vision_analyze': VisionToolAdapter(files),
    'image_generate': GeneratedMediaToolAdapter(
      'image_generate',
      files,
      runFiles,
    ),
    'text_to_speech': GeneratedMediaToolAdapter(
      'text_to_speech',
      files,
      runFiles,
    ),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    if (request.model.supportsVision)
      RuntimeToolSpec(
        name: 'vision_analyze',
        functionSchema: schemas.functionSchema('vision_analyze'),
        binding: const KernelAdapterBinding('vision_analyze'),
        parallelClass: ToolParallelClass.parallelSafe,
        effectClass: ToolEffectClass.readOnly,
        kernelNames: const {
          'v2_vision_analyze_file',
          'v2_project_vision_analyze_file',
          'v2_vision_analyze_url',
          'v2_vision_analyze_data',
        },
        familyId: familyId,
      ),
    if (imageAvailable())
      RuntimeToolSpec(
        name: 'image_generate',
        functionSchema: schemas.functionSchema('image_generate'),
        binding: const KernelAdapterBinding('image_generate'),
        parallelClass: ToolParallelClass.parallelSafe,
        effectClass: ToolEffectClass.localWrite,
        kernelNames: const {'agent_generate_image'},
        familyId: familyId,
      ),
    if (speechAvailable())
      RuntimeToolSpec(
        name: 'text_to_speech',
        functionSchema: schemas.functionSchema('text_to_speech'),
        binding: const KernelAdapterBinding('text_to_speech'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.localWrite,
        kernelNames: const {'agent_text_to_speech'},
        familyId: familyId,
      ),
  ];
}

/// Routes a workspace path or public URL to its own permission category.
class VisionToolAdapter implements ToolAdapter {
  const VisionToolAdapter(this.files);
  final WorkspaceFileStore Function() files;
  @override
  String get adapterId => 'vision_analyze';

  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    if (ctx.arguments.containsKey('path') &&
        ctx.arguments.containsKey('image_url')) {
      return null;
    }
    final raw = ctx.arguments['path'] ?? ctx.arguments['image_url'];
    if (raw is! String) return null;
    if (raw.startsWith('data:image/')) {
      return PlannedKernelInvocation('v2_vision_analyze_data', {
        'data_url': raw,
        'question': ctx.arguments['question'],
      });
    }
    final uri = Uri.tryParse(raw);
    if (uri != null && {'https', 'http'}.contains(uri.scheme)) {
      return PlannedKernelInvocation('v2_vision_analyze_url', {
        'url': raw,
        'question': ctx.arguments['question'],
      });
    }
    final path = WorkspacePath.tryParse(raw);
    if (path == null || path.mount == WorkspaceMount.home) return null;
    return PlannedKernelInvocation(
      path.mount == WorkspaceMount.project
          ? 'v2_project_vision_analyze_file'
          : 'v2_vision_analyze_file',
      {'path': path.display, 'question': ctx.arguments['question']},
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
    if (call == null) {
      return ToolExecutionOutcome.error(
        'Use path for workspace files (/chat/... or /project/...), or '
        'image_url for a public http(s) URL or data:image URL. '
        'Provide only one source and a question.',
        code: 'invalid_arguments',
      );
    }
    return imageToolOutcome(
      ctx,
      await ctx.kernel.call(call.kernelName, call.arguments),
      files,
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => imageToolOutcome(ctx, pausedResult, files);
}

/// Imports legacy generated media into the chat's persistent workspace.
class GeneratedMediaToolAdapter implements ToolAdapter {
  const GeneratedMediaToolAdapter(this.adapterId, this.files, this.runFiles);
  @override
  final String adapterId;
  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;

  PlannedKernelInvocation _call(ToolInvocationContext ctx) {
    if (adapterId == 'image_generate') {
      final ratio = switch (ctx.arguments['aspect_ratio']) {
        'portrait' => '9:16',
        'landscape' => '16:9',
        _ => '1:1',
      };
      return PlannedKernelInvocation('agent_generate_image', {
        'prompt': ctx.arguments['prompt'],
        'aspect_ratio': ratio,
      });
    }
    return PlannedKernelInvocation('agent_text_to_speech', {
      'text': ctx.arguments['text'],
    });
  }

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    _call(ctx),
  ];

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    if (result.result.hasError) return ToolExecutionOutcome.fromKernel(result);
    ctx.turn.token.throwIfCancelled();
    final id = result.result.data['file_id']?.toString();
    final candidates = await runFiles.getFiles(ctx.turn.run.id);
    final file = candidates
        .where((item) => item.syncId == id || item.id.toString() == id)
        .firstOrNull;
    if (file == null) {
      return ToolExecutionOutcome.error('Generated file missing.');
    }
    final bytes = await runFiles.readStoredFileBytes(
      runId: ctx.turn.run.id,
      fileId: file.id,
    );
    if (bytes == null) {
      return ToolExecutionOutcome.error('Generated file missing.');
    }
    final safeId = ctx.toolCallId.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
    final requested = ctx.arguments['output_path'];
    final path = adapterId == 'text_to_speech' && requested is String
        ? WorkspacePath.parse(requested)
        : WorkspacePath.parse(
            adapterId == 'image_generate'
                ? '/chat/images/$safeId-${file.fileName}'
                : '/chat/audio/$safeId-${file.fileName}',
          );
    ctx.turn.token.throwIfCancelled();
    final WorkspaceEntry entry;
    try {
      entry = await files().writeBytes(
        ctx.turn.workspace,
        path,
        Uint8List.fromList(bytes),
        mimeType: file.mimeType ?? 'application/octet-stream',
        actor: WorkspaceActor.agent,
        originRunId: ctx.turn.run.id,
        expectation: const WorkspaceFileExpectation.absent(),
        beforePublication: ctx.turn.token.throwIfCancelled,
      );
    } on WorkspaceException catch (error) {
      // The dispatcher owns the terminal tool failure; retain the publication
      // conflict's stable cause here rather than reporting successful media.
      AppLogger.instance.event(
        LogEvents.agentRuntimeObservationDegraded,
        fields: asyncFailureFields(
          error,
          source: 'media_tool_family',
          operation: adapterId,
          category: 'agent',
        ),
      );
      if (error.errorCode == AppErrorCode.workspaceRevisionConflict) {
        return ToolExecutionOutcome.error(
          'Output file already exists.',
          code: AppErrorCode.workspaceRevisionConflict,
        );
      }
      rethrow;
    }
    ctx.turn.token.throwIfCancelled();
    final outcome = adapterId == 'image_generate'
        ? await imageToolOutcome(
            ctx,
            result,
            files,
            extraData: {'path': path.display},
            publishedImages: {0: entry},
          )
        : ToolExecutionOutcome.fromKernel(
            result,
            mapData: (data) => {...data, 'path': path.display},
          );
    return ToolExecutionOutcome(
      content: outcome.content,
      images: outcome.images,
      outcome: outcome.outcome,
      effect: outcome.effect,
      display: {'path': path.display},
    );
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    if (adapterId == 'text_to_speech' &&
        ctx.arguments['output_path'] is String) {
      final path = WorkspacePath.tryParse(
        ctx.arguments['output_path'] as String,
      );
      if (path == null ||
          path.mount == WorkspaceMount.project ||
          !path.name.toLowerCase().endsWith('.wav')) {
        return ToolExecutionOutcome.error(
          'Choose a WAV path in /chat or /home.',
        );
      }
      if (await files().stat(ctx.turn.workspace, path) != null) {
        return ToolExecutionOutcome.error('Output file already exists.');
      }
    }
    final call = _call(ctx);
    return _finish(ctx, await ctx.kernel.call(call.kernelName, call.arguments));
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => _finish(ctx, pausedResult);
}
