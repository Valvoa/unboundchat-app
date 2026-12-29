// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/database.dart';
import '../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../features/agent/domain/agent_capability.dart';
import '../../../features/agent/domain/agent_permission.dart';
import '../../../features/projects/data/repositories/project_repository.dart';
import '../../../features/workspace/domain/workspace_file_store.dart';
import '../../../features/workspace/domain/workspace_path.dart';
import '../runtime/contracts/run_context_registry.dart';
import '../agent_table_transform.dart';
import 'agent_ocr_engine.dart';

/// Prepares the bytes that an OCR or annotation tool will send to its model.
abstract interface class AgentOcrEgressPreparation {
  /// Local content authority must be admitted before preparing provider bytes.
  AgentPermissionCategory get readPermissionCategory;
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call);
}

String ocrEgressHandle(AgentCapabilityCall call) =>
    call.arguments['_workspace_path'] != null
    ? '_workspace_path'
    : call.arguments['file_id'] != null
    ? 'file_id'
    : 'file_name';

Future<(String, List<int>)?> _prepareWorkspaceOcrEgress(
  AgentWorkspaceRepository repository,
  AgentCapabilityCall call, {
  bool annotation = false,
}) async {
  call.throwIfCancelled();
  final file = (await _resolveWorkspaceFile(repository, call)).file;
  if (file == null) return null;
  final info = annotation
      ? _workspaceUiScreenshotSourceInfo(file)
      : _workspaceOcrSourceInfo(file);
  if (info == null ||
      _sizeError(
            info.kind,
            file.fileSize,
            sourceLabel: 'Workspace OCR source',
          ) !=
          null) {
    return null;
  }
  final source = await repository.readStoredFileBytesBounded(
    runId: call.run.id,
    fileId: file.id,
    maxBytes: _maxOcrImageBytes,
  );
  call.throwIfCancelled();
  return source == null || source.tooLarge
      ? null
      : (file.fileName, List<int>.unmodifiable(source.bytes));
}

Future<(String, List<int>)?> _prepareProjectOcrEgress(
  ProjectRepository repository,
  AgentCapabilityCall call,
) async {
  final resolved = await _resolveProjectFile(repository, call);
  final project = resolved.project;
  final file = resolved.file;
  if (project == null || file == null) return null;
  final bytes = await repository.readProjectFileBytes(
    projectId: project.id,
    fileId: file.id,
    maxBytes: _maxOcrImageBytes,
  );
  return bytes == null ? null : (file.fileName, List<int>.unmodifiable(bytes));
}

/// Returns bounded OCR output for a workspace image or PDF without persisting it.
class AgentWorkspaceExtractOcrCapability
    implements AgentCapabilityExecutor, AgentOcrEgressPreparation {
  const AgentWorkspaceExtractOcrCapability(
    this.workspaceRepository,
    this.ocrEngine,
  );

  final AgentWorkspaceRepository workspaceRepository;
  final AgentOcrEngine? ocrEngine;

  @override
  AgentPermissionCategory get readPermissionCategory =>
      AgentPermissionCategory.workspaceContentRead;

  @override
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call) =>
      _prepareWorkspaceOcrEgress(workspaceRepository, call);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_extract_ocr',
    egress: [
      AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'file_name', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'purpose', kind: AgentEgressKind.requestBody),
      AgentEgressField(
        argument: 'max_text_chars',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_tables',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_table_rows',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_charts',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_chart_series',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_chart_points',
        kind: AgentEgressKind.requestBody,
      ),
    ],
    description:
        'Extract bounded OCR text, table candidates with CSV previews, and '
        'approximate chart summaries from a workspace image or PDF by file_id '
        'or exact file_name. This returns OCR output only as a tool result; '
        'use an explicit artifact writer if the user asks to save it.',
    requiredPermissionCategory: AgentPermissionCategory.ocrImageExtraction,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.workspaceContentRead,
    ],
    parameters: _ocrParameters,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final engine = ocrEngine;
    if (engine == null) {
      return AgentCapabilityResult.failure('OCR model service unavailable.');
    }
    final resolved = await _resolveWorkspaceFile(workspaceRepository, call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace OCR source not found.',
      );
    }
    final sourceInfo = _workspaceOcrSourceInfo(file);
    if (sourceInfo == null) {
      return const AgentCapabilityResult(
        data: {'error_code': 'unsupported_format'},
        error: 'Workspace file is not a supported OCR image or PDF.',
      );
    }
    final modelError = _modelSupportError(call, sourceInfo.kind);
    if (modelError != null) return AgentCapabilityResult.failure(modelError);
    final sizeError = _sizeError(
      sourceInfo.kind,
      file.fileSize,
      sourceLabel: 'Workspace OCR source',
    );
    if (sizeError != null) return AgentCapabilityResult.failure(sizeError);

    final prepared = call.preparedEgressBytes[ocrEgressHandle(call)];
    final stored = prepared == null
        ? await workspaceRepository.readStoredFileBytesBounded(
            runId: call.run.id,
            fileId: file.id,
            maxBytes: _maxOcrImageBytes,
          )
        : null;
    if (stored?.tooLarge == true) {
      return AgentCapabilityResult.failure(
        _sizeError(
          sourceInfo.kind,
          _maxOcrImageBytes + 1,
          sourceLabel: 'Workspace OCR source',
        )!,
      );
    }
    final bytes = prepared ?? stored?.bytes;
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Workspace OCR source not found.');
    }
    final byteSizeError = _sizeError(
      sourceInfo.kind,
      bytes.length,
      sourceLabel: 'Workspace OCR source',
    );
    if (byteSizeError != null) {
      return AgentCapabilityResult.failure(byteSizeError);
    }

    return _runOcr(
      call: call,
      engine: engine,
      source: AgentOcrSource(
        bytes: bytes,
        mimeType: sourceInfo.mimeType,
        fileName: file.fileName,
        kind: sourceInfo.kind,
      ),
      sourceFields: {
        'source_kind': sourceInfo.kind.name,
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': sourceInfo.mimeType,
        'size_bytes': bytes.length,
      },
    );
  }
}

