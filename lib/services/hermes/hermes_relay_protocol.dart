// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

import 'hermes_relay_wire.dart';
import 'hermes_relay_protocol_v3.dart';

const _maximumSafeInteger = 9007199254740991;
const _maximumIdCharacters = 200;
const _maximumCapabilityNames = 32;
const _maximumCapabilityListCharacters = 4096;
final _capabilityNamePattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');

enum HermesRelayProtocolCapability {
  typedTextActions('typed_text_actions'),
  typedTextEvents('typed_text_events'),
  historyGaps('history_gaps'),
  conversationThreads('conversation_threads'),
  historyGapCounts('history_gap_counts'),
  interactivePrompts('interactive_prompts'),
  linkedThreads('linked_threads'),
  liveStop('live_stop'),
  longText('long_text'),
  reactionSnapshots('reaction_snapshots'),
  replyReferences('reply_references'),
  richTextEvents('rich_text_events'),
  transientStatus('transient_status'),
  privateMedia('private_media'),
  uiBlocksV1('ui_blocks_v1'),
  uiBlocksV2('ui_blocks_v2'),
  uiBlocksV3('ui_blocks_v3');

  const HermesRelayProtocolCapability(this.wireName);

  final String wireName;
}

const hermesRelayRequiredBaseCapabilities = <HermesRelayProtocolCapability>{
  HermesRelayProtocolCapability.typedTextActions,
  HermesRelayProtocolCapability.typedTextEvents,
  HermesRelayProtocolCapability.historyGaps,
};

const hermesRelaySupportedCapabilities = <HermesRelayProtocolCapability>{
  HermesRelayProtocolCapability.conversationThreads,
  HermesRelayProtocolCapability.typedTextActions,
  HermesRelayProtocolCapability.typedTextEvents,
  HermesRelayProtocolCapability.historyGaps,
  HermesRelayProtocolCapability.historyGapCounts,
  HermesRelayProtocolCapability.interactivePrompts,
  HermesRelayProtocolCapability.linkedThreads,
  HermesRelayProtocolCapability.liveStop,
  HermesRelayProtocolCapability.longText,
  HermesRelayProtocolCapability.reactionSnapshots,
  HermesRelayProtocolCapability.replyReferences,
  HermesRelayProtocolCapability.richTextEvents,
  HermesRelayProtocolCapability.transientStatus,
  HermesRelayProtocolCapability.uiBlocksV1,
  HermesRelayProtocolCapability.uiBlocksV2,
  HermesRelayProtocolCapability.uiBlocksV3,
};

const _hermesRelaySupportedCapabilityOrder = <HermesRelayProtocolCapability>[
  HermesRelayProtocolCapability.conversationThreads,
  HermesRelayProtocolCapability.typedTextActions,
  HermesRelayProtocolCapability.typedTextEvents,
  HermesRelayProtocolCapability.historyGaps,
  HermesRelayProtocolCapability.historyGapCounts,
  HermesRelayProtocolCapability.interactivePrompts,
  HermesRelayProtocolCapability.linkedThreads,
  HermesRelayProtocolCapability.liveStop,
  HermesRelayProtocolCapability.longText,
  HermesRelayProtocolCapability.reactionSnapshots,
  HermesRelayProtocolCapability.replyReferences,
  HermesRelayProtocolCapability.richTextEvents,
  HermesRelayProtocolCapability.transientStatus,
  HermesRelayProtocolCapability.uiBlocksV1,
  HermesRelayProtocolCapability.uiBlocksV2,
  HermesRelayProtocolCapability.uiBlocksV3,
  HermesRelayProtocolCapability.privateMedia,
];

/// The supported part of the relay protocol discovery response.
final class HermesRelayProtocolDescriptor {
  const HermesRelayProtocolDescriptor._({
    required this.protocolVersion,
    required this.capabilities,
  });

