// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_outbox.dart';
import 'hermes_outbox_action_diagnostics.dart';

// One state per live database owner, shared by pump observations and claims.
// Replacing a repository does not turn every tick into a new first hold.
final _heldByDatabase = Expando<Map<String, Map<int, HermesOutboxHoldGate>>>();
final _observationFailed = Expando<bool>();
final _targetedObservations = Expando<Map<String, bool Function()>>();

final _holdPassKey = Object();

/// Collects claim evidence for one legacy pump pass and its final observation.
final class HermesOutboxHoldPass {
  HermesOutboxHoldPass(this.isCurrent);

  /// Whether this pass still represents the most recent pump state.
  final bool Function() isCurrent;
  final _claims = <String, Map<int, HermesOutboxHoldGate>>{};

  /// Shares this pass with the repository while it claims or observes holds.
  Future<T> run<T>(Future<T> Function() operation) =>
      runZoned(operation, zoneValues: {_holdPassKey: this});
}

HermesOutboxHoldPass? get _holdPass =>
    Zone.current[_holdPassKey] as HermesOutboxHoldPass?;

/// Read-only evidence for due retries, including rows the automatic watch hides.
final class HermesOutboxHoldObserver {
  HermesOutboxHoldObserver({
    required this.db,
    required this.now,
    required this.backoffRemaining,
    required this.retryWindowGate,
    required this.diagnostics,
  });

  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  diagnostics;
  final AppDatabase db;
  final DateTime Function() now;
  final Duration Function(HermesOutboxItem, DateTime) backoffRemaining;

  final HermesOutboxHoldGate? Function(HermesOutboxItem) retryWindowGate;

