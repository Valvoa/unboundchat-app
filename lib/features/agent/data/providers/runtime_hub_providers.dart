// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io' show Directory;

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/built_in_prompts.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../services/agent/runtime/memory/memory_providers.dart';
import '../../../../services/agent/runtime/skills/skill_package_io.dart';
import '../../../../services/agent/runtime/tools/runtime_v2_executors.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../workspace/data/workspace_history.dart';
import '../../../workspace/data/workspace_providers.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../../domain/memory_store/legacy_archive_reader.dart';
import '../../domain/memory_store/memory_store.dart';
import '../../domain/runtime/learning_receipt.dart';
import '../../domain/skills/skill_model.dart';
import '../repositories/agent_memory_repository.dart';
import '../repositories/agent_memory_store_repository.dart';
import '../repositories/agent_skill_store_repository.dart';
import '../runtime/skill_url_fetcher.dart';
import 'agent_memory_provider.dart';
import 'agent_runtime_provider.dart';

// Data seams of the runtime v2 Assistant hub. Presentation reads
// these providers only; tests override them with fixtures.

/// The Hermes memory store (MEMORY and USER) the hub edits.
final runtimeHubMemoryRepositoryProvider = Provider<MemoryRepository>(
  (ref) => ref.watch(memoryRepositoryProvider),
);

/// Live MEMORY and USER entries.
final runtimeHubMemoryStateProvider =
    StreamProvider.autoDispose<MemoryStoreState>(
      (ref) => ref.watch(runtimeHubMemoryRepositoryProvider).watchState(),
    );

/// Where the storage migration archived pre-upgrade memories (PLAN §2a).
final runtimeHubMemoryArchivePath = WorkspacePath.parse(
  '/home/memory-archive.md',
);

const _archiveMaxBytes = 4 * 1024 * 1024;

/// Text of `/home/memory-archive.md`, or null when there is no archive.
///
/// Re-read whenever Home changes, so an edit in the Home browser shows up.
final runtimeHubMemoryArchiveProvider = StreamProvider.autoDispose<String?>((
  ref,
) {
  final files = ref.watch(workspaceFileStoreProvider.future);
  return Stream.fromFuture(files).asyncExpand((files) async* {
    const scope = WorkspaceScopeBinding();
    int? lastRevision;
    String? lastText;
    var first = true;
    await for (final entries in files.watch(
      scope,
      WorkspacePath.parse('/home'),
    )) {
      final entry = entries
          .where(
            (entry) =>
                entry.path.relative == runtimeHubMemoryArchivePath.relative,
          )
          .firstOrNull;
      if (entry == null) {
        if (first || lastText != null) yield null;
        lastRevision = null;
        lastText = null;
      } else if (first || entry.revision != lastRevision) {
        final bytes = await files.readBytes(
          scope,
          runtimeHubMemoryArchivePath,
          maxBytes: _archiveMaxBytes,
        );
        lastRevision = entry.revision;
        lastText = utf8.decode(bytes, allowMalformed: true);
        yield lastText;
      }
      first = false;
    }
  });
});

/// Deletes the legacy memories the storage migration archived (PLAN §2a):
/// their rows, so sync deletes them everywhere, and their text in
/// `/home/memory-archive.md`. The MEMORY and USER stores are never touched.
class RuntimeHubArchiveEraser {
  /// Creates the eraser.
  RuntimeHubArchiveEraser(this._memories, this._files);

  final AgentMemoryRepository _memories;
  final Future<WorkspaceFileStore> Function() _files;

  static const _home = WorkspaceScopeBinding();

  /// Deletes [fact]: the archived rows it was written from and its block in
  /// the archive. Returns how many rows went; a fact typed into the file by
  /// hand has none.
  Future<int> deleteFact(RuntimeArchivedFact fact) async {
    final rows = _rowsOf(fact, await _memories.listArchivedLegacyMemories());
    // Rows first: when the file write fails after them, the fact still shows
    // and a retry removes it. The other order could hide rows that stay
    // synced with no way left to reach them.
    final deleted = await _memories.deleteArchivedLegacyMemories(
      uuids: {for (final row in rows) row.memoryUuid},
    );
    final file = await _editArchive(
      (candidate) =>
          candidate == fact || rows.any((row) => _wrote(row, candidate)),
    );
    _logDeleted('one', deleted, file);
    return deleted;
  }

  /// Deletes every archived legacy memory and the archive file. Returns how
  /// many rows went.
  Future<int> deleteAll() async {
    final deleted = await _memories.deleteArchivedLegacyMemories();
    final files = await _files();
    final entry = await files.stat(_home, runtimeHubMemoryArchivePath);
    final String file;
    if (entry == null) {
      file = 'missing';
    } else {
      await _blankThenDelete(files, entry);
      file = 'deleted';
    }
    // Also reaches an archive deleted earlier by hand in Home.
    await _forgetHistory(files);
    _logDeleted('all', deleted, file);
    return deleted;
  }

