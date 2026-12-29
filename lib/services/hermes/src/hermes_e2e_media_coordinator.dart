// SPDX-License-Identifier: MIT
import 'package:uuid/uuid.dart';

import '../../../core/database/tables.dart'
    show HermesMediaCancelState, HermesMediaTransferState;
import '../../../core/utils/log_ref.dart';
import '../../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../../features/hermes/hermes_media.dart';
import '../../../features/hermes/hermes_messenger.dart';
import '../../../features/hermes/hermes_recovery.dart';
import '../../e2e/protocol/protocol.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../hermes_e2e_gateway.dart';
import '../hermes_e2e_mailbox.dart';
import '../hermes_e2e_media.dart';
import '../hermes_e2e_transport.dart';

/// Media operations; session authority stays with use-time callbacks.
final class HermesE2eMediaCoordinator {
  HermesE2eMediaCoordinator({
    required this.repository,
    required this.mediaVault,
    required this.requireCurrent,
    required this.gateway,
    required this.tick,
    int Function()? now,
  }) : now = now ?? _elapsed();

  final DriftHermesMessengerRepository repository;
  final HermesMediaVaultPort? mediaVault;
  final void Function() requireCurrent;
  final Future<HermesE2eGateway> Function(String) gateway;
  final Future<void> Function() tick;

  /// Monotonic milliseconds for piece waits; persisted times stay wall time.
  final int Function() now;
  late final _uploads = HermesMediaUploadProgress(now);

