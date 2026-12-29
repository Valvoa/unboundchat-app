// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../hermes/hermes_messenger.dart' show hermesLimitedCopyMarker;
import 'hermes_cron_delivery.dart';
import 'hermes_home_notice.dart';
import 'hermes_message_buttons.dart';
import 'hermes_tool_activity.dart';

/// What "unread" means for a chat in the chat list and the desktop sidebar.
///
/// `updatedAt` is the sync last-writer-wins clock. Renaming a chat, filing it,
/// switching its model, a title that finishes after the reader left, and a
/// pull of any of those from another device all move it, so it cannot say
/// whether there is anything new to read (1.5.156 phone check, N17).
///
/// A local chat is unread only when its transcript holds a finished
/// assistant message the reader has not seen: one created after the read
/// watermark. The reader's own messages never count, wherever they were sent
/// from. A reply that is still streaming is not news yet; it counts when it
/// completes with visible answer content. Fresh tool-call rows never count;
/// a final answer may retain its tool history.
///
/// A reply is dated by the message that asked for it. Before 1.5.157 the
/// open chat marked read through `updatedAt`, which a streaming assistant
/// placeholder never moves, so those watermarks stop at the prompt and fall
/// just short of the reply the reader watched arrive. Devices still on older
/// builds keep syncing such watermarks. An assistant message that directly
/// follows a user or tool message at or before the watermark was therefore
/// seen. Any other assistant message after the watermark is new: an agent's
/// follow-up, a scheduled post, or a reply to a prompt sent from another
/// device whose read mark has not arrived yet.
///
/// That legacy rule reads a mark at the prompt as "the reply was seen", and a
/// placeholder keeps the `createdAt` of the moment it started. So the open
/// chat never marks into an exchange that is still running, nor past the
/// newest message its transcript shows: see [readThrough]. A reply the reader
/// left before it finished stays after the mark together with its prompt,
/// and becomes unread when it settles (1.5.157 phone check, 4.3; 1.5.158
/// phone check, N23).
///
/// Hermes uses inbound content dated by its original message, not edits or
/// the activity clock. Stock tool progress and lifecycle rows are not answers.
/// Authenticated prompts and media do count: they need the reader's attention.
abstract final class ConversationUnread {
  /// Read marks are stored in whole seconds, so "just before" a message is
  /// one stored second earlier.
  static const _storedResolution = Duration(seconds: 1);

  /// Whether a saved inbound Hermes message has something new to read.
  ///
  /// Stock has no final/draft bit. Keep ordinary prose rather than guess from
  /// words like "thinking"; only its known tool, status and 💬 progress forms
  /// are excluded. Mixed bubbles retain any prose outside those forms.
  static bool hermesHasVisibleContent(
    String content, {
    bool hasPrompt = false,
    bool hasMedia = false,
  }) {
    if (hasPrompt || hasMedia) return true;
    if (isStockHermesHomeNotice(content)) return false;
    final body = _hermesBody(content);
    if (body.hasButtons) return true;
    content = body.text;
    if (parseHermesLifecycleAck(content) != null) return false;
    final activity = parseHermesToolActivity(content);
    final prose = activity?.proseText ?? content;
    return prose.split('\n').any((line) {
      final text = line.trim();
      return text.isNotEmpty && !text.startsWith('💬 ');
    });
  }

  /// Whether a saved inbound Hermes row is a draft its answer may still
  /// replace: sent, classified as nothing to read yet, and neither a
  /// lifecycle ack nor the stock home notice, which never become answers.
  /// An unclassified row (null) does not count.
  static bool hermesAwaitsAnswer(Message message) =>
      message.role == MessageRole.assistant &&
      message.status == MessageStatus.sent &&
      !message.isDeleted &&
      message.hermesUnreadEligible == false &&
      !isStockHermesHomeNotice(message.content) &&
      parseHermesLifecycleAck(_hermesBody(message.content).text) == null;