  factory HermesRelayProtocolDescriptor.fromJson(
    Map<String, Object?> json, {
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) {
    _exactKeys(json, const {
      'protocolVersion',
      'capabilities',
      'actions',
      'eventTypes',
    });
    final version = json['protocolVersion'];
    if (version is! int || (version != 1 && version != 2 && version != 3)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    final capabilityNames = _boundedCapabilityNames(json['capabilities']);
    final actionNames = _uniqueStrings(json['actions']);
    final eventTypeNames = _uniqueStrings(json['eventTypes']);
    if (!actionNames.contains('send_text') ||
        !eventTypeNames.contains('message_created') ||
        !eventTypeNames.contains('message_edited')) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final advertisesReply = capabilityNames.contains(
      HermesRelayProtocolCapability.replyReferences.wireName,
    );
    if (actionNames.contains('send_reply') != advertisesReply) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    if (actionNames.contains('answer_prompt') !=
            capabilityNames.contains(
              HermesRelayProtocolCapability.interactivePrompts.wireName,
            ) ||
        actionNames.contains('stop_run') !=
            capabilityNames.contains(
              HermesRelayProtocolCapability.liveStop.wireName,
            )) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    if (acceptedCapabilities.contains(
          HermesRelayProtocolCapability.privateMedia,
        ) &&
        capabilityNames.contains('private_media') &&
        !actionNames.contains('send_media')) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final capabilities = <HermesRelayProtocolCapability>{
      for (final capability in _hermesRelaySupportedCapabilityOrder)
        if ((version == 3 ||
                capability !=
                    HermesRelayProtocolCapability.conversationThreads) &&
            acceptedCapabilities.contains(capability) &&
            capabilityNames.contains(capability.wireName))
          capability,
    };
    if (version == 1 && capabilities.isNotEmpty) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    if (version >= 2 &&
        !capabilities.containsAll(hermesRelayRequiredBaseCapabilities)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    if (version == 3 &&
        !capabilities.contains(
          HermesRelayProtocolCapability.conversationThreads,
        )) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayProtocolDescriptor._(
      protocolVersion: version,
      capabilities: Set.unmodifiable(capabilities),
    );
  }

  factory HermesRelayProtocolDescriptor.legacyV1() =>
      const HermesRelayProtocolDescriptor._(
        protocolVersion: 1,
        capabilities: <HermesRelayProtocolCapability>{},
      );

  final int protocolVersion;
  final Set<HermesRelayProtocolCapability> capabilities;

  bool supports(HermesRelayProtocolCapability capability) =>
      capabilities.contains(capability);
}

/// The closed set of typed relay actions supported by this client.
sealed class HermesRelayAction {
  const HermesRelayAction();
}

/// The only app action supported by protocol v2 today.
final class HermesRelaySendTextAction extends HermesRelayAction {
  const HermesRelaySendTextAction({
    required this.channelId,
    this.conversationId,
    required this.clientMessageId,
    required this.text,
  });

  final String channelId;
  final String? conversationId;
  final String clientMessageId;
  final String text;
}

/// A reply that keeps its exact durable target through every retry.
final class HermesRelaySendReplyAction extends HermesRelayAction {
  const HermesRelaySendReplyAction({
    required this.channelId,
    this.conversationId,
    required this.clientMessageId,
    required this.replyToMessageId,
    required this.text,
  });

  final String channelId;
  final String? conversationId;
  final String clientMessageId;
  final String replyToMessageId;
  final String text;
}

/// A prompt answer whose stable identity is retained through recovery.
final class HermesRelayAnswerPromptAction extends HermesRelayAction {
  const HermesRelayAnswerPromptAction({
    required this.channelId,
    this.conversationId,
    required this.answerId,
    required this.promptMessageId,
    required this.promptId,
    required this.optionId,
  });

  final String channelId;
  final String? conversationId;
  final String answerId;
  final String promptMessageId;
  final String promptId;
  final String optionId;
}

/// A request to stop the channel's active run without deleting its history.
final class HermesRelayStopRunAction extends HermesRelayAction {
  const HermesRelayStopRunAction({
    required this.channelId,
    this.conversationId,
    required this.clientActionId,
  });

  final String channelId;
  final String? conversationId;
  final String clientActionId;
}

/// The closed set of typed results for supported relay actions.
sealed class HermesRelayActionResult {
  const HermesRelayActionResult();
}

/// Stable relay identities returned for an accepted typed text action.
final class HermesRelayMessageAccepted extends HermesRelayActionResult {
  const HermesRelayMessageAccepted._({
    required this.gatewayId,
    required this.channelId,
    this.conversationId,
    required this.messageId,
    required this.bufferId,
    required this.eventId,
    required this.sequence,
  });

  factory HermesRelayMessageAccepted.fromJson(Map<String, Object?> json) {
    if (json['protocolVersion'] == 3) {
      HermesRelayV3MessageAccepted.fromJson(json);
    }
    _exactKeys(json, {
      'protocolVersion',
      'type',
      'gatewayId',
      'channelId',
      if (json['protocolVersion'] == 3) 'conversationId',
      'messageId',
      'bufferId',
      'eventId',
      'sequence',
    });
    _requireAppProtocolVersion(json['protocolVersion']);
    if (json['type'] != 'message_accepted') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    return HermesRelayMessageAccepted._(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      conversationId: json['protocolVersion'] == 3
          ? _uuid(json['conversationId'])
          : null,
      messageId: _id(json['messageId']),
      bufferId: _id(json['bufferId']),
      eventId: _id(json['eventId']),
      sequence: _positiveSafeInteger(json['sequence']),
    );
  }

  final String gatewayId;
  final String channelId;
  final String? conversationId;
  final String messageId;
  final String bufferId;
  final String eventId;
  final int sequence;
}

/// Stable relay identities returned for an accepted prompt answer.
final class HermesRelayPromptAnswerAccepted extends HermesRelayActionResult {
  const HermesRelayPromptAnswerAccepted._({
    required this.gatewayId,
    required this.channelId,
    this.conversationId,
    required this.promptMessageId,
    required this.promptId,
    required this.answerId,
    required this.optionId,
    required this.bufferId,
    required this.eventId,
    required this.sequence,
  });

  factory HermesRelayPromptAnswerAccepted.fromJson(Map<String, Object?> json) {
    if (json['protocolVersion'] == 3) {
      HermesRelayV3PromptAnswerAccepted.fromJson(json);
    }
    _exactKeys(json, {
      'protocolVersion',
      'type',
      'gatewayId',
      'channelId',
      if (json['protocolVersion'] == 3) 'conversationId',
      'promptMessageId',
      'promptId',
      'answerId',
      'optionId',
      'state',
      'bufferId',
      'eventId',
      'sequence',
    });
    _requireAppProtocolVersion(json['protocolVersion']);
    if (json['type'] != 'prompt_answer_accepted' ||
        json['state'] != 'submitted') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    final promptId = _id(json['promptId']);
    if (!RegExp(r'^[0-9a-f]{6}\.[0-9a-f]{8}$').hasMatch(promptId)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return HermesRelayPromptAnswerAccepted._(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      conversationId: json['protocolVersion'] == 3
          ? _uuid(json['conversationId'])
          : null,
      promptMessageId: _id(json['promptMessageId']),
      promptId: promptId,
      answerId: _uuid(json['answerId']),
      optionId: _id(json['optionId']),
      bufferId: _id(json['bufferId']),
      eventId: _id(json['eventId']),
      sequence: _positiveSafeInteger(json['sequence']),
    );
  }

  final String gatewayId;
  final String channelId;
  final String? conversationId;
  final String promptMessageId;
  final String promptId;
  final String answerId;
  final String optionId;
  final String bufferId;
  final String eventId;
  final int sequence;
}

/// The relay acknowledgement for a direct live-stop request.
final class HermesRelayStopRequested extends HermesRelayActionResult {
  const HermesRelayStopRequested._({
    required this.gatewayId,
    required this.channelId,
    this.conversationId,
    required this.clientActionId,
  });

  factory HermesRelayStopRequested.fromJson(Map<String, Object?> json) {
    if (json['protocolVersion'] == 3) HermesRelayV3StopRequested.fromJson(json);
    _exactKeys(json, {
      'protocolVersion',
      'type',
      'gatewayId',
      'channelId',
      if (json['protocolVersion'] == 3) 'conversationId',
      'clientActionId',
      'state',
    });
    _requireAppProtocolVersion(json['protocolVersion']);
    if (json['type'] != 'stop_requested' || json['state'] != 'requested') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    return HermesRelayStopRequested._(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      conversationId: json['protocolVersion'] == 3
          ? _uuid(json['conversationId'])
          : null,
      clientActionId: _uuid(json['clientActionId']),
    );
  }

  final String gatewayId;
  final String channelId;
  final String? conversationId;
  final String clientActionId;
}

/// Protocol-v2 registration reply with a generation fence.
final class HermesRelayVersionedDevice {
  const HermesRelayVersionedDevice._({
    required this.deviceId,
    required this.createdAt,
    required this.deviceGeneration,
  });

  factory HermesRelayVersionedDevice.fromJson(Map<String, Object?> json) {
    if (json['protocolVersion'] == 3) {
      HermesRelayV3DeviceRegistration.fromJson(json);
    }
    _exactKeys(json, const {
      'protocolVersion',
      'deviceId',
      'createdAt',
      'deviceGeneration',
    });
    _requireAppProtocolVersion(json['protocolVersion']);
    return HermesRelayVersionedDevice._(
      deviceId: _id(json['deviceId']),
      createdAt: _nonNegativeSafeInteger(json['createdAt']),
      deviceGeneration: _uuid(json['deviceGeneration']),
    );
  }

  final String deviceId;
  final int createdAt;
  final String deviceGeneration;
}

/// The protocol-v2 page union for one exact device generation.
///
/// A response is an events page, a no-progress empty page, or a history gap.
sealed class HermesRelayEventPageV2 {
  const HermesRelayEventPageV2({
    required this.deviceGeneration,
    required this.events,
    required this.nextCursor,
  });

  factory HermesRelayEventPageV2.fromJson(
    Map<String, Object?> json, {
    required String expectedGatewayId,
    required String expectedDeviceGeneration,
    required int afterCursor,
    required int limit,
    Set<HermesRelayProtocolCapability> effectiveCapabilities =
        hermesRelayRequiredBaseCapabilities,
  }) {
    _pageBounds(afterCursor, limit);
    if (json['protocolVersion'] == 3) HermesRelayV3EventPage.fromJson(json);
    _requireAppProtocolVersion(json['protocolVersion']);
    final deviceGeneration = _uuid(json['deviceGeneration']);
    if (deviceGeneration != expectedDeviceGeneration) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return switch (json['kind']) {
      'events' => _eventsPage(
        json,
        expectedGatewayId,
        deviceGeneration,
        afterCursor,
        limit,
        effectiveCapabilities,
      ),
      'empty' => _emptyPage(json, deviceGeneration, afterCursor),
      'gap' => _gapPage(
        json,
        deviceGeneration,
        afterCursor,
        effectiveCapabilities,
      ),
      _ => throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidType,
      ),
    };
  }

  final String deviceGeneration;
  final List<HermesRelayEventDto> events;
  final int nextCursor;
}

/// A contiguous event prefix immediately after the requested cursor.
///
/// [nextCursor] is the sequence of the last event in [events].
final class HermesRelayEventsPageV2 extends HermesRelayEventPageV2 {
  const HermesRelayEventsPageV2._({
    required super.deviceGeneration,
    required super.events,
    required super.nextCursor,
  });
}

/// A no-progress page with no events and an unchanged [nextCursor].
final class HermesRelayEmptyPageV2 extends HermesRelayEventPageV2 {
  const HermesRelayEmptyPageV2._({
    required super.deviceGeneration,
    required super.nextCursor,
  }) : super(events: const []);
}

/// A page that advances reading past an unavailable history range.
///
/// Its [nextCursor] is a resume point, not an ACK target: this page contains no
/// event to acknowledge.
final class HermesRelayGapPageV2 extends HermesRelayEventPageV2 {
  const HermesRelayGapPageV2._({
    required super.deviceGeneration,
    required super.nextCursor,
    required this.gap,
  }) : super(events: const []);

  final HermesRelayHistoryGap gap;
}

/// The unavailable cursor range `(fromExclusive, throughCursor]`.
final class HermesRelayHistoryGap {
  const HermesRelayHistoryGap._({
    required this.fromExclusive,
    required this.throughCursor,
    required this.missed,
  });

  final int fromExclusive;
  final int throughCursor;

  /// Validated per-channel message counts, empty for absent or bad hints.
  final Map<String, int> missed;
}

/// Protocol-v2 ACK response for one exact device generation.
final class HermesRelayAcknowledgementV2 {
  const HermesRelayAcknowledgementV2._({
    required this.deviceGeneration,
    required this.throughCursor,
  });

  factory HermesRelayAcknowledgementV2.fromJson(
    Map<String, Object?> json, {
    required String expectedDeviceGeneration,
    required int expectedThroughCursor,
  }) {
    _exactKeys(json, const {
      'protocolVersion',
      'deviceGeneration',
      'throughCursor',
    });
    _requireAppProtocolVersion(json['protocolVersion']);
    if (_uuid(json['deviceGeneration']) != expectedDeviceGeneration ||
        _positiveSafeInteger(json['throughCursor']) != expectedThroughCursor) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    return HermesRelayAcknowledgementV2._(
      deviceGeneration: expectedDeviceGeneration,
      throughCursor: expectedThroughCursor,
    );
  }

  final String deviceGeneration;
  final int throughCursor;
}

abstract interface class HermesRelayVersionedTransport {
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  });

  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  });

  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayAcknowledgementV2> acknowledgeV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int throughCursor,
    required HermesRelayProtocolDescriptor protocol,
  });
}

