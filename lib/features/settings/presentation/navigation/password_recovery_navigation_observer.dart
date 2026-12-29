// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers/password_recovery_provider.dart';

/// Owns recovery Back at each actual route, including imperative modal routes.
/// Known routes remain tracked while recovery is absent; PopEntries do not.
class PasswordRecoveryNavigationObserver extends NavigatorObserver {
  final _routes = <ModalRoute<dynamic>>{};
  final _entries = <ModalRoute<dynamic>, _RecoveryPopEntry>{};
  PasswordRecoveryFormAuthority? _owner;
  Future<bool> Function()? _dismiss;
  bool _visible = false;
  bool _busy = false;
  bool _disposed = false;
  int _revision = 0;

  /// Projects categorical form state without retaining callback or secret data.
  void update({
    required bool visible,
    required PasswordRecoveryFormAuthority? owner,
    required bool busy,
    required Future<bool> Function() dismiss,
  }) {
    if (_disposed) return;
    if (_visible != visible || !identical(_owner, owner)) {
      _revision++;
      _unregisterAll();
    }
    _visible = visible;
    _owner = owner;
    _busy = busy;
    _dismiss = dismiss;
    if (visible) {
      for (final route in _routes) {
        _register(route);
      }
    }
  }

  void _remember(Route<dynamic> route) {
    // GoRouter forwards shell events to root observers. Only this observer's
    // actual Navigator owns registration, so forwarded events cannot duplicate it.
    if (_disposed ||
        route.navigator != navigator ||
        route is! ModalRoute<dynamic>) {
      return;
    }
    _routes.add(route);
    if (_visible) _register(route);
  }

  void _register(ModalRoute<dynamic> route) {
    if (_entries.containsKey(route)) return;
    final entry = _RecoveryPopEntry(this, route, _owner, _revision);
    _entries[route] = entry;
    route.registerPopEntry(entry);
  }

  void _forget(Route<dynamic>? route) {
    if (route == null) return;
    _routes.remove(route);
    final entry = _entries.remove(route);
    if (entry != null) entry.retire();
  }

  void _unregisterAll() {
    final entries = _entries.values.toList();
    _entries.clear();
    for (final entry in entries) {
      entry.retire();
    }
  }

  void _onAttempt(_RecoveryPopEntry entry, bool didPop) {
    if (didPop ||
        _disposed ||
        !_visible ||
        _busy ||
        entry.retired ||
        entry.revision != _revision ||
        entry.owner == null ||
        !identical(entry.owner, _owner) ||
        !identical(_entries[entry.route], entry) ||
        entry.route.navigator != navigator ||
        !entry.route.isCurrent) {
      return;
    }
    // Fence repeated events synchronously. The controller retains and reports
    // the actual service dismissal; no route is popped by this callback.
    _busy = true;
    // Controller.dismiss catches and reports the service failure before settling.
    unawaited(_dismiss?.call().then<void>((_) {}));
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remember(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _forget(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _forget(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _forget(oldRoute);
    if (newRoute != null) _remember(newRoute);
  }

  /// Fences stale callbacks before unregistering all actual route notifiers.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _revision++;
    _unregisterAll();
    _routes.clear();
    _owner = null;
    _dismiss = null;
  }
}

final class _RecoveryPopEntry extends PopEntry<Object?> {
  _RecoveryPopEntry(this.observer, this.route, this.owner, this.revision);
  final PasswordRecoveryNavigationObserver observer;
  final ModalRoute<dynamic> route;
  final PasswordRecoveryFormAuthority? owner;
  final int revision;
  bool retired = false;

  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(false);

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) =>
      observer._onAttempt(this, didPop);

  void retire() {
    if (retired) return;
    retired = true;
    route.unregisterPopEntry(this);
    canPopNotifier.dispose();
  }
}

/// One router owns the root and its two shell observers and their subscriptions.
List<PasswordRecoveryNavigationObserver> createRecoveryNavigationObservers(
  Ref ref,
) {
  final observers = List.generate(
    3,
    (_) => PasswordRecoveryNavigationObserver(),
  );
  ProviderSubscription<PasswordRecoveryFormAuthority?>? ownerSubscription;
  ProviderSubscription<PasswordRecoveryFormState>? stateSubscription;
  var disposed = false;

  Future<bool> dismiss() {
    if (disposed || !ref.mounted) return Future.value(false);
    return ref.read(passwordRecoveryControllerProvider.notifier).dismiss();
  }

  void sync() {
    if (disposed || !ref.mounted) return;
    final visible = ref.read(passwordRecoveryVisibleProvider);
    final owner = visible ? ref.read(passwordRecoveryAuthorityProvider) : null;
    final busy = visible && ref.read(passwordRecoveryControllerProvider).busy;
    for (final observer in observers) {
      observer.update(
        visible: visible,
        owner: owner,
        busy: busy,
        dismiss: dismiss,
      );
    }
  }

  final visibleSubscription = ref.listen(passwordRecoveryVisibleProvider, (
    _,
    visible,
  ) {
    if (disposed) return;
    if (visible) {
      ownerSubscription ??= ref.listen(
        passwordRecoveryAuthorityProvider,
        (_, _) => sync(),
      );
      stateSubscription ??= ref.listen(
        passwordRecoveryControllerProvider,
        (_, _) => sync(),
      );
    }
    sync();
    if (!visible) {
      ownerSubscription?.close();
      ownerSubscription = null;
      stateSubscription?.close();
      stateSubscription = null;
    }
  }, fireImmediately: true);

  ref.onDispose(() {
    disposed = true;
    for (final observer in observers) {
      observer.dispose();
    }
    visibleSubscription.close();
    ownerSubscription?.close();
    stateSubscription?.close();
  });
  return observers;
}
