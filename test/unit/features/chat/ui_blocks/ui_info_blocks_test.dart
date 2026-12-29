// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../../../widget/chat/ui_blocks_info_fixtures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

void main() {
  const expected = {
    'facts': [
      'Trip notes',
      'Route: Sendero de los Sentidos',
      'Time: 45 minutes',
    ],
    'proscons': [
      'Pros:',
      '- Walk to cafés and the seafront',
      'Cons:',
      '- City traffic at busy times',
    ],
    'scorecard': ['8.5 / 10', 'Walkable centre: 9 / 10'],
    'timeline': [
      'Fri 23 Oct · Arrive in Santa Cruz',
      'Settle in, then take a short seafront walk.',
    ],
    'compare': ['€90 / night', '€85 / night'],
  };
  for (final entry in expected.entries) {
    test('${entry.key} parses and copies readable facts', () {
      final source = jsonEncode(infoBlockPayloads[entry.key]);
      expect(parseUiBlock(source), isNot(isA<UiBlockInvalid>()));
      for (final style in UiPlainTextStyle.values) {
        final text = uiBlocksToPlainText('```ui\n$source\n```', style: style);
        for (final line in entry.value) {
          expect(text, contains(line));
        }
      }
    });
  }

  test('callout parses and plain copy keeps inline meaning', () {
    const source =
        '{"type":"callout","kind":"warning","title":"Before you go","text":"Bring **water** and a *jacket*."}';
    expect(parseUiBlock(source), isNot(isA<UiBlockInvalid>()));
    expect(
      uiBlocksToPlainText('```ui\n$source\n```', style: UiPlainTextStyle.plain),
      'Before you go\nBring water and a jacket.',
    );
  });
  UiBlock parse(Map<String, Object?> payload) =>
      parseUiBlock(jsonEncode(payload));
  Map<String, Object?> fixture(String type) =>
      jsonDecode(jsonEncode(infoBlockPayloads[type])) as Map<String, Object?>;
  void rejects(Map<String, Object?> payload, UiBlockInvalidReason reason) {
    expect((parse(payload) as UiBlockInvalid).reason, reason);
  }

  for (final entry in {
    'callout': ['kind', 'text'],
    'facts': ['items'],
    'proscons': ['pros', 'cons'],
    'scorecard': ['score', 'caption', 'criteria'],
    'timeline': ['items'],
  }.entries) {
    for (final field in entry.value) {
      test('${entry.key} rejects missing or mistyped $field', () {
        rejects(
          fixture(entry.key)..remove(field),
          UiBlockInvalidReason.missingField,
        );
        rejects(
          fixture(entry.key)..[field] = false,
          UiBlockInvalidReason.wrongType,
        );
      });
    }
  }

  for (final (type, field, limit) in [
    ('facts', 'items', 16),
    ('proscons', 'pros', 8),
    ('proscons', 'cons', 8),
    ('scorecard', 'criteria', 8),
    ('timeline', 'items', 20),
  ]) {
    test('$type $field accepts the limit and rejects the next item', () {
      final payload = fixture(type);
      final item = (payload[field] as List).first;
      payload[field] = List.filled(limit, item);
      expect(parse(payload), isNot(isA<UiBlockInvalid>()));
      payload[field] = List.filled(limit + 1, item);
      rejects(payload, UiBlockInvalidReason.tooMany);
      payload[field] = [false];
      rejects(payload, UiBlockInvalidReason.wrongType);
    });
  }

  test('facts and timelines reject missing nested labels', () {
    rejects(
      fixture('facts')
        ..['items'] = [
          {'value': 'Water'},
        ],
      UiBlockInvalidReason.missingField,
    );
    rejects(
      fixture('timeline')
        ..['items'] = [
          {'date': 'Fri'},
        ],
      UiBlockInvalidReason.missingField,
    );
    rejects(
      fixture('timeline')
        ..['items'] = [
          {'title': 'Arrive'},
        ],
      UiBlockInvalidReason.missingField,
    );
  });

  test('empty decision cards are rejected and one-sided tradeoffs work', () {
    for (final type in ['facts', 'timeline']) {
      rejects(fixture(type)..['items'] = [], UiBlockInvalidReason.outOfRange);
    }
    rejects(
      fixture('proscons')
        ..['pros'] = []
        ..['cons'] = [],
      UiBlockInvalidReason.outOfRange,
    );
    final source = jsonEncode(fixture('proscons')..['cons'] = []);
    expect(parseUiBlock(source), isA<UiProsconsBlock>());
    final copy = uiBlocksToPlainText(
      '```ui\n$source\n```',
      prosLabel: 'Za',
      consLabel: 'Protiv',
    );
    expect(copy, contains('Za:'));
    expect(copy, isNot(contains('Protiv:')));
  });

  test('scorecard uses one scale and rejects impossible numbers', () {
    expect((parse(fixture('scorecard')) as UiScorecardBlock).outOf, 10);
    for (final change in [
      {'score': -1},
      {'score': 11},
      {'outOf': 0},
      {'outOf': -5},
      {'outOf': 5},
      {
        'criteria': [
          {'label': 'Fit', 'score': 11},
        ],
      },
      {
        'criteria': [
          {'label': 'Fit', 'score': -1},
        ],
      },
    ]) {
      rejects(
        fixture('scorecard')..addAll(change),
        UiBlockInvalidReason.outOfRange,
      );
    }
    rejects(
      fixture('scorecard')
        ..['criteria'] = [
          {'label': 'Fit'},
        ],
      UiBlockInvalidReason.missingField,
    );
    expect(
      parse(fixture('scorecard')..['score'] = '8.5'),
      isA<UiScorecardBlock>().having((b) => b.score, 'score', 8.5),
    );
    rejects(
      fixture('scorecard')..['score'] = '8.5 points',
      UiBlockInvalidReason.wrongType,
    );
    for (final source in ['1e999', '-1e999']) {
      final payload = jsonEncode(
        fixture('scorecard'),
      ).replaceFirst('8.5', source);
      expect(
        (parseUiBlock(payload) as UiBlockInvalid).reason,
        UiBlockInvalidReason.outOfRange,
      );
    }
    final custom =
        parse(fixture('scorecard')..['outOf'] = 100) as UiScorecardBlock;
    expect(custom.outOf, 100);
  });

  test(
    'callout accepts every tone and bounds Unicode without splitting it',
    () {
      for (final kind in ['tip', 'note', 'warning', 'important', 'success']) {
        expect(
          parse(fixture('callout')..['kind'] = kind),
          isA<UiCalloutBlock>(),
        );
      }
      rejects(
        fixture('callout')..['kind'] = 'error',
        UiBlockInvalidReason.outOfRange,
      );
      final block =
          parse(fixture('callout')..['text'] = '🌋' * 2001) as UiCalloutBlock;
      expect(block.text.runes.length, 2000);
      expect(block.text.endsWith('🌋…'), isTrue);
      final source = jsonEncode(fixture('callout'));
      expect(
        uiBlocksToPlainText(
          '```ui\n$source\n```',
          style: UiPlainTextStyle.plain,
        ),
        contains('park guide (https://example.org/park)'),
      );
    },
  );

  test(
    'compare keeps v1 defaults and validates price, pick and saved expansions',
    () {
      final old =
          parse({
                'type': 'compare',
                'items': [
                  {'name': 'A'},
                  {'name': 'B'},
                ],
              })
              as UiCompareBlock;
      expect(old.items.first.pick, isFalse);
      expect(old.items.first.price, isNull);
      final block = parse(fixture('compare')) as UiCompareBlock;
      expect(block.items[1].pick, isTrue);
      expect(block.items[1].price, '€85 / night');
      expect(
        UiBlockState.validate(block, {
          'expanded': [0, 2, 2, -1, 99, '1'],
        }),
        {
          'expanded': [0, 2],
        },
      );
      final noDetails = parse({
        'type': 'compare',
        'items': [
          {'name': 'A'},
          {'name': 'B'},
        ],
      });
      expect(
        UiBlockState.validate(noDetails, {
          'expanded': [0],
        }),
        {'expanded': []},
      );
      rejects({
        'type': 'compare',
        'items': [
          {'name': 'A', 'pick': 'true'},
          {'name': 'B'},
        ],
      }, UiBlockInvalidReason.wrongType);
      rejects({
        'type': 'compare',
        'items': [
          {'name': 'A', 'price': 30},
          {'name': 'B'},
        ],
      }, UiBlockInvalidReason.wrongType);
    },
  );
}
