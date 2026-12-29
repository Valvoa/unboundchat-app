// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/test_database.dart';

Matcher sameMoment(DateTime expected) => predicate<DateTime>(
  (actual) => actual.isAtSameMomentAs(expected),
  'same moment as $expected',
);

void main() {
  late AppDatabase db;
  late CursorManager manager;

  setUp(() {
    db = createTestDatabase();
    manager = CursorManager(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('CursorManager', () {
    test('round-trips a large v2 sequence as a decimal JSON string', () async {
      final seq = BigInt.parse('123456789012345678901234567890');

      await manager.setChangeSeqCursor('message', seq);

      final cursor = await manager.getCursor('message');
      expect(cursor.version, 2);
      expect(cursor.legacyUpdatedAt, isNull);
      expect(cursor.changeSeq, seq);
      expect(cursor.isV2, isTrue);

      final state = await (db.select(
        db.syncState,
      )..where((row) => row.entityType.equals('message'))).getSingle();
      expect(jsonDecode(state.lastSyncCursor!), {
        'v': 2,
        'seq': seq.toString(),
      });
    });

    final legacyAt = DateTime.utc(2026, 7, 20, 12);
    const invalidCursors = [
      (
        entityType: 'invalid-json',
        encoded: '{not json',
        reason: 'invalid',
        legacy: true,
      ),
      (
        entityType: 'non-object',
        encoded: '[]',
        reason: 'invalid_shape',
        legacy: true,
      ),
      (
        entityType: 'unknown-version',
        encoded: '{"v":3,"seq":"42"}',
        reason: 'invalid_version',
        legacy: true,
      ),
      (
        entityType: 'invalid-sequence',
        encoded: '{"v":2,"seq":"not-a-number"}',
        reason: 'invalid_sequence',
        legacy: false,
      ),
      (
        entityType: 'negative-sequence',
        encoded: '{"v":2,"seq":"-1"}',
        reason: 'invalid_sequence',
        legacy: false,
      ),
      (
        entityType: 'wrong-version-type',
        encoded: '{"v":"2","seq":"42"}',
        reason: 'invalid_version',
        legacy: true,
      ),
      (
        entityType: 'wrong-sequence-type',
        encoded: '{"v":2,"seq":42}',
        reason: 'invalid_sequence',
        legacy: false,
      ),
      (
        entityType: 'non-decimal-sequence',
        encoded: '{"v":2,"seq":"0x2a"}',
        reason: 'invalid_sequence',
        legacy: false,
      ),
    ];

    for (final testCase in invalidCursors) {
      test(
        'invalid persisted cursor falls back for ${testCase.entityType}',
        () async {
          final lines = <String>[];
          final logger = AppLogger.instance..installSessionSink(lines.add);
          addTearDown(logger.clearSessionSink);

          await db
              .into(db.syncState)
              .insert(
                SyncStateCompanion.insert(
                  entityType: testCase.entityType,
                  lastSyncAt: Value(testCase.legacy ? legacyAt : null),
                  lastSyncCursor: Value(testCase.encoded),
                ),
              );

          final cursor = await manager.getCursor(testCase.entityType);
          expect(cursor.version, testCase.legacy ? 1 : isNull);
          expect(
            cursor.legacyUpdatedAt,
            testCase.legacy ? sameMoment(legacyAt) : isNull,
          );
          expect(cursor.changeSeq, isNull);

          final eventId = LogEvents.syncCursorReadDegraded.id;
          final event = lines
              .where((line) => line.contains('event=$eventId '))
              .single;
          expect(event, contains(' reason=${testCase.reason} '));
        },
      );
    }

    test(
      'legacy detection and bootstrap cover legacy, v2, and empty state',
      () async {
        await manager.setLastSync('conversation', DateTime.utc(2026, 7, 20));
        await manager.setChangeSeqCursor('message', BigInt.from(25));

        expect(await manager.isLegacy('conversation'), isTrue);
        expect(await manager.needsV2Bootstrap('conversation'), isTrue);

        expect(await manager.isLegacy('message'), isFalse);
        expect(await manager.needsV2Bootstrap('message'), isFalse);

        expect(await manager.isLegacy('folder'), isFalse);
        expect(await manager.needsV2Bootstrap('folder'), isTrue);
        expect((await manager.getCursor('folder')).isNone, isTrue);
      },
    );

    test(
      'rejects a v2 sequence regression and retains the high-water mark',
      () async {
        await manager.setChangeSeqCursor('tool_data', BigInt.from(100));

        await manager.setChangeSeqCursor('tool_data', BigInt.from(99));

        final cursor = await manager.getCursor('tool_data');
        expect(cursor.changeSeq, BigInt.from(100));
      },
    );

    test('equal v2 sequence is an idempotent complete no-op', () async {
      final initialTimestamp = DateTime.utc(2026, 7, 20);
      await manager.setChangeSeqCursor(
        'agent_memory',
        BigInt.from(100),
        maxUpdatedAt: initialTimestamp,
      );

      await manager.setChangeSeqCursor(
        'agent_memory',
        BigInt.from(100),
        maxUpdatedAt: initialTimestamp.add(const Duration(days: 1)),
      );

      expect(
        await manager.getLastSync('agent_memory'),
        sameMoment(initialTimestamp),
      );
      expect(
        (await manager.getCursor('agent_memory')).changeSeq,
        BigInt.from(100),
      );
    });

    test(
      'fresh v2 cursor coexists with the greatest legacy timestamp',
      () async {
        final firstTimestamp = DateTime.utc(2026, 7, 20, 10);
        final earlierTimestamp = firstTimestamp.subtract(
          const Duration(hours: 1),
        );
        final laterTimestamp = firstTimestamp.add(const Duration(hours: 1));

        await manager.setChangeSeqCursor(
          'cost_event',
          BigInt.from(10),
          maxUpdatedAt: firstTimestamp,
        );
        expect(
          await manager.getLastSync('cost_event'),
          sameMoment(firstTimestamp),
        );

        await manager.setChangeSeqCursor(
          'cost_event',
          BigInt.from(11),
          maxUpdatedAt: earlierTimestamp,
        );
        expect(
          await manager.getLastSync('cost_event'),
          sameMoment(firstTimestamp),
        );

        await manager.setChangeSeqCursor(
          'cost_event',
          BigInt.from(12),
          maxUpdatedAt: laterTimestamp,
        );

        expect(
          await manager.getLastSync('cost_event'),
          sameMoment(laterTimestamp),
        );
        final cursor = await manager.getCursor('cost_event');
        expect(cursor.version, 2);
        expect(cursor.changeSeq, BigInt.from(12));
      },
    );

    test('clearAll removes v1 and v2 state for every entity type', () async {
      await manager.setLastSync('conversation', DateTime.utc(2026, 7, 20));
      await manager.setChangeSeqCursor(
        'message',
        BigInt.from(123),
        maxUpdatedAt: DateTime.utc(2026, 7, 21),
      );

      await manager.clearAll();

      for (final entityType in ['conversation', 'message']) {
        expect((await manager.getCursor(entityType)).isNone, isTrue);
        expect(await manager.getLastSync(entityType), isNull);
      }
      expect(await db.select(db.syncState).get(), isEmpty);
    });

    test('clearFor removes only named entity types in both formats', () async {
      final folderTimestamp = DateTime.utc(2026, 7, 20);
      final conversationTimestamp = DateTime.utc(2026, 7, 21);
      await manager.setLastSync('folder', folderTimestamp);
      await manager.setChangeSeqCursor(
        'conversation',
        BigInt.from(123),
        maxUpdatedAt: conversationTimestamp,
      );
      await manager.setChangeSeqCursor(
        'message',
        BigInt.from(456),
        maxUpdatedAt: DateTime.utc(2026, 7, 22),
      );
      await manager.setLastSync('agent_run', DateTime.utc(2026, 7, 23));

      await manager.clearFor(['folder', 'message']);

      expect((await manager.getCursor('folder')).isNone, isTrue);
      expect((await manager.getCursor('message')).isNone, isTrue);
      expect(
        await manager.getLastSync('conversation'),
        sameMoment(conversationTimestamp),
      );
      expect(
        (await manager.getCursor('conversation')).changeSeq,
        BigInt.from(123),
      );
      expect((await manager.getCursor('agent_run')).isLegacy, isTrue);
      expect(
        (await db.select(db.syncState).get()).map((row) => row.entityType),
        unorderedEquals(['conversation', 'agent_run']),
      );
    });
  });
}
