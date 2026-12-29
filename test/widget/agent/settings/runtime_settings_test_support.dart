// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';

/// In-memory [RuntimeSoulStore] that records calls.
class FakeRuntimeSoulStore implements RuntimeSoulStore {
  FakeRuntimeSoulStore({this.text, this.revision = 1});

  /// Current file text, or null when there is no file.
  String? text;
  int revision;

  /// Set to make the next save fail with a revision conflict.
  bool conflictOnSave = false;

  /// Set to make [read] fail.
  bool failRead = false;

  final calls = <String>[];

  @override
  Future<RuntimeSoulDocument> read() async {
    calls.add('read');
    if (failRead) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final current = text;
    if (current == null) return RuntimeSoulDocument.missing;
    return RuntimeSoulDocument(text: current, revision: revision);
  }

  @override
  Future<RuntimeSoulDocument> save(
    String value, {
    int? expectedRevision,
    String? expectedFileUuid,
  }) async {
    calls.add('save:$expectedRevision');
    if (conflictOnSave) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: revision + 1,
      );
    }
    if (value.trim().isEmpty) {
      await clear();
      return RuntimeSoulDocument.missing;
    }
    text = value;
    revision += 1;
    return RuntimeSoulDocument(text: value, revision: revision);
  }

  @override
  Future<void> clear() async {
    calls.add('clear');
    text = null;
  }
}

/// Overrides the identity store with [store].
Override soulStore(FakeRuntimeSoulStore store) =>
    runtimeSoulStoreProvider.overrideWithValue(store);