/// Inspects a workspace screenshot and returns bounded UI annotations in memory.
class AgentWorkspaceAnnotateUiScreenshotCapability
    implements AgentCapabilityExecutor, AgentOcrEgressPreparation {
  const AgentWorkspaceAnnotateUiScreenshotCapability(
    this.workspaceRepository,
    this.annotationEngine,
  );

  final AgentWorkspaceRepository workspaceRepository;
  final AgentUiAnnotationEngine? annotationEngine;

  @override
  AgentPermissionCategory get readPermissionCategory =>
      AgentPermissionCategory.workspaceContentRead;

  @override
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call) =>
      _prepareWorkspaceOcrEgress(workspaceRepository, call, annotation: true);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_annotate_ui_screenshot',
    egress: [
      AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'file_name', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'purpose', kind: AgentEgressKind.requestBody),
      AgentEgressField(
        argument: 'max_elements',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_issues',
        kind: AgentEgressKind.requestBody,
      ),
    ],
    description:
        'Identify visible UI elements, likely UI issues, and approximate '
        'normalized coordinates in a workspace screenshot image by file_id or '
        'exact file_name. Coordinates may be partial or unavailable. This '
        'returns annotation data only as a tool result; use an explicit '
        'workspace JSON or Markdown artifact writer if the user asks to save '
        'the annotation.',
    requiredPermissionCategory: AgentPermissionCategory.ocrImageExtraction,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.workspaceContentRead,
    ],
    parameters: _uiAnnotationParameters,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final engine = annotationEngine;
    if (engine == null) {
      return AgentCapabilityResult.failure(
        'UI annotation model service unavailable.',
      );
    }
    final resolved = await _resolveWorkspaceFile(workspaceRepository, call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace UI screenshot not found.',
      );
    }
    final sourceInfo = _workspaceUiScreenshotSourceInfo(file);
    if (sourceInfo == null) {
      return const AgentCapabilityResult(
        data: {'error_code': 'unsupported_format'},
        error: 'Workspace file is not a supported UI screenshot image.',
      );
    }
    final modelError = _uiModelSupportError(call);
    if (modelError != null) return AgentCapabilityResult.failure(modelError);
    final sizeError = _uiScreenshotSizeError(
      file.fileSize,
      sourceLabel: 'Workspace UI screenshot',
    );
    if (sizeError != null) return AgentCapabilityResult.failure(sizeError);

    final prepared = call.preparedEgressBytes[ocrEgressHandle(call)];
    final stored = prepared == null
        ? await workspaceRepository.readStoredFileBytesBounded(
            runId: call.run.id,
            fileId: file.id,
            maxBytes: _maxOcrImageBytes,
          )
        : null;
    if (stored?.tooLarge == true) {
      return AgentCapabilityResult.failure(
        _uiScreenshotSizeError(
          _maxOcrImageBytes + 1,
          sourceLabel: 'Workspace UI screenshot',
        )!,
      );
    }
    final bytes = prepared ?? stored?.bytes;
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure(
        'Workspace UI screenshot not found.',
      );
    }
    final byteSizeError = _uiScreenshotSizeError(
      bytes.length,
      sourceLabel: 'Workspace UI screenshot',
    );
    if (byteSizeError != null) {
      return AgentCapabilityResult.failure(byteSizeError);
    }

    return _runUiAnnotation(
      call: call,
      engine: engine,
      source: AgentOcrSource(
        bytes: bytes,
        mimeType: sourceInfo.mimeType,
        fileName: file.fileName,
        kind: AgentOcrSourceKind.image,
      ),
      sourceFields: {
        'source_kind': 'image',
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': sourceInfo.mimeType,
        'size_bytes': bytes.length,
      },
    );
  }
}