HermesRelayEventsPageV2 _eventsPage(
  Map<String, Object?> json,
  String expectedGatewayId,
  String deviceGeneration,
  int afterCursor,
  int limit,
  Set<HermesRelayProtocolCapability> effectiveCapabilities,
) {
  _exactKeys(json, const {
    'protocolVersion',
    'kind',
    'deviceGeneration',
    'events',
    'nextCursor',
  });
  final values = _list(json['events']);
  if (values.isEmpty || values.length > limit) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final events = values
      .map(
        (value) => HermesRelayEventDto.fromVersionedJson(
          _object(value),
          protocolVersion: json['protocolVersion'] as int,
          effectiveCapabilities: effectiveCapabilities
              .map((capability) => capability.wireName)
              .toSet(),
        ),
      )
      .toList(growable: false);
  var expectedSequence = afterCursor + 1;
  for (final event in events) {
    if (event.gatewayId != expectedGatewayId ||
        event.sequence != expectedSequence) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    expectedSequence++;
  }
  final nextCursor = _nonNegativeSafeInteger(json['nextCursor']);
  if (nextCursor != events.last.sequence) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return HermesRelayEventsPageV2._(
    deviceGeneration: deviceGeneration,
    events: List.unmodifiable(events),
    nextCursor: nextCursor,
  );
}

