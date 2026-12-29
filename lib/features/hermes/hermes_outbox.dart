// SPDX-License-Identifier: MIT
import '../../core/database/tables.dart';

/// States that serialize work within a Hermes channel.
const hermesBlockingOutboxStates = {
  HermesOutboxState.queued,
  HermesOutboxState.attempting,
  HermesOutboxState.backoff,
  HermesOutboxState.needsReview,
};

/// How the saved Hermes chat can currently accept new local messages.
enum HermesConversationAvailability {
  unknown,
  available,
  archived,
  missing,
  unavailable,
}

/// User-facing delivery truth for one outbound Hermes message.
enum HermesMessageDeliveryStatus {
  queued,
  sending,
  sent,
  notSent,
  needsReview,
  canceled,
  stoppedRetrying,
}

enum HermesUnfinishedState {
  awaitingDecision,
  discarding,
  unconfirmed,
  interrupted,
}

/// Delivery state and allowed actions for one outbound local message.
final class HermesMessageDelivery {
  const HermesMessageDelivery({
    required this.localMessageId,
    required this.status,
    required this.canRetry,
    required this.canCancel,
    this.reasonCode,
    this.recoveryRequestId,
    this.recoveryState,
  });

  final int localMessageId;
  final HermesMessageDeliveryStatus status;
  final bool canRetry;
  final bool canCancel;
  final HermesOutboxReasonCode? reasonCode;
  final String? recoveryRequestId;
  final HermesUnfinishedState? recoveryState;
}

/// Live delivery projection for one saved Hermes conversation.
final class HermesConversationDelivery {
  const HermesConversationDelivery({
    required this.availability,
    required this.messages,
    this.recoveryReady = true,
    this.deleting = false,
    this.hasHistoryGap = false,
    this.catchingUp = false,
    this.blockedReviewMessageId,
    this.needsReviewCount = 0,
    this.blockedReviewOutboxId,
    this.claimHeadOutboxId,
    this.claimHeadMessageDeleted,
  });

  final HermesConversationAvailability availability;
  final Map<int, HermesMessageDelivery> messages;
  final bool recoveryReady;

  /// A durable delete is pending or unconfirmed; gateway recovery is separate.
  final bool deleting;
  final bool hasHistoryGap;

  /// Whether this conversation's gateway is fetching and applying relay
  /// backlog right now.
  ///
  /// Live-only and never durable: a restart starts at `false` and the next
  /// recovery pass republishes the truth.
  final bool catchingUp;
  final int? blockedReviewMessageId;
  final int needsReviewCount;
  final int? blockedReviewOutboxId;

  /// The blocking channel head before admission checks.
  final int? claimHeadOutboxId;
  final bool? claimHeadMessageDeleted;

  bool get canQueue =>
      !deleting &&
      recoveryReady &&
      (availability == HermesConversationAvailability.available ||
          availability == HermesConversationAvailability.unknown);
}

/// Receives the live catch-up truth for one gateway from the relay session.
///
/// Deliberately an optional port rather than a member of
/// `HermesMessengerRepository`: catch-up is RAM-only presentation truth, so a
/// repository that does not project it simply does not implement this, and no
/// durable schema or existing port changes.
abstract interface class HermesCatchUpSink {
  /// Publishes that [gatewayId] started or finished fetching relay backlog.
  ///
  /// Must be safe to call with an unchanged value and after the last
  /// conversation stream has been cancelled.
  void setGatewayCatchingUp(String gatewayId, {required bool catchingUp});
}

/// One authoritative relay topology read.
final class HermesTopologySnapshot {
  const HermesTopologySnapshot({
    required this.localDeviceId,
    required this.gateways,
    this.listingComplete = true,
    this.unreadableGatewayIds = const {},
  });

  final String localDeviceId;
  final List<HermesTopologyGateway> gateways;

  /// Whether the relay listing named every gateway. When false, a gateway
  /// absent from [gateways] is not proven gone and keeps its availability.
  final bool listingComplete;

  /// Gateways the relay still lists whose channels could not be read and
  /// that have no entry in [gateways].
  ///
  /// Their state is unknown, not removed: applying the snapshot does not fail
  /// their waiting outbox rows as gateway-unavailable.
  final Set<String> unreadableGatewayIds;
}

/// One available gateway and every channel returned for it.
final class HermesTopologyGateway {
  const HermesTopologyGateway({
    required this.gatewayId,
    required this.channels,
    this.conversationThreads = false,
  });

  final String gatewayId;
  final List<HermesTopologyChannel> channels;
  final bool conversationThreads;
}

