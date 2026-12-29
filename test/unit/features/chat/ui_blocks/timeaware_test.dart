// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/dayplan/dayplan.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/dayplan/dayplan_time.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/timeline/timeline_time.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/event/event.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/event/event_time.dart';

DateTime at(int hour, int minute, [int day = 14]) =>
    DateTime(2027, 2, day, hour, minute);
UiDayplanBlock plan({Object? date, List<String>? times}) => parseUiDayplan({
  'date': date,
  'items': [
    for (final time in times ?? ['11:05', '12:00', '12:50', '13:20'])
      {'time': time, 'title': time},
  ],
});

void main() {
  const p = UiTimeState.past;
  const c = UiTimeState.current;
  const n = UiTimeState.next;
  const f = UiTimeState.future;
  test('Example Park moves through done, now, next and future', () {
    final expected = {
      at(10, 30): [n, f, f, f],
      at(11, 20): [c, n, f, f],
      at(12, 20): [p, c, n, f],
      at(12, 58): [p, p, c, n],
      at(13, 30): [p, p, p, c],
      at(14, 30): [p, p, p, p],
    };
    for (final entry in expected.entries) {
      expect(
        dayplanTimeStates(plan(date: '2027-02-14'), entry.key),
        entry.value,
        reason: '${entry.key}',
      );
    }
  });
  test('ranges end exactly, and a gap keeps the next stop', () {
    final block = plan(
      date: '2027-02-14',
      times: ['9:05-09:20', '10:45–11:05'],
    );
    expect(dayplanTimeStates(block, at(9, 5)), [c, n]);
    expect(dayplanTimeStates(block, at(9, 20)), [p, n]);
    expect(dayplanTimeStates(block, at(11, 5)), [p, p]);
  });
  test(
    'unparseable, reversed, overnight and out-of-order times stay plain',
    () {
      for (final times in [
        ['24:00'],
        ['10:60'],
        ['10:00-09:00'],
        ['23:00-01:00'],
        ['12:00', '11:00'],
        ['10:00', '10:00'],
      ]) {
        expect(
          dayplanTimeStates(plan(date: '2027-02-14', times: times), at(12, 20)),
          isNull,
        );
      }
    },
  );
  test('another day stays plain and receipt heuristic uses message time', () {
    expect(dayplanTimeStates(plan(date: '2027-02-15'), at(12, 20)), isNull);
    expect(dayplanTimeStates(plan(), at(12, 20), receivedAt: at(12, 15)), [
      p,
      c,
      n,
      f,
    ]);
    expect(
      dayplanTimeStates(plan(), at(12, 20), receivedAt: at(21, 0)),
      isNull,
    );
    expect(
      dayplanTimeStates(plan(), at(12, 20), receivedAt: at(12, 15, 13)),
      isNull,
    );
    expect(dayplanTimeStates(plan(), at(12, 20)), isNull);
    expect(dayplanTimeStates(plan(), at(12, 20), receivedAt: at(13, 0)), [
      p,
      c,
      n,
      f,
    ]);
  });
  test('date is strict but invalid optional dates do not reject the plan', () {
    for (final date in ['2026-02-30', '2026-13-01', '14 February', 12, null]) {
      expect(uiLocalDate(date), isNull);
      expect(
        dayplanTimeStates(plan(date: date), at(12, 20), receivedAt: at(12, 15)),
        [p, c, n, f],
      );
    }
    expect(uiLocalDate('2027-02-14'), DateTime(2027, 2, 14));
  });
  test('timeline marks all today entries and only first future entry', () {
    UiTimelineBlock timeline(List<String> dates) => UiTimelineBlock(
      items: [
        for (final date in dates) UiTimelineItem(date: date, title: date),
      ],
    );
    expect(
      timelineTimeStates(
        timeline([
          '2027-02-13',
          '2027-02-14',
          '2027-02-14',
          '2027-02-15',
          '2027-02-16',
        ]),
        at(12, 20),
      ),
      [p, c, c, n, f],
    );
    expect(
      timelineTimeStates(timeline(['yesterday', '2027-02-15']), at(12, 20)),
      [null, n],
    );
    expect(timelineTimeStates(timeline(['2026-02-30']), at(12, 20)), isNull);
    expect(
      timelineTimeStates(timeline(['2027-02-13', '2027-02-15']), at(12, 20)),
      [p, n],
    );
  });
  test('event counts down, runs for an hour by default and ends exactly', () {
    final block = UiEventBlock(
      title: 'Show',
      start: at(13, 0).toUtc().toIso8601String(),
    );
    expect(eventTimeState(block, at(10, 50)), UiEventTimeState.upcoming);
    expect(eventTimeState(block, at(13, 0)), UiEventTimeState.current);
    expect(eventTimeState(block, at(13, 59)), UiEventTimeState.current);
    expect(eventTimeState(block, at(14, 0)), UiEventTimeState.ended);
    expect(eventTimeState(block, at(12, 0, 13)), UiEventTimeState.tomorrow);
    expect(eventTimeState(block, at(12, 0, 12)), isNull);
    expect(eventTimeState(block, at(12, 0, 15)), isNull);
  });
  test('event honors explicit offsets and end', () {
    final block = parseUiEvent({
      'title': 'Show',
      'start': '2027-02-14T13:00:00+01:00',
      'end': '2027-02-14T13:30:00+01:00',
    });
    expect(
      eventTimeState(block, DateTime.utc(2027, 2, 14, 12, 15)),
      UiEventTimeState.current,
    );
    expect(
      eventTimeState(block, DateTime.utc(2027, 2, 14, 12, 30)),
      UiEventTimeState.ended,
    );
  });
  test('event hides status after its local start day', () {
    final overnight = UiEventBlock(
      title: 'Night',
      start: at(23, 30).toUtc().toIso8601String(),
      end: at(1, 0, 15).toUtc().toIso8601String(),
    );
    expect(eventTimeState(overnight, at(23, 45)), UiEventTimeState.current);
    expect(eventTimeState(overnight, at(0, 30, 15)), isNull);
  });
  test('all-day dates stay current until local midnight, ignoring offsets', () {
    for (final offset in ['+14:00', '-12:00']) {
      final allDay = parseUiEvent({
        'title': 'Day',
        'start': '2027-02-14T00:00:00$offset',
        'allDay': true,
      });
      for (final now in [at(0, 30), at(1, 0), at(12, 0), at(23, 59)]) {
        expect(
          eventTimeState(allDay, now),
          UiEventTimeState.current,
          reason: '$offset at $now',
        );
      }
      expect(eventTimeState(allDay, at(12, 0, 13)), UiEventTimeState.tomorrow);
      expect(eventTimeState(allDay, at(0, 0, 15)), UiEventTimeState.ended);
      expect(eventTimeState(allDay, at(12, 0, 15)), UiEventTimeState.ended);
      expect(eventTimeState(allDay, at(12, 0, 12)), isNull);
    }
  });
  test('all-day without an end stays current at 01:00 and noon', () {
    final block = parseUiEvent({
      'title': 'Day',
      'start': '2027-02-14T00:00:00Z',
      'allDay': true,
    });
    expect(eventTimeState(block, at(1, 0)), UiEventTimeState.current);
    expect(eventTimeState(block, at(12, 0)), UiEventTimeState.current);
  });
  test('all-day boundaries use calendar midnights across daylight saving', () {
    for (final date in ['2026-03-29', '2026-10-25', '2026-11-01']) {
      final day = DateTime.parse(date);
      final block = parseUiEvent({
        'title': 'Day',
        'start': '${date}T00:00:00Z',
        'allDay': true,
      });
      expect(
        eventTimeState(block, DateTime(day.year, day.month, day.day, 23, 59)),
        UiEventTimeState.current,
      );
      expect(
        eventTimeState(block, DateTime(day.year, day.month, day.day + 1)),
        UiEventTimeState.ended,
      );
    }
  });
  test('multi-day all-day events include every date before exclusive end', () {
    final block = parseUiEvent({
      'title': 'Trip',
      'start': '2027-02-13T00:00:00+14:00',
      'end': '2027-02-16T00:00:00+14:00',
      'allDay': true,
    });
    expect(eventTimeState(block, at(12, 0, 12)), UiEventTimeState.tomorrow);
    for (final day in [13, 14, 15]) {
      expect(eventTimeState(block, at(0, 0, day)), UiEventTimeState.current);
      expect(eventTimeState(block, at(23, 59, day)), UiEventTimeState.current);
    }
    expect(eventTimeState(block, at(0, 0, 16)), UiEventTimeState.ended);
  });
}
