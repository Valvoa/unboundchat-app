// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'eval_rejection_fixtures.dart';

Map<String, dynamic> changed(String type, Map<String, dynamic> fields) => {
  ...jsonDecode(evalSource(type)) as Map<String, dynamic>,
  ...fields,
};

void rejects(Map<String, dynamic> data, UiBlockInvalidReason reason) {
  final source = jsonEncode(data);
  expect(
    parseUiBlock(source),
    isA<UiBlockInvalid>()
        .having((b) => b.reason, 'reason', reason)
        .having((b) => b.source, 'source', source),
  );
}

void main() {
  for (final row in evalRejections().where((r) => r['classification'] == 'b')) {
    test('${row['run']} ${row['model']} ${row['prompt']} stays rejected', () {
      final source = row['source'] as String;
      expect(
        parseUiBlock(source),
        isA<UiBlockInvalid>()
            .having((b) => b.reason.name, 'reason', row['reason'])
            .having((b) => b.source, 'source', source),
      );
    });
  }

  test('exact GPT car return remains a single moment', () {
    expect(
      parseUiBlock(evalSource('booking')),
      isA<UiBookingBlock>()
          .having((b) => b.start, 'start', '2027-02-16T08:40:00+01:00')
          .having((b) => b.end, 'end', isNull),
    );
    rejects(
      changed('booking', {'end': '2027-02-16T08:39:00+01:00'}),
      UiBlockInvalidReason.outOfRange,
    );
  });

  test('exact Mistral line chart accepts the inert stacked false flag', () {
    expect(
      parseUiBlock(evalSource('chart')),
      isA<UiChartBlock>().having((b) => b.stacked, 'stacked', isFalse).having(
        (b) => b.series.single.values,
        'values',
        [12, 18, 15, 24],
      ),
    );
    for (final kind in ['line', 'pie']) {
      expect(
        parseUiBlock(jsonEncode(changed('chart', {'kind': kind}))),
        isA<UiChartBlock>(),
      );
      rejects(
        changed('chart', {'kind': kind, 'stacked': true}),
        UiBlockInvalidReason.outOfRange,
      );
      rejects(
        changed('chart', {'kind': kind, 'stacked': 'false'}),
        UiBlockInvalidReason.wrongType,
      );
    }
  });
  test('exact Mistral score accepts a date without inventing a time', () {
    expect(
      parseUiBlock(evalSource('score')),
      isA<UiScoreBlock>()
          .having((b) => b.start, 'start', '2026-10-18')
          .having((b) => b.status, 'status', UiScoreStatus.final_)
          .having((b) => b.home.score, 'home score', 2)
          .having((b) => b.away.score, 'away score', 1)
          .having((b) => b.events, 'events', hasLength(4)),
    );
    for (final start in [
      '2026-02-29',
      '2026-10-18T25:00Z',
      '2026-10-18T15:00',
    ]) {
      rejects(
        changed('score', {'start': start}),
        UiBlockInvalidReason.outOfRange,
      );
    }
    rejects(
      changed('score', {
        'away': {'name': 'Малага'},
      }),
      UiBlockInvalidReason.outOfRange,
    );
    rejects(
      changed('score', {'status': 'finished'}),
      UiBlockInvalidReason.outOfRange,
    );
  });
}
