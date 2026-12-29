// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/store/src/hermes_outbox_retry_clock.dart';

import '../../../helpers/test_database.dart';

void main() {
  const window = Duration(days: 28);
  final first = DateTime.utc(2026, 9, 6, 12);
  final last = first.add(const Duration(minutes: 5));
  late AppDatabase db;
  late Duration elapsed;

  setUp(() {
    db = createTestDatabase();
    elapsed = const Duration(hours: 1);
  });
  tearDown(() => db.close());

  HermesOutboxRetryClock installed() {
    HermesOutboxRetryClock.installForTesting(db, () => elapsed);
    return HermesOutboxRetryClock.of(db);
  }

  void claim(
    HermesOutboxRetryClock clock, {
    int id = 1,
    bool previouslyAttempted = false,
  }) => clock.claimed(
    id: id,
    bindingId: 7,
    first: first,
    last: last,
    previouslyAttempted: previouslyAttempted,
    at: elapsed,
  );

  test('repositories on one live database share its clock', () async {
    final clock = installed();
    claim(clock);
    expect(identical(HermesOutboxRetryClock.of(db), clock), isTrue);
    expect(HermesOutboxRetryClock.of(db).hasAttempt(1), isTrue);

    final reopened = createTestDatabase();
    addTearDown(reopened.close);
    final fresh = HermesOutboxRetryClock.of(reopened);
    expect(identical(fresh, clock), isFalse);
    expect(fresh.attemptCount, 0);
  });

  test('a test clock cannot replace one that holds attempts', () {
    final clock = installed();
    claim(clock);
    expect(
      () => HermesOutboxRetryClock.installForTesting(db, () => Duration.zero),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'outbox_clock_already_started',
        ),
      ),
    );
    expect(identical(HermesOutboxRetryClock.of(db), clock), isTrue);
  });

  test('elapsed time alone consumes the retry window', () {
    final clock = installed();
    claim(clock);
    elapsed += const Duration(days: 3);
    expect(
      clock.remaining(1, 7, first, last, window),
      window - const Duration(days: 3),
    );

    // A later claim keeps the first attempt's start.
    claim(clock, previouslyAttempted: true);
    elapsed += const Duration(days: 1);
    expect(
      clock.remaining(1, 7, first, last, window),
      window - const Duration(days: 4),
    );

    // Elapsed time running backwards past the claim is not evidence.
    elapsed -= const Duration(days: 2);
    expect(clock.remaining(1, 7, first, last, window), isNull);
  });

  test('remaining requires the remembered attempt identity', () {
    final clock = installed();
    claim(clock);
    expect(clock.remaining(1, 8, first, last, window), isNull);
    expect(clock.remaining(1, 7, last, last, window), isNull);
    expect(clock.remaining(1, 7, first, null, window), isNull);
    expect(clock.remaining(2, 7, first, last, window), isNull);

    clock.forget(1);
    expect(clock.hasAttempt(1), isFalse);
    expect(clock.remaining(1, 7, first, last, window), isNull);
  });

  test('restored contradictory evidence never yields a window', () {
    final clock = installed()
      ..restored(
        id: 1,
        bindingId: 7,
        first: first,
        last: last,
        started: null,
        wallAnchor: last,
        at: elapsed,
      );
    expect(clock.hasAttempt(1), isTrue);
    expect(clock.remaining(1, 7, first, last, window), isNull);
  });

  test('the wall anchor advances only by elapsed time', () {
    final clock = installed();
    expect(clock.anchoredWallNow(1), isNull);
    claim(clock);
    elapsed += const Duration(minutes: 10);
    expect(clock.anchoredWallNow(1), last.add(const Duration(minutes: 10)));
  });

  test('pruning keeps evidence only for live rows', () {
    final clock = installed();
    claim(clock);
    claim(clock, id: 2);
    clock
      ..rememberBackoff(1, wallSeconds: 10, due: elapsed)
      ..rememberBackoff(2, wallSeconds: 20, due: elapsed)
      ..retainOnly({2});
    expect(clock.attemptCount, 1);
    expect(clock.hasAttempt(1), isFalse);
    expect(clock.backoff(1), isNull);
    expect(clock.backoff(2), (wallSeconds: 20, due: elapsed));

    clock.clearBackoff(2);
    expect(clock.backoff(2), isNull);
    expect(clock.hasAttempt(2), isTrue);
  });
}
