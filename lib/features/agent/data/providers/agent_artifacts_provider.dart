// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../../../core/utils/native_dialog_scope.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/app_directories.dart';
import '../../../../core/utils/log_ref.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../connectors/data/repositories/connector_metadata_repository.dart';
import '../../../connectors/data/google/google_connector_calendar_read_client.dart';
import '../../../connectors/domain/models/connector_models.dart';
import '../../domain/agent_calendar_event_draft.dart';
import '../../domain/agent_calendar_event_provider_action.dart';
import '../../domain/agent_email_draft.dart';
import '../../domain/agent_email_draft_provider_action.dart';
import '../../domain/agent_external_action_draft.dart';
import '../repositories/agent_workspace_repository.dart';

final agentArtifactEntriesProvider = StreamProvider.autoDispose
    .family<List<AgentArtifactEntry>, int>((ref, runId) {
      final repository = ref.watch(agentWorkspaceRepositoryProvider);
      return repository.watchFiles(runId).map((files) {
        return files
            .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
            .map(
              (file) => AgentArtifactEntry.fromFile(
                file,
                extractionStatus: repository.extractionStatusFor(file),
                metadata: repository.decodeMetadata(file.metadata),
              ),
            )
            .toList(growable: false);
      });
    });

final agentEmailProviderDraftPreviewProvider = StreamProvider.autoDispose
    .family<
      AgentEmailProviderDraftPreview,
      AgentEmailProviderDraftPreviewRequest
    >((ref, request) {
      final workspaceRepository = ref.watch(agentWorkspaceRepositoryProvider);
      final connectorRepository = ref.watch(
        connectorMetadataRepositoryProvider,
      );
      return workspaceRepository.watchFiles(request.runId).asyncMap((files) {
        return _emailProviderDraftPreview(
          files: files,
          request: request,
          workspaceRepository: workspaceRepository,
          connectorRepository: connectorRepository,
        );
      });
    });

final agentCalendarProviderActionPreviewProvider = StreamProvider.autoDispose
    .family<
      AgentCalendarProviderActionPreview,
      AgentCalendarProviderActionPreviewRequest
    >((ref, request) {
      final workspaceRepository = ref.watch(agentWorkspaceRepositoryProvider);
      final connectorRepository = ref.watch(
        connectorMetadataRepositoryProvider,
      );
      return workspaceRepository.watchFiles(request.runId).asyncMap((files) {
        return _calendarProviderActionPreview(
          files: files,
          request: request,
          workspaceRepository: workspaceRepository,
          connectorRepository: connectorRepository,
        );
      });
    });

final agentArtifactsControllerProvider = Provider<AgentArtifactActions>((ref) {
  return AgentArtifactsController(
    repository: ref.watch(agentWorkspaceRepositoryProvider),
    transferPort: ref.watch(agentArtifactTransferPortProvider),
  );
});

final agentArtifactTransferPortProvider = Provider<AgentArtifactTransferPort>((
  ref,
) {
  return PlatformAgentArtifactTransferPort(
    identity: ref.watch(localDataIdentityProvider),
  );
});

/// An editor's draft and revision come from the same persisted row.
class AgentArtifactDraft<T> {
  const AgentArtifactDraft({required this.draft, required this.revision});

  final T draft;
  final int revision;
}

abstract class AgentArtifactActions {
  Future<AgentArtifactPreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  });

  Future<bool> copyPreviewText({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  });

  Future<AgentArtifactTransferResult> exportArtifact({
    required int runId,
    required int fileId,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  });

  Future<AgentWorkspaceFile?> artifactFile({
    required int runId,
    required int fileId,
  });

  Future<AgentArtifactDraft<AgentEmailDraft>?> emailDraft({
    required int runId,
    required int fileId,
  });

  Future<AgentArtifactDraft<AgentCalendarEventDraft>?> calendarEventDraft({
    required int runId,
    required int fileId,
  });

  Future<AgentEmailDraftSaveResult> saveEmailDraft({
    required int runId,
    required int fileId,
    required AgentEmailDraft draft,
    required int expectedRevision,
  });

  Future<AgentCalendarEventDraftSaveResult> saveCalendarEventDraft({
    required int runId,
    required int fileId,
    required AgentCalendarEventDraft draft,
    required int expectedRevision,
  });
}

class AgentArtifactsController implements AgentArtifactActions {
  const AgentArtifactsController({
    required AgentWorkspaceRepository repository,
    required AgentArtifactTransferPort transferPort,
    @visibleForTesting Duration storageBudget = InteractionBudgets.storage,
  }) : _repository = repository,
       _transferPort = transferPort,
       _storageBudget = storageBudget;

  static const int previewMaxChars = 12000;
  static const int _csvMaxRows = 24;
  static const int _csvMaxColumns = 8;
  static const int _csvMaxCellChars = 28;

  final AgentWorkspaceRepository _repository;
  final AgentArtifactTransferPort _transferPort;

  /// Deadline for the unattended storage read only. The picker and the share
  /// sheet wait for a human and are deliberately never time-boxed.
  final Duration _storageBudget;

