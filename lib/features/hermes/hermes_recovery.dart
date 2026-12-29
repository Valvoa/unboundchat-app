// SPDX-License-Identifier: MIT
import '../../core/database/tables.dart';
import 'hermes_messenger.dart';

/// The largest cursor that can cross the relay JSON boundary exactly.
const int hermesMaximumRecoveryCursor = 9007199254740991;

/// The protocol proof used to adopt one registered recipient.
enum HermesRecipientProtocol { legacyV1, version2 }

/// The exact stored epoch that an adoption transaction expects to replace.
///
/// A null [deviceGeneration] means the row has never adopted protocol v2.
final class HermesStoredRecipientEpoch {
  const HermesStoredRecipientEpoch({
    required this.recipientId,
    required this.deviceGeneration,
  });

  /// The historical recipient UUID stored in Drift.
  final String recipientId;

  /// The protocol-v2 generation, or null for a legacy row.
  final String? deviceGeneration;
}

/// A validated registration result plus its expected local epoch.
///
/// A null [expectedStoredEpoch] requires the gateway row to be absent.
final class HermesRecipientAdoption {
  const HermesRecipientAdoption({
    required this.gatewayId,
    required this.registeredRecipientId,
    required this.registeredDeviceGeneration,
    required this.protocol,
    required this.expectedStoredEpoch,
  });

  /// The opaque relay gateway ID.
  final String gatewayId;

  /// The canonical secure-installation UUID confirmed by registration.
  final String registeredRecipientId;

  /// The confirmed v2 generation, or null for a v1 registration.
  final String? registeredDeviceGeneration;

  /// Whether registration supplied v1 or v2 proof.
  final HermesRecipientProtocol protocol;

  /// The exact old epoch, or null when the row must not exist.
  final HermesStoredRecipientEpoch? expectedStoredEpoch;
}

/// Exact durable state used to reject stale page, repair, ACK, and block work.
final class HermesRecoveryFence {
  const HermesRecoveryFence({
    required this.gatewayId,
    required this.recipientId,
    required this.deviceGeneration,
    required this.receiveCursor,
    required this.acknowledgedCursor,
    required this.pendingAckCursor,
    required this.recoveryState,
    required this.restoredAwaitingRecipient,
  });

  /// The opaque relay gateway ID.
  final String gatewayId;

  /// The canonical recipient UUID for this work.
  final String recipientId;

  /// The exact canonical v2 generation for this work.
  final String deviceGeneration;

  /// The expected durable receive cursor.
  final int receiveCursor;

  /// The expected last confirmed real-event ACK.
  final int acknowledgedCursor;

  /// The expected highest unconfirmed real-event endpoint.
  final int? pendingAckCursor;

  /// The expected durable recovery state.
  final HermesRecoveryState recoveryState;

  /// The expected restore-origin marker.
  final bool restoredAwaitingRecipient;
}

/// A generation-fenced page containing a contiguous run of real events.
final class HermesRecoveryRealPage {
  const HermesRecoveryRealPage({
    required this.fence,
    required this.requestedAfterCursor,
    required this.nextCursor,
    required this.events,
  });

  /// The exact durable state expected by the transaction.
  final HermesRecoveryFence fence;

  /// The cursor used in the relay request.
  final int requestedAfterCursor;

  /// The real endpoint returned by the relay.
  final int nextCursor;

  /// The ordered contiguous events ending at [nextCursor].
  final List<HermesRemoteEvent> events;
}

/// A generation-fenced explicit unavailable-history range.
final class HermesRecoveryGapPage {
  const HermesRecoveryGapPage({
    required this.fence,
    required this.fromExclusive,
    required this.throughCursor,
    this.missed = const {},
  });

  /// The exact durable state expected by the transaction.
  final HermesRecoveryFence fence;

  /// The cursor used in the relay request.
  final int fromExclusive;

  /// The explicit unavailable endpoint returned by the relay.
  final int throughCursor;

