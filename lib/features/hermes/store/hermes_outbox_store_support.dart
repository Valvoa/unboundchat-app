// SPDX-License-Identifier: MIT
part of 'hermes_outbox_store.dart';

const _hermesAutomaticStates = {
  HermesOutboxState.queued,
  HermesOutboxState.backoff,
};

const _hermesSafeRetryWindow = Duration(days: 28);
// Drift persists whole seconds. Allow a small correction at that precision,
// without authorizing replay when an attempt is observably in the future.
const _hermesRestartClockTolerance = Duration(seconds: 1);

mixin _HermesOutboxSupport {
  HermesStoreContext get _context;
  AppDatabase get _db;
  DateTime Function() get _now;
  Future<HermesConversationResult<HermesConversationAddress>> Function(int)
  get loadConversationAddress;
  final _crashDiscards = <int>{};
  void Function(LogEvent, {required Map<String, LogValue> fields})?
  get historyDiagnostics;

  HermesOutboxHoldObserver get _holdObserver => HermesOutboxHoldObserver(
    db: _db,
    now: _now,
    backoffRemaining: _backoffRemaining,
    retryWindowGate: _retryWindowGate,
    diagnostics: historyDiagnostics,
  );

  HermesOutboxHoldGate? _retryWindowGate(HermesOutboxItem item) {
    if (!_wasAttempted(item)) return null;
    final remaining = _safeRetryRemaining(item);
    if (remaining == null) return HermesOutboxHoldGate.clockInconsistent;
    return remaining <= Duration.zero
        ? HermesOutboxHoldGate.retryWindowExpired
        : null;
  }

  /// Observes transport holds outside of claim admission.
  Future<void> observeOutboxHolds({
    HermesOutboxHoldGate? Function(String, String)? pumpGate,
    bool legacyPump = false,
    String? gatewayId,
  }) => _holdObserver.observe(
    pumpGate: pumpGate,
    skipGateway: legacyPump ? _context.e2eGateways.ids.contains : null,
    gatewayId: gatewayId,
  );

  // The repository adapter retains the public visibleForTesting annotation.
  void setOutboxElapsedForTesting(Duration Function() elapsed) =>
      HermesOutboxRetryClock.installForTesting(_db, elapsed);

  HermesOutboxRetryClock get _outboxClock => HermesOutboxRetryClock.of(_db);

  Duration? _safeRetryRemaining(HermesOutboxItem item, {DateTime? now}) {
    if (!_outboxClock.hasAttempt(item.id)) {
      // Before startup recovery or a live claim there is no elapsed evidence
      // for this owner. Compare restored timestamps in their wall domain.
      return _persistedSafeRetryRemaining(item, now ?? _now());
    }
    final next = item.nextAttemptAt;
    if (next != null &&
        _outboxClock.backoff(item.id)?.wallSeconds !=
            next.millisecondsSinceEpoch ~/ 1000) {
      return null;
    }
    return _outboxClock.remaining(
      item.id,
      item.messageBindingId,
      item.firstAttemptAt,
      item.lastAttemptAt,
      _hermesSafeRetryWindow,
    );
  }

  Duration? _persistedSafeRetryRemaining(HermesOutboxItem item, DateTime now) {
    final first = item.firstAttemptAt;
    final last = item.lastAttemptAt;
    final consistent =
        first != null &&
        first.difference(now) <= _hermesRestartClockTolerance &&
        (last == null ||
            (last.difference(now) <= _hermesRestartClockTolerance &&
                first.difference(last) <= _hermesRestartClockTolerance));
    if (!consistent) return null;
    return _hermesSafeRetryWindow - now.difference(first);
  }

  void _rememberPersistedAttempt(HermesOutboxItem item, DateTime now) {
    if (!_outboxClock.hasAttempt(item.id)) {
      final remaining = _persistedSafeRetryRemaining(item, now);
      final at = _outboxClock.elapsed;
      // Remember contradictory evidence too: a later wall correction cannot
      // turn a quarantined channel follower into an automatic retry.
      _outboxClock.restored(
        id: item.id,
        bindingId: item.messageBindingId,
        first: item.firstAttemptAt,
        last: item.lastAttemptAt,
        started: remaining == null
            ? null
            : at - (_hermesSafeRetryWindow - remaining),
        wallAnchor: now,
        at: at,
      );
      final deadline = item.nextAttemptAt;
      if (deadline != null) {
        _rememberBackoff(item.id, deadline, now);
      }
    }
  }

  Duration _backoffRemaining(HermesOutboxItem item, DateTime now) {
    final deadline = item.nextAttemptAt;
    if (deadline == null) return Duration.zero;
    final saved = _outboxClock.backoff(item.id);
    if (saved == null) return deadline.difference(now);
    // Startup recovery and live settlement translate deadlines once. Later
    // wall corrections cannot change the remaining time of that witness.
    if (saved.wallSeconds != deadline.millisecondsSinceEpoch ~/ 1000) {
      return Duration.zero;
    }
    return saved.due - _outboxClock.elapsed;
  }

  void _rememberBackoff(
    int id,
    DateTime deadline,
    DateTime now, {
    bool immediate = false,
  }) {
    var delay = deadline.difference(now);
    final anchoredNow = immediate ? null : _outboxClock.anchoredWallNow(id);
    if (anchoredNow != null) {
      // retryAt is an existing wall-deadline API. It may have been computed
      // before a clock correction while settlement awaited SQLite. Use the
      // later of both interpretations; a correction cannot shorten backoff.
      final anchoredDelay = deadline.difference(anchoredNow);
      if (anchoredDelay > delay) delay = anchoredDelay;
    }
    _outboxClock.rememberBackoff(
      id,
      wallSeconds: deadline.millisecondsSinceEpoch ~/ 1000,
      due: _outboxClock.elapsed + (delay.isNegative ? Duration.zero : delay),
    );
  }

  bool _insideSafeWindow(HermesOutboxItem item) {
    if (!_wasAttempted(item)) return true;
    // Recovery or a live claim anchors the persisted wall age. Only elapsed
    // time can consume that witness during this database owner's lifetime.
    final remaining = _safeRetryRemaining(item);
    return remaining != null && remaining > Duration.zero;
  }

  bool _wasAttempted(HermesOutboxItem item) =>
      item.firstAttemptAt != null ||
      item.lastAttemptAt != null ||
      item.retryCount > 0 ||
      item.state == HermesOutboxState.attempting ||
      (item.state == HermesOutboxState.backoff &&
          item.reasonCode != HermesOutboxReasonCode.mailboxFull);

  Future<({HermesConversationAddress address, String requestId})>
  prepareCrashDiscard(int localMessageId) async {
    return _db.transaction(() async {
      final message = await (_db.select(
        _db.messages,
      )..where((m) => m.id.equals(localMessageId))).getSingle();
      final binding = await (_db.select(
        _db.hermesMessageBindings,
      )..where((b) => b.localMessageId.equals(localMessageId))).getSingle();
      final channel = await (_db.select(
        _db.hermesChannelBindings,
      )..where((c) => c.id.equals(binding.channelBindingId))).getSingle();
      final address = (await loadConversationAddress(
        channel.conversationId,
      )).value;
      final metadata = jsonDecode(message.requestMetadata ?? '{}');
      final request = metadata['hermesUnfinished'];
      if (address == null ||
          request is! String ||
          binding.direction != HermesMessageDirection.outbound ||
          metadata['hermesDiscard'] != null ||
          !_context.e2eGateways.ids.contains(address.gatewayId)) {
        throw StateError('Crash decision is unavailable');
      }
      _crashDiscards.add(localMessageId);
      await (_db.update(
        _db.messages,
      )..where((m) => m.id.equals(localMessageId))).write(
        MessagesCompanion(
          requestMetadata: Value(
            jsonEncode({
              'hermesUnfinished': request,
              'hermesDiscard': 'unknown',
            }),
          ),
        ),
      );
      return (address: address, requestId: request);
    });
  }

  Future<void> finishCrashDiscard(int localMessageId) async {
    _crashDiscards.remove(localMessageId);
    // A receipt edit may already have replaced this metadata. Touch only its
    // outstanding decision, never restore an old unfinished state over it.
    await _db.customUpdate(
      'UPDATE messages SET request_metadata=request_metadata WHERE id=? '
      "AND request_metadata LIKE '%hermesUnfinished%'",
      variables: [Variable.withInt(localMessageId)],
      updates: {_db.messages},
    );
  }
}

