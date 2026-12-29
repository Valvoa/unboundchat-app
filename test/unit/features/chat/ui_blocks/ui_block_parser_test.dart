// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'large_table_fixture.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_limits.dart';

Map<String, Object?> chart({
  int labels = 2,
  int series = 1,
  String kind = 'bar',
}) => {
  'type': 'chart',
  'kind': kind,
  'labels': List.generate(labels, (i) => 'L$i'),
  'series': List.generate(
    series,
    (i) => {'name': 'S$i', 'values': List.filled(labels, 1)},
  ),
};
Map<String, Object?> table({int columns = 2, int rows = 1}) => {
  'type': 'table',
  'columns': List.generate(columns, (i) => {'label': 'C$i'}),
  'rows': List.generate(rows, (i) => List.filled(columns, i)),
};
Map<String, Object?> form({
  int count = 1,
  String kind = 'text',
  Map<String, Object?> extra = const {},
}) => {
  'type': 'form',
  'fields': List.generate(
    count,
    (i) => {'id': 'f$i', 'label': 'F$i', 'kind': kind, ...extra},
  ),
};
Map<String, Object?> calc({
  int inputs = 1,
  int outputs = 1,
  Map<String, Object?> input = const {},
  Map<String, Object?> output = const {},
}) => {
  'type': 'calc',
  'inputs': List.generate(
    inputs,
    (i) => {
      'id': 'x$i',
      'label': 'X$i',
      'min': 0,
      'max': 10,
      'default': 2,
      ...input,
    },
  ),
  'outputs': List.generate(
    outputs,
    (i) => {'label': 'Y$i', 'formula': 'x0 * 2', ...output},
  ),
};
Map<String, Object?> items(String type, int count) => {
  'type': type,
  type == 'choices' ? 'options' : 'items': List.generate(
    count,
    (i) => switch (type) {
      'compare' => {'name': 'Name$i'},
      'steps' => {'title': 'Step$i'},
      'stats' => {'label': 'Label$i', 'value': 'Value$i'},
      _ => {'label': 'Choice$i'},
    },
  ),
};
UiBlock parse(Map<String, Object?> value) => parseUiBlock(jsonEncode(value));
void rejects(Map<String, Object?> value, UiBlockInvalidReason reason) {
  final source = jsonEncode(value);
  final result = parseUiBlock(source);
  expect(result, isA<UiBlockInvalid>());
  expect((result as UiBlockInvalid).reason, reason);
  expect(result.source, source);
}

