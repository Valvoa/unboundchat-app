// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

extension HermesRelayRootBootstrap on HermesRelaySession {
  /// The relay serializes root creation; this owner joins local simultaneous
  /// sends and refreshes qualified admission before any draft transaction.
  Future<void> prepareConversation(String gatewayId) {
    final active = _rootBootstrapWork[gatewayId];
    if (active != null) return active;
    late final Future<void> work;
    work = _trackOwnedWork(_prepareConversation(gatewayId)).whenComplete(() {
      if (identical(_rootBootstrapWork[gatewayId], work)) {
        _rootBootstrapWork.remove(gatewayId);
      }
    });
    _rootBootstrapWork[gatewayId] = work;
    return work;
  }

  Future<void> _prepareConversation(String gatewayId) async {
    final watch = Stopwatch()..start();
    var stage = 'admission';
    final repository = _conversations;
    void record(LogEvent event, {Object? error}) {
      AppLogger.instance.event(
        event,
        fields: {
          'gatewayId': LogValue.ref(LogRef.gateway(gatewayId)),
          'stage': LogValue.token(stage),
          'qualifiedRootAvailable': LogValue.flag(
            repository != null &&
                repository.hasUsableConversationRoot(gatewayId),
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          if (error != null) ...{
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.agentChatCreationFailed,
            ),
            'reason': LogValue.token(
              error is HermesRelayTransportException
                  ? error.code?.name ?? error.failure.name
                  : hermesCreationFailureReason(error),
            ),
            if (error is HermesRelayTransportException) ...{
              if (error.statusCode != null)
                'statusCode': LogValue.number(error.statusCode!),
            },
          },
        },
      );
    }

    record(LogEvents.apiHermesRootBootstrapStarted);
    try {
      _verifyIdentity();
      var state = _gateways[gatewayId];
      if (!usesConversationThreads) {
        throw StateError('conversation_threads_unavailable');
      }
      if (repository == null) {
        throw StateError('conversation_storage_unavailable');
      }
      if (state == null || state.retired) {
        // A failed channel read leaves a listed gateway out of the session
        // until a later topology pass; reconcile once before refusing.
        stage = 'reconcile_topology';
        record(LogEvents.apiHermesPathObserved);
        await _nudgeTopology();
        _verifyIdentity();
        state = _gateways[gatewayId];
        if (state == null || state.retired) {
          throw StateError('conversation_unavailable');
        }
        stage = 'admission';
      }
      if (!state.recoveryReady || _conversationScope(state) == null) {
        throw StateError('conversation_recipient_unavailable');
      }
      if (!repository.hasUsableConversationRoot(gatewayId)) {
        final relay = _relay;
        if (relay is! HermesRelayRootBootstrapTransport) {
          throw StateError('conversation_threads_unavailable');
        }
        stage = 'ensure_root';
        record(LogEvents.apiHermesPathObserved);
        await (relay as HermesRelayRootBootstrapTransport).ensureUsableRoot(
          gatewayId,
        );
        _verifyIdentity();
        if (_disposed ||
            state.retired ||
            !identical(_gateways[gatewayId], state)) {
          throw StateError('conversation_owner_changed');
        }
        stage = 'refresh_topology';
        record(LogEvents.apiHermesPathObserved);
        await _nudgeTopology();
        _verifyIdentity();
        if (_disposed || !repository.hasUsableConversationRoot(gatewayId)) {
          throw StateError('conversation_threads_unavailable');
        }
      }
      stage = 'ready';
      record(LogEvents.apiHermesRootBootstrapOk);
    } catch (error) {
      record(
        asyncFailureIsTimeout(error)
            ? LogEvents.apiHermesRootBootstrapTimedOut
            : LogEvents.apiHermesRootBootstrapFailed,
        error: error,
      );
      rethrow;
    }
  }
}
