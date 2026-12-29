// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/conversation_child_cleanup.dart';
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../services/hermes/hermes_media_vault.dart';
import '../hermes_conversation_repository.dart';
import '../hermes_media.dart';
import '../hermes_messenger.dart';
import '../hermes_recovery.dart';
import 'hermes_store_context.dart';
import 'src/hermes_media_store_hooks.dart';
import 'src/hermes_media_transfer_store.dart';

/// Media persistence shares the repository's database and exact owner fences.
final class HermesMediaStore
    implements
        HermesMediaStorageRepository,
        HermesMediaTransferRepository,
        HermesMediaReceiptHistoryRepository {
  HermesMediaStore(this._context, this._hooks);

  final HermesStoreContext _context;
  final HermesMediaStoreHooks _hooks;
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  DateTime Function() get _now => _context.now;
  Future<Conversation> Function(int, {bool allowDeleted})
  get _requireHermesConversation => _context.requireHermesConversation;
  Future<HermesGatewayAccount> Function(HermesRecoveryFence)
  get _requireRecoveryFence => _hooks.requireRecoveryFence;
  void Function(HermesGatewayAccount) get _requireRecoveryReady =>
      _hooks.requireRecoveryReady;
  void Function(String) get _validateId => _hooks.validateId;
  void Function(int, {bool positive}) get _validateRecoveryCursor =>
      _hooks.validateRecoveryCursor;
  Future<HermesGatewayRecoverySnapshot> Function(
    HermesRecoveryFence, {
    required int acknowledgedCursor,
  })
  get _confirmExactAcknowledgement => _hooks.confirmExactAcknowledgement;
  Future<void> Function(HermesGatewayAccount, HermesConversationSnapshotEntry)
  get _applyConversationDescriptor => _hooks.applyConversationDescriptor;

  late final _transfers = HermesMediaTransferStore(
    _context,
    _hooks,
    readMediaAsset: readMediaAsset,
    mediaQuery: mediaQuery,
  );

  @override
  Stream<Set<String>> watchMediaCancellationGatewayIds() =>
      _transfers.watchMediaCancellationGatewayIds();

  @override
  Future<List<HermesMediaCancellation>> claimMediaCancellations(
    String gatewayId,
    HermesMediaRemoteIdentity identity,
  ) => _transfers.claimMediaCancellations(gatewayId, identity);

  @override
  Future<bool> finishMediaCancellation(
    HermesMediaCancellation work, {
    required bool cancelled,
  }) => _transfers.finishMediaCancellation(work, cancelled: cancelled);

  @override
  Future<HermesMediaTransfer?> loadOutboundMedia(int localMessageId) =>
      _transfers.loadOutboundMedia(localMessageId);

  @override
  Future<HermesMediaTransfer?> prepareOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaRemoteIdentity identity,
  }) => _transfers.prepareOutboundMedia(outbox: outbox, identity: identity);

  @override
  Future<bool> beginMediaRemoteAction(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer, {
    void Function(HermesMediaRemoteStartReceipt)? onFirstWrite,
  }) => _transfers.beginMediaRemoteAction(
    outbox,
    transfer,
    onFirstWrite: onFirstWrite,
  );

  @override
  Future<bool> settleAbandonedOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required DateTime retryAt,
    HermesMediaRemoteStartReceipt? refusedFirstUpload,
  }) => _transfers.settleAbandonedOutboundMedia(
    outbox: outbox,
    transfer: transfer,
    retryAt: retryAt,
    refusedFirstUpload: refusedFirstUpload,
  );

  @override
  Future<HermesQueuedText> queueMedia({
    required int conversationId,
    required HermesMediaAssetVersion asset,
    String caption = '',
  }) => _transfers.queueMedia(
    conversationId: conversationId,
    asset: asset,
    caption: caption,
  );

  @override
  Future<bool> finishOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required HermesMediaTransferState state,
    String? relayMediaId,
    HermesMediaReasonCode? reason,
    HermesOutboxAcceptance? acceptance,
  }) => _transfers.finishOutboundMedia(
    outbox: outbox,
    transfer: transfer,
    state: state,
    relayMediaId: relayMediaId,
    reason: reason,
    acceptance: acceptance,
  );

  Future<HermesMessageMediaData?> mediaForBinding(int bindingId) =>
      _transfers.mediaForBinding(bindingId);
  Future<void> cancelMediaForBinding(int bindingId) =>
      _transfers.cancelMediaForBinding(bindingId);
  Future<void> requireRetryableMedia(HermesMediaOutboxRecord record) =>
      _transfers.requireRetryableMedia(record);
  bool canRetryMedia(
    HermesMessageMediaData row, {
    required bool assetReady,
    required HermesGatewayAccount gateway,
  }) => _transfers.canRetryMedia(row, assetReady: assetReady, gateway: gateway);

  @override
  Stream<List<HermesPendingMediaFile>> watchPendingMedia(int conversationId) {
    final links = _db.hermesMessageMedia;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final query =
        _db.select(links).join([
            innerJoin(channels, channels.id.equalsExp(links.channelBindingId)),
            innerJoin(
              gateways,
              gateways.id.equalsExp(channels.gatewayAccountId),
            ),
          ])
          ..where(
            channels.conversationId.equals(conversationId) &
                links.role.equalsValue(HermesMediaLinkRole.receipt) &
                links.messageBindingId.isNull() &
                links.localDisposition.isNull() &
                (links.transferReasonCode.isNull() |
                    links.transferReasonCode
                        .equalsValue(HermesMediaReasonCode.userDeclined)
                        .not()) &
                links.restoreQuarantined.equals(false) &
                links.responsibility.equalsValue(
                  HermesMediaResponsibility.mediaRequired,
                ) &
                links.appDeviceId.equalsExp(gateways.localDeviceId) &
                links.appDeviceGeneration.equalsExp(gateways.deviceGeneration),
          )
          ..orderBy([OrderingTerm.asc(links.eventSequence)]);
    return query.watch().asyncMap((rows) async {
      await _requireHermesConversation(conversationId);
      final result = <HermesPendingMediaFile>[];
      for (final found in rows) {
        final row = found.readTable(links);
        final asset = await readMediaAsset(
          HermesMediaAssetVersion(row.assetId, row.assetGeneration),
        );
        if (asset != null) {
          result.add(
            HermesPendingMediaFile(
              receiptId: row.id,
              transferring:
                  row.transferState == HermesMediaTransferState.attempting,
              settling: row.transferState == HermesMediaTransferState.ready,
              transferFence: row.transferFence,
              gatewayId: found.readTable(gateways).gatewayId,
              asset: asset,
            ),
          );
        }
      }
      return List.unmodifiable(result);
    });
  }

  @override
  Stream<HermesStoredMedia?> watchMessageMedia(int localMessageId) {
    final links = _db.hermesMessageMedia;
    final bindings = _db.hermesMessageBindings;
    final assets = _db.hermesMediaAssets;
    final query =
        _db.select(links).join([
            innerJoin(bindings, bindings.id.equalsExp(links.messageBindingId)),
            innerJoin(
              assets,
              assets.assetId.equalsExp(links.assetId) &
                  assets.generation.equalsExp(links.assetGeneration),
            ),
          ])
          ..where(bindings.localMessageId.equals(localMessageId))
          ..orderBy([OrderingTerm.desc(links.id)]);
    return query.watch().asyncMap((rows) async {
      if (rows.isEmpty) return null;
      final chosen =
          rows
              .where(
                (row) =>
                    row.readTable(assets).state == HermesMediaAssetState.ready,
              )
              .firstOrNull ??
          rows.first;
      final asset = chosen.readTable(assets);
      // The link row is already in this join, so the played stamp rides the
      // same stream the bubble watches and needs no second subscription.
      return readMediaAsset(
        HermesMediaAssetVersion(asset.assetId, asset.generation),
        firstPlayedAt: chosen.readTable(links).firstPlayedAt,
      );
    });
  }

  @override
  Future<bool> requestMediaDecline({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  }) => _db.transaction(() async {
    if (_accountAuthority.authorizationRejected || _accountAuthority.terminal) {
      return false;
    }
    final row = await (_db.select(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(receiptId))).getSingleOrNull();
    if (row == null ||
        row.role != HermesMediaLinkRole.receipt ||
        row.transferFence != transferFence ||
        row.restoreQuarantined ||
        row.localDisposition != null ||
        row.relayDisposition != null ||
        row.responsibility != HermesMediaResponsibility.mediaRequired) {
      return false;
    }
    final channel = await (_db.select(
      _db.hermesChannelBindings,
    )..where((r) => r.id.equals(row.channelBindingId))).getSingle();
    final gateway = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((r) => r.id.equals(channel.gatewayAccountId))).getSingle();
    if (gateway.gatewayId != gatewayId ||
        gateway.restoredAwaitingRecipient ||
        gateway.localDeviceId != row.appDeviceId ||
        gateway.deviceGeneration != row.appDeviceGeneration ||
        _accountAuthority.authorizationRejected ||
        _accountAuthority.terminal) {
      return false;
    }
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(receiptId))).write(
      HermesMessageMediaCompanion(
        transferReasonCode: const Value(HermesMediaReasonCode.userDeclined),
        transferState: const Value(HermesMediaTransferState.failed),
        transferFence: Value(row.transferFence + 1),
        inboundNextAttemptAt: const Value(null),
        updatedAt: Value(_now()),
      ),
    );
    return true;
  });

  Future<HermesMediaReceipt?> replaceUnsavedReceiptAsset(
    HermesMediaReceipt work,
  ) => _db.transaction(() async {
    await _requireRecoveryFence(work.recovery);
    final row = await requireMediaReceipt(work);
    if (row.localDisposition != null ||
        row.relayDisposition != null ||
        _accountAuthority.terminal) {
      return null;
    }
    // This private vault callback follows a settled failed local read or a
    // protected retry. Preserve historical proof while marking unusable bytes.
    if (work.asset.state == HermesMediaAssetState.ready) {
      await invalidateMedia(
        work.asset.version,
        HermesMediaReasonCode.unavailable,
      );
    }
    final version = HermesMediaAssetVersion(const Uuid().v4(), 1);
    await stageMedia(work.event.media!.storeIntent(version));
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        assetId: Value(version.assetId),
        assetGeneration: Value(version.generation),
        transferFence: Value(row.transferFence + 1),
        updatedAt: Value(_now()),
      ),
    );
    if (_accountAuthority.authorizationRejected || _accountAuthority.terminal) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    return HermesMediaReceipt(
      id: row.id,
      asset: (await readMediaAsset(version))!,
      transferFence: row.transferFence + 1,
      recovery: work.recovery,
      identity: work.identity,
      event: work.event,
      localDisposition: null,
    );
  });

  @override
  Future<List<HermesMediaAcknowledgement>> loadMediaAcknowledgements(
    HermesRecoveryFence recovery,
    int target,
  ) => _db.transaction(() async {
    final gateway = await _requireRecoveryFence(recovery);
    _validateRecoveryCursor(target, positive: true);
    if (target > gateway.receiveCursor) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }
    final m = _db.hermesMessageMedia;
    final c = _db.hermesChannelBindings;
    final rows =
        await (_db.select(m).join([
                innerJoin(c, c.id.equalsExp(m.channelBindingId)),
              ])
              ..where(
                c.gatewayAccountId.equals(gateway.id) &
                    m.role.equalsValue(HermesMediaLinkRole.receipt) &
                    m.appDeviceId.equals(recovery.recipientId) &
                    m.appDeviceGeneration.equals(recovery.deviceGeneration) &
                    m.responsibility.equalsValue(
                      HermesMediaResponsibility.mediaRequired,
                    ) &
                    m.eventSequence.isBiggerThanValue(
                      recovery.acknowledgedCursor,
                    ) &
                    m.eventSequence.isSmallerOrEqualValue(target),
              )
              ..orderBy([OrderingTerm.asc(m.eventSequence)]))
            .get();
    final result = <HermesMediaAcknowledgement>[];
    for (final found in rows) {
      final row = found.readTable(m);
      final asset = await readMediaAsset(
        HermesMediaAssetVersion(row.assetId, row.assetGeneration),
      );
      if (row.restoreQuarantined ||
          (row.messageBindingId == null &&
              !await _declinedForLocalDelete(row)) ||
          row.localDisposition == null ||
          row.transferState != HermesMediaTransferState.ready ||
          asset == null ||
          (row.localDisposition == HermesMediaLocalDisposition.saved &&
              asset.state != HermesMediaAssetState.ready) ||
          (row.localDisposition == HermesMediaLocalDisposition.failed &&
              row.localDispositionReason != 'user_declined')) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      result.add(
        HermesMediaAcknowledgement(
          identity: HermesMediaRemoteIdentity(
            accountGeneration: row.relayAccountGeneration!,
            gatewayGeneration: row.relayGatewayGeneration!,
            deviceId: row.appDeviceId!,
            deviceGeneration: row.appDeviceGeneration!,
          ),
          id: row.id,
          transferFence: row.transferFence,
          eventId: row.eventId!,
          sequence: row.eventSequence!,
          mediaId: row.relayMediaId!,
          disposition: row.localDisposition!,
          asset: asset,
        ),
      );
    }
    return List.unmodifiable(result);
  });

  /// A deleted chat or a user-deleted message declines its file: no bytes are
  /// fetched, and the receipt still settles the ACK.
  Future<bool> _declinesLateMedia(
    HermesChannelBinding channel,
    HermesRemoteEvent event,
  ) async =>
      channel.remoteDeletedAt != null ||
      await _db.findHermesMessageTombstone(
            channelBindingId: channel.id,
            relayMessageId: event.relayMessageId,
            clientMessageId: event.clientMessageId,
          ) !=
          null;

  /// Only a user-declined receipt of a message the user deleted may be ACKed
  /// without a message binding; every other unbound receipt blocks recovery.
  Future<bool> _declinedForLocalDelete(HermesMessageMediaData row) async {
    final messageId = row.receiptMessageId;
    return row.localDisposition == HermesMediaLocalDisposition.failed &&
        row.localDispositionReason == 'user_declined' &&
        messageId != null &&
        await _db.findHermesMessageTombstone(
              channelBindingId: row.channelBindingId,
              relayMessageId: messageId,
            ) !=
            null;
  }

  @override
  Future<HermesGatewayRecoverySnapshot> confirmMediaAcknowledgement(
    HermesRecoveryFence recovery,
    int target,
    List<HermesMediaAcknowledgement> acknowledged,
  ) => _db.transaction(() async {
    final gateway = await _requireRecoveryFence(recovery);
    final expected = await loadMediaAcknowledgements(recovery, target);
    if (expected.length != acknowledged.length) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    for (var index = 0; index < expected.length; index++) {
      final a = expected[index];
      final b = acknowledged[index];
      if (a.identity != b.identity ||
          a.id != b.id ||
          a.transferFence != b.transferFence ||
          a.sequence != b.sequence ||
          a.asset.version != b.asset.version ||
          jsonEncode(a.toJson()) != jsonEncode(b.toJson())) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(a.id))).write(
        HermesMessageMediaCompanion(
          relayDisposition: Value(
            a.disposition == HermesMediaLocalDisposition.saved
                ? HermesMediaRelayDisposition.saved
                : HermesMediaRelayDisposition.failed,
          ),
          updatedAt: Value(_now()),
        ),
      );
    }
    final confirmed = await _confirmExactAcknowledgement(
      recovery,
      acknowledgedCursor: target,
    );
    await _pruneDeclinedReceipts(gateway.id, recovery, target);
    return confirmed;
  });

  /// Forgets the receipts of user-deleted messages once the ACK has passed
  /// them, so the vault can free the file's metadata and any downloaded bytes.
  Future<void> _pruneDeclinedReceipts(
    int gatewayAccountId,
    HermesRecoveryFence recovery,
    int acknowledgedCursor,
  ) async {
    final m = _db.hermesMessageMedia;
    final c = _db.hermesChannelBindings;
    final rows =
        await (_db.select(m).join([
              innerJoin(c, c.id.equalsExp(m.channelBindingId)),
            ])..where(
              c.gatewayAccountId.equals(gatewayAccountId) &
                  m.role.equalsValue(HermesMediaLinkRole.receipt) &
                  m.appDeviceId.equals(recovery.recipientId) &
                  m.appDeviceGeneration.equals(recovery.deviceGeneration) &
                  m.eventSequence.isSmallerOrEqualValue(acknowledgedCursor),
            ))
            .get();
    for (final found in rows) {
      final row = found.readTable(m);
      if (!await _declinedForLocalDelete(row)) continue;
      await (_db.delete(m)..where((r) => r.id.equals(row.id))).go();
    }
  }

  Future<HermesMessageMediaData> requireMediaReceipt(
    HermesMediaReceipt work,
  ) async {
    final row = await (_db.select(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(work.id))).getSingleOrNull();
    final media = work.event.media!;
    if (_accountAuthority.authorizationRejected ||
        row == null ||
        row.role != HermesMediaLinkRole.receipt ||
        row.restoreQuarantined ||
        row.transferFence != work.transferFence ||
        row.assetId != work.asset.version.assetId ||
        row.assetGeneration != work.asset.version.generation ||
        row.relayAccountGeneration != work.identity.accountGeneration ||
        row.relayGatewayGeneration != work.identity.gatewayGeneration ||
        row.appDeviceId != work.identity.deviceId ||
        row.appDeviceGeneration != work.identity.deviceGeneration ||
        (row.transferReasonCode == HermesMediaReasonCode.userDeclined) !=
            work.userDeclined ||
        row.eventId != work.event.eventId ||
        row.eventSequence != work.event.sequence ||
        row.receiptMessageId != work.event.relayMessageId ||
        row.relayMediaId != media.mediaId ||
        row.capabilityRevisionAtEvent != media.capabilityRevision ||
        row.responsibility != media.responsibility) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    return row;
  }

  @override
  Future<bool> finishMediaReceipt(
    HermesMediaReceipt work, {
    HermesStoredMedia? verified,
    HermesMediaReasonCode? failure,
  }) => _db.transaction(() async {
    if (failure == HermesMediaReasonCode.userDeclined ||
        (work.userDeclined && (verified != null || failure != null))) {
      throw const FormatException(
        'Only explicit decline intent can decline a receipt',
      );
    }
    await _requireRecoveryFence(work.recovery);
    final row = await requireMediaReceipt(work);
    final asset = await readMediaAsset(work.asset.version);
    if (verified != null &&
        (failure != null ||
            asset == null ||
            verified.version != asset.version ||
            asset.state != HermesMediaAssetState.ready ||
            !work.event.media!.matchesAsset(asset) ||
            verified.ciphertextSize != asset.ciphertextSize ||
            verified.ciphertextSha256 != asset.ciphertextSha256 ||
            !work.event.media!.matchesAsset(verified))) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    if (verified == null &&
        failure == null &&
        row.responsibility == HermesMediaResponsibility.mediaRequired &&
        !work.userDeclined) {
      throw const FormatException(
        'A file requires verified bytes or a failure',
      );
    }
    final now = _now();
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        transferFence: failure == HermesMediaReasonCode.timedOut
            ? Value(row.transferFence + 1)
            : const Value.absent(),
        transferState: Value(
          failure == null
              ? HermesMediaTransferState.ready
              : HermesMediaTransferState.backoff,
        ),
        transferReasonCode: Value(
          work.userDeclined ? HermesMediaReasonCode.userDeclined : failure,
        ),
        inboundNextAttemptAt: Value(
          failure == null ? null : now.add(const Duration(seconds: 5)),
        ),
        updatedAt: Value(now),
      ),
    );
    return true;
  });

  Future<void> attachMediaReceipt(
    HermesGatewayAccount gateway,
    HermesRemoteEvent event,
  ) async {
    final media = event.media;
    if (media == null) return;
    final work = event.mediaReceipt;
    if (work == null ||
        work.recovery.gatewayId != gateway.gatewayId ||
        work.identity.deviceId != gateway.localDeviceId ||
        work.identity.deviceGeneration != gateway.deviceGeneration ||
        work.event.eventId != event.eventId ||
        work.event.sequence != event.sequence ||
        work.event.relayMessageId != event.relayMessageId ||
        work.event.channelId != event.channelId ||
        work.event.direction != event.direction ||
        !identical(work.event.media, media)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    final row = await requireMediaReceipt(work);
    final asset = await readMediaAsset(work.asset.version);
    if (row.transferState != HermesMediaTransferState.ready ||
        asset == null ||
        !media.matchesAsset(asset) ||
        (media.responsibility == HermesMediaResponsibility.mediaRequired &&
            !work.userDeclined &&
            asset.state != HermesMediaAssetState.ready)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    final binding =
        await (_db.select(_db.hermesMessageBindings)..where(
              (r) =>
                  r.channelBindingId.equals(row.channelBindingId) &
                  r.relayMessageId.equals(event.relayMessageId),
            ))
            .getSingleOrNull();
    if (binding == null &&
        await _db.findHermesMessageTombstone(
              channelBindingId: row.channelBindingId,
              relayMessageId: event.relayMessageId,
              clientMessageId: event.clientMessageId,
            ) !=
            null) {
      // The user deleted this message, maybe while its file was downloading.
      // Decline it durably, unbound, so the ACK settles instead of blocking.
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(row.id))).write(
        HermesMessageMediaCompanion(
          localDisposition: const Value(HermesMediaLocalDisposition.failed),
          localDispositionReason: const Value('user_declined'),
          updatedAt: Value(_now()),
        ),
      );
      return;
    }
    if (binding == null || binding.direction != event.direction) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    final upload = await mediaForBinding(binding.id);
    if (upload != null &&
        upload.relayMediaId == media.mediaId &&
        upload.cancelState != HermesMediaCancelState.none) {
      // The normal event transaction has already accepted this exact message.
      // Resolve its cancel race without borrowing the recipient's identity.
      await (_db.update(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(upload.id))).write(
        HermesMessageMediaCompanion(
          cancelState: const Value(HermesMediaCancelState.rejectedCommitted),
          transferState: const Value(HermesMediaTransferState.ready),
          transferFence: Value(upload.transferFence + 1),
          updatedAt: Value(_now()),
        ),
      );
    }
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row.id))).write(
      HermesMessageMediaCompanion(
        messageBindingId: Value(binding.id),
        localDispositionReason: Value(
          work.userDeclined ? 'user_declined' : null,
        ),
        localDisposition: Value(
          media.responsibility == HermesMediaResponsibility.mediaRequired
              ? work.userDeclined
                    ? HermesMediaLocalDisposition.failed
                    : HermesMediaLocalDisposition.saved
              : null,
        ),
        updatedAt: Value(_now()),
      ),
    );
  }

  @override
  Future<bool> requestRecipientMediaHistory({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
    required HermesMediaRemoteIdentity identity,
    required HermesMediaAssetVersion assetVersion,
    required void Function() requireCurrent,
  }) => _db.transaction(() async {
    identity.validate();
    assetVersion.validate();
    requireCurrent();
    final row = await (_db.select(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(receiptId))).getSingleOrNull();
    requireCurrent();
    if (row == null ||
        row.role != HermesMediaLinkRole.receipt ||
        row.transferFence != transferFence ||
        row.assetId != assetVersion.assetId ||
        row.assetGeneration != assetVersion.generation ||
        row.restoreQuarantined ||
        row.localDisposition != null ||
        row.relayDisposition != null ||
        row.appDeviceId != identity.deviceId ||
        row.appDeviceGeneration != identity.deviceGeneration ||
        row.relayAccountGeneration != identity.accountGeneration ||
        row.relayGatewayGeneration != identity.gatewayGeneration ||
        row.transferReasonCode == HermesMediaReasonCode.userDeclined) {
      return false;
    }
    final asset = await (_db.select(
      _db.hermesMediaAssets,
    )..where((r) => r.assetId.equals(assetVersion.assetId))).getSingleOrNull();
    requireCurrent();
    if (asset == null || asset.generation != assetVersion.generation) {
      return false;
    }
    final channel = await (_db.select(
      _db.hermesChannelBindings,
    )..where((r) => r.id.equals(row.channelBindingId))).getSingle();
    requireCurrent();
    final gateway = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((r) => r.id.equals(channel.gatewayAccountId))).getSingle();
    requireCurrent();
    if (gateway.gatewayId != gatewayId ||
        gateway.restoredAwaitingRecipient ||
        gateway.localDeviceId != row.appDeviceId ||
        gateway.deviceGeneration != row.appDeviceGeneration ||
        _accountAuthority.authorizationRejected ||
        _accountAuthority.terminal) {
      return false;
    }
    // Renew only the exact recipient debt; a concurrent or foreign row
    // cannot borrow the original event, asset generation or retry fence.
    requireCurrent();
    final changed =
        await (_db.update(_db.hermesMessageMedia)..where(
              (r) =>
                  r.id.equals(row.id) &
                  r.role.equalsValue(HermesMediaLinkRole.receipt) &
                  r.channelBindingId.equals(row.channelBindingId) &
                  r.restoreQuarantined.equals(false) &
                  r.localDisposition.isNull() &
                  r.relayDisposition.isNull() &
                  r.transferFence.equals(transferFence) &
                  r.assetId.equals(assetVersion.assetId) &
                  r.assetGeneration.equals(assetVersion.generation) &
                  r.appDeviceId.equals(identity.deviceId) &
                  r.appDeviceGeneration.equals(identity.deviceGeneration) &
                  r.relayAccountGeneration.equals(identity.accountGeneration) &
                  r.relayGatewayGeneration.equals(identity.gatewayGeneration),
            ))
            .write(
              HermesMessageMediaCompanion(
                transferFence: Value(row.transferFence + 1),
                transferState: const Value(HermesMediaTransferState.pending),
                transferReasonCode: const Value(null),
                inboundNextAttemptAt: const Value(null),
                updatedAt: Value(_now()),
              ),
            );
    requireCurrent();
    return changed == 1;
  });

  @override
  Future<HermesMediaReceipt?> prepareMediaReceipt({
    required HermesRecoveryFence recovery,
    required HermesMediaRemoteIdentity identity,
    required HermesRemoteEvent event,
  }) => _db.transaction(() async {
    identity.validate();
    final media = event.media;
    if (media == null) throw const FormatException('Missing media event');
    media.validate();
    _validateId(event.channelId);
    _validateId(event.eventId);
    _validateId(event.relayMessageId);
    _validateRecoveryCursor(event.sequence, positive: true);
    if (media.deviceId != identity.deviceId ||
        media.deviceGeneration != identity.deviceGeneration ||
        recovery.recipientId != identity.deviceId ||
        recovery.deviceGeneration != identity.deviceGeneration) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    final gateway = await _requireRecoveryFence(recovery);
    _requireRecoveryReady(gateway);
    if (_accountAuthority.authorizationRejected || _accountAuthority.terminal) {
      return null;
    }
    final descriptor = event.conversation;
    if (descriptor != null) {
      await _applyConversationDescriptor(gateway, descriptor);
    }
    final channel =
        await (_db.select(_db.hermesChannelBindings)..where(
              (r) =>
                  r.gatewayAccountId.equals(gateway.id) &
                  r.channelId.equals(event.channelId),
            ))
            .getSingleOrNull();
    if (channel == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    final declined = await _declinesLateMedia(channel, event);
    final rows =
        await (_db.select(_db.hermesMessageMedia)..where(
              (r) =>
                  r.role.equalsValue(HermesMediaLinkRole.receipt) &
                  r.channelBindingId.equals(channel.id) &
                  r.relayAccountGeneration.equals(identity.accountGeneration) &
                  r.relayGatewayGeneration.equals(identity.gatewayGeneration) &
                  r.appDeviceId.equals(identity.deviceId) &
                  r.appDeviceGeneration.equals(identity.deviceGeneration) &
                  r.eventId.equals(event.eventId),
            ))
            .get();
    HermesMessageMediaData? row = rows.singleOrNull;
    if (row != null) {
      final asset = await readMediaAsset(
        HermesMediaAssetVersion(row.assetId, row.assetGeneration),
      );
      if (row.eventSequence != event.sequence ||
          (row.receiptMessageId != null &&
              row.receiptMessageId != event.relayMessageId) ||
          row.direction != event.direction ||
          row.relayMediaId != media.mediaId ||
          row.capabilityRevisionAtEvent != media.capabilityRevision ||
          row.responsibility != media.responsibility ||
          asset == null ||
          !media.matchesAsset(asset)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      if (row.restoreQuarantined ||
          (row.inboundNextAttemptAt?.isAfter(_now()) ?? false)) {
        return null;
      }
    } else {
      final binding =
          await (_db.select(_db.hermesMessageBindings)..where(
                (r) =>
                    r.channelBindingId.equals(channel.id) &
                    (r.relayMessageId.equals(event.relayMessageId) |
                        r.clientMessageId.equals(event.relayMessageId)),
              ))
              .getSingleOrNull();
      HermesStoredMedia? candidate;
      if (binding != null) {
        if (binding.direction != event.direction) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        final upload = await mediaForBinding(binding.id);
        if (upload != null && upload.relayMediaId != null) {
          candidate = await readMediaAsset(
            HermesMediaAssetVersion(upload.assetId, upload.assetGeneration),
          );
          if (upload.relayMediaId != media.mediaId ||
              candidate == null ||
              !media.matchesAsset(candidate)) {
            throw const HermesMessengerException(
              HermesMessengerFailure.inconsistentRemoteEvent,
            );
          }
          if (candidate.state != HermesMediaAssetState.ready) candidate = null;
        }
      }
      // An earlier receipt pins the message's one attachment, but carries no
      // authority for this new recipient/event. Its bytes must be verified anew.
      final previous =
          await (_db.select(_db.hermesMessageMedia)..where(
                (r) =>
                    r.role.equalsValue(HermesMediaLinkRole.receipt) &
                    r.channelBindingId.equals(channel.id) &
                    r.receiptMessageId.equals(event.relayMessageId),
              ))
              .get();
      for (final prior in previous) {
        final asset = await readMediaAsset(
          HermesMediaAssetVersion(prior.assetId, prior.assetGeneration),
        );
        if (prior.relayMediaId != media.mediaId ||
            prior.direction != event.direction ||
            asset == null ||
            !media.matchesAsset(asset)) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        if (candidate == null && asset.state == HermesMediaAssetState.ready) {
          candidate = asset;
        }
      }
      if (candidate == null) {
        final version = HermesMediaAssetVersion(const Uuid().v4(), 1);
        await stageMedia(media.storeIntent(version));
        candidate = (await readMediaAsset(version))!;
      }
      if (_accountAuthority.authorizationRejected ||
          _accountAuthority.terminal) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      final id = await _db
          .into(_db.hermesMessageMedia)
          .insert(
            HermesMessageMediaCompanion.insert(
              role: HermesMediaLinkRole.receipt,
              assetId: candidate.version.assetId,
              assetGeneration: candidate.version.generation,
              channelBindingId: channel.id,
              direction: event.direction,
              receiptMessageId: Value(event.relayMessageId),
              relayMediaId: Value(media.mediaId),
              eventId: Value(event.eventId),
              eventSequence: Value(event.sequence),
              relayAccountGeneration: Value(identity.accountGeneration),
              relayGatewayGeneration: Value(identity.gatewayGeneration),
              appDeviceId: Value(identity.deviceId),
              appDeviceGeneration: Value(identity.deviceGeneration),
              capabilityRevisionAtEvent: Value(media.capabilityRevision),
              responsibility: Value(media.responsibility),
              inboundAttemptCount: const Value(0),
              transferState: HermesMediaTransferState.pending,
              cancelState: HermesMediaCancelState.none,
              createdAt: _now(),
              updatedAt: _now(),
            ),
          );
      row = await (_db.select(
        _db.hermesMessageMedia,
      )..where((r) => r.id.equals(id))).getSingle();
    }
    if (_accountAuthority.authorizationRejected || _accountAuthority.terminal) {
      return null;
    }
    final now = _now();
    await (_db.update(
      _db.hermesMessageMedia,
    )..where((r) => r.id.equals(row!.id))).write(
      HermesMessageMediaCompanion(
        transferFence: Value(row.transferFence + 1),
        transferState: const Value(HermesMediaTransferState.attempting),
        // A confirmed delete declines late bytes while retaining ACK proof.
        transferReasonCode: declined
            ? const Value(HermesMediaReasonCode.userDeclined)
            : const Value.absent(),
        receiptMessageId: Value(event.relayMessageId),
        inboundAttemptCount: Value((row.inboundAttemptCount ?? 0) + 1),
        inboundFirstAttemptAt: Value(row.inboundFirstAttemptAt ?? now),
        inboundLastAttemptAt: Value(now),
        inboundNextAttemptAt: const Value(null),
        updatedAt: Value(now),
      ),
    );
    return HermesMediaReceipt(
      id: row.id,
      asset: (await readMediaAsset(
        HermesMediaAssetVersion(row.assetId, row.assetGeneration),
      ))!,
      transferFence: row.transferFence + 1,
      recovery: recovery,
      identity: identity,
      event: event,
      localDisposition: row.localDisposition,
      userDeclined:
          declined ||
          row.transferReasonCode == HermesMediaReasonCode.userDeclined,
    );
  });

  HermesStoredMedia storedMedia(
    HermesMediaAsset row, {
    DateTime? firstPlayedAt,
  }) => HermesStoredMedia(
    version: HermesMediaAssetVersion(row.assetId, row.generation),
    direction: row.direction,
    kind: row.kind,
    mimeType: row.mimeType,
    displayName: row.displayName,
    state: row.state,
    size: row.plaintextSize,
    sha256: row.plaintextSha256,
    ciphertextSize: row.localCiphertextSize,
    ciphertextSha256: row.localCiphertextSha256,
    reasonCode: row.reasonCode,
    firstPlayedAt: firstPlayedAt,
  );

  SimpleSelectStatement<$HermesMediaAssetsTable, HermesMediaAsset> mediaQuery(
    HermesMediaAssetVersion version,
  ) {
    version.validate();
    return _db.select(_db.hermesMediaAssets)..where(
      (row) =>
          row.assetId.equals(version.assetId) &
          row.generation.equals(version.generation),
    );
  }

  @override
  Future<HermesStoredMedia?> readMediaAsset(
    HermesMediaAssetVersion version, {
    DateTime? firstPlayedAt,
  }) async {
    final row = await mediaQuery(version).getSingleOrNull();
    return row == null ? null : storedMedia(row, firstPlayedAt: firstPlayedAt);
  }

  /// One UPDATE, guarded by `first_played_at IS NULL`, so the recorded moment
  /// is the first playback and every later call is a no-op. Outbound links are
  /// excluded: they are played by direction and their settled `upload` row
  /// would not survive the binding trigger's re-check anyway.
  @override
  Future<void> markMediaFirstPlayed(HermesMediaAssetVersion version) async {
    version.validate();
    final seconds = _now().millisecondsSinceEpoch ~/ 1000;
    await _db.customUpdate(
      '''
      UPDATE hermes_message_media SET first_played_at=?, updated_at=?
      WHERE asset_id=? AND asset_generation=? AND direction='inbound'
        AND first_played_at IS NULL
      ''',
      variables: [
        Variable(seconds),
        Variable(seconds),
        Variable(version.assetId),
        Variable(version.generation),
      ],
      updates: {_db.hermesMessageMedia},
    );
  }

  @override
  Stream<HermesStoredMedia?> watchMediaAsset(HermesMediaAssetVersion version) =>
      mediaQuery(
        version,
      ).watchSingleOrNull().map((row) => row == null ? null : storedMedia(row));

  Future<void> stageMedia(HermesMediaStoreIntent intent) async {
    intent.validate();
    final now = _now();
    final prior = await mediaQuery(intent.version).getSingleOrNull();
    if (prior != null) {
      final historical = await _db
          .customSelect(
            '''SELECT 1 FROM hermes_message_media
        WHERE asset_id=? AND asset_generation=? AND (local_disposition IS NOT NULL OR relay_disposition IS NOT NULL) LIMIT 1''',
            variables: [
              Variable(intent.version.assetId),
              Variable(intent.version.generation),
            ],
          )
          .get();
      if (historical.isNotEmpty) throw const HermesMediaUnavailableException();
      if (intent.direction != HermesMessageDirection.inbound ||
          prior.direction != intent.direction ||
          prior.state == HermesMediaAssetState.ready ||
          prior.state == HermesMediaAssetState.deletePending ||
          prior.kind != intent.kind ||
          prior.mimeType != intent.mimeType ||
          prior.displayName != intent.displayName ||
          prior.plaintextSize != intent.size ||
          prior.plaintextSha256 != intent.expectedSha256) {
        throw StateError('Media retry identity mismatch');
      }
      await (_db.update(
        _db.hermesMediaAssets,
      )..where((row) => row.id.equals(prior.id))).write(
        HermesMediaAssetsCompanion(
          state: const Value(HermesMediaAssetState.staging),
          reasonCode: const Value(null),
          localCiphertextSize: const Value(null),
          localCiphertextSha256: const Value(null),
          envelopeVersion: const Value(null),
          keyVersion: const Value(null),
          updatedAt: Value(now),
        ),
      );
      return;
    }
    await _db
        .into(_db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: intent.version.assetId,
            generation: intent.version.generation,
            direction: intent.direction,
            kind: intent.kind,
            mimeType: intent.mimeType,
            displayName: intent.displayName,
            plaintextSize: Value(intent.size),
            plaintextSha256: Value(intent.expectedSha256),
            localName: '${intent.version.assetId}.uhm',
            state: HermesMediaAssetState.staging,
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  Future<bool> publishMedia(HermesStoredMedia asset) async {
    final query = _db.update(_db.hermesMediaAssets)
      ..where(
        (row) =>
            row.assetId.equals(asset.version.assetId) &
            row.generation.equals(asset.version.generation) &
            row.state.equalsValue(HermesMediaAssetState.staging),
      );
    return await query.write(
          HermesMediaAssetsCompanion(
            state: const Value(HermesMediaAssetState.ready),
            plaintextSize: Value(asset.size),
            plaintextSha256: Value(asset.sha256),
            localCiphertextSize: Value(asset.ciphertextSize),
            localCiphertextSha256: Value(asset.ciphertextSha256),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            reasonCode: const Value(null),
            updatedAt: Value(_now()),
          ),
        ) ==
        1;
  }

  Future<bool> invalidateMedia(
    HermesMediaAssetVersion version,
    HermesMediaReasonCode reason,
  ) async {
    final query = _db.update(_db.hermesMediaAssets)
      ..where(
        (row) =>
            row.assetId.equals(version.assetId) &
            row.generation.equals(version.generation) &
            row.state.isInValues([
              HermesMediaAssetState.staging,
              HermesMediaAssetState.ready,
            ]),
      );
    return await query.write(
          HermesMediaAssetsCompanion(
            state: const Value(HermesMediaAssetState.unavailable),
            reasonCode: Value(reason),
            updatedAt: Value(_now()),
          ),
        ) ==
        1;
  }

  Future<bool> claimMediaDeletion(HermesMediaAssetVersion version) async {
    // Only the vault receives this callback. Its serialized hold/deletion
    // section encloses this durable CAS; message and transfer owners stay in SQL.
    return await _db.customUpdate(
          '''
      UPDATE hermes_media_assets SET state='deletePending',updated_at=?
      WHERE asset_id=? AND generation=? AND NOT EXISTS (
        SELECT 1 FROM hermes_message_media WHERE asset_id=hermes_media_assets.asset_id)
    ''',
          variables: [
            Variable(_now().millisecondsSinceEpoch ~/ 1000),
            Variable(version.assetId),
            Variable(version.generation),
          ],
          updates: {_db.hermesMediaAssets},
        ) ==
        1;
  }

  Future<bool> finishMediaDeletion(HermesMediaAssetVersion version) async {
    return await _db.customUpdate(
          '''
      DELETE FROM hermes_media_assets WHERE asset_id=? AND generation=? AND state='deletePending'
        AND NOT EXISTS (SELECT 1 FROM hermes_message_media WHERE asset_id=hermes_media_assets.asset_id)
    ''',
          variables: [Variable(version.assetId), Variable(version.generation)],
          updates: {_db.hermesMediaAssets},
        ) ==
        1;
  }

  @override
  HermesMediaVaultPort createMediaVault({
    bool allowGuestE2e = false,
    required LocalDataIdentity identity,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required bool Function() isCurrent,
  }) {
    if (_db.localDataIdentity != identity) {
      throw StateError('Media repository identity mismatch');
    }
    return HermesMediaVault(
      allowGuestE2e: allowGuestE2e,
      identity: identity,
      admission: admission,
      exports: exports,
      isCurrent: isCurrent,
      storage: HermesMediaStorageDriver(
        read: readMediaAsset,
        list: () async => (await _db.select(_db.hermesMediaAssets).get())
            .map(storedMedia)
            .toList(),
        stage: stageMedia,
        publish: publishMedia,
        invalidate: invalidateMedia,
        claimDelete: claimMediaDeletion,
        finishDelete: finishMediaDeletion,
        replaceReceipt: replaceUnsavedReceiptAsset,
      ),
    );
  }
}
