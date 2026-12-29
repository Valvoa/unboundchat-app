// SPDX-License-Identifier: MIT
import '../../../core/database/tables.dart' show ConversationKind;

/// Availability is independent of archive and pending mutation state.
enum ConversationListAvailability { unknown, available, unavailable, missing }

/// Remote origin, absent for ordinary model conversations.
enum ConversationListOrigin { legacy, user, agentThread, cron }

/// Work shown in the list while its durable result is still pending.
enum ConversationListPendingMutation { rename, delete }

/// One projection for both engines, sorted in the shared store.
final class ConversationListItem {
  const ConversationListItem({
    required this.localConversationId,
    required this.kind,
    required this.title,
    required this.engineLabel,
    required this.activityAt,
    required this.createdAt,
    required this.preview,
    required this.unread,
    required this.archived,
    required this.availability,
    required this.origin,
    required this.pendingMutation,
    this.agentGatewayId,
    this.parentConversationId,
  });
  final int localConversationId;
  final ConversationKind kind;
  final String title;

  /// A user-chosen gateway label or existing provider/model label.
  final String engineLabel;

  /// Saved gateway account identity shared with the agent catalog.
  final String? agentGatewayId;
  final DateTime activityAt;
  final DateTime createdAt;
  final String? preview;
  final bool unread;
  final bool archived;
  final ConversationListAvailability availability;
  final ConversationListOrigin? origin;
  final ConversationListPendingMutation? pendingMutation;

  /// The local parent chat of an agent thread: set only when its known remote
  /// parent is a live chat of the same gateway account on this device.
  final int? parentConversationId;
  @override
  bool operator ==(Object other) =>
      other is ConversationListItem &&
      localConversationId == other.localConversationId &&
      kind == other.kind &&
      title == other.title &&
      engineLabel == other.engineLabel &&
      agentGatewayId == other.agentGatewayId &&
      activityAt == other.activityAt &&
      createdAt == other.createdAt &&
      preview == other.preview &&
      unread == other.unread &&
      archived == other.archived &&
      availability == other.availability &&
      origin == other.origin &&
      pendingMutation == other.pendingMutation &&
      parentConversationId == other.parentConversationId;
  @override
  int get hashCode => Object.hash(
    localConversationId,
    kind,
    title,
    engineLabel,
    agentGatewayId,
    activityAt,
    createdAt,
    preview,
    unread,
    archived,
    availability,
    origin,
    pendingMutation,
    parentConversationId,
  );
}
