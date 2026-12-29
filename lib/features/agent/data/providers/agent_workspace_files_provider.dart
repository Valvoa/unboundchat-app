// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/file/attachment_capabilities.dart';
import '../../../../services/file/file_picker_service.dart';
import '../repositories/agent_workspace_repository.dart';

final agentWorkspaceFileEntriesProvider = StreamProvider.autoDispose
    .family<List<AgentWorkspaceFileEntry>, int>((ref, runId) {
      final repository = ref.watch(agentWorkspaceRepositoryProvider);
      return repository
          .watchFiles(runId)
          .map(
            (files) => files
                .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
                .map((file) {
                  return AgentWorkspaceFileEntry.fromFile(
                    file,
                    extractionStatus: repository.extractionStatusFor(file),
                  );
                })
                .toList(growable: false),
          );
    });

final agentWorkspaceFilesControllerProvider =
    Provider<AgentWorkspaceFilesActions>((ref) {
      return AgentWorkspaceFilesController(
        repository: ref.watch(agentWorkspaceRepositoryProvider),
        filePickerService: ref.watch(filePickerServiceProvider),
      );
    });

abstract class AgentWorkspaceFilesActions {
  Future<AgentWorkspaceAddResult> pickAndAddFiles({required AgentRun run});

  Future<AgentWorkspaceAddResult> addPickedAttachments({
    required AgentRun run,
    required List<PickedAttachment> attachments,
  });

  Future<AgentWorkspaceFilePreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentWorkspaceFilesController.previewMaxChars,
  });

  Future<bool> softDelete({required int runId, required int fileId});

  Future<AgentWorkspaceFile?> workspaceFile({
    required int runId,
    required int fileId,
  });

  AgentWorkspaceFileKind classifyAttachment(PickedAttachment attachment);
}

class AgentWorkspaceFilesController implements AgentWorkspaceFilesActions {
  const AgentWorkspaceFilesController({
    required AgentWorkspaceRepository repository,
    required FilePickerService filePickerService,
  }) : _repository = repository,
       _filePickerService = filePickerService;

  static const int previewMaxChars = 4000;

  final AgentWorkspaceRepository _repository;
  final FilePickerService _filePickerService;

  @override
  Future<AgentWorkspaceAddResult> pickAndAddFiles({
    required AgentRun run,
  }) async {
    final rejected = <String>[];
    final attachments = await _filePickerService.pickAnyFiles(
      allowMultiple: true,
      rejectedFiles: rejected,
    );
    final result = await addPickedAttachments(
      run: run,
      attachments: attachments,
    );
    return result.copyWith(
      rejectedCount: result.rejectedCount + rejected.length,
    );
  }

  @override
  Future<AgentWorkspaceAddResult> addPickedAttachments({
    required AgentRun run,
    required List<PickedAttachment> attachments,
  }) async {
    var added = 0;
    var rejected = 0;
    for (final attachment in attachments) {
      final validationError = _filePickerService.validateAttachment(attachment);
      if (validationError != null) {
        rejected += 1;
        continue;
      }
      await _repository.addFileFromPath(
        run: run,
        sourcePath: attachment.path,
        fileName: attachment.name,
        kind: classifyAttachment(attachment),
        mimeType: attachment.mimeType,
      );
      added += 1;
    }
    return AgentWorkspaceAddResult(addedCount: added, rejectedCount: rejected);
  }

