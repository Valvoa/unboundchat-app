// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../e2e/protocol/boot_pairing_window.dart';
import '../logging/log_events.dart';
import 'byoc_models.dart';
import 'boot_pairing_log.dart';
import 'cloud_init_renderer.dart';
import 'provisioning_state.dart';

/// UI-free provisioning. Unknown creates stop for reconciliation, never retry.
final class ProvisioningOrchestrator {
  const ProvisioningOrchestrator({
    required this.client,
    required this.store,
    required this.reachability,
    this.connectorDeadline = bootPairingWindow,
  });
  final CloudProviderClient client;
  final ProvisioningStore store;
  final ConnectorReachability reachability;
  final Duration connectorDeadline;

  Future<ProvisioningState> plan(ProvisioningPlan plan) =>
      store.exclusive(() async {
        _provider(plan);
        final previous = await store.read();
        if (previous != null) {
          previous.validate();
          if (previous.phase != ProvisioningPhase.cancelled ||
              previous.plan.operationId == plan.operationId) {
            throw const ByocException.conflict(
              ByocConflict.operationAlreadyPlanned,
            );
          }
        }
        final state = ProvisioningState(plan: plan);
        await store.save(state);
        return state;
      });

  /// userData is kept only on the stack. Resume after creation needs no secret.
  Future<ProvisioningState> resume({
    required String token,
    String? userData,
  }) => store.exclusive(() async {
    var state = await _read();
    if (state.phase == ProvisioningPhase.cancelled ||
        state.phase == ProvisioningPhase.done) {
      return state;
    }
    if (state.phase == ProvisioningPhase.cancelling) {
      throw const ByocException(ByocFailure.confirmationRequired);
    }
    if (state.phase == ProvisioningPhase.planned ||
        state.phase == ProvisioningPhase.firewallReady) {
      if (userData == null) {
        throw const ByocException.conflict(ByocConflict.bootstrapMissing);
      }
      checkUserDataSize(userData, maxBytes: client.userDataLimit);
    }
    if (state.phase == ProvisioningPhase.planned) {
      state = state.advance(ProvisioningPhase.creatingFirewall);
      await store.save(state);
      String id;
      try {
        id = await _step(
          'byoc_firewall_create',
          () => client.createFirewall(token, state.plan.operationId),
        );
      } on ByocException catch (error) {
        if (_rejected(error)) {
          await store.save(state.advance(ProvisioningPhase.planned));
        }
        rethrow;
      }
      state = state.advance(ProvisioningPhase.firewallReady, firewallId: id);
      await store.save(state);
    } else if (state.phase == ProvisioningPhase.creatingFirewall) {
      final id = await client.findFirewall(token, state.plan.operationId);
      if (id == null) throw const ByocException(ByocFailure.unknown);
      state = state.advance(ProvisioningPhase.firewallReady, firewallId: id);
      await store.save(state);
    }
    if (state.phase == ProvisioningPhase.firewallReady) {
      if (userData == null) {
        throw const ByocException.conflict(ByocConflict.bootstrapMissing);
      }
      state = state.advance(ProvisioningPhase.creatingServer);
      await store.save(state);
      CloudServer server;
      try {
        server = await _step(
          'byoc_server_create',
          () => client.createServer(
            token,
            CloudCreateRequest(
              operationId: state.plan.operationId,
              location: state.plan.location,
              serverType: state.plan.serverType,
              image: state.plan.image,
              userData: userData,
              firewallId: state.firewallId!,
            ),
          ),
        );
      } on ByocException catch (error) {
        if (_rejected(error)) {
          await store.save(state.advance(ProvisioningPhase.firewallReady));
        }
        rethrow;
      }
      state = state.advance(
        ProvisioningPhase.waitingBoot,
        serverId: server.id,
        actionId: server.actionId,
      );
      await store.save(state);
    } else if (state.phase == ProvisioningPhase.creatingServer) {
      final server = await client.findServer(token, state.plan.operationId);
      if (server == null) throw const ByocException(ByocFailure.unknown);
      state = state.advance(
        ProvisioningPhase.waitingBoot,
        serverId: server.id,
        actionId: server.actionId,
      );
      await store.save(state);
    }
    if (state.phase == ProvisioningPhase.waitingBoot) {
      await _step(
        'byoc_server_boot',
        () => client.waitUntilRunning(
          token,
          CloudServer(
            state.serverId!,
            CloudServerStatus.unknown,
            actionId: state.actionId,
          ),
        ),
      );
      state = state.advance(ProvisioningPhase.waitingConnector);
      await store.save(state);
    }
    if (state.phase == ProvisioningPhase.waitingConnector) {
      try {
        await bounded(
          _reachable(state),
          within: connectorDeadline,
          onTimeout: LogEvents.apiHttpRequestTimedOut,
        );
      } on TimeoutException {
        final waiting = reachability;
        if (waiting is CancellableConnectorReachability) {
          waiting.cancelPendingWait();
        }
        throw const ByocException(ByocFailure.unknown, timedOut: true);
      }
      state = state.advance(ProvisioningPhase.done);
      await store.save(state);
    }
    return state;
  });

