// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../workspace/data/drift_workspace_file_store.dart';
import '../../../agent/domain/skills/skill_md_codec.dart';
import '../../../agent/domain/skills/skill_model.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../workspace/data/workspace_providers.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../../../workspace/presentation/providers/workspace_browser_providers.dart';
import '../../data/repositories/project_repository.dart';

/// Characters of `AGENTS.md` the agent reads in full (Hermes
/// `CONTEXT_FILE_MAX_CHARS`, the runtime's `contextFileMaxChars`). Past this,
/// the runtime keeps the start and the end and cuts the middle.
const int runtimeProjectInstructionsCap = 20000;

/// The project mount root of [projectId].
WorkspaceLocation projectRoot(int projectId) => WorkspaceLocation.project(
  projectId,
  const WorkspacePath.root(WorkspaceMount.project),
);

/// Visible files per project (project skills excluded), live, for the
/// Projects list. One grouped query instead of one listing per row.
final projectFileCountsProvider = StreamProvider.autoDispose<Map<int, int>>((
  ref,
) {
  final db = ref.watch(databaseProvider);
  final files = db.workspaceFiles;
  final count = files.id.count();
  final query = db.selectOnly(files)
    ..addColumns([files.projectId, count])
    ..where(
      files.scope.equals('project') &
          files.isDeleted.equals(false) &
          files.path.like('.skills/%').not(),
    )
    ..groupBy([files.projectId]);
  return query.watch().map(
    (rows) => {
      for (final row in rows) ?row.read(files.projectId): row.read(count) ?? 0,
    },
  );
});

/// A project's instructions file, as the editor sees it.
class ProjectInstructionsDocument {
  /// Creates a snapshot.
  const ProjectInstructionsDocument({
    required this.text,
    this.revision,
    this.fileUuid,
  });

  /// No file yet.
  static const missing = ProjectInstructionsDocument(text: '');

  /// The file text, exactly as stored.
  final String text;

  /// The revision read, or null when there is no file.
  final int? revision;

  /// The captured file lifetime, distinct from a later recreation.
  final String? fileUuid;

  /// Whether the project has any instructions.
  bool get exists => text.trim().isNotEmpty;
}

/// Reads and writes `/project/AGENTS.md`, the instructions the agent loads
/// into every chat in the project (Hermes context-file semantics).
class ProjectInstructionsStore {
  /// Creates a store over a lazily resolved workspace.
  ProjectInstructionsStore(this._files);

  final Future<WorkspaceFileStore> Function() _files;

  /// The instructions file path inside a project mount.
  static final path = WorkspacePath.parse('/project/AGENTS.md');

  /// Every document accepted by the workspace writer must reopen in the editor.
  /// This storage bound is separate from the runtime's context character cap.
  static const maxBytes = DriftWorkspaceFileStore.maxFileBytes;

  /// Reads [projectId]'s instructions.
  Future<ProjectInstructionsDocument> read(int projectId) async {
    final files = await _files();
    final scope = WorkspaceScopeBinding(projectId: projectId);
    final entry = await files.stat(scope, path);
    if (entry == null) return ProjectInstructionsDocument.missing;
    final bytes = await files.readBytes(scope, path, maxBytes: maxBytes);
    final current = await files.stat(scope, path);
    if (current?.fileUuid != entry.fileUuid ||
        current?.revision != entry.revision ||
        current?.contentHash != entry.contentHash) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: current?.revision,
      );
    }
    return ProjectInstructionsDocument(
      text: utf8.decode(bytes, allowMalformed: true),
      revision: entry.revision,
      fileUuid: entry.fileUuid,
    );
  }

  /// Saves [text]; blank text removes the file. A save based on an older
  /// [expectedRevision] than the stored one fails instead of overwriting it.
  Future<ProjectInstructionsDocument> save(
    int projectId,
    String text, {
    int? expectedRevision,
    String? expectedFileUuid,
  }) async {
    final files = await _files();
    final scope = WorkspaceScopeBinding(projectId: projectId);
    final expectation = expectedRevision == null
        ? const WorkspaceFileExpectation.absent()
        : WorkspaceFileExpectation.revision(
            expectedRevision,
            fileUuid: expectedFileUuid,
          );
    if (text.trim().isEmpty) {
      await files.delete(
        scope,
        path,
        actor: WorkspaceActor.user,
        expectation: expectation,
      );
      return ProjectInstructionsDocument.missing;
    }
    final entry = await files.writeText(
      scope,
      path,
      text,
      actor: WorkspaceActor.user,
      expectedRevision: expectedRevision,
      expectation: expectation,
      mimeType: 'text/markdown',
    );
    return ProjectInstructionsDocument(
      text: text,
      revision: entry.revision,
      fileUuid: entry.fileUuid,
    );
  }
}