  /// Observes transport gates and legacy rows filtered from the automatic watch.
  Future<void> observe({
    HermesOutboxHoldGate? Function(String, String)? pumpGate,
    bool Function(String)? skipGateway,
    String? gatewayId,
  }) async {
    if (diagnostics == null || pumpGate == null) return;
    final pass = _holdPass;
    if (gatewayId != null && skipGateway == null && pass == null) {
      // An encrypted device change already holds sends. Do the diagnostic
      // read independently of the mailbox tick, with one scan per gateway.
      _scheduleTargetedObservation(
        gatewayId,
        Zone.current[#hermesEncryptedOutboxHoldIsCurrent] as bool Function()?,
        (isCurrent) => _observeSafely(
          pumpGate: pumpGate,
          gatewayId: gatewayId,
          isCurrent: isCurrent,
        ),
      );
      return;
    }
    await _observeSafely(
      pumpGate: pumpGate,
      skipGateway: skipGateway,
      gatewayId: gatewayId,
      isCurrent: pass?.isCurrent,
    );
  }

  void _scheduleTargetedObservation(
    String gatewayId,
    bool Function()? ownerIsCurrent,
    Future<void> Function(bool Function()) observe,
  ) {
    if (ownerIsCurrent?.call() == false) return;
    final pending = _targetedObservations[db] ??= {};
    if (pending[gatewayId]?.call() == true) return;
    final token = ownerIsCurrent ?? () => true;
    pending[gatewayId] = token;
    bool isPending() => identical(pending[gatewayId], token);
    scheduleMicrotask(() {
      unawaited(
        observe(() => isPending() && token()).whenComplete(() {
          if (isPending()) pending.remove(gatewayId);
        }),
      );
    });
  }

  Future<void> _observeSafely({
    required HermesOutboxHoldGate? Function(String, String) pumpGate,
    required bool Function()? isCurrent,
    bool Function(String)? skipGateway,
    String? gatewayId,
  }) async {
    if (isCurrent?.call() == false) return;
    try {
      await _observe(
        pumpGate: pumpGate,
        isCurrent: isCurrent,
        skipGateway: skipGateway,
        gatewayId: gatewayId,
      );
      if (isCurrent?.call() != false) _observationFailed[db] = false;
      // log-hygiene: ignore diagnostics delegates to recordHermesHistoryDiagnostic, which emits the structured outbox event asserted by the read-failure test
    } on Object catch (error) {
      // Diagnostic reads must never veto retry admission or scheduling.
      if (isCurrent?.call() != false && _observationFailed[db] != true) {
        _observationFailed[db] = true;
        HermesOutboxDiagnosticSink(diagnostics).event(
          LogEvents.syncHermesOutboxDegraded,
          fields: hermesOutboxFailureFields(
            error,
            source: 'hermes_outbox_hold_observer',
            operation: 'observe_holds',
          ),
        );
      }
    }
  }

  Future<void> _observe({
    required HermesOutboxHoldGate? Function(String, String) pumpGate,
    required bool Function()? isCurrent,
    bool Function(String)? skipGateway,
    String? gatewayId,
  }) async {
    final outbox = db.hermesOutboxItems;
    final bindings = db.hermesMessageBindings;
    final channels = db.hermesChannelBindings;
    final gateways = db.hermesGatewayAccounts;
    final messages = db.messages;
    final conversations = db.conversations;
    final mutations = db.hermesConversationMutations;
    final media = db.hermesMessageMedia;
    final deleting = existsQuery(
      db.selectOnly(mutations)
        ..addColumns([mutations.conversationId])
        ..where(
          mutations.conversationId.equalsExp(channels.conversationId) &
              mutations.kind.equals('delete') &
              mutations.lastOutcome.isIn(['pending', 'unknown']),
        ),
    );
    final cancellingMedia = existsQuery(
      db.selectOnly(media)
        ..addColumns([media.messageBindingId])
        ..where(
          media.messageBindingId.equalsExp(bindings.id) &
              media.role.equalsValue(HermesMediaLinkRole.upload) &
              media.cancelState.equalsValue(HermesMediaCancelState.none).not(),
        ),
    );
    final query =
        db.select(outbox).join([
            innerJoin(bindings, bindings.id.equalsExp(outbox.messageBindingId)),
            innerJoin(
              channels,
              channels.id.equalsExp(bindings.channelBindingId),
            ),
            innerJoin(
              gateways,
              gateways.id.equalsExp(channels.gatewayAccountId),
            ),
            innerJoin(messages, messages.id.equalsExp(bindings.localMessageId)),
            innerJoin(
              conversations,
              conversations.id.equalsExp(channels.conversationId),
            ),
          ])
          ..addColumns([deleting, cancellingMedia])
          ..where(
            outbox.state.isInValues(const [
              HermesOutboxState.queued,
              HermesOutboxState.attempting,
              HermesOutboxState.backoff,
              HermesOutboxState.needsReview,
            ]),
          )
          ..orderBy([OrderingTerm.asc(outbox.id)]);
    if (gatewayId != null) query.where(gateways.gatewayId.equals(gatewayId));
    final rows = await query.get();
    if (isCurrent?.call() == false) return;
    final pass = _holdPass;
    final live = <String, Set<int>>{};
    // A send on the wire owns only its own row, never the rest of its channel.
    final heldChannels = <int>{};
    final observedAt = now();
    for (final row in rows) {
      final gateway = row.readTable(gateways);
      if (skipGateway?.call(gateway.gatewayId) == true) continue;
      final item = row.readTable(outbox);
      final channel = row.readTable(channels);
      if (item.state != HermesOutboxState.backoff) continue;
      if (pass == null) {
        live.putIfAbsent(gateway.gatewayId, () => {}).add(item.id);
      }
      if (heldChannels.contains(channel.id) ||
          backoffRemaining(item, observedAt) > Duration.zero) {
        continue;
      }
      var gate =
          pumpGate(gateway.gatewayId, channel.channelId) ??
          pass?._claims[gateway.gatewayId]?[item.id];
      if (gate == null && skipGateway != null) {
        gate =
            admissionGate(
              gateway: gateway,
              channel: channel,
              binding: row.readTable(bindings),
              message: row.readTable(messages),
              conversation: row.readTable(conversations),
              excluded: false,
            ) ??
            conversationGate(channel, deletionPending: row.read(deleting)!) ??
            (row.read(cancellingMedia)!
                ? HermesOutboxHoldGate.mediaCancellation
                : retryWindowGate(item));
      }
      if (gate == null) continue;
      // A row's own gate leaves later due rows to their own gates.
      if (!rowGates.contains(gate)) heldChannels.add(channel.id);
      live.putIfAbsent(gateway.gatewayId, () => {}).add(item.id);
      _record(gateway.gatewayId, item.id, gate);
    }
    final held = _heldByDatabase[db];
    if (held == null) return;
    held.removeWhere((gateway, entries) {
      if ((gatewayId != null && gatewayId != gateway) ||
          skipGateway?.call(gateway) == true) {
        return false;
      }
      entries.removeWhere((id, _) => live[gateway]?.contains(id) != true);
      return entries.isEmpty;
    });
  }

  /// Supplies committed claim evidence to the pass or publishes a direct claim.
  void committedClaim(String gatewayId, Map<int, HermesOutboxHoldGate> holds) {
    // Encrypted refusal recovery claims only the retained receipt's row.
    if (Zone.current[#hermesOutboxReplyRecovery] != null) return;
    final pass = _holdPass;
    if (pass != null) {
      pass._claims[gatewayId] = holds;
      return;
    }
    _targetedObservations[db]?.remove(gatewayId);
    final held = _heldByDatabase[db];
    final prior = held?[gatewayId];
    prior?.removeWhere((id, _) => !holds.containsKey(id));
    if (prior?.isEmpty == true) held?.remove(gatewayId);
    for (final entry in holds.entries) {
      _record(gatewayId, entry.key, entry.value);
    }
  }

  void _record(String gatewayId, int id, HermesOutboxHoldGate gate) {
    final byGateway = _heldByDatabase[db] ??= {};
    final held = byGateway.putIfAbsent(gatewayId, () => {});
    if (held[id] == gate) return;
    held[id] = gate;
    HermesOutboxDiagnosticSink(diagnostics).event(
      LogEvents.syncHermesOutboxHeldObserved,
      fields: {
        'gate': LogValue.name(gate),
        'outboxId': LogValue.ref(LogRef.rowId(id)),
      },
    );
  }

  /// Holds that belong to one row, not to its channel or conversation. A row
  /// held by one of these never stops a later independent row.
  static const rowGates = {
    HermesOutboxHoldGate.messageDeleted,
    HermesOutboxHoldGate.messageRoute,
    HermesOutboxHoldGate.messageRole,
    HermesOutboxHoldGate.bindingAuthor,
    HermesOutboxHoldGate.bindingDirection,
    HermesOutboxHoldGate.clientMessageIdMissing,
    HermesOutboxHoldGate.mediaCancellation,
    HermesOutboxHoldGate.retryWindowExpired,
    HermesOutboxHoldGate.clockInconsistent,
  };

  /// Uses the projected channel flags and an already-resolved deletion gate.
  static HermesOutboxHoldGate? conversationGate(
    HermesChannelBinding channel, {
    required bool deletionPending,
  }) {
    if (channel.origin == 'history_import') {
      return HermesOutboxHoldGate.historyReadOnly;
    }
    if (channel.remoteDeletedAt != null) {
      return HermesOutboxHoldGate.conversationRemoteDeleted;
    }
    return deletionPending ? HermesOutboxHoldGate.deletionPending : null;
  }

  /// Identifies the first gate in the claim admission predicate order.
  static HermesOutboxHoldGate? admissionGate({
    required HermesGatewayAccount gateway,
    required HermesChannelBinding channel,
    required HermesMessageBinding binding,
    required Message message,
    required Conversation conversation,
    required bool excluded,
  }) {
    if (excluded) return HermesOutboxHoldGate.channelActive;
    if (gateway.availability != HermesGatewayAvailability.available) {
      return HermesOutboxHoldGate.gatewayUnavailable;
    }
    if (gateway.recoveryState != HermesRecoveryState.normal) {
      return HermesOutboxHoldGate.recoveryBlocked;
    }
    if (gateway.restoredAwaitingRecipient) {
      return HermesOutboxHoldGate.restorationHold;
    }
    if (channel.availability != HermesChannelAvailability.available) {
      return HermesOutboxHoldGate.channelUnavailable;
    }
    if (conversation.kind != ConversationKind.hermesRelay) {
      return HermesOutboxHoldGate.conversationKind;
    }
    if (conversation.isDeleted) return HermesOutboxHoldGate.conversationDeleted;
    if (message.isDeleted) return HermesOutboxHoldGate.messageDeleted;
    if (message.conversationId != channel.conversationId) {
      return HermesOutboxHoldGate.messageRoute;
    }
    if (message.role != MessageRole.user) {
      return HermesOutboxHoldGate.messageRole;
    }
    if (binding.author != HermesMessageAuthor.user) {
      return HermesOutboxHoldGate.bindingAuthor;
    }
    if (binding.direction != HermesMessageDirection.outbound) {
      return HermesOutboxHoldGate.bindingDirection;
    }
    if (binding.clientMessageId == null) {
      return HermesOutboxHoldGate.clientMessageIdMissing;
    }
    return null;
  }
}
