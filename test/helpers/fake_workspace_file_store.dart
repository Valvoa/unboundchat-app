// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Rect;
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

class _Revision {
  _Revision(this.bytes, this.actor, this.at);
  final Uint8List bytes;
  final WorkspaceActor actor;
  final DateTime at;
}

class _File {
  _File(this.path, this.mimeType);
  WorkspacePath path;
  String mimeType;
  final revisions = <_Revision>[];
  final uuid = 'f${DateTime.now().microsecondsSinceEpoch}';
}

/// In-memory [WorkspaceFileStore] for widget tests: revisions, the hidden
/// folders, live [watch] and the same conflict rules as the Drift store.
class FakeWorkspaceFileStore
    implements WorkspaceFileStore, WorkspaceFolderPaging {
  FakeWorkspaceFileStore({DateTime? now})
    : _now = now ?? DateTime(2026, 9, 28, 10);

  final DateTime _now;
  final _files = <String, _File>{};
  final _changes = StreamController<void>.broadcast();

  /// Calls, for assertions: `write:/project/AGENTS.md`, `delete:/home/x`.
  final calls = <String>[];

  String _key(WorkspaceScopeBinding scope, WorkspacePath path) {
    final owner = switch (path.mount) {
      WorkspaceMount.chat => '${scope.conversationId}',
      WorkspaceMount.project => '${scope.projectId}',
      WorkspaceMount.home => '',
    };
    return '$owner|${path.display}';
  }

  bool _inScope(String key, WorkspaceScopeBinding scope, WorkspacePath dir) {
    final owner = key.substring(0, key.indexOf('|'));
    final expected = switch (dir.mount) {
      WorkspaceMount.chat => '${scope.conversationId}',
      WorkspaceMount.project => '${scope.projectId}',
      WorkspaceMount.home => '',
    };
    return owner == expected;
  }

  WorkspaceEntry _entry(_File file) => WorkspaceEntry(
    fileUuid: file.uuid,
    path: file.path,
    kind: WorkspaceEntryKind.file,
    mimeType: file.mimeType,
    sizeBytes: file.revisions.last.bytes.length,
    revision: file.revisions.length,
    updatedAt: file.revisions.last.at,
    lastWriter: file.revisions.last.actor,
  );

  /// Seeds a file as [actor] (one revision per call).
  void seed(
    WorkspaceScopeBinding scope,
    String path,
    String text, {
    String mimeType = 'text/plain',
    WorkspaceActor actor = WorkspaceActor.agent,
    DateTime? at,
  }) {
    final parsed = WorkspacePath.parse(path);
    final file = _files.putIfAbsent(
      _key(scope, parsed),
      () => _File(parsed, mimeType),
    );
    file.revisions.add(
      _Revision(Uint8List.fromList(utf8.encode(text)), actor, at ?? _now),
    );
    _changes.add(null);
  }

  bool _hidden(WorkspacePath path, WorkspacePath requested) {
    for (final root in const [
      '/chat/.tool_results',
      '/chat/.images',
      '/project/.skills',
    ]) {
      final dir = WorkspacePath.parse(root);
      if (path.isWithin(dir) && !requested.isWithin(dir)) return true;
    }
    return false;
  }

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final file = _files[_key(scope, path)];
    if (file != null) return _entry(file);
    final children = await list(scope, path, limit: 1);
    if (children.isEmpty) return null;
    return WorkspaceEntry(
      fileUuid: '',
      path: path,
      kind: WorkspaceEntryKind.directory,
      sizeBytes: 0,
      revision: 0,
      updatedAt: _now,
    );
  }

  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) async {
    final result = <WorkspaceEntry>[];
    final dirs = <String>{};
    final keys = _files.keys.toList()..sort();
    for (final key in keys) {
      final file = _files[key]!;
      if (!_inScope(key, scope, dir) ||
          !file.path.isWithin(dir) ||
          file.path == dir ||
          _hidden(file.path, dir)) {
        continue;
      }
      if (!recursive) {
        final rest = dir.relative.isEmpty
            ? file.path.relative
            : file.path.relative.substring(dir.relative.length + 1);
        final slash = rest.indexOf('/');
        if (slash >= 0) {
          final child = dir.child(rest.substring(0, slash));
          if (dirs.add(child.display)) {
            result.add(
              WorkspaceEntry(
                fileUuid: '',
                path: child,
                kind: WorkspaceEntryKind.directory,
                sizeBytes: 0,
                revision: 0,
                updatedAt: _now,
              ),
            );
          }
          continue;
        }
      }
      result.add(_entry(file));
      if (result.length >= limit) break;
    }
    return result;
  }

  @override
  Stream<void> watchFolderChanges(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  ) async* {
    yield null;
    yield* _changes.stream;
  }

  @override
  Future<WorkspaceFolderPage> listFolderPage(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    WorkspaceFolderCursor? after,
    int limit = 500,
  }) async {
    final all = sortWorkspaceEntries(await list(scope, dir, limit: 1000000));
    final remaining = after == null
        ? all
        : all.where((entry) {
            final kind = entry.kind == WorkspaceEntryKind.directory ? 0 : 1;
            final cursorKind = after.directory ? 0 : 1;
            if (kind != cursorKind) return kind > cursorKind;
            final compared = entry.path.name.toLowerCase().compareTo(
              after.name.toLowerCase(),
            );
            return compared > 0 ||
                compared == 0 && entry.path.relative.compareTo(after.path) > 0;
          }).toList();
    final entries = remaining.take(limit).toList();
    final last = entries.lastOrNull;
    return WorkspaceFolderPage(
      entries: entries,
      next: remaining.length > limit && last != null
          ? WorkspaceFolderCursor(
              directory: last.kind == WorkspaceEntryKind.directory,
              name: last.path.name,
              path: last.path.relative,
            )
          : null,
    );
  }

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    final file = _files[_key(scope, path)];
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return file.revisions.last.bytes;
  }

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async {
    final bytes = await readBytes(scope, path);
    final text = utf8.decode(bytes);
    final lines = text.split('\n');
    return WorkspaceTextPage(
      entry: (await stat(scope, path))!,
      text: text,
      startLine: 1,
      endLine: lines.length,
      totalLines: lines.length,
      truncated: false,
    );
  }

  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? mimeType,
  }) => writeBytes(
    scope,
    path,
    Uint8List.fromList(utf8.encode(content)),
    mimeType: mimeType ?? 'text/plain',
    actor: actor,
    expectedRevision: expectedRevision,
    expectation: expectation,
  );

  @override
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    void Function()? beforePublication,
  }) async {
    beforePublication?.call();
    calls.add('write:${path.display}');
    final key = _key(scope, path);
    final existing = _files[key];
    expectation.check(
      currentUuid: existing?.uuid,
      currentRevision: existing?.revisions.length,
    );
    if (expectedRevision != null &&
        existing != null &&
        existing.revisions.length != expectedRevision) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: existing.revisions.length,
      );
    }
    final file = _files.putIfAbsent(key, () => _File(path, mimeType));
    file.revisions.add(_Revision(bytes, actor, _now));
    _changes.add(null);
    return _entry(file);
  }

  @override
  Future<WorkspaceEntry> importFile(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String sourceAbsolutePath, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceImportMode mode = WorkspaceImportMode.copy,
    int? originRunId,
    bool uniquify = true,
  }) => throw UnimplementedError('importFile is not faked');

  @override
  Future<WorkspaceEntry> move(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  }) async {
    calls.add('move:${from.display}->${to.display}');
    final file = _files.remove(_key(scope, from));
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    if (_files.containsKey(_key(scope, to))) {
      _files[_key(scope, from)] = file;
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    file.path = to;
    _files[_key(scope, to)] = file;
    _changes.add(null);
    return _entry(file);
  }

  @override
  Future<WorkspaceEntry> copy(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  }) async {
    final source = await readBytes(scope, from);
    return writeBytes(
      scope,
      to,
      source,
      mimeType: _files[_key(scope, from)]!.mimeType,
      actor: actor,
    );
  }

  @override
  Future<bool> delete(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  }) async {
    calls.add('delete:${path.display}');
    final existing = _files[_key(scope, path)];
    expectation.check(
      currentUuid: existing?.uuid,
      currentRevision: existing?.revisions.length,
    );
    final removed = _files.remove(_key(scope, path)) != null;
    if (removed) _changes.add(null);
    return removed;
  }

  @override
  Future<List<WorkspaceRevision>> revisions(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final file = _files[_key(scope, path)];
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return [
      for (var i = 0; i < file.revisions.length; i++)
        WorkspaceRevision(
          revision: i + 1,
          sizeBytes: file.revisions[i].bytes.length,
          createdAt: file.revisions[i].at,
          actor: file.revisions[i].actor,
        ),
    ];
  }

  @override
  Future<Uint8List> readRevision(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    int revision,
  ) async => _files[_key(scope, path)]!.revisions[revision - 1].bytes;

  @override
  Future<List<WorkspaceSearchHit>> search(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query,
  ) async => const [];

  @override
  Stream<List<WorkspaceEntry>> watch(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  ) async* {
    yield await list(scope, dir);
    await for (final _ in _changes.stream) {
      yield await list(scope, dir);
    }
  }

  @override
  Future<String?> localPathFor(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => null;
}