  /// Device-local message counts indexed by relay channel.
  final Map<String, int> missed;
}

/// One saved relay-history hole for an exact historical recipient epoch.
final class HermesHistoryGapRange {
  const HermesHistoryGapRange({
    required this.recipientId,
    required this.deviceGeneration,
    required this.fromExclusive,
    required this.throughCursor,
    this.missed = const {},
  });

  /// The historical recipient UUID that owns the range.
  final String recipientId;

  /// The historical generation that owns the range.
  final String deviceGeneration;

  /// The excluded lower cursor.
  final int fromExclusive;

  /// The included upper cursor.
  final int throughCursor;

  /// Device-local message counts indexed by relay channel.
  final Map<String, int> missed;
}

/// Durable receipt and recovery truth for one gateway.
final class HermesGatewayRecoverySnapshot {
  const HermesGatewayRecoverySnapshot({
    required this.gatewayId,
    required this.recipientId,
    required this.deviceGeneration,
    required this.receiveCursor,
    required this.acknowledgedCursor,
    required this.pendingAckCursor,
    required this.recoveryState,
    required this.restoredAwaitingRecipient,
    required this.historyGaps,
  });

  /// The opaque relay gateway ID.
  final String gatewayId;

  /// Historical Drift recipient metadata, not secure-storage authority.
  final String recipientId;

  /// The current v2 generation, if one has been adopted.
  final String? deviceGeneration;

  /// The furthest durable receive progress.
  final int receiveCursor;

  /// The last relay-confirmed real-event cursor.
  final int acknowledgedCursor;

  /// The highest real-event endpoint still needing an exact ACK.
  final int? pendingAckCursor;

  /// The durable recovery proof block.
  final HermesRecoveryState recoveryState;

  /// Whether this row came from a restore and still needs registration proof.
  final bool restoredAwaitingRecipient;

  /// All retained gaps, including old recipient epochs.
  final List<HermesHistoryGapRange> historyGaps;

  /// Whether unsafe receive, ACK, and send work may run.
  bool get isReady =>
      recoveryState == HermesRecoveryState.normal && !restoredAwaitingRecipient;

  /// The exact state fence for a v2 operation.
  HermesRecoveryFence get fence {
    final generation = deviceGeneration;
    if (generation == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    return HermesRecoveryFence(
      gatewayId: gatewayId,
      recipientId: recipientId,
      deviceGeneration: generation,
      receiveCursor: receiveCursor,
      acknowledgedCursor: acknowledgedCursor,
      pendingAckCursor: pendingAckCursor,
      recoveryState: recoveryState,
      restoredAwaitingRecipient: restoredAwaitingRecipient,
    );
  }
}

/// Optional v2 persistence seam kept separate from the v1 messenger contract.
abstract interface class HermesRecoveryRepository {
  /// Loads the current durable recovery state.
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(String gatewayId);

  /// Watches state and gap changes for one gateway.
  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(String gatewayId);

  /// Adopts one strictly validated registration result atomically.
  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  );

  /// Saves a normal real page and its highest ACK debt atomically.
  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page,
  );

  /// Projects independently ready channel prefixes from an exact real page.
  /// Unverified media fences only its own channel. Receive/ACK cursors and debt
  /// remain unchanged, so replay must still establish the global exact prefix.
  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  });

  /// Saves a normal explicit gap without creating ACK debt.
  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  );

  /// Replays a lower real page without lowering receive progress or debt.
  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  );

  /// Saves a repair gap and replaces covered debt with proven real debt.
  ///
  /// A non-null [lastRealCursor] must be the endpoint of an actually persisted
  /// repair real page in this repair run, or the already acknowledged
  /// boundary. The caller must never pass a gap cursor as real proof.
  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  });

  /// Confirms the relay returned the exact requested real-event ACK.
  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  });

  /// Persists a same-epoch proof block without changing receipt history.
  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  });

  /// Marks every existing gateway and outbox row in an isolated candidate.
  Future<void> quarantineRestoredCandidate();
}
