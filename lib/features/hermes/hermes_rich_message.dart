// SPDX-License-Identifier: MIT
import '../../core/database/database.dart' show Message;
import '../../core/database/tables.dart' show HermesTextFormat;
import 'hermes_messenger.dart';
import 'hermes_prompt.dart';

export '../../core/database/tables.dart' show HermesTextFormat;

const int hermesMaximumReactionPairs = 32;
const int hermesMaximumReactionEmojiCharacters = 32;
const int hermesMaximumReactionEmojiBytes = 128;

/// Newest-anchored transcript window a conversation opens with.
///
/// Drift re-runs the transcript join on every write to any of its six source
/// tables, so an unbounded query costs O(whole transcript) per delivery tick.
/// 200 is about four screenfuls, so a cold open renders full without paging.
const int hermesTranscriptWindowSize = 200;

/// How many older messages one "load older" step adds to the window.
const int hermesTranscriptWindowGrowth = 200;

enum HermesReactionActor { hermes }

/// One actor/emoji pair in the relay's authoritative reaction snapshot.
final class HermesReaction {
  const HermesReaction({required this.actor, required this.emoji});

  final HermesReactionActor actor;
  final String emoji;

  @override
  bool operator ==(Object other) =>
      other is HermesReaction && actor == other.actor && emoji == other.emoji;

  @override
  int get hashCode => Object.hash(actor, emoji);
}

/// Field-presence wrapper used by authenticated rich event metadata.
///
/// [absent] preserves local knowledge. [present] may carry null for the reply
/// reference, which authoritatively clears an earlier reference.
final class HermesMetadataField<T> {
  const HermesMetadataField.absent() : isPresent = false, value = null;

  const HermesMetadataField.present(this.value) : isPresent = true;

  final bool isPresent;
  final T? value;
}

/// Validated optional projection attached to one base relay event.
final class HermesRichEventMetadata {
  const HermesRichEventMetadata({
    required this.version,
    required this.textFormat,
    this.replyToRelayMessageId = const HermesMetadataField<String>.absent(),
    this.reactions = const HermesMetadataField<List<HermesReaction>>.absent(),
  });

  final int version;
  final HermesTextFormat textFormat;
  final HermesMetadataField<String> replyToRelayMessageId;
  final HermesMetadataField<List<HermesReaction>> reactions;

  bool get isRich => version == 2;
}

/// The relay identity already bound to this saved message in this channel.
///
/// This is only a local identity fact. It does not promise that the relay still
/// retains the target content; [queueReply] revalidates that independently.
final class HermesRelayMessageBinding {
  const HermesRelayMessageBinding({required this.relayMessageId});

  final String relayMessageId;
}

/// Locally joined reply target for display.
final class HermesReplyReference {
  const HermesReplyReference({
    required this.relayMessageId,
    required this.targetMessage,
  });

  final String relayMessageId;
  final Message? targetMessage;

  bool get isAvailable => targetMessage != null;
}

/// One ordinary message plus its Hermes-owned rich projection.
final class HermesConversationMessage {
  const HermesConversationMessage({
    required this.message,
    required this.textFormat,
    required this.reply,
    required this.reactions,
    required this.relayBinding,
    this.prompt,
  });

  final Message message;
  final HermesTextFormat textFormat;
  final HermesReplyReference? reply;
  final List<HermesReaction> reactions;
  final HermesRelayMessageBinding? relayBinding;
  final HermesPrompt? prompt;
}

/// One live transcript range, owned by its single stream subscription.
///
/// A failed grow keeps the last range and sends the original error to
/// `messages`. Call `grow` again to retry that page.
typedef HermesTranscriptWindow = ({
  Stream<List<HermesConversationMessage>> messages,
  bool Function() hasMoreOlder,
  bool Function() loadingOlder,
  bool Function() olderReadFailed,
  Future<void> Function() grow,
  void Function() refresh,
});

/// Optional rich surface implemented by the same concrete Hermes repository.
abstract interface class HermesRichMessengerRepository {
  HermesTranscriptWindow openTranscriptWindow(int conversationId, int pageSize);

  /// Watches the newest [limit] messages, or the whole transcript when null.
  ///
  /// Emission order is always oldest-first, whatever the limit, so every
  /// index-based consumer keeps the same index math.
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  });

  Future<HermesConversationBinding> loadConversationBinding(int conversationId);

  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  });
}
