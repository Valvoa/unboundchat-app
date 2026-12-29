// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';

import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mime/mime.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../agent/data/providers/agent_artifacts_provider.dart';
import '../../data/workspace_providers.dart';
import '../../domain/workspace_file_store.dart';
import '../../domain/workspace_path.dart';

/// One folder of one mount, as a value: [WorkspaceScopeBinding] has no value
/// equality, so it cannot key a provider family by itself.
class WorkspaceLocation {
  /// A folder in the global Home mount.
  const WorkspaceLocation.home(this.path)
    : projectId = null,
      conversationId = null;

  /// A folder in [projectId]'s project mount.
  const WorkspaceLocation.project(this.projectId, this.path)
    : conversationId = null;

  /// A file in this conversation's chat mount.
  const WorkspaceLocation.chat(
    this.conversationId,
    this.path, {
    this.projectId,
  });

  /// The conversation whose private chat mount this location may read.
  final int? conversationId;

  /// The project whose mount [path] is in, or null for Home.
  final int? projectId;

  /// The folder or file.
  final WorkspacePath path;

  /// The store binding for this location.
  WorkspaceScopeBinding get scope => WorkspaceScopeBinding(
    conversationId: conversationId,
    projectId: projectId,
  );

  /// The same mount at [other].
  WorkspaceLocation at(WorkspacePath other) =>
      WorkspaceLocation._(conversationId, projectId, other);

  const WorkspaceLocation._(this.conversationId, this.projectId, this.path);

  @override
  bool operator ==(Object other) =>
      other is WorkspaceLocation &&
      other.conversationId == conversationId &&
      other.projectId == projectId &&
      other.path == path;

  @override
  int get hashCode => Object.hash(conversationId, projectId, path);
}

/// Folders first, then files, each by name (case-insensitive).
List<WorkspaceEntry> sortWorkspaceEntries(Iterable<WorkspaceEntry> entries) {
  final sorted = [...entries];
  sorted.sort(compareWorkspaceFolderEntries);
  return sorted;
}

/// Visible folder window and a continuation from its last bounded query.
final class WorkspaceFolderListing {
  const WorkspaceFolderListing({
    required this.entries,
    this.next,
    this.loadingMore = false,
  });
  final List<WorkspaceEntry> entries;
  final WorkspaceFolderCursor? next;
  final bool loadingMore;
  bool get hasMore => next != null;
}

