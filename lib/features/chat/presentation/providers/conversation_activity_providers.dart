// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../data/providers/conversation_activity_reader_provider.dart';
import '../../domain/conversation_activity.dart';

/// The last activity of every local chat.
///
/// One shared projection for the chat list, the project chat tab and the
/// desktop sidebar, so every row reads its time from one query. The lists
/// themselves are ordered by the same rule in their own query.
final localConversationActivityProvider =
    StreamProvider.autoDispose<Map<int, DateTime>>((ref) {
      final reader = ref.watch(conversationActivityReaderProvider);
      return reader.watchLocalConversationActivity();
    });

/// The time a conversation row shows: see [ConversationActivity].
DateTime watchConversationActivityAt(WidgetRef ref, Conversation conversation) {
  if (conversation.kind != ConversationKind.local) {
    return ConversationActivity.of(conversation);
  }
  final id = conversation.id;
  final localActivity = ref.watch(
    localConversationActivityProvider.select((activity) => activity.value?[id]),
  );
  return ConversationActivity.of(conversation, localActivity: localActivity);
}