/// Returns bounded OCR output for a project image or PDF without persisting it.
class AgentProjectExtractOcrCapability
    implements AgentCapabilityExecutor, AgentOcrEgressPreparation {
  const AgentProjectExtractOcrCapability(
    this.projectRepository,
    this.ocrEngine, {
    this.workspaceFiles,
    this.contexts,
  });

  final ProjectRepository projectRepository;
  final AgentOcrEngine? ocrEngine;

  final Future<WorkspaceFileStore> Function()? workspaceFiles;
  final RuntimeRunContextRegistry? contexts;

  @override
  AgentPermissionCategory get readPermissionCategory =>
      AgentPermissionCategory.projectVaultRead;

  @override
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call) async {
    if (call.arguments['_workspace_path'] != null) {
      final source = await _projectWorkspaceSource(
        call,
        workspaceFiles,
        contexts,
        annotation: false,
      );
      return source == null ? null : (source.entry.path.name, source.bytes);
    }
    return _prepareProjectOcrEgress(projectRepository, call);
  }

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_extract_ocr',
    egress: [
      AgentEgressField(
        argument: '_workspace_path',
        kind: AgentEgressKind.upload,
      ),
      AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'file_name', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'purpose', kind: AgentEgressKind.requestBody),
      AgentEgressField(
        argument: 'max_text_chars',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_tables',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_table_rows',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_charts',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_chart_series',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_chart_points',
        kind: AgentEgressKind.requestBody,
      ),
    ],
    description:
        'Extract bounded OCR text, table candidates with CSV previews, and '
        'approximate chart summaries from an image or PDF in the attached '
        'project vault by file_id or exact file_name. This returns OCR output '
        'only as a tool result; use an explicit artifact writer if the user '
        'asks to save it.',
    requiredPermissionCategory: AgentPermissionCategory.ocrImageExtraction,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.projectVaultRead,
    ],
    parameters: _ocrParameters,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final engine = ocrEngine;
    if (engine == null) {
      return AgentCapabilityResult.failure('OCR model service unavailable.');
    }
    if (call.arguments['_workspace_path'] != null) {
      final source = await _projectWorkspaceSource(
        call,
        workspaceFiles,
        contexts,
        annotation: false,
      );
      if (source == null) {
        return AgentCapabilityResult.failure(
          'Project inspection source changed or is unavailable.',
        );
      }
      return _runOcr(
        call: call,
        engine: engine,
        source: AgentOcrSource(
          bytes: source.bytes,
          mimeType: source.info.mimeType,
          fileName: source.entry.path.name,
          kind: source.info.kind,
        ),
        sourceFields: {
          'source_kind': source.info.kind.name,
          'file_id': source.entry.fileUuid,
          'file_name': source.entry.path.name,
          'mime_type': source.info.mimeType,
          'size_bytes': source.bytes.length,
          'current_revision': source.entry.revision,
        },
      );
    }
    final resolved = await _resolveProjectFile(projectRepository, call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project OCR source not found.',
      );
    }
    final sourceInfo = _projectOcrSourceInfo(file);
    if (sourceInfo == null) {
      return const AgentCapabilityResult(
        data: {'error_code': 'unsupported_format'},
        error: 'Project file is not a supported OCR image or PDF.',
      );
    }
    final modelError = _modelSupportError(call, sourceInfo.kind);
    if (modelError != null) return AgentCapabilityResult.failure(modelError);
    final sizeError = _sizeError(
      sourceInfo.kind,
      file.fileSize,
      sourceLabel: 'Project OCR source',
    );
    if (sizeError != null) return AgentCapabilityResult.failure(sizeError);

    final bytes =
        call.preparedEgressBytes[ocrEgressHandle(call)] ??
        await projectRepository.readProjectFileBytes(
          projectId: project.id,
          fileId: file.id,
          maxBytes: _maxOcrImageBytes,
        );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Project OCR source not found.');
    }
    final byteSizeError = _sizeError(
      sourceInfo.kind,
      bytes.length,
      sourceLabel: 'Project OCR source',
    );
    if (byteSizeError != null) {
      return AgentCapabilityResult.failure(byteSizeError);
    }

    return _runOcr(
      call: call,
      engine: engine,
      source: AgentOcrSource(
        bytes: bytes,
        mimeType: sourceInfo.mimeType,
        fileName: file.fileName,
        kind: sourceInfo.kind,
      ),
      sourceFields: {
        'source_kind': sourceInfo.kind.name,
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': sourceInfo.mimeType,
        'size_bytes': bytes.length,
        'current_revision': file.currentRevision,
      },
    );
  }
}