  @override
  Future<AgentArtifactPreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = previewMaxChars,
  }) async {
    final file = await artifactFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final status = _repository.extractionStatusFor(file);
    final metadata = _repository.decodeMetadata(file.metadata);
    final previewKind = previewKindFor(file, metadata: metadata);
    final base = AgentArtifactEntry.fromFile(
      file,
      extractionStatus: status,
      metadata: metadata,
    );

    final text = file.extractedText;
    if (previewKind == AgentArtifactPreviewKind.unsupported) {
      return AgentArtifactPreview(
        entry: base,
        previewKind: AgentArtifactPreviewKind.unsupported,
        text: null,
        isTruncated: false,
      );
    }
    if (text == null || text.trim().isEmpty) {
      return AgentArtifactPreview(
        entry: base,
        previewKind: previewKind,
        text: null,
        isTruncated: false,
      );
    }

    final sanitized = sanitizeArtifactPreviewText(text);
    final boundedSource = sanitized.length <= maxChars
        ? sanitized
        : sanitized.substring(0, maxChars);
    final formatted = _formatPreview(
      text: sanitized,
      kind: previewKind,
      maxChars: maxChars,
    );
    return AgentArtifactPreview(
      entry: base,
      previewKind: previewKind,
      text: formatted.text,
      isTruncated: formatted.isTruncated || sanitized.length > maxChars,
      rawText: previewKind == AgentArtifactPreviewKind.csv
          ? boundedSource
          : null,
    );
  }

  @override
  Future<bool> copyPreviewText({
    required int runId,
    required int fileId,
    int maxChars = previewMaxChars,
  }) async {
    final artifactPreview = await preview(
      runId: runId,
      fileId: fileId,
      maxChars: maxChars,
    );
    final text = artifactPreview?.sourceText;
    if (text == null || text.isEmpty) return false;
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  }

  @override
  Future<AgentArtifactTransferResult> exportArtifact({
    required int runId,
    required int fileId,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    // Only unattended storage reads get a deadline. Bounding the whole export
    // would report a failure while the user can still complete the save dialog.
    final ({AgentWorkspaceFile file, List<int> bytes})? payload;
    try {
      payload = await bounded(
        _readExportPayload(runId: runId, fileId: fileId),
        within: _storageBudget,
        onTimeout: LogEvents.agentArtifactExportDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(runId)),
          'file': LogValue.ref(LogRef.rowId(fileId)),
          'phase': LogValue.token('storage_read'),
        },
      );
      // The read was abandoned, not refused: the outcome is unknown.
      // log-hygiene: ignore — `bounded` already logged this timeout.
    } on TimeoutException {
      return const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.outcomeUnknown,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactExportDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(runId)),
          'file': LogValue.ref(LogRef.rowId(fileId)),
        },
        error: error,
        localErrorDetail: true,
      );
      return const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.failed,
      );
    }
    if (payload == null) {
      return const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.unavailable,
      );
    }
    final file = payload.file;
    // The picker and the share sheet wait for a human: no deadline here.
    return _transferPort.saveOrShare(
      bytes: Uint8List.fromList(payload.bytes),
      fileName: safeArtifactExportFileName(
        file.fileName,
        mimeType: file.mimeType,
      ),
      mimeType: file.mimeType,
      dialogTitle: dialogTitle,
      sharePositionOrigin: sharePositionOrigin,
    );
  }

  Future<({AgentWorkspaceFile file, List<int> bytes})?> _readExportPayload({
    required int runId,
    required int fileId,
  }) async {
    final file = await artifactFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final bytes = await _repository.readStoredFileBytes(
      runId: runId,
      fileId: fileId,
    );
    if (bytes == null) return null;
    return (file: file, bytes: bytes);
  }

  @override
  Future<AgentWorkspaceFile?> artifactFile({
    required int runId,
    required int fileId,
  }) async {
    final file = await _repository.getFile(runId: runId, fileId: fileId);
    if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
      return null;
    }
    return file;
  }

  @override
  Future<AgentArtifactDraft<AgentEmailDraft>?> emailDraft({
    required int runId,
    required int fileId,
  }) async {
    final file = await artifactFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final metadata = _repository.decodeMetadata(file.metadata);
    if (!_isEmailDraftArtifact(file, metadata)) return null;
    final text = file.extractedText;
    if (text == null || text.trim().isEmpty) return null;
    try {
      return AgentArtifactDraft(
        draft: AgentEmailDraft.fromJson(text).normalizedForSave(),
        revision: file.localRevision,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentEmailDraftDecodeDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(runId)),
          'artifact': LogValue.ref(LogRef.rowId(fileId)),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  @override
  Future<AgentArtifactDraft<AgentCalendarEventDraft>?> calendarEventDraft({
    required int runId,
    required int fileId,
  }) async {
    final file = await artifactFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final metadata = _repository.decodeMetadata(file.metadata);
    if (!_isCalendarEventDraftArtifact(file, metadata)) return null;
    final text = file.extractedText;
    if (text == null || text.trim().isEmpty) return null;
    try {
      return AgentArtifactDraft(
        draft: AgentCalendarEventDraft.fromJson(text).normalizedForSave(),
        revision: file.localRevision,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentCalendarDraftDecodeDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(runId)),
          'artifact': LogValue.ref(LogRef.rowId(fileId)),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  @override
  Future<AgentEmailDraftSaveResult> saveEmailDraft({
    required int runId,
    required int fileId,
    required AgentEmailDraft draft,
    required int expectedRevision,
  }) async {
    final validation = draft.validate();
    if (!validation.isValid) {
      return AgentEmailDraftSaveResult.validationFailed(validation);
    }
    try {
      final updated = await _repository.updateArtifactContent(
        runId: runId,
        fileId: fileId,
        content: draft.toJsonString(),
        expectedRevision: expectedRevision,
        mimeType: agentEmailDraftMimeType,
        metadata: draft.safeMetadata(),
      );
      if (updated == null) {
        AppLogger.instance.event(
          LogEvents.agentArtifactDraftSaveDegraded,
          fields: {
            'run': LogValue.ref(LogRef.rowId(runId)),
            'file': LogValue.ref(LogRef.rowId(fileId)),
            'state': LogValue.token('revision_unavailable'),
            'errorRuntimeType': LogValue.errorType(
              const AgentWorkspaceFileOperationException(
                AgentWorkspaceFileOperationError.targetConflict,
              ),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentWorkspaceTargetConflict,
            ),
          },
        );
        return const AgentEmailDraftSaveResult(
          status: AgentEmailDraftSaveStatus.unavailable,
        );
      }
      return const AgentEmailDraftSaveResult(
        status: AgentEmailDraftSaveStatus.saved,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactDraftSaveDegraded,
        fields: {
          'draftType': LogValue.token('email'),
          'run': LogValue.ref(LogRef.rowId(runId)),
          'file': LogValue.ref(LogRef.rowId(fileId)),
        },
        error: error,
        localErrorDetail: true,
      );
      return const AgentEmailDraftSaveResult(
        status: AgentEmailDraftSaveStatus.failed,
      );
    }
  }

  @override
  Future<AgentCalendarEventDraftSaveResult> saveCalendarEventDraft({
    required int runId,
    required int fileId,
    required AgentCalendarEventDraft draft,
    required int expectedRevision,
  }) async {
    final validation = draft.validate();
    if (!validation.isValid) {
      return AgentCalendarEventDraftSaveResult.validationFailed(validation);
    }
    try {
      final updated = await _repository.updateArtifactContent(
        runId: runId,
        fileId: fileId,
        content: draft.toJsonString(),
        expectedRevision: expectedRevision,
        mimeType: agentCalendarEventDraftMimeType,
        metadata: draft.safeMetadata(),
      );
      if (updated == null) {
        AppLogger.instance.event(
          LogEvents.agentArtifactDraftSaveDegraded,
          fields: {
            'run': LogValue.ref(LogRef.rowId(runId)),
            'file': LogValue.ref(LogRef.rowId(fileId)),
            'state': LogValue.token('revision_unavailable'),
            'errorRuntimeType': LogValue.errorType(
              const AgentWorkspaceFileOperationException(
                AgentWorkspaceFileOperationError.targetConflict,
              ),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentWorkspaceTargetConflict,
            ),
          },
        );
        return const AgentCalendarEventDraftSaveResult(
          status: AgentCalendarEventDraftSaveStatus.unavailable,
        );
      }
      return const AgentCalendarEventDraftSaveResult(
        status: AgentCalendarEventDraftSaveStatus.saved,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactDraftSaveDegraded,
        fields: {
          'draftType': LogValue.token('calendar'),
          'run': LogValue.ref(LogRef.rowId(runId)),
          'file': LogValue.ref(LogRef.rowId(fileId)),
        },
        error: error,
        localErrorDetail: true,
      );
      return const AgentCalendarEventDraftSaveResult(
        status: AgentCalendarEventDraftSaveStatus.failed,
      );
    }
  }

  static AgentArtifactPreviewKind previewKindFor(
    AgentWorkspaceFile file, {
    Map<String, dynamic> metadata = const {},
  }) {
    if (_isEmailDraftArtifact(file, metadata)) {
      return AgentArtifactPreviewKind.emailDraft;
    }
    if (_isCalendarEventDraftArtifact(file, metadata)) {
      return AgentArtifactPreviewKind.calendarEventDraft;
    }
    final mimeType = file.mimeType?.trim().toLowerCase();
    final ext = p.extension(file.fileName).replaceFirst('.', '').toLowerCase();
    if (mimeType == 'application/json' ||
        (mimeType?.endsWith('+json') ?? false) ||
        ext == 'json') {
      return AgentArtifactPreviewKind.json;
    }
    if (mimeType == 'text/csv' || ext == 'csv') {
      return AgentArtifactPreviewKind.csv;
    }
    if (mimeType == 'text/markdown' || ext == 'md' || ext == 'markdown') {
      return AgentArtifactPreviewKind.markdown;
    }
    if (mimeType == 'text/html' || ext == 'html' || ext == 'htm') {
      return AgentArtifactPreviewKind.html;
    }
    if ((mimeType?.startsWith('text/') ?? false) ||
        _plainTextExts.contains(ext)) {
      return AgentArtifactPreviewKind.plainText;
    }
    if (mimeType == 'application/pdf' || ext == 'pdf') {
      return AgentArtifactPreviewKind.pdf;
    }
    if (mimeType ==
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document' ||
        ext == 'docx') {
      return AgentArtifactPreviewKind.officeDocument;
    }
    if (mimeType ==
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' ||
        ext == 'xlsx') {
      return AgentArtifactPreviewKind.officeSpreadsheet;
    }
    if (mimeType ==
            'application/vnd.openxmlformats-officedocument.presentationml.presentation' ||
        ext == 'pptx') {
      return AgentArtifactPreviewKind.officePresentation;
    }
    return AgentArtifactPreviewKind.unsupported;
  }

  static String sanitizeArtifactPreviewText(String value) {
    return value
        .replaceAll(_windowsPathPattern, '[local path]')
        .replaceAll(_uncPathPattern, '[local path]')
        .replaceAll(_unixHostPathPattern, '[local path]')
        .replaceAll(_stackFramePattern, '[stack frame redacted]')
        .replaceAll(_javaScriptStackFramePattern, '[stack frame redacted]')
        .replaceAll(_openAiKeyPattern, '[secret redacted]')
        .replaceAllMapped(_namedSecretPattern, (match) {
          return '${match.group(1)}[secret redacted]';
        });
  }

  static _FormattedPreview _formatPreview({
    required String text,
    required AgentArtifactPreviewKind kind,
    required int maxChars,
  }) {
    final formatted = switch (kind) {
      AgentArtifactPreviewKind.json => _formatJson(text),
      AgentArtifactPreviewKind.csv => _formatCsv(text),
      AgentArtifactPreviewKind.emailDraft ||
      AgentArtifactPreviewKind.calendarEventDraft ||
      AgentArtifactPreviewKind.markdown ||
      AgentArtifactPreviewKind.html ||
      AgentArtifactPreviewKind.plainText ||
      AgentArtifactPreviewKind.pdf ||
      AgentArtifactPreviewKind.officeDocument ||
      AgentArtifactPreviewKind.officeSpreadsheet ||
      AgentArtifactPreviewKind.officePresentation ||
      AgentArtifactPreviewKind.unsupported => _FormattedPreview(
        text: text,
        isTruncated: false,
      ),
    };
    if (formatted.text.length <= maxChars) return formatted;
    return _FormattedPreview(
      text: formatted.text.substring(0, maxChars),
      isTruncated: true,
    );
  }

  static _FormattedPreview _formatJson(String text) {
    try {
      final decoded = jsonDecode(text);
      return _FormattedPreview(
        text: const JsonEncoder.withIndent('  ').convert(decoded),
        isTruncated: false,
      );
    } catch (error) {
      if (error is! FormatException) rethrow;
      return _FormattedPreview(text: text, isTruncated: false);
    }
  }

  static _FormattedPreview _formatCsv(String text) {
    final rows = _CsvPreviewParser.parse(text);
    if (rows.isEmpty) {
      return _FormattedPreview(text: text, isTruncated: false);
    }

    final visibleRows = rows.take(_csvMaxRows + 1).toList(growable: false);
    final columnCount = visibleRows
        .fold<int>(0, (max, row) => row.length > max ? row.length : max)
        .clamp(0, _csvMaxColumns);
    if (columnCount == 0) {
      return _FormattedPreview(text: text, isTruncated: false);
    }

    final widths = List<int>.filled(columnCount, 3);
    for (final row in visibleRows) {
      for (var i = 0; i < columnCount; i++) {
        final value = i < row.length ? _fitCsvCell(row[i]) : '';
        if (value.length > widths[i]) {
          widths[i] = value.length.clamp(3, _csvMaxCellChars);
        }
      }
    }

    String renderRow(List<String> row) {
      return List<String>.generate(columnCount, (index) {
        final value = index < row.length ? _fitCsvCell(row[index]) : '';
        return value.padRight(widths[index]);
      }).join(' | ').trimRight();
    }

    final buffer = StringBuffer();
    buffer.writeln(renderRow(visibleRows.first));
    buffer.writeln(widths.map((width) => '-' * width).join('-|-'));
    for (final row in visibleRows.skip(1)) {
      buffer.writeln(renderRow(row));
    }

    return _FormattedPreview(
      text: buffer.toString().trimRight(),
      isTruncated:
          rows.length > visibleRows.length ||
          rows.any((row) => row.length > columnCount),
    );
  }

  static String _fitCsvCell(String value) {
    final collapsed = value
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (collapsed.length <= _csvMaxCellChars) return collapsed;
    return '${collapsed.substring(0, _csvMaxCellChars - 3)}...';
  }

  static final RegExp _windowsPathPattern = RegExp(r'([A-Za-z]:\\[^\s<>"|]+)');
  static final RegExp _uncPathPattern = RegExp(r'(\\\\[^\s<>"|]+)');
  static final RegExp _unixHostPathPattern = RegExp(
    r'((?:/Users|/home|/var|/tmp)/[^\s<>"|]+)',
  );
  static final RegExp _stackFramePattern = RegExp(
    r'^\s*#\d+\s+.*$',
    multiLine: true,
  );
  static final RegExp _javaScriptStackFramePattern = RegExp(
    r'^\s+at\s+.*$',
    multiLine: true,
  );
  static final RegExp _openAiKeyPattern = RegExp(r'\bsk-[A-Za-z0-9_-]{20,}\b');
  static final RegExp _namedSecretPattern = RegExp(
    r"""\b((?:api[_-]?key|token|secret)\s*[:=]\s*)[^\s<>"']{8,}""",
    caseSensitive: false,
  );
}

abstract class AgentArtifactTransferPort {
  Future<AgentArtifactTransferResult> saveOrShare({
    required Uint8List bytes,
    required String fileName,
    required String? mimeType,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  });
}

class PlatformAgentArtifactTransferPort implements AgentArtifactTransferPort {
  const PlatformAgentArtifactTransferPort({
    this.identity = const LocalDataIdentity.guest(),
    @visibleForTesting bool? useSaveDialog,
  }) : _useSaveDialog = useSaveDialog;

  static int _nextOperationId = 0;
  final LocalDataIdentity identity;
  final bool? _useSaveDialog;

  @override
  Future<AgentArtifactTransferResult> saveOrShare({
    required Uint8List bytes,
    required String fileName,
    required String? mimeType,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    Directory? exportDirectory;
    final operationId = ++_nextOperationId;
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.chatAttachmentActionStarted,
      fields: {
        'action': LogValue.token('agent_artifact_export'),
        'operationId': LogValue.count(operationId),
        'byteCount': LogValue.count(bytes.length),
      },
    );
    try {
      if (_useSaveDialog ??
          (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
        final extension = p.extension(fileName).replaceFirst('.', '');
        final savedPath = await NativeDialogScope.run(
          () => FilePicker.saveFile(
            dialogTitle: dialogTitle,
            fileName: fileName,
            type: extension.isEmpty ? FileType.any : FileType.custom,
            allowedExtensions: extension.isEmpty ? null : [extension],
            bytes: bytes,
          ),
        );
        AppLogger.instance.event(
          savedPath == null
              ? LogEvents.chatAttachmentActionCancelled
              : LogEvents.chatAttachmentActionOk,
          fields: {
            'action': LogValue.token('agent_artifact_export'),
            'operationId': LogValue.count(operationId),
            'durationMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return AgentArtifactTransferResult(
          status: savedPath == null
              ? AgentArtifactTransferStatus.cancelled
              : AgentArtifactTransferStatus.completed,
        );
      }

      final directory = await AppDirectories.getCacheDirectory(
        identity: identity,
      );
      exportDirectory = await directory.createTemp('agent_artifact_');
      final tempFile = File(p.join(exportDirectory.path, fileName));
      await tempFile.writeAsBytes(bytes, flush: true);
      if (bytes.length > 100 * 1024) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(tempFile.path, mimeType: mimeType, name: fileName)],
          subject: fileName,
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
      AppLogger.instance.event(
        LogEvents.chatAttachmentActionOk,
        fields: {
          'action': LogValue.token('agent_artifact_export'),
          'operationId': LogValue.count(operationId),
          'byteCount': LogValue.count(bytes.length),
          'durationMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.completed,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactTransferDegraded,
        fields: {
          'byteCount': LogValue.count(bytes.length),
          'operationId': LogValue.count(operationId),
          'durationMs': LogValue.elapsed(stopwatch.elapsed),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.attachmentWriteFailed,
          ),
        },
        error: error,
        localErrorDetail: true,
      );
      return const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.failed,
      );
    } finally {
      final ownedDirectory = exportDirectory;
      if (ownedDirectory != null) {
        // Retain the file throughout human interaction, including failures.
        // Each timer owns only its export; display-name collisions are safe.
        unawaited(
          Future<void>.delayed(const Duration(minutes: 5), () async {
            try {
              await ownedDirectory.delete(recursive: true);
            } catch (error, stackTrace) {
              AppLogger.instance.event(
                LogEvents.storageTemporaryFileCleanupDegraded,
                fields: {
                  'entityKind': LogValue.token('agent_artifact'),
                  'operationId': LogValue.count(operationId),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.operationFileSystemFailed,
                  ),
                },
                error: error,
                stackTrace: stackTrace,
              );
            }
          }),
        );
      }
    }
  }
}

class AgentArtifactEntry {
  const AgentArtifactEntry({
    required this.id,
    required this.fileName,
    required this.mimeType,
    required this.fileSize,
    required this.createdAt,
    required this.extractionStatus,
    required this.previewKind,
    required this.isGenerated,
    required this.canPreview,
    this.artifactType,
    this.recipientCount,
    this.attachmentCount,
    this.attendeeCount,
    this.hasCalendarTarget,
    this.hasSourceContext,
    this.draftStatus,
  });

  factory AgentArtifactEntry.fromFile(
    AgentWorkspaceFile file, {
    required AgentWorkspaceExtractionStatus extractionStatus,
    required Map<String, dynamic> metadata,
  }) {
    final previewKind = AgentArtifactsController.previewKindFor(
      file,
      metadata: metadata,
    );
    final extractedText = file.extractedText;
    final artifactType = _safeArtifactType(metadata['artifactType']);
    return AgentArtifactEntry(
      id: file.id,
      fileName: safeArtifactDisplayFileName(file.fileName),
      mimeType: safeArtifactMimeType(file.mimeType),
      fileSize: file.fileSize,
      createdAt: file.createdAt,
      extractionStatus: extractionStatus,
      previewKind: previewKind,
      isGenerated: metadata['generated'] == true,
      artifactType: artifactType,
      recipientCount: _safeMetadataCount(metadata['recipientCount']),
      attachmentCount: _safeMetadataCount(metadata['attachmentCount']),
      attendeeCount: _safeMetadataCount(metadata['attendeeCount']),
      hasCalendarTarget: _safeMetadataBool(metadata['hasCalendarTarget']),
      hasSourceContext: _safeMetadataBool(metadata['hasSourceContext']),
      draftStatus: _safeDraftStatus(metadata['draftStatus']),
      canPreview:
          (previewKind == AgentArtifactPreviewKind.emailDraft ||
              previewKind == AgentArtifactPreviewKind.calendarEventDraft ||
              previewKind != AgentArtifactPreviewKind.unsupported) &&
          extractedText != null &&
          extractedText.trim().isNotEmpty,
    );
  }

  final int id;
  final String fileName;
  final String? mimeType;
  final int fileSize;
  final DateTime createdAt;
  final AgentWorkspaceExtractionStatus extractionStatus;
  final AgentArtifactPreviewKind previewKind;
  final bool isGenerated;
  final bool canPreview;
  final String? artifactType;
  final int? recipientCount;
  final int? attachmentCount;
  final int? attendeeCount;
  final bool? hasCalendarTarget;
  final bool? hasSourceContext;
  final String? draftStatus;

  bool get isEmailDraft => artifactType == agentEmailDraftArtifactType;

  bool get isCalendarEventDraft {
    return artifactType == agentCalendarEventDraftArtifactType;
  }
}

class AgentArtifactPreview {
  const AgentArtifactPreview({
    required this.entry,
    required this.previewKind,
    required this.text,
    required this.isTruncated,
    this.rawText,
  });

  final AgentArtifactEntry entry;
  final AgentArtifactPreviewKind previewKind;
  final String? text;
  final bool isTruncated;

  /// Bounded source text when the rendered preview is a derived format.
  ///
  /// CSV previews keep this alongside the ASCII raw view so UI renderers and
  /// clipboard actions never need to reverse-parse the ASCII table.
  final String? rawText;

  String? get sourceText => rawText ?? text;
}

/// Parses RFC 4180-style CSV preview text for presentation renderers.
List<List<String>> parseAgentArtifactCsv(String text) {
  return _CsvPreviewParser.parse(text);
}

class AgentEmailProviderDraftPreviewRequest {
  const AgentEmailProviderDraftPreviewRequest({
    required this.runId,
    required this.draftId,
    required this.operationBindingHash,
    this.actionType = AgentExternalActionType.emailProviderDraftCreate,
  });

  final int runId;
  final String draftId;
  final String? operationBindingHash;
  final AgentExternalActionType actionType;

  @override
  bool operator ==(Object other) {
    return other is AgentEmailProviderDraftPreviewRequest &&
        other.runId == runId &&
        other.draftId == draftId &&
        other.operationBindingHash == operationBindingHash &&
        other.actionType == actionType;
  }

  @override
  int get hashCode =>
      Object.hash(runId, draftId, operationBindingHash, actionType);
}

enum AgentEmailProviderDraftPreviewStatus { ready, unavailable, stale }

class AgentEmailProviderDraftPreview {
  const AgentEmailProviderDraftPreview({
    required this.status,
    this.senderAccount,
    this.recipients,
    this.subject,
    this.bodyPreview,
    this.attachments,
  });

  const AgentEmailProviderDraftPreview.unavailable()
    : this(status: AgentEmailProviderDraftPreviewStatus.unavailable);

  const AgentEmailProviderDraftPreview.stale({
    required String senderAccount,
    required String recipients,
    required String subject,
    required String bodyPreview,
    String? attachments,
  }) : this(
         status: AgentEmailProviderDraftPreviewStatus.stale,
         senderAccount: senderAccount,
         recipients: recipients,
         subject: subject,
         bodyPreview: bodyPreview,
         attachments: attachments,
       );

  const AgentEmailProviderDraftPreview.ready({
    required String senderAccount,
    required String recipients,
    required String subject,
    required String bodyPreview,
    String? attachments,
  }) : this(
         status: AgentEmailProviderDraftPreviewStatus.ready,
         senderAccount: senderAccount,
         recipients: recipients,
         subject: subject,
         bodyPreview: bodyPreview,
         attachments: attachments,
       );

  final AgentEmailProviderDraftPreviewStatus status;
  final String? senderAccount;
  final String? recipients;
  final String? subject;
  final String? bodyPreview;
  final String? attachments;

  bool get canConfirm => status == AgentEmailProviderDraftPreviewStatus.ready;
}

class AgentCalendarProviderActionPreviewRequest {
  const AgentCalendarProviderActionPreviewRequest({
    required this.runId,
    required this.draftId,
    required this.operationBindingHash,
    required this.actionType,
    this.context = const <String, dynamic>{},
  });

  final int runId;
  final String draftId;
  final String? operationBindingHash;
  final AgentExternalActionType actionType;
  final Map<String, dynamic> context;

  @override
  bool operator ==(Object other) {
    return other is AgentCalendarProviderActionPreviewRequest &&
        other.runId == runId &&
        other.draftId == draftId &&
        other.operationBindingHash == operationBindingHash &&
        other.actionType == actionType &&
        _mapEquals(other.context, context);
  }

  @override
  int get hashCode => Object.hash(
    runId,
    draftId,
    operationBindingHash,
    actionType,
    Object.hashAll(
      context.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );
}

enum AgentCalendarProviderActionPreviewStatus { ready, unavailable, stale }

class AgentCalendarProviderActionPreview {
  const AgentCalendarProviderActionPreview({
    required this.status,
    this.account,
    this.calendar,
    this.title,
    this.time,
    this.attendees,
    this.location,
    this.consequence,
  });

  const AgentCalendarProviderActionPreview.unavailable()
    : this(status: AgentCalendarProviderActionPreviewStatus.unavailable);

  const AgentCalendarProviderActionPreview.stale({
    required String account,
    required String calendar,
    required String title,
    required String time,
    required String attendees,
    required String location,
    required String consequence,
  }) : this(
         status: AgentCalendarProviderActionPreviewStatus.stale,
         account: account,
         calendar: calendar,
         title: title,
         time: time,
         attendees: attendees,
         location: location,
         consequence: consequence,
       );

  const AgentCalendarProviderActionPreview.ready({
    required String account,
    required String calendar,
    required String title,
    required String time,
    required String attendees,
    required String location,
    required String consequence,
  }) : this(
         status: AgentCalendarProviderActionPreviewStatus.ready,
         account: account,
         calendar: calendar,
         title: title,
         time: time,
         attendees: attendees,
         location: location,
         consequence: consequence,
       );

  final AgentCalendarProviderActionPreviewStatus status;
  final String? account;
  final String? calendar;
  final String? title;
  final String? time;
  final String? attendees;
  final String? location;
  final String? consequence;

  bool get canConfirm =>
      status == AgentCalendarProviderActionPreviewStatus.ready;
}

enum AgentArtifactPreviewKind {
  emailDraft,
  calendarEventDraft,
  markdown,
  plainText,
  json,
  csv,
  html,
  pdf,
  officeDocument,
  officeSpreadsheet,
  officePresentation,
  unsupported,
}

enum AgentArtifactTransferStatus {
  completed,
  cancelled,
  failed,
  unavailable,

  /// A bounded step was abandoned before the picker settled. Nothing is known
  /// about whether the file was written — never report this as a failure.
  outcomeUnknown,
}

class AgentArtifactTransferResult {
  const AgentArtifactTransferResult({required this.status});

  final AgentArtifactTransferStatus status;

  bool get completed => status == AgentArtifactTransferStatus.completed;
}

enum AgentEmailDraftSaveStatus { saved, validationFailed, failed, unavailable }

class AgentEmailDraftSaveResult {
  const AgentEmailDraftSaveResult({required this.status, this.validation});

  factory AgentEmailDraftSaveResult.validationFailed(
    AgentEmailDraftValidation validation,
  ) {
    return AgentEmailDraftSaveResult(
      status: AgentEmailDraftSaveStatus.validationFailed,
      validation: validation,
    );
  }

  final AgentEmailDraftSaveStatus status;
  final AgentEmailDraftValidation? validation;

  bool get saved => status == AgentEmailDraftSaveStatus.saved;
}

enum AgentCalendarEventDraftSaveStatus {
  saved,
  validationFailed,
  failed,
  unavailable,
}

class AgentCalendarEventDraftSaveResult {
  const AgentCalendarEventDraftSaveResult({
    required this.status,
    this.validation,
  });

  factory AgentCalendarEventDraftSaveResult.validationFailed(
    AgentCalendarEventDraftValidation validation,
  ) {
    return AgentCalendarEventDraftSaveResult(
      status: AgentCalendarEventDraftSaveStatus.validationFailed,
      validation: validation,
    );
  }

  final AgentCalendarEventDraftSaveStatus status;
  final AgentCalendarEventDraftValidation? validation;

  bool get saved => status == AgentCalendarEventDraftSaveStatus.saved;
}

class _FormattedPreview {
  const _FormattedPreview({required this.text, required this.isTruncated});

  final String text;
  final bool isTruncated;
}

class _CsvPreviewParser {
  const _CsvPreviewParser._();

  static List<List<String>> parse(String text) {
    final rows = <List<String>>[];
    final currentRow = <String>[];
    final currentCell = StringBuffer();
    var inQuotes = false;

    for (var i = 0; i < text.length; i++) {
      final char = text[i];
      if (char == '"') {
        if (inQuotes && i + 1 < text.length && text[i + 1] == '"') {
          currentCell.write('"');
          i++;
        } else {
          inQuotes = !inQuotes;
        }
        continue;
      }
      if (char == ',' && !inQuotes) {
        currentRow.add(currentCell.toString());
        currentCell.clear();
        continue;
      }
      if ((char == '\n' || char == '\r') && !inQuotes) {
        if (char == '\r' && i + 1 < text.length && text[i + 1] == '\n') {
          i++;
        }
        currentRow.add(currentCell.toString());
        currentCell.clear();
        rows.add(List<String>.from(currentRow));
        currentRow.clear();
        continue;
      }
      currentCell.write(char);
    }

    if (currentCell.isNotEmpty || currentRow.isNotEmpty) {
      currentRow.add(currentCell.toString());
      rows.add(List<String>.from(currentRow));
    }

    return rows
        .where((row) => row.any((cell) => cell.trim().isNotEmpty))
        .toList(growable: false);
  }
}

const Set<String> _plainTextExts = {
  'txt',
  'text',
  'log',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'css',
  'js',
  'ts',
  'dart',
  'py',
  'sql',
};

String safeArtifactDisplayFileName(String value) {
  final normalized = value.trim().split(RegExp(r'[\\/]')).last.trim();
  if (normalized.isEmpty) return 'artifact';
  final cleaned = normalized.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
  return cleaned.isEmpty ? 'artifact' : cleaned;
}

String safeArtifactExportFileName(String value, {String? mimeType}) {
  final display = safeArtifactDisplayFileName(value);
  var cleaned = display
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'\s+'), '_')
      .trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    cleaned = 'artifact';
  }
  if (p.extension(cleaned).isEmpty) {
    cleaned = '$cleaned${_extensionForMime(mimeType)}';
  }
  if (cleaned.length <= 96) return cleaned;
  final ext = p.extension(cleaned);
  final stem = p.basenameWithoutExtension(cleaned);
  final maxStem = (96 - ext.length).clamp(8, 96).toInt();
  return '${stem.substring(0, maxStem)}$ext';
}

