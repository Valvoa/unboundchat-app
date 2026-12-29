// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:drift/drift.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../hermes_messenger.dart';
import '../../hermes_recovery.dart';
import '../hermes_store_context.dart';

import '../hermes_media_store.dart';
import 'hermes_inbound_store_hooks.dart';
import 'hermes_missed_messages_store.dart';

/// Epoch-fenced recovery; all event application uses the inbound store callback.
final class HermesRecoveryStore {
  HermesRecoveryStore(
    this._context,
    this._hooks, {
    required Future<void> Function(
      HermesGatewayAccount,
      HermesRemoteEvent, {
      bool historicalReplay,
    })
    applyRemoteEvent,
    required void Function(HermesRemoteEvent) validateRemoteEvent,
  }) : _applyRemoteEvent = applyRemoteEvent,
       _validateRemoteEvent = validateRemoteEvent;
  final HermesStoreContext _context;
  final HermesInboundStoreHooks _hooks;
  final Future<void> Function(
    HermesGatewayAccount,
    HermesRemoteEvent, {
    bool historicalReplay,
  })
  _applyRemoteEvent;
  final void Function(HermesRemoteEvent) _validateRemoteEvent;
  AppDatabase get _db => _context.db;
  DateTime Function() get _now => _context.now;
  void Function(String) get _validateId => _hooks.validateId;
  void Function(String) get _validateCanonicalUuid =>
      _hooks.validateCanonicalUuid;
  void Function(int, {bool positive}) get _validateRecoveryCursor =>
      _hooks.validateRecoveryCursor;
  HermesMediaStore get _mediaStore => _hooks.mediaStore();
  late final missedMessages = HermesMissedMessagesStore(_context);
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(String gatewayId) {
    _validateId(gatewayId);
    return _loadGatewayRecovery(gatewayId);
  }

  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(
    String gatewayId,
  ) {
    _validateId(gatewayId);
    final gateways = _db.hermesGatewayAccounts;
    final gaps = _db.hermesHistoryGaps;
    final gapRows = _db.selectOnly(gaps)
      ..addColumns([gaps.id])
      ..where(gaps.gatewayAccountId.equalsExp(gateways.id));
    final query = _db.select(gateways).addColumns([existsQuery(gapRows)])
      ..where(gateways.gatewayId.equals(gatewayId));
    return query.watchSingleOrNull().asyncMap(
      (_) => _loadGatewayRecovery(gatewayId),
    );
  }

  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  ) {
    _validateId(adoption.gatewayId);
    _validateCanonicalUuid(adoption.registeredRecipientId);
    final registeredGeneration = adoption.registeredDeviceGeneration;
    switch (adoption.protocol) {
      case HermesRecipientProtocol.legacyV1:
        if (registeredGeneration != null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
        break;
      case HermesRecipientProtocol.version2:
        if (registeredGeneration == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
        _validateCanonicalUuid(registeredGeneration);
        break;
    }
    final expected = adoption.expectedStoredEpoch;
    if (expected != null) {
      _validateCanonicalUuid(expected.recipientId);
      final expectedGeneration = expected.deviceGeneration;
      if (expectedGeneration != null) {
        _validateCanonicalUuid(expectedGeneration);
      }
    }

    return _db.transaction(() async {
      final current =
          await (_db.select(_db.hermesGatewayAccounts)
                ..where((table) => table.gatewayId.equals(adoption.gatewayId)))
              .getSingleOrNull();
      if (expected == null) {
        if (current != null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
        final now = _now();
        await _db
            .into(_db.hermesGatewayAccounts)
            .insert(
              HermesGatewayAccountsCompanion.insert(
                gatewayId: adoption.gatewayId,
                localDeviceId: adoption.registeredRecipientId,
                deviceGeneration: Value(registeredGeneration),
                createdAt: Value(now),
                updatedAt: Value(now),
              ),
            );
        return (await _loadGatewayRecovery(adoption.gatewayId))!;
      }
      if (current == null ||
          current.localDeviceId != expected.recipientId ||
          current.deviceGeneration != expected.deviceGeneration) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }

      final sameRecipient =
          current.localDeviceId == adoption.registeredRecipientId;
      final now = _now();
      switch (adoption.protocol) {
        case HermesRecipientProtocol.legacyV1:
          final savedGapQuery = _db.select(_db.hermesHistoryGaps)
            ..where((table) => table.gatewayAccountId.equals(current.id))
            ..limit(1);
          final hasSavedGap = await savedGapQuery.getSingleOrNull() != null;
          if (current.deviceGeneration != null ||
              current.pendingAckCursor != null ||
              current.recoveryState != HermesRecoveryState.normal ||
              hasSavedGap ||
              (sameRecipient && current.restoredAwaitingRecipient)) {
            throw const HermesMessengerException(
              HermesMessengerFailure.recoveryBlocked,
            );
          }
          if (!sameRecipient) {
            await _writeAdoptedEpoch(
              current,
              recipientId: adoption.registeredRecipientId,
              deviceGeneration: null,
              resetReceipts: true,
              clearRecoveryBlock: false,
              now: now,
            );
          }
          break;
        case HermesRecipientProtocol.version2:
          if (current.deviceGeneration == null) {
            if (current.recoveryState != HermesRecoveryState.normal) {
              throw const HermesMessengerException(
                HermesMessengerFailure.recoveryBlocked,
              );
            }
            await _writeAdoptedEpoch(
              current,
              recipientId: adoption.registeredRecipientId,
              deviceGeneration: registeredGeneration,
              resetReceipts: true,
              clearRecoveryBlock: true,
              now: now,
            );
          } else if (current.deviceGeneration == registeredGeneration) {
            if (!sameRecipient) {
              throw const HermesMessengerException(
                HermesMessengerFailure.gatewayEpochMismatch,
              );
            }
            if (current.restoredAwaitingRecipient) {
              await (_db.update(
                _db.hermesGatewayAccounts,
              )..where((table) => table.id.equals(current.id))).write(
                HermesGatewayAccountsCompanion(
                  restoredAwaitingRecipient: const Value(false),
                  updatedAt: Value(now),
                ),
              );
            }
          } else {
            await _writeAdoptedEpoch(
              current,
              recipientId: adoption.registeredRecipientId,
              deviceGeneration: registeredGeneration,
              resetReceipts: true,
              clearRecoveryBlock: true,
              now: now,
            );
          }
          break;
      }
      return (await _loadGatewayRecovery(adoption.gatewayId))!;
    });
  }

  Future<void> _writeAdoptedEpoch(
    HermesGatewayAccount current, {
    required String recipientId,
    required String? deviceGeneration,
    required bool resetReceipts,
    required bool clearRecoveryBlock,
    required DateTime now,
  }) {
    return (_db.update(
      _db.hermesGatewayAccounts,
    )..where((table) => table.id.equals(current.id))).write(
      HermesGatewayAccountsCompanion(
        localDeviceId: Value(recipientId),
        deviceGeneration: Value(deviceGeneration),
        receiveCursor: resetReceipts ? const Value(0) : const Value.absent(),
        acknowledgedCursor: resetReceipts
            ? const Value(0)
            : const Value.absent(),
        pendingAckCursor: resetReceipts
            ? const Value(null)
            : const Value.absent(),
        recoveryState: clearRecoveryBlock
            ? const Value(HermesRecoveryState.normal)
            : const Value.absent(),
        restoredAwaitingRecipient: const Value(false),
        updatedAt: Value(now),
      ),
    );
  }

  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page, {
    HermesRemoteEventQuarantine? quarantine,
  }) {
    _validateRealPage(page, validateEvents: quarantine == null);
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(page.fence);
      requireRecoveryReady(gateway);
      if (page.requestedAfterCursor != gateway.receiveCursor) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      await _requireRealPageOutsideCurrentGaps(gateway, page);
      final complete = await _applyRecoveryRemoteEventBatch(
        gateway,
        page.events,
        quarantine: quarantine,
      );
      if (!complete) {
        // Required media cannot be ACKed without its exact durable disposition.
        // A consistency refusal must never masquerade as a user decline.
        return blockRecovery(
          page.fence,
          state: HermesRecoveryState.missingAckProof,
        );
      }
      final oldPending = gateway.pendingAckCursor;
      final pending = oldPending == null || page.nextCursor > oldPending
          ? page.nextCursor
          : oldPending;
      await _writeRecoveryReceipts(
        gateway,
        receiveCursor: page.nextCursor,
        pendingAckCursor: pending,
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  }) {
    _validateRealPage(page);
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(page.fence);
      requireRecoveryReady(gateway);
      if (page.requestedAfterCursor < gateway.receiveCursor) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      await _requireRealPageOutsideCurrentGaps(gateway, page);
      final blocked = {...blockedChannels};
      for (final event in page.events) {
        if (blocked.contains(event.channelId)) continue;
        if (event.media != null && event.mediaReceipt == null) {
          blocked.add(event.channelId);
          continue;
        }
        // Historical replay reconciles immutable event IDs on repeated reads.
        // No receive cursor, ACK debt, or media disposition is fabricated here.
        await _applyRemoteEvent(gateway, event, historicalReplay: true);
        await _mediaStore.attachMediaReceipt(gateway, event);
      }
    });
  }

  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  ) {
    _validateGapPage(page);
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(page.fence);
      requireRecoveryReady(gateway);
      if (page.fromExclusive != gateway.receiveCursor) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      await _mergeHistoryGap(gateway, page);
      await _writeRecoveryReceipts(
        gateway,
        receiveCursor: page.throughCursor,
        pendingAckCursor: gateway.pendingAckCursor,
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  ) {
    _validateRealPage(page);
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(page.fence);
      requireRecoveryReady(gateway);
      final oldPending = gateway.pendingAckCursor;
      if (oldPending == null ||
          page.requestedAfterCursor < gateway.acknowledgedCursor ||
          page.requestedAfterCursor > gateway.receiveCursor) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidCursor,
        );
      }
      await _requireRealPageOutsideCurrentGaps(gateway, page);
      await _applyRecoveryRemoteEventBatch(gateway, page.events);
      final pending = page.nextCursor >= oldPending
          ? page.nextCursor
          : oldPending;
      final receive = page.nextCursor > gateway.receiveCursor
          ? page.nextCursor
          : gateway.receiveCursor;
      await _writeRecoveryReceipts(
        gateway,
        receiveCursor: receive,
        pendingAckCursor: pending,
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  }) {
    _validateGapPage(page);
    if (lastRealCursor != null) {
      _validateRecoveryCursor(lastRealCursor);
    }
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(page.fence);
      requireRecoveryReady(gateway);
      final oldPending = gateway.pendingAckCursor;
      if (oldPending == null ||
          page.fromExclusive < gateway.acknowledgedCursor ||
          page.fromExclusive > gateway.receiveCursor ||
          (lastRealCursor != null &&
              (lastRealCursor < gateway.acknowledgedCursor ||
                  lastRealCursor > page.fromExclusive))) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidCursor,
        );
      }
      if (lastRealCursor != null) {
        await _requireCursorOutsideCurrentGaps(
          gateway,
          page.fence,
          lastRealCursor,
        );
      }
      await _mergeHistoryGap(gateway, page);
      final coversPending =
          page.fromExclusive < oldPending && page.throughCursor >= oldPending;
      final replacement = coversPending
          ? lastRealCursor != null &&
                    lastRealCursor > gateway.acknowledgedCursor
                ? lastRealCursor
                : null
          : gateway.pendingAckCursor;
      final receive = page.throughCursor > gateway.receiveCursor
          ? page.throughCursor
          : gateway.receiveCursor;
      await _writeRecoveryReceipts(
        gateway,
        receiveCursor: receive,
        pendingAckCursor: replacement,
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  }) {
    _validateRecoveryCursor(acknowledgedCursor, positive: true);
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(fence);
      requireRecoveryReady(gateway);
      final outstanding = await _db
          .customSelect(
            '''SELECT 1 FROM hermes_message_media m
        JOIN hermes_channel_bindings c ON c.id=m.channel_binding_id
        WHERE c.gateway_account_id=? AND m.role='receipt' AND m.app_device_id=? AND m.app_device_generation=?
          AND m.responsibility='mediaRequired' AND m.event_sequence>? AND m.event_sequence<=?
          AND m.relay_disposition IS NULL LIMIT 1''',
            variables: [
              Variable(gateway.id),
              Variable(fence.recipientId),
              Variable(fence.deviceGeneration),
              Variable(gateway.acknowledgedCursor),
              Variable(acknowledgedCursor),
            ],
          )
          .get();
      if (outstanding.isNotEmpty) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      final pending = gateway.pendingAckCursor;
      if (acknowledgedCursor > gateway.receiveCursor ||
          (acknowledgedCursor > gateway.acknowledgedCursor &&
              (pending == null || acknowledgedCursor > pending))) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidCursor,
        );
      }
      await _requireCursorOutsideCurrentGaps(
        gateway,
        fence,
        acknowledgedCursor,
      );
      final acknowledged = acknowledgedCursor > gateway.acknowledgedCursor
          ? acknowledgedCursor
          : gateway.acknowledgedCursor;
      final remainingPending = pending != null && pending <= acknowledgedCursor
          ? null
          : pending;
      await (_db.update(
        _db.hermesGatewayAccounts,
      )..where((table) => table.id.equals(gateway.id))).write(
        HermesGatewayAccountsCompanion(
          acknowledgedCursor: Value(acknowledged),
          pendingAckCursor: Value(remainingPending),
          updatedAt: Value(_now()),
        ),
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  }) {
    if (state == HermesRecoveryState.normal) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidOutboxAction,
      );
    }
    return _db.transaction(() async {
      final gateway = await requireRecoveryFence(fence);
      requireRecoveryReady(gateway);
      await (_db.update(
        _db.hermesGatewayAccounts,
      )..where((table) => table.id.equals(gateway.id))).write(
        HermesGatewayAccountsCompanion(
          recoveryState: Value(state),
          updatedAt: Value(_now()),
        ),
      );
      return (await _loadGatewayRecovery(gateway.gatewayId))!;
    });
  }

  Future<void> quarantineRestoredCandidate() {
    return _db.transaction(() async {
      final now = _now();
      await _db
          .update(_db.hermesGatewayAccounts)
          .write(
            HermesGatewayAccountsCompanion(
              restoredAwaitingRecipient: const Value(true),
              updatedAt: Value(now),
            ),
          );
      await _db.customUpdate(
        "UPDATE hermes_conversation_mutations SET attempt_fence=attempt_fence+1,restore_quarantined=1,"
        "last_outcome='unknown' WHERE last_outcome IN ('pending','unknown')",
        updates: {_db.hermesConversationMutations},
      );
      final items = await _db.select(_db.hermesOutboxItems).get();
      for (final item in items) {
        await (_db.update(
          _db.hermesOutboxItems,
        )..where((table) => table.id.equals(item.id))).write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.needsReview),
            attemptFence: Value(item.attemptFence + 1),
            nextAttemptAt: const Value(null),
            reasonCode: const Value(
              HermesOutboxReasonCode.restoredDeliveryUnknown,
            ),
            updatedAt: Value(now),
          ),
        );
      }
      // Every restore creates a new local execution boundary, even when the
      // account and relay generations happen to match the source backup.
      await _db.customUpdate(
        "UPDATE hermes_message_media SET restore_quarantined=1,"
        "transfer_fence=transfer_fence+1,transfer_reason_code='restoredDeliveryUnknown',updated_at=?",
        variables: [Variable(now.millisecondsSinceEpoch ~/ 1000)],
        updates: {_db.hermesMessageMedia},
      );
      final prompts = await (_db.select(
        _db.hermesMessagePromptStates,
      )..where((table) => table.pendingAnswerId.isNotNull())).get();
      for (final prompt in prompts) {
        await (_db.update(_db.hermesMessagePromptStates)..where(
              (table) => table.messageBindingId.equals(prompt.messageBindingId),
            ))
            .write(
              HermesMessagePromptStatesCompanion(
                restoreQuarantined: const Value(true),
                pendingAttemptFence: Value(prompt.pendingAttemptFence + 1),
                updatedAt: Value(now),
              ),
            );
      }
    });
  }

  Future<HermesGatewayAccount> requireRecoveryFence(
    HermesRecoveryFence fence,
  ) async {
    _validateId(fence.gatewayId);
    _validateCanonicalUuid(fence.recipientId);
    _validateCanonicalUuid(fence.deviceGeneration);
    _validateRecoveryCursor(fence.receiveCursor);
    _validateRecoveryCursor(fence.acknowledgedCursor);
    final expectedPending = fence.pendingAckCursor;
    if (expectedPending != null) {
      _validateRecoveryCursor(expectedPending, positive: true);
    }
    final gateway =
        await (_db.select(_db.hermesGatewayAccounts)
              ..where((table) => table.gatewayId.equals(fence.gatewayId)))
            .getSingleOrNull();
    if (gateway == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayNotFound,
      );
    }
    if (gateway.localDeviceId != fence.recipientId ||
        gateway.deviceGeneration != fence.deviceGeneration ||
        gateway.receiveCursor != fence.receiveCursor ||
        gateway.acknowledgedCursor != fence.acknowledgedCursor ||
        gateway.pendingAckCursor != fence.pendingAckCursor ||
        gateway.recoveryState != fence.recoveryState ||
        gateway.restoredAwaitingRecipient != fence.restoredAwaitingRecipient) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    return gateway;
  }

  void requireRecoveryReady(HermesGatewayAccount gateway) {
    if (gateway.recoveryState != HermesRecoveryState.normal ||
        gateway.restoredAwaitingRecipient) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
  }

  void _validateRealPage(
    HermesRecoveryRealPage page, {
    bool validateEvents = true,
  }) {
    _validateRecoveryCursor(page.requestedAfterCursor);
    _validateRecoveryCursor(page.nextCursor, positive: true);
    if (page.events.isEmpty ||
        page.requestedAfterCursor == hermesMaximumRecoveryCursor) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
    var expectedSequence = page.requestedAfterCursor + 1;
    for (final event in page.events) {
      if (validateEvents) _validateRemoteEvent(event);
      if (event.sequence != expectedSequence) {
        throw const HermesMessengerException(
          HermesMessengerFailure.unorderedBatch,
        );
      }
      expectedSequence++;
    }
    if (page.events.last.sequence != page.nextCursor) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
  }

  void _validateGapPage(HermesRecoveryGapPage page) {
    if (page.missed.length > 64 ||
        page.missed.entries.any(
          (entry) =>
              entry.key.isEmpty ||
              entry.key.runes.length > 200 ||
              entry.value < 1 ||
              entry.value > 1000000,
        )) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    _validateRecoveryCursor(page.fromExclusive);
    _validateRecoveryCursor(page.throughCursor, positive: true);
    if (page.throughCursor <= page.fromExclusive) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
  }

  Future<bool> _applyRecoveryRemoteEventBatch(
    HermesGatewayAccount gateway,
    List<HermesRemoteEvent> events, {
    HermesRemoteEventQuarantine? quarantine,
  }) async {
    for (final event in events) {
      if (quarantine == null) {
        await _applyRemoteEvent(gateway, event, historicalReplay: true);
        await _mediaStore.attachMediaReceipt(gateway, event);
        continue;
      }
      try {
        // A refused projection may already have updated a descriptor or prompt.
        // Roll back ALL of that event before recording its refusal. The outer
        // page transaction still owns the receive cursor and pending ACK debt.
        await _db.transaction(() async {
          _validateRemoteEvent(event);
          await _applyRemoteEvent(gateway, event, historicalReplay: true);
          await _mediaStore.attachMediaReceipt(gateway, event);
        });
      } on HermesMessengerException catch (error) {
        final emptyText =
            error.reason == HermesMessengerFailure.invalidText &&
            event.text.isEmpty &&
            event.prompt == null &&
            event.media == null;
        if (error.reason != HermesMessengerFailure.inconsistentRemoteEvent &&
            !emptyText) {
          rethrow;
        }
        // Storage, epoch, cursor and ordering failures remain fatal. Only an
        // authenticated, ordered event's semantic refusal can be receipted.
        // If persisting this receipt fails, the outer page rolls back too.
        await quarantine(event, error);
        if (event.media?.responsibility ==
            HermesMediaResponsibility.mediaRequired) {
          return false;
        }
      }
    }
    return true;
  }

  Future<void> _requireCursorOutsideCurrentGaps(
    HermesGatewayAccount gateway,
    HermesRecoveryFence fence,
    int cursor,
  ) async {
    final savedGap =
        await (_db.select(_db.hermesHistoryGaps)
              ..where(
                (table) =>
                    table.gatewayAccountId.equals(gateway.id) &
                    table.recipientId.equals(fence.recipientId) &
                    table.deviceGeneration.equals(fence.deviceGeneration) &
                    table.fromExclusive.isSmallerThanValue(cursor) &
                    table.throughCursor.isBiggerOrEqualValue(cursor),
              )
              ..limit(1))
            .getSingleOrNull();
    if (savedGap != null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
  }

  Future<void> _requireRealPageOutsideCurrentGaps(
    HermesGatewayAccount gateway,
    HermesRecoveryRealPage page,
  ) async {
    final savedGap =
        await (_db.select(_db.hermesHistoryGaps)
              ..where(
                (table) =>
                    table.gatewayAccountId.equals(gateway.id) &
                    table.recipientId.equals(page.fence.recipientId) &
                    table.deviceGeneration.equals(page.fence.deviceGeneration) &
                    table.fromExclusive.isSmallerThanValue(page.nextCursor) &
                    table.throughCursor.isBiggerOrEqualValue(
                      page.requestedAfterCursor + 1,
                    ),
              )
              ..limit(1))
            .getSingleOrNull();
    if (savedGap != null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
  }

  Future<void> _writeRecoveryReceipts(
    HermesGatewayAccount gateway, {
    required int receiveCursor,
    required int? pendingAckCursor,
  }) {
    return (_db.update(
      _db.hermesGatewayAccounts,
    )..where((table) => table.id.equals(gateway.id))).write(
      HermesGatewayAccountsCompanion(
        receiveCursor: Value(receiveCursor),
        pendingAckCursor: Value(pendingAckCursor),
        updatedAt: Value(_now()),
      ),
    );
  }

  Future<void> _mergeHistoryGap(
    HermesGatewayAccount gateway,
    HermesRecoveryGapPage page,
  ) async {
    var from = page.fromExclusive;
    var through = page.throughCursor;
    final rows =
        await (_db.select(_db.hermesHistoryGaps)
              ..where(
                (table) =>
                    table.gatewayAccountId.equals(gateway.id) &
                    table.recipientId.equals(page.fence.recipientId) &
                    table.deviceGeneration.equals(page.fence.deviceGeneration),
              )
              ..orderBy([
                (table) => OrderingTerm.asc(table.fromExclusive),
                (table) => OrderingTerm.asc(table.throughCursor),
              ]))
            .get();
    final newCounts = await missedMessages.newGapCounts(gateway, page, rows);
    final mergedIds = <int>[];
    var expanded = true;
    while (expanded) {
      expanded = false;
      for (final row in rows) {
        if (mergedIds.contains(row.id) ||
            row.throughCursor < from ||
            row.fromExclusive > through) {
          continue;
        }
        if (row.fromExclusive < from) from = row.fromExclusive;
        if (row.throughCursor > through) through = row.throughCursor;
        mergedIds.add(row.id);
        expanded = true;
      }
    }
    final counts = [
      for (final row in rows)
        if (mergedIds.contains(row.id)) ...readGapCounts(row),
      ...newCounts,
    ];
    if (mergedIds.isNotEmpty) {
      await (_db.delete(
        _db.hermesHistoryGaps,
      )..where((table) => table.id.isIn(mergedIds))).go();
    }
    final now = _now();
    await _db
        .into(_db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: gateway.id,
            recipientId: page.fence.recipientId,
            deviceGeneration: page.fence.deviceGeneration,
            missedMessagesJson: Value(
              jsonEncode([for (final entry in counts) entry.toJson()]),
            ),
            fromExclusive: from,
            throughCursor: through,
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
  }

  Future<HermesGatewayRecoverySnapshot?> _loadGatewayRecovery(
    String gatewayId,
  ) async {
    final gateway = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((table) => table.gatewayId.equals(gatewayId))).getSingleOrNull();
    if (gateway == null) return null;
    final gaps =
        await (_db.select(_db.hermesHistoryGaps)
              ..where((table) => table.gatewayAccountId.equals(gateway.id))
              ..orderBy([
                (table) => OrderingTerm.asc(table.recipientId),
                (table) => OrderingTerm.asc(table.deviceGeneration),
                (table) => OrderingTerm.asc(table.fromExclusive),
              ]))
            .get();
    return HermesGatewayRecoverySnapshot(
      gatewayId: gateway.gatewayId,
      recipientId: gateway.localDeviceId,
      deviceGeneration: gateway.deviceGeneration,
      receiveCursor: gateway.receiveCursor,
      acknowledgedCursor: gateway.acknowledgedCursor,
      pendingAckCursor: gateway.pendingAckCursor,
      recoveryState: gateway.recoveryState,
      restoredAwaitingRecipient: gateway.restoredAwaitingRecipient,
      historyGaps: List.unmodifiable(
        gaps.map(
          (gap) => HermesHistoryGapRange(
            recipientId: gap.recipientId,
            deviceGeneration: gap.deviceGeneration,
            fromExclusive: gap.fromExclusive,
            throughCursor: gap.throughCursor,
            missed: gapCountTotals(gap),
          ),
        ),
      ),
    );
  }
}
