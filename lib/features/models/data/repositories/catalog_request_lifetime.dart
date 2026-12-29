// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/async/bounded.dart';
import '../../../../services/logging/log_events.dart';

/// Settles active catalog waits when their account or provider owner retires.
/// Completed requests release their registrations immediately, so a long-lived
/// catalog does not retain earlier refreshes. Transport results may arrive late;
/// the catalog's publication fence remains responsible for rejecting them.
final class CatalogRequestLifetime {
  final _pending = <void Function()>{};
  bool _retired = false;

  Future<T?> join<T>(
    Future<T?> Function() start, {
    required Duration within,
    required void Function(Object, Duration) reportError,
  }) async {
    if (_retired) return null;
    final cancelled = Completer<T?>();
    void cancel() => cancelled.complete(null);
    _pending.add(cancel);
    try {
      return await bounded(
        Future.any([Future<T?>.sync(start), cancelled.future]),
        within: within,
        onTimeout: LogEvents.modelCatalogProviderTimedOut,
        reportError: reportError,
      );
    } finally {
      _pending.remove(cancel);
    }
  }

  void dispose() {
    _retired = true;
    for (final cancel in _pending.toList()) {
      cancel();
    }
    _pending.clear();
  }
}
