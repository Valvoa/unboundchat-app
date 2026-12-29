// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import 'tables.dart';

/// Exact device projection. Shared identities survive different local row IDs.
class ConversationReadCursors extends Table {
  IntColumn get conversationId =>
      integer().references(Conversations, #id, onDelete: KeyAction.cascade)();
  IntColumn get messageId => integer()();
  IntColumn get messageCreatedAt => integer()();
  TextColumn get seenIdentitiesJson => text().nullable()();
  TextColumn get messageIdentity => text().nullable()();
  IntColumn get pendingMessageId => integer().nullable()();
  TextColumn get pendingIdentity => text().nullable()();

  @override
  Set<Column> get primaryKey => {conversationId};
}

/// Encrypted cloud preferences survive missing/deleted local conversations.
/// Microseconds retain toggle ordering; Drift DateTimes store whole seconds.
class ConversationPreferences extends Table {
  TextColumn get readCursorJson => text().nullable()();
  IntColumn get id => integer().autoIncrement()();
  TextColumn get identity => text().unique()();
  TextColumn get syncId => text().unique()();
  BoolColumn get isBookmarked => boolean()();
  IntColumn get editedAtMicros => integer()();
  IntColumn get serverRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(true))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}