String? safeArtifactMimeType(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.contains(RegExp(r'[\r\n\t]'))) return null;
  return trimmed.length > 120 ? '${trimmed.substring(0, 117)}...' : trimmed;
}

String _extensionForMime(String? mimeType) {
  return switch (mimeType?.trim().toLowerCase()) {
    'application/json' => '.json',
    'text/csv' => '.csv',
    'text/markdown' => '.md',
    'text/html' => '.html',
    'text/plain' => '.txt',
    'application/pdf' => '.pdf',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
      '.docx',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' =>
      '.xlsx',
    'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
      '.pptx',
    _ => '.txt',
  };
}

bool _isEmailDraftArtifact(
  AgentWorkspaceFile file,
  Map<String, dynamic> metadata,
) {
  final artifactType = metadata['artifactType']?.toString().trim();
  if (artifactType == agentEmailDraftArtifactType) return true;
  return file.mimeType?.trim().toLowerCase() == agentEmailDraftMimeType;
}

bool _isCalendarEventDraftArtifact(
  AgentWorkspaceFile file,
  Map<String, dynamic> metadata,
) {
  final artifactType = metadata['artifactType']?.toString().trim();
  if (artifactType == agentCalendarEventDraftArtifactType) return true;
  return file.mimeType?.trim().toLowerCase() == agentCalendarEventDraftMimeType;
}

