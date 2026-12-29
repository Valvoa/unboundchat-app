// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../workspace/data/workspace_providers.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';

/// The agent identity document (Hermes' SOUL.md) as the settings editor sees
/// it.
class RuntimeSoulDocument {
  /// Creates a document snapshot.
  const RuntimeSoulDocument({required this.text, this.revision, this.fileUuid});

  /// No identity file: the agent uses its built-in identity.
  static const missing = RuntimeSoulDocument(text: '');

  /// The file text, exactly as stored.
  final String text;

  /// The workspace revision that was read, or null when there is no file.
  final int? revision;

  /// File lifetime selected with [revision], to reject delete/recreate races.
  final String? fileUuid;

  /// Whether a non-blank custom identity replaces the built-in one.
  ///
  /// Mirrors the runtime, which ignores a blank file (contract D12).
  bool get isCustom => text.trim().isNotEmpty;
}

/// Reads and writes `/home/SOUL.md`, the agent identity (contract D12).
abstract interface class RuntimeSoulStore {
  /// Reads the current identity document.
  Future<RuntimeSoulDocument> read();

  /// Saves [text] as the user's identity. A blank [text] removes the file so
  /// the built-in identity applies again.
  ///
  /// [expectedRevision] is the revision the editor started from; a newer
  /// revision written elsewhere makes the save fail instead of overwriting it.
  /// A null revision means the editor observed no file. [expectedFileUuid]
  /// additionally binds an existing revision to its selected file lifetime.
  Future<RuntimeSoulDocument> save(
    String text, {
    int? expectedRevision,
    String? expectedFileUuid,
  });

  /// Removes the custom identity.
  Future<void> clear();
}

/// [RuntimeSoulStore] over the shared Home workspace.
class WorkspaceRuntimeSoulStore implements RuntimeSoulStore {
  /// Creates a store that resolves the workspace lazily on each call.
  WorkspaceRuntimeSoulStore(this._files);

  final Future<WorkspaceFileStore> Function() _files;

  /// The identity file path the runtime reads.
  static final path = WorkspacePath.parse('/home/SOUL.md');
  static const _scope = WorkspaceScopeBinding();

  /// Largest identity file the editor loads (1 MiB).
  static const maxBytes = 1024 * 1024;

  @override
  Future<RuntimeSoulDocument> read() async {
    final files = await _files();
    if (files is! WorkspaceSnapshotReader) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    try {
      final snapshot = await (files as WorkspaceSnapshotReader)
          .readByteSnapshot(_scope, path, maxBytes: maxBytes);
      return RuntimeSoulDocument(
        text: utf8.decode(snapshot.bytes, allowMalformed: true),
        revision: snapshot.entry.revision,
        fileUuid: snapshot.entry.fileUuid,
      );
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound) {
        return RuntimeSoulDocument.missing;
      }
      rethrow;
    }
  }

  @override
  Future<RuntimeSoulDocument> save(
    String text, {
    int? expectedRevision,
    String? expectedFileUuid,
  }) async {
    validateRuntimeSoulText(text);
    final files = await _files();
    final expectation = expectedRevision == null
        ? const WorkspaceFileExpectation.absent()
        : WorkspaceFileExpectation.revision(
            expectedRevision,
            fileUuid: expectedFileUuid,
          );
    if (text.trim().isEmpty) {
      await files.delete(
        _scope,
        path,
        actor: WorkspaceActor.user,
        expectation: expectation,
      );
      return RuntimeSoulDocument.missing;
    }
    final entry = await files.writeText(
      _scope,
      path,
      text,
      actor: WorkspaceActor.user,
      expectation: expectation,
      mimeType: 'text/markdown',
    );
    return RuntimeSoulDocument(
      text: text,
      revision: entry.revision,
      fileUuid: entry.fileUuid,
    );
  }

  @override
  Future<void> clear() async {
    final files = await _files();
    final entry = await files.stat(_scope, path);
    await files.delete(
      _scope,
      path,
      actor: WorkspaceActor.user,
      expectation: entry == null
          ? const WorkspaceFileExpectation.absent()
          : WorkspaceFileExpectation.revision(
              entry.revision,
              fileUuid: entry.fileUuid,
            ),
    );
  }
}

/// The identity store used by Settings → Agent.
final runtimeSoulStoreProvider = Provider<RuntimeSoulStore>((ref) {
  return WorkspaceRuntimeSoulStore(
    () => ref.read(workspaceFileStoreProvider.future),
  );
});

/// The current identity document. Invalidate after a save or clear.
final runtimeSoulDocumentProvider =
    FutureProvider.autoDispose<RuntimeSoulDocument>((ref) {
      return ref.watch(runtimeSoulStoreProvider).read();
    });

/// Rejects identities that this editor could not reopen. Blank still means
/// built-in identity and does not publish bytes.
void validateRuntimeSoulText(String text) {
  if (text.trim().isNotEmpty &&
      utf8.encode(text).length > WorkspaceRuntimeSoulStore.maxBytes) {
    throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
  }
}
