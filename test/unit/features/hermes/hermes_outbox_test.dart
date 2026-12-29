// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/background/hermes_background_send.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DateTime now;
  late Duration elapsed;
  late int nextClientId;
  late HermesAccountAuthority accountAuthority;
  late DriftHermesMessengerRepository repository;
  late int acceptedSends;

  setUp(() {
    db = createTestDatabase();
    now = DateTime.utc(2026, 9, 6, 12);
    elapsed = Duration.zero;
    nextClientId = 0;
    acceptedSends = 0;
    accountAuthority = HermesAccountAuthority();
    repository = DriftHermesMessengerRepository(
      db,
      accountAuthority: accountAuthority,
      onLocalSendAccepted: () => acceptedSends++,
      now: () => now,
      clientMessageIdGenerator: () => 'client-${++nextClientId}',
    )..setOutboxElapsedForTesting(() => elapsed);
  });

  tearDown(() => db.close());

  test(
    'accepted commit is fenced by a durable wake, including a live wake race',
    () async {
      final scheduled = Completer<void>();
      final wakes = HermesBackgroundSend(schedule: () => scheduled.future);
      repository = DriftHermesMessengerRepository(
        db,
        reserveOutboxWake: wakes.reserve,
      );
      final conversationId = await _makeAvailable(repository);
      final accepted = repository.queueText(
        conversationId: conversationId,
        text: 'private sentinel',
      );
      await Future<void>.delayed(Duration.zero);
      expect(wakes.admitting, isTrue);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      scheduled.complete();
      await accepted;
      expect(wakes.admitting, isFalse);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      // Only persisted rows survive; the new owner has no Timer or RAM claim.
      final restarted = DriftHermesMessengerRepository(db, now: () => now);
      await restarted.recoverInterruptedOutbox();
      final send = (await restarted.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(send.text, 'private sentinel');
      expect(
        (await restarted.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
    },
  );

  test('reservation failure cannot insert an accepted outbox row', () async {
    repository = DriftHermesMessengerRepository(
      db,
      reserveOutboxWake: () async => throw StateError('scheduler unavailable'),
    );
    final id = await _makeAvailable(repository);
    await expectLater(
      repository.queueText(conversationId: id, text: 'private sentinel'),
      throwsStateError,
    );
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(await db.select(db.messages).get(), isEmpty);
  });

  test(
    'first-message transaction retains one reservation until commit',
    () async {
      var reservations = 0;
      final wakes = HermesBackgroundSend(schedule: () async => reservations++);
      repository = DriftHermesMessengerRepository(
        db,
        reserveOutboxWake: wakes.reserve,
      );
      await _makeAvailable(repository);
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              deviceGeneration: Value('generation'),
            ),
          );
      repository.setConversationAdmission(
        'gateway-1',
        const HermesConversationGatewayAdmission(
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          rootChannelIds: ['channel-1'],
        ),
      );
      var queuedInsideOuterTransaction = false;
      final result = await repository.createConversationWithFirstMessage(
        'gateway-1',
        (id) async {
          await repository.queueText(
            conversationId: id,
            text: 'private sentinel',
          );
          queuedInsideOuterTransaction = true;
          expect(wakes.admitting, isTrue);
          expect(reservations, 1);
        },
      );
      expect(result.value, isNotNull);
      expect(queuedInsideOuterTransaction, isTrue);
      expect(wakes.admitting, isFalse);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    },
  );

  test(
    'a replacement repository replays unknown acceptance under one key',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(conversationId: conversationId, text: 'local');
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      final admitted = <String>{};
      var remoteExecutions = 0;
      void network(HermesOutboxAttemptFence attempt) {
        if (admitted.add(attempt.clientMessageId)) remoteExecutions++;
      }

      network(first);
      // Session replacement loses the reply, but the database owner stays live.
      final restarted = DriftHermesMessengerRepository(db, now: () => now);
      await restarted.recoverInterruptedOutbox();
      final replay = (await restarted.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(replay.clientMessageId, first.clientMessageId);
      expect(replay.attemptFence, greaterThan(first.attemptFence));
      network(replay);
      expect(remoteExecutions, 1);
      final outcome = HermesOutboxOutcome.accepted(
        HermesOutboxAcceptance(
          relayMessageId: replay.clientMessageId,
          eventId: 'accepted',
          sequence: 1,
        ),
      );
      expect(
        await repository.finishOutboxAttempt(
          first,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.networkUnavailable,
            retryAt: now,
          ),
        ),
        isFalse,
      );
      // An authenticated acceptance belongs to the UUID even if its original
      // attempt died. Replayed acceptance receipts are deliberately idempotent.
      expect(await repository.finishOutboxAttempt(first, outcome), isTrue);
      expect(await restarted.finishOutboxAttempt(replay, outcome), isTrue);
      expect(await restarted.finishOutboxAttempt(replay, outcome), isTrue);
      expect(
        (await restarted.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
    },
  );

  test(
    'background failure preserves the retry deadline and original UUID',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(conversationId: conversationId, text: 'local');
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      final retryAt = now.add(const Duration(seconds: 30));
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: retryAt,
        ),
      );
      final restarted = DriftHermesMessengerRepository(db, now: () => now);
      await restarted.recoverInterruptedOutbox();
      expect(
        (await restarted.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      elapsed += retryAt.difference(now);
      now = retryAt;
      final replay = (await restarted.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(replay.clientMessageId, first.clientMessageId);
    },
  );

  test(
    'acceptance counts each local send once; cancelled and rejected do not',
    () async {
      final conversationId = await _makeAvailable(repository);
      for (var i = 0; i < 2; i++) {
        await repository.queueText(
          conversationId: conversationId,
          text: 'local',
        );
        final fence = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        final outcome = HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: fence.clientMessageId,
            eventId: 'accepted-$i',
            sequence: i + 1,
          ),
        );
        await repository.finishOutboxAttempt(fence, outcome);
        await repository.finishOutboxAttempt(fence, outcome);
        await Future<void>.delayed(Duration.zero);
        expect(acceptedSends, i + 1);
      }
      final cancelled = await repository.queueText(
        conversationId: conversationId,
        text: 'cancel',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.cancelMessage(cancelled.localMessageId);
      await repository.finishOutboxAttempt(
        fence,
        HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: fence.clientMessageId,
            eventId: 'late',
            sequence: 3,
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(acceptedSends, 2);
    },
  );

  test('rejected local send records no acceptance', () async {
    final conversationId = await _makeAvailable(repository);
    await repository.queueText(
      conversationId: conversationId,
      text: 'rejected',
    );
    final fence = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      fence,
      const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(acceptedSends, 0);
  });

  test(
    'a local acceptance still counts after its socket echo settles first',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(conversationId: conversationId, text: 'local');
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.markOutboxItemAccepted(
        gatewayId: fence.gatewayId,
        channelId: fence.channelId,
        clientMessageId: fence.clientMessageId,
        relayMessageId: fence.clientMessageId,
        eventId: 'echo-first',
        sequence: 1,
      );
      expect(acceptedSends, 0);
      final accepted = HermesOutboxOutcome.accepted(
        HermesOutboxAcceptance(
          relayMessageId: fence.clientMessageId,
          eventId: 'echo-first',
          sequence: 1,
        ),
      );
      await repository.finishOutboxAttempt(fence, accepted);
      await repository.finishOutboxAttempt(fence, accepted);
      await Future<void>.delayed(Duration.zero);
      expect(acceptedSends, 1);
    },
  );

  test(
    'imported inbound messages and other-device outbound history count nothing',
    () async {
      await _makeAvailable(repository);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          for (final (sequence, direction) in [
            (1, HermesMessageDirection.inbound),
            (2, HermesMessageDirection.outbound),
          ])
            HermesRemoteEvent(
              kind: HermesRemoteEventKind.message,
              channelId: 'channel-1',
              eventId: 'remote-$sequence',
              relayMessageId: 'remote-message-$sequence',
              sequence: sequence,
              direction: direction,
              text: 'synthetic history',
              createdAt: now,
            ),
        ],
      );
      await Future<void>.delayed(Duration.zero);
      expect(acceptedSends, 0);
    },
  );

  test('another device echo settles history without counting a send', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'local',
    );
    await repository.markOutboxItemAccepted(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
      clientMessageId: queued.clientMessageId,
      relayMessageId: queued.clientMessageId,
      eventId: 'echo',
      sequence: 1,
    );
    await Future<void>.delayed(Duration.zero);
    expect(acceptedSends, 0);
  });

  test(
    'unknown saved binding queues offline without starting its window',
    () async {
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Helper',
      );

      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'wait safely offline',
      );

      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(queued.clientMessageId, 'client-1');
      expect(item.state, HermesOutboxState.queued);
      expect(item.attemptFence, 0);
      expect(item.firstAttemptAt, isNull);
      expect(item.lastAttemptAt, isNull);
    },
  );

  test(
    'claim stores the attempt before HTTP and keeps channel order',
    () async {
      final conversationId = await _makeAvailable(repository);
      final first = await repository.queueText(
        conversationId: conversationId,
        text: 'first',
      );
      final second = await repository.queueText(
        conversationId: conversationId,
        text: 'second',
      );

      final batch = await repository.claimEligibleOutboxAttempts('gateway-1');

      expect(batch.attempts, hasLength(1));
      expect(batch.attempts.single.localMessageId, first.localMessageId);
      final rows = await (db.select(
        db.hermesOutboxItems,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      expect(rows.first.state, HermesOutboxState.attempting);
      expect(rows.first.attemptFence, 1);
      expect(rows.first.retryCount, 1);
      expect(rows.first.firstAttemptAt?.toUtc(), now);
      expect(rows.first.lastAttemptAt?.toUtc(), now);
      expect(rows.last.state, HermesOutboxState.queued);
      // A live claim owns only its row: a later pass takes the next row in
      // order, and the first row keeps its one claim and fence.
      expect(
        (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((attempt) => attempt.localMessageId),
        [second.localMessageId],
      );
      expect(
        await (db.select(
          db.hermesOutboxItems,
        )..where((table) => table.id.equals(rows.first.id))).getSingle(),
        rows.first,
      );
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
    },
  );

  test(
    'releasing an unsent claim requeues it without a retry penalty',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'claimed but never sent',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;

      expect(await repository.releaseUnsentOutboxAttempt(first), isTrue);
      var item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.queued);
      expect(item.retryCount, 0);
      expect(item.attemptFence, 2);
      expect(item.firstAttemptAt, isNull);
      expect(item.lastAttemptAt, isNull);
      expect(item.reasonCode, isNull);
      // The abandoned claim can neither release nor finish the row again.
      expect(await repository.releaseUnsentOutboxAttempt(first), isFalse);
      expect(
        await repository.finishOutboxAttempt(
          first,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.timedOut,
            retryAt: now.add(const Duration(seconds: 1)),
          ),
        ),
        isFalse,
      );

      // A real attempt that failed keeps its accounting through a release.
      final second = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(second.clientMessageId, first.clientMessageId);
      expect(second.retryCount, 1);
      await repository.finishOutboxAttempt(
        second,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now,
        ),
      );
      elapsed += const Duration(minutes: 1);
      now = now.add(const Duration(minutes: 1));
      final third = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(await repository.releaseUnsentOutboxAttempt(third), isTrue);
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.queued);
      expect(item.retryCount, 1);
      expect(item.firstAttemptAt?.toUtc(), DateTime.utc(2026, 9, 6, 12));

      await repository.cancelMessage(queued.localMessageId);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).reasonCode,
        HermesOutboxReasonCode.userStoppedRetrying,
      );
    },
  );

  test('unsent release preserves the stale recovery cycle', () async {
    final conversationId = await _makeAvailable(repository);
    await repository.queueText(conversationId: conversationId, text: 'stock');
    final first = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(first.startsRetryCycle, isTrue);
    await repository.finishOutboxAttempt(
      first,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.remoteRejected,
        retryAt: now,
      ),
    );
    final second = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(second.startsRetryCycle, isFalse);
    await repository.releaseUnsentOutboxAttempt(second);
    final third = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(third.startsRetryCycle, isFalse);
    expect(third.previousReasonCode, HermesOutboxReasonCode.remoteRejected);
  });

  test('terminal account observed during a claim changes no attempt', () async {
    final conversationId = await _makeAvailable(repository);
    await repository.queueText(
      conversationId: conversationId,
      text: 'must remain queued',
    );
    final before = await db.select(db.hermesOutboxItems).getSingle();
    final transactionEntered = Completer<void>();
    final releaseTransaction = Completer<void>();
    final blocker = db.transaction(() async {
      transactionEntered.complete();
      await releaseTransaction.future;
    });
    await transactionEntered.future;

    final claim = repository.claimEligibleOutboxAttempts('gateway-1');
    accountAuthority.observeTerminalAccount();
    releaseTransaction.complete();
    await blocker;

    expect((await claim).attempts, isEmpty);
    final after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.id, before.id);
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(after.retryCount, before.retryCount);
  });

  test('terminal account observed during Retry changes no row', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'failed once',
    );
    final fence = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      fence,
      const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      ),
    );
    final before = await db.select(db.hermesOutboxItems).getSingle();
    final transactionEntered = Completer<void>();
    final releaseTransaction = Completer<void>();
    final blocker = db.transaction(() async {
      transactionEntered.complete();
      await releaseTransaction.future;
    });
    await transactionEntered.future;

    final retry = repository.retryMessage(queued.localMessageId);
    accountAuthority.observeTerminalAccount();
    releaseTransaction.complete();
    await blocker;

    await _expectHermesFailure(
      retry,
      HermesMessengerFailure.channelUnavailable,
    );
    final after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.id, before.id);
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(after.reasonCode, before.reasonCode);
  });

  test('terminal account observed during Send again adds no row', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'uncertain old work',
    );
    final fence = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      fence,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.timedOut,
        retryAt: now.add(const Duration(days: 28)),
      ),
    );
    elapsed += const Duration(days: 28);
    now = now.add(const Duration(days: 28));
    await repository.claimEligibleOutboxAttempts('gateway-1');
    final before = await db.select(db.hermesOutboxItems).getSingle();
    final messageCount = (await db.select(db.messages).get()).length;
    final bindingCount =
        (await db.select(db.hermesMessageBindings).get()).length;
    final transactionEntered = Completer<void>();
    final releaseTransaction = Completer<void>();
    final blocker = db.transaction(() async {
      transactionEntered.complete();
      await releaseTransaction.future;
    });
    await transactionEntered.future;

    final sendAgain = repository.sendMessageAgainAsNew(queued.localMessageId);
    accountAuthority.observeTerminalAccount();
    releaseTransaction.complete();
    await blocker;

    await _expectHermesFailure(
      sendAgain,
      HermesMessengerFailure.channelUnavailable,
    );
    final after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.id, before.id);
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(await db.select(db.messages).get(), hasLength(messageCount));
    expect(
      await db.select(db.hermesMessageBindings).get(),
      hasLength(bindingCount),
    );
  });

  test(
    'cancel invalidates stale failure but a real receipt still wins',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'may be accepted',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;

      await repository.cancelMessage(queued.localMessageId);
      expect(
        await repository.finishOutboxAttempt(
          fence,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.timedOut,
            retryAt: now.add(const Duration(seconds: 1)),
          ),
        ),
        isFalse,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.cancelled,
      );

      expect(
        await repository.finishOutboxAttempt(
          fence,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'client-1',
              eventId: 'event-1',
              sequence: 1,
            ),
          ),
        ),
        isTrue,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
    },
  );

  test(
    'terminal account keeps Cancel and an exact late receipt usable',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'already admitted before terminal',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      accountAuthority.observeTerminalAccount();

      await repository.cancelMessage(queued.localMessageId);
      expect(
        await repository.finishOutboxAttempt(
          fence,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'client-1',
              eventId: 'terminal-late-event',
              sequence: 1,
            ),
          ),
        ),
        isTrue,
      );

      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
    },
  );

  test(
    'account deletion persists even after its attempt was canceled',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'keep canceled history while retiring the gateway',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.cancelMessage(queued.localMessageId);

      expect(
        await repository.finishOutboxAttempt(
          fence,
          const HermesOutboxOutcome.accountUnavailable(
            HermesOutboxReasonCode.accountDeleting,
          ),
        ),
        isTrue,
      );

      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.cancelled);
      expect(item.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
    },
  );

  test('a never-attempted message stays safe even when it is old', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'old but never attempted',
    );
    elapsed += const Duration(days: 90);
    now = now.add(const Duration(days: 90));

    final attempt = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;

    expect(attempt.localMessageId, queued.localMessageId);
    expect(attempt.firstAttemptAt, now);
  });

  test(
    'persisted timestamps use wall time when elapsed time diverges',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queuedAt = now;
      await repository.queueText(conversationId: conversationId, text: 'wall');

      elapsed += const Duration(hours: 2, microseconds: 37);
      now = now.add(const Duration(seconds: 3));
      final firstAt = now;
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      var item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.createdAt.toUtc(), queuedAt);
      expect(first.firstAttemptAt.toUtc(), firstAt);
      expect(item.firstAttemptAt?.toUtc(), firstAt);
      expect(item.lastAttemptAt?.toUtc(), firstAt);
      expect(item.updatedAt.toUtc(), now);

      elapsed += const Duration(days: 1, microseconds: 53);
      now = now.add(const Duration(seconds: 4));
      final retryAt = now.add(const Duration(minutes: 1));
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: retryAt,
        ),
      );
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.firstAttemptAt?.toUtc(), firstAt);
      expect(item.lastAttemptAt?.toUtc(), firstAt);
      expect(item.nextAttemptAt?.toUtc(), retryAt);
      expect(item.updatedAt.toUtc(), now);

      elapsed += const Duration(minutes: 1);
      now = now.subtract(const Duration(seconds: 2));
      final retry = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(retry.clientMessageId, first.clientMessageId);
      expect(item.firstAttemptAt?.toUtc(), firstAt);
      expect(item.lastAttemptAt?.toUtc(), now);
      expect(item.updatedAt.toUtc(), now);

      elapsed += const Duration(seconds: 5, microseconds: 71);
      now = now.add(const Duration(seconds: 1));
      await repository.recoverInterruptedOutbox();
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.nextAttemptAt?.toUtc(), now);
      expect(item.updatedAt.toUtc(), now);
      expect(item.reasonCode, HermesOutboxReasonCode.interruptedAttempt);
    },
  );

  test(
    'restored deadlines stay exact until an elapsed witness starts',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(
        conversationId: conversationId,
        text: 'restart',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      final retryAt = now.add(const Duration(seconds: 2));
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: retryAt,
        ),
      );
      await repository.settleIconAssignments();
      final reopened = await _copyOutboxDatabase(db);
      await db.close();
      db = reopened;
      repository = DriftHermesMessengerRepository(db, now: () => now)
        ..setOutboxElapsedForTesting(() {
          elapsed += const Duration(microseconds: 37);
          return elapsed;
        });

      final waiting = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(waiting.attempts, isEmpty);
      expect(waiting.nextWakeAt?.toUtc(), retryAt);
      now = retryAt;
      final retry = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(retry.clientMessageId, first.clientMessageId);
      expect(retry.firstAttemptAt.toUtc(), first.firstAttemptAt);
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.lastAttemptAt?.toUtc(), now);
      expect(item.updatedAt.toUtc(), now);
    },
  );

  for (final jump in [
    const Duration(seconds: -2),
    const Duration(minutes: 10),
    const Duration(days: 40),
  ]) {
    test(
      'wall jump $jump preserves a live rejected send and its UUID',
      () async {
        final conversationId = await _makeAvailable(repository);
        final queued = await repository.queueText(
          conversationId: conversationId,
          text: 'clock correction during dispatch',
        );
        final first = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        now = now.add(jump);
        await repository.finishOutboxAttempt(
          first,
          const HermesOutboxOutcome.permanent(
            HermesOutboxReasonCode.remoteRejected,
          ),
        );
        final delivery =
            (await repository.watchConversationDelivery(conversationId).first)
                .messages[queued.localMessageId]!;
        expect(delivery.status, HermesMessageDeliveryStatus.notSent);
        expect(delivery.canRetry, isTrue);
        await repository.retryMessage(queued.localMessageId);
        final retry = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        expect(retry.clientMessageId, first.clientMessageId);
      },
    );

    test('wall jump $jump cannot bypass a live backoff', () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(
        conversationId: conversationId,
        text: 'backoff',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now.add(const Duration(minutes: 5)),
        ),
      );
      now = now.add(jump);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.backoff,
      );
      elapsed += const Duration(minutes: 5);
      final retry = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(retry.clientMessageId, first.clientMessageId);
    });
  }

  test(
    'a forward jump while settling cannot shorten an existing delay',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(
        conversationId: conversationId,
        text: 'settlement',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      final retryAt = now.add(const Duration(minutes: 5));
      now = now.add(const Duration(minutes: 10));
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: retryAt,
        ),
      );
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      elapsed += const Duration(minutes: 5);
      expect(
        (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single.clientMessageId,
        first.clientMessageId,
      );
    },
  );

  for (final state in [
    HermesOutboxState.attempting,
    HermesOutboxState.backoff,
    HermesOutboxState.failed,
    HermesOutboxState.queued,
  ]) {
    for (final age in [
      Duration.zero,
      const Duration(seconds: -1),
      const Duration(days: 1),
      const Duration(days: 28) - const Duration(seconds: 1),
      const Duration(days: 28),
      const Duration(days: 40),
    ]) {
      test('restart preserves master retry rules for $state at $age', () async {
        final conversationId = await _makeAvailable(repository);
        final queued = await repository.queueText(
          conversationId: conversationId,
          text: 'persisted send',
        );
        final first = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        final retryAt = now.add(const Duration(hours: 1));
        if (state == HermesOutboxState.backoff) {
          await repository.finishOutboxAttempt(
            first,
            HermesOutboxOutcome.temporary(
              reasonCode: HermesOutboxReasonCode.networkUnavailable,
              retryAt: retryAt,
            ),
          );
        } else if (state != HermesOutboxState.attempting) {
          await repository.finishOutboxAttempt(
            first,
            const HermesOutboxOutcome.permanent(
              HermesOutboxReasonCode.remoteRejected,
            ),
          );
          if (state == HermesOutboxState.queued) {
            await repository.retryMessage(queued.localMessageId);
          }
        }
        await repository.settleIconAssignments();
        final reopened = await _copyOutboxDatabase(db);
        await db.close();
        db = reopened;
        now = now.add(age);
        elapsed = Duration.zero;
        repository = DriftHermesMessengerRepository(db, now: () => now)
          ..setOutboxElapsedForTesting(() => elapsed);
        await repository.recoverInterruptedOutbox();
        final delivery =
            (await repository.watchConversationDelivery(conversationId).first)
                .messages[queued.localMessageId]!;
        if (age >= const Duration(days: 28) &&
            state == HermesOutboxState.failed) {
          // A failed row stopped before the window ended; it stays not sent
          // and never holds the queue. Its Retry stays so the person can
          // choose to review it.
          expect(delivery.status, HermesMessageDeliveryStatus.notSent);
          expect(delivery.canRetry, isTrue);
          final item = await db.select(db.hermesOutboxItems).getSingle();
          expect(item.state, HermesOutboxState.failed);
          expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);
          return;
        }
        if (age >= const Duration(days: 28)) {
          expect(delivery.status, HermesMessageDeliveryStatus.needsReview);
          expect(delivery.canRetry, isFalse);
          expect(
            (await repository.claimEligibleOutboxAttempts(
              'gateway-1',
            )).attempts,
            isEmpty,
          );
          final item = await db.select(db.hermesOutboxItems).getSingle();
          expect(item.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
          return;
        }
        if (state == HermesOutboxState.failed) {
          expect(delivery.canRetry, isTrue);
          await repository.retryMessage(queued.localMessageId);
        }
        if (state == HermesOutboxState.backoff && now.isBefore(retryAt)) {
          final waiting = await repository.claimEligibleOutboxAttempts(
            'gateway-1',
          );
          expect(waiting.attempts, isEmpty);
          expect(waiting.nextWakeAt?.toUtc(), retryAt);
          elapsed += retryAt.difference(now);
          now = retryAt;
        }
        final retry = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        expect(retry.clientMessageId, first.clientMessageId);
        expect(retry.firstAttemptAt.toUtc(), first.firstAttemptAt);
        expect(retry.retryCount, first.retryCount + 1);
        expect(retry.attemptFence, greaterThan(first.attemptFence));
        expect(
          await repository.finishOutboxAttempt(
            first,
            HermesOutboxOutcome.temporary(
              reasonCode: HermesOutboxReasonCode.networkUnavailable,
              retryAt: now,
            ),
          ),
          isFalse,
        );
      });
    }
  }

  for (final futureField in ['first', 'last']) {
    test(
      'restart rollback isolates the row with future $futureField',
      () async {
        await repository.applyTopologySnapshot(
          HermesTopologySnapshot(
            localDeviceId: 'device-1',
            gateways: [
              HermesTopologyGateway(
                gatewayId: 'gateway-1',
                channels: [
                  for (var index = 1; index <= 3; index++)
                    HermesTopologyChannel(
                      channelId: 'channel-$index',
                      displayName: 'Helper',
                      archived: false,
                    ),
                ],
              ),
            ],
          ),
        );
        Future<int> conversation(int index) async =>
            (await repository.findConversationId(
              gatewayId: 'gateway-1',
              channelId: 'channel-$index',
            ))!;
        final healthy = await repository.queueText(
          conversationId: await conversation(1),
          text: 'older attempted send',
        );
        final healthyAttempt = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        now = now.add(const Duration(hours: 2));
        elapsed += const Duration(hours: 2);
        final uncertain = await repository.queueText(
          conversationId: await conversation(2),
          text: 'recent attempted send',
        );
        final uncertainAttempt = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.single;
        if (futureField == 'last') {
          await (db.update(
            db.hermesOutboxItems,
          )..where((row) => row.id.equals(uncertainAttempt.outboxId))).write(
            HermesOutboxItemsCompanion(
              firstAttemptAt: Value(healthyAttempt.firstAttemptAt),
            ),
          );
        }
        final fresh = await repository.queueText(
          conversationId: await conversation(3),
          text: 'never attempted send',
        );
        await repository.settleIconAssignments();
        final reopened = await _copyOutboxDatabase(db);
        await db.close();
        db = reopened;
        now = now.subtract(const Duration(hours: 1));
        final events = <String>[];
        repository = DriftHermesMessengerRepository(
          db,
          now: () => now,
          historyDiagnostics: (event, {required fields}) {
            events.add('${event.id} $fields');
          },
        )..setOutboxElapsedForTesting(() => Duration.zero);
        await repository.recoverInterruptedOutbox();
        final attempts = (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts;
        expect(attempts.map((a) => a.localMessageId).toSet(), {
          healthy.localMessageId,
          fresh.localMessageId,
        });
        final item =
            await (db.select(db.hermesOutboxItems)
                  ..where((row) => row.id.equals(uncertainAttempt.outboxId)))
                .getSingle();
        expect(item.state, HermesOutboxState.needsReview);
        expect(item.reasonCode, HermesOutboxReasonCode.clockInconsistent);
        final delivery =
            (await repository
                    .watchConversationDelivery(await conversation(2))
                    .first)
                .messages[uncertain.localMessageId]!;
        expect(delivery.canRetry, isFalse);
        expect(events.join(), contains('sync.hermes_outbox.degraded'));
        expect(events.join(), contains('clock_skew'));
        // Receipt lookup must retain quarantined identities without claiming
        // another send or reviving the stale pre-restart attempt fence.
        final request = await repository.e2eTextRequestId(
          uncertainAttempt.clientMessageId,
        );
        final retained = await repository.loadE2eTextOutboxReply(
          'gateway-1',
          request,
        );
        expect(retained, isNotNull);
        expect(retained!.attempting, isFalse);
        expect(retained.attempt.attemptFence, item.attemptFence);
        expect(
          retained.attempt.clientMessageId,
          uncertainAttempt.clientMessageId,
        );
        expect(
          (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
          isEmpty,
        );
        await repository.finishOutboxAttempt(
          retained.attempt,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'accepted',
              eventId: 'late',
              sequence: 1,
            ),
          ),
        );
        expect(
          await (db.select(
            db.hermesOutboxItems,
          )..where((row) => row.id.equals(uncertainAttempt.outboxId))).get(),
          isEmpty,
        );
        // Repeated acceptance is idempotent; the receipt binds the original
        // user row rather than creating another message or retry identity.
        await repository.finishOutboxAttempt(
          retained.attempt,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'accepted',
              eventId: 'late',
              sequence: 1,
            ),
          ),
        );
        final binding =
            await (db.select(db.hermesMessageBindings)..where(
                  (row) => row.localMessageId.equals(uncertain.localMessageId),
                ))
                .getSingle();
        expect(binding.relayMessageId, 'accepted');
        expect(binding.eventId, 'late');
        expect(binding.sequence, 1);
        expect(await db.select(db.messages).get(), hasLength(3));
        expect(
          await repository.loadE2eTextOutboxReply('gateway-1', request),
          isNull,
        );
        expect(
          (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
          isEmpty,
        );
        expect(
          (await repository
                  .watchConversationDelivery(await conversation(2))
                  .first)
              .messages[uncertain.localMessageId]!
              .status,
          HermesMessageDeliveryStatus.sent,
        );
      },
    );
  }

  for (final jump in [const Duration(days: -40), const Duration(days: 40)]) {
    test('restarted backoff uses elapsed time after wall jump $jump', () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(conversationId: conversationId, text: 'wait');
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now.add(const Duration(minutes: 5)),
        ),
      );
      await repository.settleIconAssignments();
      final reopened = await _copyOutboxDatabase(db);
      await db.close();
      db = reopened;
      repository = DriftHermesMessengerRepository(db, now: () => now)
        ..setOutboxElapsedForTesting(() => elapsed);
      await repository.recoverInterruptedOutbox();
      // No delivery subscription or claim has observed this backoff yet.
      now = now.add(jump);
      final waiting = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(waiting.attempts, isEmpty);
      expect(waiting.nextWakeAt?.toUtc(), now.add(const Duration(minutes: 5)));
      elapsed += const Duration(minutes: 5);
      final retry = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(retry.clientMessageId, first.clientMessageId);
      await repository.finishOutboxAttempt(
        retry,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now,
        ),
      );
      elapsed = const Duration(days: 28);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).reasonCode,
        HermesOutboxReasonCode.retryWindowExpired,
      );
    });
  }

  test(
    'restart contradiction cannot become retryable after a live jump',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(
        conversationId: conversationId,
        text: 'unknown',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now,
        ),
      );
      await repository.settleIconAssignments();
      final reopened = await _copyOutboxDatabase(db);
      await db.close();
      db = reopened;
      now = now.subtract(const Duration(hours: 1));
      final events = <String>[];
      repository = DriftHermesMessengerRepository(
        db,
        now: () => now,
        historyDiagnostics: (event, {required fields}) {
          events.add('${event.id} $fields');
        },
      )..setOutboxElapsedForTesting(() => elapsed);
      await repository.recoverInterruptedOutbox();
      now = now.add(const Duration(hours: 2));
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).reasonCode,
        HermesOutboxReasonCode.clockInconsistent,
      );
      expect(events.join(), contains('sync.hermes_outbox.degraded'));
      expect(events.join(), contains('clock_skew'));
    },
  );

  test('elapsed expiry cannot be extended by rolling back wall time', () async {
    final events = <String>[];
    repository.historyDiagnostics = (event, {required fields}) {
      events.add('${event.id} $fields');
    };
    final conversationId = await _makeAvailable(repository);
    await repository.queueText(
      conversationId: conversationId,
      text: 'elapsed expiry',
    );
    final first = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      first,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: now.add(const Duration(days: 29)),
      ),
    );
    elapsed += const Duration(days: 28);
    now = now.subtract(const Duration(days: 1));
    expect(
      (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
      isEmpty,
    );
    final row = await db.select(db.hermesOutboxItems).getSingle();
    expect(row.state, HermesOutboxState.needsReview);
    expect(row.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
    expect(events.join(), contains('sync.hermes_outbox.degraded'));
    expect(events.join(), contains('retry_window_expired'));
  });

  test(
    'elapsed retry boundary requires review despite a backward wall clock',
    () async {
      final conversationId = await _makeAvailable(repository);
      await repository.queueText(conversationId: conversationId, text: 'edge');
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now.add(const Duration(days: 28)),
        ),
      );
      elapsed += const Duration(days: 28);
      now = now.add(const Duration(days: 28));

      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      var item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.needsReview);
      expect(item.reasonCode, HermesOutboxReasonCode.retryWindowExpired);

      item = await db.select(db.hermesOutboxItems).getSingle();
      now = first.firstAttemptAt.subtract(const Duration(seconds: 1));
      await db
          .update(db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.queued),
              firstAttemptAt: Value(first.firstAttemptAt),
              nextAttemptAt: const Value(null),
            ),
          );
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.needsReview);
      expect(item.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
    },
  );

  test(
    'a needs-review head waits for the user while later work goes',
    () async {
      final conversationId = await _makeAvailable(repository);
      final old = await repository.queueText(
        conversationId: conversationId,
        text: 'old head',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now.add(const Duration(days: 28)),
        ),
      );
      final later = await repository.queueText(
        conversationId: conversationId,
        text: 'later',
      );
      elapsed += const Duration(days: 28);
      now = now.add(const Duration(days: 28));

      final next = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(next.localMessageId, later.localMessageId);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason: 'neither the row in review nor the claimed row goes twice',
      );
      final oldItem = (await db.select(db.hermesOutboxItems).get()).first;
      expect(oldItem.state, HermesOutboxState.needsReview);
      expect(oldItem.retryCount, fence.retryCount);
      final delivery = await repository
          .watchConversationDelivery(conversationId)
          .first;
      expect(delivery.blockedReviewMessageId, old.localMessageId);
      expect(
        delivery.messages[old.localMessageId]!.status,
        HermesMessageDeliveryStatus.needsReview,
      );
    },
  );

  test('canceling a needs-review head leaves the later send alone', () async {
    final conversationId = await _makeAvailable(repository);
    final old = await repository.queueText(
      conversationId: conversationId,
      text: 'old uncertain head',
    );
    final oldFence = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      oldFence,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.timedOut,
        retryAt: now.add(const Duration(days: 28)),
      ),
    );
    final later = await repository.queueText(
      conversationId: conversationId,
      text: 'later safe work',
    );
    elapsed += const Duration(days: 28);
    now = now.add(const Duration(days: 28));
    final next = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(next.localMessageId, later.localMessageId);
    expect(next.clientMessageId, later.clientMessageId);

    final blocked = await repository
        .watchConversationDelivery(conversationId)
        .first;
    expect(blocked.messages[old.localMessageId]!.canCancel, isTrue);

    await repository.cancelMessage(old.localMessageId);

    final rows = await db.select(db.hermesOutboxItems).get();
    expect(rows.first.state, HermesOutboxState.cancelled);
    expect(rows.first.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
    expect(rows.last.state, HermesOutboxState.attempting);
    expect(rows.last.attemptFence, next.attemptFence);
    expect(
      (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
      isEmpty,
      reason: 'the later send on the wire is not claimed twice',
    );
  });

  test('a review head with no client ID lets later work go', () async {
    final conversationId = await _makeAvailable(repository);
    final old = await repository.queueText(
      conversationId: conversationId,
      text: 'old uncertain head',
    );
    final head = await db.select(db.hermesOutboxItems).getSingle();
    await (db.update(
      db.hermesMessageBindings,
    )..where((table) => table.id.equals(head.messageBindingId))).write(
      const HermesMessageBindingsCompanion(clientMessageId: Value(null)),
    );
    await (db.update(
      db.hermesOutboxItems,
    )..where((table) => table.id.equals(head.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        reasonCode: const Value(HermesOutboxReasonCode.legacyAttemptUnknown),
        firstAttemptAt: Value(now),
      ),
    );
    elapsed += const Duration(days: 28);
    now = now.add(const Duration(days: 28));
    final later = await repository.queueText(
      conversationId: conversationId,
      text: 'later safe work',
    );

    // Opening delivery runs the conversation sweep before the first projection.
    final blocked = await repository
        .watchConversationDelivery(conversationId)
        .first;
    expect(blocked.blockedReviewOutboxId, head.id);
    expect(blocked.blockedReviewMessageId, old.localMessageId);
    expect(blocked.messages[old.localMessageId]!.canCancel, isTrue);
    final next = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(next.localMessageId, later.localMessageId);
    expect(next.clientMessageId, later.clientMessageId);

    await repository.cancelMessage(old.localMessageId);

    final settled = await (db.select(
      db.hermesOutboxItems,
    )..where((table) => table.id.equals(head.id))).getSingle();
    expect(settled.state, HermesOutboxState.cancelled);
    expect(settled.reasonCode, HermesOutboxReasonCode.userCancelled);
    final delivery = await repository
        .watchConversationDelivery(conversationId)
        .first;
    expect(delivery.needsReviewCount, 0);
    expect(delivery.blockedReviewMessageId, isNull);
    expect(
      (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
      isEmpty,
      reason: 'the cancelled head never goes and the later send is not resent',
    );
  });

  test('stale cancel cannot mutate deleted or foreign message state', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'stale cancellation target',
    );
    final before = await db.select(db.hermesOutboxItems).getSingle();
    final invalidAction = throwsA(
      isA<HermesMessengerException>().having(
        (error) => error.reason,
        'reason',
        HermesMessengerFailure.invalidOutboxAction,
      ),
    );

    await (db.update(db.messages)
          ..where((table) => table.id.equals(queued.localMessageId)))
        .write(const MessagesCompanion(isDeleted: Value(true)));
    await expectLater(
      repository.cancelMessage(queued.localMessageId),
      invalidAction,
    );

    var after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(
      (await db.select(db.messages).getSingle()).status,
      MessageStatus.sending,
    );

    final foreignConversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Foreign local chat'));
    await (db.update(
      db.messages,
    )..where((table) => table.id.equals(queued.localMessageId))).write(
      MessagesCompanion(
        conversationId: Value(foreignConversationId),
        isDeleted: const Value(false),
      ),
    );
    await expectLater(
      repository.cancelMessage(queued.localMessageId),
      invalidAction,
    );

    after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(after.reasonCode, before.reasonCode);
  });

  test(
    'backoff lets later same-channel work go and wakes at the safe boundary',
    () async {
      final conversationId = await _makeAvailable(repository);
      final first = await repository.queueText(
        conversationId: conversationId,
        text: 'first stays at the head',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now.add(const Duration(days: 30)),
        ),
      );
      final second = await repository.queueText(
        conversationId: conversationId,
        text: 'second goes meanwhile',
      );

      final waiting = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(waiting.attempts.single.localMessageId, second.localMessageId);
      expect(
        waiting.nextWakeAt?.toUtc(),
        fence.firstAttemptAt.add(const Duration(days: 28)).toUtc(),
      );
      expect(
        await repository.finishOutboxAttempt(
          waiting.attempts.single,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'relay-second',
              eventId: 'event-second',
              sequence: 1,
            ),
          ),
        ),
        isTrue,
      );
      final idle = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(idle.attempts, isEmpty);
      expect(idle.nextWakeAt?.toUtc(), waiting.nextWakeAt?.toUtc());
      elapsed = const Duration(days: 28);
      now = fence.firstAttemptAt.add(const Duration(days: 28));
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
      final delivery = await repository
          .watchConversationDelivery(conversationId)
          .first;
      expect(delivery.blockedReviewMessageId, first.localMessageId);
    },
  );

  test(
    'an aged permanent failure stays not sent and Retry opens review instead of an unsafe resend',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'old rejected work',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      elapsed = const Duration(days: 28);
      now = fence.firstAttemptAt.add(const Duration(days: 28));

      final delivery = await repository
          .watchConversationDelivery(conversationId)
          .first;

      // The sweep leaves a failed row alone; it never holds the queue.
      expect(
        delivery.messages[queued.localMessageId]!.status,
        HermesMessageDeliveryStatus.notSent,
      );
      expect(delivery.blockedReviewMessageId, isNull);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.failed,
      );

      // A late Retry must not resend the stale message; it asks for review.
      await repository.retryMessage(queued.localMessageId);
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.needsReview);
      expect(item.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
    },
  );

  Future<HermesQueuedText> expiredFailedRow(
    int conversationId, {
    HermesOutboxReasonCode reason = HermesOutboxReasonCode.remoteRejected,
  }) async {
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'old rejected work',
    );
    final fence = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      fence,
      HermesOutboxOutcome.permanent(reason),
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.failed,
    );
    elapsed = const Duration(days: 28);
    now = fence.firstAttemptAt.add(const Duration(days: 28));
    return queued;
  }

  test('an expired failed row offers Retry and no Cancel', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await expiredFailedRow(conversationId);

    final delivery =
        (await repository.watchConversationDelivery(conversationId).first)
            .messages[queued.localMessageId]!;
    expect(delivery.status, HermesMessageDeliveryStatus.notSent);
    expect(delivery.canRetry, isTrue);
    expect(delivery.canCancel, isFalse);
  });

  test('an expired failed reply-target row still offers no Retry', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await expiredFailedRow(
      conversationId,
      reason: HermesOutboxReasonCode.replyTargetUnavailable,
    );

    final delivery =
        (await repository.watchConversationDelivery(conversationId).first)
            .messages[queued.localMessageId]!;
    expect(delivery.status, HermesMessageDeliveryStatus.notSent);
    expect(delivery.canRetry, isFalse);
    expect(delivery.canCancel, isFalse);
  });

  test(
    'Retry on an expired failed row sends nothing, then Send again sends one new message and stops the old row',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await expiredFailedRow(conversationId);
      final old = await db.select(db.hermesOutboxItems).getSingle();

      await repository.retryMessage(queued.localMessageId);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason: 'Retry on an expired row only opens a review',
      );
      final review = await repository
          .watchConversationDelivery(conversationId)
          .first;
      expect(
        review.messages[queued.localMessageId]!.status,
        HermesMessageDeliveryStatus.needsReview,
      );
      expect(review.blockedReviewMessageId, queued.localMessageId);

      final fresh = await repository.sendMessageAgainAsNew(
        queued.localMessageId,
      );
      expect(fresh.localMessageId, isNot(queued.localMessageId));
      expect(
        (await repository.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((claimed) => claimed.localMessageId),
        [fresh.localMessageId],
        reason: 'only the new message goes out',
      );
      final stopped = await (db.select(
        db.hermesOutboxItems,
      )..where((row) => row.id.equals(old.id))).getSingle();
      expect(stopped.state, HermesOutboxState.cancelled);
      expect(stopped.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(2));
    },
  );

  test(
    'a failed row with a clock that cannot be trusted shows Retry, and Retry opens a review without sending',
    () async {
      final conversationId = await _makeAvailable(repository);
      // The row fails INSIDE the retry window: no time passes, so only the
      // clock check can send Retry to a review.
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'in-window rejected work',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      // The stored attempt time no longer matches the claim's record
      // (_HermesOutboxClock.remaining: witness.last != _seconds(last)).
      await db
          .update(db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              lastAttemptAt: Value(now.add(const Duration(hours: 1))),
            ),
          );
      final before = await db.select(db.hermesOutboxItems).getSingle();
      expect(before.state, HermesOutboxState.failed);
      expect(before.reasonCode, HermesOutboxReasonCode.remoteRejected);

      final shown =
          (await repository.watchConversationDelivery(conversationId).first)
              .messages[queued.localMessageId]!;
      expect(shown.status, HermesMessageDeliveryStatus.notSent);
      expect(shown.canRetry, isTrue);
      expect(shown.canCancel, isFalse);
      final beforeMessage = await db.select(db.messages).getSingle();
      final beforeAccepted = acceptedSends;

      await repository.retryMessage(queued.localMessageId);

      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.id, before.id);
      expect(item.state, HermesOutboxState.needsReview);
      expect(item.reasonCode, HermesOutboxReasonCode.clockInconsistent);
      expect(item.nextAttemptAt, isNull);
      final review = await repository
          .watchConversationDelivery(conversationId)
          .first;
      expect(
        review.messages[queued.localMessageId]!.status,
        HermesMessageDeliveryStatus.needsReview,
      );
      expect(review.messages[queued.localMessageId]!.canRetry, isFalse);
      expect(review.blockedReviewMessageId, queued.localMessageId);
      expect(
        (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason: 'Retry on an untrusted clock only opens a review',
      );
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(
        (await db.select(db.messages).getSingle()).status,
        beforeMessage.status,
      );
      expect(acceptedSends, beforeAccepted);
    },
  );

  test(
    'send again makes new ids and an old receipt does not change it',
    () async {
      final conversationId = await _makeAvailable(repository);
      final old = await repository.queueText(
        conversationId: conversationId,
        text: 'run once, maybe',
      );
      final oldFence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        oldFence,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now.add(const Duration(days: 28)),
        ),
      );
      elapsed += const Duration(days: 28);
      now = now.add(const Duration(days: 28));
      await repository.claimEligibleOutboxAttempts('gateway-1');

      final fresh = await repository.sendMessageAgainAsNew(old.localMessageId);
      expect(fresh.localMessageId, isNot(old.localMessageId));
      expect(fresh.clientMessageId, 'client-2');
      expect(
        await repository.finishOutboxAttempt(
          oldFence,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'client-1',
              eventId: 'old-event',
              sequence: 1,
            ),
          ),
        ),
        isTrue,
      );

      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      final newBinding =
          await (db.select(db.hermesMessageBindings)..where(
                (table) => table.localMessageId.equals(fresh.localMessageId),
              ))
              .getSingle();
      expect(outbox.messageBindingId, newBinding.id);
      expect(outbox.state, HermesOutboxState.queued);
      final messages = await db.select(db.messages).get();
      expect(
        messages
            .singleWhere((message) => message.id == old.localMessageId)
            .status,
        MessageStatus.sent,
      );
      expect(
        messages
            .singleWhere((message) => message.id == fresh.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  test(
    'archived send-again rejects without changing old or adding new rows',
    () async {
      final conversationId = await _makeAvailable(repository);
      final old = await repository.queueText(
        conversationId: conversationId,
        text: 'do not copy me into an archived chat',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now.add(const Duration(days: 28)),
        ),
      );
      elapsed += const Duration(days: 28);
      now = now.add(const Duration(days: 28));
      await repository.claimEligibleOutboxAttempts('gateway-1');
      final oldBefore = await db.select(db.hermesOutboxItems).getSingle();
      final messageCount = await db
          .select(db.messages)
          .get()
          .then((rows) => rows.length);
      final bindingCount = await db
          .select(db.hermesMessageBindings)
          .get()
          .then((rows) => rows.length);
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(
              availability: Value(HermesChannelAvailability.archived),
            ),
          );

      await expectLater(
        repository.sendMessageAgainAsNew(old.localMessageId),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.channelUnavailable,
          ),
        ),
      );

      final oldAfter = await db.select(db.hermesOutboxItems).getSingle();
      expect(oldAfter.id, oldBefore.id);
      expect(oldAfter.state, oldBefore.state);
      expect(oldAfter.attemptFence, oldBefore.attemptFence);
      expect(await db.select(db.messages).get(), hasLength(messageCount));
      expect(
        await db.select(db.hermesMessageBindings).get(),
        hasLength(bindingCount),
      );
    },
  );

  test('unavailable retry rejects without changing the failed row', () async {
    final conversationId = await _makeAvailable(repository);
    final old = await repository.queueText(
      conversationId: conversationId,
      text: 'do not retry against an unavailable gateway',
    );
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(localDeviceId: 'device-1', gateways: []),
    );
    final before = await db.select(db.hermesOutboxItems).getSingle();

    await expectLater(
      repository.retryMessage(old.localMessageId),
      throwsA(
        isA<HermesMessengerException>().having(
          (error) => error.reason,
          'reason',
          HermesMessengerFailure.channelUnavailable,
        ),
      ),
    );

    final after = await db.select(db.hermesOutboxItems).getSingle();
    expect(after.id, before.id);
    expect(after.state, before.state);
    expect(after.attemptFence, before.attemptFence);
    expect(after.reasonCode, before.reasonCode);
    expect(await db.select(db.messages).get(), hasLength(1));
    expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
  });

  test(
    'clock rollback before the last attempt quarantines the original',
    () async {
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'last attempt is in the observed future',
      );
      final first = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now,
        ),
      );
      await db
          .update(db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              lastAttemptAt: Value(now.add(const Duration(hours: 1))),
              nextAttemptAt: const Value(null),
            ),
          );

      final claim = await repository.claimEligibleOutboxAttempts('gateway-1');

      expect(claim.attempts, isEmpty);
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.needsReview);
      expect(item.reasonCode, HermesOutboxReasonCode.clockInconsistent);
      expect(
        item.messageBindingId,
        (await db.select(db.hermesMessageBindings).getSingle()).id,
      );
      expect(
        (await db.select(db.hermesMessageBindings).getSingle()).localMessageId,
        queued.localMessageId,
      );
    },
  );

  test('a second delivery subscriber does not reset a living send', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'still inside a live HTTP call',
    );
    await repository.claimEligibleOutboxAttempts('gateway-1');

    final first = await repository
        .watchConversationDelivery(conversationId)
        .first;
    final second = await repository
        .watchConversationDelivery(conversationId)
        .first;

    expect(
      first.messages[queued.localMessageId]!.status,
      HermesMessageDeliveryStatus.sending,
    );
    expect(
      second.messages[queued.localMessageId]!.status,
      HermesMessageDeliveryStatus.sending,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
  });

  test(
    'saved gap projection is live, gateway scoped, and keeps one outbox head',
    () async {
      final conversationId = await _makeAvailable(repository);
      final head = await repository.queueText(
        conversationId: conversationId,
        text: 'one uncertain head',
      );
      await repository.queueText(
        conversationId: conversationId,
        text: 'one later message',
      );
      final headItem = (await (db.select(
        db.hermesOutboxItems,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get()).first;
      await (db.update(
        db.hermesOutboxItems,
      )..where((table) => table.id.equals(headItem.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.needsReview),
          firstAttemptAt: Value(now),
          reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
        ),
      );
      await repository.bindChannel(
        gatewayId: 'gateway-2',
        localDeviceId: 'device-2',
        channelId: 'channel-2',
        displayName: 'Other helper',
      );
      final gatewayRows = await db.select(db.hermesGatewayAccounts).get();
      final firstGateway = gatewayRows.singleWhere(
        (row) => row.gatewayId == 'gateway-1',
      );
      final secondGateway = gatewayRows.singleWhere(
        (row) => row.gatewayId == 'gateway-2',
      );
      final deliveries = <HermesConversationDelivery>[];
      final subscription = repository
          .watchConversationDelivery(conversationId)
          .listen(deliveries.add);
      addTearDown(subscription.cancel);
      await _eventually(() => deliveries.isNotEmpty);

      void expectStableDelivery({required bool hasHistoryGap}) {
        expect(deliveries.last.hasHistoryGap, hasHistoryGap);
        expect(deliveries.last.messages, hasLength(2));
        expect(deliveries.last.blockedReviewMessageId, head.localMessageId);
      }

      expectStableDelivery(hasHistoryGap: false);
      var emissionCount = deliveries.length;
      Future<void> expectNoDeliveryEmission() async {
        // This in-memory query drains through microtasks and a coalescing
        // timer. Gap details have their own stream; the delivery's boolean
        // projection should publish only when that boolean actually changes.
        for (var turn = 0; turn < 12; turn++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(deliveries, hasLength(emissionCount));
      }

      await db
          .into(db.hermesHistoryGaps)
          .insert(
            HermesHistoryGapsCompanion.insert(
              gatewayAccountId: secondGateway.id,
              recipientId: '22222222-2222-4222-8222-222222222222',
              deviceGeneration: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
              fromExclusive: 0,
              throughCursor: 2,
            ),
          );
      await expectNoDeliveryEmission();
      expectStableDelivery(hasHistoryGap: false);

      emissionCount = deliveries.length;
      await db
          .into(db.hermesHistoryGaps)
          .insert(
            HermesHistoryGapsCompanion.insert(
              gatewayAccountId: firstGateway.id,
              recipientId: '33333333-3333-4333-8333-333333333333',
              deviceGeneration: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
              fromExclusive: 1,
              throughCursor: 3,
            ),
          );
      await _eventually(
        () =>
            deliveries.length > emissionCount && deliveries.last.hasHistoryGap,
      );
      expectStableDelivery(hasHistoryGap: true);
      expect(deliveries, hasLength(emissionCount + 1));

      emissionCount = deliveries.length;
      await db
          .into(db.hermesHistoryGaps)
          .insert(
            HermesHistoryGapsCompanion.insert(
              gatewayAccountId: firstGateway.id,
              recipientId: '44444444-4444-4444-8444-444444444444',
              deviceGeneration: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
              fromExclusive: 8,
              throughCursor: 10,
            ),
          );
      await expectNoDeliveryEmission();
      expectStableDelivery(hasHistoryGap: true);

      emissionCount = deliveries.length;
      await db.transaction(() async {
        await (db.delete(
              db.hermesHistoryGaps,
            )..where((table) => table.gatewayAccountId.equals(firstGateway.id)))
            .go();
        await db
            .into(db.hermesHistoryGaps)
            .insert(
              HermesHistoryGapsCompanion.insert(
                gatewayAccountId: firstGateway.id,
                recipientId: '33333333-3333-4333-8333-333333333333',
                deviceGeneration: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
                fromExclusive: 1,
                throughCursor: 10,
              ),
            );
      });
      await expectNoDeliveryEmission();
      expectStableDelivery(hasHistoryGap: true);

      emissionCount = deliveries.length;
      await (db.delete(
        db.hermesHistoryGaps,
      )..where((table) => table.gatewayAccountId.equals(firstGateway.id))).go();
      await _eventually(
        () =>
            deliveries.length > emissionCount && !deliveries.last.hasHistoryGap,
      );
      expectStableDelivery(hasHistoryGap: false);
      expect(deliveries, hasLength(emissionCount + 1));
    },
  );

  test('visible backoff ages at the exact boundary while offline', () async {
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'show review when the safe window ends',
    );
    final first = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      first,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: now.add(const Duration(days: 40)),
      ),
    );
    elapsed = const Duration(days: 28);
    now = first.firstAttemptAt.add(const Duration(days: 28));

    final delivery = await repository
        .watchConversationDelivery(conversationId)
        .first;

    expect(
      delivery.messages[queued.localMessageId]!.status,
      HermesMessageDeliveryStatus.needsReview,
    );
    expect(delivery.blockedReviewMessageId, queued.localMessageId);
  });

  test('quiet delivery stream ages at its scheduled safety boundary', () async {
    final fakeTime = _ManualTime(DateTime.utc(2026, 9, 6, 12));
    repository = DriftHermesMessengerRepository(
      db,
      now: () => fakeTime.now,
      timerFactory: fakeTime.createTimer,
      clientMessageIdGenerator: () => 'scheduled-client',
    )..setOutboxElapsedForTesting(() => fakeTime._elapsed);
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'quiet offline work',
    );
    final attempt = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      attempt,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: fakeTime.now.add(const Duration(days: 40)),
      ),
    );
    final deliveries = <HermesConversationDelivery>[];
    final subscription = repository
        .watchConversationDelivery(conversationId)
        .listen(deliveries.add);
    await _eventually(
      () =>
          deliveries.isNotEmpty &&
          deliveries.last.messages[queued.localMessageId]?.status ==
              HermesMessageDeliveryStatus.queued,
    );
    expect(fakeTime.activeTimerCount, 1);

    fakeTime.elapse(const Duration(days: 28) - const Duration(seconds: 1));
    await Future<void>.delayed(Duration.zero);
    expect(
      deliveries.last.messages[queued.localMessageId]!.status,
      HermesMessageDeliveryStatus.queued,
    );
    fakeTime.elapse(const Duration(seconds: 1));
    await _eventually(
      () =>
          deliveries.last.messages[queued.localMessageId]?.status ==
          HermesMessageDeliveryStatus.needsReview,
    );

    expect(deliveries.last.blockedReviewMessageId, queued.localMessageId);
    expect(deliveries.last.messages[queued.localMessageId]!.canCancel, isTrue);
    expect(fakeTime.firedTimerCount, 1);
    fakeTime.elapse(Duration.zero);
    expect(fakeTime.firedTimerCount, 1);
    await subscription.cancel();
    expect(fakeTime.activeTimerCount, 0);
  });

  test(
    'quiet elapsed deadline survives forward and backward wall jumps',
    () async {
      final fakeTime = _ManualTime(DateTime.utc(2026, 9, 6, 12));
      repository = DriftHermesMessengerRepository(
        db,
        now: () => fakeTime.now,
        timerFactory: fakeTime.createTimer,
        clientMessageIdGenerator: () => 'rollback-client',
      )..setOutboxElapsedForTesting(() => fakeTime._elapsed);
      final conversationId = await _makeAvailable(repository);
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'quiet work survives a wall clock rollback',
      );
      final attempt = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: fakeTime.now.add(const Duration(days: 40)),
        ),
      );
      fakeTime.elapse(const Duration(days: 27));
      fakeTime.adjustWall(const Duration(days: 40));
      final deliveries = <HermesConversationDelivery>[];
      final subscription = repository
          .watchConversationDelivery(conversationId)
          .listen(deliveries.add);
      await _eventually(
        () =>
            deliveries.isNotEmpty &&
            deliveries.last.messages[queued.localMessageId]?.status ==
                HermesMessageDeliveryStatus.queued,
      );
      expect(fakeTime.activeTimerCount, 1);

      fakeTime.adjustWall(const Duration(hours: -1));
      fakeTime.elapse(const Duration(days: 1));
      await _eventually(
        () =>
            deliveries.last.messages[queued.localMessageId]?.status ==
            HermesMessageDeliveryStatus.needsReview,
      );
      expect(fakeTime.firedTimerCount, 1);
      expect(fakeTime.activeTimerCount, 0);

      await subscription.cancel();
      expect(fakeTime.activeTimerCount, 0);
    },
  );

  test('delivery timer is canceled with its quiet subscription', () async {
    final fakeTime = _ManualTime(DateTime.utc(2026, 9, 6, 12));
    repository = DriftHermesMessengerRepository(
      db,
      now: () => fakeTime.now,
      timerFactory: fakeTime.createTimer,
    )..setOutboxElapsedForTesting(() => fakeTime._elapsed);
    final conversationId = await _makeAvailable(repository);
    await repository.queueText(
      conversationId: conversationId,
      text: 'cancel the watcher timer',
    );
    final attempt = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      attempt,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: fakeTime.now.add(const Duration(days: 40)),
      ),
    );
    final firstDelivery = Completer<HermesConversationDelivery>();
    final subscription = repository
        .watchConversationDelivery(conversationId)
        .listen((delivery) {
          if (!firstDelivery.isCompleted) firstDelivery.complete(delivery);
        });
    await firstDelivery.future;
    expect(fakeTime.activeTimerCount, 1);

    await subscription.cancel();
    fakeTime.elapse(const Duration(days: 28));

    expect(fakeTime.activeTimerCount, 0);
    expect(fakeTime.firedTimerCount, 0);
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.backoff,
    );
  });

  test('quiet never-attempted work does not get an aging timer', () async {
    final fakeTime = _ManualTime(DateTime.utc(2026, 9, 6, 12));
    repository = DriftHermesMessengerRepository(
      db,
      now: () => fakeTime.now,
      timerFactory: fakeTime.createTimer,
    )..setOutboxElapsedForTesting(() => fakeTime._elapsed);
    final conversationId = await _makeAvailable(repository);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'safe until the first real attempt',
    );
    final deliveries = <HermesConversationDelivery>[];
    final subscription = repository
        .watchConversationDelivery(conversationId)
        .listen(deliveries.add);
    await _eventually(() => deliveries.isNotEmpty);

    fakeTime.elapse(const Duration(days: 90));
    await Future<void>.delayed(Duration.zero);

    expect(fakeTime.activeTimerCount, 0);
    expect(fakeTime.firedTimerCount, 0);
    expect(
      deliveries.last.messages[queued.localMessageId]!.status,
      HermesMessageDeliveryStatus.queued,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.queued,
    );
    await subscription.cancel();
  });

  test(
    'topology loss stops old work and reappearance allows only new work',
    () async {
      final conversationId = await _makeAvailable(repository);
      final old = await repository.queueText(
        conversationId: conversationId,
        text: 'old work',
      );
      await repository.applyTopologySnapshot(
        const HermesTopologySnapshot(localDeviceId: 'device-1', gateways: []),
      );

      var item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.failed);
      expect(item.reasonCode, HermesOutboxReasonCode.gatewayUnavailable);
      await expectLater(
        repository.queueText(
          conversationId: conversationId,
          text: 'must not queue',
        ),
        throwsA(isA<HermesMessengerException>()),
      );

      await _makeAvailable(repository);
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.failed);
      final fresh = await repository.queueText(
        conversationId: conversationId,
        text: 'fresh work',
      );
      final attempt = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(attempt.localMessageId, fresh.localMessageId);
      expect(attempt.localMessageId, isNot(old.localMessageId));
    },
  );

  for (final listingComplete in [false, true]) {
    test('a gateway absent from a listing with complete=$listingComplete '
        '${listingComplete ? 'fails' : 'keeps'} its queued work', () async {
      HermesTopologyGateway gateway(String gatewayId) => HermesTopologyGateway(
        gatewayId: gatewayId,
        channels: const [
          HermesTopologyChannel(
            channelId: 'channel-1',
            displayName: 'Helper',
            archived: false,
          ),
        ],
      );
      await repository.applyTopologySnapshot(
        HermesTopologySnapshot(
          localDeviceId: 'device-1',
          gateways: [gateway('gateway-a'), gateway('gateway-b')],
        ),
      );
      final conversationId = (await repository.findConversationId(
        gatewayId: 'gateway-b',
        channelId: 'channel-1',
      ))!;
      await repository.queueText(
        conversationId: conversationId,
        text: 'waits for gateway b',
      );

      await repository.applyTopologySnapshot(
        HermesTopologySnapshot(
          localDeviceId: 'device-1',
          gateways: [gateway('gateway-a')],
          listingComplete: listingComplete,
        ),
      );

      final item = await db.select(db.hermesOutboxItems).getSingle();
      final accounts = {
        for (final account in await db.select(db.hermesGatewayAccounts).get())
          account.gatewayId: account.availability,
      };
      expect(accounts['gateway-a'], HermesGatewayAvailability.available);
      if (listingComplete) {
        expect(accounts['gateway-b'], HermesGatewayAvailability.unavailable);
        expect(item.state, HermesOutboxState.failed);
        expect(item.reasonCode, HermesOutboxReasonCode.gatewayUnavailable);
      } else {
        expect(accounts['gateway-b'], HermesGatewayAvailability.available);
        expect(item.state, HermesOutboxState.queued);
        expect(item.reasonCode, isNull);
      }
    });
  }

  test('topology loss fences queued siblings on only that channel', () async {
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'First helper',
                archived: false,
              ),
              HermesTopologyChannel(
                channelId: 'channel-2',
                displayName: 'Second helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    final channels = await (db.select(
      db.hermesChannelBindings,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    await repository.queueText(
      conversationId: channels[0].conversationId,
      text: 'first channel head',
    );
    await repository.queueText(
      conversationId: channels[0].conversationId,
      text: 'first channel sibling',
    );
    final other = await repository.queueText(
      conversationId: channels[1].conversationId,
      text: 'other channel stays free',
    );
    final attempts = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
      maxAttempts: 1,
    )).attempts;
    final lost = attempts.singleWhere(
      (attempt) => attempt.channelId == 'channel-1',
    );

    expect(
      await repository.finishOutboxAttempt(
        lost,
        const HermesOutboxOutcome.topologyLost(
          HermesOutboxReasonCode.channelMissing,
        ),
      ),
      isTrue,
    );

    final firstChannel = await (db.select(
      db.hermesChannelBindings,
    )..where((table) => table.id.equals(channels[0].id))).getSingle();
    expect(firstChannel.availability, HermesChannelAvailability.missing);
    final outboxRows = await (db.select(
      db.hermesOutboxItems,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    final bindings = await db.select(db.hermesMessageBindings).get();
    final firstChannelBindingIds = bindings
        .where((binding) => binding.channelBindingId == channels[0].id)
        .map((binding) => binding.id)
        .toSet();
    expect(
      outboxRows
          .where(
            (item) => firstChannelBindingIds.contains(item.messageBindingId),
          )
          .map((item) => item.state),
      everyElement(HermesOutboxState.failed),
    );
    final remaining = await repository.claimEligibleOutboxAttempts('gateway-1');
    expect(remaining.attempts.single.localMessageId, other.localMessageId);

    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'First helper',
                archived: false,
              ),
              HermesTopologyChannel(
                channelId: 'channel-2',
                displayName: 'Second helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    final fresh = await repository.queueText(
      conversationId: channels[0].conversationId,
      text: 'new work after successful topology repair',
    );
    final restored = await repository.claimEligibleOutboxAttempts('gateway-1');
    expect(restored.attempts.single.localMessageId, fresh.localMessageId);
    final oldFirstChannelRows = await db.select(db.hermesOutboxItems).get();
    expect(
      oldFirstChannelRows
          .where(
            (item) => firstChannelBindingIds.contains(item.messageBindingId),
          )
          .map((item) => item.state),
      everyElement(HermesOutboxState.failed),
    );
  });

  group('a device clock behind the relay', () {
    Future<Conversation> conversationRow(int id) => (db.select(
      db.conversations,
    )..where((table) => table.id.equals(id))).getSingle();

    Future<DateTime> receiveAhead(int sequence) async {
      // The relay stamps its own clock, ten minutes ahead of this device.
      final remoteAt = now.add(const Duration(minutes: 10));
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: sequence,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-1',
            eventId: 'event-$sequence',
            relayMessageId: 'relay-$sequence',
            sequence: sequence,
            direction: HermesMessageDirection.inbound,
            text: 'from the relay',
            createdAt: remoteAt,
          ),
        ],
      );
      return remoteAt;
    }

    test('queueText never moves updatedAt backwards', () async {
      final conversationId = await _makeAvailable(repository);
      final remoteAt = await receiveAhead(1);

      await repository.queueText(
        conversationId: conversationId,
        text: 'sent on a slow clock',
      );

      final conversation = await conversationRow(conversationId);
      expect(conversation.updatedAt.toUtc(), remoteAt);
      expect(conversation.pendingSync, isFalse);

      // The UI reads through the updatedAt it observed; that read must cover
      // the relay message rather than stop ten minutes short of it.
      await repository.markConversationRead(
        conversationId,
        readThrough: conversation.updatedAt,
      );
      final read = await conversationRow(conversationId);
      expect(read.lastReadAt?.toUtc(), remoteAt);
      expect(read.updatedAt.isAfter(read.lastReadAt!), isFalse);
    });

    test('queueText on a correct clock still advances updatedAt', () async {
      final conversationId = await _makeAvailable(repository);
      await receiveAhead(1);
      elapsed += const Duration(minutes: 30);
      now = now.add(const Duration(minutes: 30));

      await repository.queueText(conversationId: conversationId, text: 'later');

      expect((await conversationRow(conversationId)).updatedAt.toUtc(), now);
    });

    test('sendMessageAgainAsNew never moves updatedAt backwards', () async {
      final conversationId = await _makeAvailable(repository);
      final old = await repository.queueText(
        conversationId: conversationId,
        text: 'retry me',
      );
      final fence = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        fence,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now.add(const Duration(days: 28)),
        ),
      );
      elapsed += const Duration(days: 28);
      now = now.add(const Duration(days: 28));
      await repository.claimEligibleOutboxAttempts('gateway-1');
      final remoteAt = await receiveAhead(1);

      await repository.sendMessageAgainAsNew(old.localMessageId);

      expect(
        (await conversationRow(conversationId)).updatedAt.toUtc(),
        remoteAt,
      );
    });
  });
}

