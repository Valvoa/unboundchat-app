// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../hermes_media.dart';
import '../../hermes_messenger.dart';
import '../../hermes_transfer_queue.dart';
import '../hermes_outbox_action_diagnostics.dart';
import '../hermes_store_context.dart';
import 'hermes_media_store_hooks.dart';

/// Outbound media and cancellation persistence, sharing the original outbox owner.
final class HermesMediaTransferStore {
  HermesMediaTransferStore(
    this._context,
    this._hooks, {
    required Future<HermesStoredMedia?> Function(HermesMediaAssetVersion)
    readMediaAsset,
    required SimpleSelectStatement<$HermesMediaAssetsTable, HermesMediaAsset>
    Function(HermesMediaAssetVersion)
    mediaQuery,
  }) : _readMediaAsset = readMediaAsset,
       _mediaQuery = mediaQuery;

  final HermesStoreContext _context;
  final HermesMediaStoreHooks _hooks;
  final Future<HermesStoredMedia?> Function(HermesMediaAssetVersion)
  _readMediaAsset;
  final SimpleSelectStatement<$HermesMediaAssetsTable, HermesMediaAsset>
  Function(HermesMediaAssetVersion)
  _mediaQuery;
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  DateTime Function() get _now => _context.now;
  Future<HermesMediaOutboxRecord> Function(int) get _outboxForLocalMessage =>
      _hooks.outboxForLocalMessage;
  Future<void> Function(HermesMediaOutboxRecord)
  get _requireQueueableOutboxAction => _hooks.requireQueueableOutboxAction;
  Future<HermesQueuedText> Function({
    required int conversationId,
    required String text,
    String? stableClientMessageId,
  })
  get _queueLocalMessage => _hooks.queueLocalMessage;
  void Function(String) get _validateText => _hooks.validateText;
  void Function(String) get _validateCanonicalUuid =>
      _hooks.validateCanonicalUuid;
  Future<bool> Function(HermesOutboxAttemptFence, HermesOutboxOutcome)
  get _finishOutboxAttempt => _hooks.finishOutboxAttempt;
  Future<bool> Function(HermesOutboxAttemptFence)
  get _releaseUnsentOutboxAttempt => _hooks.releaseUnsentOutboxAttempt;
  Set<String> get _e2eGatewayIds => _hooks.e2eGatewayIds();
  Future<void> Function({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  })
  get markOutboxItemAccepted => _hooks.markOutboxItemAccepted;

  Stream<Set<String>> watchMediaCancellationGatewayIds() {
    final media = _db.hermesMessageMedia;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    return (_db.select(media).join([
          innerJoin(channels, channels.id.equalsExp(media.channelBindingId)),
          innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
        ])..where(
          media.role.equalsValue(HermesMediaLinkRole.upload) &
              media.restoreQuarantined.equals(false) &
              media.cancelState.isInValues([
                HermesMediaCancelState.requested,
                HermesMediaCancelState.attempting,
                HermesMediaCancelState.outcomeUnknown,
              ]),
        ))
        .watch()
        .map(
          (rows) =>
              rows.map((row) => row.readTable(gateways).gatewayId).toSet(),
        );
  }

