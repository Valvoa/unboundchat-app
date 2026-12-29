// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';

import 'package:crypto/crypto.dart';

import '../../../../../core/errors/exceptions.dart';

import '../../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import '../files/file_tool_family.dart';
import '../files/run_workspace_bridge.dart';

/// Keeps the app's document and OCR tools until bundled skills reach parity.
class DocumentRuntimeToolFamily implements RuntimeToolFamily {
  DocumentRuntimeToolFamily(this.files, this.runFiles);

  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;

  @override
  String get familyId => 'documents';

  @override
  Map<String, ToolAdapter> get adapters => {
    'document_write': DocumentWriteToolAdapter(files, runFiles),
    'ocr_extract': DocumentInspectToolAdapter('ocr_extract', files, runFiles),
    'ui_annotate': DocumentInspectToolAdapter('ui_annotate', files, runFiles),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'document_write',
      functionSchema: documentWriteSchema,
      binding: const KernelAdapterBinding('document_write'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.localWrite,
      kernelNames: const {
        'agent_workspace_write_docx_artifact',
        'agent_workspace_write_pdf_artifact',
        'agent_workspace_write_xlsx_artifact',
        'agent_workspace_write_pptx_artifact',
      },
      familyId: familyId,
    ),
    for (final name in ['ocr_extract', 'ui_annotate'])
      RuntimeToolSpec(
        name: name,
        functionSchema: name == 'ocr_extract'
            ? ocrExtractSchema
            : uiAnnotateSchema,
        binding: KernelAdapterBinding(name),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.readOnly,
        untrustedOutput: name == 'ocr_extract',
        kernelNames: name == 'ocr_extract'
            ? const {
                'v2_pdf_read',
                'v2_project_pdf_read',
                'agent_workspace_extract_ocr',
                'agent_project_extract_ocr',
              }
            : const {
                'agent_workspace_annotate_ui_screenshot',
                'agent_project_annotate_ui_screenshot',
              },
        familyId: familyId,
      ),
  ];
}

/// Model schema for one generated Office or PDF artifact.
const documentWriteSchema = <String, Object?>{
  'type': 'function',
  'function': {
    'name': 'document_write',
    'description': 'Create a DOCX, PDF, XLSX or PPTX file in /chat.',
    'parameters': {
      'type': 'object',
      'properties': {
        'format': {
          'type': 'string',
          'enum': ['docx', 'pdf', 'xlsx', 'pptx'],
        },
        'path': {'type': 'string'},
        'spec': {'type': 'object'},
      },
      'required': ['format', 'path', 'spec'],
    },
  },
};

/// Model schema for reading text and tables from an image or PDF.
const ocrExtractSchema = <String, Object?>{
  'type': 'function',
  'function': {
    'name': 'ocr_extract',
    'description':
        'Read bounded text and tables from an image or PDF in /chat or '
        '/project. PDFs use local text first; model OCR runs only after a '
        'confirmed empty text layer. Files in /home are not supported.',
    'parameters': {
      'type': 'object',
      'properties': {
        'path': {
          'type': 'string',
          'description': 'Workspace image or PDF path in /chat or /project.',
        },
        'purpose': {'type': 'string'},
      },
      'required': ['path'],
    },
  },
};

/// Model schema for reading UI element positions from a screenshot.
const uiAnnotateSchema = <String, Object?>{
  'type': 'function',
  'function': {
    'name': 'ui_annotate',
    'description':
        'Describe UI elements and likely issues in a screenshot in /chat or '
        '/project. Files in /home are not supported.',
    'parameters': {
      'type': 'object',
      'properties': {
        'path': {
          'type': 'string',
          'description': 'Workspace screenshot path in /chat or /project.',
        },
        'purpose': {'type': 'string'},
      },
      'required': ['path'],
    },
  },
};

/// Creates a legacy document, then moves its bytes into the persistent chat.
class DocumentWriteToolAdapter implements ToolAdapter {
  const DocumentWriteToolAdapter(this.files, this.runFiles);
  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;
  @override
  String get adapterId => 'document_write';

