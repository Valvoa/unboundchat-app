// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database.dart' show AppDatabase;
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/log_ref.dart' show logRefDigest;
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_management.dart';
import '../../services/logging/log_fields.dart';

/// What one "Remove from this device" decision did.
enum HermesDeviceRemovalOutcome { removed, cancelled, failed }

/// The full-length device-local digest of one removed Simple agent. The
/// partition namespace is a fixed-length hex digest, so two different ids
/// never share an input, whatever characters they contain.
String hermesRemovedAgentDigest(String namespace, String gatewayId) =>
    logRefDigest(
      '$namespace:$gatewayId',
      salt: 'unboundchat-removed-gateway:v1:',
      chars: 64,
    );

/// The Simple agents the person removed from this device, in one partition.
@immutable
final class HermesRemovedAgentMarks {
  const HermesRemovedAgentMarks._(this._namespace, this._digests);

  /// Guest, and a partition whose marks could not be read.
  static const none = HermesRemovedAgentMarks._(null, {});

  final String? _namespace;
  final Set<String> _digests;

  int get count => _digests.length;

  bool contains(String gatewayId) {
    final namespace = _namespace;
    return namespace != null &&
        _digests.isNotEmpty &&
        _digests.contains(hermesRemovedAgentDigest(namespace, gatewayId));
  }
}

/// One store per partition identity: it owns the in-memory set and the one
/// write queue, so two marks written at the same moment are both kept.
final hermesRemovedAgentsStoreProvider = Provider<HermesRemovedAgentsStore>((
  ref,
) {
  final identity = ref.watch(localDataIdentityProvider);
  var active = true;
  final store = HermesRemovedAgentsStore(
    identity: identity,
    preferences: identity.isGuest
        ? null
        : ref.watch(localDataPreferencesProvider(identity)),
    isCurrent: () =>
        active &&
        ref.mounted &&
        ref.read(localDataIdentityProvider) == identity &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready,
  );
  ref.onDispose(() {
    active = false;
    store._dispose();
  });
  return store;
});

/// The current partition's marks. A failed read resolves to no marks: the
/// store reports it, and every agent stays as slice A shows it.
final hermesRemovedAgentsProvider =
    AsyncNotifierProvider<HermesRemovedAgents, HermesRemovedAgentMarks>(
      HermesRemovedAgents.new,
    );

final class HermesRemovedAgents extends AsyncNotifier<HermesRemovedAgentMarks> {
  @override
  Future<HermesRemovedAgentMarks> build() {
    final store = ref.watch(hermesRemovedAgentsStoreProvider);
    // A write publishes the in-memory set: no reload, so no list blanks.
    final changes = store._changes.stream.listen((marks) {
      if (ref.mounted) state = AsyncData(marks);
    });
    ref.onDispose(changes.cancel);
    return store.load();
  }
}

/// Device-local marks under one partition preference. They are erased with
/// the account and are not part of a backup. Guest has none and never writes.
final class HermesRemovedAgentsStore {
  HermesRemovedAgentsStore({
    required this.identity,
    required Future<LocalDataPreferences>? preferences,
    required bool Function() isCurrent,
  }) : _preferences = preferences,
       _isCurrent = isCurrent;

  static const storageKey = 'hermes_removed_gateways_v1';
  static final _digestShape = RegExp(r'^[0-9a-f]{64}$');

  final LocalDataIdentity identity;
  final Future<LocalDataPreferences>? _preferences;
  final bool Function() _isCurrent;
  final _changes = StreamController<HermesRemovedAgentMarks>.broadcast(
    sync: true,
  );
  Future<HermesRemovedAgentMarks>? _loaded;
  Future<void> _tail = Future.value();

  /// Whether this store still belongs to the ready current partition.
  bool get isCurrent => _isCurrent();

  Future<HermesRemovedAgentMarks> load() => _loaded ??= _load();

  Future<HermesRemovedAgentMarks> _load() async {
    final preferences = _preferences;
    if (preferences == null) return HermesRemovedAgentMarks.none;
    final watch = Stopwatch()..start();
    try {
      return _marks(_read(await preferences));
      // log-hygiene: ignore reported by recordHermesDeviceRemovalFailure below
    } catch (error) {
      recordHermesDeviceRemovalFailure('marks_load_failed', error, watch);
      return HermesRemovedAgentMarks.none;
    }
  }

  /// Marks [gatewayId] removed. [stillRemovable] is checked in the queue right
  /// before the write, so a connect that lands first wins. Returns null when
  /// nothing was written because the decision no longer holds.
  Future<HermesRemovedAgentMarks?> mark(
    String gatewayId, {
    required bool Function() stillRemovable,
  }) => _enqueue(() async {
    final preferences = _preferences;
    if (preferences == null) {
      throw StateError('Guest has no removed agents');
    }
    final resolved = await preferences;
    if (!stillRemovable() || !_isCurrent()) return null;
    final digests = _read(resolved);
    if (digests.add(hermesRemovedAgentDigest(identity.namespace!, gatewayId))) {
      await _write(resolved, digests);
    }
    return _publish(digests);
  });

