// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/dayplan/dayplan.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/dayplan/dayplan_time.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline_time.dart';

void main() {
  const p = UiTimeState.past, c = UiTimeState.current;
  const n = UiTimeState.next, f = UiTimeState.future;
  final receipt = DateTime(2027, 2, 15, 9, 38).toUtc();
  final source =
      jsonDecode(
            File(
              'test/unit/features/chat/ui_blocks/saved_transfer_dayplan.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  final saved = parseUiDayplan(source);
  UiDayplanBlock plan(List<String> times, {bool dated = true}) =>
      UiDayplanBlock(
        date: dated ? DateTime(2027, 2, 15) : null,
        items: [
          for (final time in times) UiDayplanItem(time: time, title: time),
        ],
        legs: const [],
      );
  UiTimelineBlock timeline(UiDayplanBlock block) => UiTimelineBlock(
    items: [
      for (final item in block.items)
        UiTimelineItem(date: item.time, title: item.title),
    ],
  );

  for (final type in ['dayplan', 'timeline']) {
    List<UiTimeState?>? states(UiDayplanBlock block, DateTime now) =>
        type == 'dayplan'
        ? dayplanTimeStates(block, now, receivedAt: receipt)
        : timelineTimeStates(timeline(block), now, receivedAt: receipt);

    test('$type saved transfer plan keeps live states with Evening', () {
      final expected = {
        DateTime(2027, 2, 15, 9, 38): [n, f, f, f, f, null],
        DateTime(2027, 2, 15, 10, 40): [c, n, f, f, f, null],
        DateTime(2027, 2, 15, 11, 50): [p, c, n, f, f, null],
        DateTime(2027, 2, 15, 12, 35): [p, p, c, n, f, null],
        DateTime(2027, 2, 15, 13, 40): [p, p, p, c, n, null],
        DateTime(2027, 2, 15, 16, 4): [p, p, p, p, c, null],
        DateTime(2027, 2, 15, 16, 5): [p, p, p, p, p, null],
        DateTime(2027, 2, 15, 21): [p, p, p, p, p, null],
      };
      for (final entry in expected.entries) {
        expect(states(saved, entry.key), entry.value, reason: '${entry.key}');
      }
      expect(
        dayplanItemStart(
          saved.items.first.time,
          receipt,
        )!.difference(receipt.toLocal()),
        const Duration(minutes: 42),
      );
    });
    test('$type labels keep their index and do not set end times', () {
      final block = plan([
        'Morning',
        '10:20–11:05',
        'Lunch',
        '11:40',
        'Evening',
      ]);
      expect(states(block, DateTime(2027, 2, 15, 11, 5)), [
        null,
        p,
        null,
        n,
        null,
      ]);
      expect(states(block, DateTime(2027, 2, 15, 12, 39)), [
        null,
        p,
        null,
        c,
        null,
      ]);
      expect(states(block, DateTime(2027, 2, 15, 12, 40)), [
        null,
        p,
        null,
        p,
        null,
      ]);
      final explicit = plan(['10:20', '11:40–12:00', 'Evening']);
      expect(states(explicit, DateTime(2027, 2, 15, 11, 59)), [p, c, null]);
      expect(states(explicit, DateTime(2027, 2, 15, 12)), [p, p, null]);
    });
    test('$type only labels and unordered timed items stay plain', () {
      for (final times in [
        ['Morning', 'Вечер'],
        ['13:00', 'Lunch', '12:00'],
        ['12:00', 'Lunch', '12:00'],
      ]) {
        expect(states(plan(times), DateTime(2027, 2, 15, 12)), isNull);
      }
    });
    test('$type one undated clock plus labels stays plain', () {
      expect(
        states(
          plan(['12:00', 'Evening'], dated: false),
          DateTime(2027, 2, 15, 12),
        ),
        isNull,
      );
    });
  }
  test('one clock is live with a matching explicit date', () {
    final block = plan(['12:00', 'Evening']);
    expect(dayplanTimeStates(block, DateTime(2027, 2, 15, 12)), [c, null]);
    expect(dayplanTimeStates(block, DateTime(2027, 2, 16, 12)), isNull);
  });
  test('timeline labels do not disable dated instants or date states', () {
    expect(
      timelineTimeStates(
        UiTimelineBlock(
          items: [
            const UiTimelineItem(date: 'Morning', title: 'Label'),
            UiTimelineItem(
              date: DateTime(2027, 2, 15, 12).toUtc().toIso8601String(),
              title: 'Lunch',
            ),
            const UiTimelineItem(date: 'Вечер', title: 'Rest'),
            const UiTimelineItem(date: '2027-02-16', title: 'Tomorrow'),
          ],
        ),
        DateTime(2027, 2, 15, 12),
      ),
      [null, c, null, n],
    );
  });
}