  /// The bubble text without the limited-copy marker, cron envelope and
  /// buttons, and whether it carries any buttons.
  static ({String text, bool hasButtons}) _hermesBody(String content) {
    if (content.startsWith(hermesLimitedCopyMarker)) {
      content = content.substring(hermesLimitedCopyMarker.length);
    }
    content = parseHermesCronDelivery(content)?.body ?? content;
    final buttons = parseHermesMessageButtons(content);
    return (
      text: buttons?.body ?? content,
      hasButtons: buttons?.rows.isNotEmpty ?? false,
    );
  }

  /// The watermark an open chat writes: everything the transcript shows, or
  /// null when it shows nothing to mark.
  ///
  /// A local chat reads through its newest message, so a reply that settled
  /// on screen is never left behind the mark. The chat row's `updatedAt` is
  /// no lower bound: a send stores the row before the transcript shows the
  /// prompt (the model write, a new chat's first row, or the row update
  /// that streams in ahead of its prompt). A mark at that `updatedAt` shares
  /// the stored second of the prompt that follows, so the legacy rule above
  /// read the reply the reader never saw as seen (1.5.158 phone check, N23).
  /// Builds up to 1.5.156 still compare `updatedAt` with the mark, so they
  /// may call a chat unread after a rename, a model switch or a title until
  /// it is opened there.
  ///
  /// [inProgressSince] is where an exchange still running starts (see
  /// [transcriptBounds]). The mark then stops one stored second before it:
  /// a mark at the prompt would tell the legacy rule that the reply was seen,
  /// and one at the placeholder would cover a reply the reader has not seen
  /// finish. Older builds briefly call such a chat unread, which is what it
  /// is until the reply settles on screen.
  ///
  /// Both values come from stored rows, never from this device's clock, so
  /// the mark lands on the same clock as the messages it is compared with.
  /// Hermes clamps its watermark to `updatedAt`, so it keeps that value.
  static DateTime? readThrough(
    Conversation conversation, {
    DateTime? newestMessageAt,
    DateTime? inProgressSince,
  }) {
    if (conversation.kind != ConversationKind.local) {
      return conversation.updatedAt;
    }
    var through = newestMessageAt;
    if (through != null && inProgressSince != null) {
      final limit = inProgressSince.subtract(_storedResolution);
      if (through.isAfter(limit)) through = limit;
    }
    return through;
  }

  /// What [readThrough] needs from a transcript given in transcript order:
  /// its newest message, and where the exchange still in progress starts.
  ///
  /// An exchange is in progress while a message streams, from the first user
  /// or tool message of the run it answers, and while a run of user or tool
  /// messages has no reply yet. A prompt sent while the reply streams belongs
  /// to the same exchange. Null when every exchange on screen has settled.
  static ({DateTime? newest, DateTime? inProgressSince}) transcriptBounds(
    List<Message> messages,
  ) {
    DateTime? newest;
    int? runStart;
    int? inProgressFrom;
    for (var i = 0; i < messages.length; i++) {
      final message = messages[i];
      if (newest == null || message.createdAt.isAfter(newest)) {
        newest = message.createdAt;
      }
      if (inProgressFrom != null) continue;
      if (message.status == MessageStatus.streaming) {
        inProgressFrom = runStart ?? i;
      } else if (message.role == MessageRole.user ||
          message.role == MessageRole.tool) {
        runStart ??= i;
      } else {
        runStart = null;
      }
    }
    inProgressFrom ??= runStart;
    return (
      newest: newest,
      inProgressSince: inProgressFrom == null
          ? null
          : messages[inProgressFrom].createdAt,
    );
  }
}

/// The read-only projection behind [ConversationUnread].
abstract interface class ConversationUnreadReader {
  /// Ids of local chats with an assistant message the reader has not seen.
  ///
  /// One query covers the whole list, however many rows are on screen.
  Stream<Set<int>> watchUnseenLocalConversationIds();

  /// Hermes channels with unseen inbound content, excluding progress and edits.
  Stream<Set<int>> watchUnseenHermesConversationIds();
}
