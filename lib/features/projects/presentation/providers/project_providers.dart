// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../data/repositories/project_repository.dart';
import 'runtime_project_providers.dart';

final projectsProvider = StreamProvider.autoDispose<List<Project>>((ref) {
  return ref.watch(projectRepositoryProvider).watchProjects();
});

final projectByIdProvider = StreamProvider.autoDispose.family<Project?, int>((
  ref,
  projectId,
) {
  return ref.watch(projectRepositoryProvider).watchProject(projectId);
});

final projectConversationCountProvider = StreamProvider.autoDispose
    .family<int, int>((ref, projectId) {
      final chats = ref.watch(runtimeProjectChatsProvider(projectId).future);
      return chats.asStream().map((rows) => rows.length);
    });

final projectFileCountProvider = StreamProvider.autoDispose.family<int, int>((
  ref,
  projectId,
) {
  return ref.watch(projectRepositoryProvider).watchFileCount(projectId);
});

final projectFileEntriesProvider = StreamProvider.autoDispose
    .family<List<ProjectFileEntry>, int>((ref, projectId) {
      final repository = ref.watch(projectRepositoryProvider);
      return repository
          .watchFiles(projectId)
          .map(
            (files) => files
                .map(
                  (file) => ProjectFileEntry.fromFile(
                    file,
                    extractionStatus: repository.extractionStatusFor(file),
                  ),
                )
                .toList(growable: false),
          );
    });

final projectControllerProvider =
    AsyncNotifierProvider<ProjectController, void>(ProjectController.new);

final projectFilesControllerProvider = Provider<ProjectFilesActions>((ref) {
  return ProjectFilesController(
    repository: ref.watch(projectRepositoryProvider),
    filePickerService: ref.watch(filePickerServiceProvider),
  );
});

class ProjectController extends AsyncNotifier<void> {
  late ProjectRepository _repository;

  @override
  void build() {
    _repository = ref.watch(projectRepositoryProvider);
  }

