// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';

/// Repository interface for message operations
abstract class MessageRepository {
  /// Create a new message
  /// Returns null when the conversation was deleted before the insert could
  /// commit.
  Future<Message?> createMessage({
    required int conversationId,
    required String content,
    required MessageRole role,
    MessageStatus status = MessageStatus.sent,
    String? modelId,
    int? tokenCount,
  });

  /// Get all messages for a conversation
  Future<List<Message>> getMessages(int conversationId);

  /// Get paginated messages for a conversation.
  ///
  /// Returns [limit] messages, optionally before [before]. The cursor uses the
  /// same `(createdAt, id)` order as the query so equal timestamps and rows
  /// inserted later by sync cannot be skipped.
  Future<List<Message>> getMessagesPaginated(
    int conversationId, {
    int limit = 50,
    MessagePageCursor? before,
  });

  /// Get total message count for a conversation
  Future<int> getMessageCount(int conversationId);

  /// Get a single message by ID
  Future<Message?> getMessage(int id);

  /// Update message status
  /// Returns false when the message no longer exists.
  Future<bool> updateStatus(int id, MessageStatus status);

  /// Update message content (for streaming)
  /// Returns false when the message no longer exists.
  Future<bool> updateContent(int id, String content);

  /// Batch-flush a streaming row without a SELECT, transaction or sync work.
  /// Falls back to [updateContent] if the row is no longer streaming, so false
  /// still means the row is gone rather than merely having changed status.
  Future<bool> updateStreamingContent(int id, String content);

  /// Append only when the live row still has the expected UTF-8 byte length.
  /// A mismatch lets the caller replace the whole snapshot and resync.
  Future<StreamingContentAppendResult> appendStreamingContent(
    int id,
    String suffix,
    int expectedBytes,
  );

  /// Prepare an existing user message to be sent again.
  ///
  /// Updates the user message in place so its attachments and stable identity
  /// are preserved. The existing suffix remains visible until
  /// [commitUserMessageResend] confirms that provider streaming started.
  Future<Message?> prepareUserMessageForResend({
    required int conversationId,
    required int userMessageId,
    required String content,
    required int tokenCount,
  });

  /// Removes the staged resend suffix after streaming has started, preserving
  /// the new assistant placeholder. Synced rows become tombstones and purely
  /// local rows are removed.
  Future<bool> commitUserMessageResend({
    required int conversationId,
    required int userMessageId,
    required int assistantMessageId,
  });

  /// Persist the final assistant content, mark it sent, and enqueue it for sync.
  /// Returns false when the message no longer exists.
  Future<bool> completeStreamingMessage(int id, String content);

  /// Marks process-interrupted streaming rows terminal without changing their
  /// partial content, then queues their latest snapshots for sync.
  Future<int> reconcileInterruptedStreamingMessages();

  /// Update message token count (legacy, estimated)
  Future<void> updateTokenCount(int id, int tokenCount);

  /// Update message token usage from API (actual counts)
  Future<void> updateTokenUsage(
    int id, {
    int? promptTokens,
    int? completionTokens,
  });

  /// Update message thinking/reasoning content
  /// Returns false when the message no longer exists.
  Future<bool> updateThinkingContent(int id, String thinkingContent);

  /// Update message generation ID (for cost tracking)
  Future<void> updateGenerationId(int id, String generationId);

  /// Update message cost
  Future<void> updateCost(int id, double cost);

  /// Atomically add to a message's denormalized cost aggregate.
  ///
  /// Returns false when the message no longer exists.
  Future<bool> incrementCost(int id, double amount);

  /// Save a pending agent generation and its known hold, if any.
  Future<bool> holdAgentCost(int id, String generationId, double? amount);

  /// Settle one generation exactly once in the message's cost receipt.
  Future<bool> settleAgentCost(int id, String generationId, double amount);

  /// Atomically marks web search used and adds to its cost breakdown.
  ///
  /// Returns false when the message no longer exists.
  Future<bool> incrementSearchCost(int id, double amount);

  /// Update web search info for a message
  Future<void> updateWebSearchInfo(
    int id, {
    required bool webSearchUsed,
    double? searchCost,
  });

  /// Atomically merges one local draft without sync revisions or queue writes.
  Future<void> updateUiBlockState(
    int id,
    String key,
    Map<String, dynamic>? state, {
    bool Function()? isCurrent,
  });

  /// Update request metadata for a message (JSON string)
  Future<void> updateRequestMetadata(int id, String? requestMetadata);

  /// Update tool calls JSON on an assistant message
  Future<void> updateToolCalls(int id, String? toolCallsJson);

  /// Update tool call ID on a tool result message
  Future<void> updateToolCallId(int id, String? toolCallId);

  /// Create a tool result message
  /// Returns null when the conversation was deleted before the insert could
  /// commit.
  Future<Message?> createToolResultMessage({
    required int conversationId,
    required String content,
    required String toolCallId,
    String? modelId,
  });

  /// Get total cost for a conversation from messages table.
  @Deprecated('Use CostEventRepository.getConversationCost instead')
  Future<double> getConversationCost(int conversationId);

  /// Get total search cost for a conversation from messages table.
  @Deprecated('Use CostEventRepository.getConversationSearchCost instead')
  Future<double> getConversationSearchCost(int conversationId);

  // === Citation methods ===

  /// Add a citation to a message
  Future<Citation> addCitation({
    required int messageId,
    required String url,
    String? title,
    String? snippet,
    int? startIndex,
    int? endIndex,
    int? citationIndex,
  });

  /// Get all citations for a message
  Future<List<Citation>> getCitations(int messageId);

