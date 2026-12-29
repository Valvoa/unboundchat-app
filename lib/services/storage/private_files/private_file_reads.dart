// SPDX-License-Identifier: MIT
part of 'private_file_store_impl.dart';

extension _PrivateFileReadPreparation on ManifestPrivateFileStore {
  Future<void> _recoverReadLeases(String root) async {
    // Complete inventory validation precedes the first physical cleanup. The
    // namespace lock alone cannot prove an independently surviving child died.
    final leases = await _manifest.pendingConsumers();
    for (final lease in leases) {
      final guard = await _native.acquireLeaseLock(
        File(
          p.join(
            root,
            '.private-${lease.binding.ownerNamespace}-consumer-${lease.slot}.lock',
          ),
        ),
        _owner,
      );
      try {
        final candidate = File(
          p.join(
            root,
            '.private-${lease.binding.ownerNamespace}-${lease.operationId}.candidate',
          ),
        );
        final published = File(
          p.join(
            root,
            '.private-${lease.binding.ownerNamespace}-${lease.operationId}.plain',
          ),
        );
        final hasCandidate = await _existsRegular(candidate);
        final hasPublished = await _existsRegular(published);
        if (hasCandidate || hasPublished) {
          final target = await _manifest.consumerTarget(lease.binding);
          if (target.proof == null) {
            throw const PrivateFileException(
              AppErrorCode.privateFileAuthenticationFailed,
            );
          }
          if (target.formatVersion != 1) {
            throw const PrivateFileException(
              AppErrorCode.privateFileFormatUnsupported,
            );
          }
          if (target.keyId != 1) {
            throw const PrivateFileException(
              AppErrorCode.privateFileKeyUnavailable,
            );
          }
          await _verifyFile(
            _target(root, lease.binding),
            lease.binding,
            target.proof,
          );
        }
        final adopted = await _manifest.adoptConsumerRetirement(lease);
        if (hasCandidate) await candidate.delete();
        if (hasPublished) await published.delete();
        // Keep cleanupPending/bootstrap until actual lock close is observed.
        await guard.close();
        await _manifest.finishConsumer(adopted);
      } finally {
        await guard.close();
      }
    }
  }