Future<AgentEmailProviderDraftPreview> _emailProviderDraftPreview({
  required List<AgentWorkspaceFile> files,
  required AgentEmailProviderDraftPreviewRequest request,
  required AgentWorkspaceRepository workspaceRepository,
  required ConnectorMetadataRepository connectorRepository,
}) async {
  final safeDraftId = _safeMetadataString(request.draftId, maxChars: 120);
  if (safeDraftId == null) {
    return const AgentEmailProviderDraftPreview.unavailable();
  }
  for (final file in files) {
    if (file.kind != AgentWorkspaceFileKind.artifact) continue;
    final metadata = workspaceRepository.decodeMetadata(file.metadata);
    if (_safeMetadataString(
          metadata[agentEmailProviderDraftArtifactDraftIdKey],
          maxChars: 120,
        ) !=
        safeDraftId) {
      continue;
    }
    if (!_isEmailDraftArtifact(file, metadata)) {
      return const AgentEmailProviderDraftPreview.unavailable();
    }
    final accountId = _safeMetadataInt(
      metadata[agentEmailProviderDraftArtifactAccountIdKey],
    );
    final expectedBinding =
        _safeMetadataString(request.operationBindingHash, maxChars: 64) ??
        _safeMetadataString(
          metadata[agentEmailProviderDraftArtifactBindingHashKey],
          maxChars: 64,
        );
    final text = file.extractedText;
    if (accountId == null ||
        expectedBinding == null ||
        text == null ||
        text.trim().isEmpty) {
      return const AgentEmailProviderDraftPreview.unavailable();
    }

    final account = await connectorRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    final senderAccount = _senderAccountLabel(account, accountId);
    if (account == null ||
        ConnectorProviderType.fromStorageValue(account.provider) !=
            ConnectorProviderType.gmail ||
        account.status != ConnectorAccountStatuses.connected) {
      return const AgentEmailProviderDraftPreview.unavailable();
    }

    AgentEmailDraft draft;
    try {
      draft = AgentEmailDraft.fromJson(text).normalizedForSave();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentEmailProviderPreviewDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(request.runId)),
          'artifact': LogValue.ref(LogRef.uuid(request.draftId)),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return const AgentEmailProviderDraftPreview.unavailable();
    }
    final actualBinding = switch (request.actionType) {
      AgentExternalActionType.emailProviderDraftCreate =>
        agentEmailProviderDraftCreateBindingHash(
          accountId: accountId,
          artifactId: file.syncId ?? file.id.toString(),
          draft: draft,
        ),
      AgentExternalActionType.emailSend => agentEmailSendBindingHash(
        accountId: accountId,
        artifactId: file.syncId ?? file.id.toString(),
        draft: draft,
      ),
      _ => null,
    };
    if (actualBinding == null) {
      return const AgentEmailProviderDraftPreview.unavailable();
    }
    final isStale =
        actualBinding != expectedBinding ||
        draft.status != AgentEmailDraftStatus.ready ||
        !draft.validate().isValid ||
        draft.attachmentCount > 0;
    final recipients = _recipientPreview(draft);
    final subject = draft.subject.trim();
    final bodyPreview = _bodyPreview(draft.body);
    final attachments = _attachmentPreview(draft);
    if (isStale) {
      return AgentEmailProviderDraftPreview.stale(
        senderAccount: senderAccount,
        recipients: recipients,
        subject: subject,
        bodyPreview: bodyPreview,
        attachments: attachments,
      );
    }
    return AgentEmailProviderDraftPreview.ready(
      senderAccount: senderAccount,
      recipients: recipients,
      subject: subject,
      bodyPreview: bodyPreview,
      attachments: attachments,
    );
  }
  return const AgentEmailProviderDraftPreview.unavailable();
}

