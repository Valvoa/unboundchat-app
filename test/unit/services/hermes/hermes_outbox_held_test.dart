// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        Value,
        Variable,
        driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart'
    show HermesMediaAssetVersion;
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_transfer_admission.dart';
import 'package:unboundchat/services/hermes/relay_session/src/gateway_session.dart';
import 'package:unboundchat/services/hermes/relay_session/src/hermes_outbox_pump.dart';
import 'package:unboundchat/services/hermes/relay_session/src/relay_session_context.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../helpers/hermes_send_fixture.dart';

void main() {
  late _Fixture f;
  setUp(() async {
    final debugPrint = driftRuntimeOptions.debugPrint;
    driftRuntimeOptions.debugPrint = (_) {};
    addTearDown(() => driftRuntimeOptions.debugPrint = debugPrint);
    f = _Fixture();
    await f.prepare();
  });
  tearDown(() async {
    try {
      expect(f.diagnosticFields.join(), isNot(contains('PRIVATE_SENTINEL')));
      expect(f.insideTransaction, isEmpty);
    } finally {
      await f.dispose();
    }
  });

  test(
    'cancelling the shown review clears a second, deleted review row',
    () async {
      final first = await f.db.select(f.db.hermesMessageBindings).getSingle();
      final deleted = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      await f.review();
      await (f.db.update(f.db.messages)
            ..where((row) => row.id.equals(deleted.localMessageId)))
          .write(const MessagesCompanion(isDeleted: Value(true)));
      await f.repo.cancelMessage(first.localMessageId);
      final delivery = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(delivery.blockedReviewMessageId, isNull);
      expect(
        delivery.needsReviewCount,
        0,
        reason: 'the second row was deleted',
      );
    },
  );

  test(
    'cancelling a form-answer reply in review clears the banner and frees a queued voice note',
    () async {
      // The fixture's first text row stands in for earlier, settled sends.
      final earlier = await f.db.select(f.db.hermesMessageBindings).getSingle();
      await f.repo.cancelMessage(earlier.localMessageId);
      // The agent's form message: the reply target a form submit points at.
      await f.repo.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-1',
            eventId: 'form-event',
            relayMessageId: 'form-relay',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'PRIVATE_SENTINEL',
            createdAt: f.now,
          ),
        ],
      );
      final form = (await f.db.select(f.db.hermesMessageBindings).get())
          .singleWhere((row) => row.relayMessageId == 'form-relay');
      // composeUiFormReply -> onSendButton -> _sendButton -> queueReply.
      final answer = await f.repo.queueReply(
        conversationId: f.conversationId,
        targetLocalMessageId: form.localMessageId,
        text: 'PRIVATE_SENTINEL',
      );
      final attempt = (await f.repo.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(attempt.localMessageId, answer.localMessageId);
      expect(attempt.replyToRelayMessageId, 'form-relay');
      await f.repo.finishOutboxAttempt(
        attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.interruptedAttempt,
          retryAt: f.now.add(const Duration(seconds: 1)),
        ),
      );
      // Retries stop: the attempted reply moves to review.
      await (f.db.update(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(attempt.outboxId))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.needsReview),
          reasonCode: Value(HermesOutboxReasonCode.retryWindowExpired),
        ),
      );
      const voiceAsset = HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      );
      await f.db
          .into(f.db.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: voiceAsset.assetId,
              generation: voiceAsset.generation,
              direction: HermesMessageDirection.outbound,
              kind: HermesMediaKind.voice,
              mimeType: 'audio/mp4',
              displayName: 'voice.m4a',
              plaintextSize: const Value(3),
              plaintextSha256: Value('01' * 32),
              localName: '${voiceAsset.assetId}.uhm',
              localCiphertextSize: const Value(163),
              localCiphertextSha256: Value('ab' * 32),
              envelopeVersion: const Value(1),
              keyVersion: const Value(1),
              state: HermesMediaAssetState.ready,
              createdAt: f.now,
              updatedAt: f.now,
            ),
          );
      final voice = await f.repo.queueMedia(
        conversationId: f.conversationId,
        asset: voiceAsset,
        caption: '',
      );
      final voiceRow = (await f.db.select(f.db.hermesOutboxItems).get()).last;

      final blocked = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(
        blocked.messages[answer.localMessageId]?.status,
        HermesMessageDeliveryStatus.needsReview,
      );
      expect(
        blocked.messages[voice.localMessageId]?.status,
        HermesMessageDeliveryStatus.queued,
      );
      expect(blocked.blockedReviewMessageId, answer.localMessageId);
      expect(blocked.blockedReviewOutboxId, attempt.outboxId);
      expect(blocked.claimHeadOutboxId, attempt.outboxId);
      expect(blocked.needsReviewCount, 1);
      expect(
        (await f.repo.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((claimed) => claimed.localMessageId),
        [voice.localMessageId],
        reason: 'the voice note does not wait behind the reply in review',
      );

      await f.repo.cancelMessage(answer.localMessageId);

      final cleared = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(cleared.blockedReviewMessageId, isNull);
      expect(cleared.blockedReviewOutboxId, isNull);
      expect(cleared.needsReviewCount, 0);
      expect(cleared.claimHeadOutboxId, voiceRow.id);
      expect(
        cleared.messages[answer.localMessageId]?.status,
        HermesMessageDeliveryStatus.stoppedRetrying,
      );
      expect(
        (await f.repo.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason: 'the voice note on the wire is not claimed twice',
      );
      expect(
        await f.db.select(f.db.messages).get(),
        hasLength(4),
        reason: 'no message is lost',
      );
    },
  );

  test(
    'an expired failed form answer stays not sent and never blocks later sends',
    () async {
      final answer = await f.failedFormAnswer();
      // The chat stays open across the whole retry window.
      final open = StreamIterator(
        f.repo.watchConversationDelivery(f.conversationId),
      );
      addTearDown(open.cancel);
      expect(await open.moveNext(), isTrue);
      expect(
        f.safetyTimers,
        isEmpty,
        reason: 'a failed row has no window boundary to wake for',
      );

      f.elapsed += const Duration(days: 28);
      f.now = f.now.add(const Duration(days: 28));
      // Opening the chat again runs the conversation sweep.
      final reopened = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      final row = await (f.db.select(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(answer.outboxId))).getSingle();
      expect(row.state, HermesOutboxState.failed);
      expect(row.reasonCode, HermesOutboxReasonCode.remoteRejected);
      expect(
        reopened.messages[answer.localMessageId]?.status,
        HermesMessageDeliveryStatus.notSent,
      );
      expect(reopened.blockedReviewMessageId, isNull);
      expect(reopened.blockedReviewOutboxId, isNull);
      expect(reopened.needsReviewCount, 0);

      final follower = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      expect(
        (await f.repo.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((claimed) => claimed.localMessageId),
        [follower.localMessageId],
        reason: 'the old failed answer does not hold the queue',
      );
    },
  );

  for (final afterEnd in [false, true]) {
    test(
      'with the chat open across the window end, a failed row keeps a valid Retry (tap ${afterEnd ? 'after' : 'before'} the end)',
      () async {
        final answer = await f.failedFormAnswer();
        final open = StreamIterator(
          f.repo.watchConversationDelivery(f.conversationId),
        );
        addTearDown(open.cancel);
        expect(await open.moveNext(), isTrue);
        // The person sees this Retry and may tap it at any later time.
        expect(open.current.messages[answer.localMessageId]?.canRetry, isTrue);
        expect(
          f.safetyTimers,
          isEmpty,
          reason: 'Retry on a failed row stays valid, so nothing must wake',
        );

        final age = afterEnd
            ? const Duration(days: 28)
            : const Duration(days: 27);
        f.elapsed += age;
        f.now = f.now.add(age);
        final later = await f.repo
            .watchConversationDelivery(f.conversationId)
            .first;
        expect(later.messages[answer.localMessageId]?.canRetry, isTrue);
        await f.repo.retryMessage(answer.localMessageId);

        final row = await (f.db.select(
          f.db.hermesOutboxItems,
        )..where((row) => row.id.equals(answer.outboxId))).getSingle();
        if (afterEnd) {
          expect(row.state, HermesOutboxState.needsReview);
          expect(row.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
          expect(
            (await f.repo.claimEligibleOutboxAttempts('gateway-1')).attempts,
            isEmpty,
            reason: 'an expired Retry only opens a review',
          );
        } else {
          expect(row.state, HermesOutboxState.queued);
          expect(
            (await f.repo.claimEligibleOutboxAttempts(
              'gateway-1',
            )).attempts.map((claimed) => claimed.localMessageId),
            [answer.localMessageId],
          );
        }
      },
    );
  }

  // The app shows Retry on an expired failed row; the tap goes through this path.
  test(
    'the Retry shown on an expired failed answer opens a review that one Cancel clears',
    () async {
      final answer = await f.failedFormAnswer();
      f.elapsed += const Duration(days: 28);
      f.now = f.now.add(const Duration(days: 28));
      final follower = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      final before = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(before.messages[answer.localMessageId]?.canRetry, isTrue);

      // The person's own tap is the only way into review.
      await f.repo.retryMessage(answer.localMessageId);
      final review = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(review.blockedReviewMessageId, answer.localMessageId);
      expect(review.needsReviewCount, 1);
      expect(
        (await f.repo.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((claimed) => claimed.localMessageId),
        [follower.localMessageId],
        reason: 'the review the person opened does not hold later work',
      );

      await f.repo.cancelMessage(answer.localMessageId);
      final cleared = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(cleared.blockedReviewMessageId, isNull);
      expect(cleared.needsReviewCount, 0);
      expect(
        cleared.messages[answer.localMessageId]?.status,
        HermesMessageDeliveryStatus.stoppedRetrying,
      );
      expect(
        (await f.repo.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason: 'neither the cancelled answer nor the claimed follower resends',
      );
    },
  );

  for (final state in [HermesOutboxState.queued, HermesOutboxState.backoff]) {
    test(
      'the window sweep still moves an expired ${state.name} row to review',
      () async {
        final events = <String>[];
        f.diagnostic = (event, fields) => events.add('$event $fields');
        await (f.db.update(f.db.hermesOutboxItems)
              ..where((row) => row.id.equals(f.outboxId)))
            .write(HermesOutboxItemsCompanion(state: Value(state)));
        final head = await f.db.select(f.db.hermesMessageBindings).getSingle();
        f.elapsed += const Duration(days: 28);
        f.now = f.now.add(const Duration(days: 28));

        final delivery = await f.repo
            .watchConversationDelivery(f.conversationId)
            .first;
        final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
        expect(row.state, HermesOutboxState.needsReview);
        expect(row.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
        expect(delivery.blockedReviewMessageId, head.localMessageId);
        await f.settleDiagnostics();
        expect(
          events.join(),
          allOf(
            contains('sync.hermes_outbox.degraded'),
            contains('needs_review'),
          ),
        );
        final later = await f.repo.queueText(
          conversationId: f.conversationId,
          text: 'PRIVATE_SENTINEL',
        );
        expect(
          (await f.repo.claimEligibleOutboxAttempts(
            'gateway-1',
          )).attempts.map((claimed) => claimed.localMessageId),
          [later.localMessageId],
          reason: 'the expired unsent row waits for review on its own',
        );
        final expired = await (f.db.select(
          f.db.hermesOutboxItems,
        )..where((row) => row.id.equals(f.outboxId))).getSingle();
        expect(expired.state, HermesOutboxState.needsReview);
        expect(expired.attemptFence, row.attemptFence);
      },
    );
  }

  test(
    'live review banner clears on soft delete before an outbox sweep',
    () async {
      await f.review();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      final changes = StreamIterator(
        f.repo.watchConversationDelivery(f.conversationId),
      );
      addTearDown(changes.cancel);
      expect(await changes.moveNext(), isTrue);
      expect(changes.current.blockedReviewMessageId, binding.localMessageId);
      final updated = changes.moveNext();
      await (f.db.update(f.db.messages)
            ..where((row) => row.id.equals(binding.localMessageId)))
          .write(const MessagesCompanion(isDeleted: Value(true)));

      expect(await updated.timeout(const Duration(seconds: 2)), isTrue);
      expect(changes.current.blockedReviewMessageId, isNull);
      expect(changes.current.blockedReviewOutboxId, isNull);
      expect(changes.current.needsReviewCount, 0);
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.needsReview, reason: 'no sweep ran');
    },
  );

  test('claim settles a deleted head and claims its queued follower', () async {
    final first = await f.db.select(f.db.hermesOutboxItems).getSingle();
    await f.hold('message_deleted');
    final follower = await f.repo.queueText(
      conversationId: f.conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    final batch = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(batch.attempts.map((attempt) => attempt.localMessageId), [
      follower.localMessageId,
    ]);
    final settled = await (f.db.select(
      f.db.hermesOutboxItems,
    )..where((row) => row.id.equals(first.id))).getSingle();
    expect(settled.state, HermesOutboxState.cancelled);
    expect(settled.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
    expect(settled.attemptFence, first.attemptFence + 1);
    expect(settled.nextAttemptAt, isNull);
  });

  for (final gate in [
    'message_route',
    'message_role',
    'binding_author',
    'binding_direction',
    'conversation_kind',
  ]) {
    test('settlement candidate: $gate', () async {
      final events = <String>[];
      AppLogger.instance.installSessionSink(events.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.review();
      await f.hold(gate);
      await f.repo.claimEligibleOutboxAttempts('gateway-1');
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.cancelled);
      final stored = await f.db
          .customSelect('SELECT reason_code FROM hermes_outbox_items')
          .getSingle();
      expect(row.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
      expect(stored.read<String>('reason_code'), 'userStoppedRetrying');
      final warning = events.singleWhere(
        (line) => line.contains('event=sync.hermes_outbox_settlement.degraded'),
      );
      expect(warning, contains('WARNING'));
      expect(warning, contains('gate=$gate'));
      expect(warning, contains('outboxId=lt100'));
      expect(warning, contains('fromState=needs_review'));
      expect(warning, contains('settledCount=1'));
      expect(warning, contains('messageDeleted=false'));
      expect(warning, isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  test(
    'invalid bindings reuse stored reasons before and after an attempt',
    () async {
      await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      await f.hold('binding_direction');
      await f.repo.claimEligibleOutboxAttempts('gateway-1');

      final stored = await f.db
          .customSelect(
            'SELECT state, reason_code FROM hermes_outbox_items ORDER BY id',
          )
          .get();
      expect(stored.map((row) => row.read<String>('state')), [
        'cancelled',
        'cancelled',
      ]);
      expect(stored.map((row) => row.read<String>('reason_code')), [
        'userStoppedRetrying',
        'userCancelled',
      ]);
    },
  );

  test('pre-existing stored reason names decode on cancelled rows', () async {
    const oldNames = [
      'legacyAttemptUnknown',
      'retryWindowExpired',
      'clockInconsistent',
      'interruptedAttempt',
      'timedOut',
      'networkUnavailable',
      'malformedSuccess',
      'quota',
      'mailboxFull',
      'remoteRejected',
      'channelArchived',
      'channelMissing',
      'replyTargetUnavailable',
      'gatewayUnavailable',
      'accountDeleting',
      'restoredDeliveryUnknown',
      'userCancelled',
      'userStoppedRetrying',
    ];
    expect(
      HermesOutboxReasonCode.values.map((reason) => reason.name),
      oldNames,
    );
    for (final name in oldNames) {
      await f.db.customStatement(
        "UPDATE hermes_outbox_items SET state='cancelled', reason_code=?",
        [name],
      );
      final row = await f.db.select(f.db.hermesOutboxItems).getSingle();
      expect(row.reasonCode?.name, name);
      final stored = await f.db
          .customSelect(
            'SELECT reason_code FROM hermes_outbox_items WHERE id=?',
            variables: [Variable(f.outboxId)],
          )
          .getSingle();
      expect(stored.read<String>('reason_code'), name);
    }
  });

  test(
    'declining a restored review without an attempt stops retries',
    () async {
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      await f.db
          .update(f.db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(null),
              lastAttemptAt: Value(null),
              reasonCode: Value(HermesOutboxReasonCode.restoredDeliveryUnknown),
            ),
          );
      await f.repo.cancelMessage(binding.localMessageId);
      final delivery = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(
        delivery.messages[binding.localMessageId]?.status,
        HermesMessageDeliveryStatus.stoppedRetrying,
      );
      expect(delivery.needsReviewCount, 0);
    },
  );

  test('a deleted unattempted message keeps its stored message data', () async {
    final deleted = await f.repo.queueText(
      conversationId: f.conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    final messages = f.db.messages;
    final target = f.db.select(messages)
      ..where((row) => row.id.equals(deleted.localMessageId));
    await (f.db.update(messages)
          ..where((row) => row.id.equals(deleted.localMessageId)))
        .write(const MessagesCompanion(isDeleted: Value(true)));
    final before = await target.getSingle();
    await f.repo.watchConversationDelivery(f.conversationId).first;
    final settled = (await f.db.select(f.db.hermesOutboxItems).get()).last;
    expect(settled.state, HermesOutboxState.cancelled);
    expect(settled.reasonCode, HermesOutboxReasonCode.userCancelled);
    expect(settled.attemptFence, 1);
    expect(await target.getSingle(), before);
  });

  test('an authenticated edit repairs the missing client ID', () async {
    await f.hold('client_message_id_missing');
    await f.db
        .update(f.db.hermesMessageBindings)
        .write(
          const HermesMessageBindingsCompanion(
            relayMessageId: Value('relay-1'),
          ),
        );
    await f.repo.watchConversationDelivery(f.conversationId).first;
    final held = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(held.attempts, isEmpty);
    expect(
      (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.backoff,
    );
    await f.repo.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.edit,
          channelId: 'channel-1',
          eventId: 'event-1',
          relayMessageId: 'relay-1',
          sequence: 1,
          direction: HermesMessageDirection.outbound,
          clientMessageId: 'client-repaired-by-edit',
          text: 'PRIVATE_SENTINEL',
          createdAt: f.now,
        ),
      ],
    );
    final repaired = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(repaired.attempts.single.clientMessageId, 'client-repaired-by-edit');
  });

  test('a failed settlement reaches the delivery stream as an error', () async {
    await f.review();
    await f.hold('message_deleted');
    await f.db.customStatement(
      "CREATE TRIGGER reject_settlement BEFORE UPDATE ON hermes_outbox_items "
      "BEGIN SELECT RAISE(ABORT, 'blocked test write'); END",
    );
    await expectLater(
      f.repo.watchConversationDelivery(f.conversationId),
      emitsInOrder([emitsError(isA<Exception>()), emitsDone]),
    );
    expect(
      (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );
  });

  for (final reviewHead in [false, true]) {
    test(
      'projection and claim agree with a ${reviewHead ? 'review' : 'queued'} head',
      () async {
        final first = await f.db.select(f.db.hermesOutboxItems).getSingle();
        final second = await f.repo.queueText(
          conversationId: f.conversationId,
          text: 'PRIVATE_SENTINEL',
        );
        await f.review();
        if (!reviewHead) {
          await (f.db.update(
            f.db.hermesOutboxItems,
          )..where((row) => row.id.equals(first.id))).write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.queued),
            ),
          );
        }
        final delivery = await f.repo
            .watchConversationDelivery(f.conversationId)
            .first;
        final secondRow = (await f.db.select(f.db.hermesOutboxItems).get())
            .singleWhere((row) => row.id != first.id);
        expect(delivery.claimHeadOutboxId, first.id);
        // A review row behind a queued head still drives the review banner.
        expect(
          delivery.blockedReviewOutboxId,
          reviewHead ? first.id : secondRow.id,
        );
        expect(delivery.needsReviewCount, reviewHead ? 2 : 1);
        final batch = await f.repo.claimEligibleOutboxAttempts('gateway-1');
        if (reviewHead) {
          expect(batch.attempts, isEmpty);
          final binding = await (f.db.select(
            f.db.hermesMessageBindings,
          )..where((row) => row.id.equals(first.messageBindingId))).getSingle();
          await f.repo.cancelMessage(binding.localMessageId);
          final next = await f.repo
              .watchConversationDelivery(f.conversationId)
              .first;
          expect(next.needsReviewCount, 1);
          expect(next.blockedReviewMessageId, second.localMessageId);
          expect(next.blockedReviewOutboxId, next.claimHeadOutboxId);
        } else {
          expect(batch.attempts.single.outboxId, delivery.claimHeadOutboxId);
        }
      },
    );
  }

  test('admission and acceptance preserve their SQL statement counts', () async {
    final statements = <String>[];
    final oldPrint = driftRuntimeOptions.debugPrint;
    driftRuntimeOptions.debugPrint = (line) {
      if (line.startsWith('Drift: Sent ')) {
        statements.add(line.split(' with args ').first.substring(12));
      }
    };
    addTearDown(() => driftRuntimeOptions.debugPrint = oldPrint);
    final diagnosticStatements = <List<String>>[];
    final captured = <String>[];
    f.diagnostic = (event, fields) {
      if (event == 'sync.hermes_outbox_review_exit.observed') {
        diagnosticStatements.add(List.of(statements));
      }
      captured.add(fields.toString());
    };

    final attempt = (await f.repo.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    final claim = List.of(statements);
    await f.db
        .update(f.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
          ),
        );
    statements.clear();
    expect(
      await f.repo.finishOutboxAttempt(
        attempt,
        const HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: 'relay-1',
            eventId: 'event-1',
            sequence: 1,
          ),
        ),
      ),
      isTrue,
    );
    final settlement = List.of(statements);
    int countStatements(Iterable<String> sql) => sql
        .where((sql) => RegExp(r'^(SELECT|UPDATE|INSERT|DELETE)').hasMatch(sql))
        .length;
    Iterable<String> inTransaction(List<String> log) =>
        log.skipWhile((sql) => !sql.startsWith('BEGIN'));
    final claimStatements = countStatements(inTransaction(claim));
    final settlementStatements = countStatements(inTransaction(settlement));
    debugPrintSynchronously(
      'claim=$claimStatements settlement=$settlementStatements inside transaction',
    );
    debugPrintSynchronously(
      'claim=${countStatements(claim)} settlement=${countStatements(settlement)} total',
    );
    expect(claimStatements, 5);
    expect(settlementStatements, 5);
    expect(countStatements(claim), 5);
    expect(countStatements(settlement), 6);
    expect(diagnosticStatements.single.last, startsWith('COMMIT'));
    expect(captured.join(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test('a repeated active-channel pass emits one follower decision', () async {
    await f.hold('head_blocked');
    for (var pass = 0; pass < 2; pass++) {
      await f.repo.observeOutboxHolds(
        pumpGate: (_, _) => HermesOutboxHoldGate.channelActive,
      );
      await f.repo.claimEligibleOutboxAttempts(
        'gateway-1',
        excludedChannelIds: {'channel-1'},
      );
    }
    expect(f.held.map((fields) => fields['gate']), ['channel_active']);
    expect(f.held.toString(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test('row gates in one channel each report their own hold', () async {
    final head = await (f.db.select(
      f.db.hermesOutboxItems,
    )..where((t) => t.id.equals(f.outboxId))).getSingle();
    await f.hold('media_cancellation');
    // A second due retry in the same channel, held by its own missing id.
    final later = await f.repo.queueText(
      conversationId: f.conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    final binding = await (f.db.select(
      f.db.hermesMessageBindings,
    )..where((t) => t.localMessageId.equals(later.localMessageId))).getSingle();
    final follower = await (f.db.select(
      f.db.hermesOutboxItems,
    )..where((t) => t.messageBindingId.equals(binding.id))).getSingle();
    await (f.db.update(
      f.db.hermesOutboxItems,
    )..where((t) => t.id.equals(follower.id))).write(
      head
          .toCompanion(false)
          .copyWith(
            id: Value(follower.id),
            messageBindingId: Value(binding.id),
          ),
    );
    await (f.db.update(
      f.db.hermesMessageBindings,
    )..where((t) => t.id.equals(binding.id))).write(
      const HermesMessageBindingsCompanion(clientMessageId: Value(null)),
    );
    final before = await f.db.select(f.db.hermesOutboxItems).get();
    await f.pumpHold('ready');
    for (var pass = 0; pass < 2; pass++) {
      await f.tick();
    }
    expect(f.held, [
      {'gate': 'media_cancellation', 'outboxId': 'lt100'},
      {'gate': 'client_message_id_missing', 'outboxId': 'lt100'},
    ]);
    expect(await f.db.select(f.db.hermesOutboxItems).get(), before);
  });

  test(
    'a spare slot goes to the earlier due follower of a live send',
    () async {
      final second = await f.secondChannel();
      final headId = f.outboxId;
      await f.hold('head_blocked');
      await (f.db.update(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(headId))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.queued),
        ),
      );
      f.slots = 2;
      f.now = f.now.subtract(const Duration(seconds: 1));
      f.transportRelease = Completer<void>();
      await f.pumpHold('ready');
      await f.pump!.startWatch();
      await f.tick();
      expect(f.held, isEmpty);
      f.now = f.now.add(const Duration(seconds: 1));

      final followerId = f.outboxId;
      final followerFence = (await (f.db.select(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(followerId))).getSingle()).attemptFence;
      await f.repo.queueText(conversationId: second, text: 'PRIVATE_SENTINEL');
      await f.tick();
      final rows = await f.db.select(f.db.hermesOutboxItems).get();
      // The live head owns only its own row: the earlier due follower in its
      // channel wins the one spare slot over the later channel's text.
      expect(
        rows
            .where((row) => row.state == HermesOutboxState.attempting)
            .map((row) => row.id),
        unorderedEquals([headId, followerId]),
      );
      expect(
        rows.singleWhere((row) => row.id == followerId).attemptFence,
        followerFence + 1,
      );
      expect(
        rows.where((row) => row.state == HermesOutboxState.queued),
        hasLength(1),
      );
      await f.tick();
      expect(f.held, isEmpty);
    },
  );

  test('a due follower of a live send reports capacity once', () async {
    final second = await f.secondChannel();
    final headId = f.outboxId;
    await f.hold('head_blocked');
    await (f.db.update(
      f.db.hermesOutboxItems,
    )..where((row) => row.id.equals(headId))).write(
      const HermesOutboxItemsCompanion(state: Value(HermesOutboxState.queued)),
    );
    final followerId = f.outboxId;
    f.slots = 1;
    f.transportRelease = Completer<void>();
    await f.pumpHold('ready');
    await f.pump!.startWatch();
    await f.tick();
    // A fresh queued text in another chat has no hold diagnostic.
    await f.repo.queueText(conversationId: second, text: 'PRIVATE_SENTINEL');
    final before = await f.db.select(f.db.hermesOutboxItems).get();
    await f.tick();
    await f.tick();
    final rows = await f.db.select(f.db.hermesOutboxItems).get();
    expect(rows, before);
    expect(
      rows.where((row) => row.state == HermesOutboxState.attempting).single.id,
      headId,
    );
    final fresh = rows.singleWhere((row) => row.id > followerId);
    expect(fresh.state, HermesOutboxState.queued);
    expect(fresh.attemptFence, 0);
    // Only the actually due follower is held, once, by capacity.
    expect(f.held.map((fields) => fields['gate']), ['capacity']);
  });

  test('a pending diagnostic read cannot move the serial claim back', () async {
    f.transportRelease = Completer<void>();
    await f.pumpHold('serial_busy');
    await f.pump!.startWatch();
    f.holdRead.enabled = true;
    final pass = f.pump!.requestOutboxPass();
    final later = f.state.serial.run(
      () async => (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
    );
    f.serialRelease!.complete();
    f.serialRelease = null;
    try {
      expect(await later, HermesOutboxState.attempting);
      await f.holdRead.started.future.timeout(const Duration(seconds: 2));
      expect(f.holdRead.release.isCompleted, isFalse);
      await pass.timeout(const Duration(seconds: 2));
    } finally {
      f.holdRead.release.complete();
      await pass;
    }
  });

  test('a due retry reports a serial hold before its claim can run', () async {
    f.transportRelease = Completer<void>();
    await f.pumpHold('serial_busy');
    await f.pump!.startWatch();
    final hold = Completer<void>();
    f.diagnostic = (event, _) {
      if (event == 'sync.hermes_outbox_held.observed' && !hold.isCompleted) {
        hold.complete();
      }
    };
    final pass = f.pump!.requestOutboxPass();
    try {
      await hold.future.timeout(const Duration(seconds: 2));
      expect(f.state.mediaSendWaiters, isNotEmpty);
      expect(f.held.map((fields) => fields['gate']), ['serial_busy']);
      expect(
        (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.backoff,
      );
    } finally {
      f.serialRelease!.complete();
      f.serialRelease = null;
      await pass;
    }
  });

  test('an account write limit set while a claim waits stops it', () async {
    final second = await f.secondChannel();
    await f.repo.queueText(conversationId: second, text: 'PRIVATE_SENTINEL');
    f.transportRelease = Completer<void>();
    await f.pumpHold('serial_busy');
    await f.pump!.startWatch();
    final before = await f.db.select(f.db.hermesOutboxItems).get();
    final pass = f.pump!.requestOutboxPass();
    for (var i = 0; i < 100 && f.state.mediaSendWaiters.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(f.state.mediaSendWaiters, isNotEmpty);
    // Runs right after the queued claim on the same serial.
    final afterClaim = f.state.serial.run(
      () => f.db.select(f.db.hermesOutboxItems).get(),
    );
    // The pass already passed its start gate; only the claim check remains.
    f.accountAuthority.observeHostedWriteLimit(const Duration(seconds: 120));
    f.serialRelease!.complete();
    f.serialRelease = null;
    expect(await afterClaim, before);
    await pass;
    final fresh = before.singleWhere((row) => row.id != f.outboxId);
    expect(fresh.state, HermesOutboxState.queued);
    expect(fresh.attemptFence, 0);
    expect(fresh.retryCount, 0);

    f.elapsed += const Duration(seconds: 119);
    f.now = f.now.add(const Duration(seconds: 119));
    await f.tick();
    expect(await f.db.select(f.db.hermesOutboxItems).get(), before);

    f.elapsed += const Duration(seconds: 1);
    f.now = f.now.add(const Duration(seconds: 1));
    await f.tick();
    final claimed = await (f.db.select(
      f.db.hermesOutboxItems,
    )..where((row) => row.id.equals(fresh.id))).getSingle();
    expect(claimed.state, HermesOutboxState.attempting);
    expect(claimed.attemptFence, 1);
    expect(claimed.retryCount, 1);
  });

  test('retired encrypted hold work leaves no timer or hold event', () async {
    var isCurrent = true;
    final timers = <Duration>[];
    final observation = runZoned(
      () => f.repo.observeEncryptedDeviceChangeHold('gateway-1'),
      zoneValues: {#hermesEncryptedOutboxHoldIsCurrent: () => isCurrent},
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          timers.add(delay);
          return parent.createTimer(zone, delay, callback);
        },
      ),
    );
    isCurrent = false;
    await observation;
    await f.settleDiagnostics();
    expect(timers, isEmpty);
    expect(f.held, isEmpty);
  });

  test(
    'a newly claimed head leaves one hold decision for its follower',
    () async {
      final headId = f.outboxId;
      await f.hold('head_blocked');
      await (f.db.update(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(headId))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.queued),
        ),
      );
      final batch = await f.repo.claimEligibleOutboxAttempts('gateway-1');
      expect(batch.attempts, hasLength(1));
      await f.repo.observeOutboxHolds(
        pumpGate: (_, _) => HermesOutboxHoldGate.channelActive,
      );
      expect(f.held.map((fields) => fields['gate']), ['channel_active']);
      expect(f.held.toString(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  test(
    'a later unknown channel rolls back acceptance without a review exit',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.review();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      HermesRemoteEvent echo(String channelId, int sequence) =>
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: channelId,
            eventId: 'event-$sequence',
            relayMessageId: 'relay-$sequence',
            sequence: sequence,
            direction: HermesMessageDirection.outbound,
            clientMessageId: binding.clientMessageId,
            text: 'PRIVATE_SENTINEL',
            createdAt: f.now,
          );
      await expectLater(
        f.repo.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 2,
          events: [echo('channel-1', 1), echo('unknown-channel', 2)],
        ),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.channelNotFound,
          ),
        ),
      );
      expect(
        (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(
        logs.join(),
        isNot(contains('sync.hermes_outbox_review_exit.observed')),
      );
      expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  test(
    'an action uses its committed state without a message-id lookup',
    () async {
      await f.review();
      final message = await f.db.select(f.db.messages).getSingle();
      final oldPrint = driftRuntimeOptions.debugPrint;
      final statements = <String>[];
      driftRuntimeOptions.debugPrint = statements.add;
      addTearDown(() => driftRuntimeOptions.debugPrint = oldPrint);
      final exits = <Map<String, LogValue>>[];
      f.diagnostic = (event, fields) {
        if (event == 'sync.hermes_outbox_review_exit.observed') {
          exits.add(fields);
        }
      };
      await f.repo.retryMessage(message.id);
      final commit = statements.lastIndexWhere(
        (line) => line.startsWith('Drift: Sent COMMIT'),
      );
      expect(commit, isNonNegative);
      expect(statements.skip(commit + 1), isEmpty);
      expect(exits.single['state']?.encoded, 'queued');
      expect(exits.toString(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  for (final action in [
    'cancel',
    'send again',
    'leaving review',
    'remove-accepted',
    'deleted-cancel claim head',
  ]) {
    test('throwing sink preserves $action', () async {
      await f.review();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      final events = <String>[];
      f.diagnostic = (event, fields) {
        events.add('$event $fields');
        throw StateError('sink failed');
      };
      switch (action) {
        case 'cancel':
          await f.repo.cancelMessage(binding.localMessageId);
          expect(
            (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
            HermesOutboxState.cancelled,
          );
        case 'send again':
          expect(
            (await f.repo.sendMessageAgainAsNew(
              binding.localMessageId,
            )).localMessageId,
            isNot(binding.localMessageId),
          );
        case 'leaving review':
          await f.repo.retryMessage(binding.localMessageId);
          expect(
            (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
            HermesOutboxState.queued,
          );
        case 'remove-accepted':
          await f.repo.markOutboxItemAccepted(
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            clientMessageId: binding.clientMessageId!,
            relayMessageId: 'relay-1',
            eventId: 'event-1',
            sequence: 1,
          );
          expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
        case 'deleted-cancel claim head':
          await f.db
              .update(f.db.messages)
              .write(const MessagesCompanion(isDeleted: Value(true)));
          await expectLater(
            f.repo.cancelMessage(binding.localMessageId),
            throwsA(
              isA<HermesMessengerException>().having(
                (error) => error.reason,
                'reason',
                HermesMessengerFailure.invalidOutboxAction,
              ),
            ),
          );
          expect(events.join(), contains('claimHeadMessageDeleted'));
      }
      expect(events, isNotEmpty);
      expect(events.join(), isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  test('throwing history diagnostic preserves other channel claims', () async {
    Future<
      ({
        List<HermesOutboxItem> before,
        List<HermesOutboxItem> after,
        List<(int, int)> attempts,
        DateTime? nextWakeAt,
      })
    >
    claim(_Fixture fixture, {required bool throwOnHistory}) async {
      await fixture.repo.queueText(
        conversationId: fixture.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      await fixture.hold('history_read_only');
      final second = await fixture.secondChannel();
      await fixture.repo.queueText(
        conversationId: second,
        text: 'PRIVATE_SENTINEL',
      );

      var historyCalls = 0;
      fixture.diagnostic = (event, _) {
        if (event != 'api.history_import.blocked') return;
        historyCalls++;
        if (throwOnHistory) throw StateError('sink failed');
      };

      final before = await fixture.db.select(fixture.db.hermesOutboxItems).get()
        ..sort((left, right) => left.id.compareTo(right.id));
      final batch = await fixture.repo.claimEligibleOutboxAttempts('gateway-1');
      final after = await fixture.db.select(fixture.db.hermesOutboxItems).get()
        ..sort((left, right) => left.id.compareTo(right.id));
      final attempts = [
        for (final attempt in batch.attempts)
          (attempt.outboxId, attempt.attemptFence),
      ];

      expect(historyCalls, 1);
      expect(before.map((row) => row.state), [
        HermesOutboxState.backoff,
        HermesOutboxState.queued,
        HermesOutboxState.queued,
      ]);
      expect(before.first.id, fixture.outboxId);
      expect(after.take(2), before.take(2));
      expect(after.last.state, HermesOutboxState.attempting);
      expect(attempts, [(before.last.id, before.last.attemptFence + 1)]);
      expect(batch.nextWakeAt, isNull);
      return (
        before: before,
        after: after,
        attempts: attempts,
        nextWakeAt: batch.nextWakeAt,
      );
    }

    final working = await claim(f, throwOnHistory: false);
    final throwingFixture = _Fixture();
    addTearDown(throwingFixture.dispose);
    await throwingFixture.prepare();
    final throwing = await claim(throwingFixture, throwOnHistory: true);
    expect(throwing.attempts, working.attempts);
    expect(throwing.nextWakeAt, working.nextWakeAt);
    expect(throwing.before, working.before);
    expect(throwing.after, working.after);
  });

  test('working history diagnostic follows channel admission', () async {
    await f.hold('history_read_only');
    final observations = <(String, bool)>[];
    final historyFields = <Map<String, String>>[];
    f.diagnostic = (event, fields) {
      if (event == 'api.history_import.blocked') {
        historyFields.add(
          fields.map((key, value) => MapEntry(key, value.encoded)),
        );
        observations.add((event, f.db.isInsideTransaction));
      }
      if (event == 'sync.hermes_outbox_held.observed' &&
          fields['gate']?.encoded == 'history_read_only') {
        observations.add((event, f.db.isInsideTransaction));
      }
    };

    final excluded = await f.repo.claimEligibleOutboxAttempts(
      'gateway-1',
      excludedChannelIds: {'channel-1'},
    );
    expect(excluded.attempts, isEmpty);
    expect(observations, isEmpty);
    expect(historyFields, isEmpty);
    f.held.clear();

    final admitted = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(admitted.attempts, isEmpty);
    expect(observations, [
      ('api.history_import.blocked', true),
      ('sync.hermes_outbox_held.observed', false),
    ]);
    expect(historyFields, [
      {'errorRuntimeType': 'StateError', 'errorCode': 'async_read_failed'},
    ]);
    expect(f.held, [
      {'gate': 'history_read_only', 'outboxId': 'lt100'},
    ]);
  });

  test('missing history diagnostic still aborts claim', () async {
    await f.repo.queueText(
      conversationId: f.conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    await f.hold('history_read_only');
    final second = await f.secondChannel();
    await f.repo.queueText(conversationId: second, text: 'PRIVATE_SENTINEL');

    Future<List<HermesOutboxItem>> outboxRows() async =>
        await f.db.select(f.db.hermesOutboxItems).get()
          ..sort((left, right) => left.id.compareTo(right.id));

    final queued = await outboxRows();
    expect(queued.map((row) => row.state), [
      HermesOutboxState.backoff,
      HermesOutboxState.queued,
      HermesOutboxState.queued,
    ]);
    expect(queued.first.id, f.outboxId);
    final healthyId = f.outboxId - 1;
    // The claim scan orders channels by their oldest outbox row ID.
    await (f.db.update(f.db.hermesOutboxItems)
          ..where((row) => row.id.equals(queued.last.id)))
        .write(HermesOutboxItemsCompanion(id: Value(healthyId)));
    final before = await outboxRows();
    final healthyHead = before.first;
    expect(healthyHead.id, healthyId);

    final historyDiagnostics = f.repo.historyDiagnostics;
    f.repo.historyDiagnostics = null;

    await expectLater(
      f.repo.claimEligibleOutboxAttempts('gateway-1'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'history_diagnostics_required',
        ),
      ),
    );
    expect(await outboxRows(), before);

    f.repo.historyDiagnostics = historyDiagnostics;
    final batch = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    final attempt = batch.attempts.single;
    expect(attempt.channelId, 'channel-2');
    expect(attempt.outboxId, healthyHead.id);
    expect(attempt.attemptFence, healthyHead.attemptFence + 1);
  });

  test('throwing sink preserves entry into review', () async {
    await f.hold('retry_window_expired');
    final events = <String>[];
    f.diagnostic = (event, fields) {
      events.add('$event $fields');
      if (event == 'sync.hermes_outbox.degraded') {
        throw StateError('sink failed');
      }
    };
    final result = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(result.attempts, isEmpty);
    expect(
      (await f.db.select(f.db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );
    expect(events.join(), contains('outcome: needs_review'));
    expect(events.join(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test(
    'hold and action reference fields contain only bucketed row IDs',
    () async {
      final ids = <LogValue>[];
      final captured = <String>[];
      f.diagnostic = (event, fields) {
        ids.addAll(
          fields.entries
              .where((entry) => entry.key.endsWith('Id'))
              .map((entry) => entry.value),
        );
        captured.add(fields.toString());
      };
      await f.hold('channel_unavailable');
      await f.repo.claimEligibleOutboxAttempts('gateway-1');
      await f.review();
      final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
      await f.repo.cancelMessage(binding.localMessageId);
      expect(ids, isNotEmpty);
      expect(ids.map((id) => id.encoded), everyElement('lt100'));
      expect(captured.join(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  for (final resend in [false, true]) {
    test(
      'review action ${resend ? 'resend' : 'cancel'} emits outcome and exit',
      () async {
        final events = <String>[];
        AppLogger.instance.installSessionSink(events.add);
        addTearDown(() => AppLogger.instance.clearSessionSink());
        await (f.db.update(
          f.db.hermesOutboxItems,
        )..where((t) => t.id.equals(f.outboxId))).write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
          ),
        );
        final message =
            (await f.db.select(f.db.hermesMessageBindings).getSingle())
                .localMessageId;
        if (resend) {
          await f.repo.sendMessageAgainAsNew(message);
        } else {
          await f.repo.cancelMessage(message);
        }
        final log = events.join();
        final action = resend ? 'resend' : 'cancel';
        expect(log, contains('sync.hermes_outbox_$action.started'));
        expect(log, contains('sync.hermes_outbox_$action.ok'));
        expect(log, contains('sync.hermes_outbox_review_exit.observed'));
        expect(log, contains('previousState=needs_review'));
        expect(log, contains('reason=${resend ? 'resent' : 'cancelled'}'));
        expect(log, isNot(contains('PRIVATE_SENTINEL')));
      },
    );
    test('invalid ${resend ? 'resend' : 'cancel'} reports failure', () async {
      final events = <String>[];
      AppLogger.instance.installSessionSink(events.add);
      addTearDown(() => AppLogger.instance.clearSessionSink());
      await (f.db.update(
        f.db.hermesOutboxItems,
      )..where((t) => t.id.equals(f.outboxId))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.failed),
        ),
      );
      final message =
          (await f.db.select(f.db.hermesMessageBindings).getSingle())
              .localMessageId;
      await expectLater(
        resend
            ? f.repo.sendMessageAgainAsNew(message)
            : f.repo.cancelMessage(message),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(
        events.join(),
        contains('sync.hermes_outbox_${resend ? 'resend' : 'cancel'}.failed'),
      );
      expect(events.join(), contains('previousState=failed'));
      expect(events.join(), isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  test('explicit retry reports leaving review for the queue', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await f.db
        .update(f.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
            reasonCode: Value(HermesOutboxReasonCode.remoteRejected),
          ),
        );
    final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
    await f.repo.retryMessage(binding.localMessageId);
    expect(logs.join(), contains('sync.hermes_outbox_review_exit.observed'));
    expect(logs.join(), contains('reason=other'));
    expect(logs.join(), contains('state=queued'));
    expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test('authenticated late acceptance reports departure from review', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await f.db
        .update(f.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
          ),
        );
    final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
    await f.repo.markOutboxItemAccepted(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
      clientMessageId: binding.clientMessageId!,
      relayMessageId: 'relay-1',
      eventId: 'event-1',
      sequence: 1,
    );
    expect(
      logs.join(),
      contains(
        'sync.hermes_outbox_review_exit.observed outboxId=lt100 previousState=needs_review state=removed outcome=accepted reason=other',
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test(
    'cancel one of two review rows leaves the next as review head',
    () async {
      final firstMessage =
          (await f.db.select(f.db.hermesMessageBindings).getSingle())
              .localMessageId;
      final second = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      await f.db
          .update(f.db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
            ),
          );
      expect(
        (await f.repo.watchConversationDelivery(f.conversationId).first)
            .blockedReviewMessageId,
        firstMessage,
      );
      await f.repo.cancelMessage(firstMessage);
      final delivery = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(delivery.blockedReviewMessageId, second.localMessageId);
      expect(delivery.needsReviewCount, 1);
      expect(
        delivery.blockedReviewOutboxId,
        (await f.db.select(f.db.hermesOutboxItems).get()).last.id,
      );
      expect(delivery.canQueue, isTrue);
      final third = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      expect(
        (await f.repo.claimEligibleOutboxAttempts(
          'gateway-1',
        )).attempts.map((claimed) => claimed.localMessageId),
        [third.localMessageId],
        reason: 'a row in review never holds later work',
      );
      final rows = await f.db.select(f.db.hermesOutboxItems).get();
      expect(rows[1].state, HermesOutboxState.needsReview);
      expect(rows.last.state, HermesOutboxState.attempting);
    },
  );

  test('an inbound echo reports departure from review', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await f.db
        .update(f.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
          ),
        );
    final binding = await f.db.select(f.db.hermesMessageBindings).getSingle();
    await f.repo.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'event-1',
          relayMessageId: 'relay-1',
          sequence: 1,
          direction: HermesMessageDirection.outbound,
          clientMessageId: binding.clientMessageId,
          text: 'PRIVATE_SENTINEL',
          createdAt: f.now,
        ),
      ],
    );
    expect(
      logs.join(),
      contains(
        'sync.hermes_outbox_review_exit.observed outboxId=lt100 previousState=needs_review state=removed outcome=accepted reason=other',
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
  });

  test(
    'the conversation sweep settles a deleted review head and excludes it from count',
    () async {
      final firstMessage =
          (await f.db.select(f.db.hermesMessageBindings).getSingle())
              .localMessageId;
      final second = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      await f.db
          .update(f.db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
            ),
          );
      await (f.db.update(f.db.messages)
            ..where((t) => t.id.equals(firstMessage)))
          .write(const MessagesCompanion(isDeleted: Value(true)));
      final delivery = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(delivery.needsReviewCount, 1);
      expect(delivery.blockedReviewOutboxId, delivery.claimHeadOutboxId);
      expect(delivery.claimHeadMessageDeleted, isFalse);
      final rows = await f.db.select(f.db.hermesOutboxItems).get();
      expect(rows.first.state, HermesOutboxState.cancelled);
      expect(rows.first.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
      expect(delivery.messages.containsKey(firstMessage), isFalse);
      expect(delivery.blockedReviewMessageId, second.localMessageId);
    },
  );

  test(
    'deleted cancellation identifies the independent channel claim head',
    () async {
      final events = <String>[];
      AppLogger.instance.installSessionSink(events.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = await f.db.select(f.db.hermesOutboxItems).getSingle();
      // Another channel owns the oldest row. The same-channel head and the
      // cancelled target also use different ID buckets.
      final otherConversation = await f.secondChannel();
      await f.repo.queueText(
        conversationId: otherConversation,
        text: 'PRIVATE_SENTINEL',
      );
      await (f.db.update(f.db.hermesOutboxItems)
            ..where((row) => row.id.equals(first.id)))
          .write(const HermesOutboxItemsCompanion(id: Value(100)));
      await f.db.customStatement(
        'UPDATE sqlite_sequence SET seq = 9999 WHERE name = ?',
        ['hermes_outbox_items'],
      );
      final follower = await f.repo.queueText(
        conversationId: f.conversationId,
        text: 'PRIVATE_SENTINEL',
      );
      final target = await (f.db.select(
        f.db.hermesMessageBindings,
      )..where((row) => row.id.equals(first.messageBindingId))).getSingle();
      await f.review();
      await (f.db.update(f.db.messages)
            ..where((row) => row.id.equals(target.localMessageId)))
          .write(const MessagesCompanion(isDeleted: Value(true)));
      expect(
        (await f.db.select(f.db.hermesOutboxItems).get()).map((row) => row.id),
        unorderedEquals([2, 100, 10000]),
      );
      final delivery = await f.repo
          .watchConversationDelivery(f.conversationId)
          .first;
      expect(delivery.blockedReviewMessageId, follower.localMessageId);
      expect(delivery.blockedReviewOutboxId, delivery.claimHeadOutboxId);
      expect(delivery.claimHeadOutboxId, 10000);
      final settled = await (f.db.select(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(100))).getSingle();
      expect(settled.state, HermesOutboxState.cancelled);
      await expectLater(
        f.repo.cancelMessage(target.localMessageId),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.invalidOutboxAction,
          ),
        ),
      );
      final failure = events.singleWhere(
        (event) => event.contains('event=sync.hermes_outbox_cancel.failed'),
      );
      expect(failure, contains('outboxId=lt10k'));
      expect(failure, contains('claimHeadOutboxId=ge10k'));
      expect(failure, contains('claimHeadMessageDeleted=false'));
      expect(failure, isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  for (final gate in [
    'gateway_unavailable',
    'recovery_blocked',
    'restoration_hold',
    'channel_unavailable',
    'conversation_deleted',
    'client_message_id_missing',
    'history_read_only',
    'conversation_remote_deleted',
    'deletion_pending',
    'media_cancellation',
    'retry_window_expired',
    'clock_inconsistent',
    'channel_active',
  ]) {
    test('due backoff reports $gate at database admission', () async {
      await f.hold(gate);
      final before = await f.db.select(f.db.hermesOutboxItems).get();
      final result = await f.repo.claimEligibleOutboxAttempts(
        'gateway-1',
        excludedChannelIds: gate == 'channel_active' ? {'channel-1'} : {},
      );
      expect(result.attempts, isEmpty);
      expect(f.held, [
        {'gate': gate, 'outboxId': 'lt100'},
      ]);
      if (gate != 'retry_window_expired' && gate != 'clock_inconsistent') {
        expect(await f.db.select(f.db.hermesOutboxItems).get(), before);
      }
      if (const {
        'gateway_unavailable',
        'recovery_blocked',
        'restoration_hold',
        'channel_unavailable',
        'channel_active',
        'client_message_id_missing',
      }.contains(gate)) {
        await f.repo.watchConversationDelivery(f.conversationId).first;
        expect(await f.db.select(f.db.hermesOutboxItems).get(), before);
        expect(
          f.diagnosticFields.join(),
          isNot(contains('settle_unsendable_head')),
        );
      }
      expect(f.held.toString(), isNot(contains('PRIVATE_SENTINEL')));
    });
  }

  test('a due follower of a live send is claimed at admission', () async {
    final headId = f.outboxId;
    await f.hold('head_blocked');
    final head = await (f.db.select(
      f.db.hermesOutboxItems,
    )..where((row) => row.id.equals(headId))).getSingle();
    final result = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(result.attempts.map((attempt) => attempt.outboxId), [f.outboxId]);
    expect(f.held, isEmpty);
    // The live head keeps its one call: no second claim, same fence.
    expect(
      await (f.db.select(
        f.db.hermesOutboxItems,
      )..where((row) => row.id.equals(headId))).getSingle(),
      head,
    );
    final again = await f.repo.claimEligibleOutboxAttempts('gateway-1');
    expect(again.attempts, isEmpty);
  });

  for (final gate in [
    'gateway_unavailable',
    'gateway_missing',
    'gateway_retired',
    'outbox_not_ready',
    'enrichment_not_ready',
    'capacity',
    'account_unavailable',
    'serial_busy',
  ]) {
    test(
      'pump reports $gate even when automatic watcher excludes row',
      () async {
        await f.pumpHold(gate);
        final before = await f.db.select(f.db.hermesOutboxItems).get();
        await f.tick();
        expect(f.held, [
          {'gate': gate, 'outboxId': 'lt100'},
        ]);
        expect(await f.db.select(f.db.hermesOutboxItems).get(), before);
        if (gate == 'serial_busy') {
          f.state.mediaSendIsCurrent = () => true;
          await f.hold('channel_unavailable');
          await f.tick();
          expect(f.held.map((e) => e['gate']), [
            'serial_busy',
            'channel_unavailable',
          ]);
        }
      },
    );
  }

  test(
    'a transport refusal parks the gateway and logs only when backoff is due',
    () async {
      await f.pumpHold('ready');
      await f.pump!.startWatch();
      await f.tick();
      for (var i = 0; i < 100 && !f.pump!.waitingForGateway('gateway-1'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(f.pump!.waitingForGateway('gateway-1'), isTrue);
      f.held.clear();
      f.elapsed += const Duration(seconds: 2);
      f.now = f.now.add(const Duration(seconds: 2));
      for (var i = 0; i < 20; i++) {
        await f.tick();
      }
      expect(f.held, [
        {'gate': 'gateway_parked', 'outboxId': 'lt100'},
      ]);
    },
  );

  for (final gate in ['owner_changed', 'outbox_not_ready']) {
    test('a gate that changes while serial work waits reports $gate', () async {
      await f.pumpHold('serial_busy');
      await f.pump!.startWatch();
      final pass = f.tick();
      for (var i = 0; i < 100 && f.state.mediaSendWaiters.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(f.state.mediaSendWaiters, isNotEmpty);
      if (gate == 'owner_changed') {
        f.replacement = GatewaySession(
          gatewayId: 'gateway-1',
          deviceId: 'device-2',
          deviceCreatedAt: 2,
        )..recoveryReady = true;
      } else {
        f.state.recoveryReady = false;
      }
      f.serialRelease!.complete();
      f.serialRelease = null;
      await pass;
      await f.settleDiagnostics();
      expect(f.held.map((e) => e['gate']), [gate]);
    });
  }

  test(
    'legacy observations leave encrypted gateways to their actual owner',
    () async {
      f.repo.setE2eGateways({'gateway-1'});
      await f.pumpHold('gateway_missing');
      await f.tick();
      expect(f.held, isEmpty);
      await f.hold('channel_unavailable');
      await f.repo.claimEligibleOutboxAttempts('gateway-1');
      expect(f.held, [
        {'gate': 'channel_unavailable', 'outboxId': 'lt100'},
      ]);
    },
  );

  test(
    'many pump ticks emit once on first hold and once per gate change',
    () async {
      await f.pumpHold('outbox_not_ready');
      for (var i = 0; i < 30; i++) {
        await f.tick();
      }
      f.state.recoveryReady = true;
      f.state.optionalEnrichmentReady = false;
      for (var i = 0; i < 30; i++) {
        await f.tick();
      }
      f.state.optionalEnrichmentReady = true;
      f.state.recoveryReady = false;
      for (var i = 0; i < 30; i++) {
        await f.tick();
      }
      expect(f.held.map((e) => e['gate']), [
        'outbox_not_ready',
        'enrichment_not_ready',
        'outbox_not_ready',
      ]);
    },
  );

  test(
    'a queued channel head consumes the last claim slot before due backoff',
    () async {
      final secondConversation = await f.secondChannel();
      await f.repo.queueText(
        conversationId: secondConversation,
        text: 'PRIVATE_SENTINEL',
      );
      final second = (await f.repo.claimEligibleOutboxAttempts(
        'gateway-1',
        excludedChannelIds: {'channel-1'},
      )).attempts.single;
      await f.repo.finishOutboxAttempt(
        second,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.interruptedAttempt,
          retryAt: f.now,
        ),
      );
      await (f.db.update(
        f.db.hermesOutboxItems,
      )..where((t) => t.id.equals(f.outboxId))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.queued),
        ),
      );
      f.held.clear();
      final result = await f.repo.claimEligibleOutboxAttempts(
        'gateway-1',
        maxAttempts: 1,
      );
      expect(result.attempts.single.outboxId, f.outboxId);
      expect(f.held, [
        {'gate': 'capacity', 'outboxId': 'lt100'},
      ]);
    },
  );

  test(
    'a replacement repository retains the same first hold receipt',
    () async {
      await f.hold('channel_unavailable');
      await f.repo.claimEligibleOutboxAttempts('gateway-1');
      final replacement = DriftHermesMessengerRepository(
        f.db,
        now: () => f.now,
        historyDiagnostics: (event, {required fields}) =>
            AppLogger.instance.event(event, fields: fields),
      );
      await replacement.claimEligibleOutboxAttempts('gateway-1');
      expect(f.held, [
        {'gate': 'channel_unavailable', 'outboxId': 'lt100'},
      ]);
    },
  );

  test(
    'a diagnostic read failure reports an event without failing the pump',
    () async {
      await f.pumpHold('ready');
      final events = <Map<String, Object?>>[];
      AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
        if (name == 'sync.hermes_outbox.degraded') events.add(Map.of(data!));
      });
      await f.db.close();
      for (var i = 0; i < 30; i++) {
        await f.tick();
      }
      expect(events.single['name'], 'observe_holds');
      expect(events.single['errorCode'], isNotEmpty);
      expect(events.single['failureCategory'], isNotEmpty);
      expect(events.toString(), isNot(contains('PRIVATE_SENTINEL')));
    },
  );

  test('future backoff is silent, then a due hold is reported', () async {
    await f.pumpHold('outbox_not_ready');
    f.elapsed = Duration.zero;
    f.now = f.now.subtract(const Duration(seconds: 1));
    await f.tick();
    expect(f.held, isEmpty);
    f.elapsed = const Duration(seconds: 1);
    f.now = f.now.add(const Duration(seconds: 1));
    await f.tick();
    expect(f.held.single['gate'], 'outbox_not_ready');
  });
}

final class _Fixture {
  final holdRead = _HoldReadInterceptor();
  late final db = AppDatabase.forTesting(
    NativeDatabase.memory(logStatements: true).interceptWith(holdRead),
  );
  var now = DateTime.utc(2026, 9, 6, 12);
  var elapsed = Duration.zero;
  late final accountAuthority = HermesAccountAuthority(elapsed: () => elapsed);
  late DriftHermesMessengerRepository repo;
  late int conversationId;
  late int outboxId;
  late int bindingId;
  void Function(String, Map<String, LogValue>)? diagnostic;
  final diagnosticFields = <String>[];
  final insideTransaction = <String>[];
  final held = <Map<String, Object?>>[];
  final relayFixture = HermesSendFixture();
  final state = GatewaySession(
    gatewayId: 'gateway-1',
    deviceId: 'device-1',
    deviceCreatedAt: 1,
  )..recoveryReady = true;
  HermesOutboxPump? pump;
  bool disposed = false;
  bool unavailable = false;
  bool missing = false;
  GatewaySession? replacement;
  bool accountUnavailable = false;
  int slots = 4;
  Completer<void>? serialRelease;
  Future<void>? serialWork;
  Completer<void>? transportRelease;
  final sends = <Future<void>>[];
  final safetyTimers = <Duration>[];

  Future<void> prepare() async {
    relayFixture.dio.interceptors.clear();
    relayFixture.dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          await transportRelease?.future;
          handler.reject(
            DioException(
              requestOptions: options,
              type: DioExceptionType.connectionError,
            ),
          );
        },
      ),
    );
    repo = DriftHermesMessengerRepository(
      db,
      now: () => now,
      timerFactory: (delay, callback) {
        safetyTimers.add(delay);
        return Timer(delay, callback);
      },
      historyDiagnostics: (event, {required fields}) {
        diagnosticFields.add(fields.toString());
        if (event.id.startsWith('sync.hermes_outbox') &&
            db.isInsideTransaction) {
          insideTransaction.add(event.id);
        }
        AppLogger.instance.event(event, fields: fields);
        diagnostic?.call(event.id, fields);
      },
    )..setOutboxElapsedForTesting(() => elapsed);
    await repo.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'PRIVATE_SENTINEL',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    conversationId = (await repo.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
    ))!;
    await repo.queueText(
      conversationId: conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    final attempt = (await repo.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    outboxId = attempt.outboxId;
    bindingId = (await db.select(db.hermesMessageBindings).getSingle()).id;
    await repo.finishOutboxAttempt(
      attempt,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.interruptedAttempt,
        retryAt: now.add(const Duration(seconds: 1)),
      ),
    );
    now = now.add(const Duration(seconds: 1));
    elapsed = const Duration(seconds: 1);
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name == 'sync.hermes_outbox_held.observed') held.add(Map.of(data!));
    });
  }

  Future<int> secondChannel() async {
    await repo.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'PRIVATE_SENTINEL',
                archived: false,
              ),
              HermesTopologyChannel(
                channelId: 'channel-2',
                displayName: 'PRIVATE_SENTINEL',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    return (await repo.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-2',
    ))!;
  }

  /// Leaves a rejected form answer as a failed row after a later command
  /// went out past it, with the fixture's first row already cancelled.
  Future<({int localMessageId, int outboxId})> failedFormAnswer() async {
    final earlier = await db.select(db.hermesMessageBindings).getSingle();
    await repo.cancelMessage(earlier.localMessageId);
    await repo.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'form-event',
          relayMessageId: 'form-relay',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'PRIVATE_SENTINEL',
          createdAt: now,
        ),
      ],
    );
    final form = (await db.select(db.hermesMessageBindings).get()).singleWhere(
      (row) => row.relayMessageId == 'form-relay',
    );
    final answer = await repo.queueReply(
      conversationId: conversationId,
      targetLocalMessageId: form.localMessageId,
      text: 'PRIVATE_SENTINEL',
    );
    final answerAttempt = (await repo.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repo.finishOutboxAttempt(
      answerAttempt,
      const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      ),
    );
    final failed = await (db.select(
      db.hermesOutboxItems,
    )..where((row) => row.id.equals(answerAttempt.outboxId))).getSingle();
    expect(failed.state, HermesOutboxState.failed);
    // A failed row does not block the channel, so a later command goes.
    final command = await repo.queueText(
      conversationId: conversationId,
      text: 'PRIVATE_SENTINEL',
    );
    final commandAttempt = (await repo.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(commandAttempt.localMessageId, command.localMessageId);
    await repo.finishOutboxAttempt(
      commandAttempt,
      const HermesOutboxOutcome.accepted(
        HermesOutboxAcceptance(
          relayMessageId: 'command-relay',
          eventId: 'command-event',
          sequence: 2,
        ),
      ),
    );
    return (
      localMessageId: answer.localMessageId,
      outboxId: answerAttempt.outboxId,
    );
  }

  Future<int> review() => db
      .update(db.hermesOutboxItems)
      .write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.needsReview),
          reasonCode: Value(HermesOutboxReasonCode.remoteRejected),
        ),
      );

  Future<void> hold(String gate) async {
    switch (gate) {
      case 'gateway_unavailable':
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                availability: Value(HermesGatewayAvailability.unavailable),
              ),
            );
      case 'recovery_blocked':
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                recoveryState: Value(HermesRecoveryState.missingAckProof),
              ),
            );
      case 'restoration_hold':
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                restoredAwaitingRecipient: Value(true),
              ),
            );
      case 'channel_unavailable':
        await db
            .update(db.hermesChannelBindings)
            .write(
              const HermesChannelBindingsCompanion(
                availability: Value(HermesChannelAvailability.archived),
              ),
            );
      case 'conversation_kind':
        await db
            .update(db.conversations)
            .write(
              const ConversationsCompanion(kind: Value(ConversationKind.local)),
            );
      case 'conversation_deleted':
        await db
            .update(db.conversations)
            .write(const ConversationsCompanion(isDeleted: Value(true)));
      case 'message_deleted':
        await db
            .update(db.messages)
            .write(const MessagesCompanion(isDeleted: Value(true)));
      case 'message_route':
        final other = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'PRIVATE_SENTINEL',
                createdAt: Value(now),
                updatedAt: Value(now),
              ),
            );
        await db
            .update(db.messages)
            .write(MessagesCompanion(conversationId: Value(other)));
      case 'message_role':
        await db
            .update(db.messages)
            .write(const MessagesCompanion(role: Value(MessageRole.assistant)));
      case 'binding_author':
        await db
            .update(db.hermesMessageBindings)
            .write(
              const HermesMessageBindingsCompanion(
                author: Value(HermesMessageAuthor.assistant),
              ),
            );
      case 'binding_direction':
        await db
            .update(db.hermesMessageBindings)
            .write(
              const HermesMessageBindingsCompanion(
                direction: Value(HermesMessageDirection.inbound),
              ),
            );
      case 'client_message_id_missing':
        await db
            .update(db.hermesMessageBindings)
            .write(
              const HermesMessageBindingsCompanion(
                clientMessageId: Value(null),
              ),
            );
      case 'history_read_only':
        await db
            .update(db.hermesChannelBindings)
            .write(
              const HermesChannelBindingsCompanion(
                origin: Value('history_import'),
              ),
            );
      case 'deletion_pending':
        await db
            .into(db.hermesConversationMutations)
            .insert(
              HermesConversationMutationsCompanion.insert(
                clientActionId: '33333333-3333-4333-8333-333333333333',
                conversationId: conversationId,
                kind: 'delete',
                expectedRevision: 0,
                payload: '{}',
              ),
            );
      case 'conversation_remote_deleted':
        await db
            .update(db.hermesChannelBindings)
            .write(HermesChannelBindingsCompanion(remoteDeletedAt: Value(now)));
      case 'media_cancellation':
        await mediaCancellation();
      case 'retry_window_expired':
        elapsed += const Duration(days: 28);
        now = now.add(const Duration(days: 28));
      case 'clock_inconsistent':
        await db
            .update(db.hermesOutboxItems)
            .write(
              HermesOutboxItemsCompanion(
                firstAttemptAt: Value(now.add(const Duration(days: 1))),
              ),
            );
      case 'head_blocked':
        final item = await db.select(db.hermesOutboxItems).getSingle();
        // A due follower behind a send on the wire in the same channel.
        await db
            .update(db.hermesOutboxItems)
            .write(
              const HermesOutboxItemsCompanion(
                state: Value(HermesOutboxState.attempting),
              ),
            );
        final later = await repo.queueText(
          conversationId: conversationId,
          text: 'PRIVATE_SENTINEL',
        );
        final binding =
            await (db.select(db.hermesMessageBindings)
                  ..where((t) => t.localMessageId.equals(later.localMessageId)))
                .getSingle();
        final follower = await (db.select(
          db.hermesOutboxItems,
        )..where((t) => t.messageBindingId.equals(binding.id))).getSingle();
        outboxId = follower.id;
        await (db.update(
          db.hermesOutboxItems,
        )..where((t) => t.id.equals(outboxId))).write(
          item
              .toCompanion(false)
              .copyWith(
                id: Value(outboxId),
                messageBindingId: Value(binding.id),
              ),
        );
      case 'channel_active':
        break;
    }
  }

  Future<void> mediaCancellation() async {
    const asset = '11111111-1111-4111-8111-111111111111';
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: asset,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.image,
            mimeType: 'image/png',
            displayName: 'PRIVATE_SENTINEL',
            localName: '$asset.uhm',
            state: HermesMediaAssetState.staging,
            createdAt: now,
            updatedAt: now,
          ),
        );
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    await db
        .into(db.hermesMessageMedia)
        .insert(
          HermesMessageMediaCompanion.insert(
            messageBindingId: Value(bindingId),
            assetId: asset,
            assetGeneration: 1,
            mediaActionId: const Value('22222222-2222-4222-8222-222222222222'),
            channelBindingId: channel.id,
            role: HermesMediaLinkRole.upload,
            direction: HermesMessageDirection.outbound,
            transferState: HermesMediaTransferState.pending,
            cancelState: HermesMediaCancelState.requested,
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  Future<void> pumpHold(String gate) async {
    switch (gate) {
      case 'gateway_unavailable':
        unavailable = true;
      case 'gateway_missing':
        missing = true;
      case 'gateway_retired':
        state.retired = true;
      case 'outbox_not_ready':
        state.recoveryReady = false;
      case 'enrichment_not_ready':
        state.optionalEnrichmentReady = false;
      case 'capacity':
        slots = 0;
      case 'account_unavailable':
        accountUnavailable = true;
      case 'serial_busy':
        serialRelease = Completer<void>();
        serialWork = state.serial.run(() => serialRelease!.future);
    }
    // An empty automatic stream reproduces filtered gateway/channel/head holds.
    pump = HermesOutboxPump(
      context: RelaySessionContext(
        disposed: () => disposed,
        mediaAccountUnavailable: () => accountUnavailable,
        accountUsable: () => true,
        protocol: () => null,
        gateway: (_) => missing ? null : replacement ?? state,
        gatewayUnavailable: (_) => unavailable,
        verifyIdentity: () {},
        requestCleanup: () async {},
        gateways: () => [state],
        trackGatewayWork: (_, work) => work,
        registrationIsCurrent: (_) => true,
        handlePushFailure: (_, _) async {},
        relay: relayFixture.client,
        repository: repo,
        now: () => now,
        track: (work) {
          if (transportRelease != null) sends.add(work);
          return work;
        },
        reportError: (_, _) {},
        liveGatewayIds: () => ['gateway-1'],
        requestOutboxPass: () async {},
        requestTopologyPass: () {},
      ),
      retryDelays: const [Duration(seconds: 1)],
      maxConcurrentCalls: slots,
      accountAuthority: accountAuthority,
      timerFactory: Timer.new,
      verifyFailureOwnership: () => true,
      driveConversationMutations: (_) async {},
      handleWorkFailure: (_, _) async {},
      noteGatewayTransportFailure: (_, _) => false,
      scheduleReconnect: (_) {},
      beginTransferAttempt: (attempt, _, _) => HermesTransferAttempt(
        gatewayId: attempt.gatewayId,
        verify: () async {},
        verifyCurrent: () {},
      ),
      sendMediaOutbox:
          (
            _,
            _,
            _, {
            required onPrepared,
            required onAdmission,
            required onUploadReadinessLost,
          }) async {},
      finishLoggedOutboxAttempt: repo.finishOutboxAttempt,
      isAccountDeleting: (_) => false,
      handleAuthorizationRejection: (_) => false,
      handleAccountDeleting: (_, {knownGatewayIds = const []}) async => false,
      recordChannelLoss:
          ({
            required gatewayId,
            required channelId,
            required archived,
          }) async {},
      nudgeTopology: () async {},
      handlePeriodicTopologyFailure: (_) async {},
    );
  }

  Future<void> settleDiagnostics() => Future<void>.delayed(Duration.zero);

  Future<void> tick() async {
    await pump!.requestOutboxPass();
    await settleDiagnostics();
  }

  Future<void> dispose() async {
    disposed = true;
    serialRelease?.complete();
    await serialWork;
    pump?.stop();
    await pump?.cancelSubscription();
    AppLogger.instance.clearBreadcrumbSink();
    transportRelease?.complete();
    await Future.wait(sends);
    relayFixture.dispose();
    await db.close();
  }
}

final class _HoldReadInterceptor extends QueryInterceptor {
  final started = Completer<void>();
  final release = Completer<void>();
  bool enabled = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (enabled &&
        statement.contains('EXISTS (SELECT "hermes_conversation_mutations"')) {
      enabled = false;
      started.complete();
      await release.future;
    }
    return executor.runSelect(statement, args);
  }
}
