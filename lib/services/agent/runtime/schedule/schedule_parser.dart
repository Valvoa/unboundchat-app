// SPDX-License-Identifier: MIT
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

// A February 29 cron rule can have nearly four years between fires.
const _cronSearchDays = 5 * 366;
bool _zonesInitialized = false;

/// One of Hermes' five schedule forms, resolved in the device's time zone.
final class ParsedSchedule {
  ParsedSchedule._({
    required this.expression,
    required this.kind,
    required this.timeZone,
    this.interval,
    this.onceAt,
    this.cron,
  }) : _fields = cron == null ? null : _CronFields.parse(cron),
       _zone = _location(timeZone);

  final _CronFields? _fields;
  final tz.Location _zone;

  final String expression;
  final String kind;
  final String timeZone;
  final Duration? interval;
  final DateTime? onceAt;
  final String? cron;

  /// Finds the first due instant strictly after [after].
  DateTime? nextAfter(DateTime after, {DateTime? anchor}) {
    final point = after.toUtc();
    if (kind == 'once') {
      return onceAt!.isAfter(point) ? onceAt : null;
    }
    if (kind == 'interval') {
      final first = (anchor ?? point).toUtc();
      if (first.isAfter(point)) return first;
      final steps =
          point.difference(first).inMicroseconds ~/ interval!.inMicroseconds +
          1;
      return first.add(
        Duration(microseconds: steps * interval!.inMicroseconds),
      );
    }
    final next = _cronBetween(
      point.add(const Duration(microseconds: 1)),
      point.add(const Duration(days: _cronSearchDays)),
      _zone,
      _fields!,
      firstOnly: true,
    ).first;
    if (next == null) {
      throw const FormatException('Cron has no due time in five years');
    }
    return next;
  }

  /// Finds the newest due instant through [now], collapsing missed fires.
  DateTime? latestDue(DateTime from, DateTime now, {DateTime? anchor}) {
    if (from.isAfter(now)) return null;
    if (kind == 'once') {
      return onceAt!.isBefore(from) || onceAt!.isAfter(now) ? null : onceAt;
    }
    if (kind == 'interval') {
      final first = (anchor ?? from).toUtc();
      if (first.isAfter(now)) return null;
      final cycles =
          now.toUtc().difference(first).inMicroseconds ~/
          interval!.inMicroseconds;
      final latest = first.add(
        Duration(microseconds: cycles * interval!.inMicroseconds),
      );
      return latest.isBefore(from) ? null : latest;
    }
    return _cronBetween(from.toUtc(), now.toUtc(), _zone, _fields!).last;
  }

  /// Summarizes missed instants without materializing or visiting each fire.
  ({DateTime? from, DateTime? through, int count}) missedBefore(
    DateTime from,
    DateTime latest,
  ) {
    if (!from.isBefore(latest)) return (from: null, through: null, count: 0);
    if (kind == 'interval') {
      final count =
          latest.difference(from).inMicroseconds ~/ interval!.inMicroseconds;
      return (
        from: from.toUtc(),
        through: latest.subtract(interval!),
        count: count,
      );
    }
    if (kind == 'once') return (from: null, through: null, count: 0);
    final window = _cronBetween(
      from.toUtc(),
      latest.subtract(const Duration(microseconds: 1)),
      _zone,
      _fields!,
    );
    return (from: window.first, through: window.last, count: window.count);
  }
}

/// Parses Hermes intervals, one-shot delays, day/time, cron and timestamps.
ParsedSchedule parseSchedule(
  String raw, {
  required String timeZone,
  required DateTime now,
}) {
  final expression = raw.trim();
  final lower = expression.toLowerCase();
  final location = _location(timeZone);
  final natural = _naturalCron(lower);
  if (natural != null) {
    _CronFields.parse(natural);
    return ParsedSchedule._(
      expression: expression,
      kind: 'dayTime',
      timeZone: timeZone,
      cron: natural,
    );
  }
  if (lower.startsWith('every ')) {
    final minutes = _durationMinutes(lower.substring(6));
    return ParsedSchedule._(
      expression: expression,
      kind: 'interval',
      timeZone: timeZone,
      interval: Duration(minutes: minutes),
    );
  }
  final fields = expression.split(RegExp(r'\s+'));
  if (fields.length == 5) {
    _CronFields.parse(expression);
    return ParsedSchedule._(
      expression: expression,
      kind: 'cron',
      timeZone: timeZone,
      cron: expression,
    );
  }
  if (RegExp(r'^\d{4}-\d\d-\d\d').hasMatch(expression)) {
    final timestamp = DateTime.tryParse(expression);
    if (timestamp == null) throw const FormatException('Invalid timestamp');
    final explicitOffset = RegExp(
      r'(Z|[+-]\d\d:?\d\d)$',
      caseSensitive: false,
    ).hasMatch(expression);
    final at = explicitOffset
        ? timestamp.toUtc()
        : tz.TZDateTime(
            location,
            timestamp.year,
            timestamp.month,
            timestamp.day,
            timestamp.hour,
            timestamp.minute,
            timestamp.second,
          ).toUtc();
    return ParsedSchedule._(
      expression: expression,
      kind: 'once',
      timeZone: timeZone,
      onceAt: at,
    );
  }
  if (lower.startsWith('in ')) {
    return ParsedSchedule._(
      expression: expression,
      kind: 'once',
      timeZone: timeZone,
      onceAt: now.toUtc().add(
        Duration(minutes: _durationMinutes(lower.substring(3))),
      ),
    );
  }
  return ParsedSchedule._(
    expression: expression,
    kind: 'interval',
    timeZone: timeZone,
    interval: Duration(minutes: _durationMinutes(lower)),
  );
}