  static int Function() _elapsed() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMilliseconds;
  }

  /// Per gateway, when a refused piece lets its next download start.
  final _downloadHolds = <String, int>{};

  /// A failed receipt backs off this long before it can be prepared again.
  static const _receiptRetry = Duration(seconds: 5);

  /// An unsent upload retries no sooner than this.
  static const _uploadRetry = Duration(seconds: 30);

  /// Whether a refused piece still holds [gatewayId]'s file downloads.
  bool downloadHeld(String gatewayId) {
    final until = _downloadHolds[gatewayId];
    if (until == null) return false;
    if (until > now()) return true;
    _downloadHolds.remove(gatewayId);
    return false;
  }

  /// Wire file IDs use all 128 random bits; the legacy SQL table accepts only
  /// UUIDs. Persist a separate local alias rather than losing bits or changing
  /// either schema. All network operations translate back through this map.
  Future<String> mediaStorageId(SecureProtocolStore store, String fileId) =>
      store.transaction((s) async {
        requireHex(fileId, 16);
        final ids = protocolMap(s['mediaWireIds'] ?? <String, dynamic>{});
        final matches = ids.entries.where((e) => e.value == fileId);
        if (matches.isNotEmpty) return matches.single.key;
        var local = const Uuid().v4();
        while (ids.containsKey(local)) {
          local = const Uuid().v4();
        }
        ids[local] = fileId;
        s['mediaWireIds'] = ids;
        return local;
      });

  Future<String> mediaWireId(SecureProtocolStore store, String localId) async {
    final state = await store.readSnapshot();
    final wire = state['mediaWireIds']?[localId];
    requireHex(wire, 16);
    return wire as String;
  }

  HermesMediaRemoteIdentity _mediaIdentity(Map<String, dynamic> scope) =>
      HermesMediaRemoteIdentity(
        // The connector's registry scopes both generations to this device
        // generation. These are local receipt fences, never crypto epochs.
        accountGeneration: scope['deviceGeneration'] as String,
        gatewayGeneration: scope['deviceGeneration'] as String,
        deviceId: scope['deviceId'] as String,
        deviceGeneration: scope['deviceGeneration'] as String,
      );

  Future<void> sendMedia(
    HermesOutboxAttemptFence attempt,
    HermesE2eGateway actor,
  ) async {
    final vault = mediaVault;
    if (vault == null || attempt.rootChannelId == null) {
      protocolFail('recovery_blocked');
    }
    final state = await actor.transport.protocol.store.readSnapshot();
    final scope = protocolMap(state['appScope']);
    final transfer = await repository.prepareOutboundMedia(
      outbox: attempt,
      identity: _mediaIdentity(scope),
    );
    if (transfer == null) {
      protocolFail('recovery_blocked');
    }
    try {
      requireCurrent();
      final bytes = await vault.readVerifiedBytes(transfer.asset.version);
      requireCurrent();
      if (!await repository.beginMediaRemoteAction(attempt, transfer)) {
        if (await _cancelledByUser(attempt, transfer, actor)) return;
        protocolFail('recovery_blocked');
      }
      final asset = transfer.asset;
      final actionId = transfer.mediaActionId.replaceAll('-', '');
      await actor.withMediaResultOwner(
        _mediaResultOwner(attempt, transfer),
        () async {
          final media = HermesE2eMedia(actor, progress: _uploads);
          final manifest = await media.upload(
            actionId: actionId,
            intent: {
              'accountGeneration': scope['deviceGeneration'],
              'gatewayGeneration': scope['deviceGeneration'],
              'deviceId': scope['deviceId'],
              'deviceGeneration': scope['deviceGeneration'],
              'channelId': attempt.rootChannelId,
              'conversationId': attempt.channelId,
              'clientMessageId': attempt.clientMessageId,
              'direction': 'app_to_hermes',
              'mediaKind': asset.kind.name,
              'mime': asset.mimeType,
              'filename': asset.displayName,
              'size': asset.size,
              'declaredSha256': asset.sha256,
            },
            bytes: bytes,
          );
          requireCurrent();
          // Recheck cancellation after the upload, before admitting the send.
          if (!await repository.beginMediaRemoteAction(attempt, transfer)) {
            if (await _cancelledByUser(attempt, transfer, actor)) return;
            protocolFail('recovery_blocked');
          }
          await actor.request('actions', {
            'type': 'send_media',
            'channelId': attempt.rootChannelId,
            'conversationId': attempt.channelId,
            'clientMessageId': attempt.clientMessageId,
            'mediaActionId': actionId,
            'mediaId': manifest['file_id'],
            'mediaKind': asset.kind.name,
            'caption': attempt.text,
            if (attempt.replyToRelayMessageId != null)
              'replyToMessageId': attempt.replyToRelayMessageId,
          }, requestId: attempt.clientMessageId.replaceAll('-', ''));
        },
      );
    } on HermesE2eDurableReplyFailure {
      rethrow;
    } on Object catch (error, stack) {
      if (error is HermesE2eRemoteRefusal &&
          error.durablySettled &&
          error.isDeterministic) {
        rethrow;
      }
      if (error is HermesE2eRemoteRefusal && error.isDeterministic ||
          error is HermesE2eRequestConflict) {
        // Local immutable-request conflicts settle the same owner without a
        // signed reply. They still must not turn into retryable uploads.
        await repository.finishOutboundMedia(
          outbox: attempt,
          transfer: transfer,
          state: HermesMediaTransferState.failed,
          reason: HermesMediaReasonCode.remoteRejected,
        );
      } else {
        final parked = await repository.settleAbandonedOutboundMedia(
          outbox: attempt,
          transfer: transfer,
          retryAt: DateTime.now().add(
            error is HermesBlobRateLimited
                ? error.waitAtLeast(_uploadRetry)
                : _uploadRetry,
          ),
        );
        if (parked && error is HermesBlobRateLimited) {
          // The row now waits for the relay; the outbox must not settle it.
          Error.throwWithStackTrace(
            HermesBlobRateLimited(retryAfter: error.retryAfter, parked: true),
            stack,
          );
        }
      }
      rethrow;
    }
  }

  /// Whether this attempt's refused start lost only to a finished user cancel
  /// of the same transfer. The cancel already settled the outbox row and owns
  /// any remote cancellation, so the attempt ends without writing anything.
  Future<bool> _cancelledByUser(
    HermesOutboxAttemptFence attempt,
    HermesMediaTransfer transfer,
    HermesE2eGateway actor,
  ) async {
    final current = await repository.loadOutboundMedia(attempt.localMessageId);
    final state = await actor.transport.protocol.store.readSnapshot();
    requireCurrent();
    final identity = transfer.identity;
    if (current == null ||
        current.id != transfer.id ||
        current.mediaActionId != transfer.mediaActionId ||
        current.asset.version != transfer.asset.version ||
        identity == null ||
        current.identity != identity ||
        identity != _mediaIdentity(protocolMap(state['appScope'])) ||
        current.restoreQuarantined ||
        current.fence <= transfer.fence ||
        current.state != HermesMediaTransferState.attempting ||
        current.cancelState !=
            (current.remoteStartedAt == null
                ? HermesMediaCancelState.cancelled
                : HermesMediaCancelState.requested)) {
      return false;
    }
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('outbox_send'),
        'state': LogValue.token('cancelled'),
        'reason': LogValue.token('user_cancelled'),
        'gateway': LogValue.ref(LogRef.gateway(attempt.gatewayId)),
        'requestId': LogValue.ref(
          LogRef.opaque(attempt.clientMessageId.replaceAll('-', '')),
        ),
      },
    );
    return true;
  }

  Map<String, Object?> _mediaResultOwner(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer,
  ) => {
    'outboxId': outbox.outboxId,
    'attemptFence': outbox.attemptFence,
    'gatewayId': outbox.gatewayId,
    'channelId': outbox.channelId,
    'rootChannelId': outbox.rootChannelId,
    'localMessageId': outbox.localMessageId,
    'clientMessageId': outbox.clientMessageId,
    'retryCount': outbox.retryCount,
    'firstAttemptAt': outbox.firstAttemptAt.millisecondsSinceEpoch,
    'requestMetadata': outbox.requestMetadata,
    'transferId': transfer.id,
    'transferFence': transfer.fence,
    'mediaActionId': transfer.mediaActionId,
    'assetId': transfer.asset.version.assetId,
    'assetGeneration': transfer.asset.version.generation,
  };

  Future<HermesE2eReplyDisposition> commitReply(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> scope,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply,
    void Function() requireBinding,
  ) async {
    final fence = protocolMap(owner['fence']);
    if (fence['gatewayId'] != id) return HermesE2eReplyDisposition.mismatch;
    final operation = owner['operation'] as String;
    final actionId = (fence['mediaActionId'] as String).replaceAll('-', '');
    final request = protocolMap(owner['body']);
    if (operation == 'media_cancel') {
      return _commitCancellationReply(
        fence,
        scope,
        request,
        reply,
        requireBinding,
      );
    }
    final state = await store.readSnapshot();
    final upload = state['mediaUploads']?[actionId];
    if (request['mediaActionId'] != actionId) {
      return HermesE2eReplyDisposition.mismatch;
    }
    if (upload == null) {
      // An upload is retired only after its action ended in SQL. Without it
      // the reply cannot be checked, so it may only settle as obsolete: an
      // ended action has no owned transfer, a live attempt stays a mismatch.
      return await _ownedTransfer(fence, scope, accepted: false) == null
          ? HermesE2eReplyDisposition.obsolete
          : HermesE2eReplyDisposition.mismatch;
    }
    if (operation == 'media_intent' &&
        canonicalString(upload) != canonicalString(request)) {
      return HermesE2eReplyDisposition.mismatch;
    }
    final wireId = upload['manifest']['file_id'] as String;
    if (operation == 'actions' &&
        (request['type'] != 'send_media' ||
            request['mediaId'] != wireId ||
            request['channelId'] != fence['rootChannelId'] ||
            request['conversationId'] != fence['channelId'] ||
            request['clientMessageId'] != fence['clientMessageId'] ||
            (fence['clientMessageId'] as String).replaceAll('-', '') !=
                reply['request_id'])) {
      return HermesE2eReplyDisposition.mismatch;
    }
    final body = protocolMap(reply['body']);
    final refused = reply['operation'] == 'error';
    if (refused) {
      final refusal = HermesE2eRemoteRefusal(
        body['code'],
        operation: operation,
        requestId: reply['request_id'] as String,
      );
      if (!refusal.isDeterministic) return HermesE2eReplyDisposition.obsolete;
    } else if (operation != 'actions') {
      // Intent and status successes are upload protocol checkpoints. The
      // manifest is already durable and the upload validates this exact echo.
      return body['gatewayId'] == id &&
              body['mediaActionId'] == actionId &&
              body['mediaId'] == wireId &&
              canonicalString(body['uploadIntent']) ==
                  canonicalString(upload['intent'])
          ? HermesE2eReplyDisposition.obsolete
          : HermesE2eReplyDisposition.mismatch;
    } else if (body['type'] != 'message_accepted' ||
        body['gatewayId'] != id ||
        body['channelId'] != request['channelId'] ||
        body['conversationId'] != request['conversationId'] ||
        body['messageId'] != request['clientMessageId']) {
      return HermesE2eReplyDisposition.mismatch;
    }

    final owned = await _ownedTransfer(fence, scope, accepted: !refused);
    if (owned == null) return HermesE2eReplyDisposition.obsolete;
    if (owned.state == HermesMediaTransferState.ready) {
      return HermesE2eReplyDisposition.settled;
    }
    // The saved attempt goes to the store unchanged: the store alone decides
    // whether the outbox row still parks this interrupted attempt.
    final attempt = _savedOutboxAttempt(fence);
    final relayMediaId = refused ? null : await mediaStorageId(store, wireId);
    requireBinding();
    final committed = await repository.finishOutboundMedia(
      outbox: attempt,
      transfer: owned,
      state: refused
          ? HermesMediaTransferState.failed
          : HermesMediaTransferState.ready,
      relayMediaId: relayMediaId,
      reason: refused ? HermesMediaReasonCode.remoteRejected : null,
      acceptance: refused
          ? null
          : HermesOutboxAcceptance(
              relayMessageId: body['messageId'] as String,
              eventId: body['eventId'] as String,
              sequence: body['sequence'] as int,
            ),
    );
    return committed
        ? HermesE2eReplyDisposition.committed
        : HermesE2eReplyDisposition.obsolete;
  }

  /// The saved owner's transfer for a live attempt or a replayed acceptance,
  /// or null when its attempt is obsolete. A user
  /// cancellation moves the transfer fence while the send stays attempting;
  /// only the exact signed acceptance may cross that cancellation fence (the
  /// store then records rejectedCommitted). Refusals stay behind every fence.
  Future<HermesMediaTransfer?> _ownedTransfer(
    Map<String, dynamic> fence,
    Map<String, dynamic> scope, {
    required bool accepted,
  }) async {
    final transfer = await repository.loadOutboundMedia(
      fence['localMessageId'] as int,
    );
    if (transfer == null ||
        transfer.id != fence['transferId'] ||
        transfer.mediaActionId != fence['mediaActionId'] ||
        transfer.asset.version.assetId != fence['assetId'] ||
        transfer.asset.version.generation != fence['assetGeneration'] ||
        transfer.identity != _mediaIdentity(scope) ||
        transfer.remoteStartedAt == null ||
        transfer.restoreQuarantined) {
      return null;
    }
    if (accepted && transfer.state == HermesMediaTransferState.ready) {
      return transfer;
    }
    final originalTransferFence = fence['transferFence'] as int;
    final recovered =
        transfer.state == HermesMediaTransferState.outcomeUnknown &&
        transfer.fence == originalTransferFence + 1;
    final attempting = transfer.state == HermesMediaTransferState.attempting;
    final cancelledInFlight =
        accepted &&
        attempting &&
        transfer.cancelState != HermesMediaCancelState.none;
    if (!recovered &&
        !cancelledInFlight &&
        (!attempting || transfer.fence != originalTransferFence)) {
      return null;
    }
    return transfer;
  }

  HermesOutboxAttemptFence _savedOutboxAttempt(Map<String, dynamic> fence) =>
      HermesOutboxAttemptFence(
        outboxId: fence['outboxId'] as int,
        attemptFence: fence['attemptFence'] as int,
        gatewayId: fence['gatewayId'] as String,
        channelId: fence['channelId'] as String,
        rootChannelId: fence['rootChannelId'] as String?,
        localMessageId: fence['localMessageId'] as int,
        clientMessageId: fence['clientMessageId'] as String,
        text: '',
        retryCount: fence['retryCount'] as int,
        firstAttemptAt: DateTime.fromMillisecondsSinceEpoch(
          fence['firstAttemptAt'] as int,
        ),
        requestMetadata: fence['requestMetadata'] as String?,
      );

  Future<HermesE2eReplyDisposition> _commitCancellationReply(
    Map<String, dynamic> fence,
    Map<String, dynamic> scope,
    Map<String, dynamic> request,
    Map<String, dynamic> reply,
    void Function() requireBinding,
  ) async {
    final actionId = (fence['mediaActionId'] as String).replaceAll('-', '');
    if (request['mediaActionId'] != actionId ||
        request['clientActionId'] != actionId ||
        reply['operation'] != 'error' &&
            (reply['body']['gatewayId'] != fence['gatewayId'] ||
                reply['body']['mediaActionId'] != actionId)) {
      return HermesE2eReplyDisposition.mismatch;
    }
    final transfer = await repository.loadOutboundMedia(
      fence['localMessageId'] as int,
    );
    final originalFence = fence['transferFence'] as int;
    if (transfer == null ||
        transfer.id != fence['transferId'] ||
        transfer.mediaActionId != fence['mediaActionId'] ||
        transfer.asset.version.assetId != fence['assetId'] ||
        transfer.asset.version.generation != fence['assetGeneration'] ||
        transfer.identity != _mediaIdentity(scope) ||
        transfer.restoreQuarantined ||
        !(transfer.cancelState == HermesMediaCancelState.attempting &&
                transfer.fence == originalFence ||
            transfer.cancelState == HermesMediaCancelState.outcomeUnknown &&
                transfer.fence == originalFence + 1)) {
      return HermesE2eReplyDisposition.obsolete;
    }
    requireBinding();
    final committed = await repository.finishMediaCancellation(
      HermesMediaCancellation(
        outbox: _savedOutboxAttempt(fence),
        transfer: transfer,
      ),
      cancelled:
          reply['operation'] != 'error' &&
          reply['body']['state'] == 'cancelled',
    );
    return committed
        ? HermesE2eReplyDisposition.committed
        : HermesE2eReplyDisposition.obsolete;
  }

  Future<HermesRemoteEvent> receiveMedia(
    HermesRemoteEvent event,
    HermesGatewayRecoverySnapshot saved,
    SecureProtocolStore store,
    HermesE2eTransport transport,
  ) async {
    final media = event.media;
    if (media == null) {
      return event;
    }
    final state = await store.readSnapshot();
    final wireMediaId = await mediaWireId(store, media.mediaId);
    final receipt = await repository.prepareMediaReceipt(
      recovery: saved.fence,
      identity: _mediaIdentity(protocolMap(state['appScope'])),
      event: event,
    );
    if (receipt == null) {
      protocolFail('recovery_blocked');
    }
    try {
      HermesStoredMedia? verified;
      if (media.responsibility == HermesMediaResponsibility.mediaRequired &&
          !receipt.userDeclined) {
        final vault = mediaVault;
        if (vault == null) {
          protocolFail('recovery_blocked');
        }
        if (receipt.asset.state == HermesMediaAssetState.ready) {
          await vault.readVerifiedBytes(receipt.asset.version);
          verified = receipt.asset;
        } else {
          final manifest = protocolMap(state['mediaManifests']?[event.eventId]);
          if (manifest['file_id'] != wireMediaId ||
              manifest['epoch'] != state['list']['body']['epoch'] ||
              manifest['size'] != media.size ||
              manifest['sha256'] != media.sha256 ||
              manifest['filename'] != media.displayName ||
              manifest['mime'] != media.mimeType) {
            protocolFail('forbidden');
          }
          // Already inside the gateway reader. Calling gateway.blob here would
          // deadlock its queue; use this reader's current authenticated session.
          final mailbox = transport.mailbox as HermesMailboxSession;
          Stream<List<int>> plaintext() async* {
            for (var i = 0; i < manifest['chunks']; i++) {
              requireCurrent();
              final sealed = await mailbox.blob('GET', wireMediaId, i);
              if (sealed == null) {
                protocolFail('media_incomplete');
              }
              requireCurrent();
              yield await mediaOpen(manifest, i, sealed);
            }
          }

          final writer = await vault.beginStore(
            media.storeIntent(receipt.asset.version),
          );
          try {
            verified = await writer.write(plaintext());
          } finally {
            await writer.close();
          }
        }
      }
      requireCurrent();
      if (!await repository.finishMediaReceipt(receipt, verified: verified)) {
        protocolFail('recovery_blocked');
      }
      return event.withMediaReceipt(receipt);
    } on Object catch (error) {
      await repository.finishMediaReceipt(
        receipt,
        failure: HermesMediaReasonCode.unavailable,
      );
      if (error is HermesBlobRateLimited) {
        // The writer cannot resume, so the next download starts again from
        // piece 0, and no sooner than the relay and the receipt allow.
        _downloadHolds[store.binding] =
            now() + error.waitAtLeast(_receiptRetry).inMilliseconds;
      }
      rethrow;
    }
  }

  Future<void> cancelMedia(String id, HermesE2eGateway actor) async {
    final state = await actor.transport.protocol.store.readSnapshot();
    final claims = await repository.claimMediaCancellations(
      id,
      _mediaIdentity(protocolMap(state['appScope'])),
    );
    for (final claim in claims) {
      final actionId = claim.transfer.mediaActionId.replaceAll('-', '');
      try {
        await actor.request(
          'media_cancel',
          {'mediaActionId': actionId, 'clientActionId': actionId},
          resultOwner: _mediaResultOwner(claim.outbox, claim.transfer),
        );
      } on HermesE2eDurableReplyFailure catch (error, stack) {
        Error.throwWithStackTrace(error.cause, stack);
      } on HermesE2eRemoteRefusal {
        // The signed result has already settled the cancellation owner.
        rethrow;
      } on Object {
        await repository.finishMediaCancellation(claim, cancelled: false);
        rethrow;
      }
    }
  }

  Future<void> updateMediaReceipt(
    HermesPendingMediaFile file, {
    required bool decline,
    required void Function() requireCaller,
  }) async {
    requireCurrent();
    requireCaller();
    final actor = await gateway(file.gatewayId);
    final state = await actor.transport.protocol.store.readSnapshot();
    requireCaller();
    final accepted = decline
        ? await repository.requestMediaDecline(
            gatewayId: file.gatewayId,
            receiptId: file.receiptId,
            transferFence: file.transferFence,
          )
        : await repository.requestRecipientMediaHistory(
            gatewayId: file.gatewayId,
            receiptId: file.receiptId,
            transferFence: file.transferFence,
            identity: _mediaIdentity(protocolMap(state['appScope'])),
            assetVersion: file.asset.version,
            requireCurrent: requireCaller,
          );
    if (!accepted) {
      protocolFail('recovery_blocked');
    }
    await tick();
  }
}
