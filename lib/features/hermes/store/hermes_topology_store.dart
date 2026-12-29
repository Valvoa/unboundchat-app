// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../../../services/icon_classifier/hermes_title_icons.dart';
import '../hermes_messenger.dart';
import 'hermes_store_context.dart';
import 'src/hermes_topology_store_hooks.dart';

/// Persists relay topology and its effect on queued deliveries.
final class HermesTopologyStore {
  HermesTopologyStore(this._context, this._hooks);

  final HermesStoreContext _context;
  final HermesTopologyStoreHooks _hooks;
  AppDatabase get _db => _context.db;
  DateTime Function() get _now => _context.now;
  HermesTitleIcons get _titleIcons => _context.titleIcons;
  Set<String> get _e2eGatewayIds => _context.e2eGateways.ids;
  void Function(String) get _validateId => _hooks.validateId;
  void Function(String) get _validateDisplayName => _hooks.validateDisplayName;
  Value<String?> Function(String) get _engineSnapshotSettings =>
      _hooks.engineSnapshotSettings;
  Future<Conversation> Function(int, {bool allowDeleted})
  get _requireHermesConversation => _context.requireHermesConversation;

  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) {
    _validateId(snapshot.localDeviceId);
    final gatewayIds = <String>{};
    for (final gateway in snapshot.gateways) {
      _validateId(gateway.gatewayId);
      if (_e2eGatewayIds.contains(gateway.gatewayId)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      if (!gatewayIds.add(gateway.gatewayId)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      final channelIds = <String>{};
      for (final channel in gateway.channels) {
        _validateId(channel.channelId);
        _validateDisplayName(channel.displayName);
        final parentChannelId = channel.parent.channelId;
        if (parentChannelId != null) _validateId(parentChannelId);
        if (!channelIds.add(channel.channelId)) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
      }
      _validateQualifiedParentTopology(gateway.channels, channelIds);
    }

    return _db.transaction(() async {
      final now = _now();
      // An incomplete listing cannot prove an unnamed gateway is gone, so
      // only a complete one may mark the absent gateways unavailable.
      if (snapshot.listingComplete) {
        await (_db.update(
          _db.hermesGatewayAccounts,
        )..where((t) => t.gatewayId.isNotIn(_e2eGatewayIds))).write(
          HermesGatewayAccountsCompanion(
            availability: const Value(HermesGatewayAvailability.unavailable),
            updatedAt: Value(now),
          ),
        );
      }
      for (final gatewaySnapshot in snapshot.gateways) {
        var gateway =
            await (_db.select(_db.hermesGatewayAccounts)..where(
                  (table) => table.gatewayId.equals(gatewaySnapshot.gatewayId),
                ))
                .getSingleOrNull();
        if (gateway == null) {
          final id = await _db
              .into(_db.hermesGatewayAccounts)
              .insert(
                HermesGatewayAccountsCompanion.insert(
                  gatewayId: gatewaySnapshot.gatewayId,
                  localDeviceId: snapshot.localDeviceId,
                  availability: const Value(
                    HermesGatewayAvailability.available,
                  ),
                  createdAt: Value(now),
                  updatedAt: Value(now),
                ),
              );
          gateway = await (_db.select(
            _db.hermesGatewayAccounts,
          )..where((table) => table.id.equals(id))).getSingle();
        } else {
          if (gateway.localDeviceId != snapshot.localDeviceId) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayDeviceMismatch,
            );
          }
          await (_db.update(
            _db.hermesGatewayAccounts,
          )..where((table) => table.id.equals(gateway!.id))).write(
            HermesGatewayAccountsCompanion(
              availability: const Value(HermesGatewayAvailability.available),
              updatedAt: Value(now),
            ),
          );
        }

        if (gatewaySnapshot.conversationThreads) continue;
        final currentGateway = gateway;
        await _validateStoredParentTopology(
          currentGateway,
          gatewaySnapshot.channels,
        );
        await (_db.update(_db.hermesChannelBindings)..where(
              (table) => table.gatewayAccountId.equals(currentGateway.id),
            ))
            .write(
              HermesChannelBindingsCompanion(
                availability: const Value(HermesChannelAvailability.missing),
                updatedAt: Value(now),
              ),
            );
        for (final channelSnapshot in gatewaySnapshot.channels) {
          await _upsertTopologyChannel(currentGateway, channelSnapshot, now);
        }
      }

      final rows = await (_db.select(_db.hermesOutboxItems).join([
        innerJoin(
          _db.hermesMessageBindings,
          _db.hermesMessageBindings.id.equalsExp(
            _db.hermesOutboxItems.messageBindingId,
          ),
        ),
        innerJoin(
          _db.hermesChannelBindings,
          _db.hermesChannelBindings.id.equalsExp(
            _db.hermesMessageBindings.channelBindingId,
          ),
        ),
        innerJoin(
          _db.hermesGatewayAccounts,
          _db.hermesGatewayAccounts.id.equalsExp(
            _db.hermesChannelBindings.gatewayAccountId,
          ),
        ),
      ])).get();
      for (final row in rows) {
        final item = row.readTable(_db.hermesOutboxItems);
        if (item.state != HermesOutboxState.queued &&
            item.state != HermesOutboxState.attempting &&
            item.state != HermesOutboxState.backoff) {
          continue;
        }
        final channel = row.readTable(_db.hermesChannelBindings);
        final gateway = row.readTable(_db.hermesGatewayAccounts);
        final reason = switch (channel.availability) {
          HermesChannelAvailability.archived =>
            HermesOutboxReasonCode.channelArchived,
          HermesChannelAvailability.missing =>
            HermesOutboxReasonCode.channelMissing,
          // An unreadable gateway is unknown, not gone: its rows keep waiting.
          _
              when gateway.availability ==
                      HermesGatewayAvailability.unavailable &&
                  !snapshot.unreadableGatewayIds.contains(gateway.gatewayId) =>
            HermesOutboxReasonCode.gatewayUnavailable,
          _ => null,
        };
        if (reason == null) continue;
        await (_db.update(
          _db.hermesOutboxItems,
        )..where((table) => table.id.equals(item.id))).write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.failed),
            attemptFence: Value(item.attemptFence + 1),
            nextAttemptAt: const Value(null),
            reasonCode: Value(reason),
            updatedAt: Value(now),
          ),
        );
      }
    });
  }

  Future<void> _upsertTopologyChannel(
    HermesGatewayAccount gateway,
    HermesTopologyChannel snapshot,
    DateTime now,
  ) async {
    final availability = snapshot.archived
        ? HermesChannelAvailability.archived
        : HermesChannelAvailability.available;
    final existing =
        await (_db.select(_db.hermesChannelBindings)
              ..where((table) => table.gatewayAccountId.equals(gateway.id))
              ..where((table) => table.channelId.equals(snapshot.channelId)))
            .getSingleOrNull();
    if (existing == null) {
      final conversationId = await _db
          .into(_db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: snapshot.displayName,
              agentSettings: _engineSnapshotSettings(gateway.gatewayId),
              kind: const Value(ConversationKind.hermesRelay),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _db
          .into(_db.hermesChannelBindings)
          .insert(
            HermesChannelBindingsCompanion.insert(
              gatewayAccountId: gateway.id,
              conversationId: conversationId,
              channelId: snapshot.channelId,
              displayName: snapshot.displayName,
              availability: Value(availability),
              rootChannelId: snapshot.parent.known
                  ? Value(snapshot.parent.channelId ?? snapshot.channelId)
                  : const Value.absent(),
              threadId: snapshot.parent.known
                  ? Value(
                      snapshot.parent.channelId == null
                          ? null
                          : snapshot.channelId,
                    )
                  : const Value.absent(),
              legacyChannelId: Value(snapshot.channelId),
              routeKind: Value(
                snapshot.parent.known
                    ? (snapshot.parent.channelId == null
                          ? HermesConversationRouteKind.legacyRoot
                          : HermesConversationRouteKind.legacyChild)
                    : HermesConversationRouteKind.legacyUnresolved,
              ),
              remoteParentKnown: Value(snapshot.parent.known),
              remoteParentChannelId: Value(snapshot.parent.channelId),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await ConversationPreferencesStore(_db).apply(conversationId);
      _titleIcons.schedule(conversationId, snapshot.displayName);
      return;
    }
    final conversation = await _requireHermesConversation(
      existing.conversationId,
      allowDeleted: true,
    );
    // The relay name is the single source of truth: a local-only title is
    // replaced here rather than sticking and silencing remote renames.
    if (!conversation.isDeleted && existing.remoteRevision == 0) {
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(existing.conversationId))).write(
        ConversationsCompanion(
          title: Value(snapshot.displayName),
          pendingSync: const Value(false),
        ),
      );
      if (conversation.title != snapshot.displayName) {
        _titleIcons.schedule(existing.conversationId, snapshot.displayName);
      }
    }
    await (_db.update(
      _db.hermesChannelBindings,
    )..where((table) => table.id.equals(existing.id))).write(
      HermesChannelBindingsCompanion(
        displayName: existing.remoteRevision == 0
            ? Value(snapshot.displayName)
            : const Value.absent(),
        availability: Value(availability),
        rootChannelId: snapshot.parent.known && existing.remoteRevision == 0
            ? Value(snapshot.parent.channelId ?? snapshot.channelId)
            : const Value.absent(),
        threadId: snapshot.parent.known && existing.remoteRevision == 0
            ? Value(
                snapshot.parent.channelId == null ? null : snapshot.channelId,
              )
            : const Value.absent(),
        legacyChannelId: existing.remoteRevision == 0
            ? Value(snapshot.channelId)
            : const Value.absent(),
        routeKind: snapshot.parent.known && existing.remoteRevision == 0
            ? Value(
                snapshot.parent.channelId == null
                    ? HermesConversationRouteKind.legacyRoot
                    : HermesConversationRouteKind.legacyChild,
              )
            : const Value.absent(),
        remoteParentKnown: snapshot.parent.known
            ? const Value(true)
            : const Value.absent(),
        remoteParentChannelId: snapshot.parent.known
            ? Value(snapshot.parent.channelId)
            : const Value.absent(),
        updatedAt: Value(now),
      ),
    );
  }

  void _validateQualifiedParentTopology(
    List<HermesTopologyChannel> channels,
    Set<String> channelIds,
  ) {
    final byId = {for (final channel in channels) channel.channelId: channel};
    for (final channel in channels) {
      final parentId = channel.parent.channelId;
      if (!channel.parent.known) continue;
      if (parentId == null) continue;
      if (parentId == channel.channelId || !channelIds.contains(parentId)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      final parent = byId[parentId]!;
      if (!parent.parent.known || parent.parent.channelId != null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
    }
  }

  Future<void> _validateStoredParentTopology(
    HermesGatewayAccount gateway,
    List<HermesTopologyChannel> channels,
  ) async {
    final stored = await (_db.select(
      _db.hermesChannelBindings,
    )..where((table) => table.gatewayAccountId.equals(gateway.id))).get();
    final storedByChannelId = {
      for (final binding in stored) binding.channelId: binding,
    };
    for (final binding in stored) {
      if (!binding.remoteParentKnown && binding.remoteParentChannelId != null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
    }
    for (final channel in channels) {
      if (!channel.parent.known) continue;
      final existing = storedByChannelId[channel.channelId];
      if (existing == null || !existing.remoteParentKnown) continue;
      if (existing.remoteParentChannelId != channel.parent.channelId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
    }
  }

  Future<void> _failAutomaticGatewayOutbox(
    int gatewayAccountId,
    HermesOutboxReasonCode reason,
    DateTime now,
  ) async {
    final rows =
        await (_db.select(_db.hermesOutboxItems).join([
              innerJoin(
                _db.hermesMessageBindings,
                _db.hermesMessageBindings.id.equalsExp(
                  _db.hermesOutboxItems.messageBindingId,
                ),
              ),
              innerJoin(
                _db.hermesChannelBindings,
                _db.hermesChannelBindings.id.equalsExp(
                  _db.hermesMessageBindings.channelBindingId,
                ),
              ),
            ])..where(
              _db.hermesChannelBindings.gatewayAccountId.equals(
                gatewayAccountId,
              ),
            ))
            .get();
    for (final row in rows) {
      final item = row.readTable(_db.hermesOutboxItems);
      if (item.state != HermesOutboxState.queued &&
          item.state != HermesOutboxState.attempting &&
          item.state != HermesOutboxState.backoff) {
        continue;
      }
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(item.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.failed),
          attemptFence: Value(item.attemptFence + 1),
          nextAttemptAt: const Value(null),
          reasonCode: Value(reason),
          updatedAt: Value(now),
        ),
      );
    }
  }

  Future<void> failAutomaticChannelOutbox(
    int channelBindingId,
    HermesOutboxReasonCode reason,
    DateTime now,
  ) async {
    final rows =
        await (_db.select(_db.hermesOutboxItems).join([
              innerJoin(
                _db.hermesMessageBindings,
                _db.hermesMessageBindings.id.equalsExp(
                  _db.hermesOutboxItems.messageBindingId,
                ),
              ),
            ])..where(
              _db.hermesMessageBindings.channelBindingId.equals(
                channelBindingId,
              ),
            ))
            .get();
    for (final row in rows) {
      final item = row.readTable(_db.hermesOutboxItems);
      if (item.state != HermesOutboxState.queued &&
          item.state != HermesOutboxState.attempting &&
          item.state != HermesOutboxState.backoff) {
        continue;
      }
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((table) => table.id.equals(item.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.failed),
          attemptFence: Value(item.attemptFence + 1),
          nextAttemptAt: const Value(null),
          reasonCode: Value(reason),
          updatedAt: Value(now),
        ),
      );
    }
  }

  Future<void> applyRelayAvailabilityLoss(HermesRelayAvailabilityLoss loss) {
    final gatewayId = loss.gatewayId;
    final channelId = loss.channelId;
    final localDeviceId = loss.localDeviceId;
    if (gatewayId != null) _validateId(gatewayId);
    if (channelId != null) _validateId(channelId);
    if (localDeviceId != null) _validateId(localDeviceId);
    for (final knownGatewayId in loss.knownGatewayIds) {
      _validateId(knownGatewayId);
    }
    return _db.transaction(() async {
      final now = _now();
      switch (loss.kind) {
        case HermesRelayAvailabilityLossKind.channelMissing:
        case HermesRelayAvailabilityLossKind.channelArchived:
          if (gatewayId == null || channelId == null) {
            throw const HermesMessengerException(
              HermesMessengerFailure.invalidId,
            );
          }
          final channels = _db.hermesChannelBindings;
          final gateways = _db.hermesGatewayAccounts;
          final row =
              await (_db.select(channels).join([
                    innerJoin(
                      gateways,
                      gateways.id.equalsExp(channels.gatewayAccountId),
                    ),
                  ])..where(
                    gateways.gatewayId.equals(gatewayId) &
                        channels.channelId.equals(channelId),
                  ))
                  .getSingleOrNull();
          if (row == null) return;
          final channel = row.readTable(channels);
          await (_db.update(
            channels,
          )..where((table) => table.id.equals(channel.id))).write(
            HermesChannelBindingsCompanion(
              availability: Value(
                loss.kind == HermesRelayAvailabilityLossKind.channelArchived
                    ? HermesChannelAvailability.archived
                    : HermesChannelAvailability.missing,
              ),
              updatedAt: Value(now),
            ),
          );
          await failAutomaticChannelOutbox(channel.id, loss.reasonCode, now);
        case HermesRelayAvailabilityLossKind.gatewayAccountDeleting:
          if (gatewayId == null || localDeviceId == null) {
            throw const HermesMessengerException(
              HermesMessengerFailure.invalidId,
            );
          }
          final gateway = await _ensureGatewayForAvailabilityLoss(
            gatewayId: gatewayId,
            localDeviceId: localDeviceId,
            now: now,
          );
          await markGatewayUnavailable(gateway, loss.reasonCode, now);
        case HermesRelayAvailabilityLossKind.allGatewaysAccountDeleting:
          if (localDeviceId == null) {
            throw const HermesMessengerException(
              HermesMessengerFailure.invalidId,
            );
          }
          for (final knownGatewayId in loss.knownGatewayIds.toSet()) {
            await _ensureGatewayForAvailabilityLoss(
              gatewayId: knownGatewayId,
              localDeviceId: localDeviceId,
              now: now,
            );
          }
          final gateways = await _db.select(_db.hermesGatewayAccounts).get();
          for (final gateway in gateways) {
            await markGatewayUnavailable(gateway, loss.reasonCode, now);
          }
      }
    });
  }

  Future<HermesGatewayAccount> _ensureGatewayForAvailabilityLoss({
    required String gatewayId,
    required String localDeviceId,
    required DateTime now,
  }) async {
    final existing = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((table) => table.gatewayId.equals(gatewayId))).getSingleOrNull();
    if (existing != null) {
      if (existing.localDeviceId != localDeviceId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayDeviceMismatch,
        );
      }
      return existing;
    }
    final rowId = await _db
        .into(_db.hermesGatewayAccounts)
        .insert(
          HermesGatewayAccountsCompanion.insert(
            gatewayId: gatewayId,
            localDeviceId: localDeviceId,
            availability: const Value(HermesGatewayAvailability.unavailable),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    return (_db.select(
      _db.hermesGatewayAccounts,
    )..where((table) => table.id.equals(rowId))).getSingle();
  }

  Future<void> markGatewayUnavailable(
    HermesGatewayAccount gateway,
    HermesOutboxReasonCode reason,
    DateTime now,
  ) async {
    await (_db.update(
      _db.hermesGatewayAccounts,
    )..where((table) => table.id.equals(gateway.id))).write(
      HermesGatewayAccountsCompanion(
        availability: const Value(HermesGatewayAvailability.unavailable),
        updatedAt: Value(now),
      ),
    );
    await _failAutomaticGatewayOutbox(gateway.id, reason, now);
  }
}
