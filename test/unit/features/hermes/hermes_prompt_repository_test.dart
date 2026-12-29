// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../../helpers/test_database.dart';

const _deviceId = '11111111-1111-4111-8111-111111111111';
const _generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _answerId = '22222222-2222-4222-8222-222222222222';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int nextAnswerId;

  setUp(() {
    db = createTestDatabase();
    nextAnswerId = 1;
    repository = DriftHermesMessengerRepository(
      db,
      promptAnswerIdGenerator: () => nextAnswerId++ == 1
          ? _answerId
          : '33333333-3333-4333-8333-333333333333',
      now: () => DateTime.utc(2026, 9, 9, 12),
    );
  });

  tearDown(() => db.close());

  for (final multi in [false, true]) {
    test(
      'native clarify multiSelect=$multi survives durable projection and settlement',
      () async {
        await _prepareGateway(repository);
        await repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
              promptVersion: 'a' * 64,
              multiSelect: multi,
            ),
          ],
        );
        final messageId = (await db.select(db.messages).getSingle()).id;
        final target = await repository.loadPromptAnswerTarget(messageId);
        expect(target.prompt.multiSelect, multi);
        expect(target.prompt.withPendingAnswer(null).multiSelect, multi);
        await repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 2,
          events: [
            _event(
              sequence: 2,
              eventId: 'event-2',
              state: HermesPromptState.responseWindowClosed,
              promptVersion: 'a' * 64,
              multiSelect: multi,
            ),
          ],
        );
        final settled = await repository.loadPromptAnswerTarget(messageId);
        expect(settled.prompt.multiSelect, multi);
        expect(settled.prompt.state, HermesPromptState.responseWindowClosed);
      },
    );
  }

  test(
    'newer prompt version refreshes outdated rejection; older and equal cannot replace it',
    () async {
      await _prepareGateway(repository);
      var recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
            ),
          ],
        ),
      );
      final messageId = (await db.select(db.messages).getSingle()).id;
      final first = await _prepare(repository, messageId);
      await repository.finishPromptAnswerAttempt(
        first,
        const HermesPromptAnswerOutcome.rejected(
          HermesPromptAnswerFailureReason.knownRejection,
          promptOutdated: true,
        ),
      );
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 1,
          nextCursor: 2,
          events: [
            _event(
              sequence: 2,
              eventId: 'event-2',
              state: HermesPromptState.open,
              promptVersion: 'b' * 64,
            ),
          ],
        ),
      );
      var target = await repository.loadPromptAnswerTarget(messageId);
      expect(target.prompt.promptVersion, 'b' * 64);
      expect(target.prompt.pendingAnswer, isNull);
      await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
              promptVersion: 'c' * 64,
            ),
          ],
        ),
      );
      target = await repository.loadPromptAnswerTarget(messageId);
      expect(target.prompt.promptVersion, 'b' * 64);
      await expectLater(
        repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 2,
          events: [
            _event(
              sequence: 2,
              eventId: 'event-2',
              state: HermesPromptState.open,
              promptVersion: 'c' * 64,
            ),
          ],
        ),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );

  test(
    'a body-change edit of a non-open card is refused and the stored body is '
    'kept; a state-only edit is accepted',
    () async {
      // Why the OpenClaw connector never changes a shown card's body
      // (connector/docs/openclaw.md, "A failed approval request").
      await _prepareGateway(repository);
      var recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 2,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
              promptVersion: 'a' * 64,
            ),
            _event(
              sequence: 2,
              eventId: 'event-2',
              state: HermesPromptState.acknowledged,
              selectedOptionId: 'once',
              promptVersion: 'a' * 64,
            ),
          ],
        ),
      );
      await expectLater(
        repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: recovery.fence,
            requestedAfterCursor: 2,
            nextCursor: 3,
            events: [
              _event(
                sequence: 3,
                eventId: 'event-3',
                state: HermesPromptState.responseWindowClosed,
                selectedOptionId: 'once',
                promptVersion: 'a' * 64,
                body: 'Exec denied (gateway id=a, approval-request-failed): x',
              ),
            ],
          ),
        ),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.inconsistentRemoteEvent,
          ),
        ),
      );
      var row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.body, 'Allow this action?');
      expect(row.serverState, HermesStoredPromptState.acknowledged);
      expect(row.appliedSequence, 2);
      expect(
        (await db.select(db.messages).getSingle()).content,
        'Allow this action?',
      );
      recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
      await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 2,
          nextCursor: 3,
          events: [
            _event(
              sequence: 3,
              eventId: 'event-3',
              state: HermesPromptState.responseWindowClosed,
              selectedOptionId: 'once',
              promptVersion: 'a' * 64,
            ),
          ],
        ),
      );
      row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.body, 'Allow this action?');
      expect(row.serverState, HermesStoredPromptState.responseWindowClosed);
      expect(row.appliedSequence, 3);
    },
  );

  test(
    'prompt projection is ordered and appears in the rich watcher',
    () async {
      final conversationId = await _prepareGateway(repository);
      var recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 2,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
            ),
            _event(
              sequence: 2,
              eventId: 'event-2',
              state: HermesPromptState.acknowledged,
              selectedOptionId: 'once',
            ),
          ],
        ),
      );
      await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
            ),
          ],
        ),
      );

      final row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.appliedEventId, 'event-2');
      expect(row.appliedSequence, 2);
      expect(row.serverState, HermesStoredPromptState.acknowledged);
      expect(row.selectedOptionId, 'once');
      final projected = await repository
          .watchRichConversationMessages(conversationId)
          .first;
      expect(projected.single.prompt?.promptId, 'abcdef.12345678');
      expect(projected.single.prompt?.state, HermesPromptState.acknowledged);
      expect(projected.single.prompt?.selectedOptionId, 'once');
    },
  );

  test(
    'same-event repair enriches a base event without moving receipts',
    () async {
      await _prepareGateway(repository);
      var before = (await repository.loadGatewayRecovery('gateway-1'))!;
      before = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: before.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            HermesRemoteEvent(
              kind: HermesRemoteEventKind.message,
              channelId: 'channel-1',
              eventId: 'event-1',
              relayMessageId: 'prompt-message-1',
              sequence: 1,
              direction: HermesMessageDirection.inbound,
              text: 'Allow this action?',
              createdAt: DateTime.utc(2026, 9, 9, 12, 0, 1),
            ),
          ],
        ),
      );

      await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: before.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
            ),
          ],
        ),
      );

      final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
      final after = (await repository.loadGatewayRecovery('gateway-1'))!;
      expect(prompt.promptId, 'abcdef.12345678');
      expect(after.receiveCursor, before.receiveCursor);
      expect(after.acknowledgedCursor, before.acknowledgedCursor);
    },
  );

  test(
    'a later event without prompt metadata preserves the snapshot',
    () async {
      final messageId = await _seedOpenPrompt(repository, db);
      final binding = await db.select(db.hermesMessageBindings).getSingle();
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.edit,
            channelId: 'channel-1',
            eventId: 'plain-edit',
            relayMessageId: binding.relayMessageId!,
            sequence: 2,
            direction: HermesMessageDirection.inbound,
            text: 'Updated ordinary body',
            createdAt: DateTime.utc(2026, 9, 9, 12, 0, 2),
          ),
        ],
      );

      final target = await repository.loadPromptAnswerTarget(messageId);
      expect(target.prompt.promptId, 'abcdef.12345678');
      expect(target.prompt.state, HermesPromptState.open);
      expect(target.prompt.options.map((option) => option.id), [
        'once',
        'deny',
      ]);
    },
  );

  test('concurrent preparation claims one stable answer identity', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final target = await repository.loadPromptAnswerTarget(messageId);

    final attempts = await Future.wait([
      repository.preparePromptAnswer(
        target: target,
        optionId: 'once',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      repository.preparePromptAnswer(
        target: target,
        optionId: 'once',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
    ]);

    expect(attempts.where((attempt) => attempt.claimed), hasLength(1));
    expect(attempts.map((attempt) => attempt.answerId).toSet(), {_answerId});
    expect(nextAnswerId, 2);
    final row = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(row.pendingState, HermesStoredPromptPendingState.sending);
    expect(row.pendingRetryCount, 0);
  });

  for (final unknown in [false, true]) {
    test(
      'explicit Retry claims the same option and ID once unknown=$unknown',
      () async {
        final messageId = await _seedOpenPrompt(repository, db);
        final first = await _prepare(repository, messageId);
        await repository.finishPromptAnswerAttempt(
          first,
          unknown
              ? const HermesPromptAnswerOutcome.unknown()
              : const HermesPromptAnswerOutcome.rejected(
                  HermesPromptAnswerFailureReason.knownRejection,
                ),
        );
        final target = await repository.loadPromptAnswerTarget(messageId);
        Future<HermesPromptAnswerAttempt> prepare(String option) =>
            withHermesShownPrompt(
              target.prompt,
              () => repository.preparePromptAnswer(
                target: target,
                optionId: option,
                deviceId: _deviceId,
                deviceGeneration: _generation,
              ),
              retry: true,
            );
        expect((await prepare('deny')).claimed, isFalse);
        expect((await _prepare(repository, messageId)).claimed, isFalse);
        final retried = await Future.wait([prepare('once'), prepare('once')]);
        expect(retried.where((a) => a.claimed), hasLength(1));
        expect(retried.map((a) => a.answerId).toSet(), {first.answerId});
        expect(retried.map((a) => a.optionId).toSet(), {'once'});
        expect(
          retried.singleWhere((a) => a.claimed).hadAmbiguousAttempt,
          unknown,
        );
        expect(nextAnswerId, 2);
      },
    );
  }

  test('an ambiguous answer has one exact-ID replay budget', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final first = await _prepare(repository, messageId);
    expect(
      await repository.finishPromptAnswerAttempt(
        first,
        const HermesPromptAnswerOutcome.unknown(),
      ),
      isTrue,
    );

    final replay = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(replay.answerId, first.answerId);
    expect(replay.optionId, first.optionId);
    expect(replay.retryCount, 1);
    expect(replay.hadAmbiguousAttempt, isTrue);
    await repository.finishPromptAnswerAttempt(
      replay,
      const HermesPromptAnswerOutcome.rejected(
        HermesPromptAnswerFailureReason.knownRejection,
      ),
    );

    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
    final row = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(row.pendingAnswerId, _answerId);
    expect(row.pendingState, HermesStoredPromptPendingState.submitUnknown);
    expect(row.pendingRetryCount, 1);
  });

  test(
    'provably unsent claims retain their unused HTTP attempt slot',
    () async {
      final messageId = await _seedOpenPrompt(repository, db);
      final initial = await _prepare(repository, messageId);

      await repository.finishPromptAnswerAttempt(
        initial,
        const HermesPromptAnswerOutcome.notSent(),
      );
      var row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.pendingState, HermesStoredPromptPendingState.failed);
      expect(
        row.pendingReason,
        HermesStoredPromptPendingReason.localAdmissionInvalidated,
      );
      expect(row.pendingRetryCount, 0);

      final firstSend = (await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      )).single;
      expect(firstSend.answerId, initial.answerId);
      expect(firstSend.retryCount, 0);
      await repository.finishPromptAnswerAttempt(
        firstSend,
        const HermesPromptAnswerOutcome.notSent(),
      );
      final repeated = (await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      )).single;
      expect(repeated.retryCount, 0);

      await repository.finishPromptAnswerAttempt(
        repeated,
        const HermesPromptAnswerOutcome.unknown(),
      );
      final replay = (await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      )).single;
      expect(replay.retryCount, 1);
      await repository.finishPromptAnswerAttempt(
        replay,
        const HermesPromptAnswerOutcome.notSent(),
      );
      final reclaimedReplay = (await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      )).single;
      expect(reclaimedReplay.retryCount, 1);
      expect(reclaimedReplay.hadAmbiguousAttempt, isTrue);

      await repository.finishPromptAnswerAttempt(
        reclaimedReplay,
        const HermesPromptAnswerOutcome.unknown(),
      );
      expect(
        await repository.claimResumablePromptAnswers(
          gatewayId: 'gateway-1',
          deviceId: _deviceId,
          deviceGeneration: _generation,
        ),
        isEmpty,
      );
      row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.pendingRetryCount, 1);
      expect(row.pendingHadAmbiguousAttempt, isTrue);
    },
  );

  test('known remote rejection remains ineligible for replay', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final attempt = await _prepare(repository, messageId);
    await repository.finishPromptAnswerAttempt(
      attempt,
      const HermesPromptAnswerOutcome.rejected(
        HermesPromptAnswerFailureReason.knownRejection,
      ),
    );

    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
  });

  test(
    'shared authority is rechecked after queued prompt mutation work',
    () async {
      final authority = HermesAccountAuthority();
      repository = DriftHermesMessengerRepository(
        db,
        accountAuthority: authority,
        promptAnswerIdGenerator: () => _answerId,
      );
      final messageId = await _seedOpenPrompt(repository, db);
      final attempt = await _prepare(repository, messageId);
      final blockerEntered = Completer<void>();
      final blockerRelease = Completer<void>();
      final blocker = db.transaction(() async {
        blockerEntered.complete();
        await blockerRelease.future;
      });
      await blockerEntered.future;

      final finishing = repository.finishPromptAnswerAttempt(
        attempt,
        const HermesPromptAnswerOutcome.accepted(
          eventId: 'accepted-event',
          sequence: 2,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      authority.observeRemoteAuthorizationRejection();
      blockerRelease.complete();
      await blocker;

      await expectLater(finishing, throwsA(isA<HermesMessengerException>()));
      final row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.pendingAnswerId, attempt.answerId);
      expect(row.pendingState, HermesStoredPromptPendingState.sending);
      await expectLater(
        Future.sync(
          () => repository.preparePromptAnswer(
            target: attempt.target,
            optionId: 'once',
            deviceId: _deviceId,
            deviceGeneration: _generation,
          ),
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        Future.sync(
          () => repository.claimResumablePromptAnswers(
            gatewayId: 'gateway-1',
            deviceId: _deviceId,
            deviceGeneration: _generation,
          ),
        ),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );

  test(
    'a history gap supplies no answer proof and permits one identity probe',
    () async {
      await _prepareGateway(repository);
      var recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              state: HermesPromptState.open,
            ),
          ],
        ),
      );
      recovery = await repository.confirmExactAcknowledgement(
        recovery.fence,
        acknowledgedCursor: 1,
      );
      final messageId = (await db.select(db.messages).getSingle()).id;
      final initial = await _prepare(repository, messageId);
      await repository.finishPromptAnswerAttempt(
        initial,
        const HermesPromptAnswerOutcome.unknown(),
      );

      await repository.persistNormalGap(
        HermesRecoveryGapPage(
          fence: recovery.fence,
          fromExclusive: 1,
          throughCursor: 3,
        ),
      );
      final claims = await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      );

      expect(claims, hasLength(1), reason: 'gap cannot invent answer evidence');
      expect(claims.single.answerId, initial.answerId);
      expect(claims.single.retryCount, 1);
      expect(
        (await repository.loadGatewayRecovery('gateway-1'))!.historyGaps,
        hasLength(1),
      );
    },
  );

  test('a crash after replay claim never creates a third call', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final first = await _prepare(repository, messageId);
    await repository.finishPromptAnswerAttempt(
      first,
      const HermesPromptAnswerOutcome.unknown(),
    );
    final replay = (await repository.claimResumablePromptAnswers(
      gatewayId: 'gateway-1',
      deviceId: _deviceId,
      deviceGeneration: _generation,
    )).single;
    expect(replay.retryCount, 1);

    await repository.recoverInterruptedPromptAnswers();
    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
    final row = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(row.pendingState, HermesStoredPromptPendingState.submitUnknown);
    expect(row.pendingRetryCount, 1);
    expect(row.pendingHadAmbiguousAttempt, isTrue);
  });

  test(
    'late exact acceptance clears only its identity behind newer E3',
    () async {
      final messageId = await _seedOpenPrompt(repository, db);
      final attempt = await _prepare(repository, messageId);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 3,
        events: [
          _event(
            sequence: 2,
            eventId: 'event-2',
            state: HermesPromptState.submitted,
            selectedOptionId: 'once',
          ),
          _event(
            sequence: 3,
            eventId: 'event-3',
            state: HermesPromptState.acknowledged,
            selectedOptionId: 'once',
          ),
        ],
      );
      await repository.finishPromptAnswerAttempt(
        attempt,
        const HermesPromptAnswerOutcome.unknown(),
      );
      final replay = (await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      )).single;

      expect(
        await repository.finishPromptAnswerAttempt(
          attempt,
          const HermesPromptAnswerOutcome.accepted(
            eventId: 'event-2',
            sequence: 2,
          ),
        ),
        isTrue,
      );
      final row = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(row.appliedEventId, 'event-3');
      expect(row.serverState, HermesStoredPromptState.acknowledged);
      expect(row.selectedOptionId, 'once');
      expect(row.pendingAnswerId, isNull);
      expect(
        await repository.finishPromptAnswerAttempt(
          replay,
          const HermesPromptAnswerOutcome.unknown(),
        ),
        isFalse,
      );
    },
  );

  test('same option from another answer never credits this device', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final attempt = await _prepare(repository, messageId);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 2,
      events: [
        _event(
          sequence: 2,
          eventId: 'foreign-event',
          state: HermesPromptState.submitted,
          selectedOptionId: 'once',
        ),
      ],
    );

    final afterEdit = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(afterEdit.pendingAnswerId, attempt.answerId);
    expect(afterEdit.pendingState, HermesStoredPromptPendingState.sending);
    final foreign = HermesPromptAnswerAttempt(
      target: attempt.target,
      answerId: '33333333-3333-4333-8333-333333333333',
      optionId: attempt.optionId,
      deviceId: attempt.deviceId,
      deviceGeneration: attempt.deviceGeneration,
      attemptFence: attempt.attemptFence,
      retryCount: attempt.retryCount,
      hadAmbiguousAttempt: false,
      claimed: true,
    );
    expect(
      await repository.finishPromptAnswerAttempt(
        foreign,
        const HermesPromptAnswerOutcome.accepted(
          eventId: 'foreign-event',
          sequence: 2,
        ),
      ),
      isFalse,
    );
    expect(
      (await db.select(db.hermesMessagePromptStates).getSingle())
          .pendingAnswerId,
      attempt.answerId,
    );
  });

  test('restore quarantine blocks fresh and replay claims', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    final attempt = await _prepare(repository, messageId);
    await repository.finishPromptAnswerAttempt(
      attempt,
      const HermesPromptAnswerOutcome.unknown(),
    );
    final binding = await db.select(db.hermesMessageBindings).getSingle();
    await db.customStatement(
      'UPDATE hermes_message_prompt_states '
      'SET restore_quarantined = 1 WHERE message_binding_id = ?',
      [binding.id],
    );

    await expectLater(
      repository.preparePromptAnswer(
        target: await repository.loadPromptAnswerTarget(messageId),
        optionId: 'once',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      throwsA(isA<HermesMessengerException>()),
    );
    expect(
      await repository.claimResumablePromptAnswers(
        gatewayId: 'gateway-1',
        deviceId: _deviceId,
        deviceGeneration: _generation,
      ),
      isEmpty,
    );
  });

  test('prompt sidecar cascades with its message binding', () async {
    final messageId = await _seedOpenPrompt(repository, db);
    await (db.delete(
      db.messages,
    )..where((message) => message.id.equals(messageId))).go();
    expect(await db.select(db.hermesMessagePromptStates).get(), isEmpty);
    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
  });
}

