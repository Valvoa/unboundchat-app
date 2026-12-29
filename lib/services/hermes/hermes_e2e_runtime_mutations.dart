// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension HermesE2eConversationMutations on HermesE2eRuntime {
  /// Runs the existing durable rename/delete journal through encrypted requests.
  Future<void> flushConversationMutations(String id) async {
    final deferred = <int>{};
    for (final row in await repository.pendingConversationMutations(id)) {
      requireCurrent();
      if (deferred.contains(row.conversationId)) continue;
      // The durable fence and timestamp retain bounded backoff across restart.
      // Unknown remains unknown: elapsed time cannot prove a remote refusal.
      final retrySeconds = 30 * (1 << row.attemptFence.clamp(0, 4));
      if (row.lastOutcome == 'unknown' &&
          row.attemptFence > 0 &&
          DateTime.now().isBefore(
            row.updatedAt.add(Duration(seconds: retrySeconds)),
          )) {
        deferred.add(row.conversationId);
        continue;
      }
      if (row.stage == 'commandPending') {
        await repository.resumeConversationTitle(row.clientActionId);
        continue;
      }
      final attempt = await repository.claimConversationMutation(
        row.clientActionId,
      );
      if (attempt == null) {
        continue;
      }
      final address = await repository.conversationMutationAddress(
        row.conversationId,
      );
      if (address == null) {
        protocolFail('forbidden');
      }
      final deleting = attempt.kind == 'delete';
      try {
        final actor = await gateway(id);
        await actor.request(
          deleting ? 'delete_conversation' : 'patch_conversation',
          {
            'conversationId': address.remoteConversationId,
            'request': {
              'channelId': address.rootChannelId,
              'clientActionId': attempt.clientActionId,
              'expectedRevision': attempt.expectedRevision,
              if (!deleting)
                'title': protocolMap(jsonDecode(attempt.payload))['title'],
            },
          },
          requestId: attempt.clientActionId.replaceAll('-', ''),
          resultOwner: {'attemptFence': attempt.attemptFence},
        );
        if (!deleting) {
          await repository.resumeConversationTitle(attempt.clientActionId);
        }
      } on HermesE2eDurableReplyFailure catch (error, stack) {
        Error.throwWithStackTrace(error.cause, stack);
      } on Object catch (error) {
        final refused =
            error is HermesE2eRemoteRefusal &&
                (error.connectorCode == 'revision_conflict' ||
                    error.isDeterministic) ||
            error is HermesE2eRequestConflict;
        // An authenticated refusal has already crossed the Drift fence.
        if (error is! HermesE2eRemoteRefusal) {
          await repository.finishConversationMutation(
            attempt,
            outcome: refused
                ? HermesConversationOutcome.rejected
                : HermesConversationOutcome.unknown,
          );
        }
        if (!refused) deferred.add(row.conversationId);
        int? actualRevision;
        try {
          // The gateway closes its reader on transient/refenced errors. Drop only
          // that actor, retaining the partition owner and durable text outbox.
          if (error is! HermesE2eRemoteRefusal || !error.isDeterministic) {
            _changeGatewayGeneration(id);
            final old = _gateways.remove(id);
            if (old != null) await (await old).close();
          }
          if (refused) {
            _conversationRefreshes[id] = _conversationRefreshNow();
            final revisions = await _refreshMutationConversations(id);
            actualRevision = revisions?[address.remoteConversationId];
          }
        } finally {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('conversation_mutation'),
              'reason': LogValue.token(e2eFailureReason(error)),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'state': LogValue.token(refused ? 'not_confirmed' : 'unknown'),
              'expectedRevision': LogValue.count(attempt.expectedRevision),
              if (actualRevision != null)
                'actualRevision': LogValue.count(actualRevision),
              'attemptCount': LogValue.count(attempt.attemptFence),
              if (!refused)
                'retryDelaySeconds': LogValue.count(
                  30 * (1 << attempt.attemptFence.clamp(0, 4)),
                ),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.asyncReadFailed,
              ),
              ...connectorRefusalFields(error),
            },
          );
        }
      }
    }
  }

  Future<HermesE2eReplyDisposition> _commitMutationReply(
    String id,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply,
    void Function() requireBinding,
  ) async {
    final body = protocolMap(owner['body']);
    final request = protocolMap(body['request']);
    final actionId = request['clientActionId'];
    final fence = owner['fence']['attemptFence'];
    final rows = (await repository.pendingConversationMutations(id)).where(
      (row) =>
          row.clientActionId == actionId &&
          row.attemptFence == fence &&
          row.lastOutcome == 'unknown' &&
          row.stage == 'metadataPending',
    );
    // Terminal rows and owners whose fences changed have no remaining effect.
    if (rows.isEmpty) return HermesE2eReplyDisposition.obsolete;
    final row = rows.single;
    final address = await repository.conversationMutationAddress(
      row.conversationId,
    );
    final operation = row.kind == 'delete'
        ? 'delete_conversation'
        : 'patch_conversation';
    if (row.expectedRevision != request['expectedRevision'] ||
        operation != owner['operation'] ||
        address == null ||
        address.gatewayId != id ||
        address.rootChannelId != request['channelId'] ||
        address.remoteConversationId != body['conversationId'] ||
        row.clientActionId.replaceAll('-', '') != reply['request_id'] ||
        row.kind == 'rename' &&
            protocolMap(jsonDecode(row.payload))['title'] != request['title']) {
      return HermesE2eReplyDisposition.mismatch;
    }

    final response = protocolMap(reply['body']);
    if (reply['operation'] == 'error') {
      final refusal = HermesE2eRemoteRefusal(
        response['code'],
        operation: operation,
        requestId: reply['request_id'] as String,
      );
      final rejected =
          refusal.connectorCode == 'revision_conflict' ||
          refusal.isDeterministic;
      requireBinding();
      final committed = await repository.finishConversationMutation(
        row,
        outcome: rejected
            ? HermesConversationOutcome.rejected
            : HermesConversationOutcome.unknown,
      );
      if (committed && rejected) {
        _conversationRefreshes[id] = _conversationRefreshNow();
      }
      return committed
          ? HermesE2eReplyDisposition.committed
          : HermesE2eReplyDisposition.obsolete;
    }
    final descriptor = HermesRelayV3ConversationDescriptor.fromJson(response);
    final snapshot = hermesConversationSnapshotEntry(descriptor);
    if (descriptor.gatewayId != id ||
        descriptor.channelId != address.rootChannelId ||
        descriptor.conversationId != address.remoteConversationId ||
        descriptor.revision <= row.expectedRevision ||
        snapshot.deleted != (operation == 'delete_conversation')) {
      return HermesE2eReplyDisposition.mismatch;
    }
    requireBinding();
    final committed = await repository.finishConversationMutation(
      row,
      outcome: HermesConversationOutcome.accepted,
      descriptor: snapshot,
    );
    return committed
        ? HermesE2eReplyDisposition.committed
        : HermesE2eReplyDisposition.obsolete;
  }

  /// Text has already progressed when retrying this independent descriptor read.
  /// Topology hints use the same bounded requests and backoff as mutations.
  Future<Map<String, int>?> _refreshMutationConversations(String id) async {
    final retryAt = _conversationRefreshes[id];
    if (retryAt == null || _conversationRefreshNow().isBefore(retryAt)) {
      return null;
    }
    final hint = _conversationHints[id];
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHermesConversationRefreshStarted,
      fields: {'gateway': LogValue.ref(LogRef.gateway(id))},
    );
    try {
      final actor = await gateway(id);
      final revisions = await _refreshConversations(
        id,
        actor.transport.protocol.store,
        actor,
      );
      // A hint received while paging may describe a still newer snapshot.
      if (_conversationHints[id] == hint) {
        _conversationRefreshes.remove(id);
        _conversationHints.remove(id);
      } else {
        _conversationRefreshes[id] = _conversationRefreshNow();
      }
      AppLogger.instance.event(
        LogEvents.apiHermesConversationRefreshOk,
        fields: {
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'count': LogValue.count(revisions.length),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return revisions;
    } on Object catch (error) {
      _conversationRefreshes[id] = _conversationRefreshNow().add(
        const Duration(seconds: 30),
      );
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConversationRefreshTimedOut
            : LogEvents.apiHermesConversationRefreshFailed,
        fields: {
          'stage': LogValue.token('mutation_refresh'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'reason': LogValue.token(e2eFailureReason(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.asyncReadFailed,
          ),
          ...connectorRefusalFields(error),
        },
      );
      return null;
    }
  }
}
