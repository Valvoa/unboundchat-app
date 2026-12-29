// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'claim batch rolls back an earlier claim when a later write aborts',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      var now = DateTime.utc(2026, 9, 6, 12);
      final repository = DriftHermesMessengerRepository(db, now: () => now);
      final conversations = await _makeAvailable(repository, channels: 2);
      for (final conversationId in conversations) {
        await repository.queueText(
          conversationId: conversationId,
          text: 'queued',
        );
      }
      final before = await _outboxRows(db);
      final messagesBefore = await db.select(db.messages).get();
      final bindingsBefore = await db.select(db.hermesMessageBindings).get();
      now = now.add(const Duration(seconds: 10));

      // A claim has one UPDATE per channel head. The trigger fires only after
      // another head has already been changed by this same batch. ABORT rolls
      // back this statement; the surrounding transaction must undo the first.
      await db.customStatement('''
      CREATE TEMP TRIGGER abort_later_claim
      BEFORE UPDATE OF state ON hermes_outbox_items
      WHEN NEW.state = 'attempting' AND EXISTS (
        SELECT 1 FROM hermes_outbox_items
        WHERE id != OLD.id AND state = 'attempting'
      )
      BEGIN SELECT RAISE(ABORT, 'injected claim failure'); END
    ''');
      try {
        await expectLater(
          repository.claimEligibleOutboxAttempts('gateway-1'),
          throwsA(_triggerAbort),
        );
        // Whole-row equality covers state, fence, count, all timestamps and the
        // durable attempt evidence (there is no separate attempt table).
        expect(await _outboxRows(db), before);
        expect(await db.select(db.messages).get(), messagesBefore);
        expect(await db.select(db.hermesMessageBindings).get(), bindingsBefore);
      } finally {
        await db.customStatement('DROP TRIGGER abort_later_claim');
      }

      final claims = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(claims.attempts, hasLength(2));
      final after = await _outboxRows(db);
      for (var index = 0; index < after.length; index++) {
        expect(after[index].state, HermesOutboxState.attempting);
        expect(after[index].attemptFence, before[index].attemptFence + 1);
        expect(after[index].retryCount, before[index].retryCount + 1);
        expect(after[index].firstAttemptAt?.toUtc(), now);
        expect(after[index].lastAttemptAt?.toUtc(), now);
        expect(after[index].updatedAt.toUtc(), now);
      }
    },
  );

  test(
    'finish rolls back outbox failure when the message write aborts',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      var now = DateTime.utc(2026, 9, 6, 12);
      final repository = DriftHermesMessengerRepository(db, now: () => now);
      final conversationId = (await _makeAvailable(repository)).single;
      await repository.queueText(
        conversationId: conversationId,
        text: 'queued',
      );
      final claim = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      final before = await _outboxRows(db);
      final messagesBefore = await db.select(db.messages).get();
      final bindingsBefore = await db.select(db.hermesMessageBindings).get();
      now = now.add(const Duration(seconds: 10));
      await db.customStatement('''
      CREATE TEMP TRIGGER abort_finish_message
      BEFORE UPDATE OF status ON messages
      WHEN NEW.status = 'failed' AND EXISTS (
        SELECT 1 FROM hermes_outbox_items
        WHERE state = 'failed' AND reason_code = 'remoteRejected'
      )
      BEGIN SELECT RAISE(ABORT, 'injected finish failure'); END
    ''');
      const outcome = HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      );
      try {
        await expectLater(
          repository.finishOutboxAttempt(claim, outcome),
          throwsA(_triggerAbort),
        );
        expect(await _outboxRows(db), before);
        expect(await db.select(db.messages).get(), messagesBefore);
        expect(await db.select(db.hermesMessageBindings).get(), bindingsBefore);
      } finally {
        await db.customStatement('DROP TRIGGER abort_finish_message');
      }
      expect(await repository.finishOutboxAttempt(claim, outcome), isTrue);
      final finished = (await _outboxRows(db)).single;
      expect(finished.state, HermesOutboxState.failed);
      expect(finished.reasonCode, HermesOutboxReasonCode.remoteRejected);
      expect(finished.attemptFence, before.single.attemptFence);
      expect(finished.retryCount, before.single.retryCount);
      expect(finished.updatedAt.toUtc(), now);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.failed,
      );
    },
  );

  test(
    'startup recovers a committed claim after database close and reopen',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'hermes-durability-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/outbox.sqlite');
      // Database open repairs use the real wall clock. Keep the fixture in
      // today's safe retry window, at SQLite's whole-second precision.
      var now = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000,
        isUtc: true,
      );
      late HermesOutboxAttemptFence interrupted;
      late HermesOutboxItem claimedRow;
      late Message messageBefore;
      late HermesMessageBinding bindingBefore;

      // Keep the original owner in this scope only. After close, neither its
      // repository nor its database-keyed in-memory clock is reused.
      {
        final db = AppDatabase.forTesting(NativeDatabase(file));
        try {
          final repository = DriftHermesMessengerRepository(db, now: () => now);
          final conversationId = (await _makeAvailable(repository)).single;
          await repository.queueText(
            conversationId: conversationId,
            text: 'queued',
          );
          interrupted = (await repository.claimEligibleOutboxAttempts(
            'gateway-1',
          )).attempts.single;
          claimedRow = await db.select(db.hermesOutboxItems).getSingle();
          messageBefore = await db.select(db.messages).getSingle();
          bindingBefore = await db.select(db.hermesMessageBindings).getSingle();
          expect(claimedRow.state, HermesOutboxState.attempting);
          expect(claimedRow.retryCount, 1);
        } finally {
          await db.close();
        }
      }

      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(reopened.close);
      final restarted = DriftHermesMessengerRepository(
        reopened,
        now: () => now,
      );
      // AppDatabase's beforeOpen repair runs before the repository barrier.
      // It uses the real wall clock, so bound its timestamps around the first
      // read that opens this new connection.
      final openStartedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final recovered = await reopened
          .select(reopened.hermesOutboxItems)
          .getSingle();
      final openFinishedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(recovered.nextAttemptAt, isNotNull);
      expect(
        recovered.nextAttemptAt!.millisecondsSinceEpoch ~/ 1000,
        inInclusiveRange(openStartedAt, openFinishedAt),
      );
      expect(
        recovered,
        claimedRow.copyWith(
          state: HermesOutboxState.backoff,
          attemptFence: claimedRow.attemptFence + 1,
          nextAttemptAt: Value(recovered.nextAttemptAt),
          reasonCode: const Value(HermesOutboxReasonCode.interruptedAttempt),
          updatedAt: recovered.nextAttemptAt!,
        ),
      );
      expect(
        await reopened.select(reopened.messages).getSingle(),
        messageBefore,
      );
      expect(
        await reopened.select(reopened.hermesMessageBindings).getSingle(),
        bindingBefore,
      );

      // Advance beyond the observed recovery deadline before startup anchors
      // its elapsed backoff. Setup and reopening can take arbitrarily long.
      now = recovered.nextAttemptAt!.toUtc().add(const Duration(seconds: 1));

      // Relay/E2E startup then awaits this public barrier. It anchors persisted
      // attempt evidence in the new database's clock without spending another
      // retry or fence on the already recovered backoff row.
      await restarted.recoverInterruptedOutbox();
      await restarted.recoverInterruptedOutbox();
      expect(
        await reopened.select(reopened.hermesOutboxItems).getSingle(),
        recovered,
      );
      expect(await restarted.releaseUnsentOutboxAttempt(interrupted), isFalse);
      expect(
        await restarted.finishOutboxAttempt(
          interrupted,
          const HermesOutboxOutcome.permanent(
            HermesOutboxReasonCode.remoteRejected,
          ),
        ),
        isFalse,
      );

      final retry = (await restarted.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(retry.outboxId, interrupted.outboxId);
      expect(retry.clientMessageId, interrupted.clientMessageId);
      expect(retry.attemptFence, interrupted.attemptFence + 2);
      expect(retry.retryCount, 2);
      expect(retry.firstAttemptAt.toUtc(), interrupted.firstAttemptAt.toUtc());
      final retried = await reopened
          .select(reopened.hermesOutboxItems)
          .getSingle();
      expect(retried.state, HermesOutboxState.attempting);
      expect(retried.lastAttemptAt?.toUtc(), now);
      expect(retried.nextAttemptAt, isNull);
    },
  );
}

final _triggerAbort = isA<SqliteException>().having(
  (error) => error.extendedResultCode,
  'SQLITE_CONSTRAINT_TRIGGER',
  1811,
);

Future<List<HermesOutboxItem>> _outboxRows(AppDatabase db) => (db.select(
  db.hermesOutboxItems,
)..orderBy([(table) => OrderingTerm.asc(table.id)])).get();

Future<List<int>> _makeAvailable(
  DriftHermesMessengerRepository repository, {
  int channels = 1,
}) async {
  await repository.applyTopologySnapshot(
    HermesTopologySnapshot(
      localDeviceId: 'device-1',
      gateways: [
        HermesTopologyGateway(
          gatewayId: 'gateway-1',
          channels: [
            for (var index = 1; index <= channels; index++)
              HermesTopologyChannel(
                channelId: 'channel-$index',
                displayName: 'Helper $index',
                archived: false,
              ),
          ],
        ),
      ],
    ),
  );
  await repository.settleIconAssignments();
  return [
    for (var index = 1; index <= channels; index++)
      (await repository.findConversationId(
        gatewayId: 'gateway-1',
        channelId: 'channel-$index',
      ))!,
  ];
}
