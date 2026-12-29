// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/analytics/process_exit_reasons.dart';
import '../../services/logging/log_events.dart';
import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../local_data/local_data_identity.dart';
import '../local_data/local_data_partition_controller.dart';

/// Null on platforms that cannot prove the previous process's exit reason.
final chatRouteExitReasonSourceProvider = Provider<ProcessExitReasonSource?>(
  (_) =>
      Platform.isAndroid ? const MethodChannelProcessExitReasonSource() : null,
);

/// Survives Navigator disposal during account/partition transitions.
final backgroundChatStoreProvider = Provider<BackgroundChatStore>((ref) {
  final store = BackgroundChatStore(
    ref.read(chatRouteExitReasonSourceProvider),
  );
  ref.listen(localDataIdentityProvider, (_, _) => store.clear());
  ref.listen(localDataPartitionControllerProvider, (previous, current) {
    if (previous != null && !identical(previous, current)) store.clear();
  });
  return store;
});

/// Only private route metadata; never a URL, search query or account ID.
class BackgroundChatRecord {
  const BackgroundChatRecord(this.chatId, this.namespace, this.savedAtMs);

  final int chatId;
  final String namespace;
  final int savedAtMs;
}

/// One cold-start claim, plus ordered background writes and clears.
class BackgroundChatStore {
  BackgroundChatStore(this._exits);

  static const preferenceKey = 'background_chat_route_v1';
  static const maxAge = Duration(hours: 12);
  final ProcessExitReasonSource? _exits;
  Future<void> _writes = Future<void>.value();
  bool _claimed = false;
  int revision = 0;
  final _coveredNavigators = <NavigatorObserver>{};

  bool get hasOtherScreen => _coveredNavigators.isNotEmpty;

  Future<void> _enqueue(Future<void> Function(SharedPreferences) action) {
    // Keep the actual writes ordered even if the caller's time budget expires.
    // A late save must never land after a newer clear.
    _writes = _writes.then((_) async {
      final settled = Completer<void>();
      final operation = Future<void>.sync(() async {
        final preferences = await SharedPreferences.getInstance();
        await action(preferences);
      }).whenComplete(settled.complete);
      unawaited(
        boundedOr<void>(
          operation,
          fallback: null,
          within: InteractionBudgets.storage,
          onFailure: LogEvents.uiNavigationRedirectDegraded,
        ),
      );
      await settled.future;
    });
    return _writes;
  }

  void save(BackgroundChatRecord record) {
    unawaited(
      _enqueue((preferences) async {
        final saved = await preferences.setStringList(preferenceKey, [
          record.chatId.toString(),
          record.namespace,
          record.savedAtMs.toString(),
        ]);
        if (!saved) throw StateError('Background chat save was not confirmed');
      }),
    );
  }

  void clear({bool cancelClaim = true}) {
    if (cancelClaim) revision++;
    unawaited(
      _enqueue((preferences) async {
        final removed = await preferences.remove(preferenceKey);
        if (!removed) {
          throw StateError('Background chat clear was not confirmed');
        }
      }),
    );
  }

  /// Consumes the old record before awaiting any row or exit-reason read.
  Future<BackgroundChatRecord?> claim() async {
    if (_claimed || _exits == null) return null;
    _claimed = true;
    final generation = revision;
    return boundedOr<BackgroundChatRecord?>(
      Future<BackgroundChatRecord?>.sync(() async {
        List<String>? fields;
        await _enqueue((preferences) async {
          final previous = preferences.getStringList(preferenceKey);
          final removed = await preferences.remove(preferenceKey);
          if (removed) fields = previous;
        });
        final snapshot = fields;
        if (snapshot == null || snapshot.length != 3) return null;
        final id = int.tryParse(snapshot[0]);
        final saved = int.tryParse(snapshot[2]);
        final now = DateTime.now().millisecondsSinceEpoch;
        if (id == null ||
            id <= 0 ||
            saved == null ||
            saved > now ||
            now - saved > maxAge.inMilliseconds) {
          return null;
        }
        final exits = await _exits.recentSince(saved);
        if (generation != revision || exits == null || exits.isEmpty) {
          return null;
        }
        // Do not skip a newer user stop/crash to find an older eligible kill.
        final latest = exits.reduce(
          (a, b) => a.timestampMs >= b.timestampMs ? a : b,
        );
        if (latest.timestampMs <= saved ||
            latest.timestampMs > DateTime.now().millisecondsSinceEpoch ||
            !_backgroundSystemKill(latest)) {
          return null;
        }
        return BackgroundChatRecord(id, snapshot[1], saved);
      }),
      fallback: null,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.uiNavigationRedirectDegraded,
    );
  }

  void cover(NavigatorObserver observer, bool covered) {
    if (covered) {
      _coveredNavigators.add(observer);
      clear();
    } else {
      _coveredNavigators.remove(observer);
    }
  }
}

bool _backgroundSystemKill(ProcessExitRecord exit) {
  if (isRequestedProcessStop(exit.reason) || isProcessExitCrash(exit.reason)) {
    return false;
  }
  if (!const {
    'cached',
    'gone',
    'service',
    'foreground_service',
    'cant_save_state',
    'top_sleeping',
  }.contains(exit.importance)) {
    return false;
  }
  return switch (exit.reason) {
    'low_memory' ||
    'other' ||
    'freezer' ||
    'dependency_died' ||
    'excessive_resource_usage' => true,
    // Other signals can be fatal faults that Android did not label a crash.
    'signaled' => exit.status == 9,
    _ => false,
  };
}

/// Also sees imperative full-screen pushes, which do not change GoRouter's URI.
class ChatRouteNavigationObserver extends NavigatorObserver {
  ChatRouteNavigationObserver(this.store);
  final BackgroundChatStore store;

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    store.cover(this, topRoute is PageRoute && topRoute.settings is! Page);
  }
}
