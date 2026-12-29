// SPDX-License-Identifier: MIT
part of 'message_repository_impl.dart';

/// Coalesced transcript reads compare rows before rebuilding their consumers.
extension _MessageRepositoryWatch on MessageRepositoryImpl {
  Stream<List<Citation>> _watchCitations(int messageId) {
    final query = _db.select(_db.citations)
      ..where((t) => t.messageId.equals(messageId))
      ..orderBy([(t) => OrderingTerm.asc(t.citationIndex)]);
    return watchConversationStore(
      _db,
      TableUpdateQuery.onTable(_db.citations),
      query.get,
      equivalent: listEquals,
      failureEvent: LogEvents.chatMessageListLoadFailed,
      failureCode: AppErrorCode.asyncReadFailed,
      workKind: UiWorkKind.transcriptQuery,
    );
  }

  Stream<List<SearchImage>> _watchSearchImages(int messageId) {
    final query = _db.select(_db.searchImages)
      ..where((t) => t.messageId.equals(messageId))
      ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]);
    return watchConversationStore(
      _db,
      TableUpdateQuery.onTable(_db.searchImages),
      query.get,
      equivalent: listEquals,
      failureEvent: LogEvents.chatMessageListLoadFailed,
      failureCode: AppErrorCode.asyncReadFailed,
      workKind: UiWorkKind.transcriptQuery,
    );
  }

  Stream<List<Message>> _watchMessages(int conversationId) {
    final query = _db.select(_db.messages)
      ..where((t) => t.isDeleted.equals(false))
      ..where((t) => t.conversationId.equals(conversationId))
      ..orderBy([
        (t) => OrderingTerm.asc(t.createdAt),
        (t) => OrderingTerm.asc(t.id),
      ]);
    return watchConversationStore(
      _db,
      TableUpdateQuery.onTable(_db.messages),
      query.get,
      equivalent: listEquals,
      failureEvent: LogEvents.chatMessageListLoadFailed,
      failureCode: AppErrorCode.asyncReadFailed,
      workKind: UiWorkKind.transcriptQuery,
    );
  }
}
