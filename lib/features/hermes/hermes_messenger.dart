// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../services/logging/log_fields.dart';
import '../../core/errors/exceptions.dart';
import 'hermes_conversation_repository.dart';

import '../../core/database/database.dart' show Message;
import '../../core/database/tables.dart';
import 'hermes_outbox.dart';
import 'hermes_media.dart' show HermesMediaEvent, HermesMediaReceipt;
import 'hermes_rich_message.dart';
import 'hermes_prompt.dart';

export 'hermes_outbox.dart';

const int hermesMaximumTextCharacters = 4096;
const int hermesMaximumReceivedTextCodeUnits = 10000;
const int hermesMaximumReceivedTextBytes = 32 * 1024;
const int hermesMaximumIdCharacters = 200;
const String hermesLimitedCopyMarker = '[unbound:limited_copy]\n\n';

String hermesLimitedTextProjection(String text) {
  final characters = text.runes.toList(growable: false);
  if (characters.length <= hermesMaximumTextCharacters) return text;
  return '$hermesLimitedCopyMarker${String.fromCharCodes(characters.take(4072))}';
}

bool isHermesBoundedReceivedText(String text) =>
    text.isNotEmpty &&
    text.length <= hermesMaximumReceivedTextCodeUnits &&
    utf8.encode(text).length <= hermesMaximumReceivedTextBytes;

/// Captured, RAM-only facts for one exact local account lifetime.
///
/// Terminal account state closes fresh message admission. Authorization state
/// separately fences late remote acceptances without changing the terminal
/// rules for an already admitted attempt.
final class HermesAccountAuthority {
  /// [elapsed] is a monotonic clock; tests may inject a controlled one.
  HermesAccountAuthority({Duration Function()? elapsed})
    : _elapsed = elapsed ?? _monotonicElapsed();

  static Duration Function() _monotonicElapsed() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final Duration Function() _elapsed;
  bool _terminal = false;
  bool _authorizationRejected = false;

  bool get terminal => _terminal;
  bool get authorizationRejected => _authorizationRejected;

  void observeTerminalAccount() => _terminal = true;

  void observeRemoteAuthorizationRejection() {
    _authorizationRejected = true;
  }

  /// End of the relay's account write limit on the monotonic clock, so a
  /// wall-clock change neither extends nor shortens it.
  Duration? _hostedWritesHeldUntil;

  /// Time left in the relay's account write limit (`rate_limited` +
  /// Retry-After). Every hosted write of the account is refused until then;
  /// zero means no wait. Sessions of this account lifetime share it.
  Duration get hostedWriteWaitRemaining {
    final until = _hostedWritesHeldUntil;
    if (until == null) return Duration.zero;
    final remaining = until - _elapsed();
    return remaining > Duration.zero ? remaining : Duration.zero;
  }

  /// Keeps the later deadline, so a shorter refusal never shortens a wait.
  void observeHostedWriteLimit(Duration retryAfter) {
    final until = _elapsed() + retryAfter;
    final current = _hostedWritesHeldUntil;
    if (current == null || until > current) _hostedWritesHeldUntil = until;
  }

  void requireFreshMessageAdmission() {
    if (!_terminal) return;
    throw const HermesMessengerException(
      HermesMessengerFailure.channelUnavailable,
    );
  }
}

abstract interface class HermesMessengerRepository {
  Stream<List<Message>> watchConversationMessages(int conversationId);

  Stream<Set<String>> watchPendingGatewayIds();

  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  );

  Stream<Set<String>> watchAutomaticOutboxGatewayIds();

  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  });

  Future<void> renameConversationLocally(int conversationId, String title);

  /// Writes the synced favorite preference and its local list projection.
  ///
  /// The separate preference is queued by shared remote conversation identity.
  /// The Hermes conversation row keeps its local revision and sync flags.
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  });

  /// Files [conversationId] under [folderId] on this device only.
  ///
  /// Hermes rows never reach ordinary conversation sync, so the folder
  /// remains device-local and must not raise `pendingSync` or
  /// bump `localRevision`.
  Future<void> setFolderLocally(int conversationId, {required int? folderId});

  /// The gateway and channel identity currently bound to [conversationId].
  Future<HermesConversationBinding> loadConversationBinding(int conversationId);

  /// Mirrors an already relay-confirmed rename into both local rows at once.
  ///
  /// Callers must have observed the confirmation first: this writes the name
  /// the relay owns, so an unconfirmed call would fork the two sides.
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  });

  Future<void> deleteConversationLocally(int conversationId);

  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  });

  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  });

  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  );

  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot);

  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  });

  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  );

  Future<void> recoverInterruptedOutbox();

  Future<void> retryMessage(int localMessageId);

  Future<void> cancelMessage(int localMessageId);

  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId);

  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  });

  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  });

  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  });
}

/// Persists relay-wide loss without depending on a message attempt fence.
abstract interface class HermesRelayLifecycleRepository {
  Future<void> applyRelayAvailabilityLoss(HermesRelayAvailabilityLoss loss);
}

abstract interface class HermesConversationBindingLookup {
  Future<HermesNotificationMessage?> findNotificationMessage({
    required String gatewayId,
    required String channelId,
    required String eventId,
    ({int bindingId, int sequence})? desktopDelivery,
  });

