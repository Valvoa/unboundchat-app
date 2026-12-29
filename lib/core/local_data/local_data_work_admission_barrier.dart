// SPDX-License-Identifier: MIT
part of 'local_data_partition_controller.dart';

/// Why work was refused. The token is a fixed, content-free log value.
enum LocalDataWorkAdmissionReason {
  /// Raised outside the barrier, where the cause is not classified.
  unspecified('unspecified'),

  /// The barrier is closed for a partition transition or disposal.
  closed('closed'),

  /// The barrier is open for a different identity than the caller captured.
  identityMismatch('identity_mismatch'),

  /// The identity matches, but the graph was closed and reopened since capture.
  generationMismatch('generation_mismatch'),

  /// An interrupted backup restore must be recovered before the database opens.
  restoreUnfinished('restore_unfinished');

  const LocalDataWorkAdmissionReason(this.token);

  final String token;
}

/// Raised when account-bound work cannot be admitted because the local data
/// graph is changing, blocked, or no longer matches the caller's identity.
final class LocalDataWorkAdmissionException
    with LoggableError
    implements Exception {
  const LocalDataWorkAdmissionException([
    this.reason = LocalDataWorkAdmissionReason.unspecified,
  ]);

  final LocalDataWorkAdmissionReason reason;

  @override
  String get errorCode => AppErrorCode.localDataWorkAdmissionBlocked;

  /// An unclassified refusal stays fieldless, as it was before reasons existed.
  @override
  Map<String, LogValue> get fields =>
      reason == LocalDataWorkAdmissionReason.unspecified
      ? const {}
      : {'admissionReason': LogValue.token(reason.token)};
}

/// Raised when a close hook has not settled or failed to close its owner.
final class LocalDataWorkAdmissionCloseException
    with LoggableError
    implements Exception {
  const LocalDataWorkAdmissionCloseException();

  @override
  String get errorCode => AppErrorCode.localDataWorkAdmissionCloseBlocked;
}

/// A short-lived lease covering only registration of account-bound work.
///
/// The lease must be released immediately after the work is visible to the
/// chat-session or agent-run registry. It must never cover the network work
/// itself.
final class LocalDataWorkAdmissionLease {
  LocalDataWorkAdmissionLease._(this._barrier);

  LocalDataWorkAdmissionBarrier? _barrier;

  void release() {
    _barrier?._release();
    _barrier = null;
  }
}

/// Atomic admission boundary shared by partition transitions and account-bound
/// work registries.
///
/// Closing is synchronous, so no new registration can race between a
/// transition deciding to quiesce and its first await. The returned future
/// waits for registered close hooks and callers already inside registration.
final class LocalDataWorkAdmissionBarrier {
  LocalDataWorkAdmissionBarrier(LocalDataIdentity identity)
    : _identity = identity;

  LocalDataIdentity? _identity;
  bool _isOpen = true;
  int _activeRegistrations = 0;
  int _generation = 0;
  Completer<void>? _idle;
  Completer<void>? _opened;
  final Map<Future<void> Function(), bool Function(Object)?> _closeHooks = {};
  final Map<Future<void> Function(), bool Function(Object)> _retryHooks = {};
  Future<void>? _closeFuture;
  Future<void>? _recoveryWait;
  bool _closeCompleted = false;
  bool _closeFailed = false;

  /// Registers an owner to settle when admission closes. Returns its remover.
  /// Only opt in if repeating the hook is safe for the classified failure.
  void Function() addCloseHook(
    Future<void> Function() hook, {
    bool Function(Object error)? canRetry,
  }) {
    if (!_isOpen) {
      throw const LocalDataWorkAdmissionException(
        LocalDataWorkAdmissionReason.closed,
      );
    }
    _closeHooks[hook] = canRetry;
    return () => _closeHooks.remove(hook);
  }

  LocalDataWorkAdmissionLease acquire(LocalDataIdentity capturedIdentity) {
    if (!_isOpen) {
      throw const LocalDataWorkAdmissionException(
        LocalDataWorkAdmissionReason.closed,
      );
    }
    if (_identity != capturedIdentity) {
      throw const LocalDataWorkAdmissionException(
        LocalDataWorkAdmissionReason.identityMismatch,
      );
    }
    _activeRegistrations++;
    return LocalDataWorkAdmissionLease._(this);
  }

  /// Captures a graph under construction, without admitting any work.
  /// A rebuilt graph may be created while cutover keeps admission closed.
  int get graphGeneration => _generation;

  /// Captures this admitted graph, distinguishing A → B → A replacements.
  int captureGeneration(LocalDataIdentity identity) {
    requireGeneration(identity, _generation);
    return _generation;
  }

  /// Rejects work captured before closure even when the owner is unchanged.
  void requireGeneration(LocalDataIdentity identity, int generation) {
    if (isCurrentGeneration(identity, generation)) return;
    throw LocalDataWorkAdmissionException(
      !_isOpen
          ? LocalDataWorkAdmissionReason.closed
          : _identity != identity
          ? LocalDataWorkAdmissionReason.identityMismatch
          : LocalDataWorkAdmissionReason.generationMismatch,
    );
  }