  Future<(String, PrivateFileTarget)> _readTarget(
    PrivateFileBinding binding,
  ) async {
    _checkBinding(binding);
    final root = await _rootPath();
    final target = await _manifest.liveTarget(binding);
    if (target?.proof == null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    if (target!.formatVersion != 1) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    if (target.keyId != 1) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
    return (root, target);
  }

  Future<PrivateFileVerifiedRead> _prepareStreamRead(
    PrivateFileBinding binding,
  ) async {
    final (root, target) = await _readTarget(binding);
    final read = _PrivateDescriptorRead(this, root, target);
    try {
      await read.prepare();
      return read;
    } catch (error, stackTrace) {
      try {
        await read.close();
      } catch (cleanupError, cleanupStack) {
        // Native uncertainty remains the primary failed receipt; owner close
        // still joins every other handle. Never replace it with a denied SQL
        // cleanup call or advertise the unfinished journal as released.
        if (error is PrivateFileNativeSettlementUnknown) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        Error.throwWithStackTrace(cleanupError, cleanupStack);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<PrivateFileVerifiedPath> _preparePathRead(
    PrivateFileBinding binding,
    int maximumPlaintextBytes,
  ) async {
    if (maximumPlaintextBytes < 0 ||
        binding.logicalLength > maximumPlaintextBytes) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    final (root, target) = await _readTarget(binding);
    final read = _PrivatePathRead(this, root, target, maximumPlaintextBytes);
    try {
      await read.prepare();
      return read;
    } catch (error, stackTrace) {
      try {
        await read.close();
      } catch (cleanupError, cleanupStack) {
        // Native uncertainty remains the primary failed receipt; owner close
        // still joins every other handle. Never replace it with a denied SQL
        // cleanup call or advertise the unfinished journal as released.
        if (error is PrivateFileNativeSettlementUnknown) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        Error.throwWithStackTrace(cleanupError, cleanupStack);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}

abstract class _PrivateReadLifetime {
  _PrivateReadLifetime(
    this.store,
    this.root,
    this.target, {
    this.workspaceCapture,
    this.checkCurrent,
  }) {
    registration = store._owner.retainConsumer(
      stopAndJoin: close,
      binding: target.binding,
    );
  }
  final ManifestPrivateFileStore store;
  final String root;
  final PrivateFileTarget target;
  final PrivateWorkspaceReadCapture? workspaceCapture;
  final void Function()? checkCurrent;
  late final PrivateFileConsumerRegistration registration;
  final ready = Completer<void>();
  PrivateFileConsumerLease? lease;
  PrivateFileNativeLeaseLock? guard;
  PrivateFileNativeHandle? cipher;
  Future<void>? closing;
  bool closed = false;
  bool prepared = false;
  bool get pathConsumer;
  PrivateFileBinding get binding => target.binding;
  File get lockFile => File(
    p.join(
      root,
      '.private-${binding.ownerNamespace}-consumer-${lease!.slot}.lock',
    ),
  );
  File get candidate => File(
    p.join(
      root,
      '.private-${binding.ownerNamespace}-${lease!.operationId}.candidate',
    ),
  );
  File get published => File(
    p.join(
      root,
      '.private-${binding.ownerNamespace}-${lease!.operationId}.plain',
    ),
  );

  void checkOpen() {
    if (closed || registration.isRevoked) {
      throw const PrivateFileException(AppErrorCode.privateFileSourceCancelled);
    }
    if (workspaceCapture != null) {
      store._owner.requirePublicationAdmission();
      checkCurrent?.call();
    }
  }

  Stream<List<int>> readCiphertext() => workspaceCapture == null
      ? cipher!.read()
      : cipher!.read().map((chunk) {
          checkOpen();
          return chunk;
        });

  Future<void> prepare() async {
    try {
      checkOpen();
      final random = Random.secure();
      final id = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      lease = workspaceCapture == null
          ? await store._manifest.beginConsumer(
              operationId: id,
              binding: binding,
              pathConsumer: pathConsumer,
            )
          : await store._manifest.beginWorkspaceRead(
              workspaceCapture!,
              id,
              checkCurrent,
            );
      checkOpen();
      guard = await store._native.acquireLeaseLock(lockFile, store._owner);
      if (workspaceCapture != null) {
        checkOpen();
      }
      final file = store._target(root, binding);
      if (!await store._existsRegular(file)) {
        throw const PrivateFileException(
          AppErrorCode.privateFileAuthenticationFailed,
        );
      }
      if (workspaceCapture != null) {
        checkOpen();
      }
      cipher = await store._native.open(file, FileMode.read, store._owner);
      if (workspaceCapture != null) {
        checkOpen();
      }
      final proof = await store._envelope.verify(
        binding: binding,
        source: readCiphertext(),
        keyId: target.keyId,
      );
      if (!store._sameProof(proof, target.proof!)) {
        throw const PrivateFileException(
          AppErrorCode.privateFileAuthenticationFailed,
        );
      }
      checkOpen();
      await cipher!.rewind();
      if (workspaceCapture != null) {
        checkOpen();
      }
      await prepareVerified();
      checkOpen();
      await store._manifest.activateConsumer(lease!, proof);
      if (workspaceCapture != null) {
        checkOpen();
      }
      prepared = true;
    } finally {
      ready.complete();
    }
  }

  Future<void> prepareVerified();
  Future<void> stopAndJoin();

  Future<void> close() {
    closed = true;
    return closing ??= registration.settle(() async {
      await ready.future;
      if (lease case final owned?) {
        await store._manifest.consumerCleanupPending(owned);
      }
      await stopAndJoin();
      await cipher?.close();
      if (lease != null) {
        // Native sessions must have positively retired before reacquisition.
        // An independently surviving consumer refuses this exact slot lock.
        guard ??= await store._native.acquireLeaseLock(lockFile, store._owner);
        if (pathConsumer) {
          if (await store._existsRegular(candidate)) await candidate.delete();
          if (await store._existsRegular(published)) await published.delete();
        }
        await guard!.close();
        await store._manifest.finishConsumer(lease!);
      }
    });
  }
}

final class _PrivateDescriptorRead extends _PrivateReadLifetime
    implements PrivateFileVerifiedRead {
  _PrivateDescriptorRead(
    super.store,
    super.root,
    super.target, {
    super.workspaceCapture,
    super.checkCurrent,
  });
  @override
  bool get pathConsumer => false;
  bool _used = false;
  StreamController<List<int>>? _controller;
  StreamSubscription<List<int>>? _subscription;
  Completer<void>? _paused;
  Future<void>? _work;
  Future<void>? _workSettlement;
  bool _verifiedComplete = false;
  bool _publishingTerminal = false;
  bool _subscriberCancelled = false;
  Object? _replayFailure;
  StackTrace? _replayStack;

  @override
  Future<void> prepareVerified() async {}

  @override
  Stream<List<int>> read() {
    if (closed || !prepared || _used) {
      return Stream.error(
        const PrivateFileException(AppErrorCode.privateFileOwnerUnavailable),
      );
    }
    _used = true;
    return _PrivateOwnedStream(this);
  }

  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (closed || _subscription != null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        _work = Future.sync(
          () => registration.run(
            () => store._envelope.replay(
              binding: binding,
              source: readCiphertext(),
              expected: target.proof!,
              keyId: target.keyId,
              deliver: _deliver,
            ),
          ),
        ).then<void>((_) {});
        _workSettlement = _work!.then<void>(
          (_) {
            _verifiedComplete = !closed;
          },
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.storagePrivateReadTimedOut
                  : LogEvents.storagePrivateReadDegraded,
              fields: asyncFailureFields(
                error,
                source: 'private_file_reads',
                operation: 'listen',
                category: 'storage',
              ),
            );

            // Preserve the replay result until native/SQL retirement joins.
            // Publishing before that join lets cancelOnError race cleanup.
            _replayFailure = error;
            _replayStack = stackTrace;
          },
        );
        unawaited(
          _workSettlement!
              .then((_) => _finishConsumer())
              .then<void>(
                (_) {},
                onError: (Object error, StackTrace stackTrace) {
                  AppLogger.instance.event(
                    error is TimeoutException
                        ? LogEvents.storagePrivateReadTimedOut
                        : LogEvents.storagePrivateReadDegraded,
                    fields: asyncFailureFields(
                      error,
                      source: 'private_file_reads',
                      operation: 'listen',
                      category: 'storage',
                    ),
                  );

                  // Native/SQL cleanup failure remains on memoized read.close and
                  // owner.close. Controller completion must not detach that failure.
                  store._owner.retainSettlementFailure(error, stackTrace);
                },
              ),
        );
      },
      onPause: () {
        _paused ??= Completer<void>();
      },
      onResume: _resume,
      onCancel: () {
        _subscriberCancelled = true;
        final closing = close();
        if (!_publishingTerminal) return closing;
        // Terminal publication already reports failed cleanup to the consumer.
        // Dart's automatic done/error cancellation otherwise rethrows a failed
        // onCancel future through an unobserved internal whenComplete future.
        return closing.then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.storagePrivateReadTimedOut
                  : LogEvents.storagePrivateReadDegraded,
              fields: asyncFailureFields(
                error,
                source: 'private_file_reads',
                operation: 'listen',
                category: 'storage',
              ),
            );

            store._owner.retainSettlementFailure(error, stackTrace);
          },
        );
      },
    );
    _controller = controller;
    final subscription = controller.stream.listen(
      onData,
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePrivateReadTimedOut
              : LogEvents.storagePrivateReadDegraded,
          fields: asyncFailureFields(
            error,
            source: 'private_file_reads',
            operation: 'listen',
            category: 'storage',
          ),
        );
        final handler = onError;
        if (handler == null) {
          Zone.current.handleUncaughtError(error, stack);
        } else if (handler is void Function(Object, StackTrace)) {
          handler(error, stack);
        } else {
          (handler as void Function(Object))(error);
        }
      },
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    _subscription = subscription;
    return subscription;
  }

  Future<void> _finishConsumer() async {
    final cancelled = closed && !_verifiedComplete;
    Object? retirementFailure;
    StackTrace? retirementStack;
    try {
      // Replay has joined before this continuation begins. This close joins
      // native and SQL cleanup, and must never await controller.done below.
      await close();
    } catch (error, stackTrace) {
      retirementFailure = error;
      retirementStack = stackTrace;
    }
    if (!_subscriberCancelled) {
      _publishingTerminal = true;
      if (retirementFailure != null) {
        // A failed close is stronger than cancellation or verified replay: the
        // consumer must not observe ordinary done with ownership debt retained.
        _controller!.addError(retirementFailure, retirementStack);
      } else if (cancelled) {
        _controller!.addError(
          const PrivateFileException(AppErrorCode.privateFileSourceCancelled),
        );
      } else if (_replayFailure != null) {
        _controller!.addError(_replayFailure!, _replayStack);
      }
    }
    _replayFailure = null;
    _replayStack = null;
    // onCancel joins read.close, so close itself never awaits this future. A
    // paused caller may delay terminal delivery; actual replay/native/SQL work
    // has already joined and no later plaintext is produced.
    await _controller!.close();
  }

  void _resume() {
    if (_paused case final paused?) {
      _paused = null;
      if (!paused.isCompleted) paused.complete();
    }
  }

  Future<void> _deliver(Uint8List record) async {
    checkOpen();
    if (_paused case final paused?) await paused.future;
    checkOpen();
    _controller!.add(Uint8List.fromList(record));
    // Observe pause/backpressure before decrypting the next record. The codec
    // erases its owned plaintext only after this awaited sink settles.
    await Future<void>.delayed(Duration.zero);
    if (_paused case final paused?) await paused.future;
    checkOpen();
  }

  @override
  Future<void> close() {
    closed = true;
    _resume();
    return super.close();
  }

  @override
  Future<void> stopAndJoin() async {
    // Cancelling someone else's subscription suppresses their done/error and
    // strands public drain/toList futures. Revoke delivery, wake a paused
    // producer and join replay; _finishConsumer publishes the terminal result.
    _resume();
    await _workSettlement;
  }
}

