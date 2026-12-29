// SPDX-License-Identifier: MIT
class AgentCalendarBusyBlock {
  const AgentCalendarBusyBlock({
    required this.calendarIdAlias,
    required this.startTime,
    required this.endTime,
    required this.isAllDay,
  });

  final String calendarIdAlias;
  final DateTime startTime;
  final DateTime endTime;
  final bool isAllDay;
}

class AgentCalendarWorkingHours {
  const AgentCalendarWorkingHours({
    required this.startMinuteOfDay,
    required this.endMinuteOfDay,
    required this.utcOffsetMinutes,
    this.weekdays = const {1, 2, 3, 4, 5},
    this.utcOffsetResolver,
  });

  final int startMinuteOfDay;
  final int endMinuteOfDay;
  final int utcOffsetMinutes;
  final Set<int> weekdays;

  /// Resolves the UTC offset in minutes that is in effect at [utcInstant]
  /// for the working-hours timezone. When set, windows track DST
  /// transitions inside the requested range; otherwise [utcOffsetMinutes]
  /// applies uniformly (correct only for fixed-offset zones).
  final int Function(DateTime utcInstant)? utcOffsetResolver;

  int offsetMinutesAt(DateTime utcInstant) =>
      utcOffsetResolver?.call(utcInstant) ?? utcOffsetMinutes;
}

class AgentCalendarAvailabilitySlot {
  const AgentCalendarAvailabilitySlot({
    required this.startTime,
    required this.endTime,
  });

  final DateTime startTime;
  final DateTime endTime;
}

class AgentCalendarConflictSummary {
  const AgentCalendarConflictSummary({
    required this.startTime,
    required this.endTime,
    required this.eventCount,
    required this.calendarIdAliases,
    required this.hasAllDay,
  });

  final DateTime startTime;
  final DateTime endTime;
  final int eventCount;
  final List<String> calendarIdAliases;
  final bool hasAllDay;
}

class AgentCalendarAvailabilityResult {
  const AgentCalendarAvailabilityResult({
    required this.slots,
    required this.conflicts,
    required this.totalConflictCount,
    required this.truncatedConflicts,
  });

  final List<AgentCalendarAvailabilitySlot> slots;
  final List<AgentCalendarConflictSummary> conflicts;
  final int totalConflictCount;
  final bool truncatedConflicts;
}

AgentCalendarAvailabilityResult findAgentCalendarAvailability({
  required DateTime rangeStart,
  required DateTime rangeEnd,
  required Duration duration,
  required Iterable<AgentCalendarBusyBlock> busyBlocks,
  AgentCalendarWorkingHours? workingHours,
  Duration step = const Duration(minutes: 30),
  int maxCandidates = 5,
  int maxConflicts = 10,
}) {
  final start = rangeStart.toUtc();
  final end = rangeEnd.toUtc();
  if (!end.isAfter(start) ||
      duration <= Duration.zero ||
      step <= Duration.zero ||
      maxCandidates < 1) {
    return const AgentCalendarAvailabilityResult(
      slots: [],
      conflicts: [],
      totalConflictCount: 0,
      truncatedConflicts: false,
    );
  }

  final busy = _normalizeBusyBlocks(
    busyBlocks: busyBlocks,
    rangeStart: start,
    rangeEnd: end,
  );
  final conflicts = _mergeConflicts(busy);
  final freeIntervals = _freeIntervals(
    rangeStart: start,
    rangeEnd: end,
    conflicts: conflicts,
  );
  final candidateIntervals = workingHours == null
      ? freeIntervals
      : _intersectIntervals(
          freeIntervals,
          _workingHourWindows(
            rangeStart: start,
            rangeEnd: end,
            workingHours: workingHours,
          ),
        );

  final slots = <AgentCalendarAvailabilitySlot>[];
  for (final interval in candidateIntervals) {
    var cursor = interval.start;
    while (slots.length < maxCandidates) {
      final slotEnd = cursor.add(duration);
      if (slotEnd.isAfter(interval.end)) break;
      slots.add(
        AgentCalendarAvailabilitySlot(startTime: cursor, endTime: slotEnd),
      );
      cursor = cursor.add(step);
    }
    if (slots.length >= maxCandidates) break;
  }

  return AgentCalendarAvailabilityResult(
    slots: List.unmodifiable(slots),
    conflicts: List.unmodifiable(conflicts.take(maxConflicts)),
    totalConflictCount: conflicts.length,
    truncatedConflicts: conflicts.length > maxConflicts,
  );
}