  /// Watch citations for a message
  Stream<List<Citation>> watchCitations(int messageId);

  /// Delete all citations for a message
  Future<void> deleteCitations(int messageId);

  // === Search image methods ===

  /// Add a search image to a message
  Future<SearchImage> addSearchImage({
    required int messageId,
    required String url,
    String? thumbnailUrl,
    String? title,
    String? sourceUrl,
    String? sourceName,
    int? width,
    int? height,
  });

  /// Get all search images for a message
  Future<List<SearchImage>> getSearchImages(int messageId);

  /// Watch search images for a message
  Stream<List<SearchImage>> watchSearchImages(int messageId);

  /// Delete all search images for a message
  Future<void> deleteSearchImages(int messageId);

  /// Delete a message
  Future<void> deleteMessage(int id);

  /// Delete all messages for a conversation
  Future<void> deleteAllMessages(int conversationId);

  /// Watch messages for a conversation
  Stream<List<Message>> watchMessages(int conversationId);

  /// Watch the raw content of the newest non-deleted message in a
  /// conversation, or null when the conversation has no such message.
  Stream<String?> watchLatestMessageContent(int conversationId);

  /// Search messages across all conversations
  Future<List<MessageSearchResult>> searchMessages(String query);

  /// Finds the best message in each matching, non-private local conversation.
  Future<List<ConversationSearchHit>> searchConversations(
    String query, {
    int limit = 10,
    int? currentConversationId,
    Set<int> excludeConversationIds = const {},
    DateTime? after,
    DateTime? before,
    String? sort,
    Set<MessageRole> roles = const {MessageRole.user, MessageRole.assistant},
  });

  /// Get total cost for messages within a date range.
  @Deprecated('Use CostEventRepository.getCostInDateRange instead')
  Future<double> getCostInDateRange(DateTime start, DateTime end);
}

enum StreamingContentAppendResult { appended, mismatch, missing }

/// A ranked full-text match with its owning conversation.
class ConversationSearchHit {
  const ConversationSearchHit({
    required this.conversation,
    required this.message,
    required this.rank,
  });

  final Conversation conversation;
  final Message message;
  final double rank;
}

/// Stable cursor for the chronological message order.
class MessagePageCursor {
  final DateTime createdAt;
  final int id;

  const MessagePageCursor({required this.createdAt, required this.id});

  factory MessagePageCursor.fromMessage(Message message) {
    return MessagePageCursor(createdAt: message.createdAt, id: message.id);
  }
}

/// Result of a message search including conversation context
class MessageSearchResult {
  final Message message;
  final int conversationId;
  final String conversationTitle;
  final SearchSnippet? snippet;
  final SearchTextRange? primaryMatchRange;

  MessageSearchResult({
    required this.message,
    required this.conversationId,
    required this.conversationTitle,
    this.snippet,
    this.primaryMatchRange,
  });

  SearchNavigationTarget toNavigationTarget(String query) {
    return SearchNavigationTarget(
      conversationId: conversationId,
      messageId: message.id,
      query: query,
      contentRange: primaryMatchRange,
    );
  }
}

/// UTF-16 code-unit range inside a searchable text value.
class SearchTextRange {
  final int start;
  final int end;

  const SearchTextRange({required this.start, required this.end});

  bool isValidFor(String text) {
    return start >= 0 && end > start && end <= text.length;
  }

  SearchTextRange shift(int delta) {
    return SearchTextRange(start: start + delta, end: end + delta);
  }

  static List<SearchTextRange> literalMatches(String text, String query) {
    if (query.isEmpty || text.isEmpty) return const [];

    final lowerText = text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    final ranges = <SearchTextRange>[];
    var cursor = 0;

    while (cursor < text.length) {
      final hit = lowerText.indexOf(lowerQuery, cursor);
      if (hit == -1) break;
      ranges.add(SearchTextRange(start: hit, end: hit + query.length));
      cursor = hit + query.length;
    }

    return ranges;
  }

  static List<SearchTextRange> sanitizeForText(
    String text,
    Iterable<SearchTextRange> ranges,
  ) {
    final sorted = ranges.where((range) => range.isValidFor(text)).toList()
      ..sort((a, b) {
        final byStart = a.start.compareTo(b.start);
        return byStart != 0 ? byStart : a.end.compareTo(b.end);
      });

    final sanitized = <SearchTextRange>[];
    var lastEnd = -1;
    for (final range in sorted) {
      if (range.start < lastEnd) continue;
      sanitized.add(range);
      lastEnd = range.end;
    }
    return sanitized;
  }
}

/// A shortened search preview plus ranges to highlight within that preview.
class SearchSnippet {
  final String text;
  final List<SearchTextRange> ranges;

  const SearchSnippet({required this.text, this.ranges = const []});
}

/// Target produced by search result selection.
class SearchNavigationTarget {
  final int conversationId;
  final int? messageId;
  final String query;
  final SearchTextRange? contentRange;

  const SearchNavigationTarget({
    required this.conversationId,
    this.messageId,
    this.query = '',
    this.contentRange,
  });

  bool get isMessageTarget => messageId != null;

  /// URI-only message links are consumed once, even if layout rebuilds them.
  /// Search selections keep their own identity so selecting a match again jumps.
  bool sameNavigationAs(SearchNavigationTarget? other) =>
      identical(this, other) ||
      (other != null &&
          query.isEmpty &&
          other.query.isEmpty &&
          contentRange == null &&
          other.contentRange == null &&
          conversationId == other.conversationId &&
          messageId == other.messageId);
}