void main() {
  test('60-row six-column CSV visual is accepted', () {
    final source = largeTableSource();
    expect(utf8.encode(source), hasLength(19055));
    expect(parseUiBlock(source), isA<UiTableBlock>());
  });

  test('one valid example per type and all titles survive', () {
    final examples = [
      chart(),
      table(),
      items('compare', 2),
      items('steps', 1),
      items('stats', 1),
      items('choices', 2),
      form(),
      calc(),
    ];
    final matchers = [
      isA<UiChartBlock>(),
      isA<UiTableBlock>(),
      isA<UiCompareBlock>(),
      isA<UiStepsBlock>(),
      isA<UiStatsBlock>(),
      isA<UiChoicesBlock>(),
      isA<UiFormBlock>(),
      isA<UiCalcBlock>(),
    ];
    for (var i = 0; i < examples.length; i++) {
      final block = parse({...examples[i], 'v': 1, 'title': ' Title '});
      expect(block, matchers[i]);
      expect(block.title, 'Title');
    }
  });

  test('all invalid reasons remain visible with raw source', () {
    final examples = <String, UiBlockInvalidReason>{
      ' ' * (UiBlockLimits.maxSourceBytes + 1): UiBlockInvalidReason.tooLarge,
      '{': UiBlockInvalidReason.malformedJson,
      '[]': UiBlockInvalidReason.notAnObject,
      '{"v":2,"type":"stats"}': UiBlockInvalidReason.unsupportedVersion,
      '{"type":"alien"}': UiBlockInvalidReason.unknownType,
      '{}': UiBlockInvalidReason.missingField,
      '{"type":2}': UiBlockInvalidReason.wrongType,
      '{"type":"stats","items":[]}': UiBlockInvalidReason.outOfRange,
      jsonEncode(items('stats', 5)): UiBlockInvalidReason.tooMany,
    };
    for (final entry in examples.entries) {
      final result = parseUiBlock(entry.key) as UiBlockInvalid;
      expect(result.reason, entry.value);
      expect(result.source, entry.key);
    }
    expect(examples.values.toSet(), UiBlockInvalidReason.values.toSet());
    expect(parse({'type': 'alien', 'title': ' Kept '}).title, 'Kept');
  });

  test('collection caps accept exact limit and reject limit plus one', () {
    final cases = <(int, Map<String, Object?> Function(int))>[
      (50, (n) => chart(labels: n)),
      (4, (n) => chart(series: n)),
      (8, (n) => chart(labels: n, kind: 'pie')),
      (1, (n) => chart(series: n, kind: 'pie')),
      (8, (n) => table(columns: n)),
      (100, (n) => table(rows: n)),
      (4, (n) => items('compare', n)),
      (20, (n) => items('steps', n)),
      (4, (n) => items('stats', n)),
      (6, (n) => items('choices', n)),
      (8, (n) => form(count: n)),
      (6, (n) => calc(inputs: n)),
      (4, (n) => calc(outputs: n)),
      (
        12,
        (n) => form(
          kind: 'select',
          extra: {'options': List.generate(n, (i) => '$i')},
        ),
      ),
      for (final key in ['highlights', 'pros', 'cons'])
        (
          6,
          (n) => {
            'type': 'compare',
            'items': [
              {'name': 'A', key: List.filled(n, 'x')},
              {'name': 'B'},
            ],
          },
        ),
    ];
    for (final (limit, build) in cases) {
      expect(
        parse(build(limit)),
        isNot(isA<UiBlockInvalid>()),
        reason: '${build(limit)}',
      );
      rejects(build(limit + 1), UiBlockInvalidReason.tooMany);
    }
  });

  test('minimum collection lengths and wrong list/member types', () {
    for (final value in [
      chart(labels: 0),
      chart(series: 0),
      table(columns: 0),
      table(rows: 0),
      items('compare', 1),
      items('steps', 0),
      items('stats', 0),
      items('choices', 1),
      form(count: 0),
      calc(inputs: 0),
      calc(outputs: 0),
      form(
        kind: 'select',
        extra: {
          'options': ['only'],
        },
      ),
    ]) {
      rejects(value, UiBlockInvalidReason.outOfRange);
    }
    for (final value in [
      {...items('stats', 1), 'items': 'bad'},
      {
        ...items('stats', 1),
        'items': [null],
      },
      {
        ...chart(),
        'labels': [1],
      },
      {
        ...table(),
        'rows': [false],
      },
      {
        ...table(columns: 1),
        'rows': [
          [true],
        ],
      },
      {
        ...form(),
        'fields': [{}],
      },
    ]) {
      expect(parse(value), isA<UiBlockInvalid>());
    }
  });

  test('pie requires a positive sum and nonnegative values', () {
    for (final values in [
      [0, 0],
      [-1, 2],
    ]) {
      rejects({
        ...chart(kind: 'pie'),
        'series': [
          {'name': 'S', 'values': values},
        ],
      }, UiBlockInvalidReason.outOfRange);
    }
    expect(
      parse({
        ...chart(kind: 'pie'),
        'series': [
          {
            'name': 'S',
            'values': [0, 1],
          },
        ],
      }),
      isA<UiChartBlock>(),
    );
    // Finite huge components still describe a positive mathematical sum.
    expect(
      parse({
        ...chart(kind: 'pie'),
        'series': [
          {
            'name': 'S',
            'values': [1e308, 1e308],
          },
        ],
      }),
      isA<UiChartBlock>(),
    );
    rejects({
      ...chart(kind: 'line'),
      'stacked': true,
    }, UiBlockInvalidReason.outOfRange);
    for (final kind in ['bar', 'area']) {
      expect(
        (parse({...chart(kind: kind), 'stacked': true}) as UiChartBlock)
            .stacked,
        isTrue,
      );
    }
    expect(parse(chart(kind: 'line')), isA<UiChartBlock>());
  });

  test('rectangular tables and equal chart series lengths are required', () {
    rejects({
      ...chart(),
      'series': [
        {
          'name': 'S',
          'values': [1],
        },
      ],
    }, UiBlockInvalidReason.outOfRange);
    rejects({
      ...table(),
      'rows': [
        [1],
      ],
    }, UiBlockInvalidReason.outOfRange);
    final block =
        parse({
              ...table(columns: 3),
              'rows': [
                [null, 2.5, ' cell '],
              ],
              'columns': [
                {'label': 'a'},
                {'label': 'b', 'align': 'end'},
                {'label': 'c', 'align': 'start'},
              ],
            })
            as UiTableBlock;
    expect(block.rows.single, [null, 2.5, 'cell']);
    expect(block.columns[1].align, UiColumnAlign.end);
  });

  test('overflowing JSON numbers are rejected wherever numbers are used', () {
    final examples = [
      '{"type":"chart","kind":"bar","labels":["a"],"series":[{"name":"s","values":[1e999]}]}',
      '{"type":"table","columns":[{"label":"a"}],"rows":[[1e999]]}',
      jsonEncode(form(kind: 'number', extra: {'min': 'OVERFLOW'})),
      jsonEncode(form(kind: 'number', extra: {'default': 'OVERFLOW'})),
      jsonEncode(calc(input: {'max': 'OVERFLOW'})),
    ];
    for (final source in examples) {
      final block =
          parseUiBlock(source.replaceAll('"OVERFLOW"', '1e999'))
              as UiBlockInvalid;
      expect(block.reason, UiBlockInvalidReason.outOfRange);
    }
  });

  test('ids use the exact grammar and are unique within each block', () {
    for (final id in ['', 'A', '1x', 'a-b', ' a', 'a\n', 'a' * 33]) {
      rejects(form(extra: {'id': id}), UiBlockInvalidReason.outOfRange);
      rejects(calc(input: {'id': id}), UiBlockInvalidReason.outOfRange);
    }
    rejects(
      form(count: 2, extra: {'id': 'same'}),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      calc(inputs: 2, input: {'id': 'same'}),
      UiBlockInvalidReason.outOfRange,
    );
    expect(parse(form(extra: {'id': 'a' * 32})), isA<UiFormBlock>());
    expect(parse(form(extra: {'id': 'a_b09'})), isA<UiFormBlock>());
    expect(
      parse(calc(input: {'id': 'a' * 32}, output: {'formula': 'a' * 32})),
      isA<UiCalcBlock>(),
    );
  });

  test('form kinds, options, bounds, steps, and defaults are validated', () {
    rejects(form(kind: 'select'), UiBlockInvalidReason.missingField);
    rejects(form(kind: 'slider'), UiBlockInvalidReason.missingField);
    rejects(
      form(kind: 'slider', extra: {'min': 1, 'max': 1}),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      form(kind: 'slider', extra: {'min': 2, 'max': 1}),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      form(kind: 'number', extra: {'min': 2, 'max': 1}),
      UiBlockInvalidReason.outOfRange,
    );
    for (final step in [0, -1]) {
      rejects(form(extra: {'step': step}), UiBlockInvalidReason.outOfRange);
      rejects(calc(input: {'step': step}), UiBlockInvalidReason.outOfRange);
    }
    for (final (kind, extra) in <(String, Map<String, Object?>)>[
      ('text', {'default': 'hi'}),
      ('toggle', {'default': false}),
      ('number', {'default': 2, 'min': 2, 'max': 2}),
      ('slider', {'default': 1, 'min': 1, 'max': 2, 'step': 0.1}),
      (
        'select',
        {
          'options': ['a', 'b'],
          'default': 'b',
        },
      ),
    ]) {
      expect(parse(form(kind: kind, extra: extra)), isA<UiFormBlock>());
    }
    for (final (kind, value) in [
      ('text', 1),
      ('number', '1 kg'),
      ('toggle', 'true'),
    ]) {
      rejects(
        form(kind: kind, extra: {'default': value}),
        UiBlockInvalidReason.wrongType,
      );
    }
    rejects(
      form(
        kind: 'select',
        extra: {
          'options': ['a', 'b'],
          'default': 'c',
        },
      ),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      form(kind: 'number', extra: {'max': 1, 'default': 2}),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(form(extra: {'required': 'true'}), UiBlockInvalidReason.wrongType);
    rejects(form(kind: 'mystery'), UiBlockInvalidReason.outOfRange);
  });

  test('calculator validates bounds, formula names, syntax and decimals', () {
    for (final value in [-1, 11]) {
      rejects(calc(input: {'default': value}), UiBlockInvalidReason.outOfRange);
    }
    for (final value in [0, 10]) {
      expect(parse(calc(input: {'default': value})), isA<UiCalcBlock>());
    }
    rejects(calc(input: {'min': 10}), UiBlockInvalidReason.outOfRange);
    for (final formula in [
      'missing + 1',
      'unknown(x0)',
      'x0 +',
      "x0${' ' * 199}",
    ]) {
      rejects(
        calc(output: {'formula': formula}),
        UiBlockInvalidReason.outOfRange,
      );
    }
    for (final decimals in [-1, 7]) {
      rejects(
        calc(output: {'decimals': decimals}),
        UiBlockInvalidReason.outOfRange,
      );
    }
    rejects(calc(output: {'decimals': 2.5}), UiBlockInvalidReason.wrongType);
    for (final decimals in [0, 6]) {
      expect(parse(calc(output: {'decimals': decimals})), isA<UiCalcBlock>());
    }
    expect(
      parse(calc(output: {'formula': "x0${' ' * 198}"})),
      isA<UiCalcBlock>(),
    );
    final block = parse(calc()) as UiCalcBlock;
    expect(block.outputs.single.compiledFormula.evaluate({'x0': 3}), 6);
    expect(block.outputs.single.decimals, 2);
  });

  test(
    'unknown keys ignored; missing version means one; other versions fail',
    () {
      expect(
        parse({
          ...items('stats', 1),
          'future': {
            'anything': [null, true],
          },
        }),
        isA<UiStatsBlock>(),
      );
      rejects({
        ...items('stats', 1),
        'v': 2,
      }, UiBlockInvalidReason.unsupportedVersion);
      rejects({
        ...items('stats', 1),
        'v': 0,
      }, UiBlockInvalidReason.unsupportedVersion);
      rejects({...items('stats', 1), 'v': '1'}, UiBlockInvalidReason.wrongType);
      expect(
        parse({...items('stats', 1), 'title': null}),
        isA<UiStatsBlock>().having((b) => b.title, 'title', isNull),
      );
    },
  );

  test(
    'strings trim and truncate by Unicode characters; units are hard capped',
    () {
      for (final size in [200, 201]) {
        final block =
            parse({...items('stats', 1), 'title': ' ${'😀' * size} '})
                as UiStatsBlock;
        expect(block.title!.runes.length, 200);
        expect(block.title!.endsWith('…'), size == 201);
      }
      for (final size in [120, 121]) {
        final block =
            parse({
                  ...table(columns: 1),
                  'rows': [
                    ['x' * size],
                  ],
                })
                as UiTableBlock;
        expect((block.rows.single.single as String).length, 120);
        expect((block.rows.single.single as String).endsWith('…'), size == 121);
      }
      for (final size in [400, 401]) {
        final block =
            parse({
                  'type': 'steps',
                  'items': [
                    {'title': 't', 'detail': 'x' * size},
                  ],
                })
                as UiStepsBlock;
        expect(block.items.single.detail!.length, 400);
        expect(block.items.single.detail!.endsWith('…'), size == 401);
      }
      for (final build in <Map<String, Object?> Function(String)>[
        (unit) => {...chart(), 'unit': unit},
        (unit) => form(extra: {'unit': unit}),
        (unit) => calc(input: {'unit': unit}),
        (unit) => calc(output: {'unit': unit}),
      ]) {
        expect(parse(build('12345678')), isNot(isA<UiBlockInvalid>()));
        rejects(build('123456789'), UiBlockInvalidReason.outOfRange);
      }
    },
  );

  test('payload cap is exactly 512 KiB of UTF-8, not character count', () {
    final source = jsonEncode(items('stats', 1));
    final padded = source.padRight(UiBlockLimits.maxSourceBytes);
    expect(parseUiBlock(padded), isA<UiStatsBlock>());
    expect(
      (parseUiBlock('$padded ') as UiBlockInvalid).reason,
      UiBlockInvalidReason.tooLarge,
    );
    final unicode = jsonEncode({...items('stats', 1), 'unused': 'é' * 7000});
    final exact =
        unicode +
        ' ' * (UiBlockLimits.maxSourceBytes - utf8.encode(unicode).length);
    expect(utf8.encode(exact).length, UiBlockLimits.maxSourceBytes);
    expect(parseUiBlock(exact), isA<UiStatsBlock>());
    expect(
      (parseUiBlock(
                '$exact'
                'é',
              )
              as UiBlockInvalid)
          .reason,
      UiBlockInvalidReason.tooLarge,
    );
  });

  test('deep JSON, malformed Unicode and empty source never throw', () {
    final nested = '${'[' * 8000}0${']' * 8000}';
    expect(
      (parseUiBlock(nested) as UiBlockInvalid).reason,
      UiBlockInvalidReason.notAnObject,
    );
    final nestedExtra =
        '{"type":"stats","items":[{"label":"A","value":"1"}],'
        '"extra":${'[' * 7000}0${']' * 7000}}';
    expect(parseUiBlock(nestedExtra), isA<UiStatsBlock>());
    expect(parseUiBlock(''), isA<UiBlockInvalid>());
    expect(() => parseUiBlock(String.fromCharCode(0xd800)), returnsNormally);
  });

  test('2000 fixed-seed random mutations never throw', () {
    final random = Random(437);
    final seeds = [
      chart(),
      table(),
      items('compare', 2),
      items('steps', 1),
      items('stats', 1),
      items('choices', 2),
      form(),
      calc(),
    ].map(jsonEncode).toList();
    const chars = '{}[],:"a0-+ \n\\é';
    for (var i = 0; i < 2000; i++) {
      var source = seeds[random.nextInt(seeds.length)];
      for (var j = 0; j <= random.nextInt(8); j++) {
        final at = random.nextInt(source.length + 1);
        final remove = at < source.length && random.nextBool() ? 1 : 0;
        source = source.replaceRange(
          at,
          at + remove,
          chars[random.nextInt(chars.length)],
        );
      }
      expect(
        () => parseUiBlock(source),
        returnsNormally,
        reason: 'mutation $i',
      );
    }
  });
}
