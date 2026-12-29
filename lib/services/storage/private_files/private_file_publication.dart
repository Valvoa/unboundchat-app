// SPDX-License-Identifier: MIT
part of 'private_file_store_impl.dart';

extension _PrivateFilePublicationPreparation on ManifestPrivateFileStore {
  Future<T> _publicationStep<T>(Future<T> Function() work) async {
    _owner.requirePublicationAdmission();
    final result = await work();
    _owner.requirePublicationAdmission();
    return result;
  }

  Future<PrivateFilePreparedPublication> _preparePublication(
    PrivateFileBinding binding,
    Stream<List<int>> source,
    PrivateFilePublicationExpectation expectation,
  ) => _owner.runOperation(() async {
    _owner.requirePublicationAdmission();
    _checkBinding(binding);
    final prepared = _PreparedPublication(this, binding, expectation);
    prepared.preparing = prepared.registration.run(
      () => prepared.prepare(source),
    );
    try {
      await prepared.preparing;
      _owner.requirePublicationAdmission();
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

  Future<void> _retirePrepared(String id, String root) async {
    if (await _rootPath() != root) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final disposition = await _manifest.retirePreparedBytes(id, (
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
      // The actual DB transaction holds the nonlive target/ref/lease proof
      // through unlink. No failed Future or cancellation alone grants cleanup.
      if (await _existsRegular(temp)) {
        await temp.delete();
      }
      if (await _existsRegular(file)) {
        await file.delete();
      }
    });
    // Never clear the bootstrap before the retirement transaction actually joins.
    if (disposition == PrivateFilePreparedDisposition.committed) {
      if (await _manifest.preparedPhase(id) == 'committed') {
        await _manifest.markDeletePending(id);
      }
      await _manifest.finish(id);
    } else {
      await _manifest.finishAbort(id);
    }
  }

  Future<void> _recoverPrepared(
    PrivateFilePendingOperation pending,
    String root,
  ) async {
    // Recovery never auto-publishes prepared new content. It only finishes an
    // exact committed receipt or aborts a proven unborrowed unpublished target.
    await _retirePrepared(pending.operationId, root);
  }
}

abstract class _PreparedCiphertext<T> {
  _PreparedCiphertext(this.store, this.binding) {
    registration = store._owner.retainConsumer(stopAndJoin: close);
    final random = Random.secure();
    operationId = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
  final ManifestPrivateFileStore store;
  final PrivateFileBinding binding;
  late final String operationId;
  late final PrivateFileConsumerRegistration registration;
  Future<void>? preparing;
  Future<T>? publishing;
  Future<void>? closing;
  PrivateFileProof? authenticatedProof;
  String? root;
  bool planned = false;
  Object? preparationFailure;

  PrivateFileProof get proof {
    final value = authenticatedProof;
    if (value == null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    return value;
  }

  void checkAdmission() => store._owner.requirePublicationAdmission();

  Future<U> step<U>(Future<U> Function() work) async {
    checkAdmission();
    final result = await work();
    checkAdmission();
    return result;
  }

  Future<void> plan();
  Future<void> retire();

  Future<void> prepare(Stream<List<int>> source) async {
    root = await step(store._rootPath);
    final file = store._target(root!, binding);
    if (await step(() => store._existsRegular(file))) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    await plan();
    planned = true;
    final temp = store._temp(root!, operationId);
    store._onWriteStep?.call(PrivateFileWriteStep.beforeTempWrite);
    await step(() => store._manifest.beginProducer(operationId));
    if (await step(() => store._existsRegular(temp))) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    checkAdmission();
    final handle = await store._native.open(
      temp,
      FileMode.writeOnly,
      store._owner,
      appendCiphertext: store._appendCiphertext,
    );
    late final PrivateFileProof value;
    try {
      checkAdmission();
      await step(() => store._manifest.activateProducer(operationId));
      value = await step(
        () => store._envelope.write(
          binding: binding,
          source: source,
          append: (bytes) => step(() => handle.write(bytes)),
        ),
      );
      await step(handle.flush);
    } finally {
      // Retirement must still run after fresh admission is fenced. The admitted
      // retained token joins actual close; unknown close retains the owner debt.
      await handle.close();
      await store._manifest.closeProducer(operationId);
    }
    store._onWriteStep?.call(PrivateFileWriteStep.afterTempWrite);
    await step(() => temp.rename(file.path));
    store._onWriteStep?.call(PrivateFileWriteStep.afterRename);
    await step(() => store._manifest.markWritten(operationId));
    await step(
      () => store._manifest.markVerified(
        operationId,
        logicalSha256: value.logicalSha256,
        ciphertextSha256: value.ciphertextSha256,
        ciphertextLength: value.ciphertextLength,
      ),
    );
    await step(() => store._verifyFile(file, binding, value));
    authenticatedProof = value;
  }

  Future<void> close() => closing ??= registration.settle(() async {
    Object? failure;
    StackTrace? failureStack;
    try {
      if (preparing case final work?) {
        await work;
      }
      if (publishing case final work?) {
        await work;
      }
    } catch (error, stackTrace) {
      // The original preparation/publication caller also observes this failure.
      // Joining continues to inspect actual persisted state before any unlink.
      failure = error;
      failureStack = stackTrace;
    }
    if (failure is PrivateFileNativeSettlementUnknown) {
      Error.throwWithStackTrace(failure, failureStack!);
    }
    if (failure is PrivateFileSimulatedCrash ||
        preparationFailure is PrivateFileSimulatedCrash) {
      return;
    }
    if (planned) {
      await retire();
    }
    if (failure != null && preparationFailure == null && publishing == null) {
      Error.throwWithStackTrace(failure, failureStack!);
    }
  });
}

final class _PreparedPublication
    extends _PreparedCiphertext<PrivateFilePublicationReceipt>
    implements PrivateFilePreparedPublication {
  _PreparedPublication(super.store, super.binding, this.expectation);
  final PrivateFilePublicationExpectation expectation;

  @override
  String get locator =>
      PrivateFileLocator.fromReferenceId(expectation.referenceId).value;

  @override
  Future<void> plan() async {
    final watch = Stopwatch()..start();
    // Keep a stable random suffix below the exported log's opaque-token bound.
    final diagnosticId = operationId.substring(max(0, operationId.length - 12));
    AppLogger.instance.event(
      LogEvents.storageDatabaseJournalRecoveryStarted,
      fields: {
        'operationId': LogValue.token(diagnosticId),
        'name': LogValue.token('private_publication_plan'),
      },
    );
    try {
      // The manifest owns admission through planning and failure reconciliation.
      // An extra post-return admission check would lose a successful SQL plan
      // before prepare() records that it must retire the candidate.
      await store._manifest.planPreparedPublication(
        operationId,
        binding,
        expectation,
      );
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
            source: 'private_file_publication',
            operation: 'private_publication_plan',
            category: 'storage',
          ),
          'operationId': LogValue.token(diagnosticId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<void> retire() => store._retirePrepared(operationId, root!);

  @override
  Future<PrivateFilePublicationReceipt> publish({
    required int featureVersion,
    required int revision,
    required bool deleted,
  }) async {
    if (closing != null ||
        publishing != null ||
        authenticatedProof == null ||
        registration.isRevoked) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    // Reserve synchronously so repeated calls cannot admit a second SQL CAS.
    publishing = registration.run(() async {
      store._owner.requirePublicationAdmission();
      final file = store._target(root!, binding);
      await store._publicationStep(
        () => store._verifyFile(file, binding, proof),
      );
      final receipt = await store._publicationStep(
        () => store._manifest.commitPreparedPublication(
          operationId,
          featureVersion: featureVersion,
          revision: revision,
          deleted: deleted,
        ),
      );
      store._onWriteStep?.call(PrivateFileWriteStep.afterManifestCommit);
      store._owner.requirePublicationAdmission();
      return receipt;
    });
    try {
      final receipt = await publishing!;
      await close();
      store._owner.requirePublicationAdmission();
      return receipt;
    } catch (error, stackTrace) {
      await close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}