  Future<List<HermesMediaCancellation>> claimMediaCancellations(
    String gatewayId,
    HermesMediaRemoteIdentity identity,
  ) => _db.transaction(() async {
    identity.validate();
    if (_accountAuthority.authorizationRejected) return [];
    final media = _db.hermesMessageMedia;
    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final outbox = _db.hermesOutboxItems;
    final queuedRetries = _db.selectOnly(outbox)
      ..addColumns([outbox.id])
      ..where(
        outbox.messageBindingId.equalsExp(media.messageBindingId) &
            outbox.state.equalsValue(HermesOutboxState.queued),
      );
    final matchingIdentity =
        media.relayAccountGeneration.equals(identity.accountGeneration) &
        media.relayGatewayGeneration.equals(identity.gatewayGeneration) &
        media.appDeviceId.equals(identity.deviceId) &
        media.appDeviceGeneration.equals(identity.deviceGeneration) &
        gateways.localDeviceId.equals(identity.deviceId) &
        gateways.deviceGeneration.equals(identity.deviceGeneration) &
        gateways.restoredAwaitingRecipient.equals(false) &
        gateways.recoveryState.equalsValue(HermesRecoveryState.normal);
    final rows =
        await (_db.select(media).join([
                innerJoin(
                  bindings,
                  bindings.id.equalsExp(media.messageBindingId),
                ),
                innerJoin(
                  channels,
                  channels.id.equalsExp(media.channelBindingId),
                ),
                innerJoin(
                  gateways,
                  gateways.id.equalsExp(channels.gatewayAccountId),
                ),
              ])
              ..where(
                gateways.gatewayId.equals(gatewayId) &
                    (matchingIdentity | existsQuery(queuedRetries)) &
                    media.role.equalsValue(HermesMediaLinkRole.upload) &
                    media.restoreQuarantined.equals(false) &
                    media.cancelState.isInValues([
                      HermesMediaCancelState.requested,
                      HermesMediaCancelState.outcomeUnknown,
                    ]),
              )
              ..orderBy([
                // Old debt keeps its immutable identity. Review stale explicit
                // retries too, but never let them starve cancellable work.
                OrderingTerm.desc(matchingIdentity),
                OrderingTerm.asc(media.updatedAt),
                OrderingTerm.asc(media.id),
              ])
              ..limit(1))
            .get();
    final result = <HermesMediaCancellation>[];
    for (final found in rows) {
      final row = found.readTable(media);
      final gateway = found.readTable(gateways);
      final transfer = await mediaTransfer(row);
      if (transfer.identity != identity ||
          gateway.localDeviceId != identity.deviceId ||
          gateway.deviceGeneration != identity.deviceGeneration ||
          gateway.restoredAwaitingRecipient ||
          gateway.recoveryState != HermesRecoveryState.normal) {
        final item =
            await (_db.select(_db.hermesOutboxItems)..where(
                  (r) => r.messageBindingId.equals(row.messageBindingId!),
                ))
                .getSingleOrNull();
        if (item?.state == HermesOutboxState.queued) {
          await reviewMediaAttempt(
            await _outboxForLocalMessage(
              found.readTable(bindings).localMessageId,
            ),
            row,
            HermesMediaReasonCode.staleIdentity,
          );
        }
        continue;
      }
      final record = await _outboxForLocalMessage(
        found.readTable(bindings).localMessageId,
      );
      await (_db.update(media)..where((r) => r.id.equals(row.id))).write(
        HermesMessageMediaCompanion(
          cancelState: const Value(HermesMediaCancelState.attempting),
          transferFence: Value(row.transferFence + 1),
          updatedAt: Value(_now()),
        ),
      );
      result.add(
        HermesMediaCancellation(
          outbox: HermesOutboxAttemptFence(
            outboxId: record.item.id,
            attemptFence: record.item.attemptFence,
            gatewayId: gatewayId,
            channelId: record.channel.channelId,
            rootChannelId: record.channel.rootChannelId,
            localMessageId: record.message.id,
            clientMessageId: record.binding.clientMessageId!,
            text: record.message.content,
            retryCount: record.item.retryCount,
            firstAttemptAt:
                record.item.firstAttemptAt ?? row.remoteActionStartedAt!,
            replyToRelayMessageId: record.richState?.replyToRelayMessageId,
          ),
          transfer: await mediaTransfer(
            (await mediaForBinding(record.binding.id))!,
          ),
        ),
      );
    }
    return result;
  });

