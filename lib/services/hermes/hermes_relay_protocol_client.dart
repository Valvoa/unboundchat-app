// SPDX-License-Identifier: MIT
part of 'hermes_relay_client.dart';

mixin _HermesRelayProtocolClientMixin
    implements HermesRelayVersionedTransport, HermesRelayRichTransport {
  HermesRelayAuthSession get _auth;

  Future<Object?> _request(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
  });

  Future<Object?> _requestEventPage(String method, Uri uri);

  Future<T> _richRequest<T>(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    required T Function(Object? response) validateResponse,
  });

  Uri _uri(List<String> suffix, {Map<String, String>? query});

  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 3,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async {
    if (maximumVersion < 1 || maximumVersion > 9007199254740991) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    final offeredCapabilities = Set<HermesRelayProtocolCapability>.unmodifiable(
      HermesRelayProtocolCapability.values.where(
        (capability) => acceptedCapabilities.contains(capability),
      ),
    );
    final accept = offeredCapabilities
        .map((capability) => capability.wireName)
        .join(',');
    Object? response;
    try {
      response = await _request(
        'GET',
        _uri(
          const ['v1', 'relay', 'protocol'],
          query: {'maxVersion': '$maximumVersion', 'accept': accept},
        ),
      );
    } on HermesRelayTransportException catch (error) {
      if (error.failure == HermesRelayTransportFailure.remoteRejected &&
          error.statusCode == 404) {
        _auth.verifyIdentity();
        return HermesRelayProtocolDescriptor.legacyV1();
      }
      rethrow;
    }
    final descriptor = HermesRelayProtocolDescriptor.fromJson(
      _object(response),
      acceptedCapabilities: offeredCapabilities,
    );
    if (descriptor.protocolVersion > maximumVersion) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    return descriptor;
  }

  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    final accept = _v2CapabilityOffer(protocol);
    final device = HermesRelayVersionedDevice.fromJson(
      _object(
        await _request(
          'POST',
          _uri(
            ['v1', 'relay', 'gateways', _id(gatewayId), 'devices'],
            query: {
              'protocolVersion': '${protocol.protocolVersion}',
              'accept': accept,
            },
          ),
          data: {'deviceId': _id(deviceId)},
        ),
      ),
    );
    if (device.deviceId != deviceId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return device;
  }

  @override
  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  }) async {
    final hasProfile =
        deviceId != null &&
        deviceGeneration != null &&
        capabilityRevision != null;
    if (protocol.protocolVersion == 3 && !hasProfile) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    if (!hasProfile &&
        (deviceId != null ||
            deviceGeneration != null ||
            capabilityRevision != null)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    if (capabilityRevision != null) _nonNegativeSafeInt(capabilityRevision);
    final accept = _v2CapabilityOffer(protocol);
    final accepted = HermesRelayMessageAccepted.fromJson(
      _object(
        await _request(
          'POST',
          _uri(
            ['v1', 'relay', 'gateways', _id(gatewayId), 'actions'],
            query: {
              'protocolVersion': '${protocol.protocolVersion}',
              'accept': accept,
              if (hasProfile) ...{
                'deviceId': _id(deviceId),
                'deviceGeneration': _id(deviceGeneration),
                'capabilityRevision': '$capabilityRevision',
              },
            },
          ),
          data: {
            'type': 'send_text',
            'channelId': protocol.protocolVersion == 3
                ? _canonicalUuid(action.channelId)
                : _id(action.channelId),
            if (protocol.protocolVersion == 3)
              'conversationId': _canonicalUuid(action.conversationId),
            'clientMessageId': protocol.protocolVersion == 3
                ? _canonicalUuid(action.clientMessageId)
                : _id(action.clientMessageId),
            'text': _text(action.text),
          },
        ),
      ),
    );
    if (accepted.gatewayId != gatewayId ||
        accepted.channelId != action.channelId ||
        accepted.conversationId != action.conversationId ||
        accepted.messageId != action.clientMessageId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return accepted;
  }

  @override
  Future<HermesRelayQualifiedTopology> listQualifiedChannels({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    _nonNegativeSafeInt(capabilityRevision);
    if (!protocol.supports(HermesRelayProtocolCapability.linkedThreads)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return _richRequest<HermesRelayQualifiedTopology>(
      'GET',
      _uri(
        ['v1', 'relay', 'gateways', _id(gatewayId), 'channels'],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
          'deviceId': _canonicalUuid(deviceId),
          'deviceGeneration': _canonicalUuid(deviceGeneration),
          'capabilityRevision': '$capabilityRevision',
        },
      ),
      validateResponse: (response) => HermesRelayQualifiedTopology.fromJson(
        _object(response),
        expectedGatewayId: gatewayId,
        expectedDeviceGeneration: deviceGeneration,
        expectedCapabilityRevision: capabilityRevision,
      ),
    );
  }

  @override
  Future<HermesRelayCapabilityProfile> getCapabilityProfile({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    final profile = await _richRequest<HermesRelayCapabilityProfile>(
      'GET',
      _uri(
        [
          'v1',
          'relay',
          'gateways',
          _id(gatewayId),
          'devices',
          _id(deviceId),
          'capability-profile',
        ],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
          'deviceGeneration': _id(deviceGeneration),
        },
      ),
      validateResponse: (response) {
        final profile = HermesRelayCapabilityProfile.fromJson(
          _object(response),
        );
        validateHermesCapabilityProfileIdentity(
          profile: profile,
          expectedDeviceId: deviceId,
          expectedDeviceGeneration: deviceGeneration,
          protocol: protocol,
        );
        return profile;
      },
    );
    return profile;
  }

  @override
  Future<HermesRelayCapabilityProfileUpdate> putCapabilityProfile({
    required String gatewayId,
    required HermesRelayCapabilityProfileMutation mutation,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    _nonNegativeSafeInt(mutation.expectedRevision);
    _validateRequestedOptionalCapabilities(mutation.capabilities, protocol);
    validateHermesCapabilityProfileIdentity(
      profile: mutation.currentProfile,
      expectedDeviceId: mutation.deviceId,
      expectedDeviceGeneration: mutation.deviceGeneration,
      protocol: protocol,
    );
    final result = await _richRequest<HermesRelayCapabilityProfileUpdate>(
      'PUT',
      _uri(
        [
          'v1',
          'relay',
          'gateways',
          _id(gatewayId),
          'devices',
          _id(mutation.deviceId),
          'capability-profile',
        ],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
        },
      ),
      data: {
        'deviceGeneration': _id(mutation.deviceGeneration),
        'expectedRevision': mutation.expectedRevision,
        'capabilities': [
          for (final capability in mutation.capabilities) capability.wireName,
        ],
      },
      validateResponse: (response) {
        final update = HermesRelayCapabilityProfileUpdate.fromJson(
          _object(response),
        );
        return mutation.requireMatchingResult(update, protocol: protocol);
      },
    );
    return result;
  }

  @override
  Future<HermesRelayMessageAccepted> submitReply({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendReplyAction action,
  }) async {
    _nonNegativeSafeInt(capabilityRevision);
    if (!protocol.supports(HermesRelayProtocolCapability.replyReferences)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final accepted = await _richRequest<HermesRelayMessageAccepted>(
      'POST',
      _uri(
        ['v1', 'relay', 'gateways', _id(gatewayId), 'actions'],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
          'deviceId': _id(deviceId),
          'deviceGeneration': _id(deviceGeneration),
          'capabilityRevision': '$capabilityRevision',
        },
      ),
      data: {
        'type': 'send_reply',
        'channelId': protocol.protocolVersion == 3
            ? _canonicalUuid(action.channelId)
            : _id(action.channelId),
        if (protocol.protocolVersion == 3)
          'conversationId': _canonicalUuid(action.conversationId),
        'clientMessageId': protocol.protocolVersion == 3
            ? _canonicalUuid(action.clientMessageId)
            : _id(action.clientMessageId),
        'replyToMessageId': _id(action.replyToMessageId),
        'text': _text(action.text),
      },
      validateResponse: (response) {
        final result = HermesRelayMessageAccepted.fromJson(_object(response));
        if (result.gatewayId != gatewayId ||
            result.channelId != action.channelId ||
            result.conversationId != action.conversationId ||
            result.messageId != action.clientMessageId) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidId,
          );
        }
        return result;
      },
    );
    return accepted;
  }

  @override
  Future<HermesRelayPromptAnswerAccepted> answerPrompt({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayAnswerPromptAction action,
  }) async {
    _nonNegativeSafeInt(capabilityRevision);
    if (!protocol.supports(HermesRelayProtocolCapability.interactivePrompts)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return _richRequest<HermesRelayPromptAnswerAccepted>(
      'POST',
      _uri(
        ['v1', 'relay', 'gateways', _id(gatewayId), 'actions'],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
          'deviceId': _id(deviceId),
          'deviceGeneration': _id(deviceGeneration),
          'capabilityRevision': '$capabilityRevision',
        },
      ),
      data: {
        'type': 'answer_prompt',
        'channelId': protocol.protocolVersion == 3
            ? _canonicalUuid(action.channelId)
            : _id(action.channelId),
        if (protocol.protocolVersion == 3)
          'conversationId': _canonicalUuid(action.conversationId),
        'answerId': _canonicalUuid(action.answerId),
        'promptMessageId': _id(action.promptMessageId),
        'promptId': _promptId(action.promptId),
        'optionId': _promptOptionId(action.optionId),
      },
      validateResponse: (response) {
        final result = HermesRelayPromptAnswerAccepted.fromJson(
          _object(response),
        );
        if (result.gatewayId != gatewayId ||
            result.channelId != action.channelId ||
            result.conversationId != action.conversationId ||
            result.promptMessageId != action.promptMessageId ||
            result.promptId != action.promptId ||
            result.answerId != action.answerId ||
            result.optionId != action.optionId) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidId,
          );
        }
        return result;
      },
    );
  }

  @override
  Future<HermesRelayStopRequested> requestLiveStop({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayStopRunAction action,
  }) async {
    _nonNegativeSafeInt(capabilityRevision);
    if (!protocol.supports(HermesRelayProtocolCapability.liveStop)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return _richRequest<HermesRelayStopRequested>(
      'POST',
      _uri(
        ['v1', 'relay', 'gateways', _id(gatewayId), 'actions'],
        query: {
          'protocolVersion': '${protocol.protocolVersion}',
          'accept': _v2CapabilityOffer(protocol),
          'deviceId': _id(deviceId),
          'deviceGeneration': _id(deviceGeneration),
          'capabilityRevision': '$capabilityRevision',
        },
      ),
      data: {
        'type': 'stop_run',
        'channelId': protocol.protocolVersion == 3
            ? _canonicalUuid(action.channelId)
            : _id(action.channelId),
        if (protocol.protocolVersion == 3)
          'conversationId': _canonicalUuid(action.conversationId),
        'clientActionId': _canonicalUuid(action.clientActionId),
      },
      validateResponse: (response) {
        final result = HermesRelayStopRequested.fromJson(_object(response));
        if (result.gatewayId != gatewayId ||
            result.channelId != action.channelId ||
            result.conversationId != action.conversationId ||
            result.clientActionId != action.clientActionId) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidId,
          );
        }
        return result;
      },
    );
  }

  @override
  Future<HermesRelayEventPageV2> pageRichEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required Set<HermesRelayProtocolCapability> effectiveCapabilities,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    _nonNegativeSafeInt(capabilityRevision);
    _nonNegativeSafeInt(afterCursor);
    if (limit < 1 ||
        limit > 100 ||
        !effectiveCapabilities.containsAll(
          hermesRelayRequiredBaseCapabilities,
        ) ||
        effectiveCapabilities.any(
          (capability) => !protocol.supports(capability),
        )) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayEventPageV2.fromJson(
      _object(
        await _requestEventPage(
          'GET',
          _uri(
            ['v1', 'relay', 'gateways', _id(gatewayId), 'events'],
            query: {
              'protocolVersion': '${protocol.protocolVersion}',
              'accept': _v2CapabilityOffer(protocol),
              'deviceId': _id(deviceId),
              'deviceGeneration': _id(deviceGeneration),
              'capabilityRevision': '$capabilityRevision',
              'after': '$afterCursor',
              'limit': '$limit',
            },
          ),
        ),
      ),
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      limit: limit,
      effectiveCapabilities: {
        ...effectiveCapabilities,
        if (protocol.supports(HermesRelayProtocolCapability.historyGapCounts))
          HermesRelayProtocolCapability.historyGapCounts,
      },
    );
  }

  @override
  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    final accept = _v2CapabilityOffer(protocol);
    _nonNegativeSafeInt(afterCursor);
    if (limit < 1 || limit > 100) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    final page = HermesRelayEventPageV2.fromJson(
      _object(
        await _requestEventPage(
          'GET',
          _uri(
            ['v1', 'relay', 'gateways', _id(gatewayId), 'events'],
            query: {
              'protocolVersion': '${protocol.protocolVersion}',
              'accept': accept,
              'deviceId': _id(deviceId),
              'deviceGeneration': _id(deviceGeneration),
              'after': '$afterCursor',
              'limit': '$limit',
            },
          ),
        ),
      ),
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      limit: limit,
      effectiveCapabilities: {
        ...hermesRelayRequiredBaseCapabilities,
        if (protocol.supports(HermesRelayProtocolCapability.historyGapCounts))
          HermesRelayProtocolCapability.historyGapCounts,
      },
    );
    return page;
  }

  @override
  Future<HermesRelayAcknowledgementV2> acknowledgeV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int throughCursor,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    final accept = _v2CapabilityOffer(protocol);
    _positiveSafeInt(throughCursor);
    return HermesRelayAcknowledgementV2.fromJson(
      _object(
        await _request(
          'POST',
          _uri(
            [
              'v1',
              'relay',
              'gateways',
              _id(gatewayId),
              'devices',
              _id(deviceId),
              'ack',
            ],
            query: {
              'protocolVersion': '${protocol.protocolVersion}',
              'accept': accept,
              'deviceGeneration': _id(deviceGeneration),
            },
          ),
          data: {'throughCursor': throughCursor},
        ),
      ),
      expectedDeviceGeneration: deviceGeneration,
      expectedThroughCursor: throughCursor,
    );
  }

  String _v2CapabilityOffer(HermesRelayProtocolDescriptor protocol) {
    if (protocol.protocolVersion < 2 ||
        !protocol.capabilities.containsAll(
          hermesRelayRequiredBaseCapabilities,
        )) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayProtocolCapability.values
        .where((capability) => protocol.capabilities.contains(capability))
        .map((capability) => capability.wireName)
        .join(',');
  }

  void _validateRequestedOptionalCapabilities(
    List<HermesRelayProtocolCapability> capabilities,
    HermesRelayProtocolDescriptor protocol,
  ) {
    final desired = hermesRelayOptionalCapabilities
        .where(protocol.supports)
        .toList(growable: false);
    if (capabilities.length > desired.length) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    String? previous;
    for (final capability in capabilities) {
      if (!hermesRelayOptionalCapabilities.contains(capability) ||
          !protocol.supports(capability) ||
          (previous != null && previous.compareTo(capability.wireName) >= 0)) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidShape,
        );
      }
      previous = capability.wireName;
    }
  }
}

void _recordChatNamingPreference(bool enabled) {
  AppLogger.instance.event(
    LogEvents.apiHermesPathObserved,
    fields: {
      'operation': LogValue.token('chat_naming_preference'),
      'enabled': LogValue.flag(enabled),
    },
  );
}

/// Shared bounded decoding for the streaming media and ordinary HTTP paths.
HermesRelayErrorCode? parseHermesRelayTransportErrorCode(Object? response) =>
    _parseHermesRelayErrorCode(response);

/// Applies the ordinary transport's one-hour bound to media Retry-After too.
Duration? parseHermesRelayTransportRetryAfter(
  String? value, {
  required DateTime now,
}) => _parseHermesRetryAfter(value, now: now);

/// Applies the same Retry-After bound to a wait the connector sent.
Duration? boundHermesRelayTransportRetryAfter(Duration wait) =>
    _boundedRetryAfter(wait);