/// Inspects a project screenshot and returns bounded UI annotations in memory.
class AgentProjectAnnotateUiScreenshotCapability
    implements AgentCapabilityExecutor, AgentOcrEgressPreparation {
  const AgentProjectAnnotateUiScreenshotCapability(
    this.projectRepository,
    this.annotationEngine, {
    this.workspaceFiles,
    this.contexts,
  });

  final ProjectRepository projectRepository;
  final AgentUiAnnotationEngine? annotationEngine;

  final Future<WorkspaceFileStore> Function()? workspaceFiles;
  final RuntimeRunContextRegistry? contexts;

  @override
  AgentPermissionCategory get readPermissionCategory =>
      AgentPermissionCategory.projectVaultRead;

  @override
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call) async {
    if (call.arguments['_workspace_path'] != null) {
      final source = await _projectWorkspaceSource(
        call,
        workspaceFiles,
        contexts,
        annotation: true,
      );
      return source == null ? null : (source.entry.path.name, source.bytes);
    }
    return _prepareProjectOcrEgress(projectRepository, call);
  }

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_project_annotate_ui_screenshot',
    egress: [
      AgentEgressField(
        argument: '_workspace_path',
        kind: AgentEgressKind.upload,
      ),
      AgentEgressField(argument: 'file_id', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'file_name', kind: AgentEgressKind.upload),
      AgentEgressField(argument: 'purpose', kind: AgentEgressKind.requestBody),
      AgentEgressField(
        argument: 'max_elements',
        kind: AgentEgressKind.requestBody,
      ),
      AgentEgressField(
        argument: 'max_issues',
        kind: AgentEgressKind.requestBody,
      ),
    ],
    description:
        'Identify visible UI elements, likely UI issues, and approximate '
        'normalized coordinates in an attached project screenshot image by '
        'file_id or exact file_name. Coordinates may be partial or unavailable. '
        'This returns annotation data only as a tool result; use an explicit '
        'workspace JSON or Markdown artifact writer if the user asks to save '
        'the annotation.',
    requiredPermissionCategory: AgentPermissionCategory.ocrImageExtraction,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    requiredPermissionCategories: [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.projectVaultRead,
    ],
    parameters: _uiAnnotationParameters,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final engine = annotationEngine;
    if (engine == null) {
      return AgentCapabilityResult.failure(
        'UI annotation model service unavailable.',
      );
    }
    if (call.arguments['_workspace_path'] != null) {
      final source = await _projectWorkspaceSource(
        call,
        workspaceFiles,
        contexts,
        annotation: true,
      );
      if (source == null) {
        return AgentCapabilityResult.failure(
          'Project inspection source changed or is unavailable.',
        );
      }
      return _runUiAnnotation(
        call: call,
        engine: engine,
        source: AgentOcrSource(
          bytes: source.bytes,
          mimeType: source.info.mimeType,
          fileName: source.entry.path.name,
          kind: source.info.kind,
        ),
        sourceFields: {
          'source_kind': source.info.kind.name,
          'file_id': source.entry.fileUuid,
          'file_name': source.entry.path.name,
          'mime_type': source.info.mimeType,
          'size_bytes': source.bytes.length,
          'current_revision': source.entry.revision,
        },
      );
    }
    final resolved = await _resolveProjectFile(projectRepository, call);
    final project = resolved.project;
    final file = resolved.file;
    if (project == null || file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Project UI screenshot not found.',
      );
    }
    final sourceInfo = _projectUiScreenshotSourceInfo(file);
    if (sourceInfo == null) {
      return const AgentCapabilityResult(
        data: {'error_code': 'unsupported_format'},
        error: 'Project file is not a supported UI screenshot image.',
      );
    }
    final modelError = _uiModelSupportError(call);
    if (modelError != null) return AgentCapabilityResult.failure(modelError);
    final sizeError = _uiScreenshotSizeError(
      file.fileSize,
      sourceLabel: 'Project UI screenshot',
    );
    if (sizeError != null) return AgentCapabilityResult.failure(sizeError);

    final bytes =
        call.preparedEgressBytes[ocrEgressHandle(call)] ??
        await projectRepository.readProjectFileBytes(
          projectId: project.id,
          fileId: file.id,
          maxBytes: _maxOcrImageBytes,
        );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Project UI screenshot not found.');
    }
    final byteSizeError = _uiScreenshotSizeError(
      bytes.length,
      sourceLabel: 'Project UI screenshot',
    );
    if (byteSizeError != null) {
      return AgentCapabilityResult.failure(byteSizeError);
    }

    return _runUiAnnotation(
      call: call,
      engine: engine,
      source: AgentOcrSource(
        bytes: bytes,
        mimeType: sourceInfo.mimeType,
        fileName: file.fileName,
        kind: AgentOcrSourceKind.image,
      ),
      sourceFields: {
        'source_kind': 'image',
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'kind': file.kind.name,
        'mime_type': sourceInfo.mimeType,
        'size_bytes': bytes.length,
        'current_revision': file.currentRevision,
      },
    );
  }
}

class _ProjectWorkspaceSource {
  const _ProjectWorkspaceSource(this.entry, this.info, this.bytes);
  final WorkspaceEntry entry;
  final _OcrSourceInfo info;
  final List<int> bytes;
}

