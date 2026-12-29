// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_availability.dart';

void main() {
  group('findAgentCalendarAvailability', () {
    test('merges overlapping busy intervals and returns candidate slots', () {
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.utc(2026, 6, 25, 9),
        rangeEnd: DateTime.utc(2026, 6, 25, 17),
        duration: const Duration(minutes: 60),
        step: const Duration(minutes: 60),
        maxCandidates: 4,
        busyBlocks: [
          AgentCalendarBusyBlock(
            calendarIdAlias: 'cal_a111111111111111',
            startTime: DateTime.utc(2026, 6, 25, 10),
            endTime: DateTime.utc(2026, 6, 25, 11),
            isAllDay: false,
          ),
          AgentCalendarBusyBlock(
            calendarIdAlias: 'cal_b222222222222222',
            startTime: DateTime.utc(2026, 6, 25, 10, 30),
            endTime: DateTime.utc(2026, 6, 25, 12),
            isAllDay: false,
          ),
        ],
      );

      expect(result.totalConflictCount, 1);
      expect(result.conflicts.single.startTime, DateTime.utc(2026, 6, 25, 10));
      expect(result.conflicts.single.endTime, DateTime.utc(2026, 6, 25, 12));
      expect(result.conflicts.single.eventCount, 2);
      expect(result.conflicts.single.calendarIdAliases, [
        'cal_a111111111111111',
        'cal_b222222222222222',
      ]);
      expect(result.slots.map((slot) => slot.startTime), [
        DateTime.utc(2026, 6, 25, 9),
        DateTime.utc(2026, 6, 25, 12),
        DateTime.utc(2026, 6, 25, 13),
        DateTime.utc(2026, 6, 25, 14),
      ]);
    });

    test('all-day events block the full clamped event range', () {
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.utc(2026, 6, 25),
        rangeEnd: DateTime.utc(2026, 6, 26),
        duration: const Duration(minutes: 30),
        busyBlocks: [
          AgentCalendarBusyBlock(
            calendarIdAlias: 'cal_a111111111111111',
            startTime: DateTime.utc(2026, 6, 25),
            endTime: DateTime.utc(2026, 6, 26),
            isAllDay: true,
          ),
        ],
      );

      expect(result.slots, isEmpty);
      expect(result.totalConflictCount, 1);
      expect(result.conflicts.single.hasAllDay, isTrue);
    });

    test('empty calendars return working-hour candidates', () {
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.utc(2026, 6, 25, 6),
        rangeEnd: DateTime.utc(2026, 6, 25, 18),
        duration: const Duration(minutes: 30),
        step: const Duration(minutes: 30),
        maxCandidates: 3,
        busyBlocks: const [],
        workingHours: const AgentCalendarWorkingHours(
          startMinuteOfDay: 9 * 60,
          endMinuteOfDay: 17 * 60,
          utcOffsetMinutes: 120,
          weekdays: {4},
        ),
      );

      expect(result.totalConflictCount, 0);
      expect(result.slots.map((slot) => slot.startTime), [
        DateTime.utc(2026, 6, 25, 7),
        DateTime.utc(2026, 6, 25, 7, 30),
        DateTime.utc(2026, 6, 25, 8),
      ]);
    });

    test('offset working hours remain stable across DST-shaped UTC ranges', () {
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.parse('2026-03-29T00:30:00+01:00').toUtc(),
        rangeEnd: DateTime.parse('2026-03-29T04:30:00+02:00').toUtc(),
        duration: const Duration(minutes: 30),
        step: const Duration(minutes: 30),
        maxCandidates: 4,
        busyBlocks: [
          AgentCalendarBusyBlock(
            calendarIdAlias: 'cal_a111111111111111',
            startTime: DateTime.utc(2026, 3, 29, 0),
            endTime: DateTime.utc(2026, 3, 29, 0, 30),
            isAllDay: false,
          ),
        ],
        workingHours: const AgentCalendarWorkingHours(
          startMinuteOfDay: 1 * 60,
          endMinuteOfDay: 5 * 60,
          utcOffsetMinutes: 60,
          weekdays: {7},
        ),
      );

      expect(result.slots.map((slot) => slot.startTime), [
        DateTime.utc(2026, 3, 29, 0, 30),
        DateTime.utc(2026, 3, 29, 1),
        DateTime.utc(2026, 3, 29, 1, 30),
        DateTime.utc(2026, 3, 29, 2),
      ]);
    });

    test('offset resolver shifts working hours across a DST transition', () {
      // Central-Europe-shaped zone: +60 before 2026-03-29T01:00Z, +120 after.
      final transition = DateTime.utc(2026, 3, 29, 1);
      int offsetResolver(DateTime utcInstant) =>
          utcInstant.isBefore(transition) ? 60 : 120;

      // Friday 2026-03-27 (CET, +01:00) through Monday 2026-03-30 (CEST,
      // +02:00). Working hours 09:00-17:00 local on Friday and Monday.
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.utc(2026, 3, 27),
        rangeEnd: DateTime.utc(2026, 3, 31),
        duration: const Duration(hours: 8),
        step: const Duration(minutes: 30),
        maxCandidates: 4,
        busyBlocks: const [],
        workingHours: AgentCalendarWorkingHours(
          startMinuteOfDay: 9 * 60,
          endMinuteOfDay: 17 * 60,
          utcOffsetMinutes: 60,
          weekdays: const {5, 1},
          utcOffsetResolver: offsetResolver,
        ),
      );

      expect(result.slots.map((slot) => slot.startTime), [
        // Friday 09:00 CET == 08:00 UTC.
        DateTime.utc(2026, 3, 27, 8),
        // Monday 09:00 CEST == 07:00 UTC after the transition.
        DateTime.utc(2026, 3, 30, 7),
      ]);
    });

    test(
      'transition windows use each boundary offset and exclude conflicts',
      () {
        final transition = DateTime.utc(2026, 3, 29, 1);
        final result = findAgentCalendarAvailability(
          rangeStart: DateTime.utc(2026, 3, 28, 23),
          rangeEnd: DateTime.utc(2026, 3, 29, 4),
          duration: const Duration(minutes: 30),
          maxCandidates: 20,
          busyBlocks: [
            AgentCalendarBusyBlock(
              calendarIdAlias: 'cal_a',
              startTime: DateTime.utc(2026, 3, 29, 1),
              endTime: DateTime.utc(2026, 3, 29, 1, 30),
              isAllDay: false,
            ),
          ],
          workingHours: AgentCalendarWorkingHours(
            startMinuteOfDay: 60,
            endMinuteOfDay: 300,
            utcOffsetMinutes: 60,
            weekdays: const {7},
            utcOffsetResolver: (instant) =>
                instant.isBefore(transition) ? 60 : 120,
          ),
        );
        expect(result.slots.map((slot) => slot.startTime), [
          DateTime.utc(2026, 3, 29),
          DateTime.utc(2026, 3, 29, 0, 30),
          DateTime.utc(2026, 3, 29, 1, 30),
          DateTime.utc(2026, 3, 29, 2),
          DateTime.utc(2026, 3, 29, 2, 30),
        ]);
      },
    );

    test(
      'nonexistent boundaries clip to the gap and repeated hours stay bounded',
      () {
        final spring = DateTime.utc(2026, 3, 29, 1);
        final gap = findAgentCalendarAvailability(
          rangeStart: DateTime.utc(2026, 3, 29),
          rangeEnd: DateTime.utc(2026, 3, 29, 4),
          duration: const Duration(minutes: 30),
          maxCandidates: 20,
          busyBlocks: const [],
          workingHours: AgentCalendarWorkingHours(
            startMinuteOfDay: 150,
            endMinuteOfDay: 240,
            utcOffsetMinutes: 60,
            weekdays: const {7},
            utcOffsetResolver: (instant) => instant.isBefore(spring) ? 60 : 120,
          ),
        );
        expect(gap.slots.map((slot) => slot.startTime), [
          DateTime.utc(2026, 3, 29, 1),
          DateTime.utc(2026, 3, 29, 1, 30),
        ]);
        final autumn = DateTime.utc(2026, 10, 25, 1);
        final overlap = findAgentCalendarAvailability(
          rangeStart: DateTime.utc(2026, 10, 24, 23),
          rangeEnd: DateTime.utc(2026, 10, 25, 4),
          duration: const Duration(minutes: 30),
          maxCandidates: 20,
          busyBlocks: const [],
          workingHours: AgentCalendarWorkingHours(
            startMinuteOfDay: 150,
            endMinuteOfDay: 180,
            utcOffsetMinutes: 120,
            weekdays: const {7},
            utcOffsetResolver: (instant) => instant.isBefore(autumn) ? 120 : 60,
          ),
        );
        expect(overlap.slots.map((slot) => slot.startTime), [
          DateTime.utc(2026, 10, 25, 0, 30),
          DateTime.utc(2026, 10, 25, 1, 30),
        ]);
      },
    );

    test('fixed offset without resolver keeps legacy uniform behavior', () {
      final result = findAgentCalendarAvailability(
        rangeStart: DateTime.utc(2026, 3, 27),
        rangeEnd: DateTime.utc(2026, 3, 31),
        duration: const Duration(hours: 8),
        step: const Duration(minutes: 30),
        maxCandidates: 4,
        busyBlocks: const [],
        workingHours: const AgentCalendarWorkingHours(
          startMinuteOfDay: 9 * 60,
          endMinuteOfDay: 17 * 60,
          utcOffsetMinutes: 60,
          weekdays: {5, 1},
        ),
      );

      expect(result.slots.map((slot) => slot.startTime), [
        DateTime.utc(2026, 3, 27, 8),
        // Without a resolver the Monday window stays at the fixed offset.
        DateTime.utc(2026, 3, 30, 8),
      ]);
    });
  });
}
