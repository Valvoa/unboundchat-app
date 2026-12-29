// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/tables.dart';
import '../hermes_management_models.dart';
import '../hermes_management_repository.dart';
import '../hermes_messenger.dart';
import 'hermes_store_context.dart';

final class HermesManagementStore {
  HermesManagementStore(this._context);

  final HermesStoreContext _context;

  Stream<HermesCachedManagementTopology> watchManagementTopology() {
    final gateways = _context.db.hermesGatewayAccounts;
    final channels = _context.db.hermesChannelBindings;
    final conversations = _context.db.conversations;
    final query =
        _context.db.select(gateways).join([
          leftOuterJoin(
            channels,
            channels.gatewayAccountId.equalsExp(gateways.id),
          ),
          leftOuterJoin(
            conversations,
            conversations.id.equalsExp(channels.conversationId),
          ),
        ])..orderBy([
          OrderingTerm.asc(gateways.gatewayId),
          OrderingTerm.asc(channels.channelId),
        ]);

    return query.watch().map((rows) {
      final localConversationsByChannel = <(String, String), int>{};
      for (final row in rows) {
        final gateway = row.readTable(gateways);
        final channel = row.readTableOrNull(channels);
        final conversation = row.readTableOrNull(conversations);
        if (channel != null &&
            conversation != null &&
            conversation.kind == ConversationKind.hermesRelay &&
            !conversation.isDeleted) {
          localConversationsByChannel[(gateway.gatewayId, channel.channelId)] =
              conversation.id;
        }
      }
      final grouped = <String, _CachedGatewayBuilder>{};
      for (final row in rows) {
        final gateway = row.readTable(gateways);
        final builder = grouped.putIfAbsent(
          gateway.gatewayId,
          () => _CachedGatewayBuilder(
            gatewayId: gateway.gatewayId,
            availability: switch (gateway.availability) {
              HermesGatewayAvailability.unknown =>
                HermesManagementGatewayAvailability.unknown,
              HermesGatewayAvailability.available =>
                HermesManagementGatewayAvailability.available,
              HermesGatewayAvailability.unavailable =>
                HermesManagementGatewayAvailability.unavailable,
            },
            recoveryBlocked:
                gateway.recoveryState != HermesRecoveryState.normal ||
                gateway.restoredAwaitingRecipient,
          ),
        );
        final channel = row.readTableOrNull(channels);
        if (channel == null) continue;
        final conversation = row.readTableOrNull(conversations);
        final hasUsableConversation =
            conversation != null &&
            conversation.kind == ConversationKind.hermesRelay &&
            !conversation.isDeleted;
        builder.channels.add(
          HermesCachedManagementChannel(
            gatewayId: gateway.gatewayId,
            channelId: channel.channelId,
            displayName: channel.displayName,
            availability: switch (channel.availability) {
              HermesChannelAvailability.unknown =>
                HermesManagementChannelAvailability.unknown,
              HermesChannelAvailability.available =>
                HermesManagementChannelAvailability.available,
              HermesChannelAvailability.archived =>
                HermesManagementChannelAvailability.archived,
              HermesChannelAvailability.missing =>
                HermesManagementChannelAvailability.missing,
            },
            localConversationId: hasUsableConversation
                ? channel.conversationId
                : null,
            parent: switch ((
              channel.remoteParentKnown,
              channel.remoteParentChannelId,
            )) {
              (false, null) => const HermesCachedManagementParent.unknown(),
              (true, null) => const HermesCachedManagementParent.root(),
              (true, final parentChannelId?) =>
                HermesCachedManagementParent.child(
                  remoteChannelId: parentChannelId,
                  localConversationId:
                      localConversationsByChannel[(
                        gateway.gatewayId,
                        parentChannelId,
                      )],
                ),
              _ => throw const HermesMessengerException(
                HermesMessengerFailure.inconsistentRemoteEvent,
              ),
            },
          ),
        );
      }
      return HermesCachedManagementTopology(
        grouped.values
            .where((gateway) => !gateway.isDroppedByRelay)
            .map(
              (gateway) => HermesCachedManagementGateway(
                gatewayId: gateway.gatewayId,
                availability: gateway.availability,
                recoveryBlocked: gateway.recoveryBlocked,
                channels: gateway.channels,
              ),
            )
            .toList(growable: false),
        knownGatewayIds: grouped.keys.toSet(),
      );
    });
  }
}

final class _CachedGatewayBuilder {
  _CachedGatewayBuilder({
    required this.gatewayId,
    required this.availability,
    required this.recoveryBlocked,
  });

  final String gatewayId;
  final HermesManagementGatewayAvailability availability;
  final bool recoveryBlocked;
  final List<HermesCachedManagementChannel> channels = [];

  /// A topology snapshot marks gateways the relay stopped listing unavailable
  /// but keeps the row. With no bindings (no local chat history) and no
  /// recovery state to surface, such a row is a ghost agent, not data.
  bool get isDroppedByRelay =>
      availability == HermesManagementGatewayAvailability.unavailable &&
      channels.isEmpty &&
      !recoveryBlocked;
}
