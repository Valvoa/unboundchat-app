// SPDX-License-Identifier: MIT
import '../../../core/database/tables.dart' show ConversationKind;
import 'conversation_list_item.dart';

/// How one row relates to an agent-thread family in the chat list.
sealed class ConversationFamilyRole {
  const ConversationFamilyRole();
}

/// An ordinary row: no family, no thread marker.
final class ConversationFamilyNone extends ConversationFamilyRole {
  const ConversationFamilyNone();
  @override
  bool operator ==(Object other) => other is ConversationFamilyNone;
  @override
  int get hashCode => (ConversationFamilyNone).hashCode;
}

/// A chat that heads a family of [threadCount] agent threads.
final class ConversationFamilyParent extends ConversationFamilyRole {
  const ConversationFamilyParent({required this.threadCount});
  final int threadCount;
  @override
  bool operator ==(Object other) =>
      other is ConversationFamilyParent && threadCount == other.threadCount;
  @override
  int get hashCode => Object.hash(ConversationFamilyParent, threadCount);
}

/// An agent thread shown directly under its parent.
final class ConversationFamilyThread extends ConversationFamilyRole {
  const ConversationFamilyThread({
    required this.parentTitle,
    required this.dateTitle,
  });

  /// The parent's saved title, untrimmed; may be empty.
  final String parentTitle;

  /// The saved title would only repeat the parent's or a sibling's, or is
  /// empty, so the row shows its creation date instead.
  final bool dateTitle;
  @override
  bool operator ==(Object other) =>
      other is ConversationFamilyThread &&
      parentTitle == other.parentTitle &&
      dateTitle == other.dateTitle;
  @override
  int get hashCode =>
      Object.hash(ConversationFamilyThread, parentTitle, dateTitle);
}

/// An agent thread shown outside a family: it keeps its own title and avatar
/// and carries the thread marker.
final class ConversationFamilyFlatThread extends ConversationFamilyRole {
  const ConversationFamilyFlatThread();
  @override
  bool operator ==(Object other) => other is ConversationFamilyFlatThread;
  @override
  int get hashCode => (ConversationFamilyFlatThread).hashCode;
}

/// One entry of the shaped chat list.
sealed class ConversationListEntry {
  const ConversationListEntry();
}

/// A chat row.
final class ConversationListRow extends ConversationListEntry {
  const ConversationListRow(this.item, this.role);
  final ConversationListItem item;
  final ConversationFamilyRole role;
}

/// The row that shows or hides a family's older threads.
final class ConversationListEarlierThreads extends ConversationListEntry {
  const ConversationListEarlierThreads({
    required this.parent,
    required this.hiddenCount,
    required this.expanded,
  });
  final ConversationListItem parent;

  /// Threads hidden while the family is collapsed; always at least 2.
  final int hiddenCount;
  final bool expanded;
}

/// The newest threads of a family that are always shown.
const conversationFamilyAlwaysVisibleThreads = 2;

bool _isAgentThread(ConversationListItem item) =>
    item.kind == ConversationKind.hermesRelay &&
    (item.origin == ConversationListOrigin.agentThread ||
        item.origin == ConversationListOrigin.cron);

ConversationFamilyRole _flatRole(ConversationListItem item) =>
    _isAgentThread(item)
    ? const ConversationFamilyFlatThread()
    : const ConversationFamilyNone();

int _newestFirst(ConversationListItem a, ConversationListItem b) {
  final activity = b.activityAt.compareTo(a.activityAt);
  return activity != 0
      ? activity
      : b.localConversationId.compareTo(a.localConversationId);
}

/// Rows in their given order; agent threads carry the thread marker. For
/// every list except all chats (archive, favorites, folders, projects, search
/// and one agent's chats).
List<ConversationListEntry> flatConversationEntries(
  List<ConversationListItem> items,
) => [for (final item in items) ConversationListRow(item, _flatRole(item))];

/// Groups agent threads under their parent chat for the all-chats list.
///
/// A thread groups only when its parent is an unarchived, non-thread row of
/// [items]; every other row stays flat and keeps its order. [items] come
/// newest first, so a family takes the place of its first member: it sorts by
/// its newest member. Within a family the newest threads, and any
/// thread that is unread, has pending work or is in [keepVisible], are always
/// shown; two or more others fold behind one toggle that follows them, and
/// appear after it when the parent is in [expandedParents]. Every item stays
/// reachable.
List<ConversationListEntry> shapeConversationFamilies(
  List<ConversationListItem> items, {
  Set<int> expandedParents = const {},
  Set<int> keepVisible = const {},
}) {
  final byId = {for (final item in items) item.localConversationId: item};
  final threadsOf = <int, List<ConversationListItem>>{};
  for (final item in items) {
    final parent = byId[item.parentConversationId];
    // Threads nest one level: an agent thread never heads a family.
    if (!_isAgentThread(item) ||
        parent == null ||
        parent.archived ||
        _isAgentThread(parent)) {
      continue;
    }
    threadsOf.putIfAbsent(parent.localConversationId, () => []).add(item);
  }
  final familyOf = {
    for (final MapEntry(key: parentId, value: threads) in threadsOf.entries)
      for (final thread in threads) thread.localConversationId: parentId,
  };
  final entries = <ConversationListEntry>[];
  final placed = <int>{};
  for (final item in items) {
    final id = item.localConversationId;
    final parentId = familyOf[id] ?? (threadsOf.containsKey(id) ? id : null);
    if (parentId == null) {
      entries.add(ConversationListRow(item, _flatRole(item)));
    } else if (placed.add(parentId)) {
      entries.addAll(
        _family(
          byId[parentId]!,
          threadsOf[parentId]!..sort(_newestFirst),
          expanded: expandedParents.contains(parentId),
          keepVisible: keepVisible,
        ),
      );
    }
  }
  return entries;
}

List<ConversationListEntry> _family(
  ConversationListItem parent,
  List<ConversationListItem> threads, {
  required bool expanded,
  required Set<int> keepVisible,
}) {
  final parentTitle = parent.title.trim();
  final titleCounts = <String, int>{};
  for (final thread in threads) {
    final title = thread.title.trim();
    titleCounts[title] = (titleCounts[title] ?? 0) + 1;
  }
  ConversationListRow row(ConversationListItem thread) {
    final title = thread.title.trim();
    return ConversationListRow(
      thread,
      ConversationFamilyThread(
        parentTitle: parent.title,
        dateTitle:
            title.isEmpty || title == parentTitle || titleCounts[title]! > 1,
      ),
    );
  }

  bool shown(int i) =>
      i < conversationFamilyAlwaysVisibleThreads ||
      threads[i].unread ||
      threads[i].pendingMutation != null ||
      keepVisible.contains(threads[i].localConversationId);
  final earlier = [
    for (var i = 0; i < threads.length; i++)
      if (!shown(i)) threads[i],
  ];
  final head = ConversationListRow(
    parent,
    ConversationFamilyParent(threadCount: threads.length),
  );
  // A toggle that would reveal a single row is never shown.
  if (earlier.length < 2) return [head, for (final t in threads) row(t)];
  // The toggle keeps its place, so focus stays on it when it opens.
  return [
    head,
    for (var i = 0; i < threads.length; i++)
      if (shown(i)) row(threads[i]),
    ConversationListEarlierThreads(
      parent: parent,
      hiddenCount: earlier.length,
      expanded: expanded,
    ),
    if (expanded)
      for (final thread in earlier) row(thread),
  ];
}
