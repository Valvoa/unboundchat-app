// SPDX-License-Identifier: MIT
import 'byoc_models.dart';

/// A checkpoint before every remote write makes unknown effects recoverable.
enum ProvisioningPhase {
  planned,
  creatingFirewall,
  firewallReady,
  creatingServer,
  waitingBoot,
  waitingConnector,
  done,
  cancelling,
  cancelled,
}

/// Secret-free plan; the caller supplies a fresh bootstrap only at create time.
final class ProvisioningPlan {
  ProvisioningPlan({
    required this.operationId,
    required this.provider,
    required this.location,
    required this.serverType,
    required this.image,
  }) {
    resourceName(operationId);
    for (final value in [location, serverType, image]) {
      if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$').hasMatch(value)) {
        throw const ByocException.conflict(ByocConflict.planValueInvalid);
      }
    }
  }
  final String operationId;
  final ByocProvider provider;
  final String location;
  final String serverType;
  final String image;

  Map<String, dynamic> toJson() => {
    'operationId': operationId,
    'provider': provider.name,
    'location': location,
    'serverType': serverType,
    'image': image,
  };

  factory ProvisioningPlan.fromJson(Map<String, dynamic> json) =>
      ProvisioningPlan(
        operationId: json['operationId'] as String,
        provider: ByocProvider.values.byName(json['provider'] as String),
        location: json['location'] as String,
        serverType: json['serverType'] as String,
        image: json['image'] as String,
      );
}

/// The receipt remains after cancel so a late create can never be replayed.
final class ProvisioningState {
  const ProvisioningState({
    required this.plan,
    this.phase = ProvisioningPhase.planned,
    this.firewallId,
    this.serverId,
    this.actionId,
  });
  final ProvisioningPlan plan;
  final ProvisioningPhase phase;
  final String? firewallId;
  final String? serverId;
  final String? actionId;

  ProvisioningState advance(
    ProvisioningPhase next, {
    String? firewallId,
    String? serverId,
    String? actionId,
  }) => ProvisioningState(
    plan: plan,
    phase: next,
    firewallId: firewallId ?? this.firewallId,
    serverId: serverId ?? this.serverId,
    actionId: actionId ?? this.actionId,
  );

  Map<String, dynamic> toJson() => {
    'version': 1,
    'plan': plan.toJson(),
    'phase': phase.name,
    'firewallId': firewallId,
    'serverId': serverId,
    'actionId': actionId,
  };

  factory ProvisioningState.fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1) {
      throw const ByocException.conflict(
        ByocConflict.journalVersionUnsupported,
      );
    }
    final state = ProvisioningState(
      plan: ProvisioningPlan.fromJson(
        Map<String, dynamic>.from(json['plan'] as Map),
      ),
      phase: ProvisioningPhase.values.byName(json['phase'] as String),
      firewallId: json['firewallId'] as String?,
      serverId: json['serverId'] as String?,
      actionId: json['actionId'] as String?,
    );
    state.validate();
    return state;
  }

  /// Corrupt or foreign journals cannot authorize cloud effects.
  void validate() {
    final needsFirewall = {
      ProvisioningPhase.firewallReady,
      ProvisioningPhase.creatingServer,
      ProvisioningPhase.waitingBoot,
      ProvisioningPhase.waitingConnector,
      ProvisioningPhase.done,
    }.contains(phase);
    final needsServer = {
      ProvisioningPhase.waitingBoot,
      ProvisioningPhase.waitingConnector,
      ProvisioningPhase.done,
    }.contains(phase);
    if ((needsFirewall && firewallId == null) ||
        (needsServer && serverId == null) ||
        (serverId != null && firewallId == null) ||
        (phase == ProvisioningPhase.planned &&
            (firewallId != null || serverId != null))) {
      throw const ByocException.conflict(ByocConflict.journalStateInvalid);
    }
    for (final id in [
      serverId,
      actionId,
      if (plan.provider == ByocProvider.hetzner) firewallId,
    ]) {
      if (id != null && (int.tryParse(id) == null || int.parse(id) <= 0)) {
        throw const ByocException.conflict(
          ByocConflict.journalResourceIdInvalid,
        );
      }
    }
    if (firewallId != null &&
        plan.provider == ByocProvider.digitalOcean &&
        !RegExp(r'^[a-f0-9-]{36}$').hasMatch(firewallId!)) {
      throw const ByocException.conflict(ByocConflict.journalFirewallIdInvalid);
    }
  }
}

/// Must serialize the whole operation and durably acknowledge each save before
/// returning. Never sync or back up this device-local control record as authority.
abstract interface class ProvisioningStore {
  Future<T> exclusive<T>(Future<T> Function() action);
  Future<ProvisioningState?> read();
  Future<void> save(ProvisioningState state);
}

/// BYOC uses BootPairingCoordinator; manual setup keeps the QR/SAS adapter.
/// A return means verified membership for the intended connector and device,
/// never merely an open IP or successful provider boot status.
abstract interface class ConnectorReachability {
  Future<void> waitForConnector(ProvisioningPlan plan, String serverId);
}

/// Pairing owners must fence late offers/consent after the setup wait times out.
abstract interface class CancellableConnectorReachability
    implements ConnectorReachability {
  void cancelPendingWait();
}

/// Confirmed server cleanup also retires its one-use E2E boot authority.
abstract interface class RetirableConnectorReachability
    implements CancellableConnectorReachability {
  Future<void> retire(ProvisioningPlan plan);
}
