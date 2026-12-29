// SPDX-License-Identifier: MIT
/// A durable, device-local notice at a saved transcript boundary.
final class HermesMissedMessagesNotice {
  const HermesMissedMessagesNotice({
    required this.id,
    required this.messageCount,
    required this.afterMessageId,
  });

  /// Stable within this gateway, including after adjacent gaps merge.
  final String id;

  /// All missed messages accumulated before this notice was shown.
  final int messageCount;

  /// Local message before the gap, or zero when no older message exists.
  final int afterMessageId;
}

/// Presentation of saved gaps stays separate from cursor and ACK recovery.
abstract interface class HermesMissedMessagesRepository {
  Stream<List<HermesMissedMessagesNotice>> watchMissedMessages(
    int conversationId,
  );

  /// Freezes the shown total; it never removes the notice from history.
  Future<void> markMissedMessagesShown(
    int conversationId,
    String noticeId, {
    int? expectedMessageCount,
  });
}