Future<AppDatabase> _copyOutboxDatabase(AppDatabase source) async {
  final target = createTestDatabase();
  for (final row in await source.select(source.hermesGatewayAccounts).get()) {
    await target
        .into(target.hermesGatewayAccounts)
        .insert(row.toCompanion(true));
  }
  for (final row in await source.select(source.conversations).get()) {
    await target.into(target.conversations).insert(row.toCompanion(true));
  }
  for (final row in await source.select(source.hermesChannelBindings).get()) {
    await target
        .into(target.hermesChannelBindings)
        .insert(row.toCompanion(true));
  }
  for (final row in await source.select(source.messages).get()) {
    await target.into(target.messages).insert(row.toCompanion(true));
  }
  for (final row in await source.select(source.hermesMessageBindings).get()) {
    await target
        .into(target.hermesMessageBindings)
        .insert(row.toCompanion(true));
  }
  for (final row in await source.select(source.hermesOutboxItems).get()) {
    await target.into(target.hermesOutboxItems).insert(row.toCompanion(true));
  }
  return target;
}

Future<int> _makeAvailable(DriftHermesMessengerRepository repository) async {
  await repository.applyTopologySnapshot(
    const HermesTopologySnapshot(
      localDeviceId: 'device-1',
      gateways: [
        HermesTopologyGateway(
          gatewayId: 'gateway-1',
          channels: [
            HermesTopologyChannel(
              channelId: 'channel-1',
              displayName: 'Helper',
              archived: false,
            ),
          ],
        ),
      ],
    ),
  );
  return (await repository.findConversationId(
    gatewayId: 'gateway-1',
    channelId: 'channel-1',
  ))!;
}