  /// Whether this exact generation still admits work without acquiring a lease.
  bool isCurrentGeneration(LocalDataIdentity identity, int generation) =>
      _isOpen && _identity == identity && _generation == generation;

  /// Waits while the graph captured as [generation] is still closed for its
  /// cutover. Admits nothing: the caller must recheck its owner afterwards.
  /// Returns at once for an open graph and for a graph that was replaced.
  Future<void> waitForOpen(int generation) async {
    if (_isOpen || _generation != generation) return;
    await (_opened ??= Completer<void>()).future;
  }

  /// Reports only this completed, debt-free closed graph. A foreign open
  /// identity is not a closed graph, even when its generation is unchanged.
  bool isClosedGeneration(int generation) =>
      !_isOpen && _generation == generation && _closeCompleted && !_closeFailed;

  Future<void> closeAndWait() {
    final existing = _closeFuture;
    if (existing != null) return existing;
    final done = Completer<void>();
    _closeFuture = done.future;
    _generation++;
    _isOpen = false;
    _identity = null;
    final registrationIdle = _activeRegistrations == 0
        ? null
        : (_idle ??= Completer<void>()).future;
    unawaited(_settleClose(Map.of(_closeHooks), done, registrationIdle));
    return done.future;
  }

  /// An explicit switch Retry can wait once for a previously failed close.
  /// Its deadline limits callers only. Actual settlement still owns the graph.
  Future<void> _retryClose() {
    final waiting = _recoveryWait;
    if (waiting != null) return waiting;
    if (!_closeFailed || _retryHooks.isEmpty) return closeAndWait();

    final done = Completer<void>();
    final wait = _waitForRecovery(done.future);
    _recoveryWait = wait;
    unawaited(_settleClose(Map.of(_retryHooks), done, null));
    return wait;
  }

  Future<void> _waitForRecovery(Future<void> settlement) async {
    try {
      await bounded(
        settlement,
        within: const Duration(seconds: 2),
        onTimeout: LogEvents.performanceBoundedOperationTimedOut,
        reportError: (error, elapsed) {
          // _settleClose reports a known failure. Report the wait deadline here.
          if (error is TimeoutException) {
            AppLogger.instance.event(
              LogEvents.performanceBoundedOperationTimedOut,
              fields: {
                'operation': LogValue.token('local_data_admission_recovery'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.localDataWorkAdmissionCloseBlocked,
                ),
                'elapsedMs': LogValue.elapsed(elapsed),
              },
            );
          }
        },
      );
    } on TimeoutException catch (_, stack) {
      // The deadline was reported above. Preserve the existing blocked result.
      Error.throwWithStackTrace(
        const LocalDataWorkAdmissionCloseException(),
        stack,
      );
    }
  }

  Future<void> _settleClose(
    Map<Future<void> Function(), bool Function(Object)?> hooks,
    Completer<void> done,
    Future<void>? registrationIdle,
  ) async {
    var hasUnretryableFailure = false;
    _retryHooks.clear();
    // Invoke every hook before returning, even if an earlier hook throws.
    final work = <Future<void>>[
      for (final MapEntry(key: hook, value: canRetry) in hooks.entries)
        Future<void>.sync(hook).then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            if (canRetry != null && canRetry(error)) {
              _retryHooks[hook] = canRetry;
            } else {
              hasUnretryableFailure = true;
            }
            Error.throwWithStackTrace(error, stack);
          },
        ),
      ?registrationIdle,
    ];
    try {
      await Future.wait(work);
      _closeCompleted = true;
      _closeFailed = false;
      _closeFuture = done.future;
      done.complete();
    } catch (error, stack) {
      if (hasUnretryableFailure) _retryHooks.clear();
      _closeFailed = true;
      AppLogger.instance.event(
        LogEvents.storageLocalDataAdmissionCloseFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.localDataWorkAdmissionCloseBlocked,
          ),
        },
      );
      done.completeError(const LocalDataWorkAdmissionCloseException(), stack);
    } finally {
      _recoveryWait = null;
    }
  }

  void open(LocalDataIdentity identity) {
    if (_closeFuture != null && (!_closeCompleted || _closeFailed)) {
      AppLogger.instance.event(
        LogEvents.storageLocalDataAdmissionReopenBlocked,
        fields: {'closeFailed': LogValue.flag(_closeFailed)},
      );
      throw const LocalDataWorkAdmissionCloseException();
    }
    if (_activeRegistrations != 0) {
      throw StateError('Cannot reopen local data work admission while active');
    }
    _closeFuture = null;
    _closeCompleted = false;
    _identity = identity;
    _isOpen = true;
    _opened?.complete();
    _opened = null;
  }

  void _release() {
    if (_activeRegistrations == 0) {
      throw StateError('Local data work admission lease released twice');
    }
    _activeRegistrations--;
    if (_activeRegistrations == 0) {
      _idle?.complete();
      _idle = null;
    }
  }
}

final localDataWorkAdmissionBarrierProvider =
    Provider<LocalDataWorkAdmissionBarrier>((ref) {
      final barrier = LocalDataWorkAdmissionBarrier(
        ref.read(localDataIdentityProvider),
      );
      ref.onDispose(barrier.closeAndWait);
      return barrier;
    });