Future<_ProjectWorkspaceSource?> _projectWorkspaceSource(
  AgentCapabilityCall call,
  Future<WorkspaceFileStore> Function()? workspaceFiles,
  RuntimeRunContextRegistry? contexts, {
  required bool annotation,
}) async {
  call.throwIfCancelled();
  final turn = contexts?.lookup(call.run.id);
  final raw = call.arguments['_workspace_path'];
  final path = raw is String ? WorkspacePath.tryParse(raw) : null;
  if (workspaceFiles == null ||
      turn == null ||
      path == null ||
      path.mount != WorkspaceMount.project ||
      turn.workspace.projectId != _attachedProjectId(call.run) ||
      call.arguments['_workspace_project_id'] != turn.workspace.projectId ||
      call.arguments['_workspace_conversation_id'] !=
          turn.workspace.conversationId ||
      call.run.conversationId != turn.workspace.conversationId) {
    return null;
  }
  final store = await workspaceFiles();
  call.throwIfCancelled();
  final entry = await store.stat(turn.workspace, path);
  bool matches(WorkspaceEntry? item) =>
      item != null &&
      item.kind == WorkspaceEntryKind.file &&
      item.fileUuid == call.arguments['_workspace_file_uuid'] &&
      item.revision == call.arguments['_workspace_revision'];
  if (!matches(entry)) return null;
  final imageMime = _supportedImageMimeType(
    mimeType: entry!.mimeType,
    fileName: path.name,
  );
  final info = imageMime != null
      ? _OcrSourceInfo(kind: AgentOcrSourceKind.image, mimeType: imageMime)
      : !annotation && _isPdf(mimeType: entry.mimeType, fileName: path.name)
      ? const _OcrSourceInfo(
          kind: AgentOcrSourceKind.pdf,
          mimeType: 'application/pdf',
        )
      : null;
  if (info == null ||
      _sizeError(
            info.kind,
            entry.sizeBytes,
            sourceLabel: 'Project inspection source',
          ) !=
          null ||
      (annotation
              ? _uiModelSupportError(call)
              : _modelSupportError(call, info.kind)) !=
          null) {
    return null;
  }
  final handle = ocrEgressHandle(call);
  final bytes =
      call.preparedEgressBytes[handle] ??
      await store.readRevision(turn.workspace, path, entry.revision);
  call.throwIfCancelled();
  if (_sizeError(
            info.kind,
            bytes.length,
            sourceLabel: 'Project inspection source',
          ) !=
          null ||
      !matches(await store.stat(turn.workspace, path))) {
    return null;
  }
  call.throwIfCancelled();
  return _ProjectWorkspaceSource(entry, info, List<int>.unmodifiable(bytes));
}

const _ocrParameters = {
  'type': 'object',
  'properties': {
    '_workspace_path': {'type': 'string'},
    '_workspace_file_uuid': {'type': 'string'},
    '_workspace_revision': {'type': 'integer', 'minimum': 1},
    '_workspace_project_id': {'type': 'integer'},
    '_workspace_conversation_id': {'type': 'integer'},
    'file_id': {'type': 'string'},
    'file_name': {'type': 'string'},
    'max_text_chars': {'type': 'integer', 'minimum': 100, 'maximum': 50000},
    'max_tables': {'type': 'integer', 'minimum': 0, 'maximum': 20},
    'max_table_rows': {'type': 'integer', 'minimum': 0, 'maximum': 200},
    'max_charts': {'type': 'integer', 'minimum': 0, 'maximum': 20},
    'max_chart_series': {'type': 'integer', 'minimum': 0, 'maximum': 20},
    'max_chart_points': {'type': 'integer', 'minimum': 0, 'maximum': 200},
    'purpose': {'type': 'string', 'maxLength': 500},
  },
};

const _uiAnnotationParameters = {
  'type': 'object',
  'properties': {
    '_workspace_path': {'type': 'string'},
    '_workspace_file_uuid': {'type': 'string'},
    '_workspace_revision': {'type': 'integer', 'minimum': 1},
    '_workspace_project_id': {'type': 'integer'},
    '_workspace_conversation_id': {'type': 'integer'},
    'file_id': {'type': 'string'},
    'file_name': {'type': 'string'},
    'max_elements': {'type': 'integer', 'minimum': 0, 'maximum': 100},
    'max_issues': {'type': 'integer', 'minimum': 0, 'maximum': 50},
    'purpose': {'type': 'string', 'maxLength': 500},
  },
};

const _maxIdChars = 80;
const _maxFileNameChars = 120;
const _maxOcrImageBytes = 10 * 1024 * 1024;
const _maxOcrPdfBytes = 10 * 1024 * 1024;
const _supportedOcrImageMimeTypes = {
  'image/jpeg',
  'image/png',
  'image/webp',
  'image/gif',
};

