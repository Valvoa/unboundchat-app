// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/database/database.dart' show HermesConversationMutationData;
import 'hermes_messenger.dart' show HermesQueuedText;
import 'store/hermes_conversation_store.dart'
    show HermesConversationGatewayAdmission, HermesRequestedModel;

export 'store/hermes_conversation_store.dart'
    show HermesConversationGatewayAdmission, HermesRequestedModel;

import 'hermes_conversation_address.dart';

/// Unknown includes timeout; it is never a known rejection.
enum HermesConversationOutcome { accepted, pending, rejected, unknown }

/// Local stage that refused the mutation.
enum HermesConversationRefusalStage {
  existingMutation('existing_mutation'),
  draftProof('draft_proof'),
  addressLoad('address_load'),
  conversationAdmission('conversation_admission');

  const HermesConversationRefusalStage(this.token);
  final String token;
}

/// Saved route evidence that prevents resolving a writable address.
enum HermesConversationRouteCondition {
  historyImport('history_import'),
  missingRootChannelId('missing_root_channel_id'),
  legacyUnresolved('legacy_unresolved'),
  missingRootAndLegacyUnresolved('missing_root_and_legacy_unresolved');

  const HermesConversationRouteCondition(this.token);
  final String token;
}

const hermesThreadsUnavailable = 'conversation_threads_unavailable';

const hermesDeleteAdmissionRefusal =
    HermesConversationResult<HermesConversationMutation>.rejected(
      hermesThreadsUnavailable,
      stage: HermesConversationRefusalStage.conversationAdmission,
    );

/// A refused save already in the journal needs a new explicit confirmation.
const hermesCommittedDeleteRefusal =
    HermesConversationResult<HermesConversationMutation>.rejected(
      hermesThreadsUnavailable,
      stage: HermesConversationRefusalStage.conversationAdmission,
      committedRefusal: true,
    );

final _deleteFailureReported = Expando<bool>('hermesDeleteFailureReported');

/// Values an [Expando] cannot hold; they are never marked.
bool _unmarkable(Object error) =>
    error is String || error is num || error is bool || error is Record;

/// Records that the store already reported [error] for a guarded delete.
///
/// The store owns diagnostics for a failed journal settlement; a waiting
/// caller's `bounded` wrapper reads this through [hermesDeleteFailureReported]
/// and stays silent. Never throws: an unmarkable value stays unmarked and is
/// reported by the caller as before.
void markHermesDeleteFailureReported(Object error) {
  if (!_unmarkable(error)) _deleteFailureReported[error] = true;
}

/// Whether the store already reported this exact [error] object.
bool hermesDeleteFailureReported(Object error) =>
    !_unmarkable(error) && (_deleteFailureReported[error] ?? false);

/// Feature result with a stable code, without transport bodies or exceptions.
final class HermesConversationResult<T> {
  const HermesConversationResult._(
    this.outcome,
    this.value,
    this.code, [
    this.stage,
    this.routeCondition,
    this.committedRefusal = false,
  ]);
  const HermesConversationResult.accepted(T value)
    : this._(HermesConversationOutcome.accepted, value, null);
  const HermesConversationResult.pending(T value)
    : this._(HermesConversationOutcome.pending, value, null);
  const HermesConversationResult.rejected(
    String code, {
    HermesConversationRefusalStage? stage,
    HermesConversationRouteCondition? routeCondition,
    bool committedRefusal = false,
  }) : this._(
         HermesConversationOutcome.rejected,
         null,
         code,
         stage,
         routeCondition,
         committedRefusal,
       );
  const HermesConversationResult.unknown()
    : this._(HermesConversationOutcome.unknown, null, null);
  final HermesConversationOutcome outcome;
  final T? value;
  final String? code;
  final HermesConversationRefusalStage? stage;
  final HermesConversationRouteCondition? routeCondition;

  /// Whether this refusal followed a committed save.
  final bool committedRefusal;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationResult<T> &&
      outcome == other.outcome &&
      value == other.value &&
      code == other.code &&
      stage == other.stage &&
      routeCondition == other.routeCondition &&
      committedRefusal == other.committedRefusal;
  @override
  int get hashCode => Object.hash(
    outcome,
    value,
    code,
    stage,
    routeCondition,
    committedRefusal,
  );
}

/// Locally saved draft; its UUID survives all retries and app restarts.
final class HermesConversationDraft {
  const HermesConversationDraft({
    required this.localConversationId,
    required this.address,
  });
  final int localConversationId;
  final HermesConversationAddress address;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationDraft &&
      localConversationId == other.localConversationId &&
      address == other.address;
  @override
  int get hashCode => Object.hash(localConversationId, address);
}