/// The project instructions store.
final projectInstructionsStoreProvider = Provider<ProjectInstructionsStore>((
  ref,
) {
  return ProjectInstructionsStore(
    () => ref.read(workspaceFileStoreProvider.future),
  );
});

/// A project's current instructions, refreshed whenever its files change
/// (the migration and other devices write it too).
final projectInstructionsProvider = StreamProvider.autoDispose
    .family<ProjectInstructionsDocument, int>((ref, projectId) async* {
      final store = ref.watch(projectInstructionsStoreProvider);
      final files = await ref.watch(workspaceFileStoreProvider.future);
      final scope = WorkspaceScopeBinding(projectId: projectId);
      const root = WorkspacePath.root(WorkspaceMount.project);
      final snapshots = files is WorkspaceFileSnapshots
          ? (files as WorkspaceFileSnapshots).watchFiles(
              scope,
              WorkspacePath.parse('/project/AGENTS.md'),
            )
          : files.watch(scope, root);
      await for (final _
          in snapshots
              .map(
                (entries) => entries
                    .where((entry) => entry.path.relative == 'AGENTS.md')
                    .toList(),
              )
              .distinct(sameWorkspaceEntries)) {
        yield await store.read(projectId);
      }
    });

/// One project skill under `/project/.skills/<name>/SKILL.md`.
class ProjectSkillSummary {
  /// Creates a summary.
  const ProjectSkillSummary({
    required this.name,
    required this.description,
    required this.path,
    required this.fileCount,
  });

  /// The skill name the agent calls it by.
  final String name;

  /// What the skill is for (its frontmatter description).
  final String description;

  /// The `SKILL.md` path, for preview.
  final WorkspacePath path;

  /// Files in the skill folder, `SKILL.md` included.
  final int fileCount;
}

/// The project's skills, read-only (they are edited as files or by the agent).
/// A folder whose `SKILL.md` does not parse is listed under its folder name
/// with an empty description, so the user can still find and fix it.
final projectSkillsProvider = StreamProvider.autoDispose
    .family<List<ProjectSkillSummary>, int>((ref, projectId) async* {
      final files = await ref.watch(workspaceFileStoreProvider.future);
      final scope = WorkspaceScopeBinding(projectId: projectId);
      final root = WorkspacePath.parse('/project/.skills');
      final snapshots = files is WorkspaceFileSnapshots
          ? (files as WorkspaceFileSnapshots).watchFiles(scope, root)
          : files
                .watch(scope, root)
                .asyncMap(
                  (_) => files.list(scope, root, recursive: true, limit: 5001),
                );
      await for (final entries in snapshots.distinct(sameWorkspaceEntries)) {
        if (entries.length >= 5001) {
          throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
        }
        final byName = <String, List<WorkspaceEntry>>{};
        for (final entry in entries) {
          if (entry.kind != WorkspaceEntryKind.file) continue;
          final segments = entry.path.relative.split('/');
          if (segments.length < 3) continue;
          byName.putIfAbsent(segments[1], () => []).add(entry);
        }
        final skills = <ProjectSkillSummary>[];
        for (final MapEntry(key: name, value: skillFiles) in byName.entries) {
          final skillMd = WorkspacePath.parse(
            '/project/.skills/$name/SKILL.md',
          );
          if (!skillFiles.any((entry) => entry.path == skillMd)) continue;
          var description = '';
          try {
            final source = utf8.decode(
              await files.readBytes(scope, skillMd, maxBytes: 1048576),
              allowMalformed: true,
            );
            description = SkillPackage.fromSkillMd(source).description;
            // log-hygiene: ignore an unparsable SKILL.md is shown in the list with no description, which is the visible outcome
          } on SkillMdException {
            description = '';
          }
          skills.add(
            ProjectSkillSummary(
              name: name,
              description: description,
              path: skillMd,
              fileCount: skillFiles.length,
            ),
          );
        }
        skills.sort((a, b) => a.name.compareTo(b.name));
        yield skills;
      }
    });

