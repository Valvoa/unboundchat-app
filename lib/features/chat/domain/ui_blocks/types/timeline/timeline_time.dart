// SPDX-License-Identifier: MIT
import '../dayplan/dayplan.dart';
import '../dayplan/dayplan_time.dart';
import '../event/event.dart';
import '../event/event_time.dart';
import 'timeline.dart';

/// A clock on the supplied day, or a strict ISO instant converted to local time.
/// Human labels and invalid calendar dates remain ordinary source text.
DateTime? timelineItemStart(String source, DateTime day) {
  final clock = dayplanItemStart(source, day);
  if (clock != null) return clock;
  final match = RegExp(
    r'^(\d{4}-\d{2}-\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,6})?)?(Z|[+-](\d{2}):(\d{2}))$',
  ).firstMatch(source);
  if (match == null ||
      uiLocalDate(match[1]) == null ||
      int.parse(match[2]!) > 23 ||
      int.parse(match[3]!) > 59 ||
      int.parse(match[4] ?? '0') > 59 ||
      int.parse(match[6] ?? '0') > 23 ||
      int.parse(match[7] ?? '0') > 59) {
    return null;
  }
  return DateTime.tryParse(source)?.toLocal();
}

/// Uses the dayplan receipt and ordering checks before assigning clocks to today.
List<UiTimeState?>? _clockTimeStates(
  UiTimelineBlock block,
  DateTime now,
  DateTime? receivedAt,
) {
  final clocks = <UiDayplanItem>[];
  var hasDatedEntry = false;
  for (final item in block.items) {
    clocks.add(UiDayplanItem(time: item.date, title: item.title));
    if (dayplanItemStart(item.date, now) == null) {
      final date = uiLocalDate(item.date) ?? timelineItemStart(item.date, now);
      if (date == null) continue;
      // A multi-day sequence cannot date an otherwise undated clock.
      if (!uiSameDay(date, now)) return null;
      hasDatedEntry = true;
    }
  }
  // A same-day dated entry permits a single clock, but does not replace the
  // receipt check: historical timelines can also contain today's calendar date.
  if (hasDatedEntry &&
      (receivedAt == null ||
          !uiSameDay(receivedAt, now) ||
          !clocks.any((item) {
            final start = dayplanItemStart(item.time, now);
            return start != null && !start.isBefore(receivedAt.toLocal());
          }))) {
    return null;
  }
  return dayplanTimeStates(
    UiDayplanBlock(
      date: hasDatedEntry ? now : null,
      items: clocks,
      legs: const [],
    ),
    now,
    receivedAt: receivedAt,
  );
}

/// Clock schedules share dayplan intervals; ISO instants use event durations.
/// Date-only entries retain their Done/Today/Next states in mixed sequences.
List<UiTimeState?>? timelineTimeStates(
  UiTimelineBlock block,
  DateTime now, {
  DateTime? receivedAt,
}) {
  final today = now.toLocal();
  final day = DateTime(today.year, today.month, today.day);
  final clockStates = _clockTimeStates(block, today, receivedAt);
  var foundNext = false;
  final states = <UiTimeState?>[];
  for (var i = 0; i < block.items.length; i++) {
    final item = block.items[i];
    final date = uiLocalDate(item.date);
    final start = timelineItemStart(item.date, today);
    if (dayplanItemStart(item.date, today) != null) {
      var state = clockStates?[i];
      if (state == UiTimeState.next) {
        state = foundNext ? UiTimeState.future : UiTimeState.next;
        foundNext = true;
      }
      states.add(state);
      continue;
    }
    if (date == null && start == null) {
      states.add(null);
      continue;
    }
    if (date == null) {
      final status = eventTimeState(
        UiEventBlock(
          title: item.title,
          start: start!.toUtc().toIso8601String(),
        ),
        now,
      );
      if (status == UiEventTimeState.current) {
        states.add(UiTimeState.current);
        continue;
      }
      if (status == UiEventTimeState.ended || start.isBefore(day)) {
        states.add(UiTimeState.past);
        continue;
      }
    } else {
      if (date.isBefore(day)) {
        states.add(UiTimeState.past);
        continue;
      }
      if (date == day) {
        states.add(UiTimeState.current);
        continue;
      }
    }
    states.add(foundNext ? UiTimeState.future : UiTimeState.next);
    foundNext = true;
  }
  return states.every((state) => state == null) ? null : states;
}