tz.Location _location(String name) {
  if (!_zonesInitialized) {
    tz_data.initializeTimeZones();
    _zonesInitialized = true;
  }
  return tz.getLocation(name);
}

int _durationMinutes(String raw) {
  final match = RegExp(
    r'^(\d*)\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)$',
  ).firstMatch(raw.trim());
  if (match == null) throw const FormatException('Invalid duration');
  final amount = match.group(1)!.isEmpty ? 1 : int.parse(match.group(1)!);
  if (amount < 1) throw const FormatException('Duration must be positive');
  final factor = switch (match.group(2)![0]) {
    'h' => 60,
    'd' => 1440,
    _ => 1,
  };
  final minutes = amount * factor;
  // Native integer multiplication can wrap before Duration sees the value.
  // Require both conversions to round-trip, rather than accepting a zero or
  // negative interval that breaks the tick's due-time arithmetic.
  if (minutes <= 0 ||
      minutes ~/ factor != amount ||
      Duration(minutes: minutes).inMinutes != minutes) {
    throw const FormatException('Duration exceeds the supported range');
  }
  return minutes;
}

const _days = <String, int>{
  'sun': 0,
  'sunday': 0,
  'mon': 1,
  'monday': 1,
  'tue': 2,
  'tues': 2,
  'tuesday': 2,
  'wed': 3,
  'weds': 3,
  'wednesday': 3,
  'thu': 4,
  'thur': 4,
  'thurs': 4,
  'thursday': 4,
  'fri': 5,
  'friday': 5,
  'sat': 6,
  'saturday': 6,
};

String? _naturalCron(String raw) {
  final tokens = raw.replaceAll(',', ' ').split(RegExp(r'\s+'));
  if (tokens.isEmpty) return null;
  var index = tokens.first == 'every' ? 1 : 0;
  if (index == tokens.length) return null;
  final days = <int>[];
  String? dayField;
  switch (tokens[index]) {
    case 'day' || 'daily' || 'everyday':
      dayField = '*';
      index++;
    case 'weekday' || 'weekdays':
      dayField = '1-5';
      index++;
    case 'weekend' || 'weekends':
      dayField = '0,6';
      index++;
    default:
      while (index < tokens.length) {
        if (tokens[index] == 'and') {
          index++;
          continue;
        }
        final day = _days[tokens[index]];
        if (day == null) break;
        if (!days.contains(day)) days.add(day);
        index++;
      }
      if (days.isNotEmpty) dayField = days.join(',');
  }
  if (dayField == null) return null;
  if (index < tokens.length && tokens[index] == 'at') index++;
  if (index >= tokens.length) return null;
  final time = tokens.sublist(index).join('').toLowerCase();
  if (time == 'noon' || time == 'midday') return '0 12 * * $dayField';
  if (time == 'midnight') return '0 0 * * $dayField';
  final match = RegExp(r'^(\d{1,2})(?::(\d\d))?(am|pm)?$').firstMatch(time);
  if (match == null) return null;
  var hour = int.parse(match.group(1)!);
  final minute = int.parse(match.group(2) ?? '0');
  final meridiem = match.group(3);
  if (minute > 59 ||
      (meridiem != null && (hour < 1 || hour > 12)) ||
      (meridiem == null && hour > 23)) {
    return null;
  }
  if (meridiem != null) hour = hour % 12 + (meridiem == 'pm' ? 12 : 0);
  return '$minute $hour * * $dayField';
}

class _CronFields {
  const _CronFields(
    this.minute,
    this.hour,
    this.day,
    this.month,
    this.weekday,
    this.anyDay,
    this.anyWeekday,
    this.times,
  );
  final Set<int> minute, hour, day, month, weekday;
  final bool anyDay, anyWeekday;
  final List<int> times;

