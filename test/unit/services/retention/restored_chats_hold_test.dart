// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';
import 'package:unboundchat/services/retention/restored_chats_hold.dart';

import '../../../helpers/test_database.dart';

const _week = Duration(days: 7);
const _day = Duration(days: 1);

void main() {
  final restoredAt = DateTime.utc(2026, 3, 1, 12);
  late AppDatabase database;

  setUp(() => database = createTestDatabase());
  tearDown(() => database.close());

  Future<void> restoredAtClock(DateTime clock) =>
      RestoredChatsHold.begin(database, clock);
  Future<bool> waits(DateTime clock, [Duration period = _week]) =>
      RestoredChatsHold.isActive(
        database,
        period,
        clock,
        requireCurrent: () {},
      );
  Future<int> records() async =>
      (await database.select(database.appDataMigrations).get()).length;

  test('chats that were never restored do not wait', () async {
    expect(await waits(restoredAt), isFalse);
  });

  test('daily starts end the wait after exactly one full period', () async {
    await restoredAtClock(restoredAt);
    for (var day = 0; day < 7; day++) {
      expect(await waits(restoredAt.add(_day * day)), isTrue, reason: '$day');
    }
    expect(
      await waits(restoredAt.add(_week - const Duration(milliseconds: 1))),
      isTrue,
    );
    expect(await records(), 1);
    expect(await waits(restoredAt.add(_week)), isFalse);
    expect(await records(), 0);
    expect(await waits(restoredAt.add(_week)), isFalse);
    expect(await records(), 0);
  });

  test('a refused rule neither ends the wait nor counts time', () async {
    await restoredAtClock(restoredAt);
    for (final day in [3, 6]) {
      await waits(restoredAt.add(_day * day));
    }
    await expectLater(
      RestoredChatsHold.isActive(
        database,
        _week,
        restoredAt.add(_day * 9),
        requireCurrent: () => throw const ChatRetentionPolicyUnavailable(),
      ),
      throwsA(isA<ChatRetentionPolicyUnavailable>()),
    );
    expect(await records(), 1);
    expect(await waits(restoredAt.add(_day * 6)), isTrue);
  });

  test('many starts in a row do not shorten the wait', () async {
    await restoredAtClock(restoredAt);
    for (var start = 0; start < 50; start++) {
      expect(await waits(restoredAt.add(Duration(minutes: start))), isTrue);
    }
  });

  test('one jump of the clock ahead does not end the wait at once', () async {
    await restoredAtClock(restoredAt);
    expect(await waits(restoredAt.add(_day)), isTrue);

    final wrong = restoredAt.add(const Duration(days: 4000));
    expect(await waits(wrong), isTrue);
    expect(await waits(wrong), isTrue);
    // Corrected again: nothing counts until the clock passes the wrong time.
    for (final day in [2, 4, 60, 3999]) {
      expect(await waits(restoredAt.add(_day * day)), isTrue, reason: '$day');
    }
    expect(await waits(wrong.add(_day * 3)), isFalse);
  });

  test('a clock that was far behind during the restore halves the '
      'wait', () async {
    await restoredAtClock(DateTime.utc(1970));
    expect(await waits(restoredAt), isTrue);
    expect(await waits(restoredAt.add(_day * 3)), isTrue);
    expect(await waits(restoredAt.add(_week ~/ 2)), isFalse);
  });

  test('a clock that was far ahead during the restore only delays the '
      'end', () async {
    final wrong = restoredAt.add(const Duration(days: 4000));
    await restoredAtClock(wrong);
    for (final day in [0, 7, 14, 3999]) {
      expect(await waits(restoredAt.add(_day * day)), isTrue, reason: '$day');
    }
    expect(await waits(wrong.add(_day * 3)), isTrue);
    expect(await waits(wrong.add(_day * 6)), isTrue);
    expect(await waits(wrong.add(_day * 7)), isFalse);
  });

  test('a clock moved back and corrected does not count the same time '
      'twice', () async {
    await restoredAtClock(restoredAt);
    expect(await waits(restoredAt.add(_day * 3)), isTrue);
    for (var round = 0; round < 5; round++) {
      expect(await waits(restoredAt), isTrue);
      expect(await waits(restoredAt.add(_day * 3)), isTrue);
    }
    expect(await waits(restoredAt.add(_day * 4)), isTrue);
    expect(await waits(restoredAt.add(_week - _day)), isTrue);
    expect(await waits(restoredAt.add(_week)), isFalse);
  });

  test('a longer period chosen later is waited out in full', () async {
    await restoredAtClock(restoredAt);
    expect(await waits(restoredAt.add(_day * 3)), isTrue);
    expect(await waits(restoredAt.add(_day * 6)), isTrue);
    expect(
      await waits(restoredAt.add(_day * 8), const Duration(days: 30)),
      isTrue,
    );
  });

  test('a repeated recovery keeps the wait that has begun', () async {
    await restoredAtClock(restoredAt);
    await waits(restoredAt.add(_day * 3));
    await waits(restoredAt.add(_day * 6));
    await RestoredChatsHold.beginIfAbsent(database, restoredAt.add(_day * 6));

    expect(await waits(restoredAt.add(_day * 7)), isFalse);
    await RestoredChatsHold.beginIfAbsent(database, restoredAt.add(_day * 7));
    expect(await waits(restoredAt.add(_day * 10)), isTrue);
  });

  test('a second restore starts the wait again', () async {
    await restoredAtClock(restoredAt);
    await waits(restoredAt.add(_day * 3));
    await waits(restoredAt.add(_day * 6));
    await restoredAtClock(restoredAt.add(_day * 6));

    expect(await waits(restoredAt.add(_day * 9)), isTrue);
    expect(await waits(restoredAt.add(_day * 12)), isTrue);
    expect(await waits(restoredAt.add(_day * 13)), isFalse);
  });

  for (final record in [
    null,
    '',
    '[]',
    '{"waitedMs":"0","seenAtMs":0}',
    '{"waitedMs":0}',
    '{"waitedMs":-1,"seenAtMs":0}',
  ]) {
    test('the record $record is refused and stays', () async {
      await restoredAtClock(restoredAt);
      await database
          .update(database.appDataMigrations)
          .write(AppDataMigrationsCompanion(detailsJson: Value(record)));

      for (var start = 0; start < 2; start++) {
        await expectLater(
          waits(restoredAt.add(_week * 9)),
          throwsA(isA<ChatRetentionPolicyUnavailable>()),
        );
      }
    });
  }
}
