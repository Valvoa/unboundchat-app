// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// The read mark as it stood when the reader opened this conversation.
///
/// The Hermes surface advances the read mark after the transcript paints.
/// The divider keeps the opening watermark, so subsequent read writes cannot
/// erase the boundary the reader arrived at. The snapshot is taken BEFORE
/// those writes and pinned for the whole visit: the first call for a conversation
/// wins, every later conversation row — including the one the mark-read write
/// produces — is ignored.
///
/// A visit ends when the screen state is disposed, which is why nothing here
/// needs to be reset on the way out: the next visit builds a new instance and
/// snapshots the (now advanced) mark.
class _HermesUnreadVisit {
  int? _conversationId;
  DateTime? _snapshot;
  bool _dismissed = false;

  /// The instant the transcript treats as "everything up to here was seen",
  /// or null when there is nothing to mark — never read, or already dismissed.
  ///
  /// A null `lastReadAt` means the conversation has never been opened on this
  /// device. Treating that as "all unread" would light up a whole imported
  /// history, so it is treated as fully read instead.
  DateTime? get dividerSince => _dismissed ? null : _snapshot;

  /// Pins the snapshot for [conversation], or keeps the one already pinned.
  void observe(Conversation conversation) {
    if (_conversationId == conversation.id) return;
    _conversationId = conversation.id;
    _snapshot = conversation.lastReadAt;
    _dismissed = false;
  }

  /// Retires the divider for the rest of this visit.
  ///
  /// Sending is the reader saying they are caught up, and a divider left
  /// hanging above their own new message reads as a bug. Everything that
  /// arrives afterwards is simply the live conversation.
  void dismiss() => _dismissed = true;
}
