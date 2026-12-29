// SPDX-License-Identifier: MIT
part of 'private_file_store_impl.dart';

/// Inactive fixed retirement workflow. Logical receipts are independent of
/// physical cleanup, which joins only holders of the exact target object.
extension PrivateFileRetirementStore on ManifestPrivateFileStore {
  /// Joins bounded physical debt. Ordinary logical tombstones need not await
  /// this method and never claim they erased bytes while it remains pending.
  Future<void> cleanupRetiredObjects() => _owner.runOperation(() async {
    final root = await _rootPath();
    await _cleanupRetiredObjects(root);
  });

  /// Joins only the selected original history operation's physical targets.
  /// Native failure/debt prevents an ordinary successful forget result.
  Future<void> cleanupWorkspaceHistory(
    PrivateWorkspaceHistoryRetirement selection, {
    void Function()? checkCurrent,
  }) => _owner.runOperation(() async {
    Future<T> step<T>(Future<T> Function() action) async {
      _manifest.requireHistoryRetirementBinding(selection);
      checkCurrent?.call();
      final result = await action();
      _manifest.requireHistoryRetirementBinding(selection);
      checkCurrent?.call();
      return result;
    }

    await step(_manifest.validateRetiredReferences);
    final root = await step(_rootPath);
    final pending = await step(_manifest.pendingObjectRetirement);
    if (pending != null) {
      final selected = await step(
        () => _manifest.historyRetirementOwnsTarget(
          selection,
          pending.target.binding,
          checkCurrent: checkCurrent,
        ),
      );
      if (!selected) {
        throw const PrivateFileException(
          AppErrorCode.privateFileOwnerUnavailable,
        );
      }
      await step(() => _cleanupRetiredTarget(root, pending));
    }
    String? cursor;
    int? revision;
    while (true) {
      final page = await step(
        () => _manifest.workspaceHistoryRetirementTargets(
          selection,
          objectCursor: cursor,
          revisionCursor: revision,
          checkCurrent: checkCurrent,
        ),
      );
      if (page.isEmpty) return;
      for (final binding in page) {
        await step(() => _owner.joinTargetConsumers(binding));
        final selected = await step(
          () => _manifest.historyRetirementOwnsTarget(
            selection,
            binding,
            checkCurrent: checkCurrent,
          ),
        );
        if (!selected) {
          throw const PrivateFileException(
            AppErrorCode.privateFileBindingInvalid,
          );
        }
        final id =
            'delete_${List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        final captured = await step(
          () => _manifest.beginObjectRetirement(id, binding),
        );
        await step(() => _cleanupRetiredTarget(root, captured));
      }
      cursor = page.last.objectId;
      revision = page.last.revision;
    }
  });

  Future<void> _cleanupRetiredObjects(String root) async {
    await _manifest.validateRetiredReferences();
    _owner.requirePublicationAdmission();
    final pending = await _manifest.pendingObjectRetirement();
    if (pending != null) {
      await _cleanupRetiredTarget(root, pending);
    }
    String? cursor;
    int? revision;
    while (true) {
      final page = await _manifest.retirementTargets(
        objectCursor: cursor,
        revisionCursor: revision,
      );
      _owner.requirePublicationAdmission();
      if (page.isEmpty) {
        return;
      }
      for (final binding in page) {
        await _owner.joinTargetConsumers(binding);
        _owner.requirePublicationAdmission();
        final id =
            'delete_${List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        final captured = await _manifest.beginObjectRetirement(id, binding);
        await _cleanupRetiredTarget(root, captured);
      }
      cursor = page.last.objectId;
      revision = page.last.revision;
    }
  }

  Future<void> _cleanupRetiredTarget(
    String root,
    PrivateFileObjectRetirement captured,
  ) async {
    if (_retirementNativeDebt != null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final watch = Stopwatch()..start();
    // Keep a stable random suffix below the exported log's opaque-token bound.
    final diagnosticId = captured.operationId.substring(
      max(0, captured.operationId.length - 12),
    );
    AppLogger.instance.event(
      LogEvents.storageDatabaseJournalRecoveryStarted,
      fields: {
        'operationId': LogValue.token(diagnosticId),
        'name': LogValue.token('private_object_retirement'),
      },
    );
    try {
      final binding = captured.target.binding;
      await _owner.joinTargetConsumers(binding);
      _owner.requirePublicationAdmission();
      final proof = captured.target.proof;
      if (proof == null ||
          captured.target.formatVersion != 1 ||
          captured.target.keyId != 1) {
        throw const PrivateFileException(
          AppErrorCode.privateFileManifestInvalid,
        );
      }
      final native = await _native.prepareUnlink(
        target: _target(root, binding),
        binding: binding,
        proof: proof,
        owner: _owner,
        operationId: captured.operationId,
        envelope: _envelope,
      );
      _retirementNativeDebt = native;
      try {
        await _manifest.adoptObjectRetirement(captured, native);
        await _manifest.finishObjectRetirement(captured, native);
        _retirementNativeDebt = null;
      } finally {
        // Unknown actual unlink/close stays on the same native capability. This
        // never retries a descriptor or converts failed settlement into success.
        await native.close();
      }
      AppLogger.instance.event(
        LogEvents.storageDatabaseJournalRecoveryOk,
        fields: {
          'operationId': LogValue.token(diagnosticId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.storagePrivateReadTimedOut
            : LogEvents.storageDatabaseJournalRecoveryFailed,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'private_file_retirement_store',
            operation: 'private_object_retirement',
            category: 'storage',
          ),
          'operationId': LogValue.token(diagnosticId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}