Future<AgentCalendarProviderActionPreview> _calendarProviderActionPreview({
  required List<AgentWorkspaceFile> files,
  required AgentCalendarProviderActionPreviewRequest request,
  required AgentWorkspaceRepository workspaceRepository,
  required ConnectorMetadataRepository connectorRepository,
}) async {
  return switch (request.actionType) {
    AgentExternalActionType.calendarCreate ||
    AgentExternalActionType.calendarUpdate => _calendarDraftActionPreview(
      files: files,
      request: request,
      workspaceRepository: workspaceRepository,
      connectorRepository: connectorRepository,
    ),
    AgentExternalActionType.calendarDelete => _calendarDeleteActionPreview(
      request: request,
      connectorRepository: connectorRepository,
    ),
    _ => const AgentCalendarProviderActionPreview.unavailable(),
  };
}

Future<AgentCalendarProviderActionPreview> _calendarDraftActionPreview({
  required List<AgentWorkspaceFile> files,
  required AgentCalendarProviderActionPreviewRequest request,
  required AgentWorkspaceRepository workspaceRepository,
  required ConnectorMetadataRepository connectorRepository,
}) async {
  final safeDraftId = _safeMetadataString(request.draftId, maxChars: 120);
  if (safeDraftId == null) {
    return const AgentCalendarProviderActionPreview.unavailable();
  }
  for (final file in files) {
    if (file.kind != AgentWorkspaceFileKind.artifact) continue;
    final metadata = workspaceRepository.decodeMetadata(file.metadata);
    if (_safeMetadataString(
          metadata[agentCalendarProviderActionDraftIdKey],
          maxChars: 120,
        ) !=
        safeDraftId) {
      continue;
    }
    if (!_isCalendarEventDraftArtifact(file, metadata)) {
      return const AgentCalendarProviderActionPreview.unavailable();
    }
    final accountId =
        _safeMetadataInt(metadata[agentCalendarProviderActionAccountIdKey]) ??
        _safeMetadataInt(request.context['account_id']);
    final expectedBinding =
        _safeMetadataString(request.operationBindingHash, maxChars: 64) ??
        _safeMetadataString(
          metadata[agentCalendarProviderActionBindingHashKey],
          maxChars: 64,
        );
    final text = file.extractedText;
    if (accountId == null ||
        expectedBinding == null ||
        text == null ||
        text.trim().isEmpty) {
      return const AgentCalendarProviderActionPreview.unavailable();
    }

    final account = await connectorRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null ||
        ConnectorProviderType.fromStorageValue(account.provider) !=
            ConnectorProviderType.googleCalendar ||
        account.status != ConnectorAccountStatuses.connected) {
      return const AgentCalendarProviderActionPreview.unavailable();
    }

    AgentCalendarEventDraft draft;
    try {
      draft = AgentCalendarEventDraft.fromJson(text).normalizedForSave();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentCalendarProviderPreviewDegraded,
        fields: {
          'run': LogValue.ref(LogRef.rowId(request.runId)),
          'artifact': LogValue.ref(LogRef.uuid(request.draftId)),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return const AgentCalendarProviderActionPreview.unavailable();
    }

    final artifactId = file.syncId ?? file.id.toString();
    ConnectorItem? eventItem;
    String? eventItemUuid;
    String? actualBinding;
    if (request.actionType == AgentExternalActionType.calendarCreate) {
      actualBinding = agentCalendarEventCreateBindingHash(
        accountId: accountId,
        artifactId: artifactId,
        draft: draft,
      );
    } else if (request.actionType == AgentExternalActionType.calendarUpdate) {
      eventItemUuid =
          _safeMetadataString(
            metadata[agentCalendarProviderActionEventItemUuidKey],
            maxChars: 64,
          ) ??
          _safeMetadataString(request.context['event_item_uuid'], maxChars: 64);
      if (eventItemUuid == null) {
        return const AgentCalendarProviderActionPreview.unavailable();
      }
      eventItem = await connectorRepository.getItem(
        accountId: accountId,
        itemUuid: eventItemUuid,
        includeDeleted: false,
      );
      if (!_isCalendarEventItem(eventItem)) {
        return const AgentCalendarProviderActionPreview.unavailable();
      }
      actualBinding = agentCalendarEventUpdateBindingHash(
        accountId: accountId,
        artifactId: artifactId,
        eventItemUuid: eventItemUuid,
        eventVersionToken: eventItem!.versionToken,
        draft: draft,
      );
    }
    if (actualBinding == null) {
      return const AgentCalendarProviderActionPreview.unavailable();
    }

    final calendar =
        normalizeGoogleCalendarAlias(draft.calendarTargetAlias) ??
        _calendarAliasFromItem(eventItem) ??
        'Primary calendar';
    final accountLabel = _calendarAccountLabel(account, accountId);
    final preview = _calendarPreviewFromDraft(
      account: accountLabel,
      calendar: calendar,
      draft: draft,
      actionType: request.actionType,
    );
    final stale =
        actualBinding != expectedBinding ||
        draft.status != AgentCalendarEventDraftStatus.ready ||
        !draft.validate().isValid;
    return stale
        ? AgentCalendarProviderActionPreview.stale(
            account: preview.account!,
            calendar: preview.calendar!,
            title: preview.title!,
            time: preview.time!,
            attendees: preview.attendees!,
            location: preview.location!,
            consequence: preview.consequence!,
          )
        : preview;
  }
  return const AgentCalendarProviderActionPreview.unavailable();
}