Future<AgentCapabilityResult> _runOcr({
  required AgentCapabilityCall call,
  required AgentOcrEngine engine,
  required AgentOcrSource source,
  required Map<String, dynamic> sourceFields,
}) async {
  final modelId = call.modelId;
  if (modelId == null || modelId.trim().isEmpty) {
    return AgentCapabilityResult.failure('OCR model service unavailable.');
  }
  final maxTextChars = _intArg(
    call,
    'max_text_chars',
    fallback: 12000,
    min: 100,
    max: 50000,
  );
  final maxTables = _intArg(call, 'max_tables', fallback: 5, min: 0, max: 20);
  final maxTableRows = _intArg(
    call,
    'max_table_rows',
    fallback: 40,
    min: 0,
    max: 200,
  );
  final maxCharts = _intArg(call, 'max_charts', fallback: 5, min: 0, max: 20);
  final maxChartSeries = _intArg(
    call,
    'max_chart_series',
    fallback: 8,
    min: 0,
    max: 20,
  );
  final maxChartPoints = _intArg(
    call,
    'max_chart_points',
    fallback: 40,
    min: 0,
    max: 200,
  );
  final purpose = _boundedPurpose(call.arguments['purpose']);
  try {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final result = await engine.extractText(
      modelId: modelId,
      source: source,
      transferOperation: call.transferOperation,
      maxTextChars: maxTextChars,
      maxTables: maxTables,
      maxTableRows: maxTableRows,
      maxCharts: maxCharts,
      maxChartSeries: maxChartSeries,
      maxChartPoints: maxChartPoints,
      zdrEnabled: call.zdrEnabled,
      supportsZdr: call.modelSupportsZdr,
      requestIsCurrent: call.requestIsCurrent,
      purpose: purpose,
    );
    call.throwIfCancelled();
    final tables = result.tables.map(_tableJsonWithCsvPreview).toList();
    return AgentCapabilityResult.ok({
      ...sourceFields,
      'ocr_status': 'extracted',
      'supported': true,
      'text': result.text,
      'tables': tables,
      'charts': result.charts.map((chart) => chart.toJson()).toList(),
      'returned_chars': result.text.length,
      'total_chars': result.totalTextChars,
      'table_count': result.tables.length,
      'chart_count': result.charts.length,
      'csv_preview_count': tables
          .where(
            (table) => (table['csv_preview'] as String?)?.isNotEmpty == true,
          )
          .length,
      'truncated': result.truncated,
      'max_text_chars': maxTextChars,
      'max_tables': maxTables,
      'max_table_rows': maxTableRows,
      'max_charts': maxCharts,
      'max_chart_series': maxChartSeries,
      'max_chart_points': maxChartPoints,
      if (purpose != null) 'purpose_char_count': purpose.length,
    });
  } on AgentOcrException catch (error) {
    return AgentCapabilityResult(
      data: {
        'error_code': error.errorCode,
        if (error.reason == AgentOcrFailureReason.permissionDenied)
          'policy_denied': true,
      },
      error: error.message,
    );
  }
}

Future<AgentCapabilityResult> _runUiAnnotation({
  required AgentCapabilityCall call,
  required AgentUiAnnotationEngine engine,
  required AgentOcrSource source,
  required Map<String, dynamic> sourceFields,
}) async {
  final modelId = call.modelId;
  if (modelId == null || modelId.trim().isEmpty) {
    return AgentCapabilityResult.failure(
      'UI annotation model service unavailable.',
    );
  }
  final maxElements = _intArg(
    call,
    'max_elements',
    fallback: 40,
    min: 0,
    max: 100,
  );
  final maxIssues = _intArg(call, 'max_issues', fallback: 20, min: 0, max: 50);
  final purpose = _boundedPurpose(call.arguments['purpose']);
  try {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final result = await engine.annotateUiScreenshot(
      modelId: modelId,
      source: source,
      transferOperation: call.transferOperation,
      maxElements: maxElements,
      maxIssues: maxIssues,
      zdrEnabled: call.zdrEnabled,
      supportsZdr: call.modelSupportsZdr,
      requestIsCurrent: call.requestIsCurrent,
      purpose: purpose,
    );
    call.throwIfCancelled();
    final elements = result.elements
        .map((element) => element.toJson())
        .toList();
    final issues = result.issues.map((issue) => issue.toJson()).toList();
    return AgentCapabilityResult.ok({
      ...sourceFields,
      'ui_annotation_status': 'annotated',
      'supported': true,
      'elements': elements,
      'issues': issues,
      'limitations': result.limitations,
      'element_count': result.elements.length,
      'issue_count': result.issues.length,
      'coordinate_count': result.coordinateCount,
      'coordinate_status': result.coordinateStatus.name,
      'truncated': result.truncated,
      'max_elements': maxElements,
      'max_issues': maxIssues,
      if (purpose != null) 'purpose_char_count': purpose.length,
    });
  } on AgentUiAnnotationException catch (error) {
    return AgentCapabilityResult(
      data: {
        'error_code': error.errorCode,
        if (error.reason == AgentOcrFailureReason.permissionDenied)
          'policy_denied': true,
      },
      error: error.message,
    );
    // log-hygiene: ignore kernel.execute logs this classified failure and forwards it to the tool fault sink
  } on AgentOcrException catch (error) {
    // Shared parent authority is checked by the OCR engine for both operations.
    return AgentCapabilityResult(
      data: {
        'error_code': error.errorCode,
        if (error.reason == AgentOcrFailureReason.permissionDenied)
          'policy_denied': true,
      },
      error: error.message,
    );
  }
}