  /// Clears the marks of agents the relay reports connected again.
  Future<void> clearReconnected(Iterable<String> gatewayIds) {
    final preferences = _preferences;
    if (preferences == null) return Future.value();
    final ids = gatewayIds.toSet();
    return _enqueue(() async {
      final watch = Stopwatch()..start();
      try {
        final resolved = await preferences;
        if (!_isCurrent()) return;
        final digests = _read(resolved);
        final cleared = {
          for (final id in ids)
            hermesRemovedAgentDigest(identity.namespace!, id),
        }.intersection(digests);
        if (cleared.isEmpty) return;
        digests.removeAll(cleared);
        await _write(resolved, digests);
        _publish(digests);
        recordHermesDeviceRemoval(
          'shown',
          reason: 'connected',
          watch: watch,
          markCount: digests.length,
          changedCount: cleared.length,
        );
        // log-hygiene: ignore reported by recordHermesDeviceRemovalFailure below
      } catch (error) {
        recordHermesDeviceRemovalFailure('clear_failed', error, watch);
      }
    });
  }

  Future<T> _enqueue<T>(Future<T> Function() work) {
    final next = _tail.then((_) => work());
    // log-hygiene: ignore the caller receives this failure through `next`
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Set<String> _read(LocalDataPreferences preferences) => {
    for (final digest in preferences.getStringList(storageKey) ?? const [])
      if (_digestShape.hasMatch(digest)) digest,
  };

  Future<void> _write(
    LocalDataPreferences preferences,
    Set<String> digests,
  ) async {
    final saved = digests.isEmpty
        ? await preferences.remove(storageKey)
        : await preferences.setStringList(storageKey, digests.toList()..sort());
    if (!saved) throw StateError('Removed agents preference write refused');
  }

  HermesRemovedAgentMarks _marks(Set<String> digests) => digests.isEmpty
      ? HermesRemovedAgentMarks.none
      : HermesRemovedAgentMarks._(
          identity.namespace,
          Set.unmodifiable(digests),
        );

  HermesRemovedAgentMarks _publish(Set<String> digests) {
    final marks = _marks(digests);
    _loaded = Future.value(marks);
    if (!_changes.isClosed) _changes.add(marks);
    return marks;
  }

  void _dispose() => unawaited(_changes.close());
}

/// The local authority one removal decision belongs to: the partition
/// identity, its marks store and its database, captured before the dialog.
final class HermesDeviceRemovalScope {
  HermesDeviceRemovalScope({
    required this.gatewayId,
    required this.entry,
    required this.store,
    required this.database,
  });

  final String gatewayId;

  /// Where the person chose Remove: `section` or `card`.
  final String entry;
  final HermesRemovedAgentsStore store;
  final AppDatabase database;
}

/// One confirmed or cancelled removal decision, with its single event.
/// [scopeIsCurrent] is the captured partition; [stillRemovable] is checked at
/// confirm and again in the store's queue right before the write.
Future<HermesDeviceRemovalOutcome> runHermesDeviceRemoval(
  HermesDeviceRemovalScope scope, {
  required bool confirmed,
  required bool Function() scopeIsCurrent,
  required bool Function() stillRemovable,
}) async {
  final watch = Stopwatch()..start();
  HermesDeviceRemovalOutcome cancelled(String reason) {
    recordHermesDeviceRemoval(
      HermesDeviceRemovalOutcome.cancelled.name,
      reason: reason,
      watch: watch,
      entry: scope.entry,
    );
    return HermesDeviceRemovalOutcome.cancelled;
  }

  if (!confirmed) return cancelled('person');
  if (!scopeIsCurrent()) return cancelled('scope_changed');
  if (!stillRemovable()) return cancelled('not_removable');
  var scopeHeld = true;
  final HermesRemovedAgentMarks? marks;
  try {
    marks = await scope.store.mark(
      scope.gatewayId,
      stillRemovable: () {
        scopeHeld = scopeIsCurrent();
        return scopeHeld && stillRemovable();
      },
    );
    // log-hygiene: ignore the failure is reported once just below, with its outcome
  } catch (error) {
    recordHermesDeviceRemovalFailure(
      'write_failed',
      error,
      watch,
      entry: scope.entry,
    );
    return HermesDeviceRemovalOutcome.failed;
  }
  if (marks == null) {
    return cancelled(scopeHeld ? 'not_removable' : 'scope_changed');
  }
  recordHermesDeviceRemoval(
    HermesDeviceRemovalOutcome.removed.name,
    reason: 'person',
    watch: watch,
    entry: scope.entry,
    markCount: marks.count,
  );
  return HermesDeviceRemovalOutcome.removed;
}

/// Content-free evidence of one removal decision or of a mark coming off.
void recordHermesDeviceRemoval(
  String outcome, {
  required String reason,
  required Stopwatch watch,
  String? entry,
  int? markCount,
  int? changedCount,
}) {
  recordHermesManagementEvent(
    LogEvents.uiHermesDeviceRemovalObserved,
    fields: {
      'outcome': LogValue.token(outcome),
      'reason': LogValue.token(reason),
      if (entry != null) 'entry': LogValue.token(entry),
      if (markCount != null) 'markCount': LogValue.count(markCount),
      if (changedCount != null) 'changedCount': LogValue.count(changedCount),
      'durationMs': LogValue.elapsed(watch.elapsed),
    },
  );
}

void recordHermesDeviceRemovalFailure(
  String reason,
  Object error,
  Stopwatch watch, {
  String? entry,
}) {
  recordHermesManagementEvent(
    LogEvents.uiHermesDeviceRemovalFailed,
    fields: {
      'outcome': LogValue.name(HermesDeviceRemovalOutcome.failed),
      'reason': LogValue.token(reason),
      if (entry != null) 'entry': LogValue.token(entry),
      'durationMs': LogValue.elapsed(watch.elapsed),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.hermesDeviceRemovalFailed),
    },
  );
}