final class _PrivateOwnedStream extends Stream<List<int>> {
  _PrivateOwnedStream(this._read);
  final _PrivateDescriptorRead _read;
  bool _listened = false;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (_listened) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    _listened = true;
    return _read.listen(
      onData,
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePrivateReadTimedOut
              : LogEvents.storagePrivateReadDegraded,
          fields: asyncFailureFields(
            error,
            source: 'private_file_reads',
            operation: 'listen',
            category: 'storage',
          ),
        );
        final handler = onError;
        if (handler == null) {
          Zone.current.handleUncaughtError(error, stack);
        } else if (handler is void Function(Object, StackTrace)) {
          handler(error, stack);
        } else {
          (handler as void Function(Object))(error);
        }
      },
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

final class _PrivatePathRead extends _PrivateReadLifetime
    implements PrivateFileVerifiedPath {
  _PrivatePathRead(
    super.store,
    super.root,
    super.target,
    this.maximumPlaintextBytes,
  );
  final int maximumPlaintextBytes;
  @override
  bool get pathConsumer => true;
  PrivateFileConsumerSession? _session;
  Future<void>? _work;
  Future<Object?>? _workSettlement;
  bool _used = false;

  @override
  Future<void> prepareVerified() async {
    if (await store._existsRegular(candidate) ||
        await store._existsRegular(published)) {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
    final output = await store._native.open(
      candidate,
      FileMode.writeOnly,
      store._owner,
    );
    try {
      await store._envelope.decryptCandidate(
        binding: binding,
        source: cipher!.read(),
        expected: target.proof!,
        maximumPlaintextBytes: maximumPlaintextBytes,
        append: output.write,
        keyId: target.keyId,
      );
      await output.flush();
    } finally {
      await output.close();
    }
    await cipher!.close();
    checkOpen();
    await candidate.rename(published.path);
  }

  @override
  Future<void> consume(PrivateFileConsumerSession session) async {
    if (closed || !prepared || _used) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    _used = true;
    _session = session;
    _work = registration.run(() async {
      checkOpen();
      // Namespace ownership holds preparation. Handoff requires the session to
      // acquire this exact slot before opening the path, without waiting on a
      // contender. Recovery races either own the lock first or refuse cleanup.
      await guard!.close();
      guard = null;
      checkOpen();
      await session.start(
        PrivateFileConsumerPath(
          plaintextPath: published.path,
          ownershipLockPath: lockFile.path,
          authority: PrivateFileConsumerAuthority(
            ownerNamespace: binding.ownerNamespace,
            operationId: lease!.operationId,
            leaseId: lease!.leaseId,
            processNonce: lease!.processNonce,
            graphGeneration: lease!.generation,
            objectId: binding.objectId,
            revision: binding.revision,
            logicalLength: binding.logicalLength,
          ),
        ),
      );
      await session.settled;
    });
    // Keep startup/session failure as an explicit observed result for close.
    // The original future below still delivers it to the consume caller.
    _workSettlement = _work!.then<Object?>(
      (_) => null,
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePrivateReadTimedOut
              : LogEvents.storagePrivateReadDegraded,
          fields: asyncFailureFields(
            error,
            source: 'private_file_reads',
            operation: 'consume',
            category: 'storage',
          ),
        );
        return (error, stackTrace);
      },
    );
    try {
      await _work;
    } finally {
      await close();
    }
  }

  @override
  Future<void> stopAndJoin() async {
    await _session?.stopAndJoin();
    await _workSettlement;
  }
}