  @override
  Future<AgentWorkspaceFilePreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = previewMaxChars,
  }) async {
    final file = await _repository.getFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final status = _repository.extractionStatusFor(file);
    final text = file.extractedText;
    if (text == null || text.trim().isEmpty) {
      return AgentWorkspaceFilePreview(
        fileName: _safeFileName(file.fileName),
        status: status,
        text: null,
        isTruncated: false,
      );
    }
    final sanitized = sanitizePreviewText(text);
    final clipped = sanitized.length > maxChars
        ? sanitized.substring(0, maxChars)
        : sanitized;
    return AgentWorkspaceFilePreview(
      fileName: _safeFileName(file.fileName),
      status: status,
      text: clipped,
      isTruncated: sanitized.length > clipped.length,
    );
  }

  @override
  Future<bool> softDelete({required int runId, required int fileId}) {
    return _repository.softDeleteFile(runId: runId, fileId: fileId);
  }

  @override
  Future<AgentWorkspaceFile?> workspaceFile({
    required int runId,
    required int fileId,
  }) {
    return _repository.getFile(runId: runId, fileId: fileId);
  }

  @override
  AgentWorkspaceFileKind classifyAttachment(PickedAttachment attachment) {
    final mimeType = attachment.mimeType.toLowerCase();
    final ext = _extensionOf(attachment.name);
    if (mimeType.startsWith('image/')) {
      return AgentWorkspaceFileKind.image;
    }
    if (_dataExtensions.contains(ext) || _isStructuredMimeType(mimeType)) {
      return AgentWorkspaceFileKind.data;
    }
    return AgentWorkspaceFileKind.document;
  }

  static String sanitizePreviewText(String value) {
    return value
        .replaceAll(_windowsPathPattern, '[local path]')
        .replaceAll(_uncPathPattern, '[local path]')
        .replaceAll(_unixHostPathPattern, '[local path]');
  }

  static final RegExp _windowsPathPattern = RegExp(r'([A-Za-z]:\\[^\s<>"|]+)');
  static final RegExp _uncPathPattern = RegExp(r'(\\\\[^\s<>"|]+)');
  static final RegExp _unixHostPathPattern = RegExp(
    r'((?:/Users|/home|/var|/tmp)/[^\s<>"|]+)',
  );

  bool _isStructuredMimeType(String mimeType) {
    return mimeType == 'application/json' ||
        mimeType == 'application/xml' ||
        mimeType == 'text/csv' ||
        mimeType == 'text/xml' ||
        mimeType == 'application/x-yaml' ||
        mimeType == 'application/yaml' ||
        mimeType == 'application/toml' ||
        mimeType == 'application/sql' ||
        mimeType == 'application/graphql' ||
        mimeType == 'application/x-protobuf' ||
        mimeType.endsWith('+json') ||
        mimeType.endsWith('+xml');
  }

  String _extensionOf(String fileName) {
    final ext = p.extension(fileName).replaceFirst('.', '').toLowerCase();
    if (ext.isNotEmpty) return ext;
    final lower = fileName.trim().toLowerCase();
    return AttachmentCapabilities.textBasedExtensions.contains(lower)
        ? lower
        : '';
  }
}

class AgentWorkspaceFileEntry {
  const AgentWorkspaceFileEntry({
    required this.id,
    required this.fileName,
    required this.kind,
    required this.mimeType,
    required this.fileSize,
    required this.createdAt,
    required this.extractionStatus,
    required this.hasPreview,
  });

  factory AgentWorkspaceFileEntry.fromFile(
    AgentWorkspaceFile file, {
    required AgentWorkspaceExtractionStatus extractionStatus,
  }) {
    final extractedText = file.extractedText;
    return AgentWorkspaceFileEntry(
      id: file.id,
      fileName: _safeFileName(file.fileName),
      kind: file.kind,
      mimeType: _safeMimeType(file.mimeType),
      fileSize: file.fileSize,
      createdAt: file.createdAt,
      extractionStatus: extractionStatus,
      hasPreview: extractedText != null && extractedText.trim().isNotEmpty,
    );
  }

  final int id;
  final String fileName;
  final AgentWorkspaceFileKind kind;
  final String? mimeType;
  final int fileSize;
  final DateTime createdAt;
  final AgentWorkspaceExtractionStatus extractionStatus;
  final bool hasPreview;
}

class AgentWorkspaceFilePreview {
  const AgentWorkspaceFilePreview({
    required this.fileName,
    required this.status,
    required this.text,
    required this.isTruncated,
  });

  final String fileName;
  final AgentWorkspaceExtractionStatus status;
  final String? text;
  final bool isTruncated;
}

class AgentWorkspaceAddResult {
  const AgentWorkspaceAddResult({
    required this.addedCount,
    required this.rejectedCount,
  });

  final int addedCount;
  final int rejectedCount;

  AgentWorkspaceAddResult copyWith({int? addedCount, int? rejectedCount}) {
    return AgentWorkspaceAddResult(
      addedCount: addedCount ?? this.addedCount,
      rejectedCount: rejectedCount ?? this.rejectedCount,
    );
  }
}

const Set<String> _dataExtensions = {
  'csv',
  'json',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'cfg',
  'conf',
  'properties',
  'env',
  'sql',
  'graphql',
  'gql',
  'proto',
  'rdf',
  'rss',
  'ics',
};

String _safeFileName(String value) {
  final normalized = value.trim().split(RegExp(r'[\\/]')).last.trim();
  if (normalized.isEmpty) return 'file';
  final cleaned = normalized.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
  return cleaned.isEmpty ? 'file' : cleaned;
}

String? _safeMimeType(String? value) {
  final trimmed = value?.trim().toLowerCase();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.contains(RegExp(r'[\r\n\t]'))) return null;
  return trimmed.length > 120 ? '${trimmed.substring(0, 117)}...' : trimmed;
}