/// Owns one live folder window, retaining rows while the next page loads.
final class WorkspaceFolderController
    extends AsyncNotifier<WorkspaceFolderListing> {
  WorkspaceFolderController(this.location);
  final WorkspaceLocation location;
  WorkspaceFileStore? _store;
  StreamSubscription<void>? _changes;
  bool _busy = false;
  bool _dirty = false;
  int _pages = 1;
  int _generation = 0;

  @override
  Future<WorkspaceFolderListing> build() async {
    final generation = ++_generation;
    final store = await ref.watch(workspaceFileStoreProvider.future);
    if (!ref.mounted || generation != _generation) {
      return const WorkspaceFolderListing(entries: []);
    }
    _store = store;
    ref.onDispose(() {
      ++_generation;
      unawaited(_changes?.cancel());
    });
    final changes = store is WorkspaceFolderPaging
        ? (store as WorkspaceFolderPaging).watchFolderChanges(
            location.scope,
            location.path,
          )
        : store.watch(location.scope, location.path).map((_) {});
    // The initial stream emission also closes the read/subscribe race.
    _changes = changes.listen(
      (_) {
        if (_busy) {
          _dirty = true;
          return;
        }
        unawaited(_refresh(generation));
      },
      onError: (Object error, StackTrace stack) {
        _failure(error);
        if (ref.mounted && generation == _generation) {
          state = AsyncError(error, stack);
        }
      },
    );
    _busy = true;
    try {
      return await _readWindow(store);
    } catch (error) {
      _failure(error);
      rethrow;
    } finally {
      _busy = false;
      if (_dirty && ref.mounted && generation == _generation) {
        _dirty = false;
        scheduleMicrotask(() => _refresh(generation));
      }
    }
  }

  void _failure(Object error) => AppLogger.instance.event(
    LogEvents.agentRuntimeWorkspaceBrowseDegraded,
    fields: {
      'name': LogValue.token('workspace_folder_page'),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
    },
  );

  void _pageActivity(
    String name, {
    bool started = false,
    int count = 0,
    Duration elapsed = Duration.zero,
  }) => AppLogger.instance.event(
    started
        ? LogEvents.agentCapabilityExecutionStarted
        : LogEvents.agentCapabilityExecutionOk,
    fields: {
      'name': LogValue.token(name),
      'count': LogValue.count(count),
      'elapsedMs': LogValue.elapsed(elapsed),
    },
  );

  Future<WorkspaceFolderListing> _readWindow(WorkspaceFileStore store) async {
    final watch = Stopwatch()..start();
    _pageActivity('workspace_folder_load', started: true);
    if (store is! WorkspaceFolderPaging) {
      final entries = await store.list(
        location.scope,
        location.path,
        limit: 501,
      );
      if (entries.length > 500) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      _pageActivity(
        'workspace_folder_load',
        count: entries.length,
        elapsed: watch.elapsed,
      );
      return WorkspaceFolderListing(entries: sortWorkspaceEntries(entries));
    }
    final entries = <WorkspaceEntry>[];
    WorkspaceFolderCursor? cursor;
    for (var page = 0; page < _pages; page++) {
      final result = await (store as WorkspaceFolderPaging).listFolderPage(
        location.scope,
        location.path,
        after: cursor,
      );
      entries.addAll(result.entries);
      cursor = result.next;
      if (cursor == null) break;
    }
    _pageActivity(
      'workspace_folder_load',
      count: entries.length,
      elapsed: watch.elapsed,
    );
    return WorkspaceFolderListing(
      entries: List.unmodifiable(entries),
      next: cursor,
    );
  }

  Future<void> _refresh(int generation) async {
    if (!ref.mounted || generation != _generation || _busy) return;
    _busy = true;
    try {
      final listing = await _readWindow(_store!);
      if (ref.mounted && generation == _generation) state = AsyncData(listing);
      // log-hygiene: ignore _failure owns the structured browse error event.
    } catch (error, stack) {
      _failure(error);
      if (ref.mounted && generation == _generation) {
        state = AsyncError(error, stack);
      }
    } finally {
      _busy = false;
      if (_dirty && ref.mounted && generation == _generation) {
        _dirty = false;
        unawaited(_refresh(generation));
      }
    }
  }

  /// Fetch only the next 500 and append, retaining the live scroll window.
  Future<void> showMore() async {
    final previous = state.value;
    final store = _store;
    if (_busy || previous?.next == null || store is! WorkspaceFolderPaging) {
      return;
    }
    final generation = _generation;
    _busy = true;
    final watch = Stopwatch()..start();
    _pageActivity('workspace_folder_more', started: true);
    state = AsyncData(
      WorkspaceFolderListing(
        entries: previous!.entries,
        next: previous.next,
        loadingMore: true,
      ),
    );
    try {
      final page = await (store as WorkspaceFolderPaging).listFolderPage(
        location.scope,
        location.path,
        after: previous.next,
      );
      if (!ref.mounted || generation != _generation) return;
      _pages++;
      _pageActivity(
        'workspace_folder_more',
        count: page.entries.length,
        elapsed: watch.elapsed,
      );
      state = AsyncData(
        WorkspaceFolderListing(
          entries: List.unmodifiable([...previous.entries, ...page.entries]),
          next: page.next,
        ),
      );
    } catch (error) {
      _failure(error);
      if (ref.mounted && generation == _generation) state = AsyncData(previous);
      rethrow;
    } finally {
      _busy = false;
      if (_dirty && ref.mounted && generation == _generation) {
        _dirty = false;
        unawaited(_refresh(generation));
      }
    }
  }
}

/// Live bounded folder pages, independent of the recursive tree budget.
final workspaceFolderProvider = AsyncNotifierProvider.autoDispose
    .family<
      WorkspaceFolderController,
      WorkspaceFolderListing,
      WorkspaceLocation
    >(WorkspaceFolderController.new);