  Future<bool> finishMediaCancellation(
    HermesMediaCancellation work, {
    required bool cancelled,
  }) => _db.transaction(() async {
    if (_accountAuthority.authorizationRejected) return false;
    final row = await (_db.select(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(work.transfer.id))).getSingleOrNull();
    if (row == null ||
        row.restoreQuarantined ||
        row.transferFence != work.transfer.fence ||
        (row.cancelState != HermesMediaCancelState.attempting &&
            !(_e2eGatewayIds.contains(work.outbox.gatewayId) &&
                row.cancelState == HermesMediaCancelState.outcomeUnknown)) ||
        (await mediaTransfer(row)).identity != work.transfer.identity) {
      return false;
    }
    final identity = work.transfer.identity!;
    final gateway =
        await (_db.select(_db.hermesGatewayAccounts)
              ..where((r) => r.gatewayId.equals(work.outbox.gatewayId)))
            .getSingleOrNull();
    if (gateway == null ||
        gateway.localDeviceId != identity.deviceId ||
        gateway.deviceGeneration != identity.deviceGeneration ||
        gateway.restoredAwaitingRecipient) {
      return false;
    }
    final item = await (_db.select(
      _db.hermesOutboxItems,
    )..where((r) => r.id.equals(work.outbox.outboxId))).getSingleOrNull();
    // Retry reopens cancellation first, including legacy 422 "cancelled" rows.
    // Only a fresh relay fence may retire that action and reuse the local file.
    final retryRequested = item?.state == HermesOutboxState.queued;
    if (retryRequested && !cancelled) {
      await reviewMediaAttempt(
        await _outboxForLocalMessage(work.outbox.localMessageId),
        row,
        HermesMediaReasonCode.interrupted,
      );
    }
    if (cancelled &&
        item != null &&
        item.state == HermesOutboxState.needsReview &&
        item.reasonCode == HermesOutboxReasonCode.gatewayUnavailable &&
        row.transferReasonCode == HermesMediaReasonCode.interrupted) {
      // A later proof can resolve an uncertain Retry. Offer Retry again without
      // sending on the owner's behalf or keeping this settled channel blocked.
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((r) => r.id.equals(item.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.cancelled),
          attemptFence: Value(item.attemptFence + 1),
          reasonCode: const Value(HermesOutboxReasonCode.userStoppedRetrying),
          nextAttemptAt: const Value(null),
          updatedAt: Value(_now()),
        ),
      );
      await (_db.update(
        _db.messages,
      )..where((r) => r.id.equals(work.outbox.localMessageId))).write(
        const MessagesCompanion(status: Value(MessageStatus.cancelled)),
      );
    }
    if (retryRequested && cancelled) {
      // Media identities are immutable in SQL. Replace only this settled upload
      // link, in the same transaction; the message and encrypted asset survive.
      await (_db.delete(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(row.id))).go();
      await _db
          .into(_db.hermesMessageMedia)
          .insert(
            HermesMessageMediaCompanion.insert(
              role: HermesMediaLinkRole.upload,
              messageBindingId: Value(row.messageBindingId),
              assetId: row.assetId,
              assetGeneration: row.assetGeneration,
              channelBindingId: row.channelBindingId,
              direction: HermesMessageDirection.outbound,
              mediaActionId: Value(const Uuid().v4()),
              transferState: HermesMediaTransferState.pending,
              transferFence: Value(row.transferFence + 1),
              cancelState: HermesMediaCancelState.none,
              createdAt: _now(),
              updatedAt: _now(),
            ),
          );
      return true;
    }
    return await (_db.update(
          _db.hermesMessageMedia,
        )..where((r) => r.id.equals(row.id))).write(
          HermesMessageMediaCompanion(
            cancelState: Value(
              cancelled
                  ? HermesMediaCancelState.cancelled
                  : HermesMediaCancelState.outcomeUnknown,
            ),
            updatedAt: Value(_now()),
          ),
        ) ==
        1;
  });

  Future<HermesQueuedText> queueMedia({
    required int conversationId,
    required HermesMediaAssetVersion asset,
    required String caption,
  }) {
    asset.validate();
    if (caption.isNotEmpty) _validateText(caption);
    final transferOwner = HermesQueueTransferOwner.capture();
    return _db.transaction(() async {
      final file = await _mediaQuery(asset).getSingleOrNull();
      if (file == null ||
          file.state != HermesMediaAssetState.ready ||
          file.direction != HermesMessageDirection.outbound) {
        throw const HermesMediaUnavailableException();
      }
      final queued = await _queueLocalMessage(
        conversationId: conversationId,
        text: caption,
      );
      final binding =
          await (_db.select(_db.hermesMessageBindings)..where(
                (row) => row.localMessageId.equals(queued.localMessageId),
              ))
              .getSingle();
      await _db
          .into(_db.hermesMessageMedia)
          .insert(
            HermesMessageMediaCompanion.insert(
              role: HermesMediaLinkRole.upload,
              messageBindingId: Value(binding.id),
              assetId: asset.assetId,
              assetGeneration: asset.generation,
              channelBindingId: binding.channelBindingId,
              direction: HermesMessageDirection.outbound,
              mediaActionId: Value(const Uuid().v4()),
              transferState: HermesMediaTransferState.pending,
              cancelState: HermesMediaCancelState.none,
              createdAt: _now(),
              updatedAt: _now(),
            ),
          );
      transferOwner?.verifyCurrent();
      return queued;
    });
  }

  Future<HermesMessageMediaData?> mediaForBinding(int bindingId) =>
      (_db.select(_db.hermesMessageMedia)..where(
            (row) =>
                row.messageBindingId.equals(bindingId) &
                row.role.equalsValue(HermesMediaLinkRole.upload),
          ))
          .getSingleOrNull();

  Future<HermesMediaTransfer> mediaTransfer(HermesMessageMediaData row) async {
    final asset = await _readMediaAsset(
      HermesMediaAssetVersion(row.assetId, row.assetGeneration),
    );
    if (asset == null || row.mediaActionId == null) {
      throw StateError('Media transfer owner is missing');
    }
    return HermesMediaTransfer(
      id: row.id,
      asset: asset,
      fence: row.transferFence,
      mediaActionId: row.mediaActionId!,
      relayMediaId: row.relayMediaId,
      identity: row.relayAccountGeneration == null
          ? null
          : HermesMediaRemoteIdentity(
              accountGeneration: row.relayAccountGeneration!,
              gatewayGeneration: row.relayGatewayGeneration!,
              deviceId: row.appDeviceId!,
              deviceGeneration: row.appDeviceGeneration!,
            ),
      remoteStartedAt: row.remoteActionStartedAt,
      state: row.transferState,
      cancelState: row.cancelState,
      restoreQuarantined: row.restoreQuarantined,
    );
  }

  Future<HermesMediaTransfer?> loadOutboundMedia(int localMessageId) async {
    final binding =
        await (_db.select(_db.hermesMessageBindings)..where(
              (row) =>
                  row.localMessageId.equals(localMessageId) &
                  row.direction.equalsValue(HermesMessageDirection.outbound),
            ))
            .getSingleOrNull();
    if (binding == null) return null;
    final row = await mediaForBinding(binding.id);
    return row == null ? null : mediaTransfer(row);
  }

  bool sameMediaOutbox(
    HermesMediaOutboxRecord record,
    HermesOutboxAttemptFence attempt,
  ) =>
      record.item.id == attempt.outboxId &&
      record.binding.clientMessageId == attempt.clientMessageId &&
      record.message.id == attempt.localMessageId &&
      record.channel.channelId == attempt.channelId &&
      record.gateway.gatewayId == attempt.gatewayId &&
      record.message.requestMetadata == attempt.requestMetadata;

  Future<void> reviewMediaAttempt(
    HermesMediaOutboxRecord record,
    HermesMessageMediaData row,
    HermesMediaReasonCode reason,
  ) async {
    final now = _now();
    await (_db.update(
      _db.hermesOutboxItems,
    )..where((r) => r.id.equals(record.item.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        reasonCode: const Value(HermesOutboxReasonCode.gatewayUnavailable),
        attemptFence: Value(record.item.attemptFence + 1),
        nextAttemptAt: const Value(null),
        updatedAt: Value(now),
      ),
    );
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        transferState: const Value(HermesMediaTransferState.failed),
        transferReasonCode: Value(reason),
        transferFence: Value(row.transferFence + 1),
        updatedAt: Value(now),
      ),
    );
  }

  Future<HermesMediaTransfer?> prepareOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaRemoteIdentity identity,
  }) {
    identity.validate();
    return _db.transaction(() async {
      final record = await _outboxForLocalMessage(outbox.localMessageId);
      if (_accountAuthority.authorizationRejected) return null;
      _accountAuthority.requireFreshMessageAdmission();
      await _requireQueueableOutboxAction(record);
      if (!sameMediaOutbox(record, outbox) ||
          record.item.attemptFence != outbox.attemptFence ||
          record.item.state != HermesOutboxState.attempting) {
        return null;
      }
      final row = await mediaForBinding(record.binding.id);
      if (row == null ||
          row.restoreQuarantined ||
          row.cancelState != HermesMediaCancelState.none) {
        return null;
      }
      final transfer = await mediaTransfer(row);
      if ((transfer.identity != null && transfer.identity != identity) ||
          record.gateway.localDeviceId != identity.deviceId ||
          record.gateway.deviceGeneration != identity.deviceGeneration) {
        await reviewMediaAttempt(
          record,
          row,
          HermesMediaReasonCode.staleIdentity,
        );
        return null;
      }
      if (transfer.asset.state != HermesMediaAssetState.ready) {
        await reviewMediaAttempt(
          record,
          row,
          HermesMediaReasonCode.unavailable,
        );
        return null;
      }
      if (_accountAuthority.authorizationRejected) return null;
      _accountAuthority.requireFreshMessageAdmission();
      final now = _now();
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(row.id))).write(
        HermesMessageMediaCompanion(
          relayAccountGeneration: Value(identity.accountGeneration),
          relayGatewayGeneration: Value(identity.gatewayGeneration),
          appDeviceId: Value(identity.deviceId),
          appDeviceGeneration: Value(identity.deviceGeneration),
          transferState: const Value(HermesMediaTransferState.attempting),
          transferFence: Value(row.transferFence + 1),
          updatedAt: Value(now),
        ),
      );
      return mediaTransfer((await mediaForBinding(record.binding.id))!);
    });
  }

  Future<bool> beginMediaRemoteAction(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer, {
    void Function(HermesMediaRemoteStartReceipt)? onFirstWrite,
  }) async {
    final firstWrite = await _writeRemoteStart(outbox, transfer);
    if (firstWrite == null) return false;
    if (firstWrite) {
      onFirstWrite?.call(_CommittedMediaRemoteStart(this, outbox, transfer));
    }
    return true;
  }

  // Null indicates a rejected fence. A receipt can only be issued once this
  // transaction has committed the first write for an attempting transfer.
  Future<bool?> _writeRemoteStart(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer,
  ) => _db.transaction(() async {
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return null;
    }
    final record = await _outboxForLocalMessage(outbox.localMessageId);
    if (!sameMediaOutbox(record, outbox) ||
        record.item.attemptFence != outbox.attemptFence ||
        record.item.state != HermesOutboxState.attempting) {
      return null;
    }
    final row = await mediaForBinding(record.binding.id);
    if (row == null ||
        row.id != transfer.id ||
        row.transferFence != transfer.fence ||
        row.restoreQuarantined ||
        row.cancelState != HermesMediaCancelState.none ||
        (await mediaTransfer(row)).identity != transfer.identity ||
        transfer.identity == null ||
        record.gateway.localDeviceId != transfer.identity!.deviceId ||
        record.gateway.deviceGeneration !=
            transfer.identity!.deviceGeneration) {
      return null;
    }
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return null;
    }
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        remoteActionStartedAt: Value(row.remoteActionStartedAt ?? _now()),
        updatedAt: Value(_now()),
      ),
    );
    return row.remoteActionStartedAt == null &&
        row.transferState == HermesMediaTransferState.attempting &&
        transfer.state == HermesMediaTransferState.attempting;
  });

  Future<bool> settleAbandonedOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required DateTime retryAt,
    HermesMediaRemoteStartReceipt? refusedFirstUpload,
  }) => _db.transaction(() async {
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return false;
    }
    final item = await (_db.select(
      _db.hermesOutboxItems,
    )..where((row) => row.id.equals(outbox.outboxId))).getSingleOrNull();
    if (item == null ||
        item.attemptFence != outbox.attemptFence ||
        (item.retryCount != outbox.retryCount &&
            !(item.state == HermesOutboxState.backoff &&
                item.retryCount == 0)) ||
        (item.state != HermesOutboxState.attempting &&
            item.state != HermesOutboxState.backoff)) {
      return false;
    }
    final record = await _outboxForLocalMessage(outbox.localMessageId);
    if (!sameMediaOutbox(record, outbox) ||
        record.gateway.restoredAwaitingRecipient ||
        record.gateway.recoveryState != HermesRecoveryState.normal ||
        record.gateway.availability != HermesGatewayAvailability.available ||
        record.channel.availability != HermesChannelAvailability.available ||
        record.message.isDeleted ||
        record.conversation.isDeleted) {
      return false;
    }
    final row = await mediaForBinding(record.binding.id);
    if (row == null ||
        row.id != transfer.id ||
        row.transferFence != transfer.fence ||
        row.assetId != transfer.asset.version.assetId ||
        row.assetGeneration != transfer.asset.version.generation ||
        row.mediaActionId != transfer.mediaActionId ||
        row.restoreQuarantined ||
        row.cancelState != HermesMediaCancelState.none) {
      return false;
    }
    final current = await mediaTransfer(row);
    final identity = transfer.identity;
    if (current.identity != identity ||
        (identity != null &&
            (record.gateway.localDeviceId != identity.deviceId ||
                record.gateway.deviceGeneration !=
                    identity.deviceGeneration))) {
      return false;
    }
    if (_accountAuthority.terminal || _accountAuthority.authorizationRejected) {
      return false;
    }
    final hasMarker = row.remoteActionStartedAt != null;
    if (refusedFirstUpload != null &&
        (refusedFirstUpload is! _CommittedMediaRemoteStart ||
            !identical(refusedFirstUpload.store, this) ||
            !identical(refusedFirstUpload.outbox, outbox) ||
            !identical(refusedFirstUpload.transfer, transfer) ||
            !hasMarker ||
            record.channel.rootChannelId != outbox.rootChannelId ||
            current.asset.state != HermesMediaAssetState.ready ||
            row.transferState != HermesMediaTransferState.attempting)) {
      return false;
    }
    final refund =
        refusedFirstUpload != null &&
        item.state == HermesOutboxState.attempting;
    final remoteStarted = hasMarker && !refund;
    if (item.state == HermesOutboxState.attempting) {
      final settled = remoteStarted
          ? await _finishOutboxAttempt(
              outbox,
              HermesOutboxOutcome.temporary(
                reasonCode: HermesOutboxReasonCode.interruptedAttempt,
                retryAt: retryAt,
              ),
            )
          : await _releaseUnsentOutboxAttempt(outbox);
      if (!settled) return false;
    }
    // An outer failure handler may already have persisted a network backoff.
    // Preserve its retry floor/count; the media owner still needs settlement.
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((media) => media.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        transferState: Value(
          remoteStarted
              ? HermesMediaTransferState.outcomeUnknown
              : item.state == HermesOutboxState.backoff
              ? HermesMediaTransferState.backoff
              : HermesMediaTransferState.pending,
        ),
        transferReasonCode: remoteStarted
            ? const Value(HermesMediaReasonCode.interrupted)
            : const Value(null),
        transferFence: Value(row.transferFence + 1),
        updatedAt: Value(_now()),
      ),
    );
    return refusedFirstUpload == null || refund;
  });

  Future<bool> finishOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required HermesMediaTransferState state,
    String? relayMediaId,
    HermesMediaReasonCode? reason,
    HermesOutboxAcceptance? acceptance,
  }) => withHermesOutboxCommit(
    _db,
    () => _db.transaction(() async {
      if (_accountAuthority.authorizationRejected) return false;
      if (await (_db.select(_db.hermesOutboxItems)
                ..where((row) => row.id.equals(outbox.outboxId)))
              .getSingleOrNull() ==
          null) {
        return false;
      }
      final record = await _outboxForLocalMessage(outbox.localMessageId);
      if (!sameMediaOutbox(record, outbox)) return false;
      final row = await mediaForBinding(record.binding.id);
      if (row == null ||
          row.id != transfer.id ||
          row.restoreQuarantined ||
          row.assetId != transfer.asset.version.assetId ||
          row.assetGeneration != transfer.asset.version.generation ||
          row.mediaActionId != transfer.mediaActionId) {
        return false;
      }
      final current = await mediaTransfer(row);
      if (transfer.identity == null ||
          current.identity != transfer.identity ||
          record.gateway.localDeviceId != transfer.identity!.deviceId ||
          record.gateway.deviceGeneration !=
              transfer.identity!.deviceGeneration) {
        return false;
      }
      if (relayMediaId != null) _validateCanonicalUuid(relayMediaId);
      final encrypted = _e2eGatewayIds.contains(outbox.gatewayId);
      final recovered =
          encrypted &&
          row.transferState == HermesMediaTransferState.outcomeUnknown &&
          _parksAttempt(record.item, outbox);
      final exactAttempt =
          row.transferFence == transfer.fence &&
          (recovered ||
              record.item.state == HermesOutboxState.attempting &&
                  record.item.attemptFence == outbox.attemptFence) &&
          row.cancelState == HermesMediaCancelState.none;
      final confirmedRefusal =
          encrypted &&
          state == HermesMediaTransferState.failed &&
          reason == HermesMediaReasonCode.remoteRejected;
      if (confirmedRefusal &&
          (!exactAttempt ||
              row.remoteActionStartedAt == null ||
              record.item.retryCount != outbox.retryCount ||
              record.gateway.recoveryState != HermesRecoveryState.normal ||
              record.gateway.restoredAwaitingRecipient)) {
        return false;
      }
      if (row.relayMediaId != null && row.relayMediaId != relayMediaId) {
        return false;
      }
      if (acceptance != null) {
        if (relayMediaId == null ||
            acceptance.relayMessageId != outbox.clientMessageId ||
            state != HermesMediaTransferState.ready) {
          return false;
        }
        // Only exact acceptance can cross cancellation/attempt fences. Restore and
        // recipient/account lifetime fences above are never bypassed.
        await markOutboxItemAccepted(
          gatewayId: outbox.gatewayId,
          channelId: outbox.channelId,
          clientMessageId: outbox.clientMessageId,
          relayMessageId: acceptance.relayMessageId,
          eventId: acceptance.eventId,
          sequence: acceptance.sequence,
        );
      } else if (!exactAttempt) {
        return false;
      }
      if (confirmedRefusal) {
        await _settleConfirmedMediaRefusal(
          outbox,
          record.item,
          recovered: recovered,
        );
      }
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(row.id))).write(
        HermesMessageMediaCompanion(
          relayMediaId: Value(relayMediaId ?? row.relayMediaId),
          transferState: Value(state),
          transferReasonCode: Value(reason),
          updatedAt: Value(_now()),
          cancelState:
              acceptance != null &&
                  row.cancelState != HermesMediaCancelState.none
              ? const Value(HermesMediaCancelState.rejectedCommitted)
              : const Value.absent(),
        ),
      );
      return true;
    }),
  );

  /// Whether [item] still parks the interrupted [saved] attempt. This is the
  /// one mapping from a saved attempt to its parked row: an in-session
  /// settlement keeps the attempt fence, while restart recovery moves it once,
  /// into backoff or, past the safe retry window, into review. A later claim
  /// parked in session can match as well; the refusal's retryCount check and
  /// the coordinator's transfer fence keep [saved] obsolete in that case.
  bool _parksAttempt(HermesOutboxItem item, HermesOutboxAttemptFence saved) {
    final moved = item.attemptFence - saved.attemptFence;
    return switch (item.state) {
      HermesOutboxState.backoff =>
        item.reasonCode == HermesOutboxReasonCode.interruptedAttempt &&
            (moved == 0 || moved == 1),
      HermesOutboxState.needsReview =>
        item.reasonCode == HermesOutboxReasonCode.retryWindowExpired &&
            moved == 1,
      _ => false,
    };
  }

  Future<void> _settleConfirmedMediaRefusal(
    HermesOutboxAttemptFence outbox,
    HermesOutboxItem item, {
    required bool recovered,
  }) async {
    if (recovered) {
      // Use the ordinary terminal outbox writer in this transaction. No reader
      // can observe the reclaimed state or schedule a send before we commit.
      await (_db.update(
        _db.hermesOutboxItems,
      )..where((row) => row.id.equals(item.id))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.attempting),
        ),
      );
    }
    final settled = await _finishOutboxAttempt(
      recovered ? _parkedFence(outbox, item) : outbox,
      const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      ),
    );
    if (!settled) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
  }

  /// [saved] at the fence its parked [item] holds now; [_parksAttempt] has
  /// already proven they are the same interrupted attempt.
  HermesOutboxAttemptFence _parkedFence(
    HermesOutboxAttemptFence saved,
    HermesOutboxItem item,
  ) => HermesOutboxAttemptFence(
    outboxId: saved.outboxId,
    attemptFence: item.attemptFence,
    gatewayId: saved.gatewayId,
    channelId: saved.channelId,
    rootChannelId: saved.rootChannelId,
    localMessageId: saved.localMessageId,
    clientMessageId: saved.clientMessageId,
    text: saved.text,
    retryCount: saved.retryCount,
    firstAttemptAt: saved.firstAttemptAt,
    replyToRelayMessageId: saved.replyToRelayMessageId,
    requestMetadata: saved.requestMetadata,
    previousReasonCode: saved.previousReasonCode,
    startsRetryCycle: saved.startsRetryCycle,
    wasPreviouslyAttempted: saved.wasPreviouslyAttempted,
  );

  Future<void> cancelMediaForBinding(int bindingId) async {
    final row = await mediaForBinding(bindingId);
    if (row == null) return;
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        transferFence: Value(row.transferFence + 1),
        cancelState: Value(
          row.remoteActionStartedAt == null
              ? HermesMediaCancelState.cancelled
              : HermesMediaCancelState.requested,
        ),
        transferReasonCode: const Value(HermesMediaReasonCode.cancelled),
        updatedAt: Value(_now()),
      ),
    );
  }

  Future<void> requireRetryableMedia(HermesMediaOutboxRecord record) async {
    final row = await mediaForBinding(record.binding.id);
    if (row == null) return;
    final asset = await _readMediaAsset(
      HermesMediaAssetVersion(row.assetId, row.assetGeneration),
    );
    if (!canRetryMedia(
      row,
      assetReady: asset?.state == HermesMediaAssetState.ready,
      gateway: record.gateway,
    )) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidOutboxAction,
      );
    }
    if (row.cancelState == HermesMediaCancelState.cancelled) {
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(row.id))).write(
        HermesMessageMediaCompanion(
          cancelState: Value(
            row.remoteActionStartedAt == null
                ? HermesMediaCancelState.none
                : HermesMediaCancelState.requested,
          ),
          transferFence: Value(row.transferFence + 1),
          transferReasonCode: const Value(null),
          updatedAt: Value(_now()),
        ),
      );
    }
  }

  bool canRetryMedia(
    HermesMessageMediaData row, {
    required bool assetReady,
    required HermesGatewayAccount gateway,
  }) =>
      !row.restoreQuarantined &&
      assetReady &&
      (row.appDeviceId == null || row.appDeviceId == gateway.localDeviceId) &&
      (row.appDeviceGeneration == null ||
          row.appDeviceGeneration == gateway.deviceGeneration) &&
      (row.cancelState == HermesMediaCancelState.none ||
          row.cancelState == HermesMediaCancelState.cancelled);
}

final class _CommittedMediaRemoteStart
    implements HermesMediaRemoteStartReceipt {
  const _CommittedMediaRemoteStart(this.store, this.outbox, this.transfer);

  final HermesMediaTransferStore store;
  final HermesOutboxAttemptFence outbox;
  final HermesMediaTransfer transfer;
}
