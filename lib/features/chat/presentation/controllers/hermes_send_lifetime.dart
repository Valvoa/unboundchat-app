// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

@immutable
final class HermesSendSettlement {
  const HermesSendSettlement.accepted() : error = null;

  const HermesSendSettlement.failed(this.error);

  final Object? error;

  bool get accepted => error == null;
}

final class HermesSendAttempt {
  HermesSendAttempt._({
    required Object accountIdentity,
    required Object uiOwner,
    required String text,
    required int? replyTargetLocalMessageId,
    required this.composerRevision,
    required this.interactionRevision,
  }) : _accountIdentity = accountIdentity,
       _uiOwner = uiOwner,
       _text = text,
       _replyTargetLocalMessageId = replyTargetLocalMessageId;

  Object? _accountIdentity;
  Object? _uiOwner;
  final int composerRevision;
  final int interactionRevision;
  String? _text;
  int? _replyTargetLocalMessageId;
  bool timedOut = false;
  void Function(HermesSendAttempt attempt, HermesSendSettlement settlement)?
  _onSettled;

  bool matchesPayload(String text, int? replyTargetLocalMessageId) =>
      _text == text && _replyTargetLocalMessageId == replyTargetLocalMessageId;

  Object get accountIdentity => _accountIdentity!;

  Object get uiOwner => _uiOwner!;

  bool ownsIntent({
    required String text,
    required int? replyTargetLocalMessageId,
    required int composerRevision,
    required int interactionRevision,
  }) =>
      _text == text &&
      _replyTargetLocalMessageId == replyTargetLocalMessageId &&
      this.composerRevision == composerRevision &&
      this.interactionRevision == interactionRevision;

  void _detach() {
    _onSettled = null;
    _uiOwner = null;
  }

  void _scrub() {
    _onSettled = null;
    _accountIdentity = null;
    _uiOwner = null;
    _text = null;
    _replyTargetLocalMessageId = null;
  }

  @visibleForTesting
  bool get debugRetainsPayload => _text != null;

  @visibleForTesting
  bool get debugHasAttachedCallback => _onSettled != null;

  @visibleForTesting
  bool get debugRetainsUiOwner => _uiOwner != null;
}

/// Owns duplicate keys and detachable UI callbacks for queued sends.
///
/// A same-account repository rebuild detaches the old UI callback but keeps the
/// duplicate key until the original operation settles. Account exit and route
/// disposal erase every UI-owned payload and callback immediately.
final class HermesSendLifetime {
  HermesSendLifetime({
    required Object accountIdentity,
    void Function()? onOutstandingChanged,
  }) : _accountIdentity = accountIdentity,
       _onOutstandingChanged = onOutstandingChanged;

  Object _accountIdentity;
  void Function()? _onOutstandingChanged;
  final List<HermesSendAttempt> _attempts = <HermesSendAttempt>[];
  bool _disposed = false;

  HermesSendAttempt begin({
    required Object uiOwner,
    required String text,
    required int? replyTargetLocalMessageId,
    required int composerRevision,
    required int interactionRevision,
  }) {
    if (_disposed) throw StateError('Hermes send lifetime is disposed');
    final attempt = HermesSendAttempt._(
      accountIdentity: _accountIdentity,
      uiOwner: uiOwner,
      text: text,
      replyTargetLocalMessageId: replyTargetLocalMessageId,
      composerRevision: composerRevision,
      interactionRevision: interactionRevision,
    );
    _attempts.add(attempt);
    return attempt;
  }

  Future<HermesSendSettlement> track(
    HermesSendAttempt attempt,
    Future<HermesSendSettlement> settlement, {
    required void Function(
      HermesSendAttempt attempt,
      HermesSendSettlement settlement,
    )
    onSettled,
  }) {
    if (!_attempts.contains(attempt)) {
      throw StateError('Hermes send attempt is not owned by this lifetime');
    }
    attempt._onSettled = onSettled;
    return settlement.then((outcome) {
      final wasOwned = _attempts.remove(attempt);
      final callback = attempt._onSettled;
      attempt._onSettled = null;
      if (wasOwned && callback != null) callback(attempt, outcome);
      attempt._scrub();
      if (wasOwned) _onOutstandingChanged?.call();
      return outcome;
    });
  }

  bool hasOutstandingPayload(String text, int? replyTargetLocalMessageId) =>
      _attempts.any(
        (attempt) => attempt.matchesPayload(text, replyTargetLocalMessageId),
      );

  void markTimedOut(HermesSendAttempt attempt) {
    if (_attempts.contains(attempt)) attempt.timedOut = true;
  }

  void detachUiOwner(Object uiOwner) {
    for (final attempt in _attempts) {
      if (identical(attempt._uiOwner, uiOwner)) attempt._detach();
    }
  }

  void replaceAccount(Object accountIdentity) {
    if (_accountIdentity == accountIdentity) return;
    _accountIdentity = accountIdentity;
    _eraseAttempts();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _eraseAttempts();
    _onOutstandingChanged = null;
  }

  void _eraseAttempts() {
    for (final attempt in _attempts) {
      attempt._scrub();
    }
    _attempts.clear();
  }

  @visibleForTesting
  int get debugOutstandingCount => _attempts.length;

  @visibleForTesting
  int get debugRetainedPayloadCount =>
      _attempts.where((attempt) => attempt.debugRetainsPayload).length;

  @visibleForTesting
  int get debugAttachedCallbackCount =>
      _attempts.where((attempt) => attempt.debugHasAttachedCallback).length;
}

final class _HermesSendContinuation<T> {
  _HermesSendContinuation({required this.uiOwner, required this.onValue});

  Object? uiOwner;
  void Function(T value)? onValue;

  void detach() {
    uiOwner = null;
    onValue = null;
  }
}

/// Keeps route success work detachable from the repository's future.
final class HermesSendContinuationRegistry {
  final Set<_HermesSendContinuation<Object?>> _continuations =
      <_HermesSendContinuation<Object?>>{};
  bool _disposed = false;

  Future<T> track<T>(
    Future<T> operation, {
    required Object uiOwner,
    required void Function(T value) onValue,
  }) {
    if (_disposed) {
      throw StateError('Hermes send continuation registry is disposed');
    }
    final continuation = _HermesSendContinuation<T>(
      uiOwner: uiOwner,
      onValue: onValue,
    );
    _continuations.add(continuation as _HermesSendContinuation<Object?>);
    return operation.then<T>(
      (value) {
        _continuations.remove(continuation);
        final callback = continuation.onValue;
        continuation.detach();
        callback?.call(value);
        return value;
      },
      onError: (Object error, StackTrace stackTrace) {
        _continuations.remove(continuation);
        continuation.detach();
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }

  void detachUiOwner(Object uiOwner) {
    for (final continuation in _continuations) {
      if (identical(continuation.uiOwner, uiOwner)) continuation.detach();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final continuation in _continuations) {
      continuation.detach();
    }
    _continuations.clear();
  }

  @visibleForTesting
  int get debugAttachedCallbackCount => _continuations
      .where((continuation) => continuation.onValue != null)
      .length;

  @visibleForTesting
  int get debugRetainedOwnerCount => _continuations
      .where((continuation) => continuation.uiOwner != null)
      .length;
}