Future<AgentCalendarProviderActionPreview> _calendarDeleteActionPreview({
  required AgentCalendarProviderActionPreviewRequest request,
  required ConnectorMetadataRepository connectorRepository,
}) async {
  final accountId = _safeMetadataInt(request.context['account_id']);
  final eventItemUuid = _safeMetadataString(
    request.context['event_item_uuid'],
    maxChars: 64,
  );
  final expectedBinding = _safeMetadataString(
    request.operationBindingHash,
    maxChars: 64,
  );
  if (accountId == null || eventItemUuid == null || expectedBinding == null) {
    return const AgentCalendarProviderActionPreview.unavailable();
  }
  final account = await connectorRepository.getAccount(
    accountId,
    includeDisconnected: false,
  );
  final item = await connectorRepository.getItem(
    accountId: accountId,
    itemUuid: eventItemUuid,
    includeDeleted: false,
  );
  if (account == null ||
      ConnectorProviderType.fromStorageValue(account.provider) !=
          ConnectorProviderType.googleCalendar ||
      account.status != ConnectorAccountStatuses.connected ||
      !_isCalendarEventItem(item)) {
    return const AgentCalendarProviderActionPreview.unavailable();
  }
  final actualBinding = agentCalendarEventDeleteBindingHash(
    accountId: accountId,
    eventItemUuid: eventItemUuid,
    eventVersionToken: item!.versionToken,
  );
  final metadata = _decodeMetadata(item.metadata);
  final accountLabel = _calendarAccountLabel(account, accountId);
  final calendar =
      normalizeGoogleCalendarAlias(metadata['calendarIdAlias']) ??
      'Selected calendar';
  final title = _safeMetadataString(item.title, maxChars: 512) ?? 'Event';
  final time = _calendarTimePreview(
    _safeMetadataString(metadata['startTime'], maxChars: 80),
    _safeMetadataString(metadata['endTime'], maxChars: 80),
    _safeMetadataString(metadata['timeZone'], maxChars: 80),
  );
  final attendees = _attendeeCountPreview(
    _safeMetadataCount(metadata['attendeeCount']) ?? 0,
  );
  final location =
      _safeMetadataString(metadata['locationSummary'], maxChars: 256) ??
      'No location';
  const consequence = 'Deletes this Calendar event after confirmation.';
  return actualBinding == expectedBinding
      ? AgentCalendarProviderActionPreview.ready(
          account: accountLabel,
          calendar: calendar,
          title: title,
          time: time,
          attendees: attendees,
          location: location,
          consequence: consequence,
        )
      : AgentCalendarProviderActionPreview.stale(
          account: accountLabel,
          calendar: calendar,
          title: title,
          time: time,
          attendees: attendees,
          location: location,
          consequence: consequence,
        );
}

