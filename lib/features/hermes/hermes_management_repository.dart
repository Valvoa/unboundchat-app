// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

import 'hermes_management_models.dart';

/// Local-only topology that can be shown before a remote refresh succeeds.
final class HermesCachedManagementTopology {
  HermesCachedManagementTopology(
    List<HermesCachedManagementGateway> gateways, {
    Set<String>? knownGatewayIds,
    Set<String> excludedGatewayIds = const {},
  }) : gateways = List.unmodifiable(gateways),
       knownGatewayIds = Set.unmodifiable(
         knownGatewayIds ?? gateways.map((gateway) => gateway.gatewayId),
       ),
       excludedGatewayIds = Set.unmodifiable(excludedGatewayIds);

  final List<HermesCachedManagementGateway> gateways;

  /// Includes bare unavailable rows omitted from the visible SQL projection.
  final Set<String> knownGatewayIds;

  /// Protected retirement beats even an older successful remote snapshot.
  final Set<String> excludedGatewayIds;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HermesCachedManagementTopology &&
          listEquals(gateways, other.gateways) &&
          setEquals(knownGatewayIds, other.knownGatewayIds) &&
          setEquals(excludedGatewayIds, other.excludedGatewayIds);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(gateways),
    Object.hashAllUnordered(knownGatewayIds),
    Object.hashAllUnordered(excludedGatewayIds),
  );
}

/// Durable non-secret state for one known gateway.
final class HermesCachedManagementGateway {
  HermesCachedManagementGateway({
    required this.gatewayId,
    required this.availability,
    required this.recoveryBlocked,
    required List<HermesCachedManagementChannel> channels,
  }) : channels = List.unmodifiable(channels);

  final String gatewayId;
  final HermesManagementGatewayAvailability availability;
  final bool recoveryBlocked;
  final List<HermesCachedManagementChannel> channels;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HermesCachedManagementGateway &&
          gatewayId == other.gatewayId &&
          availability == other.availability &&
          recoveryBlocked == other.recoveryBlocked &&
          listEquals(channels, other.channels);

  @override
  int get hashCode => Object.hash(
    gatewayId,
    availability,
    recoveryBlocked,
    Object.hashAll(channels),
  );
}

/// Durable non-secret state for one known channel.
final class HermesCachedManagementChannel {
  const HermesCachedManagementChannel({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.availability,
    required this.localConversationId,
    this.parent = const HermesCachedManagementParent.unknown(),
  });

  final String gatewayId;
  final String channelId;
  final String displayName;
  final HermesManagementChannelAvailability availability;
  final int? localConversationId;
  final HermesCachedManagementParent parent;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HermesCachedManagementChannel &&
          gatewayId == other.gatewayId &&
          channelId == other.channelId &&
          displayName == other.displayName &&
          availability == other.availability &&
          localConversationId == other.localConversationId &&
          parent == other.parent;

  @override
  int get hashCode => Object.hash(
    gatewayId,
    channelId,
    displayName,
    availability,
    localConversationId,
    parent,
  );
}

enum HermesCachedManagementParentKind { unknown, root, child }

/// Durable remote parent identity plus its current local navigation target.
final class HermesCachedManagementParent {
  const HermesCachedManagementParent.unknown()
    : kind = HermesCachedManagementParentKind.unknown,
      remoteChannelId = null,
      localConversationId = null;

  const HermesCachedManagementParent.root()
    : kind = HermesCachedManagementParentKind.root,
      remoteChannelId = null,
      localConversationId = null;

  const HermesCachedManagementParent.child({
    required this.remoteChannelId,
    required this.localConversationId,
  }) : kind = HermesCachedManagementParentKind.child;

  final HermesCachedManagementParentKind kind;
  final String? remoteChannelId;
  final int? localConversationId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HermesCachedManagementParent &&
          kind == other.kind &&
          remoteChannelId == other.remoteChannelId &&
          localConversationId == other.localConversationId;

  @override
  int get hashCode => Object.hash(kind, remoteChannelId, localConversationId);
}

/// Optional cache seam kept separate from messenger delivery fakes.
abstract interface class HermesManagementCacheRepository {
  Stream<HermesCachedManagementTopology> watchManagementTopology();
}

/// Gateway listing evidence and readable channel snapshots from one refresh.
final class HermesRemoteManagementTopology {
  HermesRemoteManagementTopology(
    List<HermesRemoteManagementGateway> gateways, {
    Set<String> unreadableGatewayIds = const {},
    this.gatewayListIsComplete = true,
    bool allReadableGatewaysVisible = true,
  }) : gateways = List.unmodifiable(gateways),
       unreadableGatewayIds = Set.unmodifiable(unreadableGatewayIds),
       isComplete =
           gatewayListIsComplete &&
           unreadableGatewayIds.isEmpty &&
           allReadableGatewaysVisible;

  final List<HermesRemoteManagementGateway> gateways;

  /// Listed gateways whose channel reads did not produce a usable snapshot.
  final Set<String> unreadableGatewayIds;

  /// Whether every entry in the relay's gateway listing was parsed.
  final bool gatewayListIsComplete;

  /// The app parsed the full listing, read every gateway and retained every row.
  final bool isComplete;
}

final class HermesRemoteManagementGateway {
  HermesRemoteManagementGateway({
    required this.gatewayId,
    required this.connected,
    required this.createdAt,
    required List<HermesRemoteManagementChannel> channels,
  }) : channels = List.unmodifiable(channels);

  final String gatewayId;
  final bool connected;
  final DateTime createdAt;
  final List<HermesRemoteManagementChannel> channels;
}

final class HermesRemoteManagementChannel {
  const HermesRemoteManagementChannel({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.archived,
    required this.home,
    required this.createdAt,
  });

  final String gatewayId;
  final String channelId;
  final String displayName;
  final bool archived;
  final bool home;
  final DateTime createdAt;
}

final class HermesRemoteEnrollmentCode {
  const HermesRemoteEnrollmentCode({
    required this.code,
    required this.expiresAt,
  });

  final String code;
  final DateTime expiresAt;
}

enum HermesManagementRepositoryFailure {
  ownershipBlocked,
  departureFenced,
  accountDeleting,
  recoveryBlocked,
  runtimeUnavailable,
}

/// Local facade failure. It contains no account ID or remote response text.
final class HermesManagementRepositoryException implements Exception {
  const HermesManagementRepositoryException(this.failure);

  final HermesManagementRepositoryFailure failure;
}

/// A parsed server response that can no longer be published or reconciled.
final class HermesManagementResponseWithoutAuthority implements Exception {
  const HermesManagementResponseWithoutAuthority({
    required this.failure,
    required this.response,
  });

  final HermesManagementRepositoryFailure failure;
  final Object? response;
}

/// Account-scoped facade used by the controller.
abstract interface class HermesManagementRemoteRepository {
  /// Registers work synchronously before any remote or local await.
  HermesManagementRemoteOperation beginOperation();
}

/// One admitted operation covering its remote request and reconciliation.
abstract interface class HermesManagementRemoteOperation {
  Future<HermesRemoteManagementTopology> refresh();

  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode();

  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  });

  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  });

  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  });

  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  });

  Future<void> revokeGateway(String gatewayId);

  /// Requests reconciliation only from an already running relay session.
  Future<bool> synchronizeRuntime();

  void close();
}
