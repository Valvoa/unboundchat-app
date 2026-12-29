// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import 'conversation_unread.dart';

/// A snapshot of the transcript that actually painted, independent of seconds.
typedef ConversationReadBoundary = ({int messageId, int? pendingMessageId});

ConversationReadBoundary readBoundaryFor(List<Message> messages) =>
    _boundaryFor(messages).boundary;

/// The Hermes screen's read mark: [readBoundaryFor], except that a trailing
/// draft ([ConversationUnread.hermesAwaitsAnswer]) stays in the pending
/// exchange, and [through] stops one stored second before it so the answer
/// that later replaces the draft in place is still unread. It stops in the
/// draft's own second when the read prefix already holds an answer there.
///
/// Null [through] stays null; a non-null one never becomes null.
({ConversationReadBoundary boundary, DateTime? through}) hermesReadMark(
  List<Message> messages,
  DateTime? through,
) {
  final mark = _boundaryFor(
    messages,
    awaitsAnswer: ConversationUnread.hermesAwaitsAnswer,
  );
  final draftAt = mark.awaiting?.createdAt;
  final answerRead = mark.read.any(
    (m) =>
        m.role == MessageRole.assistant &&
        m.hermesUnreadEligible == true &&
        m.createdAt == draftAt,
  );
  final limit = draftAt?.subtract(Duration(seconds: answerRead ? 0 : 1));
  return (
    boundary: mark.boundary,
    through: through != null && limit != null && limit.isBefore(through)
        ? limit
        : through,
  );
}

/// [awaiting] is the first row for which [awaitsAnswer] holds in the trailing
/// run. Such rows join that run like user and tool rows; the pending exchange
/// then starts at the first of them. A `sending` or `streaming` row fixes the
/// pending row first, and the scan goes on only to find the trailing run, so a
/// draft an answer already followed is never [awaiting]. [read] is the prefix.
({ConversationReadBoundary boundary, Message? awaiting, Iterable<Message> read})
_boundaryFor(List<Message> messages, {bool Function(Message)? awaitsAnswer}) {
  final ordered = [...messages.where((m) => !m.isDeleted)]
    ..sort((a, b) {
      final time = a.createdAt.compareTo(b.createdAt);
      return time == 0 ? a.id.compareTo(b.id) : time;
    });
  bool awaits(Message message) => awaitsAnswer?.call(message) ?? false;
  int? runStart;
  int? runAwaiting;
  int? pending;
  for (var i = 0; i < ordered.length; i++) {
    final message = ordered[i];
    if (pending == null &&
        (message.status == MessageStatus.streaming ||
            message.status == MessageStatus.sending)) {
      pending = runStart ?? i;
      if (awaitsAnswer == null) break;
    }
    if (awaits(message)) {
      runStart ??= i;
      runAwaiting ??= i;
    } else if (message.role == MessageRole.user ||
        message.role == MessageRole.tool) {
      runStart ??= i;
    } else {
      runStart = null;
      runAwaiting = null;
    }
  }
  pending ??= runAwaiting ?? runStart;
  final end = pending ?? ordered.length;
  return (
    boundary: (
      messageId: end == 0 ? 0 : ordered[end - 1].id,
      pendingMessageId: pending == null ? null : ordered[pending].id,
    ),
    awaiting: runAwaiting == null ? null : ordered[runAwaiting],
    read: ordered.take(end),
  );
}

abstract interface class ExactConversationReadRepository {
  Future<void> markReadExact(
    int conversationId,
    ConversationReadBoundary boundary,
    DateTime legacyReadThrough,
  );
}