/// A bounded tree with an explicit first omitted path, rather than a silent cap.
final class WorkspaceTreeListing extends ListBase<WorkspaceEntry> {
  WorkspaceTreeListing(List<WorkspaceEntry> entries)
    : _entries = List.unmodifiable(entries.take(5000)),
      firstHidden = entries.length > 5000 ? entries[5000].path : null {
    if (truncated) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeWorkspaceBrowseDegraded,
        fields: {
          'name': LogValue.token('workspace_tree_budget'),
          'count': LogValue.count(5000),
          'errorRuntimeType': LogValue.errorType(
            const WorkspaceException(AppErrorCode.workspaceTooLarge),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.workspaceTooLarge),
        },
      );
    }
  }
  final List<WorkspaceEntry> _entries;
  final WorkspacePath? firstHidden;
  bool get truncated => firstHidden != null;
  @override
  int get length => _entries.length;
  @override
  set length(int value) => throw UnsupportedError('Immutable tree');
  @override
  WorkspaceEntry operator [](int index) => _entries[index];
  @override
  void operator []=(int index, WorkspaceEntry value) =>
      throw UnsupportedError('Immutable tree');
}

/// Counts and move destinations retain the 5000-node budget plus one sentinel.
final workspaceTreeProvider = StreamProvider.autoDispose
    .family<WorkspaceTreeListing, WorkspaceLocation>((ref, location) async* {
      final store = await ref.watch(workspaceFileStoreProvider.future);
      if (store case final WorkspaceFileSnapshots snapshots) {
        yield* snapshots
            .watchFiles(location.scope, location.path, limit: 5001)
            .map(WorkspaceTreeListing.new);
        return;
      }
      await for (final _ in store.watch(location.scope, location.path)) {
        yield WorkspaceTreeListing(
          await store.list(
            location.scope,
            location.path,
            recursive: true,
            limit: 5001,
          ),
        );
      }
    });

/// Revision history of one file, oldest first.
final workspaceRevisionsProvider = FutureProvider.autoDispose
    .family<List<WorkspaceRevision>, WorkspaceLocation>((ref, location) async {
      final store = await ref.watch(workspaceFileStoreProvider.future);
      return store.revisions(location.scope, location.path);
    });

/// How an upload went: files added, and files refused (too large, or a name
/// the workspace cannot hold).
class WorkspaceUploadResult {
  /// Creates a result.
  const WorkspaceUploadResult({required this.added, required this.rejected});

  /// Files stored.
  final int added;

  /// Files refused.
  final int rejected;
}

/// File operations the browsers run as the user.
class WorkspaceFileActions {
  /// Creates the actions over a lazily resolved store.
  WorkspaceFileActions({
    required Future<WorkspaceFileStore> Function() store,
    required FilePickerService picker,
    required AgentArtifactTransferPort transfer,
  }) : _store = store,
       _picker = picker,
       _transfer = transfer;

  final Future<WorkspaceFileStore> Function() _store;
  final FilePickerService _picker;
  final AgentArtifactTransferPort _transfer;

  /// Largest file the workspace keeps (the store's own limit).
  static const maxFileBytes = 26214400;

  /// Picks files and copies them into [folder]. A name already taken gets a
  /// numbered copy rather than overwriting.
  Future<WorkspaceUploadResult> upload(WorkspaceLocation folder) async {
    final refused = <String>[];
    final picked = await _picker.pickProjectFiles(rejectedFiles: refused);
    final store = await _store();
    var added = 0;
    var rejected = refused.length;
    for (final file in picked) {
      final target = childPath(folder.path, file.name);
      if (target == null || file.size > maxFileBytes) {
        rejected++;
        continue;
      }
      await store.importFile(
        folder.scope,
        target,
        file.path,
        mimeType: file.mimeType,
        actor: WorkspaceActor.user,
      );
      added++;
    }
    return WorkspaceUploadResult(added: added, rejected: rejected);
  }

  /// Renames the file at [file] within its folder.
  Future<WorkspaceEntry> rename(WorkspaceLocation file, String newName) async {
    final target = childPath(file.path.parent!, newName);
    if (target == null) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final store = await _store();
    return store.move(
      file.scope,
      file.path,
      target,
      actor: WorkspaceActor.user,
    );
  }

  /// Moves the file at [file] into [folder], keeping its name.
  Future<WorkspaceEntry> move(
    WorkspaceLocation file,
    WorkspacePath folder,
  ) async {
    final store = await _store();
    return store.move(
      file.scope,
      file.path,
      folder.child(file.path.name),
      actor: WorkspaceActor.user,
    );
  }