/// One channel entry inside an authoritative topology snapshot.
final class HermesTopologyChannel {
  const HermesTopologyChannel({
    required this.channelId,
    required this.displayName,
    required this.archived,
    this.parent = const HermesTopologyParent.unknown(),
  });

  final String channelId;
  final String displayName;
  final bool archived;
  final HermesTopologyParent parent;
}

/// Qualified remote parent metadata, or absence from a base-only refresh.
final class HermesTopologyParent {
  const HermesTopologyParent.unknown() : known = false, channelId = null;

  const HermesTopologyParent.root() : known = true, channelId = null;

  const HermesTopologyParent.child(this.channelId) : known = true;

  final bool known;
  final String? channelId;
}

/// A database claim that fences exactly one imminent HTTP attempt.
final class HermesOutboxAttemptFence {
  const HermesOutboxAttemptFence({
    required this.outboxId,
    required this.attemptFence,
    required this.gatewayId,
    required this.channelId,
    this.rootChannelId,
    required this.localMessageId,
    required this.clientMessageId,
    required this.text,
    required this.retryCount,
    required this.firstAttemptAt,
    this.replyToRelayMessageId,
    this.requestMetadata,
    this.previousReasonCode,
    this.startsRetryCycle = false,
    this.wasPreviouslyAttempted = true,
  });

  final int outboxId;
  final int attemptFence;
  final String gatewayId;
  final String channelId;
  final String? rootChannelId;
  final int localMessageId;
  final String clientMessageId;
  final String text;
  final int retryCount;
  final DateTime firstAttemptAt;
  final String? replyToRelayMessageId;
  final String? requestMetadata;
  final HermesOutboxReasonCode? previousReasonCode;
  final bool startsRetryCycle;

  /// Independent of the retry count: connection waits may reset that count
  /// while the original 28-day safety clock must keep running.
  final bool wasPreviouslyAttempted;
}

/// Returns a claimed attempt that never reached the wire to the queue.
///
/// An optional port beside `HermesMessengerRepository`, like
/// [HermesCatchUpSink], so repositories without it still settle the claim
/// through an ordinary temporary outcome.
abstract interface class HermesOutboxClaimRelease {
  /// Requeues [fence] as if it had never been claimed: no retry is counted
  /// and a first attempt does not start the safe retry window.
  ///
  /// The attempt fence still advances so the abandoned claim can never finish
  /// the row. Returns `false` when the claim is no longer current.
  Future<bool> releaseUnsentOutboxAttempt(HermesOutboxAttemptFence fence);
}

/// Wakes only connection waits after a successful relay read or live attach.
abstract interface class HermesOutboxConnectionRecovery {
  /// Keeps the original IDs, safety clock and uncertain media state intact.
  /// Explicit stops, review rows and server retry floors are never reopened.
  Future<void> resumeWaitingOutbox(String gatewayId);
}

/// Claimed channel attempts plus the next durable wake time.
final class HermesOutboxClaimBatch {
  const HermesOutboxClaimBatch({required this.attempts, this.nextWakeAt});

  final List<HermesOutboxAttemptFence> attempts;
  final DateTime? nextWakeAt;
}

/// Strict relay acceptance identity for one original client message.
final class HermesOutboxAcceptance {
  const HermesOutboxAcceptance({
    required this.relayMessageId,
    required this.eventId,
    required this.sequence,
  });

  final String relayMessageId;
  final String eventId;
  final int sequence;
}

/// The small set of outcomes that may finish a claimed outbox attempt.
enum HermesOutboxOutcomeKind {
  accepted,
  temporaryFailure,
  permanentFailure,
  topologyLost,
  accountUnavailable,
}

/// Durable relay loss that is authoritative beyond one outbox row.
enum HermesRelayAvailabilityLossKind {
  channelMissing,
  channelArchived,
  gatewayAccountDeleting,
  allGatewaysAccountDeleting,
}

/// One ownership-validated availability loss from the relay.
final class HermesRelayAvailabilityLoss {
  const HermesRelayAvailabilityLoss.channelMissing({
    required String gatewayId,
    required String channelId,
  }) : this._(
         kind: HermesRelayAvailabilityLossKind.channelMissing,
         gatewayId: gatewayId,
         channelId: channelId,
       );

  const HermesRelayAvailabilityLoss.channelArchived({
    required String gatewayId,
    required String channelId,
  }) : this._(
         kind: HermesRelayAvailabilityLossKind.channelArchived,
         gatewayId: gatewayId,
         channelId: channelId,
       );

  const HermesRelayAvailabilityLoss.gatewayAccountDeleting({
    required String gatewayId,
    required String localDeviceId,
  }) : this._(
         kind: HermesRelayAvailabilityLossKind.gatewayAccountDeleting,
         gatewayId: gatewayId,
         localDeviceId: localDeviceId,
       );

