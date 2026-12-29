// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension _HermesE2eMembership on HermesE2eRuntime {
  Future<void> _readmitReplacements(Map<String, dynamic> routes) async {
    for (final id in routes.keys) {
      final retired = _stoppedStores[id];
      if (!_stopped.contains(id) ||
          retired == null ||
          retired.isCurrentGeneration) {
        continue;
      }
      // Replacement fences every old protected handle before installing new
      // keys. A route publication alone must never undo a local removal.
      await _stopping[id];
      final store = SecureProtocolStore(
        identity: identity,
        binding: id,
        requireCurrent: requireCurrent,
      );
      try {
        final state = (await store.readRecord()).snapshot;
        if (state?['mode'] != 'e2e_v1' ||
            state?['mailboxRemoved'] == true ||
            state?['agentRemovalPending'] == true ||
            state?['mailbox']?['url'] != routes[id]['url'] ||
            state?['mailbox']?['routing'] != routes[id]['routing']) {
          AppLogger.instance.event(
            LogEvents.apiHermesPathObserved,
            fields: {
              'stage': LogValue.token('binding_readmission'),
              'state': LogValue.token('awaiting_install'),
              'gateway': LogValue.ref(LogRef.gateway(id)),
            },
          );
          continue;
        }
        await store.requireAddCodeAdmission(state!);
        requireCurrent();
        if (_closed) protocolFail('forbidden');
        if (!store.isCurrentGeneration ||
            !identical(_stoppedStores[id], retired)) {
          continue;
        }
        _stopped.remove(id);
        _stoppedStores.remove(id);
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('binding_readmission'),
            'state': LogValue.token('ok'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
          },
        );
      } on Object catch (error) {
        e2eConnectDegraded('binding_readmission', error, id);
        rethrow;
      }
    }
  }
}

extension HermesE2eRuntimeDevices on HermesE2eRuntime {
  /// The screen sees fingerprints and bounded outcomes through a feature port.
  E2eDeviceActions devices(String id) => _membership.devices(id);

  /// The leaving endpoint asks only for itself; the owner still signs removal.
  Future<String> requestMembershipLeave(String id) =>
      _membership.requestMembershipLeave(id);

  /// A rotation is confirmed only by the connector's first new-epoch result.
  Future<void> commitMembership(String id, Map<String, dynamic> body) async {
    if (!_membershipCommitting.add(id)) protocolFail('work_busy');
    _cancelQueuedBindingTick(id);
    var active = true;
    Future<void> discard() async {
      _changeGatewayGeneration(id);
      final pending = _gateways.remove(id);
      if (pending == null) return;
      try {
        await (await pending).close();
      } on Object catch (error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiHermesConnectTimedOut
              : LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('membership_discard'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            'reason': LogValue.token(e2eFailureReason(error)),
            ...connectorRefusalFields(error),
          },
        );
      }
    }

    try {
      await _membership.membershipPhase(id, 'membership_tick_join', () async {
        await _bindingTicks[id];
      });
      final target = hex(await sha256(canonical(body['list'])));
      // A tick or restart can retire the preparing reader after the candidate
      // is saved. Bootstrap then fences ordinary negotiation on that candidate.
      // Journal its exact commit first so bootstrap's poll can flush it.
      await _membership.membershipPhase(
        id,
        'membership_commit_queue',
        () => _membership.queueMembershipCommit(id, body),
      );
      final proofStore = SecureProtocolStore(
        identity: identity,
        binding: id,
        requireCurrent: () => _requireBinding(id),
      );
      Future<HermesE2eGateway?> openOrConfirmed() async {
        final confirmed = Completer<HermesE2eGateway?>();
        // Subscribe before reading: a connector-authenticated scope may arrive
        // during bootstrap, before optional runtime initialization completes.
        Future<void> inspect() async {
          try {
            final state = await proofStore.readSnapshot();
            if (active &&
                proofStore.isCurrentGeneration &&
                state['listHash'] == target &&
                state['membershipConfirmed'] == target &&
                !confirmed.isCompleted) {
              confirmed.complete(null);
            }
          } on Object catch (error, stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.apiHermesConnectTimedOut
                  : LogEvents.apiHermesConnectDegraded,
              fields: {
                'stage': LogValue.token('membership_proof'),
                'gateway': LogValue.ref(LogRef.gateway(id)),
                'reason': LogValue.token(e2eFailureReason(error)),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
            );
            if (!confirmed.isCompleted) confirmed.completeError(error, stack);
          }
        }

        final changes = proofStore.changes.listen((_) => unawaited(inspect()));
        try {
          final opening = gateway(id);
          unawaited(inspect());
          return await Future.any([opening, confirmed.future]);
        } finally {
          await changes.cancel();
        }
      }

      try {
        final actor = await openOrConfirmed();
        if (actor == null) return;
        final pending = await actor.transport.protocol.store.readSnapshot();
        if (pending['addAuto']?['owner'] == true &&
                pending['addAuto']?['approval'] != null &&
                pending['addAuto']?['pairId'] ==
                    pending['deviceChange']?['pairId'] &&
                pending['deviceChange']?['pairId'] != null ||
            actor.addCodeOwnerPassSupported &&
                pending['addCode']?['approval'] != null &&
                pending['deviceChange']?['pairId'] != null) {
          // The connector sends the signed winning receipt before retiring
          // predecessor admission. Give the existing reader that delivery
          // before discarding it; the consent service still verifies the whole
          // receipt and list independently of runtime reconnect completion.
          await actor.flushAddCodeCommit(
            pending['deviceChange']['pairId'] as String,
          );
        } else {
          await actor.transport.flush();
        }
      } on Object catch (error) {
        // Publish can succeed before its receipt is lost. Reconnect through
        // the signed chain instead of leaving a durable revoke fence behind.
        trustedAddEvent('membership_unknown', error: error, binding: id);
      }
      await discard();
      final work = () async {
        while (active) {
          requireCurrent();
          if (_closed) protocolFail('forbidden');
          try {
            final next = await openOrConfirmed();
            if (next == null) return;
            await next.poll();
            final state = await next.transport.protocol.store.readSnapshot();
            if (state['listHash'] == target &&
                state['membershipConfirmed'] == target) {
              return;
            }
          } on Object catch (error) {
            // Register fences every old-epoch socket. Reconnect through the
            // signed chain; the saved commit keeps its exact retry identity.
            if (!(error is SocketException ||
                error is WebSocketException ||
                error is FormatException &&
                    const {
                      'mailbox_unavailable',
                      'revision_conflict',
                      'stale_epoch',
                    }.contains(error.message))) {
              rethrow;
            }
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.apiHermesConnectTimedOut
                  : LogEvents.apiHermesConnectDegraded,
              fields: {
                'stage': LogValue.token('membership_reconnect'),
                'gateway': LogValue.ref(LogRef.gateway(id)),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
                'reason': LogValue.token(e2eFailureReason(error)),
                ...connectorRefusalFields(error),
              },
            );
          }
          await discard();
          if (active) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
        }
      }();
      try {
        await bounded(
          work,
          within: const Duration(seconds: 20),
          onTimeout: LogEvents.apiHermesConnectTimedOut,
        );
      } on TimeoutException {
        active = false;
        await discard();
        try {
          await work;
        } on Object catch (error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('membership_timeout_join'),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              'reason': LogValue.token(e2eFailureReason(error)),
              ...connectorRefusalFields(error),
            },
          );
        }
        rethrow;
      }
    } finally {
      active = false;
      _membershipCommitting.remove(id);
    }
  }
}
