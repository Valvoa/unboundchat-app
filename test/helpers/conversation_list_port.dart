// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';

ConversationListItem item(
  int id, {
  bool archived = false,
  ConversationListPendingMutation? pending,
}) => ConversationListItem(
  localConversationId: id,
  kind: id.isOdd ? ConversationKind.hermesRelay : ConversationKind.local,
  title: 'Saved chat $id',
  engineLabel: 'My server $id',
  activityAt: DateTime(2026, 10, 20),
  createdAt: DateTime(2026, 10, 20),
  preview: 'Saved private words',
  unread: true,
  archived: archived,
  availability: ConversationListAvailability.unavailable,
  origin: ConversationListOrigin.cron,
  pendingMutation: pending,
);

class ListPort implements ConversationListPort {
  ListPort({this.items});
  final Stream<List<ConversationListItem>>? items;
  List<ConversationListItem> rows = [item(1), item(2)];
  final updates = StreamController<List<ConversationListItem>>.broadcast();
  Completer<ConversationMutationOutcome>? deleting;
  int renameCalls = 0;
  int deleteCalls = 0;
  @override
  Stream<List<ConversationListItem>> watchItems() async* {
    final source = items;
    if (source != null) {
      yield* source;
      return;
    }
    yield rows;
    yield* updates.stream;
  }

  @override
  Future<ConversationMutationOutcome> setArchived(int id, bool archived) async {
    rows = [
      for (final r in rows)
        r.localConversationId == id ? item(id, archived: archived) : r,
    ];
    updates.add(rows);
    return ConversationMutationOutcome.confirmed;
  }

  @override
  Future<ConversationMutationOutcome> rename(int id, String title) async {
    renameCalls++;
    return ConversationMutationOutcome.confirmed;
  }

  @override
  Future<ConversationMutationOutcome> delete(int id) async {
    deleteCalls++;
    return deleting!.future;
  }
}
