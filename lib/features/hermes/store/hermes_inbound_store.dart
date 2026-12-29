// SPDX-License-Identifier: MIT
import 'hermes_outbox_action_diagnostics.dart';
import 'dart:async';
import 'dart:convert';
import 'package:drift/drift.dart';
import '../../../core/database/conversation_child_cleanup.dart';
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_messenger.dart';
import '../hermes_recovery.dart';
import 'hermes_store_context.dart';

import '../../chat/domain/conversation_read_boundary.dart';
import '../../chat/domain/conversation_unread.dart';
import '../../../core/database/conversation_read_cursor_store.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../hermes_conversation_repository.dart';
import '../hermes_missed_messages.dart';
import '../hermes_prompt.dart';
import 'src/hermes_inbound_store_hooks.dart';
import 'src/hermes_recovery_store.dart';
import 'src/hermes_rich_message_projection_store.dart'
    show validateHermesReactionSnapshot;

/// Zone key for the events one page skipped because the user deleted them.
final _tombstoneSkipPage = Object();

/// Inbound projection and receipt persistence on the repository's exact owner.
final class HermesInboundStore
    implements
        HermesCatchUpSink,
        HermesRecoveryRepository,
        HermesMissedMessagesRepository,
        ExactConversationReadRepository {
  HermesInboundStore(this._context, this._hooks);
  final HermesStoreContext _context;
  final HermesInboundStoreHooks _hooks;
  AppDatabase get _db => _context.db;
  DateTime Function() get _now => _context.now;
  Future<Conversation> Function(int, {bool allowDeleted})
  get _requireHermesConversation => _context.requireHermesConversation;
  void Function(String) get _validateId => _hooks.validateId;
  void Function(String) get _validateText => _hooks.validateText;
  Future<void> Function(HermesGatewayAccount, HermesConversationSnapshotEntry)
  get _applyConversationDescriptor => _hooks.applyConversationDescriptor;
  Future<void> Function(int, HermesRemoteEvent)
  get _applyHermesEventProjections => _hooks.applyHermesEventProjections;
  Future<int?> Function({required String gatewayId, required String channelId})
  get findConversationId => _hooks.findConversationId;
  Set<String> get _catchingUpGateways => _hooks.catchingUpGateways();
  StreamController<String> get _catchUpChanges => _hooks.catchUpChanges();
  late final _recovery = HermesRecoveryStore(
    _context,
    _hooks,
    applyRemoteEvent: applyRemoteEvent,
    validateRemoteEvent: validateRemoteEvent,
  );
  Future<HermesGatewayAccount> requireRecoveryFence(
    HermesRecoveryFence fence,
  ) => _recovery.requireRecoveryFence(fence);
  void requireRecoveryReady(HermesGatewayAccount gateway) =>
      _recovery.requireRecoveryReady(gateway);
  @override
  Stream<List<HermesMissedMessagesNotice>> watchMissedMessages(
    int conversationId,
  ) => _recovery.missedMessages.watchMissedMessages(conversationId);
  @override
  Future<void> markMissedMessagesShown(
    int conversationId,
    String noticeId, {
    int? expectedMessageCount,
  }) => _recovery.missedMessages.markMissedMessagesShown(
    conversationId,
    noticeId,
    expectedMessageCount: expectedMessageCount,
  );
  @override
  void setGatewayCatchingUp(String gatewayId, {required bool catchingUp}) {
    final changed = catchingUp
        ? _catchingUpGateways.add(gatewayId)
        : _catchingUpGateways.remove(gatewayId);
    if (changed && !_catchUpChanges.isClosed) _catchUpChanges.add(gatewayId);
  }

  @override
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(
    String gatewayId,
  ) => _recovery.loadGatewayRecovery(gatewayId);

  @override
  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(
    String gatewayId,
  ) => _recovery.watchGatewayRecovery(gatewayId);

  @override
  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  ) => _recovery.adoptRecipient(adoption);

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page, {
    HermesRemoteEventQuarantine? quarantine,
  }) {
    final receipt = quarantine ?? _remoteEventQuarantines[page.fence.gatewayId];
    return _countTombstoneSkips(
      () => withHermesOutboxCommit(
        _db,
        () => _recovery.persistNormalRealPage(
          page,
          quarantine: receipt == null
              ? null
              : (event, error) {
                  discardHermesOutboxObservation(_db, event);
                  _discardTombstoneSkip(event);
                  return receipt(event, error);
                },
        ),
      ),
    );
  }

  final _remoteEventQuarantines = <String, HermesRemoteEventQuarantine>{};

  /// Scope receipt authority to this gateway's serialized authenticated apply.
  /// Other gateways and legacy recovery calls retain their own failure policy.
  Future<T> withRemoteEventQuarantine<T>(
    String gatewayId,
    HermesRemoteEventQuarantine quarantine,
    Future<T> Function() apply,
  ) async {
    if (_remoteEventQuarantines.containsKey(gatewayId)) {
      throw StateError('hermes_event_apply_already_active');
    }
    _remoteEventQuarantines[gatewayId] = quarantine;
    try {
      return await apply();
    } finally {
      _remoteEventQuarantines.remove(gatewayId);
    }
  }

  @override
  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  }) => _countTombstoneSkips(
    () => withHermesOutboxCommit(
      _db,
      () => _recovery.projectIndependentChannelEvents(
        page,
        blockedChannels: blockedChannels,
      ),
    ),
  );

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  ) => _recovery.persistNormalGap(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  ) => _countTombstoneSkips(
    () => withHermesOutboxCommit(
      _db,
      () => _recovery.persistRepairRealPage(page),
    ),
  );

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  }) => _recovery.persistRepairGap(page, lastRealCursor: lastRealCursor);

  @override
  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  }) => _recovery.confirmExactAcknowledgement(
    fence,
    acknowledgedCursor: acknowledgedCursor,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  }) => _recovery.blockRecovery(fence, state: state);

  @override
  Future<void> quarantineRestoredCandidate() =>
      _recovery.quarantineRestoredCandidate();

  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) => _countTombstoneSkips(
    () => _applyRemoteEventBatch(
      gatewayId: gatewayId,
      nextCursor: nextCursor,
      events: events,
    ),
  );

  Future<void> _applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) {
    _validateId(gatewayId);
    if (nextCursor < 0) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
    var previousSequence = -1;
    for (final event in events) {
      if (event.media != null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      validateRemoteEvent(event);
      if (event.sequence <= previousSequence) {
        throw const HermesMessengerException(
          HermesMessengerFailure.unorderedBatch,
        );
      }
      previousSequence = event.sequence;
    }
    if (events.isNotEmpty && nextCursor != events.last.sequence) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }

    return withHermesOutboxCommit(
      _db,
      () => _db.transaction(() async {
        final gateway =
            await (_db.select(_db.hermesGatewayAccounts)
                  ..where((table) => table.gatewayId.equals(gatewayId)))
                .getSingleOrNull();
        if (gateway == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayNotFound,
          );
        }
        if (nextCursor < gateway.receiveCursor) {
          throw const HermesMessengerException(
            HermesMessengerFailure.invalidCursor,
          );
        }
        if (events.isEmpty && nextCursor != gateway.receiveCursor) {
          throw const HermesMessengerException(
            HermesMessengerFailure.invalidCursor,
          );
        }

        for (final event in events) {
          await applyRemoteEvent(
            gateway,
            event,
            historicalReplay: event.sequence <= gateway.receiveCursor,
          );
        }
        if (events.isNotEmpty) {
          final channels =
              await (_db.select(_db.hermesChannelBindings)..where(
                    (c) =>
                        c.gatewayAccountId.equals(gateway.id) &
                        c.channelId.isIn(
                          events.map((e) => e.channelId).toSet(),
                        ),
                  ))
                  .get();
          for (final channel in channels) {
            await ConversationPreferencesStore(
              _db,
            ).apply(channel.conversationId);
          }
        }
        if (nextCursor > gateway.receiveCursor) {
          await (_db.update(
            _db.hermesGatewayAccounts,
          )..where((table) => table.id.equals(gateway.id))).write(
            HermesGatewayAccountsCompanion(
              receiveCursor: Value(nextCursor),
              updatedAt: Value(_now()),
            ),
          );
        }
      }),
    );
  }

  Future<void> applyRemoteEvent(
    HermesGatewayAccount gateway,
    HermesRemoteEvent event, {
    bool historicalReplay = false,
  }) async {
    final descriptor = event.conversation;
    if (descriptor != null) {
      if (descriptor.address.remoteConversationId != event.channelId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
          check: HermesRemoteEventCheck.channel,
        );
      }
      await _applyConversationDescriptor(gateway, descriptor);
    }
    final channel =
        await (_db.select(_db.hermesChannelBindings)
              ..where((table) => table.gatewayAccountId.equals(gateway.id))
              ..where((table) => table.channelId.equals(event.channelId)))
            .getSingleOrNull();
    if (channel == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    if (!historicalReplay && event.sequence <= channel.lastAppliedSequence) {
      return;
    }
    final conversation = await _requireHermesConversation(
      channel.conversationId,
      allowDeleted: true,
    );
    if (conversation.isDeleted) {
      await _advanceChannelSequence(channel, event.sequence);
      return;
    }

    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final eventMatch =
        await (_db.select(bindings).join([
              innerJoin(
                channels,
                channels.id.equalsExp(bindings.channelBindingId),
              ),
            ])..where(
              channels.gatewayAccountId.equals(gateway.id) &
                  bindings.eventId.equals(event.eventId),
            ))
            .getSingleOrNull();
    final eventBinding = eventMatch?.readTable(bindings);
    if (eventBinding != null) {
      if (eventBinding.channelBindingId != channel.id) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
          check: HermesRemoteEventCheck.channel,
        );
      }
      final enriched = await _validateExistingEvent(
        channel,
        event,
        eventBinding,
        requireSameText: true,
        requireSameEventIdentity: true,
        allowLimitedCopyReconciliation: historicalReplay,
      );
      if (enriched) {
        await _replaceLimitedCopy(eventBinding.localMessageId, event.text);
      }
      final fillCreatedAt =
          event.kind == HermesRemoteEventKind.message &&
          eventBinding.relayCreatedAtMs == null;
      final desktopSequence = _desktopSequenceForWrite(eventBinding, event);
      if (fillCreatedAt || desktopSequence.present) {
        await (_db.update(
          _db.hermesMessageBindings,
        )..where((table) => table.id.equals(eventBinding.id))).write(
          HermesMessageBindingsCompanion(
            relayCreatedAtMs: fillCreatedAt
                ? Value(event.createdAt.millisecondsSinceEpoch)
                : const Value.absent(),
            desktopNotificationSequence: desktopSequence,
            updatedAt: Value(_now()),
          ),
        );
      }
      await _applyHermesEventProjections(eventBinding.id, event);
      await _advanceChannelSequence(channel, event.sequence);
      return;
    }

    final relayBinding =
        await (_db.select(_db.hermesMessageBindings)
              ..where((table) => table.channelBindingId.equals(channel.id))
              ..where(
                (table) => table.relayMessageId.equals(event.relayMessageId),
              ))
            .getSingleOrNull();
    final clientBinding = event.clientMessageId == null
        ? null
        : await (_db.select(_db.hermesMessageBindings)
                ..where((table) => table.channelBindingId.equals(channel.id))
                ..where(
                  (table) =>
                      table.clientMessageId.equals(event.clientMessageId!),
                ))
              .getSingleOrNull();
    if (relayBinding != null &&
        clientBinding != null &&
        relayBinding.id != clientBinding.id) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: HermesRemoteEventCheck.eventIdentity,
      );
    }
    final existing = relayBinding ?? clientBinding;
    final existingSequence = existing?.sequence;
    if (historicalReplay &&
        existing != null &&
        existingSequence != null &&
        event.sequence <= existingSequence) {
      final sameSequence = event.sequence == existingSequence;
      final enriched = await _validateExistingEvent(
        channel,
        event,
        existing,
        requireSameText: sameSequence,
        requireSameEventIdentity: sameSequence,
        allowLimitedCopyReconciliation: sameSequence,
      );
      if (sameSequence) {
        if (enriched) {
          await _replaceLimitedCopy(existing.localMessageId, event.text);
        }
        await _applyHermesEventProjections(existing.id, event);
      }
      await _advanceChannelSequence(channel, event.sequence);
      return;
    }
    if (existing == null && await _skipLocallyDeleted(channel, event)) return;

    switch (event.kind) {
      case HermesRemoteEventKind.message:
        await _applyRemoteMessage(channel, event, existing);
        break;
      case HermesRemoteEventKind.edit:
        if (existing == null) {
          // Later-registered devices intentionally have no pre-registration
          // backlog. Relay edits carry the complete current content, so the
          // edit is a valid first local snapshot rather than a cursor wedge.
          await _applyRemoteMessage(channel, event, null);
          break;
        }
        await _applyRemoteEdit(channel, event, existing);
        break;
    }
    await _advanceChannelSequence(channel, event.sequence);
  }

  /// Keeps a user-deleted message gone: a replay, a later edit or the echo of
  /// a deleted send matches its tombstone and only advances the channel.
  Future<bool> _skipLocallyDeleted(
    HermesChannelBinding channel,
    HermesRemoteEvent event,
  ) async {
    final tombstone = await _db.findHermesMessageTombstone(
      channelBindingId: channel.id,
      relayMessageId: event.relayMessageId,
      clientMessageId: event.clientMessageId,
    );
    if (tombstone == null) return false;
    if (tombstone.relayMessageId == null) {
      // A send deleted before its accept echo knew only our client id. Later
      // edits carry just the relay id, so learn it now. IGNORE keeps a unique
      // clash from refusing this event; the client id still matches.
      await _db.customUpdate(
        'UPDATE OR IGNORE hermes_message_tombstones SET relay_message_id = ? '
        'WHERE id = ? AND relay_message_id IS NULL',
        variables: [
          Variable.withString(event.relayMessageId),
          Variable.withInt(tombstone.id),
        ],
        updates: {_db.hermesMessageTombstones},
      );
    }
    final page = Zone.current[_tombstoneSkipPage] as Set<HermesRemoteEvent>?;
    if (page != null) {
      page.add(event);
    } else {
      _reportTombstoneSkips(1, remoteEvent: event);
    }
    await _advanceChannelSequence(channel, event.sequence);
    return true;
  }

  /// Runs one page write and reports its tombstone skips as one count.
  ///
  /// The report follows the page's own commit: it is published at once, or
  /// joins an enclosing commit scope. A failed page reports nothing, and a
  /// quarantined event is dropped from the count with its rolled-back savepoint.
  Future<T> _countTombstoneSkips<T>(Future<T> Function() write) async {
    final skipped = Set<HermesRemoteEvent>.identity();
    final result = await runZoned(
      write,
      zoneValues: {_tombstoneSkipPage: skipped},
    );
    if (skipped.isNotEmpty) _reportTombstoneSkips(skipped.length);
    return result;
  }

  void _discardTombstoneSkip(HermesRemoteEvent event) =>
      (Zone.current[_tombstoneSkipPage] as Set<HermesRemoteEvent>?)?.remove(
        event,
      );

  void _reportTombstoneSkips(int count, {HermesRemoteEvent? remoteEvent}) =>
      HermesOutboxDiagnosticSink(_hooks.historyDiagnostics?.call()).afterCommit(
        _db,
        LogEvents.apiHermesPathObserved,
        remoteEvent: remoteEvent,
        fields: {
          'stage': LogValue.token('local_delete_tombstone'),
          'operation': LogValue.token('skipped'),
          'count': LogValue.count(count),
        },
      );

  Value<String?> _recoveryMetadata(HermesRemoteEvent event) => event.interrupted
      ? const Value('{"hermesInterrupted":true}')
      : event.unfinished != null
      ? Value(jsonEncode({'hermesUnfinished': event.unfinished}))
      : event.direction == HermesMessageDirection.outbound &&
            event.kind == HermesRemoteEventKind.edit
      ? const Value(null)
      : const Value.absent();

  Value<int?> _desktopSequenceForWrite(
    HermesMessageBinding? binding,
    HermesRemoteEvent event,
  ) {
    if (binding?.desktopNotificationSequence != null) {
      return const Value.absent();
    }
    return switch (event.notificationContinuation) {
      true => const Value(0),
      false => Value(binding?.sequence ?? event.sequence),
      null => const Value.absent(),
    };
  }

  Future<void> _applyRemoteMessage(
    HermesChannelBinding channel,
    HermesRemoteEvent event,
    HermesMessageBinding? existing,
  ) async {
    final now = _now();
    if (existing != null) {
      await _validateExistingEvent(
        channel,
        event,
        existing,
        requireSameText: true,
        requireSameEventIdentity: true,
      );
      await (_db.update(
        _db.messages,
      )..where((table) => table.id.equals(existing.localMessageId))).write(
        MessagesCompanion(
          requestMetadata: _recoveryMetadata(event),
          status: Value(
            event.interrupted ? MessageStatus.interrupted : MessageStatus.sent,
          ),
          pendingSync: const Value(false),
        ),
      );
      await (_db.update(
        _db.hermesMessageBindings,
      )..where((table) => table.id.equals(existing.id))).write(
        HermesMessageBindingsCompanion(
          clientMessageId: Value(
            existing.clientMessageId ?? event.clientMessageId,
          ),
          relayMessageId: Value(event.relayMessageId),
          eventId: Value(event.eventId),
          sequence: Value(event.sequence),
          relayCreatedAtMs: Value(
            existing.relayCreatedAtMs ?? event.createdAt.millisecondsSinceEpoch,
          ),
          desktopNotificationSequence: _desktopSequenceForWrite(
            existing,
            event,
          ),
          updatedAt: Value(now),
        ),
      );
      await _applyHermesEventProjections(existing.id, event);
      await _removeAcceptedOutbox(existing.id, event);
      return;
    }

    final localMessageId = await _db
        .into(_db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: channel.conversationId,
            content: event.text,
            hermesTextVisible: Value(
              ConversationUnread.hermesHasVisibleContent(event.text),
            ),
            role: _messageRole(event.author),
            requestMetadata: _recoveryMetadata(event),
            status: event.interrupted
                ? MessageStatus.interrupted
                : MessageStatus.sent,
            createdAt: Value(event.createdAt),
            syncId: const Value(null),
            pendingSync: const Value(false),
          ),
        );
    final messageBindingId = await _db
        .into(_db.hermesMessageBindings)
        .insert(
          HermesMessageBindingsCompanion.insert(
            channelBindingId: channel.id,
            localMessageId: localMessageId,
            author: event.author,
            direction: event.direction,
            clientMessageId: Value(event.clientMessageId),
            relayMessageId: Value(event.relayMessageId),
            eventId: Value(event.eventId),
            sequence: Value(event.sequence),
            relayCreatedAtMs: Value(event.createdAt.millisecondsSinceEpoch),
            desktopNotificationSequence: _desktopSequenceForWrite(null, event),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    await _applyHermesEventProjections(messageBindingId, event);
    await _touchConversation(channel.conversationId, event.createdAt);
  }

  Future<void> _applyRemoteEdit(
    HermesChannelBinding channel,
    HermesRemoteEvent event,
    HermesMessageBinding binding,
  ) async {
    final now = _now();
    await _validateExistingEvent(
      channel,
      event,
      binding,
      requireSameText: false,
      requireSameEventIdentity: false,
    );
    await (_db.update(
      _db.messages,
    )..where((table) => table.id.equals(binding.localMessageId))).write(
      MessagesCompanion(
        content: Value(event.text),
        hermesTextVisible: Value(
          ConversationUnread.hermesHasVisibleContent(event.text),
        ),
        requestMetadata: _recoveryMetadata(event),
        status: Value(
          event.interrupted ? MessageStatus.interrupted : MessageStatus.sent,
        ),
        pendingSync: const Value(false),
      ),
    );
    await (_db.update(
      _db.hermesMessageBindings,
    )..where((table) => table.id.equals(binding.id))).write(
      HermesMessageBindingsCompanion(
        clientMessageId: Value(
          binding.clientMessageId ?? event.clientMessageId,
        ),
        relayMessageId: Value(event.relayMessageId),
        eventId: Value(event.eventId),
        sequence: Value(event.sequence),
        desktopNotificationSequence: _desktopSequenceForWrite(binding, event),
        updatedAt: Value(now),
      ),
    );
    await _applyHermesEventProjections(binding.id, event);
    if (event.interrupted &&
        event.direction == HermesMessageDirection.outbound) {
      // Stock confirmed this admitted turn is terminal. An edit can be the
      // first echo seen after reconnect; retire its local send work as well.
      await _removeAcceptedOutbox(binding.id, event);
    }
    if (!event.interrupted && event.unfinished == null) {
      await _touchConversation(channel.conversationId, event.createdAt);
    }
  }

  Future<void> _removeAcceptedOutbox(
    int bindingId,
    HermesRemoteEvent event,
  ) async {
    final remove = _db.delete(_db.hermesOutboxItems)
      ..where((table) => table.messageBindingId.equals(bindingId));
    final emit = _hooks.historyDiagnostics?.call();
    if (emit == null) {
      await remove.go();
      return;
    }
    final removed = await remove.goAndReturn();
    final diagnostics = HermesOutboxActionDiagnostics(_db, emit);
    for (final row in removed) {
      diagnostics.accepted(row, remoteEvent: event);
    }
  }

  Future<bool> _validateExistingEvent(
    HermesChannelBinding channel,
    HermesRemoteEvent event,
    HermesMessageBinding binding, {
    required bool requireSameText,
    required bool requireSameEventIdentity,
    bool allowLimitedCopyReconciliation = false,
  }) async {
    final check = switch (binding) {
      _ when binding.channelBindingId != channel.id =>
        HermesRemoteEventCheck.channel,
      _ when binding.author != event.author => HermesRemoteEventCheck.author,
      _ when binding.direction != event.direction =>
        HermesRemoteEventCheck.direction,
      _
          when binding.relayMessageId != null &&
              binding.relayMessageId != event.relayMessageId =>
        HermesRemoteEventCheck.relayId,
      _
          when binding.clientMessageId != null &&
              event.clientMessageId != null &&
              binding.clientMessageId != event.clientMessageId =>
        HermesRemoteEventCheck.clientId,
      _
          when requireSameEventIdentity &&
              ((binding.eventId != null && binding.eventId != event.eventId) ||
                  (binding.sequence != null &&
                      binding.sequence != event.sequence)) =>
        HermesRemoteEventCheck.eventIdentity,
      _ => null,
    };
    if (check != null) {
      throw HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: check,
      );
    }

    final message =
        await (_db.select(_db.messages)
              ..where((table) => table.id.equals(binding.localMessageId)))
            .getSingleOrNull();
    final localCheck = message == null
        ? HermesRemoteEventCheck.eventIdentity
        : message.conversationId != channel.conversationId
        ? HermesRemoteEventCheck.channel
        : message.role != _messageRole(binding.author)
        ? HermesRemoteEventCheck.author
        : null;
    if (localCheck != null) {
      throw HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: localCheck,
      );
    }
    if (!requireSameText || message!.content == event.text) return false;
    final mayEnrich =
        allowLimitedCopyReconciliation &&
        event.direction == HermesMessageDirection.inbound &&
        event.text.runes.length > hermesMaximumTextCharacters &&
        message.content == hermesLimitedTextProjection(event.text);
    if (mayEnrich) return true;
    final exactLimitedReplay =
        allowLimitedCopyReconciliation &&
        event.direction == HermesMessageDirection.inbound &&
        message.content.runes.length > hermesMaximumTextCharacters &&
        event.text == hermesLimitedTextProjection(message.content);
    if (exactLimitedReplay) return false;
    throw const HermesMessengerException(
      HermesMessengerFailure.inconsistentRemoteEvent,
      check: HermesRemoteEventCheck.eventIdentity,
    );
  }

  Future<void> _replaceLimitedCopy(int localMessageId, String text) async {
    await (_db.update(
      _db.messages,
    )..where((table) => table.id.equals(localMessageId))).write(
      MessagesCompanion(
        content: Value(text),
        hermesTextVisible: Value(
          ConversationUnread.hermesHasVisibleContent(text),
        ),
      ),
    );
  }

  Future<void> _advanceChannelSequence(
    HermesChannelBinding channel,
    int sequence,
  ) async {
    if (sequence <= channel.lastAppliedSequence) return;
    await (_db.update(
      _db.hermesChannelBindings,
    )..where((table) => table.id.equals(channel.id))).write(
      HermesChannelBindingsCompanion(
        lastAppliedSequence: Value(sequence),
        updatedAt: Value(_now()),
      ),
    );
  }

  Future<void> _touchConversation(
    int conversationId,
    DateTime eventCreatedAt,
  ) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.conversationNotFound,
      );
    }
    final updatedAt = conversation.updatedAt.isAfter(eventCreatedAt)
        ? conversation.updatedAt
        : eventCreatedAt;
    await (_db.update(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).write(
      ConversationsCompanion(
        updatedAt: Value(updatedAt),
        pendingSync: const Value(false),
      ),
    );
  }

  MessageRole _messageRole(HermesMessageAuthor author) => switch (author) {
    HermesMessageAuthor.user => MessageRole.user,
    HermesMessageAuthor.assistant => MessageRole.assistant,
  };

  void validateRemoteEvent(HermesRemoteEvent event) {
    _validateId(event.channelId);
    _validateId(event.eventId);
    _validateId(event.relayMessageId);
    if (event.clientMessageId != null) {
      _validateId(event.clientMessageId!);
    }
    if (event.media != null) {
      event.media!.validate();
      if (event.prompt != null ||
          event.text.length > hermesMaximumTextCharacters ||
          utf8.decode(utf8.encode(event.text)) != event.text) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
          check: HermesRemoteEventCheck.eventIdentity,
        );
      }
    } else if (event.direction == HermesMessageDirection.inbound) {
      if (!isHermesBoundedReceivedText(event.text)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidText,
        );
      }
    } else {
      _validateText(event.text);
    }
    if (event.sequence <= 0) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
    if (event.interrupted && event.kind != HermesRemoteEventKind.edit) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: HermesRemoteEventCheck.eventIdentity,
      );
    }
    final metadata = event.metadata;
    final prompt = event.prompt;
    if (metadata != null && prompt != null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: HermesRemoteEventCheck.eventIdentity,
      );
    }
    if (prompt != null) {
      if (event.direction != HermesMessageDirection.inbound ||
          prompt.body.isEmpty ||
          prompt.body.runes.length > hermesMaximumPromptBodyCharacters ||
          !isHermesPromptId(prompt.promptId) ||
          !isValidHermesPromptOptions(
            prompt.kind,
            prompt.options,
            multiSelect: prompt.multiSelect,
          ) ||
          (prompt.selectedOptionId != null &&
              !prompt.options.any(
                (option) => option.id == prompt.selectedOptionId,
              ))) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
          check: HermesRemoteEventCheck.eventIdentity,
        );
      }
      return;
    }
    if (metadata == null) return;
    if ((metadata.version != 1 && metadata.version != 2) ||
        (metadata.version == 1 &&
            (metadata.textFormat != HermesTextFormat.plain ||
                metadata.replyToRelayMessageId.isPresent ||
                metadata.reactions.isPresent))) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
        check: HermesRemoteEventCheck.eventIdentity,
      );
    }
    final reply = metadata.replyToRelayMessageId;
    if (reply.isPresent && reply.value != null) {
      _validateId(reply.value!);
    }
    final reactions = metadata.reactions;
    if (reactions.isPresent) {
      validateHermesReactionSnapshot(reactions.value ?? const []);
    }
  }

  @override
  Future<void> markReadExact(
    int conversationId,
    ConversationReadBoundary boundary,
    DateTime legacyReadThrough,
  ) => _db.transaction(() async {
    final conversation = await _requireHermesConversation(conversationId);
    await ConversationReadCursorStore(
      _db,
    ).advance(conversationId, legacyReadThrough, boundary: boundary);
    if (conversation.lastReadAt == null ||
        legacyReadThrough.isAfter(conversation.lastReadAt!)) {
      await (_db.update(_db.conversations)
            ..where((r) => r.id.equals(conversationId)))
          .write(ConversationsCompanion(lastReadAt: Value(legacyReadThrough)));
    }
  });

  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) {
    return _db.transaction(() async {
      final conversation = await _requireHermesConversation(conversationId);
      final readAt = readThrough.isAfter(conversation.updatedAt)
          ? conversation.updatedAt
          : readThrough;
      await ConversationReadCursorStore(_db).advance(conversationId, readAt);
      final previousReadAt = conversation.lastReadAt;
      if (previousReadAt != null && !readAt.isAfter(previousReadAt)) return;
      await (_db.update(_db.conversations)
            ..where((table) => table.id.equals(conversationId)))
          .write(ConversationsCompanion(lastReadAt: Value(readAt)));
    });
  }

  Future<HermesNotificationMessage?> findNotificationMessage({
    required String gatewayId,
    required String channelId,
    required String eventId,
    ({int bindingId, int sequence})? desktopDelivery,
  }) async {
    _validateId(eventId);
    final conversationId = await findConversationId(
      gatewayId: gatewayId,
      channelId: channelId,
    );
    if (conversationId == null) return null;
    final channels = _db.hermesChannelBindings;
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final conversations = _db.conversations;
    final rich = _db.hermesMessageRichStates;
    final prompts = _db.hermesMessagePromptStates;
    // A queued desktop head can gain a new event ID before its preview is
    // read. Only its exact binding and saved delivery position can match it.
    final eventMatch = bindings.eventId.equals(eventId);
    final bindingMatch = desktopDelivery == null
        ? eventMatch
        : bindings.id.equals(desktopDelivery.bindingId) &
              (eventMatch |
                  bindings.desktopNotificationSequence.equals(
                    desktopDelivery.sequence,
                  ));
    final row =
        await (_db.select(channels).join([
              innerJoin(
                bindings,
                bindings.channelBindingId.equalsExp(channels.id),
              ),
              innerJoin(
                messages,
                messages.id.equalsExp(bindings.localMessageId),
              ),
              innerJoin(
                conversations,
                conversations.id.equalsExp(channels.conversationId),
              ),
              leftOuterJoin(rich, rich.messageBindingId.equalsExp(bindings.id)),
              leftOuterJoin(
                prompts,
                prompts.messageBindingId.equalsExp(bindings.id),
              ),
            ])..where(
              channels.conversationId.equals(conversationId) &
                  bindingMatch &
                  messages.isDeleted.equals(false) &
                  conversations.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    final binding = row.readTable(bindings);
    final links = _db.hermesMessageMedia;
    final assets = _db.hermesMediaAssets;
    final media =
        await (_db.select(links).join([
                innerJoin(
                  assets,
                  assets.assetId.equalsExp(links.assetId) &
                      assets.generation.equalsExp(links.assetGeneration),
                ),
              ])
              ..where(
                links.channelBindingId.equals(binding.channelBindingId) &
                    links.role.equalsValue(HermesMediaLinkRole.receipt) &
                    links.eventId.equals(eventId),
              )
              ..limit(1))
            .getSingleOrNull();
    return HermesNotificationMessage(
      conversationId: conversationId,
      localMessageId: row.readTable(messages).id,
      title: row.readTable(conversations).title,
      text: row.readTable(messages).content,
      inboundAssistant:
          binding.direction == HermesMessageDirection.inbound &&
          binding.author == HermesMessageAuthor.assistant,
      markdown:
          row.readTableOrNull(rich)?.textFormat == HermesTextFormat.markdown,
      promptBody: row.readTableOrNull(prompts)?.body,
      mediaKind: media?.readTable(assets).kind.name,
    );
  }

  /// Mailbox cursors identify envelopes, not application event sequences.
  /// Until that association is durable, notification routing uses local activity.
  Future<int?> findLatestE2eConversationId(String gatewayId) async {
    _validateId(gatewayId);
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final row =
        await (_db.select(channels).join([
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
                gateways.gatewayId.equals(gatewayId) &
                    conversations.kind.equalsValue(
                      ConversationKind.hermesRelay,
                    ) &
                    conversations.isDeleted.equals(false),
              )
              ..orderBy([
                OrderingTerm.desc(conversations.updatedAt),
                OrderingTerm.desc(conversations.id),
              ])
              ..limit(1))
            .getSingleOrNull();
    return row?.readTable(channels).conversationId;
  }
}