Map<String, dynamic> _tableJsonWithCsvPreview(AgentOcrTableCandidate table) {
  final json = table.toJson();
  final rows = <List<String>>[
    if (table.headers.isNotEmpty) table.headers,
    ...table.rows,
  ];
  if (rows.isEmpty) return json;
  final preview = _clipCsvPreview(agentTableRowsToCsv(rows));
  if (preview.value.isNotEmpty) {
    json['csv_preview'] = preview.value;
    json['csv_preview_truncated'] = preview.truncated;
  }
  return json;
}

_CsvPreviewClip _clipCsvPreview(String value) {
  const maxChars = 12000;
  if (value.length <= maxChars) return _CsvPreviewClip(value, false);
  return _CsvPreviewClip(value.substring(0, maxChars), true);
}

String? _uiModelSupportError(AgentCapabilityCall call) {
  if (!call.modelSupportsVision) {
    return 'The selected agent model does not support UI screenshot annotation.';
  }
  return null;
}

String? _uiScreenshotSizeError(int sizeBytes, {required String sourceLabel}) {
  if (sizeBytes <= _maxOcrImageBytes) return null;
  return '$sourceLabel is too large for UI annotation. Maximum size is '
      '$_maxOcrImageBytes bytes.';
}

String? _modelSupportError(
  AgentCapabilityCall call,
  AgentOcrSourceKind sourceKind,
) {
  if (sourceKind == AgentOcrSourceKind.image && !call.modelSupportsVision) {
    return 'The selected agent model does not support image OCR.';
  }
  // OpenRouter parses PDFs for models without native file input. The existing
  // transfer route admits that parser, its recipients and its paid request;
  // native-file support is not an OCR requirement (docs/llms-full.txt).
  return null;
}

String? _sizeError(
  AgentOcrSourceKind sourceKind,
  int sizeBytes, {
  required String sourceLabel,
}) {
  final maxBytes = sourceKind == AgentOcrSourceKind.image
      ? _maxOcrImageBytes
      : _maxOcrPdfBytes;
  if (sizeBytes <= maxBytes) return null;
  return '$sourceLabel is too large for OCR. Maximum size is $maxBytes bytes.';
}

int _intArg(
  AgentCapabilityCall call,
  String key, {
  required int fallback,
  required int min,
  required int max,
}) {
  final raw = call.arguments[key];
  final parsed = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  return (parsed ?? fallback).clamp(min, max);
}

String? _boundedPurpose(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  return value.length <= 500 ? value : value.substring(0, 500);
}

_OcrSourceInfo? _workspaceUiScreenshotSourceInfo(AgentWorkspaceFile file) {
  final imageMime = _supportedImageMimeType(
    mimeType: file.mimeType,
    fileName: file.fileName,
  );
  if (imageMime == null) return null;
  return _OcrSourceInfo(kind: AgentOcrSourceKind.image, mimeType: imageMime);
}

_OcrSourceInfo? _projectUiScreenshotSourceInfo(ProjectFile file) {
  final imageMime = _supportedImageMimeType(
    mimeType: file.mimeType,
    fileName: file.fileName,
  );
  if (imageMime == null) return null;
  return _OcrSourceInfo(kind: AgentOcrSourceKind.image, mimeType: imageMime);
}

_OcrSourceInfo? _workspaceOcrSourceInfo(AgentWorkspaceFile file) {
  final imageMime = _supportedImageMimeType(
    mimeType: file.mimeType,
    fileName: file.fileName,
  );
  if (imageMime != null) {
    return _OcrSourceInfo(kind: AgentOcrSourceKind.image, mimeType: imageMime);
  }
  if (_isPdf(mimeType: file.mimeType, fileName: file.fileName)) {
    return const _OcrSourceInfo(
      kind: AgentOcrSourceKind.pdf,
      mimeType: 'application/pdf',
    );
  }
  return null;
}

_OcrSourceInfo? _projectOcrSourceInfo(ProjectFile file) {
  final imageMime = _supportedImageMimeType(
    mimeType: file.mimeType,
    fileName: file.fileName,
  );
  if (imageMime != null) {
    return _OcrSourceInfo(kind: AgentOcrSourceKind.image, mimeType: imageMime);
  }
  if (_isPdf(mimeType: file.mimeType, fileName: file.fileName)) {
    return const _OcrSourceInfo(
      kind: AgentOcrSourceKind.pdf,
      mimeType: 'application/pdf',
    );
  }
  return null;
}

