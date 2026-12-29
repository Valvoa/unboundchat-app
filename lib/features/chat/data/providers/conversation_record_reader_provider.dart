// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../domain/repositories/conversation_repository.dart';

final conversationRecordReaderProvider = Provider<ConversationRecordReader>(
  (ref) => _DriftConversationRecordReader(ref.watch(databaseProvider)),
);

final class _DriftConversationRecordReader implements ConversationRecordReader {
  const _DriftConversationRecordReader(this._db);

  final AppDatabase _db;

  @override
  Stream<Conversation?> watchConversation(int id) {
    final query = _db.select(_db.conversations)
      ..where((row) => row.id.equals(id));
    return query.watchSingleOrNull();
  }
}
