// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/dayplan/dayplan_time.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline_time.dart';

UiTimelineBlock timeline(List<String> dates) => UiTimelineBlock(
  items: [for (final date in dates) UiTimelineItem(date: date, title: date)],
);

void main() {
  const p = UiTimeState.past, c = UiTimeState.current;
  const n = UiTimeState.next, f = UiTimeState.future;
  final now = DateTime(2026, 10, 19, 12);
  test('ISO instants use event states with offsets and exact one-hour end', () {
    final start = DateTime.parse('2026-10-19T12:00:00+02:00');
    final block = timeline([
      '2026-10-19T12:00:00+02:00',
      '2026-10-19T14:00:00+02:00',
      '2026-10-19T15:00:00+02:00',
    ]);
    expect(
      timelineTimeStates(block, start.subtract(const Duration(minutes: 1))),
      [n, f, f],
    );
    expect(timelineTimeStates(block, start), [c, n, f]);
    expect(timelineTimeStates(block, start.add(const Duration(minutes: 59))), [
      c,
      n,
      f,
    ]);
    expect(timelineTimeStates(block, start.add(const Duration(hours: 1))), [
      p,
      n,
      f,
    ]);
    expect(timelineTimeStates(block, start.add(const Duration(hours: 2))), [
      p,
      c,
      n,
    ]);
  });
  test('date-only entries keep day states alongside ISO times', () {
    expect(
      timelineTimeStates(
        timeline([
          '2026-10-18',
          '2026-10-19',
          DateTime(2026, 10, 19, 9).toUtc().toIso8601String(),
          DateTime(2026, 10, 19, 12).toUtc().toIso8601String(),
          DateTime(2026, 10, 19, 14).toUtc().toIso8601String(),
          '2026-10-20',
        ]),
        now,
      ),
      [p, c, p, c, n, f],
    );
  });
  test('bare times need the same plausible receipt and order as dayplan', () {
    final block = timeline(['09:30', '12:00', '14:00']);
    expect(timelineTimeStates(block, now), isNull);
    expect(
      timelineTimeStates(block, now, receivedAt: DateTime(2026, 10, 19, 11)),
      [p, c, n],
    );
    expect(
      timelineTimeStates(block, now, receivedAt: DateTime(2026, 10, 18, 11)),
      isNull,
    );
    expect(
      timelineTimeStates(block, now, receivedAt: DateTime(2026, 10, 19, 15)),
      isNull,
    );
    for (final dates in [
      ['14:00', '12:00'],
      ['12:00', '12:00'],
      ['23:00', '00:30'],
    ]) {
      expect(
        timelineTimeStates(
          timeline(dates),
          now,
          receivedAt: DateTime(2026, 10, 19, 11),
        ),
        isNull,
      );
    }
  });
  test(
    'ambiguous clocks do not remove date-only states in a mixed timeline',
    () {
      expect(
        timelineTimeStates(
          timeline(['2026-10-19', '12:00', '2026-10-20']),
          now,
        ),
        [c, null, n],
      );
      expect(
        timelineTimeStates(
          timeline(['2026-10-19', '12:00', '14:00']),
          now,
          receivedAt: DateTime(2026, 10, 19, 11),
        ),
        [c, c, n],
      );
    },
  );
  test(
    'midnight clears receipt clocks but keeps date states and ISO day states',
    () {
      final receipt = DateTime(2026, 10, 19, 23);
      final block = timeline(['2026-10-19', '23:30']);
      expect(
        timelineTimeStates(
          block,
          DateTime(2026, 10, 19, 23, 45),
          receivedAt: receipt,
        ),
        [c, c],
      );
      expect(
        timelineTimeStates(block, DateTime(2026, 10, 20), receivedAt: receipt),
        [p, null],
      );
      final iso = timeline([
        DateTime(2026, 10, 19, 23, 30).toUtc().toIso8601String(),
      ]);
      expect(timelineTimeStates(iso, DateTime(2026, 10, 20)), [p]);
    },
  );
  test(
    'offset conversion uses the local date when source date is tomorrow',
    () {
      const source = '2026-10-20T00:30:00+14:00';
      final local = DateTime.parse(source).toLocal();
      expect(timelineItemStart(source, local), local);
      expect(timelineTimeStates(timeline([source]), local), [c]);
      expect(
        timelineTimeStates(
          timeline([source]),
          local.add(const Duration(hours: 1)),
        ),
        [p],
      );
    },
  );
  test('bad ISO calendar dates and human labels stay plain', () {
    for (final date in [
      '2026-02-30T12:00:00Z',
      '2026-10-19T25:00:00Z',
      '2026-10-19T12:00:00+02:60',
      '2026-10-19T12:00:00',
      'noon',
    ]) {
      expect(timelineTimeStates(timeline([date]), now), isNull);
    }
  });
}
