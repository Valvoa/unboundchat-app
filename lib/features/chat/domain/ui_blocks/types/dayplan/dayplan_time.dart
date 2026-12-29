// SPDX-License-Identifier: MIT
import 'dayplan.dart';

/// A stop's position in a live itinerary; null states mean ordinary rendering.
enum UiTimeState { past, current, next, future }

/// Strict calendar validation without rejecting the containing block.
DateTime? uiLocalDate(Object? source) {
  if (source is! String || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(source)) {
    return null;
  }
  final parsed = DateTime.tryParse(source);
  if (parsed == null ||
      parsed.year != int.parse(source.substring(0, 4)) ||
      parsed.month != int.parse(source.substring(5, 7)) ||
      parsed.day != int.parse(source.substring(8, 10))) {
    return null;
  }
  return parsed;
}

/// Device-local date comparison, including timestamps stored in UTC.
bool uiSameDay(DateTime a, DateTime b) {
  a = a.toLocal();
  b = b.toLocal();
  return a.year == b.year && a.month == b.month && a.day == b.day;
}

/// Live status is opt-in by date or by a plausible same-day receipt.
/// Labels keep their slots without dating or shortening timed stops. Undated
/// plans need two clocks; an explicit matching date makes one clock reliable.
List<UiTimeState?>? dayplanTimeStates(
  UiDayplanBlock block,
  DateTime now, {
  DateTime? receivedAt,
}) {
  now = now.toLocal();
  final ranges = [for (final item in block.items) _range(item.time, now)];
  final times = ranges.nonNulls.toList();
  if (times.isEmpty || (block.date == null && times.length < 2)) return null;
  for (var i = 1; i < times.length; i++) {
    // Ambiguous ordering cannot define a reliable next stop.
    if (!times[i].$1.isAfter(times[i - 1].$1)) return null;
  }
  if (block.date case final date?) {
    if (!uiSameDay(date, now)) return null;
  } else {
    if (receivedAt == null ||
        !uiSameDay(receivedAt, now) ||
        !times.any((range) => !range.$1.isBefore(receivedAt.toLocal()))) {
      return null;
    }
  }
  var foundNext = false;
  final states = <UiTimeState?>[];
  var timedIndex = 0;
  for (final range in ranges) {
    if (range == null) {
      states.add(null);
      continue;
    }
    final (start, explicitEnd) = range;
    timedIndex++;
    final end =
        explicitEnd ??
        (timedIndex < times.length
            ? times[timedIndex].$1
            : start.add(const Duration(hours: 1)));
    if (now.isBefore(start)) {
      states.add(foundNext ? UiTimeState.future : UiTimeState.next);
      foundNext = true;
    } else {
      states.add(now.isBefore(end) ? UiTimeState.current : UiTimeState.past);
    }
  }
  return states;
}

/// The start of a validated plan item on the given local day.
DateTime? dayplanItemStart(String time, DateTime day) =>
    _range(time, day.toLocal())?.$1;

(DateTime, DateTime?)? _range(String source, DateTime day) {
  final match = RegExp(
    r'^([0-9]{1,2}):([0-9]{2})(?:\s*[–-]\s*([0-9]{1,2}):([0-9]{2}))?$',
  ).firstMatch(source.trim());
  if (match == null) return null;
  DateTime? clock(int group) {
    final hour = int.parse(match[group]!);
    final minute = int.parse(match[group + 1]!);
    if (hour > 23 || minute > 59) return null;
    return DateTime(day.year, day.month, day.day, hour, minute);
  }

  final start = clock(1);
  final end = match[3] == null ? null : clock(3);
  if (start == null ||
      (match[3] != null && (end == null || !end.isAfter(start)))) {
    return null;
  }
  return (start, end);
}
