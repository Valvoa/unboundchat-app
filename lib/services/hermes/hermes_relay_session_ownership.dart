// SPDX-License-Identifier: MIT
import 'dart:async';

import 'hermes_relay_session.dart';

/// Serializes relay session ownership for a single account.
final class HermesRelaySessionOwnership {
  Future<void> _tail = Future<void>.value();
  final Set<HermesRelaySessionOwner> _owners = {};

  HermesRelaySessionOwner enqueue() {
    late final HermesRelaySessionOwner owner;
    owner = HermesRelaySessionOwner(
      _tail,
      onReleased: () => _owners.remove(owner),
    );
    _owners.add(owner);
    _tail = owner.released;
    return owner;
  }

  Future<void> stopAndDrain({required HermesSocketRetireCause cause}) async {
    while (_owners.isNotEmpty) {
      final owners = _owners.toList(growable: false);
      await Future.wait(owners.map((owner) => owner.dispose(cause: cause)));
    }
    await _tail;
  }
}

/// Owns a single slot in the account relay session queue.
final class HermesRelaySessionOwner {
  HermesRelaySessionOwner(this._predecessor, {required this.onReleased});

  final Future<void> _predecessor;
  final void Function() onReleased;
  final Completer<void> _released = Completer<void>();
  Future<void>? _disposeWork;
  HermesRelaySession? _session;
  bool _cancelled = false;
  bool _granted = false;

  Future<void> get released => _released.future;

  Future<bool> acquire(bool Function() isStillValid) async {
    await _predecessor;
    if (_cancelled || !isStillValid()) {
      _completeRelease();
      return false;
    }
    _granted = true;
    return true;
  }

  bool attach(HermesRelaySession session) {
    if (!_granted || _cancelled || _released.isCompleted) return false;
    _session = session;
    return true;
  }

  Future<void> disposeSession(
    HermesRelaySession session, {
    required HermesSocketRetireCause cause,
  }) async {
    await session.dispose(cause: cause);
    if (identical(_session, session)) _session = null;
  }

  Future<void> dispose({required HermesSocketRetireCause cause}) {
    final active = _disposeWork;
    if (active != null) return active;
    final work = _dispose(cause);
    _disposeWork = work;
    return work;
  }

  Future<void> _dispose(HermesSocketRetireCause cause) async {
    _cancelled = true;
    if (!_granted) await _predecessor;
    final session = _session;
    if (session != null) await session.dispose(cause: cause);
    _session = null;
    _completeRelease();
  }

  void _completeRelease() {
    if (_released.isCompleted) return;
    _released.complete();
    onReleased();
  }
}
