// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_messenger.dart';

/// Observes action settlement without changing its result or transaction.
final class HermesOutboxActionDiagnostics {
  HermesOutboxActionDiagnostics(this.db, this.emit);

  late final _logger = HermesOutboxDiagnosticSink(emit);

  final AppDatabase db;
  final void Function(LogEvent, {required Map<String, LogValue> fields})? emit;

  // Diagnostic reads must never replace the action's original refusal.
  Future<Map<String, LogValue>> _deletedClaimHeadFields(int messageId) async {
    try {
      final bindings = db.hermesMessageBindings;
      final messages = db.messages;
      final target =
          await (db.select(bindings).join([
                innerJoin(
                  messages,
                  messages.id.equalsExp(bindings.localMessageId),
                ),
              ])..where(
                bindings.localMessageId.equals(messageId) & messages.isDeleted,
              ))
              .getSingleOrNull();
      if (target == null) return const {};
      final items = db.hermesOutboxItems;
      final channels = db.hermesChannelBindings;
      final gateways = db.hermesGatewayAccounts;
      final conversations = db.conversations;
      // Match claim selection before its admission gates, including deleted
      // messages and every blocking state, rather than the shown review head.
      final head =
          await (db.select(items).join([
                  innerJoin(
                    bindings,
                    bindings.id.equalsExp(items.messageBindingId),
                  ),
                  innerJoin(
                    messages,
                    messages.id.equalsExp(bindings.localMessageId),
                  ),
                  innerJoin(
                    channels,
                    channels.id.equalsExp(bindings.channelBindingId),
                  ),
                  innerJoin(
                    gateways,
                    gateways.id.equalsExp(channels.gatewayAccountId),
                  ),
                  innerJoin(
                    conversations,
                    conversations.id.equalsExp(channels.conversationId),
                  ),
                ])
                ..where(
                  bindings.channelBindingId.equals(
                        target.readTable(bindings).channelBindingId,
                      ) &
                      items.state.isInValues(hermesBlockingOutboxStates),
                )
                ..orderBy([OrderingTerm.asc(items.id)])
                ..limit(1))
              .getSingleOrNull();
      if (head == null) return const {};
      return {
        'claimHeadOutboxId': LogValue.ref(
          LogRef.rowId(head.readTable(items).id),
        ),
        'claimHeadMessageDeleted': LogValue.flag(
          head.readTable(messages).isDeleted,
        ),
      };
    } catch (error) {
      _logger.event(
        LogEvents.syncHermesOutboxDegraded,
        fields: hermesOutboxFailureFields(
          error,
          source: 'hermes_outbox_action',
          operation: 'read_claim_head',
        ),
      );
      return const {};
    }
  }

  /// Records an authenticated removal from the deleted row's prior state.
  void accepted(HermesOutboxItem row, {HermesRemoteEvent? remoteEvent}) {
    if (row.state != HermesOutboxState.needsReview || emit == null) return;
    _logger.afterCommit(
      db,
      LogEvents.syncHermesOutboxReviewExitObserved,
      remoteEvent: remoteEvent,
      fields: {
        'outboxId': LogValue.ref(LogRef.rowId(row.id)),
        'previousState': LogValue.token('needs_review'),
        'state': LogValue.token('removed'),
        'outcome': LogValue.token('accepted'),
        'reason': LogValue.token('other'),
      },
    );
  }