List<_BusyBlock> _normalizeBusyBlocks({
  required Iterable<AgentCalendarBusyBlock> busyBlocks,
  required DateTime rangeStart,
  required DateTime rangeEnd,
}) {
  final normalized = <_BusyBlock>[];
  for (final block in busyBlocks) {
    final start = _maxDate(block.startTime.toUtc(), rangeStart);
    final end = _minDate(block.endTime.toUtc(), rangeEnd);
    if (!end.isAfter(start)) continue;
    normalized.add(
      _BusyBlock(
        start: start,
        end: end,
        isAllDay: block.isAllDay,
        calendarIdAlias: block.calendarIdAlias,
      ),
    );
  }
  normalized.sort((a, b) {
    final startCompare = a.start.compareTo(b.start);
    return startCompare != 0 ? startCompare : a.end.compareTo(b.end);
  });
  return normalized;
}

List<AgentCalendarConflictSummary> _mergeConflicts(List<_BusyBlock> busy) {
  final conflicts = <AgentCalendarConflictSummary>[];
  if (busy.isEmpty) return conflicts;

  var start = busy.first.start;
  var end = busy.first.end;
  var eventCount = 0;
  var hasAllDay = false;
  var aliases = <String>{};

  void flush() {
    conflicts.add(
      AgentCalendarConflictSummary(
        startTime: start,
        endTime: end,
        eventCount: eventCount,
        calendarIdAliases: (aliases.toList()..sort()),
        hasAllDay: hasAllDay,
      ),
    );
  }

  for (final block in busy) {
    if (eventCount == 0) {
      start = block.start;
      end = block.end;
      eventCount = 1;
      hasAllDay = block.isAllDay;
      aliases = {block.calendarIdAlias};
      continue;
    }
    if (!block.start.isAfter(end)) {
      if (block.end.isAfter(end)) end = block.end;
      eventCount++;
      hasAllDay = hasAllDay || block.isAllDay;
      aliases.add(block.calendarIdAlias);
      continue;
    }
    flush();
    start = block.start;
    end = block.end;
    eventCount = 1;
    hasAllDay = block.isAllDay;
    aliases = {block.calendarIdAlias};
  }
  flush();
  return conflicts;
}

List<_Interval> _freeIntervals({
  required DateTime rangeStart,
  required DateTime rangeEnd,
  required List<AgentCalendarConflictSummary> conflicts,
}) {
  final intervals = <_Interval>[];
  var cursor = rangeStart;
  for (final conflict in conflicts) {
    if (conflict.startTime.isAfter(cursor)) {
      intervals.add(_Interval(cursor, conflict.startTime));
    }
    if (conflict.endTime.isAfter(cursor)) {
      cursor = conflict.endTime;
    }
  }
  if (rangeEnd.isAfter(cursor)) intervals.add(_Interval(cursor, rangeEnd));
  return intervals;
}