  WorkspacePath? _path(ToolInvocationContext ctx) {
    final raw = ctx.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    return path?.mount == WorkspaceMount.chat ? path : null;
  }

  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    final path = _path(ctx);
    final format = ctx.arguments['format'];
    final spec = ctx.arguments['spec'];
    if (path == null ||
        !{'docx', 'pdf', 'xlsx', 'pptx'}.contains(format) ||
        spec is! Map ||
        !path.name.toLowerCase().endsWith('.$format')) {
      return null;
    }
    return PlannedKernelInvocation('agent_workspace_write_${format}_artifact', {
      ...spec.cast<String, Object?>(),
      'file_name': path.name,
    });
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    if (result.result.hasError) return ToolExecutionOutcome.fromKernel(result);
    ctx.turn.token.throwIfCancelled();
    final path = _path(ctx)!;
    final id = result.result.data['file_id']?.toString();
    final file = (await runFiles.getFiles(ctx.turn.run.id))
        .where((item) => item.syncId == id || item.id.toString() == id)
        .firstOrNull;
    if (file == null) {
      return ToolExecutionOutcome.error('Document file missing.');
    }
    final bytes = await runFiles.readStoredFileBytes(
      runId: ctx.turn.run.id,
      fileId: file.id,
    );
    if (bytes == null) {
      return ToolExecutionOutcome.error('Document file missing.');
    }
    ctx.turn.token.throwIfCancelled();
    try {
      await files().writeBytes(
        ctx.turn.workspace,
        path,
        Uint8List.fromList(bytes),
        mimeType: file.mimeType ?? 'application/octet-stream',
        actor: WorkspaceActor.agent,
        expectation: const WorkspaceFileExpectation.absent(),
        originRunId: ctx.turn.run.id,
      );
    } on WorkspaceException catch (error) {
      if (error.errorCode != AppErrorCode.workspaceRevisionConflict) rethrow;
      return ToolExecutionOutcome.error(
        'Document destination ${path.display} now exists at revision '
        '${error.currentRevision}. Choose a new path.',
        code: AppErrorCode.workspaceRevisionConflict,
      );
    }
    return ToolExecutionOutcome.fromKernel(
      result,
      mapData: (data) => {...data, 'path': path.display},
    );
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    final path = _path(ctx);
    if (call == null || path == null) {
      return ToolExecutionOutcome.error('Invalid document request.');
    }
    if (await files().stat(ctx.turn.workspace, path) != null) {
      return ToolExecutionOutcome.error(
        'Read or choose a new file path before replacing it.',
      );
    }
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

/// Exports a /chat or /project file only to the app's guarded OCR capability.
class DocumentInspectToolAdapter implements ToolAdapter {
  const DocumentInspectToolAdapter(this.adapterId, this.files, this.runFiles);
  @override
  final String adapterId;
  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;

  WorkspacePath? _path(ToolInvocationContext ctx) {
    final raw = ctx.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    return path?.mount == WorkspaceMount.home ? null : path;
  }

  String get _suffix =>
      adapterId == 'ocr_extract' ? 'extract_ocr' : 'annotate_ui_screenshot';