/// Feature-level descriptor, independent of the wire client and database.
final class HermesConversationSnapshotEntry {
  const HermesConversationSnapshotEntry({
    required this.address,
    required this.threadId,
    required this.legacyChannelId,
    required this.parentConversationId,
    required this.title,
    required this.origin,
    required this.jobId,
    required this.deleted,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
  });
  final HermesConversationAddress address;
  final String? threadId;
  final String? legacyChannelId;
  final String? parentConversationId;
  final String? title;
  final HermesConversationOrigin origin;
  final String? jobId;
  final bool deleted;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int revision;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationSnapshotEntry &&
      address == other.address &&
      threadId == other.threadId &&
      legacyChannelId == other.legacyChannelId &&
      parentConversationId == other.parentConversationId &&
      title == other.title &&
      origin == other.origin &&
      jobId == other.jobId &&
      deleted == other.deleted &&
      createdAt == other.createdAt &&
      updatedAt == other.updatedAt &&
      revision == other.revision;
  @override
  int get hashCode => Object.hash(
    address,
    threadId,
    legacyChannelId,
    parentConversationId,
    title,
    origin,
    jobId,
    deleted,
    createdAt,
    updatedAt,
    revision,
  );
}

/// Authenticated source of a remote conversation, never inferred from prose.
enum HermesConversationOrigin { legacy, user, agentThread, cron }

/// Only a complete, single-revision snapshot may reconcile missing rows.
final class HermesConversationSnapshot {
  HermesConversationSnapshot({
    required this.gatewayId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.topologyRevision,
    required List<HermesConversationSnapshotEntry> conversations,
  }) : conversations = List.unmodifiable(conversations);
  final String gatewayId;
  final String deviceGeneration;
  final int capabilityRevision;
  final int topologyRevision;
  final List<HermesConversationSnapshotEntry> conversations;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationSnapshot &&
      gatewayId == other.gatewayId &&
      deviceGeneration == other.deviceGeneration &&
      capabilityRevision == other.capabilityRevision &&
      topologyRevision == other.topologyRevision &&
      conversations.length == other.conversations.length &&
      conversations.indexed.every(
        (entry) => entry.$2 == other.conversations[entry.$1],
      );
  @override
  int get hashCode => Object.hash(
    gatewayId,
    deviceGeneration,
    capabilityRevision,
    topologyRevision,
    Object.hashAll(conversations),
  );
}

/// Stable identity for a persisted rename/delete and its local conversation.
final class HermesConversationMutation {
  const HermesConversationMutation({
    required this.localConversationId,
    required this.clientActionId,
    required this.expectedRevision,
  });
  final int localConversationId;
  final String clientActionId;
  final int expectedRevision;
  @override
  bool operator ==(Object other) =>
      other is HermesConversationMutation &&
      localConversationId == other.localConversationId &&
      clientActionId == other.clientActionId &&
      expectedRevision == other.expectedRevision;
  @override
  int get hashCode =>
      Object.hash(localConversationId, clientActionId, expectedRevision);
}

/// One committed snapshot and live attachment. The session owns its lifetime.
final class HermesDeleteAdmission {
  const HermesDeleteAdmission({
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.isCurrent,
  });

  final String deviceGeneration;
  final int capabilityRevision;
  final bool Function() isCurrent;
}

/// The saved route and the readiness that must still own it.
typedef HermesDeleteExpectation = ({
  HermesConversationAddress address,
  HermesDeleteAdmission? admission,
});

/// Durable payload marker for a delete that has yet to cross dispatch.
const hermesDeleteFenceRequired = 'requiresDeleteFence';

/// The exact in-memory authorization reserved by a guarded SQL save.
final class HermesGuardedDeleteWrite {
  const HermesGuardedDeleteWrite({
    required this.actionId,
    required this.savedFence,
    required this.expected,
    required this.canWrite,
  });

  final String actionId;
  final int savedFence;
  final HermesDeleteExpectation expected;
  final bool Function()? canWrite;
}

/// Gateway-scoped readiness, guarded writes and revocable ordinary replays.
final class HermesDeleteAdmissions {
  final _tokens = <String, HermesDeleteAdmission>{};
  final _changes = StreamController<String>.broadcast(sync: true);
  final _committedWrites = StreamController<String>.broadcast();
  final _writes = <String, HermesGuardedDeleteWrite>{};
  final _replays = <String, Object>{};

  /// Reserve before the SQL write can yield. A rollback never restores consent
  /// to an invocation that was already superseded.
  void reserveWrite(HermesGuardedDeleteWrite write) {
    _replays.remove(write.actionId);
    _writes[write.actionId] = write;
  }

  /// Wake the session independently of the initiating caller's deadline.
  void notifyCommittedWrite(HermesGuardedDeleteWrite write) =>
      _committedWrites.add(write.expected.address.gatewayId);

  Stream<String> get committedWrites => _committedWrites.stream;

  bool isCurrent(HermesDeleteExpectation expected) =>
      expected.admission != null &&
      identical(current(expected.address.gatewayId), expected.admission);

  HermesGuardedDeleteWrite? writeFor(String actionId, int savedFence) {
    final write = _writes[actionId];
    return write?.savedFence == savedFence ? write : null;
  }

  bool canDispatch(
    HermesGuardedDeleteWrite write,
    HermesConversationAddress address,
  ) =>
      identical(_writes[write.actionId], write) &&
      address == write.expected.address &&
      isCurrent(write.expected) &&
      (write.canWrite?.call() ?? true);