  Future<int?> findConversationId({
    required String gatewayId,
    required String channelId,
  });
}

/// Exact saved message projection for a local notification, without commands.
final class HermesNotificationMessage {
  const HermesNotificationMessage({
    required this.title,
    required this.text,
    required this.inboundAssistant,
    this.conversationId = 0,
    this.localMessageId,
    this.markdown = false,
    this.promptBody,
    this.mediaKind,
    this.sender = '',
  });
  final String title;
  final String text;
  final bool inboundAssistant;
  final int conversationId;
  final int? localMessageId;
  final bool markdown;
  final String? promptBody;
  final String? mediaKind;
  final String sender;
}

final class HermesConversationBinding {
  const HermesConversationBinding({
    required this.conversationId,
    required this.gatewayId,
    required this.channelId,
  });

  final int conversationId;
  final String gatewayId;
  final String channelId;
}

final class HermesQueuedText {
  const HermesQueuedText({
    required this.localMessageId,
    required this.clientMessageId,
  });

  final int localMessageId;
  final String clientMessageId;
}

final class HermesGatewayDeliverySnapshot {
  const HermesGatewayDeliverySnapshot({
    required this.gatewayId,
    required this.localDeviceId,
    required this.receiveCursor,
    required this.acknowledgedCursor,
    required this.pendingItems,
  });

  final String gatewayId;
  final String localDeviceId;
  final int receiveCursor;
  final int acknowledgedCursor;
  final List<HermesPendingOutboxItem> pendingItems;
}

final class HermesPendingOutboxItem {
  const HermesPendingOutboxItem({
    required this.outboxId,
    required this.channelId,
    required this.localMessageId,
    required this.clientMessageId,
    required this.text,
    required this.retryCount,
    required this.lastAttemptAt,
    required this.nextAttemptAt,
  });

  final int outboxId;
  final String channelId;
  final int localMessageId;
  final String clientMessageId;
  final String text;
  final int retryCount;
  final DateTime? lastAttemptAt;
  final DateTime? nextAttemptAt;
}

enum HermesRemoteEventKind { message, edit }

final class HermesRemoteEvent {
  const HermesRemoteEvent({
    required this.kind,
    required this.channelId,
    required this.eventId,
    required this.relayMessageId,
    required this.sequence,
    required this.direction,
    required this.text,
    required this.createdAt,
    this.conversation,
    this.clientMessageId,
    this.metadata,
    this.prompt,
    this.media,
    this.mediaReceipt,
    this.interrupted = false,
    this.unfinished,
    this.notificationContinuation,
  });

  final HermesRemoteEventKind kind;
  final String channelId;
  final String eventId;
  final String relayMessageId;
  final int sequence;
  final HermesMessageDirection direction;
  final String text;
  final DateTime createdAt;
  final HermesConversationSnapshotEntry? conversation;
  final String? clientMessageId;
  final HermesRichEventMetadata? metadata;
  final HermesPrompt? prompt;
  final HermesMediaEvent? media;
  final HermesMediaReceipt? mediaReceipt;
  final bool interrupted;
  final String? unfinished;
  final bool? notificationContinuation;

  HermesRemoteEvent withMediaReceipt(HermesMediaReceipt receipt) =>
      HermesRemoteEvent(
        kind: kind,
        channelId: channelId,
        eventId: eventId,
        relayMessageId: relayMessageId,
        sequence: sequence,
        direction: direction,
        text: text,
        createdAt: createdAt,
        clientMessageId: clientMessageId,
        conversation: conversation,
        metadata: metadata,
        prompt: prompt,
        media: media,
        mediaReceipt: receipt,
        interrupted: interrupted,
        unfinished: unfinished,
        notificationContinuation: notificationContinuation,
      );

  HermesMessageAuthor get author => switch (direction) {
    HermesMessageDirection.outbound => HermesMessageAuthor.user,
    HermesMessageDirection.inbound => HermesMessageAuthor.assistant,
  };
}

final class HermesMessengerException with LoggableError implements Exception {
  const HermesMessengerException(this.reason, {this.check});

  final HermesMessengerFailure reason;

  @override
  String get errorCode => AppErrorCode.hermesSendRefused;

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token(reason.name),
    if (check != null) 'check': LogValue.token(check!.token),
  };

  /// Content-free consistency evidence; absent for non-event failures.
  final HermesRemoteEventCheck? check;

  @override
  String toString() => 'HermesMessengerException(${reason.name})';
}

enum HermesRemoteEventCheck {
  channel('channel'),
  author('author'),
  direction('direction'),
  relayId('relay_id'),
  clientId('client_id'),
  eventIdentity('event_identity');

  const HermesRemoteEventCheck(this.token);
  final String token;
}

enum HermesMessengerFailure {
  invalidId,
  invalidText,
  conversationNotFound,
  conversationNotHermes,
  conversationDeleted,
  channelNotFound,
  gatewayNotFound,
  outboxItemNotFound,
  remoteMessageNotFound,
  gatewayDeviceMismatch,
  inconsistentRemoteEvent,
  invalidCursor,
  unorderedBatch,
  channelUnavailable,
  gatewayEpochMismatch,
  recoveryBlocked,
  retryNeedsReview,
  invalidOutboxAction,
  replyTargetUnavailable,
  promptUnavailable,
}
