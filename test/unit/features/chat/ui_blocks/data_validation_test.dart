// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'data_blocks_test.dart' show fixture, parse, rejects;

void main() {
  for (final field in ['symbol', 'name', 'price', 'currency', 'asOf']) {
    test('ticker requires a correctly typed $field', () {
      rejects(
        fixture('eur_usd')..remove(field),
        UiBlockInvalidReason.missingField,
      );
      rejects(
        fixture('eur_usd')..[field] = false,
        UiBlockInvalidReason.wrongType,
      );
    });
  }
  for (final (field, cap) in [
    ('symbol', 16),
    ('name', 80),
    ('currency', 8),
    ('source', 60),
  ]) {
    test('ticker rejects oversized $field instead of truncating', () {
      expect(
        parse(fixture('eur_usd')..[field] = '😀' * cap),
        isA<UiTickerBlock>(),
      );
      rejects(
        fixture('eur_usd')..[field] = '😀' * (cap + 1),
        UiBlockInvalidReason.outOfRange,
      );
      rejects(
        fixture('eur_usd')..[field] = '',
        UiBlockInvalidReason.outOfRange,
      );
    });
  }
  for (final date in [
    '2026-10-16',
    '2026-10-16T17:30:00',
    '2026-02-30T12:00:00Z',
    '2026-10-16T24:00:00Z',
    '2026-10-16T12:60:00Z',
    '2026-10-16T12:00:60Z',
    '2026-10-16T12:00:00+24:00',
    '2026-10-16T12:00:00+02:60',
    'not a time',
  ]) {
    test('ticker rejects invalid or unzoned asOf $date', () {
      rejects(
        fixture('eur_usd')..['asOf'] = date,
        UiBlockInvalidReason.outOfRange,
      );
    });
  }
  test('ticker accepts valid leap date, UTC and fractional offset times', () {
    for (final date in [
      '2024-02-29T12:00:00Z',
      '2026-10-16T12:00:00.123456-03:30',
      '2026-10-16T12:00+02:00',
    ]) {
      expect(
        (parse(fixture('eur_usd')..['asOf'] = date) as UiTickerBlock).asOf,
        date,
      );
    }
  });
  test('ticker validates range and optional collections', () {
    for (final range in ['1D', '5D', '1M', '6M', '1Y', '5Y', 'MAX']) {
      expect(
        parse(fixture('eur_usd')..['range'] = range),
        isA<UiTickerBlock>(),
      );
    }
    rejects(
      fixture('eur_usd')..['range'] = '2D',
      UiBlockInvalidReason.outOfRange,
    );
    rejects(fixture('eur_usd')..['range'] = 1, UiBlockInvalidReason.wrongType);
    expect(
      parse(fixture('eur_usd')..['series'] = List.filled(240, 1)),
      isA<UiTickerBlock>(),
    );
    rejects(
      fixture('eur_usd')..['series'] = List.filled(241, 1),
      UiBlockInvalidReason.tooMany,
    );
    rejects(
      fixture('eur_usd')..['series'] = [false],
      UiBlockInvalidReason.wrongType,
    );
    expect(
      parse(
        fixture('eur_usd')
          ..['stats'] = List.filled(8, {'label': 'Open', 'value': '1.08'}),
      ),
      isA<UiTickerBlock>(),
    );
    rejects(
      fixture('eur_usd')
        ..['stats'] = List.filled(9, {'label': 'Open', 'value': '1.08'}),
      UiBlockInvalidReason.tooMany,
    );
    rejects(
      fixture('eur_usd')..['stats'] = [false],
      UiBlockInvalidReason.wrongType,
    );
    rejects(
      fixture('eur_usd')
        ..['stats'] = [
          {'value': '1'},
        ],
      UiBlockInvalidReason.missingField,
    );
    rejects(
      fixture('eur_usd')
        ..['stats'] = [
          {'label': 'L' * 81, 'value': '1'},
        ],
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      fixture('eur_usd')
        ..['stats'] = [
          {'label': 'Open', 'value': '1' * 121},
        ],
      UiBlockInvalidReason.outOfRange,
    );
  });
  test('ticker rejects non-finite numbers at each numeric seam', () {
    for (final field in ['price', 'change', 'changePct']) {
      for (final value in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(
          () => parseUiTicker(fixture('eur_usd')..[field] = value),
          throwsA(UiBlockInvalidReason.outOfRange),
        );
      }
      rejects(
        fixture('eur_usd')..[field] = '1 USD',
        UiBlockInvalidReason.wrongType,
      );
    }
    expect(
      () => parseUiTicker(fixture('eur_usd')..['series'] = [double.infinity]),
      throwsA(UiBlockInvalidReason.outOfRange),
    );
  });
  test('ticker never invents missing changes or optional facts', () {
    final block =
        parse(
              fixture('eur_usd')
                ..remove('change')
                ..remove('changePct')
                ..remove('stats')
                ..remove('source'),
            )
            as UiTickerBlock;
    expect(block.hasChange, isFalse);
    expect(block.series, isEmpty);
    expect(block.stats, isEmpty);
    expect(block.source, isNull);
    expect(tickerNumber(231.4), '231.40');
    expect(tickerNumber(0.0000123), '0.0000123');
  });
  for (final field in ['title', 'items']) {
    test('progress requires typed $field', () {
      rejects(fixture('job')..remove(field), UiBlockInvalidReason.missingField);
      rejects(fixture('job')..[field] = false, UiBlockInvalidReason.wrongType);
    });
  }
  test(
    'progress derives percent from done and skipped; explicit percent wins',
    () {
      expect((parse(fixture('job')) as UiProgressBlock).effectivePercent, 50);
      expect(
        (parse(fixture('job')..['percent'] = 12.5) as UiProgressBlock)
            .effectivePercent,
        12.5,
      );
      for (final percent in [0, 100]) {
        expect(
          (parse(fixture('job')..['percent'] = percent) as UiProgressBlock)
              .effectivePercent,
          percent,
        );
      }
      for (final percent in [-0.1, 100.1]) {
        rejects(
          fixture('job')..['percent'] = percent,
          UiBlockInvalidReason.outOfRange,
        );
      }
      expect(
        parse(fixture('job')..['percent'] = '50'),
        isA<UiProgressBlock>().having((b) => b.percent, 'percent', 50),
      );
      rejects(
        fixture('job')..['percent'] = '50%',
        UiBlockInvalidReason.wrongType,
      );
      expect(
        () => parseUiProgress(fixture('job')..['percent'] = double.nan),
        throwsA(UiBlockInvalidReason.outOfRange),
      );
      final all = fixture('job')
        ..['items'] = [
          {'label': 'A', 'status': 'done'},
          {'label': 'B', 'status': 'skipped'},
        ];
      expect((parse(all) as UiProgressBlock).effectivePercent, 100);
      final none = fixture('job')
        ..['items'] = [
          {'label': 'A', 'status': 'failed'},
          {'label': 'B', 'status': 'pending'},
        ];
      expect((parse(none) as UiProgressBlock).effectivePercent, 0);
    },
  );
  test('progress enforces item count and status enum', () {
    final item = {'label': 'Prepare', 'status': 'done'};
    expect(
      parse(fixture('job')..['items'] = List.filled(20, item)),
      isA<UiProgressBlock>(),
    );
    rejects(
      fixture('job')..['items'] = List.filled(21, item),
      UiBlockInvalidReason.tooMany,
    );
    rejects(fixture('job')..['items'] = [], UiBlockInvalidReason.outOfRange);
    rejects(
      fixture('job')..['items'] = [false],
      UiBlockInvalidReason.wrongType,
    );
    for (final field in ['label', 'status']) {
      rejects(
        fixture('job')
          ..['items'] = [
            {...item}..remove(field),
          ],
        UiBlockInvalidReason.missingField,
      );
      rejects(
        fixture('job')
          ..['items'] = [
            {...item, field: false},
          ],
        UiBlockInvalidReason.wrongType,
      );
    }
    rejects(
      fixture('job')
        ..['items'] = [
          {...item, 'status': 'complete'},
        ],
      UiBlockInvalidReason.outOfRange,
    );
  });
  for (final (field, cap) in [('label', 120), ('detail', 200), ('time', 200)]) {
    test('progress bounds $field without truncation', () {
      final item = {'label': 'Prepare', 'status': 'done'};
      expect(
        parse(
          fixture('job')
            ..['items'] = [
              {...item, field: 'x' * cap},
            ],
        ),
        isA<UiProgressBlock>(),
      );
      rejects(
        fixture('job')
          ..['items'] = [
            {...item, field: 'x' * (cap + 1)},
          ],
        UiBlockInvalidReason.outOfRange,
      );
    });
  }
  for (final field in ['title', 'eta']) {
    test('progress bounds $field', () {
      expect(
        parse(fixture('job')..[field] = 'x' * 200),
        isA<UiProgressBlock>(),
      );
      rejects(
        fixture('job')..[field] = 'x' * 201,
        UiBlockInvalidReason.outOfRange,
      );
    });
  }
  test('ticker zero has one sign even when a source reports negative zero', () {
    final block =
        parse(
              fixture('eur_usd')
                ..['change'] = -0.0
                ..['changePct'] = -0.0,
            )
            as UiTickerBlock;
    expect(block.changeText, '▲ +0 (+0 %)');
    expect(tickerNumber(-0.0), '0.00');
  });
}