HermesRelayEmptyPageV2 _emptyPage(
  Map<String, Object?> json,
  String deviceGeneration,
  int afterCursor,
) {
  _exactKeys(json, const {
    'protocolVersion',
    'kind',
    'deviceGeneration',
    'events',
    'nextCursor',
  });
  if (_list(json['events']).isNotEmpty ||
      _nonNegativeSafeInteger(json['nextCursor']) != afterCursor) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return HermesRelayEmptyPageV2._(
    deviceGeneration: deviceGeneration,
    nextCursor: afterCursor,
  );
}

HermesRelayGapPageV2 _gapPage(
  Map<String, Object?> json,
  String deviceGeneration,
  int afterCursor,
  Set<HermesRelayProtocolCapability> effectiveCapabilities,
) {
  _exactKeys(json, const {
    'protocolVersion',
    'kind',
    'deviceGeneration',
    'events',
    'gap',
    'nextCursor',
  });
  if (_list(json['events']).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final gap = _object(json['gap']);
  final acceptsCounts = effectiveCapabilities.contains(
    HermesRelayProtocolCapability.historyGapCounts,
  );
  _exactKeys(gap, {
    'fromExclusive',
    'throughCursor',
    'reason',
    if (acceptsCounts && gap.containsKey('missed')) 'missed',
    if (json['protocolVersion'] == 3) 'countsComplete',
  });
  final fromExclusive = _nonNegativeSafeInteger(gap['fromExclusive']);
  final throughCursor = _positiveSafeInteger(gap['throughCursor']);
  if (fromExclusive != afterCursor ||
      throughCursor <= afterCursor ||
      gap['reason'] != 'history_unavailable' ||
      _nonNegativeSafeInteger(json['nextCursor']) != throughCursor) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return HermesRelayGapPageV2._(
    deviceGeneration: deviceGeneration,
    nextCursor: throughCursor,
    gap: HermesRelayHistoryGap._(
      fromExclusive: fromExclusive,
      throughCursor: throughCursor,
      missed: gap.containsKey('missed') && gap['countsComplete'] != false
          ? _gapCounts(gap['missed'], version3: json['protocolVersion'] == 3)
          : const {},
    ),
  );
}

Map<String, int> _gapCounts(Object? value, {bool version3 = false}) {
  try {
    final entries = _list(value);
    if (entries.length > (version3 ? 3200 : 64)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final counts = <String, int>{};
    for (final entry in entries) {
      final row = _object(entry);
      _exactKeys(row, {
        'channelId',
        'messageCount',
        if (version3) 'conversationId',
      });
      final channel = _id(row[version3 ? 'conversationId' : 'channelId']);
      final count = row['messageCount'];
      if (count is! int ||
          count < 1 ||
          count > 1000000 ||
          counts.containsKey(channel)) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidShape,
        );
      }
      counts[channel] = count;
    }
    return Map.unmodifiable(counts);
  } on HermesRelayWireException catch (error) {
    AppLogger.instance.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('hermes_history_gap_counts'),
        'provider': LogValue.token('hermes'),
        'reason': LogValue.name(error.failure),
      },
    );
    return const {};
  }
}