  /// Confirmation covers all resources for this exact operation. Cancellation
  /// waits for an active resume to settle (or rejects it via the store lock).
  Future<ProvisioningState> cancel({
    required String token,
    required bool confirmed,
  }) => store.exclusive(() async {
    if (!confirmed) throw const ByocException(ByocFailure.confirmationRequired);
    var state = await _read();
    if (state.phase == ProvisioningPhase.cancelled) return state;
    // Reconcile unknown writes before changing phase, or a crash could lose
    // the knowledge that an outstanding paid create must still be found.
    if (state.phase == ProvisioningPhase.creatingServer) {
      final server = await client.findServer(token, state.plan.operationId);
      if (server == null) throw const ByocException(ByocFailure.unknown);
      state = state.advance(state.phase, serverId: server.id);
      await store.save(state);
    }
    if (state.phase == ProvisioningPhase.creatingFirewall) {
      final firewall = await client.findFirewall(token, state.plan.operationId);
      if (firewall == null) throw const ByocException(ByocFailure.unknown);
      state = state.advance(state.phase, firewallId: firewall);
      await store.save(state);
    }
    state = state.advance(ProvisioningPhase.cancelling);
    await store.save(state);
    final waiting = reachability;
    if (waiting is RetirableConnectorReachability) {
      await waiting.retire(state.plan);
    }
    if (state.serverId != null) {
      await _step(
        'byoc_server_delete_complete',
        () => client.deleteServer(token, state.serverId!),
      );
    }
    if (state.firewallId != null) {
      await _step(
        'byoc_firewall_delete_complete',
        () => client.deleteFirewall(token, state.firewallId!),
      );
    }
    await _step(
      'byoc_metadata_delete_complete',
      () => client.deleteOperationMetadata(token, state.plan.operationId),
    );
    state = state.advance(ProvisioningPhase.cancelled);
    await store.save(state);
    return state;
  });

  Future<ProvisioningState> _read() async {
    final state = await store.read();
    if (state == null) {
      throw const ByocException.conflict(ByocConflict.journalMissing);
    }
    _provider(state.plan);
    return state;
  }

  Future<void> _reachable(ProvisioningState state) async {
    try {
      await reachability.waitForConnector(state.plan, state.serverId!);
    } on TimeoutException {
      throw TimeoutException('BYOC connector deadline');
    } on Object catch (error) {
      bootPairingLog('byoc_reachability', 'failed', error: error);
      // An authenticated setup report is terminal evidence, not a failed probe.
      if (error is ByocBootstrapException || error is ByocException) {
        rethrow;
      }
      throw const ByocException(ByocFailure.unknown);
    }
  }

  Future<T> _step<T>(String name, Future<T> Function() action) async {
    final watch = Stopwatch()..start();
    bootPairingLog(name, 'started');
    try {
      final value = await action();
      bootPairingLog(name, 'ok', elapsed: watch.elapsed);
      return value;
    } on Object catch (error) {
      bootPairingLog(
        name,
        error is ByocException && error.timedOut ? 'timedOut' : 'failed',
        error: error,
        elapsed: watch.elapsed,
      );
      rethrow;
    }
  }

  /// A refusal the provider names (sold out, quota) under any 4xx status is as
  /// definite as the listed statuses: nothing was created.
  bool _rejected(ByocException error) {
    if (error.timedOut) return false;
    final status = error.httpStatus;
    if ({400, 401, 403, 422, 429}.contains(status)) return true;
    return status != null &&
        status >= 400 &&
        status < 500 &&
        (error.failure == ByocFailure.locationUnavailable ||
            error.failure == ByocFailure.insufficientQuota);
  }

  void _provider(ProvisioningPlan plan) {
    if (plan.provider != client.provider) {
      throw const ByocException.conflict(ByocConflict.providerMismatch);
    }
  }
}