  /// Authoritative visible descendant count for the destructive confirmation.
  Future<int> countDescendants(WorkspaceLocation folder) async {
    final store = await _store();
    if (store case final WorkspaceTreeOperations tree) {
      return tree.countDescendants(folder.scope, folder.path);
    }
    final entries = await store.list(
      folder.scope,
      folder.path,
      recursive: true,
      limit: 5001,
    );
    if (entries.length >= 5001) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return entries
        .where((entry) => entry.kind == WorkspaceEntryKind.file)
        .length;
  }

  /// Deletes the authorized folder snapshot atomically when supported.
  /// Compatibility stores refuse a saturated listing instead of claiming completion.
  Future<int> delete(
    WorkspaceLocation entry, {
    required bool folder,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedCount,
  }) async {
    final store = await _store();
    if (!folder) {
      return await store.delete(
            entry.scope,
            entry.path,
            actor: WorkspaceActor.user,
            expectation: expectation,
          )
          ? 1
          : 0;
    }
    if (store case final WorkspaceTreeOperations tree) {
      return tree.deleteDescendants(
        entry.scope,
        entry.path,
        actor: WorkspaceActor.user,
        expectedCount: expectedCount,
      );
    }
    final files = await store.list(
      entry.scope,
      entry.path,
      recursive: true,
      limit: 5001,
    );
    if (files.length >= 5001) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    if (expectedCount != null && files.length != expectedCount) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    var deleted = 0;
    for (final file in files) {
      if (file.kind != WorkspaceEntryKind.file) continue;
      if (await store.delete(
        entry.scope,
        file.path,
        actor: WorkspaceActor.user,
        expectation: WorkspaceFileExpectation.revision(
          file.revision,
          fileUuid: file.fileUuid,
        ),
      )) {
        deleted++;
      }
    }
    // Recheck the compatibility store; concurrent additions are an explicit refusal.
    if ((await store.list(
      entry.scope,
      entry.path,
      recursive: true,
      limit: 1,
    )).isNotEmpty) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    return deleted;
  }

  /// The current bytes of a file, for its preview.
  Future<Uint8List> read(WorkspaceLocation file) async {
    final store = await _store();
    return store.readBytes(file.scope, file.path, maxBytes: maxFileBytes);
  }

  /// The bytes of one past revision.
  Future<Uint8List> readRevision(WorkspaceLocation file, int revision) async {
    final store = await _store();
    return store.readRevision(file.scope, file.path, revision);
  }

  /// Writes [revision]'s bytes as a new current revision. Refuses when the
  /// file changed since [currentRevision] was read.
  Future<WorkspaceEntry> restore(
    WorkspaceLocation file, {
    required int revision,
    required int currentRevision,
    required String? mimeType,
  }) async {
    final store = await _store();
    final bytes = await store.readRevision(file.scope, file.path, revision);
    return store.writeBytes(
      file.scope,
      file.path,
      bytes,
      mimeType:
          mimeType ??
          lookupMimeType(file.path.name) ??
          'application/octet-stream',
      actor: WorkspaceActor.user,
      expectedRevision: currentRevision,
    );
  }

  /// Saves (desktop) or shares (phone) a copy of the file.
  Future<AgentArtifactTransferResult> export(
    WorkspaceLocation file, {
    required String? mimeType,
    required String dialogTitle,
    Uint8List? bytes,
  }) async {
    final data = bytes ?? await read(file);
    return _transfer.saveOrShare(
      bytes: data,
      fileName: file.path.name,
      mimeType: mimeType ?? lookupMimeType(file.path.name),
      dialogTitle: dialogTitle,
    );
  }

  /// [name] as a direct child of [folder], or null when it is not a valid
  /// single file name.
  static WorkspacePath? childPath(WorkspacePath folder, String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.contains('/') || trimmed.contains('\\')) {
      return null;
    }
    final parsed = WorkspacePath.tryParse(trimmed, defaultMount: folder.mount);
    if (parsed == null || parsed.relative != trimmed) return null;
    return WorkspacePath.tryParse(
      folder.relative.isEmpty
          ? '/${folder.mount.name}/$trimmed'
          : '${folder.display}/$trimmed',
    );
  }
}

/// The browsers' file actions.
final workspaceFileActionsProvider = Provider<WorkspaceFileActions>((ref) {
  return WorkspaceFileActions(
    store: () => ref.read(workspaceFileStoreProvider.future),
    picker: ref.watch(filePickerServiceProvider),
    transfer: ref.watch(agentArtifactTransferPortProvider),
  );
});
