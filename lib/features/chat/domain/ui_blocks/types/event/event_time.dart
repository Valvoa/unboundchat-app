// SPDX-License-Identifier: MIT
import 'event.dart';
import '../dayplan/dayplan_time.dart';

/// Live status for an event chip.
enum UiEventTimeState { upcoming, current, ended, tomorrow }

/// All-day dates use the device calendar and an exclusive end date.
/// Timed events only show live status on their local start day.
UiEventTimeState? eventTimeState(UiEventBlock block, DateTime now) {
  if (block.allDay) {
    final local = now.toLocal();
    final start = uiLocalDate(block.start.substring(0, 10))!;
    // Construct midnight in the calendar, rather than adding 24 hours across DST.
    final end = block.end == null
        ? DateTime(start.year, start.month, start.day + 1)
        : uiLocalDate(block.end!.substring(0, 10))!;
    if (!local.isBefore(end)) return UiEventTimeState.ended;
    if (!local.isBefore(start)) return UiEventTimeState.current;
    if (uiSameDay(start, DateTime(local.year, local.month, local.day + 1))) {
      return UiEventTimeState.tomorrow;
    }
    return null;
  }
  final start = block.startUtc.toLocal();
  final local = now.toLocal();
  if (uiSameDay(start, local)) {
    if (local.isBefore(start)) return UiEventTimeState.upcoming;
    final end = block.endUtc?.toLocal() ?? start.add(const Duration(hours: 1));
    return local.isBefore(end)
        ? UiEventTimeState.current
        : UiEventTimeState.ended;
  }
  if (uiSameDay(start, DateTime(local.year, local.month, local.day + 1))) {
    return UiEventTimeState.tomorrow;
  }
  return null;
}
