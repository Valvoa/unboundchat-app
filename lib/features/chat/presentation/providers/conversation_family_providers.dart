// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../domain/conversation_families.dart';
import '../../domain/conversation_list_item.dart';
import 'conversation_list_ports.dart';

/// Parent chats whose earlier agent threads are shown. In memory for the app
/// session only, shared by the phone list and the desktop sidebar.
final conversationFamilyExpansionProvider =
    NotifierProvider<ConversationFamilyExpansion, Set<int>>(
      ConversationFamilyExpansion.new,
    );

/// Collapsed by default; a new identity starts collapsed again.
class ConversationFamilyExpansion extends Notifier<Set<int>> {
  @override
  Set<int> build() {
    ref.watch(localDataIdentityProvider);
    return const {};
  }

  void toggle(int parentId) => state = state.contains(parentId)
      ? ({...state}..remove(parentId))
      : {...state, parentId};
}

/// The list rows to render. Only the all-chats list groups agent threads under
/// their parents; every other list stays flat with the thread marker. A busy
/// or [selectedId] thread is never folded away.
List<ConversationListEntry> watchConversationListEntries(
  WidgetRef ref,
  List<ConversationListItem> items, {
  required bool grouped,
  int? selectedId,
}) {
  if (!grouped) return flatConversationEntries(items);
  return shapeConversationFamilies(
    items,
    expandedParents: ref.watch(conversationFamilyExpansionProvider),
    keepVisible: {...ref.watch(conversationListBusyProvider).keys, ?selectedId},
  );
}