  const HermesRelayAvailabilityLoss.allGatewaysAccountDeleting({
    required String localDeviceId,
    List<String> knownGatewayIds = const [],
  }) : this._(
         kind: HermesRelayAvailabilityLossKind.allGatewaysAccountDeleting,
         localDeviceId: localDeviceId,
         knownGatewayIds: knownGatewayIds,
       );

  const HermesRelayAvailabilityLoss._({
    required this.kind,
    this.gatewayId,
    this.channelId,
    this.localDeviceId,
    this.knownGatewayIds = const [],
  });

  final HermesRelayAvailabilityLossKind kind;
  final String? gatewayId;
  final String? channelId;
  final String? localDeviceId;
  final List<String> knownGatewayIds;

  HermesOutboxReasonCode get reasonCode => switch (kind) {
    HermesRelayAvailabilityLossKind.channelMissing =>
      HermesOutboxReasonCode.channelMissing,
    HermesRelayAvailabilityLossKind.channelArchived =>
      HermesOutboxReasonCode.channelArchived,
    HermesRelayAvailabilityLossKind.gatewayAccountDeleting ||
    HermesRelayAvailabilityLossKind.allGatewaysAccountDeleting =>
      HermesOutboxReasonCode.accountDeleting,
  };
}

/// A sanitized result written after a fenced Hermes HTTP attempt.
final class HermesOutboxOutcome {
  const HermesOutboxOutcome._({
    required this.kind,
    this.reasonCode,
    this.recoveryRequestId,
    this.recoveryState,
    this.retryAt,
    this.acceptance,
    this.countsAsAttempt = true,
  });

  const HermesOutboxOutcome.accepted(HermesOutboxAcceptance acceptance)
    : this._(kind: HermesOutboxOutcomeKind.accepted, acceptance: acceptance);

  const HermesOutboxOutcome.temporary({
    required HermesOutboxReasonCode reasonCode,
    required DateTime retryAt,
    bool countsAsAttempt = true,
  }) : this._(
         kind: HermesOutboxOutcomeKind.temporaryFailure,
         reasonCode: reasonCode,
         retryAt: retryAt,
         countsAsAttempt: countsAsAttempt,
       );

  const HermesOutboxOutcome.permanent(HermesOutboxReasonCode reasonCode)
    : this._(
        kind: HermesOutboxOutcomeKind.permanentFailure,
        reasonCode: reasonCode,
      );

  const HermesOutboxOutcome.topologyLost(HermesOutboxReasonCode reasonCode)
    : this._(
        kind: HermesOutboxOutcomeKind.topologyLost,
        reasonCode: reasonCode,
      );

  const HermesOutboxOutcome.accountUnavailable(
    HermesOutboxReasonCode reasonCode,
  ) : this._(
        kind: HermesOutboxOutcomeKind.accountUnavailable,
        reasonCode: reasonCode,
      );

  final HermesOutboxOutcomeKind kind;
  final HermesOutboxReasonCode? reasonCode;
  final String? recoveryRequestId;
  final HermesUnfinishedState? recoveryState;
  final DateTime? retryAt;
  final HermesOutboxAcceptance? acceptance;

  /// Connection loss waits without advancing the local retry schedule. It
  /// still starts the 28-day clock because remote acceptance may be unknown.
  final bool countsAsAttempt;
}

/// Content-free reasons an automatic retry is currently held.
enum HermesOutboxHoldGate {
  gatewayUnavailable,
  gatewayMissing,
  gatewayRetired,
  ownerChanged,
  gatewayParked,
  outboxNotReady,
  enrichmentNotReady,
  accountUnavailable,

  /// The relay refused an account write with Retry-After; no claim until then.
  accountWriteLimit,
  capacity,
  serialBusy,
  channelActive,
  recoveryBlocked,
  restorationHold,
  channelUnavailable,
  conversationKind,
  conversationDeleted,
  messageDeleted,
  messageRoute,
  messageRole,
  bindingAuthor,
  bindingDirection,
  clientMessageIdMissing,
  historyReadOnly,
  conversationRemoteDeleted,
  deletionPending,
  mediaCancellation,
  headBlocked,
  retryWindowExpired,
  clockInconsistent,
}

/// Optional read-only diagnostics; never claims, settles or schedules work.
abstract interface class HermesOutboxHoldDiagnostics {
  /// Observes due backoff rows, including gateways filtered from automatic work.
  Future<void> observeOutboxHolds({
    HermesOutboxHoldGate? Function(String gatewayId, String channelId)?
    pumpGate,
    bool legacyPump = false,
    String? gatewayId,
    Set<String> excludedChannelIds = const {},
    int? maxAttempts,
  });
}