  /// Publishes an action using the prior row and the state its own write set.
  Future<T> run<T>(
    int messageId, {
    required String reason,
    required Future<T> Function(
      void Function(HermesOutboxItem) observe,
      void Function(HermesOutboxState) settled,
    )
    action,
  }) async {
    if (emit == null) return action((_) {}, (_) {});
    final watch = Stopwatch()..start();
    HermesOutboxItem? before;
    HermesOutboxState? after;
    final cancel = reason == 'cancelled';
    final resend = reason == 'resent';
    Map<String, LogValue> fields(Duration elapsed) => {
      'localMessageId': LogValue.ref(LogRef.rowId(messageId)),
      if (before != null) 'outboxId': LogValue.ref(LogRef.rowId(before!.id)),
      'previousState': LogValue.token(
        before == null ? 'missing' : enumToken(before!.state.name),
      ),
      'reason': LogValue.token(reason),
      'elapsedMs': LogValue.elapsed(elapsed),
    };

    if (cancel || resend) {
      _logger.event(
        cancel
            ? LogEvents.syncHermesOutboxCancelStarted
            : LogEvents.syncHermesOutboxResendStarted,
        fields: {
          'localMessageId': LogValue.ref(LogRef.rowId(messageId)),
          'reason': LogValue.token(reason),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
    try {
      final result = await action(
        (item) => before = item,
        (state) => after = state,
      );
      if (cancel || resend) {
        _logger.event(
          cancel
              ? LogEvents.syncHermesOutboxCancelOk
              : LogEvents.syncHermesOutboxResendOk,
          fields: fields(watch.elapsed),
        );
      }
      if (before?.state == HermesOutboxState.needsReview &&
          after != null &&
          after != HermesOutboxState.needsReview) {
        _logger.afterCommit(
          db,
          LogEvents.syncHermesOutboxReviewExitObserved,
          fields: {...fields(watch.elapsed), 'state': LogValue.name(after!)},
        );
      }
      return result;
    } catch (error) {
      _logger.event(
        cancel
            ? LogEvents.syncHermesOutboxCancelFailed
            : resend
            ? LogEvents.syncHermesOutboxResendFailed
            : LogEvents.syncHermesOutboxDegraded,
        fields: {
          ...fields(watch.elapsed),
          if (cancel &&
              error is HermesMessengerException &&
              error.reason == HermesMessengerFailure.invalidOutboxAction)
            ...await _deletedClaimHeadFields(messageId),
          ...hermesOutboxFailureFields(
            error,
            source: 'hermes_outbox_action',
            operation: reason,
          ),
        },
      );
      rethrow;
    }
  }
}

/// Restricts failures to the outbox's known diagnostic vocabulary.
Map<String, LogValue> hermesOutboxFailureFields(
  Object error, {
  required String source,
  required String operation,
}) => {
  if (error is HermesMessengerException) ...{
    'reason': LogValue.name(error.reason),
    if (error.check case final check?) 'check': LogValue.name(check),
  },
  'origin': LogValue.token(source),
  'name': LogValue.token(operation),
  'failureCategory': LogValue.errorType(error),
  'errorCode': LogValue.errorCode(stableDiagnosticErrorCode(error, 'sync')),
};

final _outboxCommitKey = Object();
typedef _OutboxCommit = ({
  HermesRemoteEvent? remoteEvent,
  void Function() publish,
});

Map<AppDatabase, List<_OutboxCommit>>? get _outboxCommitScopes =>
    Zone.current[_outboxCommitKey] as Map<AppDatabase, List<_OutboxCommit>>?;

/// Holds observations until the transaction that owns their changes succeeds.
Future<T> withHermesOutboxCommit<T>(
  AppDatabase db,
  Future<T> Function() write,
) async {
  final scopes = _outboxCommitScopes;
  final pending = <_OutboxCommit>[];
  final result = await runZoned(
    write,
    zoneValues: {
      _outboxCommitKey: {...?scopes, db: pending},
    },
  );
  final parent = scopes?[db];
  if (parent != null) {
    parent.addAll(pending);
  } else if (!db.isInsideTransaction) {
    for (final observation in pending) {
      observation.publish();
    }
  }
  return result;
}

/// Drops evidence for a quarantined event whose savepoint rolled back.
void discardHermesOutboxObservation(AppDatabase db, HermesRemoteEvent event) {
  _outboxCommitScopes?[db]?.removeWhere(
    (observation) => identical(observation.remoteEvent, event),
  );
}

/// Isolates the reporting port from the action or hold being observed.
final class HermesOutboxDiagnosticSink {
  const HermesOutboxDiagnosticSink(this._emit);

  final void Function(LogEvent, {required Map<String, LogValue> fields})? _emit;

  /// Delivers a diagnostic without allowing sink failures to escape.
  void event(LogEvent event, {required Map<String, LogValue> fields}) {
    try {
      _emit?.call(event, fields: fields);
      // log-hygiene: ignore The sink is the outer reporting boundary. Reporting its failure through that same sink could recurse.
    } on Object {
      return;
    }
  }

  /// Records a snapshot for the owner that can establish the durable commit.
  void afterCommit(
    AppDatabase db,
    LogEvent event, {
    required Map<String, LogValue> fields,
    HermesRemoteEvent? remoteEvent,
  }) {
    if (_emit == null) return;
    final pending = _outboxCommitScopes?[db];
    if (pending != null) {
      pending.add((
        remoteEvent: remoteEvent,
        publish: () => this.event(event, fields: fields),
      ));
    } else if (!db.isInsideTransaction) {
      this.event(event, fields: fields);
    }
  }
}

/// The cancellation write shared by explicit decisions and automatic repair.
Future<void> cancelHermesOutboxRow(
  AppDatabase db,
  HermesOutboxItem item,
  DateTime now, {
  HermesOutboxReasonCode? reason,
}) async {
  final changed =
      await (db.update(db.hermesOutboxItems)..where(
            (table) =>
                table.id.equals(item.id) &
                table.state.equalsValue(item.state) &
                table.attemptFence.equals(item.attemptFence),
          ))
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.cancelled),
              attemptFence: Value(item.attemptFence + 1),
              nextAttemptAt: const Value(null),
              reasonCode: Value(
                reason ??
                    (item.firstAttemptAt != null ||
                            item.state == HermesOutboxState.attempting
                        ? HermesOutboxReasonCode.userStoppedRetrying
                        : HermesOutboxReasonCode.userCancelled),
              ),
              updatedAt: Value(now),
            ),
          );
  if (changed != 1) throw StateError('Hermes outbox cancellation lost its row');
}