void _pageBounds(int afterCursor, int limit) {
  if (afterCursor < 0 ||
      afterCursor > _maximumSafeInteger ||
      limit < 1 ||
      limit > 100) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
}

Set<String> _uniqueStrings(Object? value) {
  final values = _list(value);
  final strings = <String>{};
  for (final value in values) {
    if (value is! String || value.isEmpty || !strings.add(value)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
  }
  return strings;
}

Set<String> _boundedCapabilityNames(Object? value) {
  final values = _list(value);
  if (values.length > _maximumCapabilityNames) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  var characterCount = values.isEmpty ? 0 : values.length - 1;
  final names = <String>{};
  for (final value in values) {
    if (value is! String ||
        !_capabilityNamePattern.hasMatch(value) ||
        !names.add(value)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    characterCount += value.length;
    if (characterCount > _maximumCapabilityListCharacters) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
  }
  return names;
}

Map<String, Object?> _object(Object? value) {
  if (value is! Map) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    result[entry.key as String] = entry.value;
  }
  return result;
}

List<Object?> _list(Object? value) {
  if (value is! List) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return value.cast<Object?>();
}

void _exactKeys(Map<String, Object?> value, Set<String> expected) {
  final keys = value.keys.toSet();
  if (keys.difference(expected).isNotEmpty ||
      expected.difference(keys).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}

String _id(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.runes.length > _maximumIdCharacters) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return value;
}

String _uuid(Object? value) {
  final id = _id(value);
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    caseSensitive: false,
  ).hasMatch(id)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return id;
}

int _positiveSafeInteger(Object? value) {
  final integer = _nonNegativeSafeInteger(value);
  if (integer == 0) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return integer;
}

int _nonNegativeSafeInteger(Object? value) {
  if (value is! int || value < 0 || value > _maximumSafeInteger) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return value;
}

void _requireAppProtocolVersion(Object? value) {
  if (value is! int || (value != 2 && value != 3)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
}
