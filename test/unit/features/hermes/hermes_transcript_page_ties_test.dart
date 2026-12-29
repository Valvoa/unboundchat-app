// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

// `createdAt` is stored in whole seconds, so these rows tie on the first
// ordering key. Rows without a relay time fall back to `createdAt`.
final _tie = DateTime.utc(2026, 1, 1, 12);

// (id, createdAt, relayCreatedAtMs, sequence)
final _rows = <(int, DateTime, int?, int?)>[
  (1, _tie.subtract(const Duration(seconds: 1)), null, 1),
  (2, _tie, _tie.millisecondsSinceEpoch, 4),
  (3, _tie, null, null),
  (4, _tie, _tie.millisecondsSinceEpoch, 2),
  (5, _tie, null, null),
  // The same sequence as message 4, so only the id breaks the tie.
  (6, _tie, _tie.millisecondsSinceEpoch, 2),
  (7, _tie, null, null),
  (8, _tie, _tie.millisecondsSinceEpoch, 3),
  (9, _tie, null, null),
  (10, _tie.add(const Duration(seconds: 1)), null, 9),
  (11, _tie, null, 7),
];

void main() {
  test(
    'an active transcript window completes when its database closes',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(
        db,
        iconOwnerIsCurrent: () => false,
      );
      final channel = await repository.bindChannel(
        gatewayId: 'close-fixture',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'close',
        displayName: 'Closing transcript',
      );
      await repository.settleIconAssignments();
      await _seed(db, channel.conversationId);

      final transcript = repository.openTranscriptWindow(
        channel.conversationId,
        2,
      );
      final snapshots = StreamIterator(transcript.messages);
      addTearDown(snapshots.cancel);
      expect(await snapshots.moveNext(), isTrue);

      final next = snapshots.moveNext();
      await db.close();
      expect(await next.timeout(const Duration(seconds: 2)), isFalse);

      expect(transcript.hasMoreOlder(), isTrue);
      final grow = transcript.grow();
      expect(transcript.loadingOlder(), isFalse);
      await grow;
    },
  );

  test('pages split inside an ordering tie join to the full order', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(
      db,
      iconOwnerIsCurrent: () => false,
    );
    final channel = await repository.bindChannel(
      gatewayId: 'ties-fixture',
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'ties',
      displayName: 'Tied transcript',
    );
    await repository.settleIconAssignments();
    await _seed(db, channel.conversationId);

    final full = await repository
        .watchRichConversationMessages(channel.conversationId)
        .first;
    final fullIds = [for (final row in full) row.message.id];
    // Acknowledged rows by sequence then id, then unacknowledged rows by id.
    expect(fullIds, [1, 4, 6, 8, 2, 11, 3, 5, 7, 9, 10]);

    for (final limit in [1, 2, 3]) {
      final transcript = repository.openTranscriptWindow(
        channel.conversationId,
        limit,
      );
      final snapshots = StreamIterator(transcript.messages);
      final boundaries = <int>[];
      try {
        expect(await snapshots.moveNext(), isTrue);
        while (transcript.hasMoreOlder()) {
          boundaries.add(snapshots.current.first.message.id);
          await transcript.grow();
          expect(await snapshots.moveNext(), isTrue);
          final orders = snapshots.current
              .map((row) => row.message.id)
              .toList();
          expect(orders, fullIds.sublist(fullIds.length - orders.length));
        }
        expect(snapshots.current.map((row) => row.message.id), fullIds);
      } finally {
        await snapshots.cancel();
      }
      expect(
        boundaries,
        orderedEquals(
          limit == 3
              ? [7, 11, 6]
              : limit == 2
              ? [9, 5, 11, 8, 4]
              : [10, 9, 7, 5, 3, 11, 2, 8, 6, 4, 1],
        ),
        reason: 'limit $limit',
      );
    }
  });
}

Future<void> _seed(AppDatabase db, int conversationId) async {
  final channel = await (db.select(
    db.hermesChannelBindings,
  )..where((row) => row.conversationId.equals(conversationId))).getSingle();
  await db.batch((batch) {
    for (final (id, createdAt, relayCreatedAtMs, sequence) in _rows) {
      batch.insert(
        db.messages,
        MessagesCompanion.insert(
          id: Value(id),
          conversationId: conversationId,
          role: MessageRole.user,
          content: 'Message $id',
          status: MessageStatus.sent,
          createdAt: Value(createdAt),
        ),
      );
      batch.insert(
        db.hermesMessageBindings,
        HermesMessageBindingsCompanion.insert(
          id: Value(id),
          channelBindingId: channel.id,
          localMessageId: id,
          author: HermesMessageAuthor.user,
          direction: HermesMessageDirection.outbound,
          relayMessageId: Value('ties-$id'),
          sequence: Value(sequence),
          relayCreatedAtMs: Value(relayCreatedAtMs),
        ),
      );
    }
  });
}
