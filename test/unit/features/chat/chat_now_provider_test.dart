// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';

/// A clock the test moves by hand, standing in for the device wall clock.
class _FakeClock {
  _FakeClock(this._now);

  DateTime _now;

  DateTime call() => _now;

  void set(DateTime value) => _now = value;
}

ProviderContainer _container(List<Override> overrides) {
  final container = ProviderContainer(overrides: overrides);
  addTearDown(container.dispose);
  return container;
}

void main() {
  group('durationUntilNextMinute', () {
    test('always lands on the next whole minute and never returns zero', () {
      expect(
        durationUntilNextMinute(DateTime(2026, 9, 21, 8, 30)),
        const Duration(minutes: 1),
      );
      expect(
        durationUntilNextMinute(DateTime(2026, 9, 21, 8, 30, 20)),
        const Duration(seconds: 40),
      );
      expect(
        durationUntilNextMinute(DateTime(2026, 9, 21, 8, 30, 59, 750)),
        const Duration(milliseconds: 250),
      );

      for (var second = 0; second < 60; second++) {
        final left = durationUntilNextMinute(
          DateTime(2026, 9, 21, 8, 30, second, 123),
        );
        expect(left, greaterThan(Duration.zero));
        expect(left, lessThanOrEqualTo(const Duration(minutes: 1)));
      }
    });
  });

  group('chatGreetingPeriodProvider', () {
    test('selects night, morning, afternoon and evening from local hour', () {
      for (final (hour, expected) in const <(int, ChatGreetingPeriod)>[
        (0, ChatGreetingPeriod.night),
        (4, ChatGreetingPeriod.night),
        (5, ChatGreetingPeriod.morning),
        (8, ChatGreetingPeriod.morning),
        (11, ChatGreetingPeriod.morning),
        (12, ChatGreetingPeriod.afternoon),
        (14, ChatGreetingPeriod.afternoon),
        (17, ChatGreetingPeriod.afternoon),
        (18, ChatGreetingPeriod.evening),
        (20, ChatGreetingPeriod.evening),
        (23, ChatGreetingPeriod.evening),
      ]) {
        final container = _container([
          chatClockProvider.overrideWithValue(
            () => DateTime(2026, 9, 21, hour, 30),
          ),
        ]);
        expect(
          container.read(chatGreetingPeriodProvider),
          expected,
          reason: 'hour $hour',
        );
      }
    });

    test('reads the boundaries in local time, not UTC', () {
      // 20:00 on the device, expressed as the UTC instant it corresponds to.
      // Reading `.hour` off that instant without converting back would give
      // the UTC hour and, for most of the world, the wrong greeting.
      final localEvening = DateTime(2026, 9, 21, 20, 15);
      final asUtc = localEvening.toUtc();

      final container = _container([
        chatClockProvider.overrideWithValue(() => asUtc),
      ]);

      expect(container.read(chatNowProvider).isAtSameMomentAs(asUtc), isTrue);
      expect(
        container.read(chatGreetingPeriodProvider),
        ChatGreetingPeriod.evening,
      );
    });
  });

  group('chatNowProvider', () {
    test('advances with the clock instead of freezing at first read', () async {
      final clock = _FakeClock(DateTime(2026, 9, 21, 8, 59));
      final ticks = StreamController<DateTime>.broadcast();
      addTearDown(ticks.close);

      final container = _container([
        chatClockProvider.overrideWithValue(clock.call),
        chatClockTickProvider.overrideWith((ref) => ticks.stream),
      ]);
      container.listen(chatNowProvider, (_, _) {});

      final firstRead = container.read(chatNowProvider);
      expect(firstRead, DateTime(2026, 9, 21, 8, 59));
      expect(
        container.read(chatGreetingPeriodProvider),
        ChatGreetingPeriod.morning,
      );

      // Two minutes of wall clock pass; the ticker fires on each boundary.
      clock.set(DateTime(2026, 9, 21, 9, 0));
      ticks.add(clock());
      await container.pump();
      expect(container.read(chatNowProvider), DateTime(2026, 9, 21, 9, 0));

      clock.set(DateTime(2026, 9, 21, 9, 1));
      ticks.add(clock());
      await container.pump();

      final laterRead = container.read(chatNowProvider);
      expect(laterRead, DateTime(2026, 9, 21, 9, 1));
      expect(
        laterRead,
        isNot(firstRead),
        reason: 'the chat clock must not stay frozen at the first read',
      );
    });

    test(
      'crosses the afternoon/evening boundary while the app stays open',
      () async {
        final clock = _FakeClock(DateTime(2026, 9, 21, 17, 59));
        final ticks = StreamController<DateTime>.broadcast();
        addTearDown(ticks.close);

        final container = _container([
          chatClockProvider.overrideWithValue(clock.call),
          chatClockTickProvider.overrideWith((ref) => ticks.stream),
        ]);
        container.listen(chatGreetingPeriodProvider, (_, _) {});

        expect(
          container.read(chatGreetingPeriodProvider),
          ChatGreetingPeriod.afternoon,
        );

        clock.set(DateTime(2026, 9, 21, 18));
        ticks.add(clock());
        await container.pump();

        expect(
          container.read(chatGreetingPeriodProvider),
          ChatGreetingPeriod.evening,
        );
      },
    );

    test('still honours overrideWithValue for deterministic surfaces', () {
      final pinned = DateTime(2026, 9, 21, 14);
      final container = _container([chatNowProvider.overrideWithValue(pinned)]);

      expect(container.read(chatNowProvider), pinned);
      expect(
        container.read(chatGreetingPeriodProvider),
        ChatGreetingPeriod.afternoon,
      );
    });

    test('defaults to the device local clock', () {
      final container = _container(const []);
      final before = DateTime.now();
      final now = container.read(chatClockProvider)();

      expect(now.isUtc, isFalse);
      expect(
        now.difference(before).abs(),
        lessThan(const Duration(seconds: 5)),
      );
    });
  });
}
