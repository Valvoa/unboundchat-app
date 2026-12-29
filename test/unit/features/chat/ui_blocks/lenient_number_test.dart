// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'eval_rejection_fixtures.dart';

void main() {
  UiBlock chartValue(Object? value) {
    final data = jsonDecode(evalSource('chart')) as Map<String, dynamic>;
    return parseUiBlock(
      jsonEncode({
        ...data,
        'labels': ['January'],
        'series': [
          {
            'name': 'Orders',
            'values': [value],
          },
        ],
      }),
    );
  }

  test(
    'numeric fields accept exact decimal strings without guessing units',
    () {
      for (final (source, expected) in [
        ('12.5', 12.5),
        ('12.500', 12.5),
        ('1.25e1', 12.5),
        ('-12.5', -12.5),
        ('0.1', 0.1),
        ('0', 0.0),
        ('-0.0', 0.0),
      ]) {
        expect(
          chartValue(source),
          isA<UiChartBlock>().having(
            (b) => b.series.single.values.single,
            'value',
            expected,
          ),
          reason: source,
        );
      }
      for (final value in [
        '12,5',
        '12.5 kg',
        '12%',
        '',
        ' 12.5 ',
        '0x10',
        'NaN',
        'Infinity',
        '12\n',
        '+12',
        '01',
        '1_000',
        '1e999',
        '1e-999',
        '9007199254740993',
        '0.10000000000000001',
        true,
        null,
      ]) {
        expect(chartValue(value), isA<UiBlockInvalid>(), reason: '$value');
      }
    },
  );

  test('numeric strings still obey ranges and string fields stay strings', () {
    UiBlock rating(String value) => parseUiBlock(
      jsonEncode({
        'type': 'scorecard',
        'score': value,
        'outOf': '10',
        'caption': 'Rating',
        'criteria': [
          {'label': 'Fit', 'score': '8.5'},
        ],
      }),
    );
    expect(
      rating('8.5'),
      isA<UiScorecardBlock>().having((b) => b.score, 'score', 8.5),
    );
    for (final value in ['10.1', '-0.1']) {
      expect(rating(value), isA<UiBlockInvalid>(), reason: value);
    }
    expect(
      parseUiBlock('{"type":"place","name":"Museum","lat":"91","lng":"0"}'),
      isA<UiBlockInvalid>(),
    );
    expect(
      parseUiBlock(
        '{"type":"stats","items":[{"label":"Price","value":"12.5"}]}',
      ),
      isA<UiStatsBlock>().having((b) => b.items.single.value, 'text', '12.5'),
    );
    expect(
      parseUiBlock(
        '{"type":"table","columns":[{"label":"Code"}],"rows":[["0012"]]}',
      ),
      isA<UiTableBlock>().having((b) => b.rows.single.single, 'cell', '0012'),
    );
  });

  test('false allDay and future keys already work without normalization', () {
    expect(
      parseUiBlock('''{"type":"event","title":"Trip",
        "start":"2026-10-20T10:00:00+01:00","allDay":false,
        "future":{"value":"anything"}}'''),
      isA<UiEventBlock>().having((b) => b.allDay, 'all day', isFalse),
    );
    expect(
      parseUiBlock('''{"type":"event","title":"Trip",
        "start":"2026-10-20T10:00:00+01:00","allDay":"false"}'''),
      isA<UiBlockInvalid>(),
    );
  });
}
