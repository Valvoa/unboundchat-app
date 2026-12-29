// SPDX-License-Identifier: MIT
import 'package:test/test.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _generation = '11111111-1111-4111-8111-111111111111';

void main() {
  test('history gap counts are offered', () {
    expect(
      hermesRelaySupportedCapabilities.map((value) => value.wireName),
      contains('history_gap_counts'),
    );
  });

  test('a counted gap still advances without events', () {
    final page = HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'gap',
        'deviceGeneration': _generation,
        'events': <Object?>[],
        'gap': {
          'fromExclusive': 0,
          'throughCursor': 9,
          'reason': 'history_unavailable',
          'missed': [
            {'channelId': 'channel-one', 'messageCount': 12},
          ],
        },
        'nextCursor': 9,
      },
      expectedGatewayId: 'gateway-one',
      expectedDeviceGeneration: _generation,
      afterCursor: 0,
      limit: 50,
      effectiveCapabilities: hermesRelaySupportedCapabilities,
    );
    expect(page, isA<HermesRelayGapPageV2>());
    expect(page.nextCursor, 9);
    expect(page.events, isEmpty);
    expect((page as HermesRelayGapPageV2).gap.missed, {'channel-one': 12});
  });

  test('gap count hints are optional and all-or-nothing', () {
    final logged = <Map<String, Object?>>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      expect(event, 'api.provider.degraded');
      logged.add(data!);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    HermesRelayGapPageV2 parse(Map<String, Object?> gap) =>
        HermesRelayEventPageV2.fromJson(
              {
                'protocolVersion': 2,
                'kind': 'gap',
                'deviceGeneration': _generation,
                'events': <Object?>[],
                'gap': {
                  'fromExclusive': 0,
                  'throughCursor': 9,
                  'reason': 'history_unavailable',
                  ...gap,
                },
                'nextCursor': 9,
              },
              expectedGatewayId: 'gateway-one',
              expectedDeviceGeneration: _generation,
              afterCursor: 0,
              limit: 50,
              effectiveCapabilities: hermesRelaySupportedCapabilities,
            )
            as HermesRelayGapPageV2;
    expect(parse({}).gap.missed, isEmpty);
    expect(parse({'missed': <Object?>[]}).gap.missed, isEmpty);
    expect(
      parse({
        'missed': [
          {'channelId': 'one', 'messageCount': 1},
          {'channelId': 'two', 'messageCount': 1000000},
        ],
      }).gap.missed,
      {'one': 1, 'two': 1000000},
    );
    for (final malformed in <Object?>[
      null,
      true,
      {},
      'bad',
      [
        {'channelId': 'one', 'messageCount': 0},
      ],
      [
        {'channelId': 'one', 'messageCount': -1},
      ],
      [
        {'channelId': 'one', 'messageCount': 1.0},
      ],
      [
        {'channelId': 'one', 'messageCount': 1000001},
      ],
      [
        {'channelId': '', 'messageCount': 1},
      ],
      [
        {'channelId': 'x' * 201, 'messageCount': 1},
      ],
      [
        {'channelId': 'one', 'messageCount': 1, 'extra': true},
      ],
      [
        {'channelId': 'one', 'messageCount': 1},
        {'channelId': 'one', 'messageCount': 2},
      ],
      [
        {'channelId': 'good', 'messageCount': 5},
        {'channelId': 'bad', 'messageCount': '6'},
      ],
      List.generate(65, (i) => {'channelId': 'c$i', 'messageCount': 1}),
    ]) {
      final page = parse({'missed': malformed});
      expect(page.gap.missed, isEmpty, reason: 'Malformed hint: $malformed');
      expect(page.nextCursor, 9);
    }
    expect(logged, hasLength(14));
    for (final fields in logged) {
      expect(fields['operation'], 'hermes_history_gap_counts');
      expect(fields['provider'], 'hermes');
      expect(fields.keys, unorderedEquals(['operation', 'provider', 'reason']));
    }
    expect(
      () => parse({'unknown': true}),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('UI blocks are negotiated without requiring them from old relays', () {
    for (final enabled in [false, true]) {
      final descriptor = HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': [
          ...hermesRelayRequiredBaseCapabilities.map((value) => value.wireName),
          if (enabled) 'ui_blocks_v1',
          'future_capability',
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      });
      expect(
        descriptor.supports(HermesRelayProtocolCapability.uiBlocksV1),
        enabled,
      );
    }
  });

  test('intersects discovery with supported names only', () {
    final v2 = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        'future_media',
      ],
      'actions': ['send_text', 'future_action'],
      'eventTypes': ['message_created', 'message_edited', 'future_event'],
    });

    expect(v2.protocolVersion, 2);
    expect(v2.capabilities, hermesRelayRequiredBaseCapabilities);
    expect(hermesRelayRequiredBaseCapabilities, {
      HermesRelayProtocolCapability.typedTextActions,
      HermesRelayProtocolCapability.typedTextEvents,
      HermesRelayProtocolCapability.historyGaps,
    });
    expect(v2.supports(HermesRelayProtocolCapability.historyGaps), isTrue);
    final v1 = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 1,
      'capabilities': ['unknown_v1_hint'],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });
    expect(v1.protocolVersion, 1);
    expect(v1.capabilities, isEmpty);
  });

  test('accepts only the implemented optional descriptor surface', () {
    final descriptor = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        for (final capability in HermesRelayProtocolCapability.values)
          capability.wireName,
      ],
      'actions': ['send_text', 'send_reply', 'answer_prompt', 'stop_run'],
      'eventTypes': ['message_created', 'message_edited'],
    });
    expect(
      descriptor.capabilities,
      hermesRelaySupportedCapabilities
          .where((c) => c != HermesRelayProtocolCapability.conversationThreads)
          .toSet(),
    );
    expect(
      descriptor.supports(HermesRelayProtocolCapability.conversationThreads),
      isFalse,
    );

    expect(
      () => HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': [
          ...hermesRelayRequiredBaseCapabilities.map(
            (capability) => capability.wireName,
          ),
          'reply_references',
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      }),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('rejects a v2 descriptor missing a required supported feature', () {
    expect(
      () => HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': ['typed_text_actions', 'typed_text_events'],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      }),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('rejects malformed duplicate and oversized capability names', () {
    final base = <String>[
      'typed_text_actions',
      'typed_text_events',
      'history_gaps',
    ];
    final invalidLists = <List<String>>[
      [...base, 'typed_text_actions'],
      [...base, 'Future_media'],
      [...base, ...List.generate(30, (index) => 'feature_$index')],
      [...base, 'a' * 4097],
    ];

    for (final capabilities in invalidLists) {
      expect(
        () => HermesRelayProtocolDescriptor.fromJson({
          'protocolVersion': 2,
          'capabilities': capabilities,
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        }),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test(
    'rejects decimal protocol versions with wire errors at every boundary',
    () {
      final parsers = <Object? Function()>[
        () => HermesRelayProtocolDescriptor.fromJson({
          'protocolVersion': 1.0,
          'capabilities': <Object?>[],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        }),
        () => HermesRelayProtocolDescriptor.fromJson({
          'protocolVersion': 2.0,
          'capabilities': [
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        }),
        () => HermesRelayMessageAccepted.fromJson({
          'protocolVersion': 2.0,
          'type': 'message_accepted',
          'gatewayId': 'gateway-one',
          'channelId': 'channel-one',
          'messageId': 'message-one',
          'bufferId': 'buffer-one',
          'eventId': 'event-one',
          'sequence': 1,
        }),
        () => HermesRelayVersionedDevice.fromJson({
          'protocolVersion': 2.0,
          'deviceId': 'device-one',
          'createdAt': 10,
          'deviceGeneration': _generation,
        }),
        () => HermesRelayEventPageV2.fromJson(
          _emptyPage()..['protocolVersion'] = 2.0,
          expectedGatewayId: 'gateway-one',
          expectedDeviceGeneration: _generation,
          afterCursor: 0,
          limit: 50,
        ),
        () => HermesRelayAcknowledgementV2.fromJson(
          {
            'protocolVersion': 2.0,
            'deviceGeneration': _generation,
            'throughCursor': 1,
          },
          expectedDeviceGeneration: _generation,
          expectedThroughCursor: 1,
        ),
      ];

      for (final parse in parsers) {
        expect(parse, throwsA(isA<HermesRelayWireException>()));
      }
    },
  );

  test('parses the strict events empty and gap page union', () {
    final events = HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'events',
        'deviceGeneration': _generation,
        'events': [_eventJson(sequence: 5), _eventJson(sequence: 6)],
        'nextCursor': 6,
      },
      expectedGatewayId: 'gateway-one',
      expectedDeviceGeneration: _generation,
      afterCursor: 4,
      limit: 2,
    );
    expect(events, isA<HermesRelayEventsPageV2>());
    expect(events.events.map((event) => event.sequence), [5, 6]);
    expect(events.events.first.metadata?.contentKind, 'text');

    final empty = HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'empty',
        'deviceGeneration': _generation,
        'events': <Object?>[],
        'nextCursor': 6,
      },
      expectedGatewayId: 'gateway-one',
      expectedDeviceGeneration: _generation,
      afterCursor: 6,
      limit: 50,
    );
    expect(empty, isA<HermesRelayEmptyPageV2>());

    final gap = HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'gap',
        'deviceGeneration': _generation,
        'events': <Object?>[],
        'gap': {
          'fromExclusive': 6,
          'throughCursor': 9,
          'reason': 'history_unavailable',
        },
        'nextCursor': 9,
      },
      expectedGatewayId: 'gateway-one',
      expectedDeviceGeneration: _generation,
      afterCursor: 6,
      limit: 50,
    );
    expect(gap, isA<HermesRelayGapPageV2>());
    expect((gap as HermesRelayGapPageV2).gap.throughCursor, 9);
  });

  test('fails closed for malformed v2 pages and event payloads', () {
    final malformed = <Map<String, Object?>>[
      {'events': <Object?>[], 'nextCursor': 0},
      _emptyPage()..['kind'] = 'future_kind',
      _emptyPage()
        ..['deviceGeneration'] = '22222222-2222-4222-8222-222222222222',
      _eventsPage(_eventJson(sequence: 1)..['direction'] = 'unknown'),
      _eventsPage(_eventJson(sequence: 1)..['createdAt'] = 1.0),
      _eventsPage(_eventJson(sequence: 2)),
      _eventsPage(_eventJson(sequence: 1)..['gatewayId'] = 'other-gateway'),
      _eventsPage(
        _eventJson(sequence: 1)
          ..['metadata'] = {
            'version': 1,
            'contentKind': 'image',
            'textFormat': 'plain',
          },
      ),
      _eventsPage(_eventJson(sequence: 1))..['events'] = <Object?>[],
      _eventsPage(_eventJson(sequence: 1))..['nextCursor'] = 2,
      _gapPage()
        ..['gap'] = {
          'fromExclusive': 1,
          'throughCursor': 2,
          'reason': 'history_unavailable',
        },
      _gapPage()..['nextCursor'] = 3,
      _emptyPage()..['extra'] = true,
    ];

    for (final page in malformed) {
      expect(
        () => HermesRelayEventPageV2.fromJson(
          page,
          expectedGatewayId: 'gateway-one',
          expectedDeviceGeneration: _generation,
          afterCursor: 0,
          limit: 50,
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('parses only exact v2 device action and ACK results', () {
    final device = HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': 'device-one',
      'createdAt': 10,
      'deviceGeneration': _generation,
    });
    expect(device.deviceGeneration, _generation);
    final accepted = HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': 'gateway-one',
      'channelId': 'channel-one',
      'messageId': 'message-one',
      'bufferId': 'buffer-one',
      'eventId': 'event-one',
      'sequence': 1,
    });
    expect(accepted.messageId, 'message-one');
    final ack = HermesRelayAcknowledgementV2.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': _generation,
        'throughCursor': 1,
      },
      expectedDeviceGeneration: _generation,
      expectedThroughCursor: 1,
    );
    expect(ack.throughCursor, 1);
    expect(
      () => HermesRelayMessageAccepted.fromJson({
        'protocolVersion': 2,
        'type': 'future_result',
        'gatewayId': 'gateway-one',
        'channelId': 'channel-one',
        'messageId': 'message-one',
        'bufferId': 'buffer-one',
        'eventId': 'event-one',
        'sequence': 1,
      }),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('control capabilities require their matching descriptor actions', () {
    Map<String, Object?> descriptor({
      required List<String> capabilities,
      required List<String> actions,
    }) => {
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        ...capabilities,
      ],
      'actions': ['send_text', ...actions],
      'eventTypes': ['message_created', 'message_edited'],
    };

    final controls = HermesRelayProtocolDescriptor.fromJson(
      descriptor(
        capabilities: ['interactive_prompts', 'live_stop'],
        actions: ['answer_prompt', 'stop_run'],
      ),
    );
    expect(
      controls.capabilities,
      containsAll({
        HermesRelayProtocolCapability.interactivePrompts,
        HermesRelayProtocolCapability.liveStop,
      }),
    );
    for (final malformed in [
      descriptor(capabilities: ['interactive_prompts'], actions: const []),
      descriptor(capabilities: const [], actions: ['answer_prompt']),
      descriptor(capabilities: ['live_stop'], actions: const []),
      descriptor(capabilities: const [], actions: ['stop_run']),
    ]) {
      expect(
        () => HermesRelayProtocolDescriptor.fromJson(malformed),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('parses exact answer and Stop results and rejects identity drift', () {
    final answer = HermesRelayPromptAnswerAccepted.fromJson(
      _answerResultJson(),
    );
    expect(answer.answerId, '22222222-2222-4222-8222-222222222222');
    expect(answer.optionId, 'once');
    final stop = HermesRelayStopRequested.fromJson(_stopResultJson());
    expect(stop.clientActionId, '33333333-3333-4333-8333-333333333333');

    for (final malformed in <Map<String, Object?>>[
      _answerResultJson()..['state'] = 'acknowledged',
      _answerResultJson()..['promptId'] = 'ABCDEF.12345678',
      _answerResultJson()..['answerId'] = 'not-a-uuid',
      _answerResultJson()..['sequence'] = 0,
      _answerResultJson()..['extra'] = true,
      _stopResultJson()..['state'] = 'stopped',
      _stopResultJson()..['clientActionId'] = 'not-a-uuid',
      _stopResultJson()..['extra'] = true,
    ]) {
      expect(
        () => malformed.containsKey('promptId')
            ? HermesRelayPromptAnswerAccepted.fromJson(malformed)
            : HermesRelayStopRequested.fromJson(malformed),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });
}

Map<String, Object?> _eventJson({required int sequence}) => {
  'eventId': 'event-$sequence',
  'sequence': sequence,
  'createdAt': 1788244496000,
  'type': 'message_created',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'messageId': 'message-$sequence',
  'direction': 'hermes_to_app',
  'content': 'content',
  'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
};

Map<String, Object?> _eventsPage(Map<String, Object?> event) => {
  'protocolVersion': 2,
  'kind': 'events',
  'deviceGeneration': _generation,
  'events': [event],
  'nextCursor': 1,
};

Map<String, Object?> _emptyPage() => {
  'protocolVersion': 2,
  'kind': 'empty',
  'deviceGeneration': _generation,
  'events': <Object?>[],
  'nextCursor': 0,
};

Map<String, Object?> _gapPage() => {
  'protocolVersion': 2,
  'kind': 'gap',
  'deviceGeneration': _generation,
  'events': <Object?>[],
  'gap': {
    'fromExclusive': 0,
    'throughCursor': 2,
    'reason': 'history_unavailable',
  },
  'nextCursor': 2,
};

Map<String, Object?> _answerResultJson() => {
  'protocolVersion': 2,
  'type': 'prompt_answer_accepted',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'promptMessageId': 'prompt-message',
  'promptId': 'abcdef.12345678',
  'answerId': '22222222-2222-4222-8222-222222222222',
  'optionId': 'once',
  'state': 'submitted',
  'bufferId': 'buffer-one',
  'eventId': 'event-one',
  'sequence': 4,
};

Map<String, Object?> _stopResultJson() => {
  'protocolVersion': 2,
  'type': 'stop_requested',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'clientActionId': '33333333-3333-4333-8333-333333333333',
  'state': 'requested',
};
