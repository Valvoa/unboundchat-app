// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension _HermesE2eTextOutbox on HermesE2eRuntime {
  Future<HermesE2eReplyDisposition> _commitDurableReply(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> state,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply, {
    required void Function() requireBinding,
  }) async {
    final appScope = state['appScope'];
    if (appScope is! Map) return HermesE2eReplyDisposition.obsolete;
    final scope = protocolMap(appScope);
    final hash = hex(
      await sha256(
        canonical(
          hermesE2eRequestPayload(
            reply['request_id'] as String,
            owner['operation'] as String,
            protocolMap(owner['body']),
            scope,
          ),
        ),
      ),
    );
    if (hash != owner['hash']) return HermesE2eReplyDisposition.mismatch;

    switch (owner['operation']) {
      case 'patch_conversation':
      case 'delete_conversation':
        return _commitMutationReply(id, owner, reply, requireBinding);
      case 'app_ack':
        return _commitCursorAcknowledgement(
          id,
          store,
          scope,
          owner,
          reply,
          requireBinding,
        );
      case 'media_intent':
      case 'media_status':
      case 'media_cancel':
      case 'actions':
        return _media.commitReply(
          id,
          store,
          scope,
          owner,
          reply,
          requireBinding,
        );
      default:
        protocolFail('unsupported_operation');
    }
  }

  Future<Map<String, dynamic>> _cursorAcknowledgementBody(
    SecureProtocolStore store,
    int target,
    List<HermesMediaAcknowledgement> media,
  ) async => {
    'throughCursor': target,
    if (media.isNotEmpty)
      'mediaDispositions': [
        for (final m in media)
          {...m.toJson(), 'mediaId': await _mediaWireId(store, m.mediaId)},
      ],
  };

  Future<void> _requestCursorAcknowledgement(
    HermesE2eGateway actor,
    HermesGatewayRecoverySnapshot saved,
  ) async {
    final target = saved.pendingAckCursor!;
    final media = await repository.loadMediaAcknowledgements(
      saved.fence,
      target,
    );
    await actor.request(
      'app_ack',
      await _cursorAcknowledgementBody(
        actor.transport.protocol.store,
        target,
        media,
      ),
      resultOwner: {
        'recipient': saved.recipientId,
        'generation': saved.deviceGeneration,
        'acknowledgedCursor': saved.acknowledgedCursor,
        'mediaFences': {
          for (final entry in media) entry.id.toString(): entry.transferFence,
        },
      },
    );
  }

  Future<HermesE2eReplyDisposition> _commitCursorAcknowledgement(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> scope,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply,
    void Function() requireBinding,
  ) async {
    if (reply['operation'] == 'error') {
      return HermesE2eReplyDisposition.obsolete;
    }
    final target = owner['body']['throughCursor'] as int;
    final saved = await repository.loadGatewayRecovery(id);
    final fence = protocolMap(owner['fence']);
    if (saved == null ||
        !saved.isReady ||
        saved.recipientId != fence['recipient'] ||
        saved.recipientId != scope['deviceId'] ||
        saved.deviceGeneration != fence['generation'] ||
        saved.deviceGeneration != scope['deviceGeneration']) {
      return HermesE2eReplyDisposition.obsolete;
    }
    if (reply['body']['deviceGeneration'] != saved.deviceGeneration ||
        reply['body']['throughCursor'] != target) {
      return HermesE2eReplyDisposition.mismatch;
    }
    if (target <= saved.acknowledgedCursor) {
      return HermesE2eReplyDisposition.obsolete;
    }
    if (saved.pendingAckCursor == null ||
        target > saved.pendingAckCursor! ||
        saved.acknowledgedCursor != fence['acknowledgedCursor']) {
      return HermesE2eReplyDisposition.obsolete;
    }
    final current = await repository.loadMediaAcknowledgements(
      saved.fence,
      target,
    );
    final currentBody = await _cursorAcknowledgementBody(
      store,
      target,
      current,
    );
    final mediaFences = protocolMap(fence['mediaFences']);
    if (canonicalString(currentBody) != canonicalString(owner['body']) ||
        mediaFences.length != current.length ||
        current.any(
          (entry) => mediaFences[entry.id.toString()] != entry.transferFence,
        )) {
      // The old reply is authentic but cannot settle the changed prefix.
      // Let the next tick publish the current dispositions with a fresh ID.
      return HermesE2eReplyDisposition.obsolete;
    }
    requireBinding();
    await repository.confirmMediaAcknowledgement(saved.fence, target, current);
    return HermesE2eReplyDisposition.committed;
  }

  // Pre-slice publications did not store their ACK body. The cursor in the
  // signed reply selects an exact current prefix, whose hash must still match.
  Future<String?> _settleLegacyCursorAcknowledgement(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> state,
    Map<String, dynamic> reply,
  ) async {
    if (reply['operation'] != 'app_ack_result') return null;
    final requestId = reply['request_id'] as String;
    final pending = state['pendingRequests']?[requestId];
    final scope = state['appScope'];
    if (scope is! Map ||
        pending == null ||
        pending['epoch'] != state['list']['body']['epoch']) {
      return 'no_match';
    }
    final saved = await repository.loadGatewayRecovery(id);
    final target = reply['body']['throughCursor'] as int;
    if (saved == null ||
        !saved.isReady ||
        saved.pendingAckCursor == null ||
        target <= saved.acknowledgedCursor ||
        target > saved.pendingAckCursor! ||
        saved.recipientId != scope['deviceId'] ||
        saved.deviceGeneration != scope['deviceGeneration'] ||
        saved.deviceGeneration != reply['body']['deviceGeneration']) {
      return 'no_match';
    }
    final media = await repository.loadMediaAcknowledgements(
      saved.fence,
      target,
    );
    final body = await _cursorAcknowledgementBody(store, target, media);
    final payload = hermesE2eRequestPayload(
      requestId,
      'app_ack',
      body,
      protocolMap(scope),
    );
    if (pending['requestHash'] != hex(await sha256(canonical(payload)))) {
      return 'no_match';
    }
    _requireBinding(id);
    await repository.confirmMediaAcknowledgement(saved.fence, target, media);
    return 'settled_orphaned';
  }

  Map<String, dynamic> _textAction(HermesOutboxAttemptFence attempt) => {
    'type': attempt.replyToRelayMessageId == null ? 'send_text' : 'send_reply',
    'channelId': attempt.rootChannelId,
    'conversationId': attempt.channelId,
    'clientMessageId': attempt.clientMessageId,
    'text': attempt.text,
    if (attempt.replyToRelayMessageId != null)
      'replyToMessageId': attempt.replyToRelayMessageId,
  };

  Future<String?> _settleTextReply(
    String id,
    Map<String, dynamic> state,
    Map<String, dynamic> p, {
    required bool active,
  }) async {
    if (p['operation'] != 'actions_result' && p['operation'] != 'error') {
      return null;
    }
    final request = p['request_id'] as String;
    final retained = state['pendingRequests']?[request];
    if (retained == null) return 'no_match';
    final current = active ? _activeTextAttempts[request] : null;
    final saved = current?.gatewayId == id
        ? (attempt: current!, attempting: true)
        : await repository.loadE2eTextOutboxReply(id, request);
    if (saved == null) return 'no_match';
    var attempt = saved.attempt;
    final originalHash = hex(
      await sha256(
        canonical({
          'kind': 'app_v3',
          'operation': 'actions',
          'request_id': request,
          'scope': state['appScope'],
          'body': _textAction(attempt),
          'preview': null,
        }),
      ),
    );
    // A retained request hash binds the original operation, scope and message.
    // Old epochs, unrelated operations and changed drafts cannot settle a send.
    if (retained['requestHash'] != originalHash ||
        retained['epoch'] != state['list']['body']['epoch']) {
      return 'no_match';
    }
    _requireBinding(id);
    final b = protocolMap(p['body']);
    if (p['operation'] == 'actions_result') {
      if (b['type'] != 'message_accepted' ||
          b['gatewayId'] != id ||
          b['channelId'] != attempt.rootChannelId ||
          b['conversationId'] != attempt.channelId ||
          b['messageId'] != attempt.clientMessageId) {
        return 'no_match';
      }
      await repository.finishOutboxAttempt(
        attempt,
        HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: b['messageId'] as String,
            eventId: b['eventId'] as String,
            sequence: b['sequence'] as int,
          ),
        ),
      );
      return active ? 'settled_active' : 'settled_orphaned';
    }
    if (!saved.attempting) {
      final pending = await repository.loadGatewayDeliverySnapshot(id);
      // Exclusions target the receipt's channel during recovery.
      final batch = await runZoned(
        () => repository.claimEligibleOutboxAttempts(
          id,
          maxAttempts: 1,
          excludedChannelIds: {
            for (final item in pending?.pendingItems ?? const [])
              if (item.channelId != attempt.channelId) item.channelId,
          },
        ),
        // The store claims only this row at this fence, or changes nothing.
        zoneValues: {#hermesOutboxReplyRecovery: attempt},
      );
      if (batch.attempts.isEmpty) return 'no_match';
      attempt = batch.attempts.single;
    }
    final refusal = HermesE2eRemoteRefusal(
      b['code'],
      operation: 'actions',
      requestId: request,
    );
    final settled = await repository.finishOutboxAttempt(
      attempt,
      refusal.isDeterministic
          ? const HermesOutboxOutcome.permanent(
              HermesOutboxReasonCode.remoteRejected,
            )
          : HermesOutboxOutcome.temporary(
              reasonCode: HermesOutboxReasonCode.networkUnavailable,
              retryAt: DateTime.now().add(const Duration(seconds: 30)),
            ),
    );
    if (!settled) return 'no_match';
    final outcome = refusal.isDeterministic ? 'failed' : 'refused';
    AppLogger.instance.event(
      LogEvents.apiHermesConnectDegraded,
      fields: {
        'stage': LogValue.token('outbox_reply'),
        'gateway': LogValue.ref(LogRef.gateway(id)),
        'reason': LogValue.token('remote_rejected'),
        'outboxSettlement': LogValue.token(outcome),
        'responseOperation': LogValue.token('error'),
        'errorRuntimeType': LogValue.errorType(refusal),
        'errorCode': LogValue.errorCode(refusal.errorCode),
        ...refusal.fields,
      },
    );
    return outcome;
  }

  Future<void> _sendPending(String id, HermesE2eGateway actor) async {
    final generation = gatewayGeneration(id);
    final secure = await actor.transport.protocol.store.readSnapshot();
    if (secure['deviceChange']?['candidate'] != null) {
      return runZoned(
        () => repository.observeEncryptedDeviceChangeHold(id),
        zoneValues: {
          #hermesEncryptedOutboxHoldIsCurrent: () =>
              !_closed &&
              generation != null &&
              identical(gatewayGeneration(id), generation),
        },
      );
    }
    final batch = await repository.claimEligibleOutboxAttempts(
      id,
      maxAttempts: 1,
    );
    for (final attempt in batch.attempts) {
      var request = attempt.clientMessageId.replaceAll('-', '');
      try {
        requireCurrent();
        if (await repository.loadOutboundMedia(attempt.localMessageId) !=
            null) {
          await _sendMedia(attempt, actor);
          continue;
        }
        if (attempt.rootChannelId == null) protocolFail('forbidden');
        request = await repository.e2eTextRequestId(attempt.clientMessageId);
        _activeTextAttempts[request] = attempt;
        final result = await actor.request(
          'actions',
          _textAction(attempt),
          requestId: request,
        );
        if (result['gatewayId'] != id ||
            result['conversationId'] != attempt.channelId ||
            result['channelId'] != attempt.rootChannelId ||
            result['messageId'] != attempt.clientMessageId) {
          protocolFail('forbidden');
        }
      } on HermesE2eDurableReplyFailure catch (error, stack) {
        Error.throwWithStackTrace(error.cause, stack);
      } on Object catch (error) {
        if (error is HermesBlobRateLimited && error.parked) {
          _reportLimitedSend(id, request, 'backoff', error);
          continue;
        }
        final mailboxFull =
            error is HermesMailboxCapacityException && !error.unavailable;
        final deterministic =
            error is HermesE2eRemoteRefusal && error.isDeterministic ||
            error is HermesE2eRequestConflict;
        final retryIn = error is HermesBlobRateLimited
            ? error.waitAtLeast(const Duration(seconds: 30))
            : Duration(
                seconds: mailboxFull
                    ? (30 * (1 << (attempt.retryCount - 1).clamp(0, 4))).clamp(
                        30,
                        300,
                      )
                    : 30,
              );
        final settled = await repository.finishOutboxAttempt(
          attempt,
          deterministic
              ? const HermesOutboxOutcome.permanent(
                  HermesOutboxReasonCode.remoteRejected,
                )
              : HermesOutboxOutcome.temporary(
                  reasonCode: mailboxFull
                      ? HermesOutboxReasonCode.mailboxFull
                      : error is HermesBlobRateLimited
                      ? HermesOutboxReasonCode.quota
                      : HermesOutboxReasonCode.networkUnavailable,
                  retryAt: DateTime.now().add(retryIn),
                ),
        );
        if (error is HermesBlobRateLimited) {
          final outcome = settled ? 'backoff' : 'already_settled';
          _reportLimitedSend(id, request, outcome, error);
          continue;
        }
        if (deterministic) {
          AppLogger.instance.event(
            LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('outbox_send'),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'reason': LogValue.token(
                error is HermesE2eRequestConflict
                    ? 'idempotency_conflict'
                    : 'remote_rejected',
              ),
              'requestId': LogValue.ref(LogRef.opaque(request)),
              'outboxSettlement': LogValue.token(
                settled ||
                        error is HermesE2eRemoteRefusal && error.durablySettled
                    ? 'failed'
                    : 'already_settled',
              ),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                (error as LoggableError).errorCode,
              ),
              ...error.fields,
            },
          );
          continue;
        }
        rethrow;
      } finally {
        _activeTextAttempts.remove(request);
      }
    }
  }

  /// Only this file waits. The reader stays open and later sends keep their
  /// own turns, so a refused piece is never reported as offline.
  void _reportLimitedSend(
    String id,
    String request,
    String settlement,
    HermesBlobRateLimited error,
  ) => AppLogger.instance.event(
    LogEvents.apiHermesConnectDegraded,
    fields: {
      'stage': LogValue.token('outbox_send'),
      'gateway': LogValue.ref(LogRef.gateway(id)),
      'reason': LogValue.token('blob_rate_limited'),
      'requestId': LogValue.ref(LogRef.opaque(request)),
      'outboxSettlement': LogValue.token(settlement),
      if (error.retryAfter case final wait?)
        'retryAfterMs': LogValue.count(wait.inMilliseconds),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(error.errorCode),
    },
  );
}
