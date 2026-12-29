// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/database/database_provider.dart';
import '../../hermes/hermes_messenger_provider.dart';
import '../../hermes/drift_hermes_messenger_repository.dart';
import 'verified_engine_snapshot_diagnostics.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/hermes/hermes_relay_protocol.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'e2e_runtime_provider.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/e2e/agent_profile.dart';
import 'e2e_gateway_providers.dart';

export '../../../services/e2e/agent_profile.dart';

/// A separate stream avoids rebuilding the runtime when a profile changes.
final agentProfilesProvider = StreamProvider<Map<String, AgentProfile>>((ref) {
  final store = ref.watch(hermesE2eGatewayStoreProvider);
  return store.watchAgentProfiles().asyncMap((profiles) async {
    if (profiles.isNotEmpty) {
      final DriftHermesMessengerRepository repository;
      try {
        repository = ref.read(hermesE2eRepositoryProvider);
      } on Object catch (error) {
        // The authenticated profile stream is independent of presentation I/O.
        AppLogger.instance.event(
          LogEvents.apiAgentProfileFailed,
          fields: {
            'operation': LogValue.token('conversation_engine_snapshot'),
            'reason': LogValue.token('snapshot_store_failed'),
            'count': LogValue.count(profiles.length),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentEngineSnapshotStoreFailed,
            ),
          },
        );
        return profiles;
      }
      for (final entry in profiles.entries) {
        await repository.recordVerifiedAgentProfile(entry.key, entry.value);
      }
    }
    return profiles;
  });
});

/// Loading has no verified profile yet; protected-state errors stay errors and
/// must never enable the legacy Hermes capability defaults.
final cachedAgentProfilesProvider = Provider<Map<String, AgentProfile>>((ref) {
  final profiles = ref.watch(agentProfilesProvider);
  if (profiles.hasError) {
    Error.throwWithStackTrace(profiles.error!, profiles.stackTrace!);
  }
  return profiles.value ?? const {};
});

/// Absence preserves the pre-extension Hermes policy without changing routes.
final agentProfileProvider = Provider.family<AgentProfile, String>((ref, id) {
  return ref.watch(cachedAgentProfilesProvider)[id] ??
      AgentProfile.hermesDefaults;
});

/// Saved identity changes presentation only; send admission still uses live
/// profiles and protected routes. A live profile always supplies current policy.
final conversationAgentProfileProvider = StreamProvider.autoDispose
    .family<AgentProfile, (int, String?)>((ref, key) {
      final (conversationId, gatewayId) = key;
      final profiles = ref.watch(cachedAgentProfilesProvider);
      final live = profiles[gatewayId];
      final db = ref.watch(databaseProvider);
      final diagnostics = ref.watch(engineSnapshotDiagnosticsProvider);
      return (db.select(db.conversations)
            ..where((t) => t.id.equals(conversationId)))
          .watchSingleOrNull()
          .map((row) {
            if (live != null) {
              diagnostics.observe(
                gatewayId,
                conversationId: conversationId,
                live: live,
              );
              return live;
            }
            final snapshot = readVerifiedEngineSnapshot(row?.agentSettings);
            diagnostics.observe(
              gatewayId,
              conversationId: conversationId,
              snapshot: snapshot,
            );
            // There is no neutral engine in the existing avatar/policy model.
            return snapshot?.presentationProfile ?? AgentProfile.hermesDefaults;
          });
    });

/// Mailbox authentication cannot prove that the verified engine is reachable.
/// The legacy default is ready, so connectors without a profile are unchanged.
bool? agentConnectionStatus(AgentProfile profile, bool? mailboxConnected) =>
    profile.state == AgentProfileState.unreachable ? false : mailboxConnected;

/// A reply proves connector reachability; mailbox authentication alone cannot.
final agentReachabilityProbeProvider = Provider<Future<void> Function(String)>(
  (ref) => (id) async {
    final runtime = await ref.read(hermesE2eRuntimeProvider.future);
    final actor = await runtime.gateway(id);
    await actor.request('protocol', {
      'maxVersion': 3,
      'accept': [
        ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
        'history_import_v1',
        'agent_credentials_v1',
        'agent_profile_v1',
      ],
    });
  },
);