AgentCalendarProviderActionPreview _calendarPreviewFromDraft({
  required String account,
  required String calendar,
  required AgentCalendarEventDraft draft,
  required AgentExternalActionType actionType,
}) {
  final normalized = draft.normalizedForSave();
  return AgentCalendarProviderActionPreview.ready(
    account: account,
    calendar: calendar,
    title: normalized.title.isEmpty ? 'Untitled event' : normalized.title,
    time: _calendarTimePreview(
      normalized.startTime,
      normalized.endTime,
      normalized.timeZone,
    ),
    attendees: normalized.attendees.isEmpty
        ? 'No attendees'
        : normalized.attendees.join(', '),
    location: normalized.location.isEmpty ? 'No location' : normalized.location,
    consequence: switch (actionType) {
      AgentExternalActionType.calendarCreate =>
        'Creates this Calendar event after confirmation.',
      AgentExternalActionType.calendarUpdate =>
        'Updates this Calendar event after confirmation.',
      _ => 'Changes this Calendar event after confirmation.',
    },
  );
}

String? _safeArtifactType(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 80) return null;
  if (!RegExp(r'^[a-z0-9_,-]+$').hasMatch(value)) return null;
  return value;
}

String? _safeDraftStatus(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 40) return null;
  for (final status in AgentEmailDraftStatus.values) {
    if (status.name == value || status.jsonName == value) {
      return status.jsonName;
    }
  }
  for (final status in AgentCalendarEventDraftStatus.values) {
    if (status.name == value || status.jsonName == value) {
      return status.jsonName;
    }
  }
  return null;
}

