// SPDX-License-Identifier: MIT
part of 'private_file_store_impl.dart';

extension _WorkspaceSnapshotReader on ManifestPrivateFileStore {
  Future<PrivateWorkspaceByteSnapshot> _readWorkspaceSnapshot(
    PrivateWorkspaceReadSelection selection,
    int maximumBytes,
    void Function()? check,
  ) async {
    void admission() {
      _owner.requirePublicationAdmission();
      check?.call();
    }

    Future<T> step<T>(Future<T> Function() action) async {
      admission();
      final value = await action();
      admission();
      return value;
    }

    admission();
    if (maximumBytes < 0 || maximumBytes > 25 * 1024 * 1024) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    final captured = await step(
      () => _manifest.captureWorkspaceRead(selection, check),
    );
    if (captured.metadata.sizeBytes > maximumBytes) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    final root = await step(_rootPath);
    final read = _PrivateDescriptorRead(
      this,
      root,
      captured.target,
      workspaceCapture: captured,
      checkCurrent: check,
    );
    final builder = BytesBuilder(copy: false);
    late Uint8List bytes;
    try {
      await step(read.prepare);
      await for (final chunk in read.read()) {
        admission();
        if (chunk.length > maximumBytes - builder.length) {
          throw const PrivateFileException(
            AppErrorCode.privateFileReadTooLarge,
          );
        }
        builder.add(chunk);
      }
      admission();
      bytes = builder.takeBytes();
      if (bytes.length != captured.metadata.sizeBytes ||
          crypto.sha256.convert(bytes).toString() !=
              captured.metadata.contentHash) {
        throw const PrivateFileException(
          AppErrorCode.privateFileAuthenticationFailed,
        );
      }
    } finally {
      // Cleanup retains actual ownership after admission is fenced; close error
      // prevents an ordinary byte result even after successful replay.
      await read.close();
      builder.clear();
    }
    admission();
    return PrivateWorkspaceByteSnapshot(captured.metadata, bytes);
  }
}

/// Constructor-private reference capability; a caller cannot mint an owner.
final class _BoundWorkspaceSnapshotReader
    implements PrivateWorkspaceSnapshotReader {
  _BoundWorkspaceSnapshotReader._(
    this._store,
    this._database,
    this._storage,
    this._generation,
  );
  final ManifestPrivateFileStore _store;
  final Object _database;
  final Object _storage;
  final int _generation;

  @override
  Future<PrivateWorkspaceByteSnapshot> readSnapshot(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    int maximumBytes = 25 * 1024 * 1024,
    void Function()? checkCurrent,
  }) async {
    void current() {
      if (!identical(database, _database)) {
        throw const PrivateFileException(
          AppErrorCode.privateFileBindingInvalid,
        );
      }
      _store._manifest.requireWorkspaceReaderBinding(
        _database,
        _storage,
        _generation,
      );
      checkCurrent?.call();
    }

    current();
    return _store.readWorkspaceSnapshot(
      selection,
      maximumBytes: maximumBytes,
      checkCurrent: current,
    );
  }
}

/// The same original graph mints mutation and read capabilities. No feature
/// callback can claim that a row was written or that native work retired.
final class _BoundWorkspaceBackend extends _BoundWorkspaceSnapshotReader
    implements PrivateWorkspaceBackend {
  _BoundWorkspaceBackend._(
    super.store,
    super.database,
    super.storage,
    super.generation,
  ) : super._();

  void _current(Object database, void Function()? check) {
    if (!identical(database, _database)) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    _store._manifest.requireWorkspaceReaderBinding(
      _database,
      _storage,
      _generation,
    );
    check?.call();
  }

  @override
  Future<PrivateWorkspacePublicationReceipt> write(
    PrivateWorkspaceWrite request,
    List<int> bytes, {
    required Object database,
    String? authoredText,
    void Function()? checkCurrent,
  }) {
    _current(database, checkCurrent);
    if (bytes.length > 25 * 1024 * 1024) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    final ownedBytes = Uint8List.fromList(bytes);
    const chunkBytes = PrivateFileEnvelope.chunkBytes;
    Iterable<Uint8List> slices() sync* {
      for (var start = 0; start < ownedBytes.length; start += chunkBytes) {
        yield Uint8List.sublistView(
          ownedBytes,
          start,
          min(start + chunkBytes, ownedBytes.length),
        );
      }
    }

    void current() => _current(database, checkCurrent);
    return _store._owner.runOperation(() async {
      current();
      final captured = await _store.captureWorkspacePublication(request);
      current();
      final prepared = await _store.prepareWorkspacePublication(
        PrivateFileBinding(
          owner: _store._owner.identity,
          objectId: _workspaceId(),
          revision: 1,
          logicalLength: ownedBytes.length,
        ),
        ownedBytes.length <= chunkBytes
            ? Stream.value(ownedBytes)
            : Stream.fromIterable(slices()),
        expectation: captured,
        authoredText: authoredText,
        checkCurrent: current,
      );
      try {
        current();
        final receipt = await prepared.publish();
        // Once the exact commit/native joins returned, an expired initiator
        // cannot turn that durable effect into a clean cancellation.
        try {
          current();
        } catch (error, stack) {
          Error.throwWithStackTrace(
            const PrivateWorkspaceCommitUncertain(),
            stack,
          );
        }
        return receipt;
      } finally {
        await prepared.close();
      }
    });
  }

  @override
  Future<bool> delete(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    required PrivateWorkspaceDeletion mutation,
    void Function()? checkCurrent,
  }) {
    void current() => _current(database, checkCurrent);
    current();
    return _store._owner.runOperation(() async {
      final captured = await _store._manifest.captureWorkspaceRetirement(
        selection,
        mutation: mutation,
        checkCurrent: current,
      );
      current();
      await _store._manifest.retireWorkspaceReference(
        captured,
        checkCurrent: current,
      );
      current();
      return true;
    });
  }

  @override
  Future<int> forgetRevisions(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    void Function()? checkCurrent,
  }) {
    void current() => _current(database, checkCurrent);
    current();
    return _store._owner.runOperation(() async {
      final retired = await _store._manifest.retireWorkspaceHistory(
        selection,
        current,
      );
      current();
      if (retired == null) return 0;
      await _store.cleanupWorkspaceHistory(retired, checkCurrent: current);
      current();
      return retired.retiredCount;
    });
  }

  @override
  Future<int> deleteDescendants({
    required PrivateWorkspaceScope scope,
    required int? scopeId,
    required String path,
    required Object database,
    required PrivateWorkspaceDeletion mutation,
    int? expectedCount,
    void Function()? checkCurrent,
  }) {
    void current() => _current(database, checkCurrent);
    current();
    return _store._owner.runOperation(
      () => _store._manifest.retireWorkspaceDescendants(
        scope: scope,
        scopeId: scopeId,
        path: path,
        mutation: mutation,
        expectedCount: expectedCount,
        checkCurrent: current,
      ),
    );
  }
}
