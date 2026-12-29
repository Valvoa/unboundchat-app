// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:test/test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

void main() {
  test('maps another app device event only from relay direction', () {
    final event = HermesRelayEventDto.fromJson({
      'eventId': 'event-user',
      'sequence': 7,
      'createdAt': 1788244496789,
      'type': 'message_created',
      'gatewayId': 'gateway-one',
      'channelId': 'channel-one',
      'messageId': 'shared-client-id',
      'direction': 'app_to_hermes',
      'content': 'sent on another device',
    }).toRemoteEvent();

    expect(event.direction, HermesMessageDirection.outbound);
    expect(event.author, HermesMessageAuthor.user);
    expect(event.relayMessageId, 'shared-client-id');
    expect(event.clientMessageId, 'shared-client-id');
    expect(event.createdAt, DateTime.utc(2026, 9, 1, 6, 34, 56, 789));
    expect(event.kind, HermesRemoteEventKind.message);
  });

  test('maps Hermes create and edit as assistant with exact UTC time', () {
    for (final type in ['message_created', 'message_edited']) {
      final event = HermesRelayEventDto.fromJson({
        'eventId': 'event-$type',
        'sequence': type == 'message_created' ? 8 : 9,
        'createdAt': 1788244496789,
        'type': type,
        'gatewayId': 'gateway-one',
        'channelId': 'channel-one',
        'messageId': 'hermes-message',
        'direction': 'hermes_to_app',
        'content': 'Hermes text',
      }).toRemoteEvent();

      expect(event.direction, HermesMessageDirection.inbound);
      expect(event.author, HermesMessageAuthor.assistant);
      expect(event.relayMessageId, 'hermes-message');
      expect(event.clientMessageId, isNull);
      expect(event.createdAt.isUtc, isTrue);
      expect(event.createdAt.millisecondsSinceEpoch, 1788244496789);
      expect(
        event.kind,
        type == 'message_created'
            ? HermesRemoteEventKind.message
            : HermesRemoteEventKind.edit,
      );
    }
  });

  test('fails closed for malformed direction type and time', () {
    final base = <String, Object?>{
      'eventId': 'event-one',
      'sequence': 1,
      'createdAt': 1788244496789,
      'type': 'message_created',
      'gatewayId': 'gateway-one',
      'channelId': 'channel-one',
      'messageId': 'message-one',
      'direction': 'app_to_hermes',
      'content': 'text',
    };
    for (final bad in [
      {...base, 'direction': 'unknown'},
      {...base}..remove('direction'),
      {...base, 'type': 'message_deleted'},
      {...base}..remove('type'),
      {...base}..remove('messageId'),
      {...base, 'eventId': ''},
      {...base}..remove('sequence'),
      {...base, 'sequence': 0},
      {...base}..remove('createdAt'),
      {...base, 'createdAt': 1788244496789.0},
      {...base, 'createdAt': -1},
    ]) {
      expect(
        () => HermesRelayEventDto.fromJson(bad),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('requires exact plain-text metadata only on v2 events', () {
    final v2 = <String, Object?>{
      'eventId': 'event-v2',
      'sequence': 1,
      'createdAt': 1788244496789,
      'type': 'message_created',
      'gatewayId': 'gateway-one',
      'channelId': 'channel-one',
      'messageId': 'message-one',
      'direction': 'hermes_to_app',
      'content': 'text',
      'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
    };

    final parsed = HermesRelayEventDto.fromV2Json(v2);
    expect(parsed.metadata?.version, 1);
    expect(() => HermesRelayEventDto.fromJson(v2), throwsA(isA<Exception>()));
    expect(
      () => HermesRelayEventDto.fromV2Json({...v2}..remove('metadata')),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(
      () => HermesRelayEventDto.fromV2Json({
        ...v2,
        'metadata': {
          'version': 1.0,
          'contentKind': 'text',
          'textFormat': 'plain',
        },
      }),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('rich v2 metadata keeps optional field presence', () {
    final parsed = HermesRelayEventDto.fromV2Json(
      _richEvent(
        textFormat: 'markdown',
        replyToMessageId: null,
        reactions: [
          {'actor': 'hermes', 'emoji': '✅'},
        ],
      ),
      effectiveCapabilities: _allRichCapabilities,
    ).toRemoteEvent();
    expect(parsed.metadata?.textFormat, HermesTextFormat.markdown);
    expect(parsed.metadata?.replyToRelayMessageId.isPresent, isTrue);
    expect(parsed.metadata?.replyToRelayMessageId.value, isNull);
    expect(parsed.metadata?.reactions.value?.single.emoji, '✅');

    final absentParsed = HermesRelayEventDto.fromV2Json(
      _richEvent(),
      effectiveCapabilities: _allRichCapabilities,
    ).toRemoteEvent();
    expect(absentParsed.metadata?.replyToRelayMessageId.isPresent, isFalse);
    expect(absentParsed.metadata?.reactions.isPresent, isFalse);
  });

  test('long text is accepted only for a negotiated Hermes event', () {
    final full = List.filled(5000, '😀').join();
    expect(full.length, 10000);
    final wire = _richEvent(content: full);
    final parsed = HermesRelayEventDto.fromV2Json(
      wire,
      effectiveCapabilities: {..._allRichCapabilities, 'long_text'},
    );
    expect(parsed.content, full);

    expect(
      () => HermesRelayEventDto.fromV2Json(
        wire,
        effectiveCapabilities: _allRichCapabilities,
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _richEvent(content: full, direction: 'app_to_hermes'),
        effectiveCapabilities: {..._allRichCapabilities, 'long_text'},
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _richEvent(content: '${'x'.padRight(10000, 'x')}x'),
        effectiveCapabilities: {..._allRichCapabilities, 'long_text'},
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction snapshot accepts empty and exact boundaries', () {
    expect(_parseReactions(const []), isEmpty);

    final maximumPairs = List.generate(
      32,
      (index) => {
        'actor': 'hermes',
        'emoji': 'reaction-${index.toString().padLeft(2, '0')}',
      },
    );
    expect(_parseReactions(maximumPairs), hasLength(32));

    final maximumUnicodeEmoji = List.filled(32, '😀').join();
    expect(maximumUnicodeEmoji.runes, hasLength(32));
    expect(utf8.encode(maximumUnicodeEmoji), hasLength(128));
    expect(_parseReactions(_oneReaction(maximumUnicodeEmoji)), hasLength(1));
  });

  test('reaction validator rejects a non-Hermes actor', () {
    expect(
      () => _parseReactions([
        {'actor': 'owner', 'emoji': '✅'},
      ]),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction validator rejects duplicate pairs', () {
    expect(
      () => _parseReactions([
        {'actor': 'hermes', 'emoji': '✅'},
        {'actor': 'hermes', 'emoji': '✅'},
      ]),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction validator rejects unsorted pairs', () {
    expect(
      () => _parseReactions([
        {'actor': 'hermes', 'emoji': 'z'},
        {'actor': 'hermes', 'emoji': 'a'},
      ]),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction validator rejects empty and null values', () {
    for (final reactions in <Object?>[
      null,
      _oneReaction(''),
      [
        {'actor': 'hermes', 'emoji': null},
      ],
    ]) {
      expect(
        () => _parseReactions(reactions),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('reaction validator rejects 33 pairs', () {
    final tooMany = List.generate(
      33,
      (index) => {
        'actor': 'hermes',
        'emoji': 'reaction-${index.toString().padLeft(2, '0')}',
      },
    );
    expect(
      () => _parseReactions(tooMany),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction validator rejects over 32 Unicode codepoints', () {
    final tooLong = List.filled(33, 'a').join();
    expect(tooLong.runes, hasLength(33));
    expect(utf8.encode(tooLong).length, lessThan(128));
    expect(
      () => _parseReactions(_oneReaction(tooLong)),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction validator rejects over 128 UTF-8 bytes', () {
    final tooLarge = List.filled(33, '😀').join();
    expect(tooLarge.runes, hasLength(33));
    expect(utf8.encode(tooLarge).length, greaterThan(128));
    // One Unicode codepoint uses at most four UTF-8 bytes. Therefore a value
    // over 128 bytes must also cross the 32-codepoint limit.
    expect(
      () => _parseReactions(_oneReaction(tooLarge)),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('reaction capability admission stays independent', () {
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _richEvent(reactions: _oneReaction('✅')),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _richEvent(textFormat: 'markdown'),
        effectiveCapabilities: _reactionCapabilities,
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(
      () => HermesRelayEventDto.fromV2Json(
        _richEvent(version: 3),
        effectiveCapabilities: _allRichCapabilities,
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('prompt metadata parses only with its effective capability', () {
    final event = HermesRelayEventDto.fromV2Json(
      _promptEvent(),
      effectiveCapabilities: const {
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        'interactive_prompts',
      },
    ).toRemoteEvent();

    expect(event.metadata, isNull);
    expect(event.prompt?.body, 'Allow this action?');
    expect(event.prompt?.promptId, 'abcdef.12345678');
    expect(event.prompt?.kind, HermesPromptKind.approval);
    expect(event.prompt?.options.map((option) => option.id), ['once', 'deny']);
    expect(event.prompt?.state, HermesPromptState.open);
    expect(event.prompt?.ownerEvidence, HermesPromptOwnerEvidence.matching);
    expect(event.prompt?.selectedOptionId, isNull);

    expect(
      () => HermesRelayEventDto.fromV2Json(_promptEvent()),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('prompt metadata rejects malformed and cross-kind variants', () {
    final malformed = <Map<String, Object?>>[
      _promptEvent(promptPatch: {'promptId': 'ABCDEF.12345678'}),
      _promptEvent(promptPatch: {'body': ''}),
      _promptEvent(promptPatch: {'version': 1.0}),
      _promptEvent(promptPatch: {'kind': 'future'}),
      _promptEvent(promptPatch: {'state': 'future'}),
      _promptEvent(promptPatch: {'ownerEvidence': 'future'}),
      _promptEvent(promptPatch: {'selectedOptionId': 'session'}),
      _promptEvent(
        promptPatch: {
          'options': [
            {'id': 'once', 'label': 'Allow Once', 'style': null},
            {'id': 'deny', 'label': 'Deny', 'style': 'danger'},
          ],
        },
      ),
      _promptEvent(
        promptPatch: {
          'kind': 'clarify',
          'options': [
            {'id': 'c0', 'label': 'One'},
            {'id': 'deny', 'label': 'Deny', 'style': 'danger'},
          ],
        },
      ),
      _promptEvent(metadataPatch: {'textFormat': 'markdown'}),
      _promptEvent(metadataPatch: {'reactions': <Object?>[]}),
    ];

    for (final wire in malformed) {
      expect(
        () => HermesRelayEventDto.fromV2Json(
          wire,
          effectiveCapabilities: const {
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
            'interactive_prompts',
          },
        ),
        throwsA(isA<HermesRelayWireException>()),
        reason: '$wire',
      );
    }
  });

  test('clarification prompt admits its exact ordered stock family', () {
    final event = HermesRelayEventDto.fromV2Json(
      _promptEvent(
        promptPatch: {
          'kind': 'clarify',
          'options': [
            {'id': 'c0', 'label': 'First'},
            {'id': 'c1', 'label': 'Second'},
            {'id': 'other', 'label': '✏️ Other (type your answer)'},
          ],
        },
      ),
      effectiveCapabilities: const {
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        'interactive_prompts',
      },
    ).toRemoteEvent();
    expect(event.prompt?.kind, HermesPromptKind.clarify);
    expect(event.prompt?.options.map((option) => option.id), [
      'c0',
      'c1',
      'other',
    ]);
  });
}

const _reactionCapabilities = <String>{
  'typed_text_actions',
  'typed_text_events',
  'history_gaps',
  'reaction_snapshots',
};

const _allRichCapabilities = <String>{
  ..._reactionCapabilities,
  'reply_references',
  'rich_text_events',
};

List<Map<String, Object?>> _oneReaction(Object? emoji) => [
  {'actor': 'hermes', 'emoji': emoji},
];

List<HermesReaction> _parseReactions(Object? reactions) =>
    HermesRelayEventDto.fromV2Json(
      _richEvent(reactions: reactions),
      effectiveCapabilities: _reactionCapabilities,
    ).toRemoteEvent().metadata!.reactions.value!;

Map<String, Object?> _richEvent({
  int version = 2,
  String textFormat = 'plain',
  String content = 'rich text',
  String direction = 'hermes_to_app',
  Object? replyToMessageId = _absentWireField,
  Object? reactions = _absentWireField,
}) => {
  'eventId': 'event-rich',
  'sequence': 3,
  'createdAt': 1788244496789,
  'type': 'message_edited',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'messageId': 'message-one',
  'direction': direction,
  'content': content,
  'metadata': {
    'version': version,
    'contentKind': 'text',
    'textFormat': textFormat,
    if (!identical(replyToMessageId, _absentWireField))
      'replyToMessageId': replyToMessageId,
    if (!identical(reactions, _absentWireField)) 'reactions': reactions,
  },
};

const _absentWireField = Object();

Map<String, Object?> _promptEvent({
  Map<String, Object?> promptPatch = const {},
  Map<String, Object?> metadataPatch = const {},
}) {
  final prompt = <String, Object?>{
    'version': 1,
    'body': 'Allow this action?',
    'promptId': 'abcdef.12345678',
    'kind': 'approval',
    'options': [
      {'id': 'once', 'label': 'Allow Once', 'style': 'primary'},
      {'id': 'deny', 'label': 'Deny', 'style': 'danger'},
    ],
    'state': 'open',
    'ownerEvidence': 'matching',
    'selectedOptionId': null,
    ...promptPatch,
  };
  return {
    'eventId': 'prompt-event',
    'sequence': 4,
    'createdAt': 1788244496789,
    'type': 'message_created',
    'gatewayId': 'gateway-one',
    'channelId': 'channel-one',
    'messageId': 'prompt-message',
    'direction': 'hermes_to_app',
    'content': 'Allow this action?',
    'metadata': {
      'version': 2,
      'contentKind': 'prompt',
      'textFormat': 'plain',
      'prompt': prompt,
      ...metadataPatch,
    },
  };
}