/// Chats in a project, most recent first.
final runtimeProjectChatsProvider = StreamProvider.autoDispose
    .family<List<Conversation>, int>((ref, projectId) {
      return ref
          .watch(conversationRepositoryProvider)
          .watchConversationsByProject(projectId, hideEmptyAgentChats: true);
    });

/// Chats that sit in a folder whose project is not the chat's project: the
/// Folders → Projects migration kept their project (contract Q11), so they no
/// longer appear with that folder.
List<Conversation> foldersNotFollowed(
  List<Conversation> conversations,
  List<Project> projects,
) {
  final projectByFolder = {
    for (final project in projects) ?project.legacyFolderId: project.id,
  };
  return conversations.where((conversation) {
    final folderId = conversation.folderId;
    final projectId = conversation.projectId;
    if (folderId == null || projectId == null) return false;
    final folderProject = projectByFolder[folderId];
    return folderProject != null && folderProject != projectId;
  }).toList();
}

/// Device-wide flag: the one-time Folders → Projects notice was dismissed.
const folderMergeNoticePreferenceKey =
    'runtime_projects_folder_notice_dismissed_v1';

/// Whether the user dismissed the one-time Folders → Projects notice.
class FolderMergeNoticeDismissed extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(folderMergeNoticePreferenceKey) ?? false;
  }

  /// Hides the notice for good on this device.
  Future<void> dismiss() async {
    state = const AsyncData(true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(folderMergeNoticePreferenceKey, true);
  }
}

/// See [FolderMergeNoticeDismissed].
final folderMergeNoticeDismissedProvider =
    AsyncNotifierProvider<FolderMergeNoticeDismissed, bool>(
      FolderMergeNoticeDismissed.new,
    );

/// Project operations the v2 Projects screens run as the user.
class RuntimeProjectActions {
  /// Creates the actions.
  RuntimeProjectActions(this._ref)
    : _db = _ref.watch(databaseProvider),
      _admission = _ref.watch(localDataWorkAdmissionBarrierProvider),
      _generation = _ref
          .watch(localDataWorkAdmissionBarrierProvider)
          .graphGeneration;

  final AppDatabase _db;
  final LocalDataWorkAdmissionBarrier _admission;
  final int _generation;

  final Ref _ref;

  ProjectRepository get _projects => _ref.read(projectRepositoryProvider);

  /// Creates a project.
  Future<Project> create({required String name, String? icon}) =>
      _projects.createProject(name: name, icon: icon);

  /// Renames a project and changes its icon.
  Future<Project?> update(int projectId, {String? name, String? icon}) =>
      _projects.updateProject(id: projectId, name: name, icon: icon);

  /// Puts a chat in [projectId], or takes it out with null.
  Future<void> moveChat(int conversationId, int? projectId) async {
    final conversations = _ref.read(conversationRepositoryProvider);
    _admission.requireGeneration(_db.localDataIdentity, _generation);
    final lease = _admission.acquire(_db.localDataIdentity);
    try {
      // The nested repository transactions (including their sync hints) share
      // this commit. A failed folder clear cannot leave a migrated association.
      await _db.transaction(() async {
        await conversations.updateProject(conversationId, projectId);
        await conversations.updateFolder(conversationId, null);
      });
    } finally {
      lease.release();
    }
    _ref.invalidate(conversationProvider(conversationId));
    if (projectId != null) await _projects.markOpened(projectId);
  }

  /// Deletes a project. Its chats stay and leave the project; its files,
  /// instructions and project skills are deleted.
  Future<int> countFilesForDeletion(int projectId) =>
      _projects.countFilesForDeletion(projectId);

  Future<bool> delete(int projectId, {int? expectedFileCount}) =>
      _projects.deleteProject(projectId, expectedFileCount: expectedFileCount);
}

/// See [RuntimeProjectActions].
final runtimeProjectActionsProvider = Provider<RuntimeProjectActions>(
  RuntimeProjectActions.new,
);