/// A picker that returns [next] without any platform dialog.
class FakeProjectFilePicker extends FilePickerService {
  FakeProjectFilePicker();

  List<PickedAttachment> next = const [];

  @override
  Future<List<PickedAttachment>> pickProjectFiles({
    int maxSourceBytes = FilePickerService.maxProjectFileSize,
    bool allowMultiple = true,
    List<String>? rejectedFiles,
  }) async => next;
}

/// Records save/share requests instead of opening a platform sheet.
class FakeTransferPort implements AgentArtifactTransferPort {
  final exported = <String>[];

  @override
  Future<AgentArtifactTransferResult> saveOrShare({
    required Uint8List bytes,
    required String fileName,
    required String? mimeType,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    exported.add(fileName);
    return const AgentArtifactTransferResult(
      status: AgentArtifactTransferStatus.completed,
    );
  }
}

/// Overrides that route every workspace screen to [store].
List<Override> workspaceOverrides(
  FakeWorkspaceFileStore store, {
  FakeProjectFilePicker? picker,
  FakeTransferPort? transfer,
}) => [
  workspaceFileStoreProvider.overrideWith((ref) async => store),
  workspaceFileActionsProvider.overrideWithValue(
    WorkspaceFileActions(
      store: () async => store,
      picker: picker ?? FakeProjectFilePicker(),
      transfer: transfer ?? FakeTransferPort(),
    ),
  ),
];
