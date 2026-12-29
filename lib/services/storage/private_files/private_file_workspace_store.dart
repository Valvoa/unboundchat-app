// SPDX-License-Identifier: MIT
part of 'private_file_store_impl.dart';

String _workspaceId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

extension _WorkspaceCandidateOwner on ManifestPrivateFileStore {
  Future<PrivateWorkspacePreparedPublication> _prepareWorkspace(
    PrivateFileBinding binding,
    Stream<List<int>> source,
    PrivateWorkspacePublicationExpectation expectation,
    String? authoredText,
    void Function()? checkCurrent,
  ) => _owner.runOperation(() async {
    checkCurrent?.call();
    _owner.requirePublicationAdmission();
    _checkBinding(binding);
    if (binding.logicalLength > 25 * 1024 * 1024 ||
        (authoredText != null && authoredText.length > 25 * 1024 * 1024)) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final prepared = _PreparedWorkspacePublication(
      this,
      binding,
      expectation,
      authoredText,
      checkCurrent,
    );
    prepared.preparing = prepared.registration.run(
      () => prepared.prepare(source),
    );
    try {
      await prepared.preparing;
      prepared.checkAdmission();
      if (prepared.registration.isRevoked) {
        throw const PrivateFileException(
          AppErrorCode.privateFileOwnerUnavailable,
        );
      }
      return prepared;
    } catch (error, stackTrace) {
      prepared.preparationFailure = error;
      await prepared.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  });

  Future<void> _retireWorkspace(String id, String root) async {
    if (await _rootPath() != root) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final disposition = await _manifest.retireWorkspaceBytes(id, (
      disposition,
      target,
    ) async {
      final temp = _temp(root, id);
      final file = _target(root, target.binding);
      if (disposition == PrivateFilePreparedDisposition.committed) {
        await _verifyFile(file, target.binding, target.proof);
        if (await _existsRegular(temp)) {
          await temp.delete();
        }
        return;
      }
      // The original owning SQL transaction holds global reference/lease proof
      // through native unlink. Actual handles must already have joined close.
      if (await _existsRegular(temp)) {
        await temp.delete();
      }
      if (await _existsRegular(file)) {
        await file.delete();
      }
    });
    if (disposition == PrivateFilePreparedDisposition.committed) {
      if (await _manifest.preparedPhase(id) == 'committed') {
        await _manifest.markDeletePending(id);
      }
      await _manifest.finish(id);
    } else {
      await _manifest.finishAbort(id);
    }
  }
}

final class _PreparedWorkspacePublication
    extends _PreparedCiphertext<PrivateWorkspacePublicationReceipt>
    implements PrivateWorkspacePreparedPublication {
  _PreparedWorkspacePublication(
    super.store,
    super.binding,
    this.expectation,
    this.authoredText,
    this.checkCurrent,
  );
  final PrivateWorkspacePublicationExpectation expectation;
  final String? authoredText;
  final void Function()? checkCurrent;

  @override
  void checkAdmission() {
    super.checkAdmission();
    checkCurrent?.call();
  }

  @override
  Future<void> plan() => step(
    () => store._manifest.planWorkspacePublication(
      operationId,
      binding,
      expectation,
      checkCurrent,
    ),
  );
  @override
  Future<void> retire() => store._retireWorkspace(operationId, root!);

  @override
  Future<PrivateWorkspacePublicationReceipt> publish() async {
    if (closing != null ||
        publishing != null ||
        authenticatedProof == null ||
        registration.isRevoked) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    var committed = false;
    publishing = registration.run(() async {
      checkAdmission();
      await step(
        () => store._verifyFile(store._target(root!, binding), binding, proof),
      );
      checkAdmission();
      final receipt = await store._manifest.commitWorkspacePublication(
        operationId,
        authoredText,
        checkCurrent,
      );
      // Retain the actual transaction outcome before any initiator check can
      // fail. Cleanup still owns the committed witness and ciphertext.
      committed = true;
      store._onWriteStep?.call(PrivateFileWriteStep.afterManifestCommit);
      checkAdmission();
      return receipt;
    });
    try {
      final receipt = await publishing!;
      await close();
      checkAdmission();
      return receipt;
    } catch (error, stackTrace) {
      await close();
      if (!committed &&
          error is PrivateFileException &&
          error.errorCode == AppErrorCode.workspaceRevisionConflict) {
        AppLogger.instance.event(
          LogEvents.agentWorkspaceFileMutationDegraded,
          fields: {
            'reason': LogValue.token('path_prefix_conflict'),
            'phase': LogValue.token('unpublished'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
      }
      if (committed && error is! PrivateFileSimulatedCrash) {
        AppLogger.instance.event(
          LogEvents.agentWorkspaceFileMutationDegraded,
          fields: {
            'action': LogValue.token('private_publication'),
            'phase': LogValue.token('committed'),
            'failureType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.privateFileOwnerUnavailable,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
        Error.throwWithStackTrace(
          const PrivateWorkspaceCommitUncertain(),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}
