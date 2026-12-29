// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:unboundchat/services/agent/runtime/schedule/schedule_parser.dart';

void main() {
  test('decades of minute fires use an arithmetic summary', () {
    final from = DateTime.utc(1990);
    final now = DateTime.utc(2026, 11, 6, 10, 23, 27);
    final schedule = parseSchedule('every 1m', timeZone: 'UTC', now: from);
    final latest = schedule.latestDue(from, now)!;
    final missed = schedule.missedBefore(from, latest);
    expect(missed.count, latest.difference(from).inMinutes);
    expect(missed.from, from);
    expect(missed.through, latest.subtract(const Duration(minutes: 1)));
    expect(
      schedule.nextAfter(latest, anchor: from),
      DateTime.utc(2026, 11, 6, 10, 24),
    );
  });

  for (final zone in [
    'Europe/Zagreb',
    'America/New_York',
    'Australia/Lord_Howe',
    'Asia/Kathmandu',
  ]) {
    for (final month in [3, 10, 11]) {
      test(
        'calendar summary agrees with minute oracle through DST $zone month=$month',
        () {
          final from = DateTime.utc(2026, month, 1);
          final through = DateTime.utc(2026, month + 1, 1);
          for (final expression in [
            '* * * * *',
            '15,45 1-3 * * *',
            '0 8 5 * mon',
          ]) {
            final schedule = parseSchedule(
              expression,
              timeZone: zone,
              now: from,
            );
            final location = tz.getLocation(zone);
            final fires = <DateTime>[];
            for (
              var at = from;
              !at.isAfter(through);
              at = at.add(const Duration(minutes: 1))
            ) {
              final local = tz.TZDateTime.from(at, location);
              final matches = switch (expression) {
                '* * * * *' => true,
                '15,45 1-3 * * *' =>
                  [15, 45].contains(local.minute) &&
                      local.hour >= 1 &&
                      local.hour <= 3,
                _ =>
                  local.minute == 0 &&
                      local.hour == 8 &&
                      (local.day == 5 || local.weekday == DateTime.monday),
              };
              if (matches) fires.add(at);
            }
            final latest = schedule.latestDue(from, through)!;
            expect(latest, fires.last, reason: expression);
            final missed = schedule.missedBefore(from, latest);
            expect(missed.count, fires.length - 1, reason: expression);
            expect(missed.from, fires.first);
            expect(missed.through, fires[fires.length - 2]);
            for (final fire in [fires.first, fires[fires.length ~/ 2]]) {
              expect(schedule.nextAfter(fire), fires[fires.indexOf(fire) + 1]);
            }
          }
        },
      );
    }
  }

  test('leap calendar jumps retain sparse fires and subminute boundaries', () {
    final rule = parseSchedule(
      '0 8 29 2 *',
      timeZone: 'UTC',
      now: DateTime.utc(2025),
    );
    expect(
      rule.nextAfter(DateTime.utc(2024, 2, 29, 8)),
      DateTime.utc(2028, 2, 29, 8),
    );
    expect(
      rule.latestDue(DateTime.utc(2020), DateTime.utc(2028, 3)),
      DateTime.utc(2028, 2, 29, 8),
    );
    final missed = rule.missedBefore(
      DateTime.utc(2020),
      DateTime.utc(2028, 2, 29, 8),
    );
    expect(missed.count, 2);
    final minute = parseSchedule(
      '* * * * *',
      timeZone: 'UTC',
      now: DateTime.utc(2026),
    );
    final at = DateTime.utc(2026, 1, 1, 0, 0, 0, 0, 1);
    expect(minute.nextAfter(at), DateTime.utc(2026, 1, 1, 0, 1));
  });
}
