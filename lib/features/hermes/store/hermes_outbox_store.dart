// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/performance/ui_work_context.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_events/hermes_outbox_events.dart'
    show syncHermesOutboxSettlementObserved, syncHermesOutboxSettlementDegraded;
import '../../../services/logging/log_fields.dart';
import '../../chat/data/conversation_store_watch.dart';
import '../hermes_conversation_repository.dart';
import '../hermes_conversation_address.dart';
import '../hermes_media.dart';
import '../hermes_messenger.dart';
import '../hermes_transfer_queue.dart';
import 'hermes_interactive_store.dart';
import 'hermes_outbox_hold_observer.dart';
import 'src/hermes_history_gap_scope.dart';
import 'src/hermes_outbox_action_validation.dart';
import 'src/hermes_outbox_retry_clock.dart';
import 'hermes_media_store.dart';
import 'hermes_store_context.dart';
import 'hermes_topology_store.dart';

import 'hermes_outbox_action_diagnostics.dart';
import 'hermes_outbox_store_hooks.dart';

export 'hermes_outbox_store_hooks.dart';
export 'src/hermes_outbox_action_validation.dart' show HermesOutboxActionRecord;

part 'hermes_outbox_store_support.dart';
part 'hermes_outbox_delivery_projection.dart';

/// Send-side persistence on the repository's exact database and account owner.
final class HermesOutboxStore
    with _HermesOutboxSupport, _HermesOutboxDeliveryProjection {
  HermesOutboxStore(this._context, this._hooks);

  @override
  final HermesStoreContext _context;
  final HermesOutboxStoreHooks _hooks;
  bool _inboundRecoveryComplete = false;
  @override
  AppDatabase get _db => _context.db;
  @override
  DateTime Function() get _now => _context.now;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  String Function() get _clientMessageIdGenerator =>
      _context.clientMessageIdGenerator;
  Timer Function(Duration, void Function()) get _timerFactory =>
      _context.timerFactory;
  void Function(String) get _validateId => _hooks.validateId;
  @override
  HermesMediaStore get _mediaStore => _hooks.mediaStore();
  HermesInteractiveStore get _interactiveStore => _hooks.interactiveStore();
  HermesTopologyStore get _topologyStore => _hooks.topologyStore();
  @override
  Set<String> get _catchingUpGateways => _hooks.catchingUpGateways();
  StreamController<String> get _catchUpChanges => _hooks.catchUpChanges();
  Future<bool> Function(int) get _conversationSendBlocked =>
      _hooks.conversationSendBlocked;
  Future<void> Function(int) get _requireConversationSendAllowed =>
      _hooks.requireConversationSendAllowed;
  Future<HermesGatewayDeliverySnapshot?> Function(String)
  get loadGatewayDeliverySnapshot => _hooks.loadGatewayDeliverySnapshot;
  @override
  Future<HermesConversationResult<HermesConversationAddress>> Function(int)
  get loadConversationAddress => _hooks.loadConversationAddress;
  Future<void> Function({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  })
  get markOutboxItemAccepted => _hooks.markOutboxItemAccepted;
  @override
  void Function(LogEvent, {required Map<String, LogValue> fields})?
  get historyDiagnostics => _hooks.historyDiagnostics();

  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) {
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final outbox = _db.hermesOutboxItems;
    final gaps = _db.hermesHistoryGaps;
    final media = _db.hermesMessageMedia;
    final assets = _db.hermesMediaAssets;
    final hasHistoryGap = hermesHistoryGapNoticeShown(_db);
    final mutations = _db.hermesConversationMutations;
    final deleteRows = _db.selectOnly(mutations)
      ..addColumns([mutations.clientActionId])
      ..where(
        mutations.conversationId.equalsExp(channels.conversationId) &
            mutations.kind.equals('delete') &
            mutations.lastOutcome.isIn(['pending', 'unknown']),
      );
    final deleting = existsQuery(deleteRows);
    final query =
        _db.select(channels).join([
            innerJoin(
              gateways,
              gateways.id.equalsExp(channels.gatewayAccountId),
            ),
            innerJoin(
              conversations,
              conversations.id.equalsExp(channels.conversationId),
            ),
            leftOuterJoin(
              bindings,
              bindings.channelBindingId.equalsExp(channels.id),
            ),
            leftOuterJoin(
              messages,
              messages.id.equalsExp(bindings.localMessageId),
            ),
            leftOuterJoin(
              outbox,
              outbox.messageBindingId.equalsExp(bindings.id),
            ),
            leftOuterJoin(
              media,
              media.messageBindingId.equalsExp(bindings.id) &
                  media.role.equalsValue(HermesMediaLinkRole.upload),
            ),
            leftOuterJoin(
              assets,
              assets.assetId.equalsExp(media.assetId) &
                  assets.generation.equalsExp(media.assetGeneration),
            ),
          ])
          ..addColumns([hasHistoryGap, deleting])
          ..where(channels.conversationId.equals(conversationId))
          ..orderBy([OrderingTerm.asc(outbox.id)]);

    late final StreamController<HermesConversationDelivery> controller;
    StreamSubscription<List<TypedResult>>? changesSubscription;
    StreamSubscription<String>? catchUpSubscription;
    // The newest rows this stream projected. Catch-up is RAM-only, so a flip
    // has to re-project these rather than re-read an unchanged database.
    List<TypedResult>? latestRows;
    Timer? safetyTimer;
    var safetyScheduleRevision = 0;
    var cancelled = false;

    void addError(Object error, StackTrace stackTrace) {
      if (!cancelled && !controller.isClosed) {
        controller.addError(error, stackTrace);
      }
    }

    late void Function(List<TypedResult>) scheduleSafetyBoundary;

    Future<void> refreshSafetyBoundary(int revision) =>
        _promoteExpiredConversationOutbox(conversationId)
            .then<void>((_) async {
              if (cancelled || revision != safetyScheduleRevision) return;
              final freshRows = await query.get();
              if (cancelled || revision != safetyScheduleRevision) return;
              scheduleSafetyBoundary(freshRows);
            })
            .then<void>((_) {}, onError: addError);

    scheduleSafetyBoundary = (rows) {
      final revision = ++safetyScheduleRevision;
      safetyTimer?.cancel();
      safetyTimer = null;
      final target = _nextSafetyBoundary(rows);
      if (cancelled || target == null) return;
      safetyTimer = _timerFactory(target, () {
        if (cancelled || revision != safetyScheduleRevision) return;
        safetyTimer = null;
        unawaited(refreshSafetyBoundary(revision));
      });
    };

    void acceptRows(List<TypedResult> rows) {
      if (cancelled) return;
      try {
        final delivery = _projectDelivery(rows, hasHistoryGap, deleting);
        latestRows = rows;
        scheduleSafetyBoundary(rows);
        controller.add(delivery);
        // log-hygiene: ignore addError forwards this exact failure and stack to the conversation delivery stream.
      } on Object catch (error, stackTrace) {
        addError(error, stackTrace);
      }
    }

    controller = StreamController<HermesConversationDelivery>(
      onListen: () {
        // Catch-up is RAM-only, so a flip re-projects the last rows through
        // the same entry point the database uses. Reusing `acceptRows` keeps
        // one error path and one safety-boundary schedule for this stream.
        catchUpSubscription = _catchUpChanges.stream.listen((gatewayId) {
          final rows = latestRows;
          if (rows != null &&
              rows.first.readTable(gateways).gatewayId == gatewayId) {
            acceptRows(rows);
          }
        }, onError: addError);
        unawaited(
          _promoteExpiredConversationOutbox(conversationId).then<void>(
            (_) {
              if (cancelled) return;
              changesSubscription =
                  watchConversationStore(
                    _db,
                    TableUpdateQuery.onAllTables([
                      channels,
                      gateways,
                      conversations,
                      bindings,
                      messages,
                      outbox,
                      gaps,
                      media,
                      assets,
                      mutations,
                    ]),
                    query.get,
                    equivalent: sameJoinedRows,
                    failureEvent: LogEvents.chatHermesDeliveryFailed,
                    failureCode: AppErrorCode.asyncReadFailed,
                    workKind: UiWorkKind.transcriptQuery,
                  ).listen(
                    acceptRows,
                    onError: addError,
                    onDone: () {
                      safetyScheduleRevision++;
                      safetyTimer?.cancel();
                      safetyTimer = null;
                      if (!cancelled) unawaited(controller.close());
                    },
                  );
            },
            onError: (Object error, StackTrace stackTrace) {
              addError(error, stackTrace);
              if (!cancelled) unawaited(controller.close());
            },
          ),
        );
      },
      onCancel: () async {
        cancelled = true;
        safetyScheduleRevision++;
        safetyTimer?.cancel();
        safetyTimer = null;
        latestRows = null;
        await Future.wait([
          Future<void>.sync(() => changesSubscription?.cancel()),
          Future<void>.sync(() => catchUpSubscription?.cancel()),
        ]);
      },
    );
    return controller.stream;
  }

  Duration? _nextSafetyBoundary(List<TypedResult> rows) {
    Duration? earliest;
    for (final row in rows) {
      final item = row.readTableOrNull(_db.hermesOutboxItems);
      // Failed rows are outside the sweep, so they need no boundary timer.
      if (item == null ||
          (item.state != HermesOutboxState.queued &&
              item.state != HermesOutboxState.backoff) ||
          !_wasAttempted(item)) {
        continue;
      }
      final remaining = _safeRetryRemaining(item) ?? Duration.zero;
      final candidate = remaining.isNegative ? Duration.zero : remaining;
      if (earliest == null || candidate < earliest) earliest = candidate;
    }
    return earliest;
  }

  Stream<Set<String>> watchAutomaticOutboxGatewayIds() {
    final outbox = _db.hermesOutboxItems;
    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final mutations = _db.hermesConversationMutations;
    final deleteRows = _db.selectOnly(mutations)
      ..addColumns([mutations.clientActionId])
      ..where(
        mutations.conversationId.equalsExp(channels.conversationId) &
            mutations.kind.equals('delete') &
            mutations.lastOutcome.isIn(['pending', 'unknown']),
      );
    final deleting = existsQuery(deleteRows);
    final query =
        _db.select(outbox).join([
            innerJoin(bindings, bindings.id.equalsExp(outbox.messageBindingId)),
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
            gateways.availability.equalsValue(
                  HermesGatewayAvailability.available,
                ) &
                gateways.recoveryState.equalsValue(HermesRecoveryState.normal) &
                gateways.restoredAwaitingRecipient.equals(false) &
                channels.availability.equalsValue(
                  HermesChannelAvailability.available,
                ) &
                conversations.isDeleted.equals(false) &
                deleting.not(),
          )
          ..orderBy([OrderingTerm.asc(outbox.id)]);
    // A send on the wire owns only its own row; later rows in its channel
    // stay claimable while it is live.
    return query.watch().map(
      (rows) => Set.unmodifiable({
        for (final row in rows)
          if (_hermesAutomaticStates.contains(row.readTable(outbox).state))
            row.readTable(gateways).gatewayId,
      }),
    );
  }

  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    required int maxAttempts,
    required Set<String> excludedChannelIds,
  }) async {
    _validateId(gatewayId);
    if (maxAttempts < 1 || maxAttempts > 4) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts');
    }
    for (final channelId in excludedChannelIds) {
      _validateId(channelId);
    }
    if (_accountAuthority.terminal) {
      return const HermesOutboxClaimBatch(attempts: []);
    }
    final holds = <int, HermesOutboxHoldGate>{};
    final observe = historyDiagnostics != null;
    // Encrypted reply recovery names the retained row and fence. It may claim
    // only that row at that fence; every other row stays untouched.
    final recovery = Zone.current[#hermesOutboxReplyRecovery];
    final retained = recovery is HermesOutboxAttemptFence ? recovery : null;
    bool otherThanRetained(HermesOutboxItem item) =>
        retained != null &&
        (item.id != retained.outboxId ||
            item.attemptFence != retained.attemptFence);
    // The hosted pump names rows whose call is still live. A retry of such a
    // row waits unclaimed, so it costs no attempt; that call's settlement
    // requests the next pass.
    final live = Zone.current[#hermesOutboxLiveRows];
    final liveRowIds = live is Set<int> ? live : const <int>{};
    final batch = await _withOutboxCommit(() async {
      final now = _now();
      final claimElapsed = _outboxClock.elapsed;
      final outbox = _db.hermesOutboxItems;
      final bindings = _db.hermesMessageBindings;
      final channels = _db.hermesChannelBindings;
      final gateways = _db.hermesGatewayAccounts;
      final messages = _db.messages;
      final conversations = _db.conversations;
      final richStates = _db.hermesMessageRichStates;
      final rows =
          await (_db.select(outbox).join([
                  innerJoin(
                    bindings,
                    bindings.id.equalsExp(outbox.messageBindingId),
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
                    messages,
                    messages.id.equalsExp(bindings.localMessageId),
                  ),
                  innerJoin(
                    conversations,
                    conversations.id.equalsExp(channels.conversationId),
                  ),
                  leftOuterJoin(
                    richStates,
                    richStates.messageBindingId.equalsExp(bindings.id),
                  ),
                ])
                ..where(gateways.gatewayId.equals(gatewayId))
                ..orderBy([OrderingTerm.asc(outbox.id)]))
              .get();
      if (_accountAuthority.terminal) {
        return const HermesOutboxClaimBatch(attempts: []);
      }
      // Media acceptance and receive echoes can delete rows outside this part.
      // Bound their leftover RAM witnesses without discarding any live retry.
      if (_outboxClock.attemptCount >= 64) {
        final ids = await (_db.selectOnly(
          outbox,
        )..addColumns([outbox.id])).get();
        final live = ids.map((row) => row.read(outbox.id)!).toSet();
        _outboxClock.retainOnly(live);
        if (_accountAuthority.terminal) {
          return const HermesOutboxClaimBatch(attempts: []);
        }
      }
      // A channel or conversation gate holds every row there, so it is
      // reported once per channel. A row's own gate is reported per row.
      final channelHolds = <int>{};
      void hold(
        HermesOutboxItem item,
        HermesChannelBinding channel,
        HermesOutboxHoldGate gate,
      ) {
        if (!observe ||
            item.state != HermesOutboxState.backoff ||
            _backoffRemaining(item, now) > Duration.zero) {
          return;
        }
        if (!HermesOutboxHoldObserver.rowGates.contains(gate) &&
            !channelHolds.add(channel.id)) {
          return;
        }
        holds[item.id] = gate;
      }

      final liveRows = <TypedResult>[];
      final diagnostics = HermesOutboxDiagnosticSink(historyDiagnostics);
      for (final row in rows) {
        final item = row.readTable(outbox);
        if (!hermesBlockingOutboxStates.contains(item.state)) continue;
        if (!otherThanRetained(item) &&
            await _settleUnsendableHermesOutbox(
              _db,
              diagnostics,
              item,
              row.readTable(channels),
              row.readTable(bindings),
              row.readTable(messages),
              row.readTable(conversations),
              now,
            )) {
          continue;
        }
        liveRows.add(row);
      }
      // The first ready row of each channel, in local order: a channel offers
      // one row per pass. A send on the wire owns only its own row, and a row
      // waiting for its own backoff, cancellation, review or message-local
      // gate never stops a later independent row.
      final candidates = <TypedResult>[];
      final busyChannels = <int>{};
      final sendBlocked = <int, bool>{};
      DateTime? nextWakeAt;
      for (final row in liveRows) {
        final item = row.readTable(outbox);
        if (!_hermesAutomaticStates.contains(item.state)) continue;
        if (otherThanRetained(item) || liveRowIds.contains(item.id)) continue;
        final channel = row.readTable(channels);
        // A row behind this pass's own claim is reported by the transport.
        if (busyChannels.contains(channel.id)) continue;
        final binding = row.readTable(bindings);
        final gate = HermesOutboxHoldObserver.admissionGate(
          gateway: row.readTable(gateways),
          channel: channel,
          binding: binding,
          message: row.readTable(messages),
          conversation: row.readTable(conversations),
          excluded: excludedChannelIds.contains(channel.channelId),
        );
        if (gate != null) {
          hold(item, channel, gate);
          continue;
        }
        if (sendBlocked[channel.id] ??= await _conversationSendBlocked(
          channel.conversationId,
        )) {
          hold(
            item,
            channel,
            HermesOutboxHoldObserver.conversationGate(
              channel,
              deletionPending: true,
            )!,
          );
          continue;
        }
        final media = await _mediaStore.mediaForBinding(binding.id);
        // A user retry waits for the old action's cancellation fence without
        // spending retry attempts. Later rows in the channel may still go.
        if (media != null && media.cancelState != HermesMediaCancelState.none) {
          hold(item, channel, HermesOutboxHoldGate.mediaCancellation);
          continue;
        }
        final retryWindowGate = _retryWindowGate(item);
        if (retryWindowGate != null) {
          hold(item, channel, retryWindowGate);
          await _markNeedsReview(item, now);
          continue;
        }
        final delay = _backoffRemaining(item, now);
        if (delay > Duration.zero) {
          final safeRemaining = _safeRetryRemaining(item, now: now);
          final wakeDelay = safeRemaining != null && safeRemaining < delay
              ? safeRemaining
              : delay;
          nextWakeAt = _earlier(nextWakeAt, now.add(wakeDelay));
          continue;
        }
        candidates.add(row);
        busyChannels.add(channel.id);
      }

      final attempts = <HermesOutboxAttemptFence>[];
      for (final row in candidates) {
        final item = row.readTable(outbox);
        final channel = row.readTable(channels);
        if (attempts.length >= maxAttempts) {
          hold(item, channel, HermesOutboxHoldGate.capacity);
          nextWakeAt = _earlier(nextWakeAt, now);
          continue;
        }
        final gateway = row.readTable(gateways);
        final binding = row.readTable(bindings);
        final message = row.readTable(messages);
        final richState = row.readTableOrNull(richStates);
        final firstAttemptAt = item.firstAttemptAt ?? now;
        final nextFence = item.attemptFence + 1;
        final nextRetryCount = item.retryCount + 1;
        final changed =
            await (_db.update(outbox)..where(
                  (table) =>
                      table.id.equals(item.id) &
                      table.state.equalsValue(item.state) &
                      table.attemptFence.equals(item.attemptFence),
                ))
                .write(
                  HermesOutboxItemsCompanion(
                    state: const Value(HermesOutboxState.attempting),
                    attemptFence: Value(nextFence),
                    retryCount: Value(nextRetryCount),
                    firstAttemptAt: Value(firstAttemptAt),
                    lastAttemptAt: Value(now),
                    nextAttemptAt: const Value(null),
                    reasonCode: const Value(null),
                    updatedAt: Value(now),
                  ),
                );
        if (changed != 1) continue;
        if (_wasAttempted(item)) _rememberPersistedAttempt(item, now);
        _outboxClock.claimed(
          id: item.id,
          bindingId: item.messageBindingId,
          first: firstAttemptAt,
          last: now,
          previouslyAttempted: _wasAttempted(item),
          at: claimElapsed,
        );
        _outboxClock.clearBackoff(item.id);
        attempts.add(
          HermesOutboxAttemptFence(
            outboxId: item.id,
            attemptFence: nextFence,
            gatewayId: gateway.gatewayId,
            channelId: channel.channelId,
            rootChannelId: channel.rootChannelId,
            localMessageId: message.id,
            clientMessageId: binding.clientMessageId!,
            text: message.content,
            retryCount: nextRetryCount,
            firstAttemptAt: firstAttemptAt,
            replyToRelayMessageId: richState?.replyToRelayMessageId,
            requestMetadata: message.requestMetadata,
            previousReasonCode: item.reasonCode,
            startsRetryCycle:
                item.state == HermesOutboxState.queued &&
                item.reasonCode == null,
            wasPreviouslyAttempted: _wasAttempted(item),
          ),
        );
      }
      return HermesOutboxClaimBatch(
        attempts: List.unmodifiable(attempts),
        nextWakeAt: nextWakeAt,
      );
    });
    if (observe && !_db.isInsideTransaction) {
      _holdObserver.committedClaim(gatewayId, holds);
    }
    return batch;
  }

  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) {
    _validateId(fence.gatewayId);
    _validateId(fence.channelId);
    _validateId(fence.clientMessageId);
    return _withOutboxCommit(() async {
      if (outcome.kind == HermesOutboxOutcomeKind.accountUnavailable) {
        final reason = outcome.reasonCode;
        if (reason == null) return false;
        final gateway =
            await (_db.select(_db.hermesGatewayAccounts)
                  ..where((table) => table.gatewayId.equals(fence.gatewayId)))
                .getSingleOrNull();
        if (gateway == null) return false;
        final now = _now();
        await _topologyStore.markGatewayUnavailable(gateway, reason, now);
        return true;
      }
      if (outcome.kind == HermesOutboxOutcomeKind.accepted) {
        final acceptance = outcome.acceptance;
        if (acceptance == null) return false;
        await markOutboxItemAccepted(
          gatewayId: fence.gatewayId,
          channelId: fence.channelId,
          clientMessageId: fence.clientMessageId,
          relayMessageId: acceptance.relayMessageId,
          eventId: acceptance.eventId,
          sequence: acceptance.sequence,
        );
        _outboxClock.forget(fence.outboxId);
        _outboxClock.clearBackoff(fence.outboxId);
        return true;
      }

      final item = await (_db.select(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(fence.outboxId))).getSingleOrNull();
      if (item == null ||
          item.state != HermesOutboxState.attempting ||
          item.attemptFence != fence.attemptFence) {
        return false;
      }
      final now = _now();
      switch (outcome.kind) {
        case HermesOutboxOutcomeKind.accepted:
          return false;
        case HermesOutboxOutcomeKind.temporaryFailure:
          if (!_insideSafeWindow(item)) {
            await _markNeedsReview(item, now);
            return true;
          }
          final retryAt = outcome.retryAt;
          final reason = outcome.reasonCode;
          if (retryAt == null || reason == null) return false;
          await (_db.update(
            _db.hermesOutboxItems,
          )..where((table) => table.id.equals(item.id))).write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.backoff),
              retryCount: outcome.countsAsAttempt
                  ? const Value.absent()
                  : const Value(0),
              nextAttemptAt: Value(retryAt),
              reasonCode: Value(reason),
              updatedAt: Value(now),
            ),
          );
          _rememberBackoff(item.id, retryAt, now);
          return true;
        case HermesOutboxOutcomeKind.permanentFailure:
          final reason = outcome.reasonCode;
          if (reason == null) return false;
          await (_db.update(
            _db.hermesOutboxItems,
          )..where((table) => table.id.equals(item.id))).write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.failed),
              nextAttemptAt: const Value(null),
              reasonCode: Value(reason),
              updatedAt: Value(now),
            ),
          );
          final binding =
              await (_db.select(_db.hermesMessageBindings)
                    ..where((table) => table.id.equals(item.messageBindingId)))
                  .getSingle();
          await (_db.update(_db.messages)..where(
                (table) =>
                    table.id.equals(binding.localMessageId) &
                    table.status.equalsValue(MessageStatus.sending),
              ))
              .write(
                const MessagesCompanion(status: Value(MessageStatus.failed)),
              );
          return true;
        case HermesOutboxOutcomeKind.topologyLost:
          final reason = outcome.reasonCode;
          if (reason == null ||
              (reason != HermesOutboxReasonCode.channelArchived &&
                  reason != HermesOutboxReasonCode.channelMissing)) {
            return false;
          }
          final binding =
              await (_db.select(_db.hermesMessageBindings)
                    ..where((table) => table.id.equals(item.messageBindingId)))
                  .getSingleOrNull();
          if (binding == null) return false;
          final channel =
              await (_db.select(_db.hermesChannelBindings)..where(
                    (table) => table.id.equals(binding.channelBindingId),
                  ))
                  .getSingleOrNull();
          if (channel == null || channel.channelId != fence.channelId) {
            return false;
          }
          final gateway =
              await (_db.select(_db.hermesGatewayAccounts)..where(
                    (table) => table.id.equals(channel.gatewayAccountId),
                  ))
                  .getSingleOrNull();
          if (gateway == null || gateway.gatewayId != fence.gatewayId) {
            return false;
          }
          await (_db.update(
            _db.hermesChannelBindings,
          )..where((table) => table.id.equals(channel.id))).write(
            HermesChannelBindingsCompanion(
              availability: Value(
                reason == HermesOutboxReasonCode.channelArchived
                    ? HermesChannelAvailability.archived
                    : HermesChannelAvailability.missing,
              ),
              updatedAt: Value(now),
            ),
          );
          await _topologyStore.failAutomaticChannelOutbox(
            channel.id,
            reason,
            now,
          );
          return true;
        case HermesOutboxOutcomeKind.accountUnavailable:
          return false;
      }
    });
  }

  Future<bool> releaseUnsentOutboxAttempt(HermesOutboxAttemptFence fence) {
    return _db.transaction(() async {
      final item = await (_db.select(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(fence.outboxId))).getSingleOrNull();
      if (item == null ||
          item.state != HermesOutboxState.attempting ||
          item.attemptFence != fence.attemptFence ||
          item.retryCount != fence.retryCount ||
          item.retryCount < 1) {
        return false;
      }
      // Undo the claim's attempt accounting. A row claimed for the first
      // time had no attempt timestamps, so clearing them keeps it an
      // unattempted message: it cancels as cancelled, not stopped retrying,
      // and its safe retry window has not started.
      final firstClaim = !fence.wasPreviouslyAttempted;
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(item.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.queued),
          attemptFence: Value(item.attemptFence + 1),
          retryCount: Value(item.retryCount - 1),
          firstAttemptAt: firstClaim ? const Value(null) : const Value.absent(),
          lastAttemptAt: firstClaim ? const Value(null) : const Value.absent(),
          nextAttemptAt: const Value(null),
          // Releasing a claim does not start a new user retry cycle.
          reasonCode: Value(fence.previousReasonCode),
          updatedAt: Value(_now()),
        ),
      );
      _outboxClock.clearBackoff(item.id);
      if (firstClaim) _outboxClock.forget(item.id);
      return true;
    });
  }

  Future<void> resumeWaitingOutbox(
    String gatewayId,
  ) => _withOutboxCommit(() async {
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return;
    }
    final outbox = _db.hermesOutboxItems;
    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final rows =
        await (_db.select(outbox).join([
              innerJoin(
                bindings,
                bindings.id.equalsExp(outbox.messageBindingId),
              ),
              innerJoin(
                channels,
                channels.id.equalsExp(bindings.channelBindingId),
              ),
              innerJoin(
                gateways,
                gateways.id.equalsExp(channels.gatewayAccountId),
              ),
            ])..where(
              gateways.gatewayId.equals(gatewayId) &
                  outbox.state.equalsValue(HermesOutboxState.backoff) &
                  outbox.retryCount.equals(0) &
                  outbox.reasonCode.isInValues([
                    HermesOutboxReasonCode.networkUnavailable,
                    HermesOutboxReasonCode.timedOut,
                  ]),
            ))
            .get();
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return;
    }
    final now = _now();
    for (final row in rows) {
      final item = row.readTable(outbox);
      if (!_insideSafeWindow(item)) {
        await _markNeedsReview(item, now);
      } else if (_backoffRemaining(item, now) > Duration.zero) {
        // Only the connection delay is waived. Keeping the reason and
        // timestamps preserves retry-cycle and unknown-commit evidence.
        await (_db.update(outbox)..where((r) => r.id.equals(item.id))).write(
          HermesOutboxItemsCompanion(
            nextAttemptAt: Value(now),
            updatedAt: Value(now),
          ),
        );
        _rememberBackoff(item.id, now, now, immediate: true);
      }
    }
  });

  Future<void> recoverInterruptedOutbox() async {
    await _withOutboxCommit(() async {
      final now = _now();
      // This is the session startup barrier, before any receive can be live.
      // A new fence rejects callbacks left over from the interrupted owner.
      if (!_inboundRecoveryComplete) {
        final receipts =
            await (_db.select(_db.hermesMessageMedia)..where(
                  (r) =>
                      r.role.equalsValue(HermesMediaLinkRole.receipt) &
                      r.transferState.equalsValue(
                        HermesMediaTransferState.attempting,
                      ) &
                      r.localDisposition.isNull() &
                      r.relayDisposition.isNull() &
                      r.restoreQuarantined.equals(false),
                ))
                .get();
        for (final row in receipts) {
          await (_db.update(_db.hermesMessageMedia)..where(
                (r) =>
                    r.id.equals(row.id) &
                    r.transferFence.equals(row.transferFence),
              ))
              .write(
                HermesMessageMediaCompanion(
                  transferState: const Value(HermesMediaTransferState.backoff),
                  transferReasonCode: Value(
                    row.transferReasonCode == HermesMediaReasonCode.userDeclined
                        ? HermesMediaReasonCode.userDeclined
                        : HermesMediaReasonCode.interrupted,
                  ),
                  transferFence: Value(row.transferFence + 1),
                  inboundNextAttemptAt: Value(
                    now.add(const Duration(seconds: 5)),
                  ),
                  updatedAt: Value(now),
                ),
              );
        }
      }
      await _db.customUpdate(
        "UPDATE hermes_message_media SET cancel_state='outcomeUnknown',transfer_fence=transfer_fence+1,updated_at=? WHERE role='upload' AND cancel_state='attempting' AND restore_quarantined=0",
        variables: [Variable(now.millisecondsSinceEpoch ~/ 1000)],
        updates: {_db.hermesMessageMedia},
      );
      final rows = await _db.select(_db.hermesOutboxItems).get();
      await _db.customUpdate(
        "UPDATE hermes_message_media SET transfer_state='outcomeUnknown',transfer_fence=transfer_fence+1,updated_at=? WHERE role='upload' AND transfer_state='attempting' AND restore_quarantined=0",
        variables: [Variable(now.millisecondsSinceEpoch ~/ 1000)],
        updates: {_db.hermesMessageMedia},
      );
      for (final item in rows) {
        // Anchor every persisted attempted row at startup, including channel
        // followers that may not be eligible until after a wall correction.
        if (_wasAttempted(item)) _rememberPersistedAttempt(item, now);
        if (item.state != HermesOutboxState.attempting) continue;
        if (!_insideSafeWindow(item)) {
          await _markNeedsReview(item, now);
          continue;
        }
        await (_db.update(
          _db.hermesOutboxItems,
        )..where((table) => table.id.equals(item.id))).write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.backoff),
            attemptFence: Value(item.attemptFence + 1),
            nextAttemptAt: Value(now),
            reasonCode: const Value(HermesOutboxReasonCode.interruptedAttempt),
            updatedAt: Value(now),
          ),
        );
        _rememberBackoff(item.id, now, now, immediate: true);
      }
    });
    _inboundRecoveryComplete = true;
  }

  Future<void> retryMessage(int localMessageId) =>
      HermesOutboxActionDiagnostics(_db, historyDiagnostics).run(
        localMessageId,
        reason: 'other',
        action: (observe, settled) =>
            _retryMessage(localMessageId, observe, settled),
      );

  Future<void> _retryMessage(
    int localMessageId,
    void Function(HermesOutboxItem) observe,
    void Function(HermesOutboxState) settled,
  ) {
    return _withOutboxCommit(() async {
      final record = await outboxForLocalMessage(localMessageId);
      observe(record.item);
      _accountAuthority.requireFreshMessageAdmission();
      requireValidHermesOutboxAction(record);
      await requireQueueableOutboxAction(record);
      final item = record.item;
      if (item.state != HermesOutboxState.failed &&
          !(item.state == HermesOutboxState.backoff &&
              item.reasonCode == HermesOutboxReasonCode.mailboxFull) &&
          item.state != HermesOutboxState.cancelled &&
          (item.state != HermesOutboxState.needsReview ||
              item.reasonCode != HermesOutboxReasonCode.remoteRejected)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidOutboxAction,
        );
      }
      if (item.reasonCode == HermesOutboxReasonCode.replyTargetUnavailable) {
        throw const HermesMessengerException(
          HermesMessengerFailure.replyTargetUnavailable,
        );
      }
      final now = _now();
      if (!_insideSafeWindow(item)) {
        await _markNeedsReview(item, now);
        return;
      }
      await _mediaStore.requireRetryableMedia(record);
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(item.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.queued),
          attemptFence: Value(item.attemptFence + 1),
          nextAttemptAt: const Value(null),
          reasonCode: const Value(null),
          updatedAt: Value(now),
        ),
      );
      await (_db.update(_db.messages)
            ..where((table) => table.id.equals(localMessageId)))
          .write(const MessagesCompanion(status: Value(MessageStatus.sending)));
      settled(HermesOutboxState.queued);
    });
  }

  Future<void> cancelMessage(int localMessageId) =>
      HermesOutboxActionDiagnostics(_db, historyDiagnostics).run(
        localMessageId,
        reason: 'cancelled',
        action: (observe, settled) =>
            _cancelMessage(localMessageId, observe, settled),
      );

  Future<void> _cancelMessage(
    int localMessageId,
    void Function(HermesOutboxItem) observe,
    void Function(HermesOutboxState) settled,
  ) {
    return _db.transaction(() async {
      final record = await outboxForLocalMessage(localMessageId);
      final item = record.item;
      observe(item);
      // Local cancellation can settle a review row without a send identity.
      final cancelWithoutClientId =
          item.state == HermesOutboxState.needsReview &&
          record.binding.clientMessageId == null;
      requireValidHermesOutboxAction(
        record,
        requiresClientMessageId: !cancelWithoutClientId,
      );
      if (item.state == HermesOutboxState.cancelled) return;
      if (item.state == HermesOutboxState.failed) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidOutboxAction,
        );
      }
      await _mediaStore.cancelMediaForBinding(record.binding.id);
      await cancelHermesOutboxRow(
        _db,
        item,
        _now(),
        reason: switch (item) {
          _ when cancelWithoutClientId => HermesOutboxReasonCode.userCancelled,
          _ when _needsReviewDecision(item) =>
            HermesOutboxReasonCode.userStoppedRetrying,
          _ => null,
        },
      );
      await (_db.update(
        _db.messages,
      )..where((table) => table.id.equals(localMessageId))).write(
        const MessagesCompanion(status: Value(MessageStatus.cancelled)),
      );
      settled(HermesOutboxState.cancelled);
    });
  }

  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      HermesOutboxActionDiagnostics(_db, historyDiagnostics).run(
        localMessageId,
        reason: 'resent',
        action: (observe, settled) =>
            _sendMessageAgainAsNew(localMessageId, observe, settled),
      );

  Future<HermesQueuedText> _sendMessageAgainAsNew(
    int localMessageId,
    void Function(HermesOutboxItem) observe,
    void Function(HermesOutboxState) settled,
  ) {
    final transferOwner = HermesQueueTransferOwner.capture();
    return _db.transaction(() async {
      final record = await outboxForLocalMessage(localMessageId);
      observe(record.item);
      _accountAuthority.requireFreshMessageAdmission();
      requireValidHermesOutboxAction(record);
      await requireQueueableOutboxAction(record);
      final oldItem = record.item;
      final binding = record.binding;
      final message = record.message;
      transferOwner?.requireRoute(
        record.gateway.gatewayId,
        record.channel.channelId,
        record.gateway.localDeviceId,
        record.gateway.deviceGeneration,
      );
      final oldMedia = await _mediaStore.mediaForBinding(binding.id);
      if (oldItem.state != HermesOutboxState.needsReview &&
          !(oldMedia != null && oldItem.state == HermesOutboxState.cancelled)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidOutboxAction,
        );
      }
      final replyToRelayMessageId = record.richState?.replyToRelayMessageId;
      if (replyToRelayMessageId != null) {
        await _interactiveStore.resolveReplyTargetByRelayId(
          channelBindingId: binding.channelBindingId,
          conversationId: message.conversationId,
          relayMessageId: replyToRelayMessageId,
        );
      }
      final clientMessageId = _clientMessageIdGenerator();
      _validateId(clientMessageId);
      final now = _now();
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(oldItem.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.cancelled),
          attemptFence: Value(oldItem.attemptFence + 1),
          nextAttemptAt: const Value(null),
          reasonCode: const Value(HermesOutboxReasonCode.userStoppedRetrying),
          updatedAt: Value(now),
        ),
      );
      await (_db.update(
        _db.messages,
      )..where((table) => table.id.equals(localMessageId))).write(
        const MessagesCompanion(status: Value(MessageStatus.cancelled)),
      );
      final newLocalMessageId = await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: message.conversationId,
              content: message.content,
              role: MessageRole.user,
              status: MessageStatus.sending,
              createdAt: Value(now),
              syncId: const Value(null),
              pendingSync: const Value(false),
            ),
          );
      final newBindingId = await _db
          .into(_db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: binding.channelBindingId,
              localMessageId: newLocalMessageId,
              author: HermesMessageAuthor.user,
              direction: HermesMessageDirection.outbound,
              clientMessageId: Value(clientMessageId),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      if (replyToRelayMessageId != null) {
        await _db
            .into(_db.hermesMessageRichStates)
            .insert(
              HermesMessageRichStatesCompanion.insert(
                messageBindingId: Value(newBindingId),
                replyToRelayMessageId: Value(replyToRelayMessageId),
                updatedAt: Value(now),
              ),
            );
      }
      await _db
          .into(_db.hermesOutboxItems)
          .insert(
            HermesOutboxItemsCompanion.insert(
              messageBindingId: newBindingId,
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      if (oldMedia != null) {
        // An already cancelled send may still have an in-flight cancellation.
        if (oldItem.state == HermesOutboxState.needsReview) {
          await _mediaStore.cancelMediaForBinding(binding.id);
        }
        final asset = await _mediaStore.readMediaAsset(
          HermesMediaAssetVersion(oldMedia.assetId, oldMedia.assetGeneration),
        );
        if (asset == null || asset.state != HermesMediaAssetState.ready) {
          throw const HermesMediaUnavailableException();
        }
        await _db
            .into(_db.hermesMessageMedia)
            .insert(
              HermesMessageMediaCompanion.insert(
                role: HermesMediaLinkRole.upload,
                messageBindingId: Value(newBindingId),
                assetId: oldMedia.assetId,
                assetGeneration: oldMedia.assetGeneration,
                channelBindingId: binding.channelBindingId,
                direction: HermesMessageDirection.outbound,
                mediaActionId: Value(const Uuid().v4()),
                transferState: HermesMediaTransferState.pending,
                cancelState: HermesMediaCancelState.none,
                createdAt: now,
                updatedAt: now,
              ),
            );
      }
      await touchConversationForLocalQueue(message.conversationId, now);
      transferOwner?.requireRoute(
        record.gateway.gatewayId,
        record.channel.channelId,
        record.gateway.localDeviceId,
        record.gateway.deviceGeneration,
      );
      settled(HermesOutboxState.cancelled);
      return HermesQueuedText(
        localMessageId: newLocalMessageId,
        clientMessageId: clientMessageId,
      );
    });
  }

  /// Folds a local queue time into `conversation.updatedAt` max-wins, the
  /// rule remote events already follow.
  ///
  /// A device clock behind the relay's would otherwise move the row backwards
  /// past a remote message it already shows. `markConversationRead` clamps
  /// `lastReadAt` to `updatedAt`, so the next read would stop short of that
  /// message, and the transcript would keep calling it unread.
  Future<void> touchConversationForLocalQueue(
    int conversationId,
    DateTime now,
  ) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingle();
    final updatedAt = conversation.updatedAt.isAfter(now)
        ? conversation.updatedAt
        : now;
    await (_db.update(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).write(
      ConversationsCompanion(
        updatedAt: Value(updatedAt),
        pendingSync: const Value(false),
      ),
    );
  }

  Future<HermesOutboxActionRecord> outboxForLocalMessage(
    int localMessageId,
  ) async {
    final outbox = _db.hermesOutboxItems;
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final richStates = _db.hermesMessageRichStates;
    final row = await (_db.select(outbox).join(
      [
        innerJoin(bindings, bindings.id.equalsExp(outbox.messageBindingId)),
        innerJoin(messages, messages.id.equalsExp(bindings.localMessageId)),
        innerJoin(channels, channels.id.equalsExp(bindings.channelBindingId)),
        innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
        innerJoin(
          conversations,
          conversations.id.equalsExp(channels.conversationId),
        ),
        leftOuterJoin(
          richStates,
          richStates.messageBindingId.equalsExp(bindings.id),
        ),
      ],
    )..where(bindings.localMessageId.equals(localMessageId))).getSingleOrNull();
    if (row == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.outboxItemNotFound,
      );
    }
    return (
      item: row.readTable(outbox),
      binding: row.readTable(bindings),
      richState: row.readTableOrNull(richStates),
      message: row.readTable(messages),
      channel: row.readTable(channels),
      gateway: row.readTable(gateways),
      conversation: row.readTable(conversations),
    );
  }

  Future<void> requireQueueableOutboxAction(
    HermesOutboxActionRecord record,
  ) async {
    await _requireConversationSendAllowed(record.channel.conversationId);
    if (record.gateway.recoveryState != HermesRecoveryState.normal ||
        record.gateway.restoredAwaitingRecipient) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    if (record.gateway.availability == HermesGatewayAvailability.unavailable ||
        record.channel.availability == HermesChannelAvailability.archived ||
        record.channel.availability == HermesChannelAvailability.missing) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelUnavailable,
      );
    }
  }

  Future<void> _promoteExpiredConversationOutbox(int conversationId) {
    return _withOutboxCommit(() async {
      final outbox = _db.hermesOutboxItems;
      final bindings = _db.hermesMessageBindings;
      final channels = _db.hermesChannelBindings;
      final messages = _db.messages;
      final conversations = _db.conversations;
      final rows = await (_db.select(outbox).join([
        innerJoin(bindings, bindings.id.equalsExp(outbox.messageBindingId)),
        innerJoin(channels, channels.id.equalsExp(bindings.channelBindingId)),
        innerJoin(messages, messages.id.equalsExp(bindings.localMessageId)),
        innerJoin(
          conversations,
          conversations.id.equalsExp(channels.conversationId),
        ),
      ])..where(channels.conversationId.equals(conversationId))).get();
      final now = _now();
      final diagnostics = HermesOutboxDiagnosticSink(historyDiagnostics);
      for (final row in rows) {
        final item = row.readTable(outbox);
        if (await _settleUnsendableHermesOutbox(
          _db,
          diagnostics,
          item,
          row.readTable(channels),
          row.readTable(bindings),
          row.readTable(messages),
          row.readTable(conversations),
          now,
        )) {
          continue;
        }
        // A failed row has stopped and never holds the queue. Only the
        // person's Retry may turn an expired one into a review.
        if (item.state != HermesOutboxState.queued &&
            item.state != HermesOutboxState.backoff) {
          continue;
        }
        if (!_wasAttempted(item) || _insideSafeWindow(item)) {
          continue;
        }
        await _markNeedsReview(item, now);
      }
    });
  }

  Future<T> _withOutboxCommit<T>(Future<T> Function() action) =>
      withHermesOutboxCommit(_db, () => _db.transaction(action));

  Future<void> _markNeedsReview(HermesOutboxItem item, DateTime now) {
    final reason = _safeRetryRemaining(item) == null
        ? HermesOutboxReasonCode.clockInconsistent
        : HermesOutboxReasonCode.retryWindowExpired;
    HermesOutboxDiagnosticSink(historyDiagnostics).afterCommit(
      _db,
      LogEvents.syncHermesOutboxDegraded,
      fields: {
        'outboxId': LogValue.ref(LogRef.rowId(item.id)),
        'reason': LogValue.token(enumToken(reason.name)),
        'outcome': LogValue.token('needs_review'),
        'errorCode': LogValue.errorCode(
          reason == HermesOutboxReasonCode.clockInconsistent
              ? AppErrorCode.clockSkew
              : AppErrorCode.hermesRecoveryBlocked,
        ),
        'errorRuntimeType': LogValue.errorType(StateError(reason.name)),
        'clockWitness': LogValue.flag(_safeRetryRemaining(item) != null),
      },
    );
    return (_db.update(
      _db.hermesOutboxItems,
    )..where((table) => table.id.equals(item.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        attemptFence: Value(item.attemptFence + 1),
        nextAttemptAt: const Value(null),
        reasonCode: Value(reason),
        updatedAt: Value(now),
      ),
    );
  }

  DateTime? _earlier(DateTime? current, DateTime candidate) =>
      current == null || candidate.isBefore(current) ? candidate : current;

  Future<void> deferMailboxFullOutbox(String gatewayId, DateTime retryAt) {
    return _db.transaction(() async {
      final snapshot = await loadGatewayDeliverySnapshot(gatewayId);
      for (final pending
          in snapshot?.pendingItems ?? <HermesPendingOutboxItem>[]) {
        final record = await outboxForLocalMessage(pending.localMessageId);
        final item = record.item;
        // Preserve attempted/unknown work, explicit stops and existing floors.
        if (item.state != HermesOutboxState.queued ||
            record.message.isDeleted ||
            record.conversation.isDeleted) {
          continue;
        }
        final now = _now();
        await (_db.update(
          _db.hermesOutboxItems,
        )..where((table) => table.id.equals(item.id))).write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.backoff),
            reasonCode: const Value(HermesOutboxReasonCode.mailboxFull),
            nextAttemptAt: Value(retryAt),
            updatedAt: Value(now),
          ),
        );
        _rememberBackoff(item.id, retryAt, now);
      }
    });
  }
}