  Future<Project?> createProject({
    required String name,
    String? description,
    String? icon,
  }) async {
    state = const AsyncValue.loading();
    try {
      final project = await _repository.createProject(
        name: name,
        description: description,
        icon: icon,
      );
      state = const AsyncValue.data(null);
      ref.invalidate(projectsProvider);
      return project;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  Future<Project?> updateProject({
    required int id,
    String? name,
    String? description,
    String? icon,
  }) async {
    state = const AsyncValue.loading();
    try {
      final project = await _repository.updateProject(
        id: id,
        name: name,
        description: description,
        icon: icon,
      );
      state = const AsyncValue.data(null);
      ref.invalidate(projectsProvider);
      ref.invalidate(projectByIdProvider(id));
      return project;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  Future<bool> deleteProject(int id) async {
    state = const AsyncValue.loading();
    try {
      final deleted = await _repository.deleteProject(id);
      state = const AsyncValue.data(null);
      ref.invalidate(projectsProvider);
      ref.invalidate(projectByIdProvider(id));
      return deleted;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return false;
    }
  }
}

abstract class ProjectFilesActions {
  Future<ProjectFileAddResult> pickAndAddFiles({required Project project});

  Future<ProjectFileAddResult> addPickedAttachments({
    required Project project,
    required List<PickedAttachment> attachments,
  });

  Future<ProjectFilePreview?> preview({
    required int projectId,
    required int fileId,
    int maxChars = ProjectFilesController.previewMaxChars,
  });

  Future<bool> tombstone({required int projectId, required int fileId});

  Future<bool> restore({required int projectId, required int fileId});

  Future<ProjectFile?> projectFile({
    required int projectId,
    required int fileId,
  });
}

class ProjectFilesController implements ProjectFilesActions {
  const ProjectFilesController({
    required ProjectRepository repository,
    required FilePickerService filePickerService,
  }) : _repository = repository,
       _filePickerService = filePickerService;

  static const int previewMaxChars = 4000;

  final ProjectRepository _repository;
  final FilePickerService _filePickerService;

  @override
  Future<ProjectFileAddResult> pickAndAddFiles({
    required Project project,
  }) async {
    final rejected = <String>[];
    final attachments = await _filePickerService.pickProjectFiles(
      allowMultiple: true,
      rejectedFiles: rejected,
    );
    final result = await addPickedAttachments(
      project: project,
      attachments: attachments,
    );
    return result.copyWith(
      rejectedCount: result.rejectedCount + rejected.length,
    );
  }

  @override
  Future<ProjectFileAddResult> addPickedAttachments({
    required Project project,
    required List<PickedAttachment> attachments,
  }) async {
    var added = 0;
    var rejected = 0;
    for (final attachment in attachments) {
      if (attachment.size > ProjectRepository.maxProjectFileSize) {
        rejected += 1;
        continue;
      }
      await _repository.addFileFromPath(
        project: project,
        sourcePath: attachment.path,
        fileName: attachment.name,
        mimeType: attachment.mimeType,
      );
      added += 1;
    }
    return ProjectFileAddResult(addedCount: added, rejectedCount: rejected);
  }

  @override
  Future<ProjectFilePreview?> preview({
    required int projectId,
    required int fileId,
    int maxChars = previewMaxChars,
  }) async {
    final file = await _repository.getFile(
      projectId: projectId,
      fileId: fileId,
    );
    if (file == null) return null;
    final status = _repository.extractionStatusFor(file);
    final text = await _repository.readProjectFileText(
      projectId: projectId,
      fileId: fileId,
      maxChars: maxChars,
    );
    if (text == null || text.trim().isEmpty) {
      return ProjectFilePreview(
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
    return ProjectFilePreview(
      fileName: _safeFileName(file.fileName),
      status: status,
      text: clipped,
      isTruncated: sanitized.length > clipped.length,
    );
  }

  @override
  Future<bool> tombstone({required int projectId, required int fileId}) {
    return _repository.tombstoneFile(projectId: projectId, fileId: fileId);
  }

  @override
  Future<bool> restore({required int projectId, required int fileId}) {
    return _repository.restoreFile(projectId: projectId, fileId: fileId);
  }

  @override
  Future<ProjectFile?> projectFile({
    required int projectId,
    required int fileId,
  }) {
    return _repository.getFile(projectId: projectId, fileId: fileId);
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
}

class ProjectFileEntry {
  const ProjectFileEntry({
    required this.id,
    required this.fileName,
    required this.kind,
    required this.mimeType,
    required this.fileSize,
    required this.currentRevision,
    required this.updatedAt,
    required this.extractionStatus,
    required this.hasPreview,
  });

  factory ProjectFileEntry.fromFile(
    ProjectFile file, {
    required ProjectFileExtractionStatus extractionStatus,
  }) {
    final extractedText = file.extractedText;
    return ProjectFileEntry(
      id: file.id,
      fileName: _safeFileName(file.fileName),
      kind: file.kind,
      mimeType: _safeMimeType(file.mimeType),
      fileSize: file.fileSize,
      currentRevision: file.currentRevision,
      updatedAt: file.updatedAt,
      extractionStatus: extractionStatus,
      hasPreview: extractedText != null && extractedText.trim().isNotEmpty,
    );
  }

  final int id;
  final String fileName;
  final ProjectFileKind kind;
  final String? mimeType;
  final int fileSize;
  final int currentRevision;
  final DateTime updatedAt;
  final ProjectFileExtractionStatus extractionStatus;
  final bool hasPreview;
}

class ProjectFilePreview {
  const ProjectFilePreview({
    required this.fileName,
    required this.status,
    required this.text,
    required this.isTruncated,
  });

  final String fileName;
  final ProjectFileExtractionStatus status;
  final String? text;
  final bool isTruncated;
}

class ProjectFileAddResult {
  const ProjectFileAddResult({
    required this.addedCount,
    required this.rejectedCount,
  });

  final int addedCount;
  final int rejectedCount;

  ProjectFileAddResult copyWith({int? addedCount, int? rejectedCount}) {
    return ProjectFileAddResult(
      addedCount: addedCount ?? this.addedCount,
      rejectedCount: rejectedCount ?? this.rejectedCount,
    );
  }
}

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

String fileExtensionLabel(String fileName) {
  final ext = p.extension(fileName).replaceFirst('.', '').toUpperCase();
  return ext.isEmpty ? 'FILE' : ext;
}
