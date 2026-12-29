// SPDX-License-Identifier: MIT
import 'dart:async';

/// The operation-local owner of one already-admitted code RPC.
///
/// Only the real dispatcher permission observer may report a human wait.
/// JavaScript arguments and preview categories never supply this authority.
final class OwnedCodeRpcOwner {
  OwnedCodeRpcOwner({
    required this.id,
    required bool Function() isLive,
    required void Function(int sequence, bool waiting) onPermissionWait,
  }) : _isLive = isLive,
       _onPermissionWait = onPermissionWait {
    if (id < 1 || id > 50) throw ArgumentError.value(id, 'id');
  }

  static final Object _zoneKey = Object();
  static OwnedCodeRpcOwner? get current =>
      Zone.current[_zoneKey] as OwnedCodeRpcOwner?;

  final int id;
  final bool Function() _isLive;
  final void Function(int sequence, bool waiting) _onPermissionWait;
  bool _waiting = false;
  bool _retired = false;
  bool _entered = false;
  int _sequence = 0;

  bool get waiting => !_retired && _waiting;

  /// Binds the original owner across actual asynchronous dispatcher work.
  Future<T> run<T>(Future<T> Function() action) {
    if (_entered || _retired || !_isLive()) {
      return Future<T>.error(StateError('Code RPC owner already used'));
    }
    _entered = true;
    return runZoned(() => Future<T>.sync(action), zoneValues: {_zoneKey: this});
  }

  /// Called inside the existing permission-wait observer, including its finally.
  void permissionWait(bool waiting) {
    if (_retired || (!_isLive() && waiting)) {
      throw StateError('Code RPC wait owner retired');
    }
    if (_waiting == waiting) return;
    // Revoke the local pause predicate before publishing or starting work.
    _waiting = waiting;
    _sequence++;
    _onPermissionWait(_sequence, waiting);
  }

  /// Retires this categorical owner, not the admitted effect's future.
  /// The adapter must independently join the original effect before release.
  void retire() {
    if (_retired) return;
    if (_waiting) permissionWait(false);
    _retired = true;
  }
}
