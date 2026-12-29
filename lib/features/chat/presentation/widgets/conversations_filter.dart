// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../domain/conversation_list_item.dart';
import '../providers/conversation_list_ports.dart';
import '../../../../core/database/tables.dart' show ConversationKind;

/// Filter applied to the in-page conversations list.
///
/// The repository already orders the list by last activity, newest first,
/// without lifting bookmarks: the dedicated Favorites tab is where they live.
/// Every variant of [apply] keeps that order and never mutates the caller's
/// list; only [ProjectFilter] also pins favorites, as the project's own Chats
/// tab does.
sealed class ConversationsFilter {
  const ConversationsFilter();

  List<Conversation> apply(List<Conversation> all);

  /// Uses saved metadata only for folders, favorites and native projects.
  /// Engine rows and archive state always come from the shared projection.
  List<ConversationListItem> applyItems(
    List<ConversationListItem> all,
    List<Conversation> metadata,
  ) {
    final visible = visibleConversationItems(
      all,
      archived: this is ArchivedChats,
    );
    if (this is AllChats || this is ArchivedChats) return visible;
    final byId = {for (final c in metadata) c.id: c};
    final items = {for (final item in visible) item.localConversationId: item};
    return [
      for (final c in apply([
        for (final item in visible) ?byId[item.localConversationId],
      ]))
        ?items[c.id],
    ];
  }
}

class AllChats extends ConversationsFilter {
  const AllChats();

  @override
  List<Conversation> apply(List<Conversation> all) => [...all];
}

/// Device-local archive view, using exactly the same row/actions as All chats.
class ArchivedChats extends ConversationsFilter {
  const ArchivedChats();
  @override
  List<Conversation> apply(List<Conversation> all) => [...all];
}

class Favorites extends ConversationsFilter {
  const Favorites();

  @override
  List<Conversation> apply(List<Conversation> all) =>
      all.where((conversation) => conversation.isBookmarked).toList();
}

class FolderFilter extends ConversationsFilter {
  const FolderFilter(this.folderId);
  final int folderId;

  @override
  List<Conversation> apply(List<Conversation> all) =>
      all.where((conversation) => conversation.folderId == folderId).toList();

  @override
  bool operator ==(Object other) =>
      other is FolderFilter && other.folderId == folderId;

  @override
  int get hashCode => folderId.hashCode;
}

/// Chats associated with one saved agent account in the shared projection.
final class AgentChatsFilter extends ConversationsFilter {
  const AgentChatsFilter(this.gatewayId);
  final String gatewayId;

  @override
  List<Conversation> apply(List<Conversation> all) => const [];

  @override
  List<ConversationListItem> applyItems(
    List<ConversationListItem> all,
    List<Conversation> metadata,
  ) => visibleConversationItems(
    all,
  ).where((item) => item.agentGatewayId == gatewayId).toList();

  @override
  bool operator ==(Object other) =>
      other is AgentChatsFilter && other.gatewayId == gatewayId;

  @override
  int get hashCode => gatewayId.hashCode;
}

/// Unlike [Favorites] and [FolderFilter], this one stays local-only: projects
/// are a local-AI concept a relay-mirrored chat can never belong to.
///
/// It pins favorites so a project reads the same here, in the desktop
/// sidebar and on its own Chats tab (phone check 1.5.158, 1.6).
class ProjectFilter extends ConversationsFilter {
  const ProjectFilter(this.projectId);
  final int projectId;

  @override
  List<Conversation> apply(List<Conversation> all) => favoritesFirst(
    all.where(
      (conversation) =>
          conversation.kind == ConversationKind.local &&
          conversation.projectId == projectId,
    ),
  );

  @override
  bool operator ==(Object other) =>
      other is ProjectFilter && other.projectId == projectId;

  @override
  int get hashCode => projectId.hashCode;
}

/// Lifts favorites above the other chats and keeps each group in the order
/// given.
///
/// Fed the repository's last-activity order, this is the order a project's
/// Chats tab reads from `watchConversationsByProject` (bookmarks, then last
/// activity, then newest id): a stable split keeps both tie-breakers.
List<Conversation> favoritesFirst(Iterable<Conversation> chats) {
  final favorites = <Conversation>[];
  final rest = <Conversation>[];
  for (final conversation in chats) {
    (conversation.isBookmarked ? favorites : rest).add(conversation);
  }
  return [...favorites, ...rest];
}