  /// The archived rows [fact] was written from. The migration writes each
  /// row's title and creation time into the block, so they identify it; the
  /// summary only settles a tie.
  static List<AgentMemory> _rowsOf(
    RuntimeArchivedFact fact,
    List<AgentMemory> rows,
  ) {
    final created = fact.createdAt;
    if (created == null) return const [];
    final same = [
      for (final row in rows)
        if (row.title.trim() == fact.title &&
            row.createdAt.isAtSameMomentAs(created))
          row,
    ];
    if (same.length < 2) return same;
    final exact = [
      for (final row in same)
        if (row.summary.trim() == fact.summary) row,
    ];
    return exact.isEmpty ? same : exact;
  }

  /// Whether [fact] is a copy of [row]; a second archive pass can append one.
  static bool _wrote(AgentMemory row, RuntimeArchivedFact fact) =>
      fact.title == row.title.trim() &&
      fact.summary == row.summary.trim() &&
      (fact.createdAt?.isAtSameMomentAs(row.createdAt) ?? false);

  Future<String> _editArchive(bool Function(RuntimeArchivedFact) remove) async {
    final files = await _files();
    final entry = await files.stat(_home, runtimeHubMemoryArchivePath);
    if (entry == null) return 'missing';
    final source = utf8.decode(
      await files.readBytes(
        _home,
        runtimeHubMemoryArchivePath,
        maxBytes: _archiveMaxBytes,
      ),
    );
    final edited = removeRuntimeArchivedFacts(source, remove);
    final String outcome;
    if (identical(edited, source)) {
      outcome = 'unchanged';
    } else if (edited == null) {
      await _blankThenDelete(files, entry);
      outcome = 'deleted';
    } else {
      await files.writeText(
        _home,
        runtimeHubMemoryArchivePath,
        edited,
        actor: WorkspaceActor.user,
        expectedRevision: entry.revision,
        mimeType: 'text/markdown',
      );
      outcome = 'edited';
    }
    // Even when the current text no longer holds the fact, an older version
    // of the file may.
    await _forgetHistory(files);
    return outcome;
  }

  /// Drops every older version of the archive on this device. Sync removes
  /// the older copies in the cloud and on other devices, because the archive
  /// keeps no history ([workspaceKeepsNoHistory]).
  Future<void> _forgetHistory(WorkspaceFileStore files) async {
    if (files is! WorkspaceRevisionHistory) {
      throw StateError('workspace_history_unsupported');
    }
    await (files as WorkspaceRevisionHistory).forgetOlderRevisions(
      _home,
      runtimeHubMemoryArchivePath,
    );
  }

  /// A deleted file keeps its last text as the row's extracted text, which
  /// is also what sync uploads for the tombstone, so it is emptied first.
  Future<void> _blankThenDelete(
    WorkspaceFileStore files,
    WorkspaceEntry entry,
  ) async {
    await files.writeText(
      _home,
      runtimeHubMemoryArchivePath,
      '',
      actor: WorkspaceActor.user,
      expectedRevision: entry.revision,
      mimeType: 'text/markdown',
    );
    await files.delete(
      _home,
      runtimeHubMemoryArchivePath,
      actor: WorkspaceActor.user,
    );
  }

  void _logDeleted(String scope, int rows, String file) =>
      AppLogger.instance.event(
        LogEvents.agentRuntimeHubArchiveDeleteOk,
        fields: {
          'scope': LogValue.token(scope),
          'count': LogValue.count(rows),
          'file': LogValue.token(file),
        },
      );
}

/// Deletes archived legacy memories from the Memory tab.
final runtimeHubArchiveEraserProvider = Provider<RuntimeHubArchiveEraser>(
  (ref) => RuntimeHubArchiveEraser(
    ref.watch(agentMemoryRepositoryProvider),
    () => ref.read(workspaceFileStoreProvider.future),
  ),
);

/// Approves or discards memory changes a background review staged (D23).
abstract interface class RuntimeHubProposalSource {
  /// Proposals still waiting for the user, newest first.
  Stream<List<LearningReceipt>> watchPending();

  /// Applies [action] of [receipt].
  Future<void> approve(LearningReceipt receipt, LearningAction action);

  /// Drops [action] of [receipt] without applying it.
  Future<void> discard(LearningReceipt receipt, LearningAction action);
}

class _CoordinatorProposalSource implements RuntimeHubProposalSource {
  const _CoordinatorProposalSource(this.ref);
  final Ref ref;

  @override
  Stream<List<LearningReceipt>> watchPending() {
    final coordinator = ref.read(agentLearningCoordinatorProvider.future);
    return Stream.fromFuture(
      coordinator,
    ).asyncExpand((coordinator) => coordinator.watchPendingProposals());
  }

  @override
  Future<void> approve(LearningReceipt receipt, LearningAction action) async =>
      (await ref.read(
        agentLearningCoordinatorProvider.future,
      )).approveProposal(receipt, action);

  @override
  Future<void> discard(LearningReceipt receipt, LearningAction action) async =>
      (await ref.read(
        agentLearningCoordinatorProvider.future,
      )).undo(receipt, action);
}

/// The learning coordinator behind Memory → Pending.
final runtimeHubProposalSourceProvider = Provider<RuntimeHubProposalSource>(
  (ref) => _CoordinatorProposalSource(ref),
);

