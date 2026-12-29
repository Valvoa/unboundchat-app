// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../../services/hermes/hermes_e2e_gateway_store.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_management.dart';
import '../../services/logging/log_fields.dart';
import 'hermes_management_repository.dart';

/// Saved transcript rows are not authority to expose a Simple-mode agent.
/// Use the same protected retirement/migration fence as the engine catalog.
Future<Set<String>> hermesManagementVisibleGatewayIds(
  HermesE2eGatewayStore store,
  Iterable<String> gatewayIds, {
  bool Function()? isCurrent,
}) async {
  final candidates = gatewayIds.toSet();
  if (candidates.isEmpty) {
    // Protected pins can predate saved transcripts on this installation.
    await store.bindingMigrations?.associations(store);
    return {};
  }
  final watch = Stopwatch()..start();
  final diagnostics = _diagnosticWindows[store] ??=
      _VisibilityDiagnosticWindow();
  diagnostics.states.removeWhere((id, _) => !candidates.contains(id));
  final suppressed = diagnostics.take();
  final report = suppressed != null;
  if (report) {
    recordHermesManagementEvent(
      LogEvents.apiHermesManagementStarted,
      fields: {
        'stage': LogValue.token('agent_visibility'),
        'gatewayCount': LogValue.count(candidates.length),
        'suppressedCount': LogValue.count(suppressed),
      },
    );
  }
  bool superseded() {
    if (isCurrent?.call() != false) return false;
    if (report) {
      recordHermesManagementEvent(
        LogEvents.apiHermesManagementObserved,
        fields: {
          'stage': LogValue.token('agent_visibility'),
          'reason': LogValue.token('superseded'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
    return true;
  }

  try {
    final encrypted = await store.gateways();
    if (superseded()) return {};
    final registry = store.bindingMigrations;
    final associations = await registry?.associations(store);
    if (superseded()) return {};
    final visible = <String>{};
    void observe(
      String id, {
      required String mode,
      required String bindingState,
      required bool included,
      String? legacySource,
      Object? error,
    }) {
      final state = (mode, bindingState, included, legacySource);
      final changed = diagnostics.states[id] != state;
      diagnostics.states[id] = state;
      // State changes bypass sampling; identical polls remain bounded.
      if (!report && !changed) return;
      recordHermesManagementEvent(
        LogEvents.apiHermesManagementObserved,
        fields: {
          'stage': LogValue.token('agent_visibility'),
          'gatewayRef': LogValue.ref(LogRef.gateway(id)),
          'mode': LogValue.token(mode),
          'bindingState': LogValue.token(bindingState),
          'included': LogValue.flag(included),
          if (legacySource != null)
            'legacySourceRef': LogValue.ref(LogRef.gateway(legacySource)),
          if (error != null) ...{
            'reason': LogValue.token('downgrade_refused'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentSelectionUnavailable,
            ),
          },
        },
      );
    }

    for (final id in candidates) {
      if (superseded()) return {};
      if (encrypted.containsKey(id)) {
        observe(
          id,
          mode: 'e2e_v1',
          bindingState: 'encrypted_pinned',
          included: true,
          legacySource: encrypted[id]['legacySource'] as String?,
        );
        visible.add(id);
        continue;
      }
      final replacement = associations?[id];
      if (replacement != null && encrypted.containsKey(replacement)) {
        observe(
          id,
          mode: 'legacy_blocked',
          bindingState: 'migrated_source_remote',
          included: false,
          legacySource: replacement,
        );
        continue;
      }
      try {
        await store.requireLegacy(id);
        if (superseded()) return {};
        observe(
          id,
          mode: 'legacy',
          bindingState: 'legacy_allowed',
          included: true,
        );
        visible.add(id);
      } on FormatException catch (error) {
        if (error.message != 'downgrade_refused') rethrow;
        final migrated = encrypted.values.any(
          (row) => row['legacySource'] == id,
        );
        // Registry uncertainty or retraction restores list visibility. The
        // protected transport fence remains intact for every routing consumer.
        if (migrated && registry != null) {
          observe(
            id,
            mode: 'legacy',
            bindingState: associations == null
                ? 'registry_unavailable'
                : 'migration_inactive',
            included: true,
          );
          visible.add(id);
          continue;
        }
        observe(
          id,
          mode: 'legacy_blocked',
          bindingState: migrated ? 'migrated_source' : 'retired_or_blocked',
          included: false,
          error: error,
        );
      }
    }
    if (superseded()) return {};
    if (report) {
      recordHermesManagementEvent(
        LogEvents.apiHermesManagementOk,
        fields: {
          'stage': LogValue.token('agent_visibility'),
          'gatewayCount': LogValue.count(visible.length),
          'excludedCount': LogValue.count(candidates.length - visible.length),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
    return visible;
  } on Object catch (error) {
    recordHermesManagementEvent(
      LogEvents.apiHermesManagementDegraded,
      fields: {
        'stage': LogValue.token('agent_visibility'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.agentSelectionUnavailable),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
    rethrow;
  }
}

// The window follows the store/account lifetime, including provider rebuilds.
// Unexpected read failures always report, even inside a sampled-out refresh.
final _diagnosticWindows = Expando<_VisibilityDiagnosticWindow>();

class _VisibilityDiagnosticWindow {
  final states = <String, (String, String, bool, String?)>{};
  final _clock = Stopwatch();
  var _suppressed = 0;

  int? take() {
    if (_clock.isRunning && _clock.elapsed < const Duration(minutes: 1)) {
      _suppressed++;
      return null;
    }
    final suppressed = _suppressed;
    _suppressed = 0;
    _clock
      ..reset()
      ..start();
    return suppressed;
  }
}

/// Compare before protected I/O; retain only the newest pending snapshot.
/// Protected reads cannot be interrupted, so obsolete work stops at the next
/// await boundary and never publishes. Genuine changes have no debounce delay.
Stream<HermesCachedManagementTopology> watchHermesManagementVisibility(
  HermesE2eGatewayStore store,
  Stream<HermesCachedManagementTopology> topologies, {
  Duration registryRefreshInterval = const Duration(minutes: 1),
}) => Stream.multi((sink) {
  var generation = 0;
  var active = true;
  var running = false;
  var done = false;
  HermesCachedManagementTopology? latest;
  HermesCachedManagementTopology? currentTopology;
  Timer? registryRefresh;

  void closeIfDone() {
    if (active && done && !running) {
      registryRefresh?.cancel();
      sink.close();
    }
  }

  Future<void> project() async {
    if (running) return;
    running = true;
    while (active && latest != null) {
      final topology = latest!;
      latest = null;
      final revision = generation;
      bool isCurrent() => active && revision == generation;
      try {
        final visible = await hermesManagementVisibleGatewayIds(
          store,
          topology.knownGatewayIds,
          isCurrent: isCurrent,
        );
        if (!isCurrent()) continue;
        sink.add(
          HermesCachedManagementTopology(
            topology.gateways
                .where((gateway) => visible.contains(gateway.gatewayId))
                .toList(growable: false),
            knownGatewayIds: topology.knownGatewayIds,
            excludedGatewayIds: {
              ...topology.excludedGatewayIds,
              ...topology.knownGatewayIds.difference(visible),
            },
          ),
        );
        // log-hygiene: ignore hermesManagementVisibleGatewayIds reports failures before propagation.
      } on Object catch (error, stack) {
        // The visibility reader diagnoses protected-read failures, including
        // superseded reads. The controller owns the visible cache error state.
        if (isCurrent()) sink.addError(error, stack);
      }
    }
    running = false;
    closeIfDone();
  }

  final subscription = topologies.distinct().listen(
    (topology) {
      currentTopology = topology;
      latest = topology;
      generation++;
      unawaited(project());
    },
    // The management controller diagnoses repository stream errors.
    onError: (Object error, StackTrace stack) {
      generation++;
      currentTopology = null;
      latest = null;
      sink.addError(error, stack);
    },
    onDone: () {
      done = true;
      closeIfDone();
    },
  );
  // Registry retraction/unavailability can change without any transcript or
  // SQL topology write. Keep one refresh owner per cached projection and never
  // queue another poll while its bounded read is still running.
  if (store.bindingMigrations != null) {
    registryRefresh = Timer.periodic(registryRefreshInterval, (_) {
      if (!active || done || running || currentTopology == null) return;
      latest = currentTopology;
      generation++;
      unawaited(project());
    });
  }
  sink.onCancel = () {
    registryRefresh?.cancel();
    active = false;
    latest = null;
    return subscription.cancel();
  };
});