int? _safeMetadataCount(Object? raw) {
  final parsed = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  if (parsed == null || parsed < 0 || parsed > 1000000) return null;
  return parsed;
}

bool? _safeMetadataBool(Object? raw) {
  if (raw is bool) return raw;
  final value = raw?.toString().trim().toLowerCase();
  return switch (value) {
    'true' => true,
    'false' => false,
    _ => null,
  };
}

int? _safeMetadataInt(Object? raw) {
  final parsed = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  if (parsed == null || parsed <= 0 || parsed > (1 << 31)) return null;
  return parsed;
}

String? _safeMetadataString(Object? raw, {required int maxChars}) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > maxChars) return null;
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(value)) return null;
  return value;
}

String _senderAccountLabel(ConnectorAccount? account, int accountId) {
  final email = _safeMetadataString(account?.displayEmail, maxChars: 254);
  final name = _safeMetadataString(account?.displayName, maxChars: 255);
  if (name != null && email != null) return '$name <$email>';
  if (email != null) return email;
  if (name != null) return name;
  return 'Gmail account $accountId';
}

String _calendarAccountLabel(ConnectorAccount? account, int accountId) {
  final email = _safeMetadataString(account?.displayEmail, maxChars: 254);
  final name = _safeMetadataString(account?.displayName, maxChars: 255);
  if (name != null && email != null) return '$name <$email>';
  if (email != null) return email;
  if (name != null) return name;
  return 'Calendar account $accountId';
}

String? _calendarAliasFromItem(ConnectorItem? item) {
  if (item == null) return null;
  return normalizeGoogleCalendarAlias(
    _decodeMetadata(item.metadata)['calendarIdAlias'],
  );
}

bool _isCalendarEventItem(ConnectorItem? item) {
  return item != null &&
      ConnectorProviderType.fromStorageValue(item.provider) ==
          ConnectorProviderType.googleCalendar &&
      ConnectorItemKind.fromStorageValue(item.itemType) ==
          ConnectorItemKind.event &&
      !item.isDeleted;
}

Map<String, dynamic> _decodeMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return const {};
  try {
    final decoded = jsonDecode(encoded);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  } on FormatException {
    return const {};
  }
  return const {};
}

String _calendarTimePreview(String? start, String? end, String? timeZone) {
  final safeStart = _safeMetadataString(start, maxChars: 80);
  final safeEnd = _safeMetadataString(end, maxChars: 80);
  final safeTimeZone = _safeMetadataString(timeZone, maxChars: 80);
  final time = switch ((safeStart, safeEnd)) {
    (final s?, final e?) => '$s - $e',
    (final s?, null) => s,
    (null, final e?) => e,
    _ => 'Time unavailable',
  };
  return safeTimeZone == null ? time : '$time ($safeTimeZone)';
}

String _attendeeCountPreview(int count) {
  if (count <= 0) return 'No attendees';
  if (count == 1) return '1 attendee';
  return '$count attendees';
}

bool _mapEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (!b.containsKey(entry.key) || b[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

String _recipientPreview(AgentEmailDraft draft) {
  final parts = <String>[
    if (draft.to.isNotEmpty) 'To: ${draft.to.join(', ')}',
    if (draft.cc.isNotEmpty) 'Cc: ${draft.cc.join(', ')}',
    if (draft.bcc.isNotEmpty) 'Bcc: ${draft.bcc.join(', ')}',
  ];
  return parts.join(' | ');
}

String _bodyPreview(String body) {
  final normalized = body.replaceAll(RegExp(r'\r\n?'), '\n').trimRight();
  const maxChars = 1200;
  if (normalized.length <= maxChars) return normalized;
  return '${normalized.substring(0, maxChars)}...';
}

String _attachmentPreview(AgentEmailDraft draft) {
  if (draft.attachments.isEmpty) return 'No attachments';
  final visible = draft.attachments
      .take(3)
      .map((attachment) {
        final name = attachment.fileName?.trim();
        final mime = attachment.mimeType?.trim();
        final size = attachment.sizeBytes;
        final parts = <String>[
          if (name != null && name.isNotEmpty) name else 'Attachment',
          if (mime != null && mime.isNotEmpty) mime,
          if (size != null) _formatByteCount(size),
        ];
        return parts.join(' / ');
      })
      .toList(growable: false);
  if (draft.attachments.length > visible.length) {
    visible.add('${draft.attachments.length - visible.length} more');
  }
  return visible.join('; ');
}

String _formatByteCount(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