List<_Interval> _workingHourWindows({
  required DateTime rangeStart,
  required DateTime rangeEnd,
  required AgentCalendarWorkingHours workingHours,
}) {
  if (workingHours.endMinuteOfDay <= workingHours.startMinuteOfDay) {
    return const [];
  }
  if (workingHours.utcOffsetResolver != null) {
    return _resolvedWorkingHourWindows(rangeStart, rangeEnd, workingHours);
  }
  final windows = <_Interval>[];
  final baseOffset = Duration(
    minutes: workingHours.offsetMinutesAt(rangeStart),
  );
  // Pad by a day on each side so a DST shift cannot drop the first or last
  // local day; out-of-range windows are clipped away below.
  var localDay = _localDate(
    rangeStart.add(baseOffset).subtract(const Duration(days: 1)),
  );
  final lastLocalDay = _localDate(
    rangeEnd
        .add(Duration(minutes: workingHours.offsetMinutesAt(rangeEnd)))
        .add(const Duration(days: 1)),
  );
  while (!localDay.isAfter(lastLocalDay)) {
    if (workingHours.weekdays.contains(localDay.weekday)) {
      final localMidnight = DateTime.utc(
        localDay.year,
        localDay.month,
        localDay.day,
      );
      final offset = Duration(minutes: workingHours.utcOffsetMinutes);
      final windowStart = localMidnight
          .add(Duration(minutes: workingHours.startMinuteOfDay))
          .subtract(offset);
      final windowEnd = localMidnight
          .add(Duration(minutes: workingHours.endMinuteOfDay))
          .subtract(offset);
      final start = _maxDate(windowStart, rangeStart);
      final end = _minDate(windowEnd, rangeEnd);
      if (end.isAfter(start)) windows.add(_Interval(start, end));
    }
    localDay = localDay.add(const Duration(days: 1));
  }
  return windows;
}

List<_Interval> _resolvedWorkingHourWindows(
  DateTime rangeStart,
  DateTime rangeEnd,
  AgentCalendarWorkingHours hours,
) {
  final windows = <_Interval>[];
  DateTime? windowStart;
  var cursor = rangeStart;
  // Both the working-hour boundaries and resolver offsets have minute
  // precision. Test UTC minutes against local wall time: skipped minutes have
  // no preimage; repeated minutes have two, with any intervening gap excluded.
  // This also avoids selecting an arbitrary side of an ambiguous boundary.
  while (cursor.isBefore(rangeEnd)) {
    final local = cursor.add(Duration(minutes: hours.offsetMinutesAt(cursor)));
    final minute = local.hour * 60 + local.minute;
    final inside =
        hours.weekdays.contains(local.weekday) &&
        minute >= hours.startMinuteOfDay &&
        minute < hours.endMinuteOfDay;
    if (inside) {
      windowStart ??= cursor;
    } else if (windowStart != null) {
      windows.add(_Interval(windowStart, cursor));
      windowStart = null;
    }
    cursor = _minDate(
      DateTime.utc(
        cursor.year,
        cursor.month,
        cursor.day,
        cursor.hour,
        cursor.minute + 1,
      ),
      rangeEnd,
    );
  }
  if (windowStart != null) windows.add(_Interval(windowStart, rangeEnd));
  return windows;
}

List<_Interval> _intersectIntervals(
  List<_Interval> left,
  List<_Interval> right,
) {
  final result = <_Interval>[];
  var i = 0;
  var j = 0;
  while (i < left.length && j < right.length) {
    final start = _maxDate(left[i].start, right[j].start);
    final end = _minDate(left[i].end, right[j].end);
    if (end.isAfter(start)) result.add(_Interval(start, end));
    if (left[i].end.isBefore(right[j].end)) {
      i++;
    } else {
      j++;
    }
  }
  return result;
}

DateTime _localDate(DateTime value) {
  return DateTime.utc(value.year, value.month, value.day);
}

DateTime _maxDate(DateTime a, DateTime b) => a.isAfter(b) ? a : b;

DateTime _minDate(DateTime a, DateTime b) => a.isBefore(b) ? a : b;

class _BusyBlock {
  const _BusyBlock({
    required this.start,
    required this.end,
    required this.isAllDay,
    required this.calendarIdAlias,
  });

  final DateTime start;
  final DateTime end;
  final bool isAllDay;
  final String calendarIdAlias;
}

class _Interval {
  const _Interval(this.start, this.end);

  final DateTime start;
  final DateTime end;
}