/// Staged memory proposals from every chat.
final runtimeHubPendingProposalsProvider =
    StreamProvider.autoDispose<List<LearningReceipt>>(
      (ref) => ref.watch(runtimeHubProposalSourceProvider).watchPending(),
    );

/// The skills repository shared with the runtime.
final runtimeHubSkillRepositoryProvider = FutureProvider<SkillRepository>(
  (ref) => ref.watch(runtimeV2SkillRepositoryProvider.future),
);

/// Every global skill, archived ones included. Read-only project skills
/// (`/project/.skills`) belong to the Projects screen and are left out.
final runtimeHubSkillsProvider = StreamProvider.autoDispose<List<SkillPackage>>(
  (ref) {
    final skills = ref.watch(runtimeHubSkillRepositoryProvider.future);
    return Stream.fromFuture(skills).asyncExpand((skills) async* {
      List<SkillPackage> global(List<SkillPackage> all) => [
        for (final skill in all)
          if (skill.category != 'project') skill,
      ];
      yield global(await skills.all(includeArchived: true));
      await for (final _ in skills.watchAll(includeArchived: true)) {
        yield global(await skills.all(includeArchived: true));
      }
    });
  },
);

/// Saved versions of one skill, newest first.
final runtimeHubSkillVersionsProvider = FutureProvider.autoDispose
    .family<List<SkillVersionInfo>, String>((ref, name) async {
      // Refresh after every skill change so a rollback lists its new version.
      ref.watch(runtimeHubSkillsProvider);
      final skills = await ref.watch(runtimeHubSkillRepositoryProvider.future);
      return skills.versions(name);
    });

/// One saved version of a skill.
final runtimeHubSkillVersionProvider = FutureProvider.autoDispose
    .family<SkillPackage?, (String, int)>((ref, key) async {
      final skills = await ref.watch(runtimeHubSkillRepositoryProvider.future);
      return skills.versionSnapshot(key.$1, key.$2);
    });

/// Reads and writes portable skill packages (agentskills.io layout).
class RuntimeHubSkillTransfer {
  /// Creates the transfer helper.
  RuntimeHubSkillTransfer({
    SkillPackageIo io = const SkillPackageIo(),
    SkillUrlFetcher? fetcher,
  }) : _io = io,
       _fetcher = fetcher ?? SkillUrlFetcher();

  final SkillPackageIo _io;
  final SkillUrlFetcher _fetcher;

  final Set<SkillImportCancellation> _imports = {};
  bool _disposed = false;

  /// A ZIP package, or a bare `SKILL.md`, parsed in an owned worker.
  Future<SkillPackage> parseBytes(Uint8List bytes) async {
    if (_disposed) throw const SkillImportCancelledException();
    final cancellation = SkillImportCancellation();
    _imports.add(cancellation);
    try {
      final package = await _io.importBytes(bytes, cancellation: cancellation);
      if (_disposed) throw const SkillImportCancelledException();
      return package;
    } finally {
      _imports.remove(cancellation);
    }
  }

  /// Stops active workers when the provider owning this transfer is disposed.
  void dispose() {
    _disposed = true;
    for (final cancellation in _imports) {
      cancellation.cancel();
    }
    _imports.clear();
  }

  /// A skill folder holding `SKILL.md` (desktop).
  Future<SkillPackage> parseFolder(String path) async {
    if (_disposed) throw const SkillImportCancelledException();
    final cancellation = SkillImportCancellation();
    _imports.add(cancellation);
    try {
      final package = await _io.importFolder(
        Directory(path),
        cancellation: cancellation,
      );
      if (_disposed) throw const SkillImportCancelledException();
      return package;
    } finally {
      _imports.remove(cancellation);
    }
  }

  /// Downloads and parses the package at [address]. Throws
  /// [SkillUrlFetchException] when the address or download is refused.
  Future<SkillPackage> fetch(String address) async =>
      parseBytes(await _fetcher.fetch(SkillUrlFetcher.parse(address)));

  /// A portable ZIP with `SKILL.md` at its root.
  Uint8List exportZip(SkillPackage package) => _io.exportZip(package);
}

/// Import and export of skill packages.
final runtimeHubSkillTransferProvider = Provider<RuntimeHubSkillTransfer>((
  ref,
) {
  final transfer = RuntimeHubSkillTransfer();
  ref.onDispose(transfer.dispose);
  return transfer;
});

/// How many workflow personas were retired into skills (hidden, D12/§1).
final runtimeHubRetiredPersonaCountProvider = StreamProvider.autoDispose<int>((
  ref,
) {
  final db = ref.watch(databaseProvider);
  final query = db.selectOnly(db.systemPrompts)
    ..addColumns([db.systemPrompts.id.count()])
    ..where(
      db.systemPrompts.isDeleted.equals(false) &
          db.systemPrompts.hiddenAt.isNotNull() &
          db.systemPrompts.builtInKey.isIn(retiredAgentPersonaKeys),
    );
  return query
      .map((row) => row.read(db.systemPrompts.id.count()) ?? 0)
      .watchSingle();
});