Future<void> _expectHermesFailure<T>(
  Future<T> future,
  HermesMessengerFailure reason,
) {
  return expectLater(
    future,
    throwsA(
      isA<HermesMessengerException>().having(
        (error) => error.reason,
        'reason',
        reason,
      ),
    ),
  );
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}

final class _ManualTime {
  _ManualTime(this.now);

  DateTime now;
  Duration _elapsed = Duration.zero;
  final List<_ManualTimer> _timers = [];
  int firedTimerCount = 0;

  int get activeTimerCount => _timers.where((timer) => timer.isActive).length;

  Timer createTimer(Duration delay, void Function() callback) {
    late final _ManualTimer timer;
    timer = _ManualTimer(
      dueAt: _elapsed + delay,
      callback: () {
        firedTimerCount++;
        callback();
      },
    );
    _timers.add(timer);
    return timer;
  }

  void adjustWall(Duration difference) {
    now = now.add(difference);
  }

  void elapse(Duration duration) {
    final target = _elapsed + duration;
    while (true) {
      final due = _timers
          .where(
            (timer) => timer.isActive && timer.dueAt.compareTo(target) <= 0,
          )
          .fold<_ManualTimer?>(
            null,
            (earliest, timer) =>
                earliest == null || timer.dueAt.compareTo(earliest.dueAt) < 0
                ? timer
                : earliest,
          );
      if (due == null) break;
      now = now.add(due.dueAt - _elapsed);
      _elapsed = due.dueAt;
      due.fire();
    }
    now = now.add(target - _elapsed);
    _elapsed = target;
  }
}

final class _ManualTimer implements Timer {
  _ManualTimer({required this.dueAt, required this.callback});

  final Duration dueAt;
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  void fire() {
    if (!_active) return;
    _active = false;
    _tick = 1;
    callback();
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }
}