String? _supportedImageMimeType({String? mimeType, required String fileName}) {
  final rawMime = mimeType?.trim().toLowerCase();
  if (_supportedOcrImageMimeTypes.contains(rawMime)) return rawMime;
  if (rawMime != null && rawMime.startsWith('image/')) return null;

  final lowerName = fileName.toLowerCase();
  if (lowerName.endsWith('.jpg') || lowerName.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  if (lowerName.endsWith('.png')) return 'image/png';
  if (lowerName.endsWith('.webp')) return 'image/webp';
  if (lowerName.endsWith('.gif')) return 'image/gif';
  return null;
}

bool _isPdf({String? mimeType, required String fileName}) {
  final rawMime = mimeType?.trim().toLowerCase();
  return rawMime == 'application/pdf' ||
      fileName.toLowerCase().endsWith('.pdf');
}

Future<_WorkspaceFileResolution> _resolveWorkspaceFile(
  AgentWorkspaceRepository workspaceRepository,
  AgentCapabilityCall call,
) async {
  final files = await workspaceRepository.getFiles(call.run.id);
  final rawId = call.arguments['file_id'];
  final rawName = call.arguments['file_name'];

  if (rawId != null) {
    final idText = rawId.toString().trim();
    if (idText.isEmpty || idText.length > _maxIdChars) {
      return const _WorkspaceFileResolution(
        error: 'Invalid workspace file id.',
      );
    }
    for (final file in files) {
      if (file.syncId == idText || file.id.toString() == idText) {
        return _WorkspaceFileResolution(file: file);
      }
    }
  }

  if (rawName != null) {
    final name = rawName.toString().trim();
    if (!_isSafeFileNameArgument(name)) {
      return const _WorkspaceFileResolution(
        error: 'Invalid workspace file name.',
      );
    }
    final matches = files
        .where((file) => file.fileName == name)
        .toList(growable: false);
    if (matches.length == 1) {
      return _WorkspaceFileResolution(file: matches.single);
    }
    if (matches.length > 1) {
      return const _WorkspaceFileResolution(
        error: 'Ambiguous workspace file name. Use file_id.',
      );
    }
  }

  return const _WorkspaceFileResolution(error: 'Workspace file not found.');
}

Future<_ProjectFileResolution> _resolveProjectFile(
  ProjectRepository projectRepository,
  AgentCapabilityCall call,
) async {
  final projectId = _attachedProjectId(call.run);
  if (projectId == null) {
    return const _ProjectFileResolution(
      error: 'No project vault is attached to this agent run.',
    );
  }
  final project = await projectRepository.getProject(projectId);
  if (project == null) {
    return const _ProjectFileResolution(
      error: 'Attached project vault is unavailable.',
    );
  }
  final files = await projectRepository.getFiles(project.id);
  final rawId = call.arguments['file_id'];
  final rawName = call.arguments['file_name'];

  if (rawId != null) {
    final idText = rawId.toString().trim();
    if (idText.isEmpty || idText.length > _maxIdChars) {
      return const _ProjectFileResolution(error: 'Invalid project file id.');
    }
    for (final file in files) {
      if (file.syncId == idText || file.id.toString() == idText) {
        return _ProjectFileResolution(project: project, file: file);
      }
    }
  }

  if (rawName != null) {
    final name = rawName.toString().trim();
    if (!_isSafeFileNameArgument(name)) {
      return const _ProjectFileResolution(error: 'Invalid project file name.');
    }
    final matches = files
        .where((file) => file.fileName == name)
        .toList(growable: false);
    if (matches.length == 1) {
      return _ProjectFileResolution(project: project, file: matches.single);
    }
    if (matches.length > 1) {
      return const _ProjectFileResolution(
        error: 'Ambiguous project file name. Use file_id.',
      );
    }
  }

  return _ProjectFileResolution(
    project: project,
    error: 'Project file not found.',
  );
}

int? _attachedProjectId(AgentRun run) {
  final metadata = run.metadata;
  if (metadata == null || metadata.isEmpty) return null;
  try {
    final decoded = jsonDecode(metadata);
    if (decoded is! Map) return null;
    final rawId = decoded['attachedProjectId'];
    if (rawId is int) return rawId;
    if (rawId is num) return rawId.toInt();
    return int.tryParse(rawId?.toString() ?? '');
  } on FormatException {
    return null;
  }
}

bool _isSafeFileNameArgument(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > _maxFileNameChars) return false;
  if (trimmed == '.' || trimmed == '..') return false;
  if (trimmed.contains('/') || trimmed.contains(r'\')) return false;
  if (trimmed.contains('..')) return false;
  if (RegExp(r'[<>:"/\\|?*\x00-\x1F]').hasMatch(trimmed)) return false;
  return true;
}

class _OcrSourceInfo {
  const _OcrSourceInfo({required this.kind, required this.mimeType});

  final AgentOcrSourceKind kind;
  final String mimeType;
}

class _CsvPreviewClip {
  const _CsvPreviewClip(this.value, this.truncated);

  final String value;
  final bool truncated;
}

class _WorkspaceFileResolution {
  const _WorkspaceFileResolution({this.file, this.error});

  final AgentWorkspaceFile? file;
  final String? error;
}

class _ProjectFileResolution {
  const _ProjectFileResolution({this.project, this.file, this.error});

  final Project? project;
  final ProjectFile? file;
  final String? error;
}