  void forgetWrite(HermesGuardedDeleteWrite write) {
    if (identical(_writes[write.actionId], write)) {
      _writes.remove(write.actionId);
    }
  }

  void retireGuardedAction(String actionId) => _writes.remove(actionId);

  /// An explicit guarded save revokes any replay still preparing its HTTP call.
  Object? beginReplay(String actionId) {
    if (_writes.containsKey(actionId)) return null;
    final replay = Object();
    _replays[actionId] = replay;
    return replay;
  }

  bool ownsReplay(String actionId, Object? replay) =>
      replay != null && identical(_replays[actionId], replay);

  void endReplay(String actionId, Object? replay) {
    if (ownsReplay(actionId, replay)) _replays.remove(actionId);
  }

  HermesDeleteAdmission? current(String gatewayId) {
    final admission = _tokens[gatewayId];
    return admission?.isCurrent() == true ? admission : null;
  }

  Stream<String> changesFor(String gatewayId) =>
      _changes.stream.where((id) => id == gatewayId);

  void publish(String gatewayId, HermesDeleteAdmission? admission) {
    final previous = _tokens[gatewayId];
    if (previous != null && !identical(previous, admission)) {
      _writes.removeWhere(
        (_, write) => identical(write.expected.admission, previous),
      );
    }
    if (admission == null) {
      if (_tokens.remove(gatewayId) == null) return;
    } else {
      _tokens[gatewayId] = admission;
    }
    _changes.add(gatewayId);
  }
}

/// Optional advanced capability on the ordinary session's durable repository.
abstract interface class HermesGuardedConversationDelete {
  HermesDeleteAdmissions get deleteAdmissions;

  /// Check the caller's fence synchronously at the durable write boundary.
  Future<HermesConversationResult<HermesConversationMutation>>
  persistGuardedConversationDelete(
    int id, {
    required bool Function() canWrite,
    HermesDeleteExpectation? expected,
    bool allowLocalDraft = false,
  });
}

/// Shared seam for later data, list, picker and control lanes. No runtime here.
abstract interface class HermesConversationRepository {
  bool hasUsableConversationRoot(String gatewayId);
  void setConversationAdmission(
    String gatewayId,
    HermesConversationGatewayAdmission? admission, {
    bool complete = true,
  });
  void setE2eGateways(Set<String> ids);
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationWithText(String gatewayId, String text);
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationWithFirstMessage(
    String gatewayId,
    Future<void> Function(int conversationId) queueFirstMessage,
  );
  Future<HermesConversationAddress?> conversationMutationAddress(int id);
  Future<List<HermesConversationMutationData>> pendingConversationMutations(
    String gatewayId,
  );
  Future<HermesConversationMutationData?> claimConversationMutation(
    String actionId, {
    bool dispatchesGuardedDelete = false,
    int? selectedFence,
  });
  Future<bool> finishConversationMutation(
    HermesConversationMutationData attempt, {
    required HermesConversationOutcome outcome,
    HermesConversationSnapshotEntry? descriptor,
    bool deleteDispatchRefused = false,
  });
  Future<void> resumeConversationTitle(String actionId);
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutation(int id);
  Future<HermesConversationResult<HermesConversationMutation>?>
  loadConversationMutation(String clientActionId);
  Future<HermesQueuedText> queueModelOverride(
    int conversationId, {
    required String modelId,
    String? providerId,
  });
  Stream<HermesRequestedModel?> watchRequestedModel(int conversationId);

  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationDraft(String gatewayId);
  Future<HermesConversationResult<HermesConversationAddress>>
  loadConversationAddress(int localConversationId);

  /// Apply all pages atomically, monotonically, preserving local drafts.
  Future<HermesConversationResult<void>> applyConversationSnapshot(
    HermesConversationSnapshot snapshot,
  );

  /// Persist metadataPending → commandPending → submitted; one stable action.
  Future<HermesConversationResult<HermesConversationMutation>>
  renameConversation(int localConversationId, {required String title});

  /// Observes one saved action, including settlement after a lost response.
  /// The first value reads current storage so subscribing cannot miss a result.
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutationAction(String clientActionId);

  /// Pending/unknown blocks sends; clear content only after a tombstone.
  /// An unadmitted draft returns rejected('conversation_not_confirmed').
  /// Never submit content just to make its deletion admissible.
  Future<HermesConversationResult<HermesConversationMutation>>
  deleteConversation(int localConversationId);
}

/// Only source-owned admission codes may enter an export. StateError messages
/// from dependencies can contain private values and must never be forwarded.
String hermesCreationFailureReason(Object error) => switch (error) {
  StateError(message: final String reason) => switch (reason) {
    'conversation_threads_unavailable' ||
    'conversation_unavailable' ||
    'conversation_creation_unavailable' ||
    'conversation_creation_unconfirmed' ||
    'conversation_storage_unavailable' ||
    'conversation_owner_changed' ||
    'conversation_recipient_unavailable' => reason,
    _ => 'creation_unclassified',
  },
  _ => 'creation_unclassified',
};