/// Selects the first blocking row from a channel in ascending outbox ID order.
T? _hermesOutboxHead<T>(
  Iterable<T> orderedRows,
  HermesOutboxItem Function(T) itemOf,
) {
  for (final row in orderedRows) {
    if (hermesBlockingOutboxStates.contains(itemOf(row).state)) return row;
  }
  return null;
}

/// Retires a blocking row whose local message or binding cannot be sent.
Future<bool> _settleUnsendableHermesOutbox(
  AppDatabase db,
  HermesOutboxDiagnosticSink diagnostics,
  HermesOutboxItem item,
  HermesChannelBinding channel,
  HermesMessageBinding binding,
  Message message,
  Conversation conversation,
  DateTime now,
) async {
  if (!hermesBlockingOutboxStates.contains(item.state) ||
      conversation.isDeleted) {
    return false;
  }
  final gate = switch (message) {
    _ when conversation.kind != ConversationKind.hermesRelay =>
      HermesOutboxHoldGate.conversationKind,
    _ when message.conversationId != channel.conversationId =>
      HermesOutboxHoldGate.messageRoute,
    _ when message.isDeleted => HermesOutboxHoldGate.messageDeleted,
    _ when message.role != MessageRole.user => HermesOutboxHoldGate.messageRole,
    _ when binding.author != HermesMessageAuthor.user =>
      HermesOutboxHoldGate.bindingAuthor,
    _ when binding.direction != HermesMessageDirection.outbound =>
      HermesOutboxHoldGate.bindingDirection,
    _ => null,
  };
  // An authenticated inbound event can populate a missing client message ID.
  if (gate == null) return false;
  final deleted = gate == HermesOutboxHoldGate.messageDeleted;
  await cancelHermesOutboxRow(db, item, now);
  diagnostics.afterCommit(
    db,
    deleted
        ? syncHermesOutboxSettlementObserved
        : syncHermesOutboxSettlementDegraded,
    fields: {
      'operation': LogValue.token('settle_unsendable_head'),
      'gate': LogValue.token(enumToken(gate.name)),
      'outboxId': LogValue.ref(LogRef.rowId(item.id)),
      'fromState': LogValue.token(enumToken(item.state.name)),
      'settledCount': LogValue.count(1),
      'messageDeleted': LogValue.flag(message.isDeleted),
    },
  );
  return true;
}
