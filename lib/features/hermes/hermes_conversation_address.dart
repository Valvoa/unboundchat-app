// SPDX-License-Identifier: MIT
/// Stable remote route, kept separate from the local integer conversation ID.
final class HermesConversationAddress {
  const HermesConversationAddress({
    required this.gatewayId,
    required this.rootChannelId,
    required this.remoteConversationId,
  });
  final String gatewayId;
  final String rootChannelId;
  final String remoteConversationId;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationAddress &&
      gatewayId == other.gatewayId &&
      rootChannelId == other.rootChannelId &&
      remoteConversationId == other.remoteConversationId;
  @override
  int get hashCode =>
      Object.hash(gatewayId, rootChannelId, remoteConversationId);
}