/// Manual, resumed and failure-retry checks share one owner so a timed-out request
/// cannot accumulate more work while its underlying probe is still alive.
final agentReachabilityControllerProvider = Provider.autoDispose
    .family<AgentReachabilityController, String>((ref, id) {
      final probe = ref.watch(agentReachabilityProbeProvider);
      final enrollments = ref.watch(recentAgentEnrollmentsProvider);
      final updates = StreamController<bool?>();
      var active = true, busy = false, verified = false;
      var startupPending = enrollments.isPending(id);
      var heldFailure = false;
      var evidenceRevision = 0, retryIndex = 0;
      Timer? recoveryRetry;
      final connectivity = ref.watch(hermesRuntimeConnectivityProvider);
      bool? lastFailure;
      bool recoveringEnrollment() =>
          startupPending && enrollments.isPending(id);
      Future<void> check({bool startup = false}) async {
        if (!active || busy) return;
        if (!startup) {
          startupPending = false;
          enrollments.finish(id);
        }
        busy = true;
        final revision = evidenceRevision;
        final mode = recoveringEnrollment()
            ? 'enrollment_recovery'
            : 'on_demand';
        final watch = Stopwatch()..start();
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'operation': LogValue.token('agent_reachability'),
            'state': LogValue.token('started'),
            'mode': LogValue.token(mode),
            'gateway': LogValue.ref(LogRef.gateway(id)),
          },
        );
        Future<void> runProbe() async {
          try {
            await probe(id);
          } finally {
            // A visible timeout must not queue more work behind a live owner.
            busy = false;
            // Retry budgets advance after the underlying owner settles, even
            // when it outlived every former wall-clock retry slot.
            if (active &&
                !verified &&
                enrollments.isPending(id) &&
                retryIndex < 5) {
              final delay = [1, 1, 1, 2, 3][retryIndex++];
              recoveryRetry?.cancel();
              recoveryRetry = Timer(Duration(seconds: delay), () {
                if (active && !verified && enrollments.isPending(id)) {
                  unawaited(check(startup: true));
                }
              });
            }
          }
        }

        try {
          await bounded(
            runProbe(),
            within: InteractionBudgets.hermesRead,
            onTimeout: LogEvents.apiHermesConnectTimedOut,
            fields: {
              'operation': LogValue.token('agent_reachability'),
              'mode': LogValue.token(mode),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
            },
          );
          if (!active || revision != evidenceRevision) return;
          verified = true;
          startupPending = false;
          enrollments.finish(id);
          updates.add(true);
          AppLogger.instance.event(
            LogEvents.apiHermesPathObserved,
            fields: {
              'operation': LogValue.token('agent_reachability'),
              'state': LogValue.token('ok'),
              'mode': LogValue.token(mode),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
            },
          );
        } on Object catch (error) {
          if (!active) return;
          final superseded = revision != evidenceRevision;
          if (!superseded) verified = false;
          // A deadline says nothing about whether the connector is offline.
          // Fresh enrollment can race runtime opening. Keep the existing
          // Checking projection during the bounded startup burst, then report
          // the observed failure normally. Permission errors stay diagnosed.
          if (superseded) {
            // Newer runtime evidence owns the mounted card's projection.
          } else if (!recoveringEnrollment()) {
            updates.add(error is TimeoutException ? null : false);
          } else {
            heldFailure = true;
            lastFailure = error is TimeoutException ? null : false;
          }
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'operation': LogValue.token('agent_reachability'),
              'mode': LogValue.token(mode),
              'state': LogValue.token(
                error is TimeoutException ? 'timedOut' : 'degraded',
              ),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'causeType': LogValue.errorType(error),
              'errorRuntimeType': LogValue.errorType(error),
              'stage': LogValue.token('agent_reachability'),
              'reason': LogValue.token(
                error is TimeoutException ? 'deadline_unknown' : 'probe_failed',
              ),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              'errorCode': LogValue.errorCode(
                error is TimeoutException
                    ? AppErrorCode.providerTimeout
                    : AppErrorCode.asyncReadFailed,
              ),
            },
          );
        }
      }

      final startupEnd = startupPending
          ? Timer(const Duration(seconds: 8), () {
              // The enrollment window may expire before the final retry.
              // A held observation must still leave Checking in bounded time.
              if (startupPending && heldFailure && !verified) {
                updates.add(lastFailure);
              }
              startupPending = false;
            })
          : null;
      void observe(bool? value) {
        if (!active) return;
        evidenceRevision++;
        verified = value == true;
        if (verified) {
          startupPending = false;
          enrollments.finish(id);
          recoveryRetry?.cancel();
        }
        updates.add(value);
      }

      final runtimeChanges = connectivity.changes.listen((observation) {
        if (observation.$1 == id) observe(observation.$2);
      });
      if (connectivity.current.containsKey(id)) {
        scheduleMicrotask(() => observe(connectivity.current[id]));
      }

      unawaited(check(startup: true));
      ref.onDispose(() {
        active = false;
        startupEnd?.cancel();
        recoveryRetry?.cancel();
        unawaited(runtimeChanges.cancel());
        unawaited(updates.close());
      });
      return AgentReachabilityController._(updates.stream, () => check());
    });

final class AgentReachabilityController {
  const AgentReachabilityController._(this._updates, this.refresh);

  final Stream<bool?> _updates;
  final Future<void> Function() refresh;
}

/// Check on subscription and retain the last observation while checking.
/// A timeout clears it to unknown; it cannot prove the connector is offline.
final agentReachabilityProvider = StreamProvider.autoDispose
    .family<bool?, String>((ref, id) {
      return ref.watch(agentReachabilityControllerProvider(id))._updates;
    });
