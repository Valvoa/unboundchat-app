// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'eval_rejection_fixtures.dart';

UiBlock parse(Map<String, dynamic> data) => parseUiBlock(jsonEncode(data));

void main() {
  test('an alias never replaces an explicit null required type', () {
    expect(
      parseUiBlock(
        '{"type":null,"servings":1,"ingredients":[{"qty":1,"name":"egg"}],"steps":["Cook"]}',
        impliedType: 'recipe',
      ),
      isA<UiBlockInvalid>(),
    );
  });
  test('exact model chart also tolerates null optional metadata', () {
    final data = jsonDecode(evalSource('chart')) as Map<String, dynamic>;
    expect(
      parse({...data, 'title': null, 'unit': null, 'stacked': null}),
      isA<UiChartBlock>()
          .having((b) => b.title, 'title', isNull)
          .having((b) => b.unit, 'unit', isNull)
          .having((b) => b.stacked, 'stacked', isFalse),
    );
    expect(parse({...data, 'labels': null}), isA<UiBlockInvalid>());
    expect(
      parse({
        ...data,
        'series': [
          {
            'name': null,
            'values': [12, 18, 15, 24],
          },
        ],
      }),
      isA<UiBlockInvalid>(),
    );
  });

  test('nested optional score values stay absent instead of becoming zero', () {
    final data = jsonDecode(evalSource('score')) as Map<String, dynamic>;
    expect(
      parse({
        ...data,
        'minute': null,
        'events': null,
        'home': {'name': 'Тенерифе', 'score': null, 'short': null},
        'away': {'name': 'Малага', 'score': null},
      }),
      isA<UiScoreBlock>()
          .having((b) => b.home.score, 'home score', isNull)
          .having((b) => b.away.score, 'away score', isNull)
          .having((b) => b.events, 'events', isEmpty),
    );
    expect(
      parse({
        ...data,
        'home': {'name': null},
      }),
      isA<UiBlockInvalid>(),
    );
    expect(
      parse({
        ...data,
        'home': {'name': 'Тенерифе', 'score': null},
      }),
      isA<UiBlockInvalid>(),
    );
  });

  for (final entry in uiBlockCatalog) {
    test(
      '${entry.type}: null and absent members obey the same field rules',
      () {
        final data = jsonDecode(entry.example) as Map<String, dynamic>;
        for (final key in data.keys) {
          final without = parse({...data}..remove(key));
          final withNull = parse({...data, key: null});
          expect(withNull.runtimeType, without.runtimeType, reason: key);
        }
      },
    );
  }

  test(
    'null array entries remain errors; table empty cells keep their place',
    () {
      expect(
        parse({
          'type': 'chart',
          'kind': 'line',
          'labels': ['Jan'],
          'series': [
            {
              'name': 'Orders',
              'values': [null],
            },
          ],
        }),
        isA<UiBlockInvalid>(),
      );
      expect(
        parse({
          'type': 'table',
          'columns': [
            {'label': 'First'},
            {'label': 'Second'},
          ],
          'rows': [
            [null, 12],
          ],
        }),
        isA<UiTableBlock>().having((b) => b.rows.single, 'row', [null, 12]),
      );
    },
  );

  test('null cannot hide a bad URL, required value or unknown enum', () {
    for (final data in [
      {'type': 'event', 'title': 'Trip', 'start': null},
      {'type': 'quote', 'text': 'Words', 'author': null},
      {
        'type': 'quote',
        'text': 'Words',
        'author': 'AP',
        'source': null,
        'url': 'javascript:alert(1)',
      },
      {
        'type': 'news',
        'title': 'News',
        'summary': 'Facts',
        'region': null,
        'urgency': 'urgent',
      },
    ]) {
      expect(parse(data), isA<UiBlockInvalid>());
    }
  });
}
