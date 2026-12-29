// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';

/// When a chat last had something in it: what orders every chat list and the
/// time its row shows.
///
/// `updatedAt` is the sync last-writer-wins clock. Renaming a chat, switching
/// its model or moving it to a project also moves it, so a list ordered by it
/// put a renamed chat on top with the rename's time (1.5.157 phone check,
/// 4.2). A local chat's activity is its newest live message, or its creation
/// when it has none.
///
/// Hermes channels keep `updatedAt`: there it only follows message activity,
/// so lists that mix both kinds interleave on the same meaning.
abstract final class ConversationActivity {
  /// The activity of [conversation], given the projection's value for a local
  /// chat.
  ///
  /// Until the projection has the row (its first load, or a chat created a
  /// moment ago) the row's own `updatedAt` stands in; for a new chat that is
  /// its creation.
  static DateTime of(Conversation conversation, {DateTime? localActivity}) =>
      conversation.kind == ConversationKind.local
      ? localActivity ?? conversation.updatedAt
      : conversation.updatedAt;
}

/// The read-only projection behind [ConversationActivity].
abstract interface class ConversationActivityReader {
  /// The activity of every live local chat, by id.
  ///
  /// One query covers the whole list, however many rows are on screen.
  Stream<Map<int, DateTime>> watchLocalConversationActivity();
}
