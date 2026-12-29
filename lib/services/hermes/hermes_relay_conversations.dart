// SPDX-License-Identifier: MIT
part of 'hermes_relay_client.dart';

/// One frozen recipient profile for all pages and mutations in a request.
final class HermesRelayConversationScope {
  const HermesRelayConversationScope({
    required this.gatewayId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.protocol,
  });
  final String gatewayId;
  final String deviceId;
  final String deviceGeneration;
  final int capabilityRevision;
  final HermesRelayProtocolDescriptor protocol;

  Map<String, String> query() {
    if (protocol.protocolVersion != 3 ||
        !protocol.supports(HermesRelayProtocolCapability.conversationThreads)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return {
      'protocolVersion': '3',
      'accept': protocol.capabilities.map((c) => c.wireName).join(','),
      'deviceId': _canonicalUuid(deviceId),
      'deviceGeneration': _canonicalUuid(deviceGeneration),
      'capabilityRevision': '${_nonNegativeSafeInt(capabilityRevision)}',
    };
  }
}

/// Conversation calls share the same authenticated HTTP and lifecycle owner.
abstract interface class HermesRelayConversationTransport {
  Future<HermesRelayAcknowledgementV2> acknowledgeConversations(
    HermesRelayConversationScope scope,
    int throughCursor,
  );
  Future<HermesConversationSnapshot> listConversations(
    HermesRelayConversationScope scope,
  );

  /// [deleteGuard] can stop a DELETE just before it leaves; PATCH skips it.
  Future<HermesConversationSnapshotEntry> mutateConversation(
    HermesRelayConversationScope scope, {
    required HermesConversationAddress address,
    required String clientActionId,
    required int expectedRevision,
    required bool delete,
    String? title,
    void Function(String clientActionId)? deleteGuard,
  });
}

mixin _HermesRelayConversationClientMixin
    implements HermesRelayConversationTransport {
  Future<Object?> _request(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    void Function()? guard,
  });
  Uri _uri(List<String> suffix, {Map<String, String>? query});

  @override
  Future<HermesRelayAcknowledgementV2> acknowledgeConversations(
    HermesRelayConversationScope scope,
    int throughCursor,
  ) async {
    final result = _object(
      await _request(
        'POST',
        _uri([
          'v1',
          'relay',
          'gateways',
          _id(scope.gatewayId),
          'devices',
          _canonicalUuid(scope.deviceId),
          'ack',
        ], query: scope.query()),
        data: {'throughCursor': throughCursor},
      ),
    );
    HermesRelayV3AckResult.fromJson(result);
    return HermesRelayAcknowledgementV2.fromJson(
      result,
      expectedDeviceGeneration: scope.deviceGeneration,
      expectedThroughCursor: throughCursor,
    );
  }

  @override
  Future<HermesConversationSnapshot> listConversations(
    HermesRelayConversationScope scope,
  ) async {
    // A topology change discards every page; no partial list escapes this call.
    for (var restart = 0; restart < 3; restart++) {
      final entries = <HermesConversationSnapshotEntry>[];
      final ids = <String>{};
      int? after;
      int? revision;
      try {
        do {
          final page = HermesRelayV3ConversationListPage.fromJson(
            _object(
              await _request(
                'GET',
                _uri(
                  [
                    'v1',
                    'relay',
                    'gateways',
                    _id(scope.gatewayId),
                    'conversations',
                  ],
                  query: {
                    ...scope.query(),
                    'after': '${after ?? 0}',
                    if (revision != null) 'topologyRevision': '$revision',
                    'limit': '100',
                  },
                ),
              ),
            ),
          );
          if (page.deviceGeneration != scope.deviceGeneration ||
              page.capabilityRevision != scope.capabilityRevision ||
              revision != null && revision != page.topologyRevision) {
            throw const HermesRelayWireException(
              HermesRelayWireFailure.invalidId,
            );
          }
          revision = page.topologyRevision;
          for (final descriptor in page.conversations) {
            if (descriptor.gatewayId != scope.gatewayId ||
                !ids.add(descriptor.conversationId)) {
              throw const HermesRelayWireException(
                HermesRelayWireFailure.invalidId,
              );
            }
            entries.add(hermesConversationSnapshotEntry(descriptor));
          }
          if (entries.length > hermesMaximumKnownConversationIdentities ||
              page.nextAfter != null && page.nextAfter! <= (after ?? -1)) {
            throw const HermesRelayWireException(
              HermesRelayWireFailure.invalidSequence,
            );
          }
          after = page.nextAfter;
        } while (after != null);
        return HermesConversationSnapshot(
          gatewayId: scope.gatewayId,
          deviceGeneration: scope.deviceGeneration,
          capabilityRevision: scope.capabilityRevision,
          topologyRevision: revision,
          conversations: entries,
        );
      } on HermesRelayTransportException catch (error) {
        if (error.statusCode != 409 ||
            error.code != HermesRelayErrorCode.topologyChanged) {
          rethrow;
        }
        // The caller sees an honest transient outcome if the bounded restarts run out.
      }
    }
    throw const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 409,
      code: HermesRelayErrorCode.topologyChanged,
    );
  }

  @override
  Future<HermesConversationSnapshotEntry> mutateConversation(
    HermesRelayConversationScope scope, {
    required HermesConversationAddress address,
    required String clientActionId,
    required int expectedRevision,
    required bool delete,
    String? title,
    void Function(String clientActionId)? deleteGuard,
  }) async {
    if (address.gatewayId != scope.gatewayId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    final payload = delete
        ? HermesRelayV3DeleteConversationRequest(
            channelId: address.rootChannelId,
            clientActionId: clientActionId,
            expectedRevision: expectedRevision,
          ).toJson()
        : HermesRelayV3PatchConversationRequest(
            channelId: address.rootChannelId,
            clientActionId: clientActionId,
            expectedRevision: expectedRevision,
            title: title,
          ).toJson();
    final elapsed = Stopwatch()..start();
    final descriptor = HermesRelayV3ConversationDescriptor.fromJson(
      _object(
        await _request(
          delete ? 'DELETE' : 'PATCH',
          _uri([
            'v1',
            'relay',
            'gateways',
            _id(scope.gatewayId),
            'conversations',
            _canonicalUuid(address.remoteConversationId),
          ], query: scope.query()),
          data: payload,
          guard: delete ? () => deleteGuard?.call(clientActionId) : null,
        ),
      ),
    );
    final lifecycleMismatch = (descriptor.lifecycle == 'deleted') != delete;
    if (descriptor.gatewayId != address.gatewayId ||
        descriptor.channelId != address.rootChannelId ||
        descriptor.conversationId != address.remoteConversationId ||
        descriptor.revision <= expectedRevision ||
        lifecycleMismatch) {
      const error = HermesRelayWireException(HermesRelayWireFailure.invalidId);
      if (lifecycleMismatch) {
        AppLogger.instance.event(
          LogEvents.syncHermesSessionDegraded,
          fields: {
            'wireFault': LogValue.name(error.failure),
            'errorCode': LogValue.errorCode(error.errorCode),
            'requestStage': LogValue.token('response_validation'),
            'operation': LogValue.token('conversation_mutation_response'),
            'reason': LogValue.token('descriptor_lifecycle_mismatch'),
            'method': LogValue.token(delete ? 'delete' : 'patch'),
            'actionRef': LogValue.ref(LogRef.uuid(clientActionId)),
            'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          },
        );
      }
      throw error;
    }
    return hermesConversationSnapshotEntry(descriptor);
  }
}
