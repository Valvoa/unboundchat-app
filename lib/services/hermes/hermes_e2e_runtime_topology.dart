// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension HermesE2eConversationPreparation on HermesE2eRuntime {
  /// A reachable actor may have opened before its root snapshot was available.
  /// Join simultaneous first sends and refresh admission before saving a draft.
  Future<void> prepareConversation(String id) {
    final active = _conversationPreparations[id];
    if (active != null) return active;
    late final Future<void> work;
    work = _prepareConversation(id).whenComplete(() {
      if (identical(_conversationPreparations[id], work)) {
        _conversationPreparations.remove(id);
      }
    });
    _conversationPreparations[id] = work;
    return work;
  }

  Future<void> _prepareConversation(String id) async {
    final watch = Stopwatch()..start();
    var stage = 'encrypted_admission';
    void record(LogEvent event, {Object? error}) {
      AppLogger.instance.event(
        event,
        fields: {
          'gatewayId': LogValue.ref(LogRef.gateway(id)),
          'stage': LogValue.token(stage),
          'qualifiedRootAvailable': LogValue.flag(
            repository.hasUsableConversationRoot(id),
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          if (error != null) ...{
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.agentChatCreationFailed,
            ),
            'reason': LogValue.token(hermesCreationFailureReason(error)),
          },
        },
      );
    }

    record(LogEvents.apiHermesRootBootstrapStarted);
    try {
      _requireBinding(id);
      final opening = gateway(id);
      final actor = await opening;
      void current() {
        _requireBinding(id);
        if (!identical(_gateways[id], opening)) {
          throw StateError('conversation_owner_changed');
        }
      }

      current();
      if (!repository.hasUsableConversationRoot(id)) {
        stage = 'encrypted_refresh_topology';
        record(LogEvents.apiHermesPathObserved);
        await _refreshConversations(id, actor.transport.protocol.store, actor);
        current();
      }
      if (!repository.hasUsableConversationRoot(id)) {
        throw StateError('conversation_threads_unavailable');
      }
      stage = 'ready';
      record(LogEvents.apiHermesRootBootstrapOk);
    } on Object catch (error) {
      record(
        asyncFailureIsTimeout(error)
            ? LogEvents.apiHermesRootBootstrapTimedOut
            : LogEvents.apiHermesRootBootstrapFailed,
        error: error,
      );
      rethrow;
    }
  }

  /// Recipient admission is session state. Rebuild it after every open rather
  /// than relying on the connector to repeat an old unsolicited snapshot.
  Future<Map<String, int>> _refreshConversations(
    String id,
    SecureProtocolStore store,
    HermesE2eGateway actor,
  ) async {
    final state = await store.readSnapshot();
    final scope = protocolMap(state['appScope']);
    var after = 0;
    int? revision;
    final rows = <dynamic>[];
    for (var page = 0; page < 32; page++) {
      final body = await actor.request('conversations', {
        'query': {
          'protocolVersion': 3,
          'accept': hermesRelaySupportedCapabilities
              .map((c) => c.wireName)
              .join(','),
          ...scope,
          'after': after,
          'limit': 100,
          'topologyRevision': ?revision,
        },
      });
      revision ??= body['topologyRevision'] as int;
      if (body['topologyRevision'] != revision) {
        protocolFail('revision_conflict');
      }
      rows.addAll(body['conversations'] as List);
      final next = body['nextAfter'];
      if (next == null) {
        await _apply(
          id,
          store,
          {
            'operation': 'conversations_result',
            'body': {...body, 'conversations': rows},
          },
          actor.transport,
          completeConversations: true,
        );
        return {
          for (final row in rows)
            row['conversationId'] as String: row['revision'] as int,
        };
      }
      if (next is! int || next <= after) protocolFail('invalid_shape');
      after = next;
    }
    protocolFail('limit_exceeded');
  }
}