  factory _CronFields.parse(String expression) {
    final parts = expression.toLowerCase().split(RegExp(r'\s+'));
    if (parts.length != 5) {
      throw const FormatException('Cron needs five fields');
    }
    final minutes = _field(parts[0], 0, 59);
    final hours = _field(parts[1], 0, 23);
    final times = [
      for (final h in hours)
        for (final m in minutes) h * 60 + m,
    ]..sort();
    return _CronFields(
      minutes,
      hours,
      _field(parts[2], 1, 31),
      _field(parts[3], 1, 12),
      _field(parts[4], 0, 6, names: _days),
      parts[2] == '*',
      parts[4] == '*',
      times,
    );
  }

  bool matchesDay(DateTime time) {
    final dow = time.weekday % 7;
    final domMatch = day.contains(time.day);
    final dowMatch = weekday.contains(dow);
    final dayMatches = anyDay || anyWeekday
        ? domMatch && dowMatch
        : domMatch || dowMatch;
    return month.contains(time.month) && dayMatches;
  }
}

Set<int> _field(
  String raw,
  int min,
  int max, {
  Map<String, int> names = const {},
}) {
  final values = <int>{};
  for (final group in raw.split(',')) {
    final slash = group.split('/');
    if (slash.length > 2) throw const FormatException('Invalid cron step');
    final step = slash.length == 2 ? int.tryParse(slash[1]) : 1;
    if (step == null || step < 1) {
      throw const FormatException('Invalid cron step');
    }
    final range = slash[0].split('-');
    if (range.length > 2) throw const FormatException('Invalid cron range');
    int parse(String value) => names[value] ?? int.parse(value);
    final start = range[0] == '*' ? min : parse(range[0]);
    final end = range[0] == '*'
        ? max
        : range.length == 2
        ? parse(range[1])
        : slash.length == 2
        ? max
        : start;
    if (start < min || end > max || start > end) {
      throw const FormatException('Cron field out of range');
    }
    for (var value = start; value <= end; value += step) {
      values.add(value);
    }
  }
  return values;
}

// UTC offset segments make skipped and repeated local minutes explicit.
// Within each segment, count allowed minutes with binary searches per calendar
// day, jumping whole excluded months. Work depends on days/zone transitions,
// never on the number of missed fires (up to 1,440 per day).
({int count, DateTime? first, DateTime? last}) _cronBetween(
  DateTime from,
  DateTime through,
  tz.Location location,
  _CronFields fields, {
  bool firstOnly = false,
}) {
  const minuteMs = Duration.millisecondsPerMinute;
  final startMs = from.millisecondsSinceEpoch;
  var cursor = ((startMs + minuteMs - 1) ~/ minuteMs) * minuteMs;
  if (DateTime.fromMillisecondsSinceEpoch(cursor, isUtc: true).isBefore(from)) {
    cursor += minuteMs;
  }
  final end = through.millisecondsSinceEpoch;
  var count = 0;
  DateTime? first, last;
  while (cursor <= end) {
    final zone = location.lookupTimeZone(cursor);
    final segmentEnd = zone.end <= end ? zone.end - 1 : end;
    final offset = zone.timeZone.offset.inMilliseconds;
    final localFrom = DateTime.fromMillisecondsSinceEpoch(
      cursor + offset,
      isUtc: true,
    );
    final localThrough = DateTime.fromMillisecondsSinceEpoch(
      segmentEnd + offset,
      isUtc: true,
    );
    var day = DateTime.utc(localFrom.year, localFrom.month, localFrom.day);
    while (!day.isAfter(localThrough)) {
      if (!fields.month.contains(day.month)) {
        day = DateTime.utc(day.year, day.month + 1);
        continue;
      }
      if (fields.matchesDay(day)) {
        final midnight = day.millisecondsSinceEpoch - offset;
        final low = _lowerBound(
          fields.times,
          ((cursor - midnight) / minuteMs).ceil(),
        );
        final high = _lowerBound(
          fields.times,
          (segmentEnd - midnight) ~/ minuteMs + 1,
        );
        if (high > low) {
          final firstAt = DateTime.fromMillisecondsSinceEpoch(
            midnight + fields.times[low] * minuteMs,
            isUtc: true,
          );
          first ??= firstAt;
          if (firstOnly) return (count: 1, first: first, last: first);
          last = DateTime.fromMillisecondsSinceEpoch(
            midnight + fields.times[high - 1] * minuteMs,
            isUtc: true,
          );
          count += high - low;
        }
      }
      day = day.add(const Duration(days: 1));
    }
    cursor = ((segmentEnd ~/ minuteMs) + 1) * minuteMs;
  }
  return (count: count, first: first, last: last);
}

int _lowerBound(List<int> values, int target) {
  var low = 0;
  var high = values.length;
  while (low < high) {
    final middle = (low + high) ~/ 2;
    if (values[middle] < target) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  return low;
}