  ToolExecutionOutcome _outcome(KernelInvocationResult result) =>
      ToolExecutionOutcome.fromKernel(
        result,
        mapData: (data) => {
          ...data,
          if (adapterId == 'ocr_extract' &&
              result.result.hasError &&
              data['error_type'] == null)
            'error_type': AppErrorCode.agentOcrFailureUnclassified,
        },
      );

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) => null;

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) =>
      _inspect(ctx);

  Future<ToolExecutionOutcome> _inspect(
    ToolInvocationContext ctx, {
    KernelInvocationResult? localPdfResult,
  }) async {
    final path = _path(ctx);
    if (path == null) {
      return ToolExecutionOutcome.error(
        'Invalid workspace path.',
        code: AppErrorCode.workspacePathInvalid,
      );
    }
    Map? emptyPdfSource;
    var entry =
        path.mount == WorkspaceMount.project || adapterId == 'ocr_extract'
        ? await files().stat(ctx.turn.workspace, path)
        : null;
    if (path.mount == WorkspaceMount.project &&
        (entry == null || entry.kind != WorkspaceEntryKind.file)) {
      return ToolExecutionOutcome.error(
        'Project inspection source not found.',
        code: AppErrorCode.workspaceNotFound,
      );
    }
    if (adapterId == 'ocr_extract' &&
        (localPdfResult != null ||
            entry?.mimeType == 'application/pdf' ||
            path.name.toLowerCase().endsWith('.pdf'))) {
      var local =
          localPdfResult ??
          await ctx.kernel.call(fileKernelName('pdf_read', path), {
            'path': path.display,
            'pages': 20,
          });
      // A resumed continuation has no durable proof of the preceding empty
      // pages. Recheck from page one under the now-restored read permission.
      final resumedPages = local.result.data['pages'];
      if (localPdfResult != null &&
          resumedPages is List &&
          resumedPages.isNotEmpty &&
          resumedPages.first is Map &&
          (resumedPages.first as Map)['page'] is int &&
          (resumedPages.first as Map)['page'] != 1) {
        local = await ctx.kernel.call(fileKernelName('pdf_read', path), {
          'path': path.display,
          'pages': 20,
        });
      }
      final source = local.result.data['source'];
      final pageCount = local.result.data['page_count'];
      var checkedPages = 0;
      // Bound work as well as each individual read. A partial or failed read
      // retains its native continuation/error; it never proves emptiness.
      for (var batch = 0; batch < 50; batch++) {
        ctx.turn.token.throwIfCancelled();
        final data = local.result.data;
        final pages = data['pages'];
        if (local.result.hasError ||
            pages is! List ||
            pages.isEmpty ||
            pages.length > 20 ||
            data['page_count'] != pageCount ||
            pageCount is! int ||
            !pages.asMap().entries.every((item) {
              final row = item.value;
              return row is Map &&
                  (row['page'] == null ||
                      row['page'] == checkedPages + item.key + 1) &&
                  row['status'] == 'no_extractable_text' &&
                  row['text'] is String &&
                  (row['text'] as String).trim().isEmpty;
            })) {
          return _outcome(local);
        }
        if (checkedPages > 0) {
          final current = data['source'];
          if (source is! Map ||
              current is! Map ||
              current['file_uuid'] != source['file_uuid'] ||
              current['revision'] != source['revision'] ||
              current['sha256'] != source['sha256']) {
            return _pdfSourceChanged();
          }
        }
        checkedPages += pages.length;
        if (data['next_page'] == null && checkedPages == pageCount) break;
        if (batch == 49 ||
            checkedPages >= pageCount ||
            data['next_page'] != checkedPages + 1 ||
            data['next_char'] != 0 ||
            source is! Map ||
            source['file_uuid'] is! String ||
            source['revision'] is! int ||
            source['sha256'] is! String) {
          return _outcome(local);
        }
        local = await ctx.kernel.call(fileKernelName('pdf_read', path), {
          'path': path.display,
          'page': checkedPages + 1,
          'pages': 20,
          'expected_file_uuid': source['file_uuid'],
          'expected_revision': source['revision'],
          'expected_sha256': source['sha256'],
        });
      }
      entry = await files().stat(ctx.turn.workspace, path);
      if (entry == null ||
          source is! Map ||
          source['file_uuid'] != entry.fileUuid ||
          source['revision'] != entry.revision ||
          (entry.contentHash != null &&
              source['sha256'] != entry.contentHash)) {
        return _pdfSourceChanged();
      }
      emptyPdfSource = source;
    }
    final arguments = <String, Object?>{
      if (ctx.arguments['purpose'] != null) 'purpose': ctx.arguments['purpose'],
    };
    // Pin metadata before asking. The project capability admits the read before
    // resolving the immutable revision for the separate provider approval.
    if (path.mount == WorkspaceMount.project) {
      return _outcome(
        await ctx.kernel.call('agent_project_$_suffix', {
          ...arguments,
          '_workspace_path': path.display,
          '_workspace_file_uuid': entry!.fileUuid,
          '_workspace_revision': entry.revision,
          '_workspace_project_id': ctx.turn.workspace.projectId,
          '_workspace_conversation_id': ctx.turn.workspace.conversationId,
        }),
      );
    }
    final bridge = RunWorkspaceBridge(runFiles: runFiles, store: files());
    final fileId = await bridge.exportToRun(
      run: ctx.turn.run,
      scope: ctx.turn.workspace,
      path: path,
    );
    if (emptyPdfSource != null) {
      // OCR must receive the same empty text-layer bytes, even if the path was
      // replaced while the legacy run-file copy was being made.
      final exported = await runFiles.readStoredFileBytes(
        runId: ctx.turn.run.id,
        fileId: fileId,
      );
      ctx.turn.token.throwIfCancelled();
      if (exported == null ||
          sha256.convert(exported).toString() != emptyPdfSource['sha256']) {
        return _pdfSourceChanged();
      }
    }
    arguments['file_id'] = fileId.toString();
    return _outcome(
      await ctx.kernel.call('agent_workspace_$_suffix', arguments),
    );
  }

  ToolExecutionOutcome _pdfSourceChanged() {
    const error = WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    AppLogger.instance.event(
      LogEvents.agentRuntimeObservationDegraded,
      fields: asyncFailureFields(
        error,
        source: 'document_tool_family',
        operation: 'ocr_extract',
        category: 'agent',
      ),
    );
    return ToolExecutionOutcome.error(
      'PDF source changed. Read its current revision before OCR.',
      code: AppErrorCode.workspaceRevisionConflict,
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    if (pausedResult.kernelName.endsWith('_pdf_read')) {
      return _inspect(ctx, localPdfResult: pausedResult);
    }
    return _outcome(pausedResult);
  }
}