Future<HermesPromptAnswerAttempt> _prepare(
  DriftHermesMessengerRepository repository,
  int messageId,
) async {
  final target = await repository.loadPromptAnswerTarget(messageId);
  return repository.preparePromptAnswer(
    target: target,
    optionId: 'once',
    deviceId: _deviceId,
    deviceGeneration: _generation,
  );
}

Future<int> _seedOpenPrompt(
  DriftHermesMessengerRepository repository,
  AppDatabase db,
) async {
  await _prepareGateway(repository);
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-1',
    nextCursor: 1,
    events: [
      _event(sequence: 1, eventId: 'event-1', state: HermesPromptState.open),
    ],
  );
  return (await db.select(db.messages).getSingle()).id;
}

Future<int> _prepareGateway(DriftHermesMessengerRepository repository) async {
  final binding = await repository.bindChannel(
    gatewayId: 'gateway-1',
    localDeviceId: _deviceId,
    channelId: 'channel-1',
    displayName: 'Helper',
  );
  await repository.adoptRecipient(
    const HermesRecipientAdoption(
      gatewayId: 'gateway-1',
      registeredRecipientId: _deviceId,
      registeredDeviceGeneration: _generation,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: _deviceId,
        deviceGeneration: null,
      ),
    ),
  );
  await repository.applyTopologySnapshot(
    const HermesTopologySnapshot(
      localDeviceId: _deviceId,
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
  return binding.conversationId;
}

HermesRemoteEvent _event({
  required int sequence,
  required String eventId,
  required HermesPromptState state,
  String? selectedOptionId,
  String? promptVersion,
  bool? multiSelect,
  String body = 'Allow this action?',
}) => HermesRemoteEvent(
  kind: sequence == 1
      ? HermesRemoteEventKind.message
      : HermesRemoteEventKind.edit,
  channelId: 'channel-1',
  eventId: eventId,
  relayMessageId: 'prompt-message-1',
  sequence: sequence,
  direction: HermesMessageDirection.inbound,
  text: body,
  createdAt: DateTime.utc(2026, 9, 9, 12, 0, sequence),
  prompt: HermesPrompt(
    body: body,
    promptVersion: promptVersion,
    multiSelect: multiSelect,
    promptId: 'abcdef.12345678',
    kind: multiSelect == null
        ? HermesPromptKind.approval
        : HermesPromptKind.clarify,
    options: multiSelect != null
        ? const [
            HermesPromptOption(id: 'c0', label: 'Blue'),
            HermesPromptOption(id: 'c1', label: 'Green'),
            HermesPromptOption(
              id: 'other',
              label: '✏️ Other (type your answer)',
            ),
          ]
        : const [
            HermesPromptOption(
              id: 'once',
              label: 'Allow Once',
              style: HermesPromptOptionStyle.primary,
            ),
            HermesPromptOption(
              id: 'deny',
              label: 'Deny',
              style: HermesPromptOptionStyle.danger,
            ),
          ],
    state: state,
    ownerEvidence: HermesPromptOwnerEvidence.matching,
    selectedOptionId: selectedOptionId,
  ),
);
