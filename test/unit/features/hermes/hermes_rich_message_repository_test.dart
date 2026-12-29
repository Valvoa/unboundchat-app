// SPDX-License-Identifier: MIT
import 'dart:math';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../../helpers/test_database.dart';

const _recipient = '11111111-1111-4111-8111-111111111111';
const _generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int nextClientId;

  setUp(() {
    db = createTestDatabase();
    nextClientId = 0;
    repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-${++nextClientId}',
      now: () => DateTime.utc(2026, 9, 7, 12),
    );
  });

  tearDown(() => db.close());

  test(
    'base E2 then rich E2 clears present fields; older replay stays inert',
    () async {
      await _bind(repository);
      var recovery = await _adopt(repository);
      recovery = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 2,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              relayMessageId: 'relay-message',
              text: 'first text',
              metadata: _richMetadata(
                textFormat: HermesTextFormat.markdown,
                reply: const HermesMetadataField<String>.present(
                  'older-target',
                ),
                reactions:
                    const HermesMetadataField<List<HermesReaction>>.present([
                      HermesReaction(
                        actor: HermesReactionActor.hermes,
                        emoji: '✅',
                      ),
                    ]),
              ),
            ),
            _event(
              sequence: 2,
              eventId: 'event-2',
              relayMessageId: 'relay-message',
              text: 'edited text',
              kind: HermesRemoteEventKind.edit,
              metadata: _baseMetadata,
            ),
          ],
        ),
      );

      var sidecar = await db.select(db.hermesMessageRichStates).getSingle();
      expect(sidecar.appliedEventId, 'event-2');
      expect(sidecar.appliedSequence, 2);
      expect(sidecar.textFormat, HermesTextFormat.plain);
      expect(sidecar.replyToRelayMessageId, 'older-target');
      expect(sidecar.reactionsJson, '[{"actor":"hermes","emoji":"✅"}]');

      recovery = await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 1,
          nextCursor: 2,
          events: [
            _event(
              sequence: 2,
              eventId: 'event-2',
              relayMessageId: 'relay-message',
              text: 'edited text',
              kind: HermesRemoteEventKind.edit,
              metadata: _richMetadata(
                textFormat: HermesTextFormat.markdown,
                reply: const HermesMetadataField<String>.present(null),
                reactions:
                    const HermesMetadataField<List<HermesReaction>>.present([]),
              ),
            ),
          ],
        ),
      );

      sidecar = await db.select(db.hermesMessageRichStates).getSingle();
      expect(sidecar.appliedEventId, 'event-2');
      expect(sidecar.textFormat, HermesTextFormat.markdown);
      expect(sidecar.replyToRelayMessageId, isNull);
      expect(sidecar.reactionsJson, '[]');

      await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: recovery.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              sequence: 1,
              eventId: 'event-1',
              relayMessageId: 'relay-message',
              text: 'first text',
              metadata: _richMetadata(
                textFormat: HermesTextFormat.plain,
                reply: const HermesMetadataField<String>.present(
                  'must-not-return',
                ),
                reactions:
                    const HermesMetadataField<List<HermesReaction>>.present([
                      HermesReaction(
                        actor: HermesReactionActor.hermes,
                        emoji: '❌',
                      ),
                    ]),
              ),
            ),
          ],
        ),
      );

      sidecar = await db.select(db.hermesMessageRichStates).getSingle();
      final message = await db.select(db.messages).getSingle();
      expect(sidecar.appliedEventId, 'event-2');
      expect(sidecar.appliedSequence, 2);
      expect(sidecar.replyToRelayMessageId, isNull);
      expect(sidecar.reactionsJson, '[]');
      expect(message.content, 'edited text');
    },
  );

  test(
    'same-event long enrichment keeps Markdown before a later plain edit',
    () async {
      final binding = await _bind(repository);
      final full = '# Heading\n\n'.padRight(9000, 'x');
      final limited = hermesLimitedTextProjection(full);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            sequence: 1,
            eventId: 'same-long-event',
            relayMessageId: 'same-long-message',
            text: limited,
            metadata: _richMetadata(textFormat: HermesTextFormat.markdown),
          ),
        ],
      );

      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            sequence: 1,
            eventId: 'same-long-event',
            relayMessageId: 'same-long-message',
            text: full,
            metadata: _longTextReactionMetadata,
          ),
        ],
      );

      var message =
          (await repository
                  .watchRichConversationMessages(binding.conversationId)
                  .first)
              .single;
      expect(message.message.content, full);
      expect(message.textFormat, HermesTextFormat.markdown);
      expect(message.reactions.single.emoji, '✅');

      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            sequence: 2,
            eventId: 'later-plain-edit',
            relayMessageId: 'same-long-message',
            text: 'later plain edit',
            kind: HermesRemoteEventKind.edit,
            metadata: _longTextReactionMetadata,
          ),
        ],
      );

      message =
          (await repository
                  .watchRichConversationMessages(binding.conversationId)
                  .first)
              .single;
      expect(message.message.content, 'later plain edit');
      expect(message.textFormat, HermesTextFormat.plain);
    },
  );

  test('legacy JSON-looking fallback stays literal with no sidecar', () async {
    final binding = await _bind(repository);
    const literal = '{"textFormat":"markdown","reactions":[]}';
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          sequence: 1,
          eventId: 'legacy-event',
          relayMessageId: 'legacy-message',
          text: literal,
        ),
      ],
    );

    final projected = await repository
        .watchRichConversationMessages(binding.conversationId)
        .first;
    expect(projected.single.message.content, literal);
    expect(projected.single.textFormat, HermesTextFormat.plain);
    expect(projected.single.reactions, isEmpty);
    expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
  });

  test('reply target survives claim, retry, and new-id send again', () async {
    final binding = await _bind(repository);
    await _makeAvailable(repository);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          sequence: 1,
          eventId: 'target-event',
          relayMessageId: 'target-relay-id',
          text: 'saved target',
        ),
      ],
    );
    final target = await db.select(db.messages).getSingle();
    final queued = await repository.queueReply(
      conversationId: binding.conversationId,
      targetLocalMessageId: target.id,
      text: 'reply text',
    );

    var claim = await repository.claimEligibleOutboxAttempts('gateway-1');
    expect(claim.attempts.single.replyToRelayMessageId, 'target-relay-id');
    await repository.finishOutboxAttempt(
      claim.attempts.single,
      const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.remoteRejected,
      ),
    );
    await repository.retryMessage(queued.localMessageId);
    claim = await repository.claimEligibleOutboxAttempts('gateway-1');
    expect(claim.attempts.single.replyToRelayMessageId, 'target-relay-id');

    await (db.update(
      db.hermesOutboxItems,
    )..where((table) => table.id.equals(claim.attempts.single.outboxId))).write(
      const HermesOutboxItemsCompanion(
        state: Value(HermesOutboxState.needsReview),
        reasonCode: Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );
    final sentAgain = await repository.sendMessageAgainAsNew(
      queued.localMessageId,
    );
    final newBinding = (await db.select(db.hermesMessageBindings).get())
        .singleWhere((row) => row.localMessageId == sentAgain.localMessageId);
    final newSidecar =
        await (db.select(db.hermesMessageRichStates)
              ..where((table) => table.messageBindingId.equals(newBinding.id)))
            .getSingle();
    expect(newSidecar.replyToRelayMessageId, 'target-relay-id');
    expect(sentAgain.clientMessageId, isNot(queued.clientMessageId));
  });

  test(
    'send again revalidates a reply target before creating a new ID',
    () async {
      final binding = await _bind(repository);
      await _makeAvailable(repository);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            sequence: 1,
            eventId: 'target-event',
            relayMessageId: 'target-relay-id',
            text: 'saved target',
          ),
        ],
      );
      final target = await db.select(db.messages).getSingle();
      final queued = await repository.queueReply(
        conversationId: binding.conversationId,
        targetLocalMessageId: target.id,
        text: 'reply text',
      );
      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      await (db.update(
        db.hermesOutboxItems,
      )..where((table) => table.id.equals(outbox.id))).write(
        const HermesOutboxItemsCompanion(
          state: Value(HermesOutboxState.needsReview),
          reasonCode: Value(HermesOutboxReasonCode.retryWindowExpired),
        ),
      );
      await (db.update(db.messages)
            ..where((table) => table.id.equals(target.id)))
          .write(const MessagesCompanion(isDeleted: Value(true)));
      final messageCount = (await db.select(db.messages).get()).length;
      final outboxCount = (await db.select(db.hermesOutboxItems).get()).length;

      await _expectFailure(
        repository.sendMessageAgainAsNew(queued.localMessageId),
        HermesMessengerFailure.replyTargetUnavailable,
      );

      expect(await db.select(db.messages).get(), hasLength(messageCount));
      expect(
        await db.select(db.hermesOutboxItems).get(),
        hasLength(outboxCount),
      );
    },
  );

  test(
    'unaccepted and foreign local targets never become plain sends',
    () async {
      final first = await _bind(repository);
      final localOnly = await repository.queueText(
        conversationId: first.conversationId,
        text: 'not relay bound yet',
      );
      await _expectFailure(
        repository.queueReply(
          conversationId: first.conversationId,
          targetLocalMessageId: localOnly.localMessageId,
          text: 'must fail',
        ),
        HermesMessengerFailure.replyTargetUnavailable,
      );

      final second = await _bind(
        repository,
        channelId: 'channel-2',
        displayName: 'Second',
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            sequence: 1,
            eventId: 'foreign-event',
            relayMessageId: 'foreign-message',
            channelId: 'channel-2',
            text: 'foreign target',
          ),
        ],
      );
      final foreignTarget = (await db.select(db.messages).get()).singleWhere(
        (message) => message.conversationId == second.conversationId,
      );
      await _expectFailure(
        repository.queueReply(
          conversationId: first.conversationId,
          targetLocalMessageId: foreignTarget.id,
          text: 'must remain scoped',
        ),
        HermesMessengerFailure.replyTargetUnavailable,
      );

      expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    },
  );

  test(
    'acceptance and later echo publish the minimal relay binding fact',
    () async {
      final binding = await _bind(repository);
      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'pending target',
      );
      final values = <List<HermesConversationMessage>>[];
      final subscription = repository
          .watchRichConversationMessages(binding.conversationId)
          .listen(values.add);
      addTearDown(subscription.cancel);
      await _eventually(() => values.isNotEmpty);
      expect(values.last.single.relayBinding, isNull);

      await repository.markOutboxItemAccepted(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        clientMessageId: queued.clientMessageId,
        relayMessageId: 'accepted-relay-id',
        eventId: 'accepted-event-id',
        sequence: 1,
      );
      await _eventually(
        () =>
            values.last.single.relayBinding?.relayMessageId ==
            'accepted-relay-id',
      );

      final echoed = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'echo-bound target',
      );
      await _eventually(() => values.last.length == 2);
      expect(
        values.last
            .singleWhere(
              (message) => message.message.id == echoed.localMessageId,
            )
            .relayBinding,
        isNull,
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            sequence: 2,
            eventId: 'echo-event-id',
            relayMessageId: echoed.clientMessageId,
            clientMessageId: echoed.clientMessageId,
            direction: HermesMessageDirection.outbound,
            text: 'echo-bound target',
          ),
        ],
      );
      await _eventually(
        () =>
            values.last
                .singleWhere(
                  (message) => message.message.id == echoed.localMessageId,
                )
                .relayBinding
                ?.relayMessageId ==
            echoed.clientMessageId,
      );
    },
  );

  test('a bounded window loads only the newest messages', () async {
    final binding = await _bind(repository);
    await _seedMessages(repository, count: 500);
    final all = await _orderedMessageIds(db);
    expect(all, hasLength(500));

    final values = <List<HermesConversationMessage>>[];
    final subscription = repository
        .watchRichConversationMessages(binding.conversationId, limit: 200)
        .listen(values.add);
    addTearDown(subscription.cancel);
    await _eventually(() => values.isNotEmpty);

    expect(values.last, hasLength(200));
    expect(_ids(values.last), all.sublist(300));
    expect(values.last.first.message.id, all[300]);
    expect(values.last.last.message.id, all[499]);

    await _seedMessages(repository, count: 1, firstSequence: 501);
    await _eventually(() => values.last.last.message.id != all[499]);
    final after = await _orderedMessageIds(db);
    expect(after, hasLength(501));
    expect(values.last, hasLength(200));
    expect(_ids(values.last), after.sublist(301));
  });

  test('growing the window keeps the previous window as a suffix', () async {
    final binding = await _bind(repository);
    await _seedMessages(repository, count: 500);
    final all = await _orderedMessageIds(db);

    final small = await repository
        .watchRichConversationMessages(binding.conversationId, limit: 200)
        .first;
    final grown = await repository
        .watchRichConversationMessages(binding.conversationId, limit: 400)
        .first;
    final full = await repository
        .watchRichConversationMessages(binding.conversationId)
        .first;

    expect(_ids(small), all.sublist(300));
    expect(_ids(grown), all.sublist(100));
    expect(_ids(grown).sublist(200), _ids(small));
    expect(_ids(full), all);
  });

  test('a reply target outside the window still resolves', () async {
    final binding = await _bind(repository);
    await _seedMessages(
      repository,
      count: 500,
      replyToRelayMessageIdOnLast: 'seed-relay-channel-1-1',
    );
    final all = await _orderedMessageIds(db);

    final window = await repository
        .watchRichConversationMessages(binding.conversationId, limit: 10)
        .first;

    expect(window, hasLength(10));
    expect(_ids(window), isNot(contains(all.first)));
    final newest = window.last;
    expect(newest.message.id, all.last);
    expect(newest.reply?.relayMessageId, 'seed-relay-channel-1-1');
    expect(newest.reply?.targetMessage?.id, all.first);
  });

  test('a limit still excludes deleted and foreign rows', () async {
    final first = await _bind(repository);
    final second = await _bind(
      repository,
      channelId: 'channel-2',
      displayName: 'Second',
    );
    await _seedMessages(repository, count: 5);
    await _seedMessages(
      repository,
      count: 5,
      channelId: 'channel-2',
      firstSequence: 6,
    );
    final mine = await _orderedMessageIds(
      db,
      conversationId: first.conversationId,
    );
    final theirs = await _orderedMessageIds(
      db,
      conversationId: second.conversationId,
    );
    await (db.update(db.messages)..where((t) => t.id.equals(mine.last))).write(
      const MessagesCompanion(isDeleted: Value(true)),
    );

    final window = await repository
        .watchRichConversationMessages(first.conversationId, limit: 5)
        .first;
    expect(_ids(window), mine.sublist(0, 4));
    final other = await repository
        .watchRichConversationMessages(second.conversationId, limit: 5)
        .first;
    expect(_ids(other), theirs);
  });

  test('reaction-only sidecar writes notify without adding messages', () async {
    final binding = await _bind(repository);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          sequence: 1,
          eventId: 'rich-event',
          relayMessageId: 'rich-message',
          text: 'same text',
          metadata: _richMetadata(
            reactions: const HermesMetadataField<List<HermesReaction>>.present(
              [],
            ),
          ),
        ),
      ],
    );
    final values = <List<HermesConversationMessage>>[];
    final subscription = repository
        .watchRichConversationMessages(binding.conversationId)
        .listen(values.add);
    addTearDown(subscription.cancel);
    await _eventually(() => values.isNotEmpty);

    await db
        .update(db.hermesMessageRichStates)
        .write(
          const HermesMessageRichStatesCompanion(
            reactionsJson: Value('[{"actor":"hermes","emoji":"✅"}]'),
          ),
        );
    await _eventually(() => values.last.single.reactions.isNotEmpty);

    expect(values.last.single.reactions.single.emoji, '✅');
    expect(await db.select(db.messages).get(), hasLength(1));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  group('relay-clock transcript ordering', () {
    test(
      'a device clock 5 minutes ahead does not move the user message',
      () async {
        final binding = await _bind(repository);
        final skewed = _repositoryAt(db, DateTime.utc(2026, 9, 7, 12, 5));
        final queued = await skewed.queueText(
          conversationId: binding.conversationId,
          text: 'sent from a fast phone',
        );

        await _applyOrderingBatch(
          repository,
          clientMessageId: queued.clientMessageId,
          text: 'sent from a fast phone',
        );

        final ordered = await repository
            .watchRichConversationMessages(binding.conversationId)
            .first;
        expect(
          ordered.map((entry) => entry.message.content).toList(growable: false),
          ['before', 'sent from a fast phone', 'after'],
        );
      },
    );

    test(
      'a device clock 5 minutes behind does not move the user message',
      () async {
        final binding = await _bind(repository);
        final skewed = _repositoryAt(db, DateTime.utc(2026, 9, 7, 11, 55));
        final queued = await skewed.queueText(
          conversationId: binding.conversationId,
          text: 'sent from a slow phone',
        );

        await _applyOrderingBatch(
          repository,
          clientMessageId: queued.clientMessageId,
          text: 'sent from a slow phone',
        );

        final ordered = await repository
            .watchRichConversationMessages(binding.conversationId)
            .first;
        expect(
          ordered.map((entry) => entry.message.content).toList(growable: false),
          ['before', 'sent from a slow phone', 'after'],
        );
      },
    );

    test('an un-acknowledged local message stays at the bottom', () async {
      final binding = await _bind(repository);
      await _seedMessages(repository, count: 3);
      final pending = await _repositoryAt(
        db,
        DateTime.utc(2026, 9, 7, 12, 1),
      ).queueText(conversationId: binding.conversationId, text: 'still local');

      final ordered = await repository
          .watchRichConversationMessages(binding.conversationId)
          .first;
      expect(ordered, hasLength(4));
      expect(ordered.last.message.id, pending.localMessageId);
      expect(
        await db
            .select(db.hermesMessageBindings)
            .get()
            .then(
              (rows) => rows
                  .singleWhere(
                    (row) => row.localMessageId == pending.localMessageId,
                  )
                  .relayCreatedAtMs,
            ),
        isNull,
      );
    });

    test(
      'messages sharing a relay millisecond fall back to sequence',
      () async {
        final binding = await _bind(repository);
        // Queued first, so the local row has the LOWER message id while the
        // relay gives it the HIGHER sequence: only the sequence key can order
        // this pair, and only in the direction asserted below.
        final queued = await repository.queueText(
          conversationId: binding.conversationId,
          text: 'lower id, higher sequence',
        );
        final sameInstant = DateTime.utc(2026, 9, 7, 12, 0, 30);
        await repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 2,
          events: [
            _event(
              sequence: 1,
              eventId: 'tie-inbound',
              relayMessageId: 'tie-inbound-relay',
              text: 'higher id, lower sequence',
              createdAt: sameInstant,
            ),
            _event(
              sequence: 2,
              eventId: 'tie-outbound',
              relayMessageId: 'tie-outbound-relay',
              clientMessageId: queued.clientMessageId,
              direction: HermesMessageDirection.outbound,
              text: 'lower id, higher sequence',
              createdAt: sameInstant,
            ),
          ],
        );

        final ordered = await repository
            .watchRichConversationMessages(binding.conversationId)
            .first;
        expect(
          ordered.map((entry) => entry.message.content).toList(growable: false),
          ['higher id, lower sequence', 'lower id, higher sequence'],
        );
        expect(ordered.first.message.id, greaterThan(ordered.last.message.id));
      },
    );

    test(
      'every window is exactly the tail of the unbounded transcript',
      () async {
        final binding = await _bind(repository);
        final random = Random(20260918);
        final base = DateTime.utc(2026, 9, 7, 12);
        var sequence = 0;
        for (var round = 0; round < 24; round++) {
          // Relay stamps drawn from a small, repeating pool so ties are common
          // and the sequence/id tiebreakers actually carry the order.
          final relayAt = base.add(Duration(seconds: random.nextInt(8)));
          if (random.nextBool()) {
            final queued =
                await _repositoryAt(
                  db,
                  // A device clock that wanders either side of the relay clock.
                  base.add(Duration(seconds: random.nextInt(600) - 300)),
                ).queueText(
                  conversationId: binding.conversationId,
                  text: 'q$round',
                );
            sequence++;
            await repository.applyRemoteEventBatch(
              gatewayId: 'gateway-1',
              nextCursor: sequence,
              events: [
                _event(
                  sequence: sequence,
                  eventId: 'prop-event-$sequence',
                  relayMessageId: 'prop-relay-$sequence',
                  clientMessageId: queued.clientMessageId,
                  direction: HermesMessageDirection.outbound,
                  text: 'q$round',
                  createdAt: relayAt,
                ),
              ],
            );
          } else {
            sequence++;
            await repository.applyRemoteEventBatch(
              gatewayId: 'gateway-1',
              nextCursor: sequence,
              events: [
                _event(
                  sequence: sequence,
                  eventId: 'prop-event-$sequence',
                  relayMessageId: 'prop-relay-$sequence',
                  text: 'i$round',
                  createdAt: relayAt,
                ),
              ],
            );
          }
        }
        // Never-acknowledged local messages, which have neither relay key.
        // Their device stamps land exactly on relay stamps already in use, so
        // `sequence IS NULL` is the key that separates them — and the DESC
        // branch has to invert that key too, or the window stops being the
        // tail.
        for (var extra = 0; extra < 2; extra++) {
          await _repositoryAt(
            db,
            base.add(Duration(seconds: 3 + extra * 3)),
          ).queueText(conversationId: binding.conversationId, text: 'p$extra');
        }

        final unbounded = _ids(
          await repository
              .watchRichConversationMessages(binding.conversationId)
              .first,
        );
        expect(unbounded, hasLength(26));
        for (final window in const [1, 2, 5, 13, 25, 26, 40]) {
          final windowed = _ids(
            await repository
                .watchRichConversationMessages(
                  binding.conversationId,
                  limit: window,
                )
                .first,
          );
          expect(
            windowed,
            unbounded.sublist(
              window >= unbounded.length ? 0 : unbounded.length - window,
            ),
            reason: 'window $window must equal the tail of the transcript',
          );
        }
      },
    );
  });
}

const _baseMetadata = HermesRichEventMetadata(
  version: 1,
  textFormat: HermesTextFormat.plain,
);

const _longTextReactionMetadata = HermesRichEventMetadata(
  version: 2,
  textFormat: HermesTextFormat.plain,
  reactions: HermesMetadataField<List<HermesReaction>>.present([
    HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
  ]),
);

HermesRichEventMetadata _richMetadata({
  HermesTextFormat textFormat = HermesTextFormat.plain,
  HermesMetadataField<String> reply =
      const HermesMetadataField<String>.absent(),
  HermesMetadataField<List<HermesReaction>> reactions =
      const HermesMetadataField<List<HermesReaction>>.absent(),
}) => HermesRichEventMetadata(
  version: 2,
  textFormat: textFormat,
  replyToRelayMessageId: reply,
  reactions: reactions,
);

HermesRemoteEvent _event({
  required int sequence,
  required String eventId,
  required String relayMessageId,
  required String text,
  String channelId = 'channel-1',
  HermesRemoteEventKind kind = HermesRemoteEventKind.message,
  String? clientMessageId,
  HermesMessageDirection direction = HermesMessageDirection.inbound,
  HermesRichEventMetadata? metadata,
  DateTime? createdAt,
}) => HermesRemoteEvent(
  kind: kind,
  channelId: channelId,
  eventId: eventId,
  relayMessageId: relayMessageId,
  clientMessageId: clientMessageId,
  sequence: sequence,
  direction: direction,
  text: text,
  createdAt: createdAt ?? DateTime.utc(2026, 9, 7, 12, 0, sequence),
  metadata: metadata,
);

Future<HermesConversationBinding> _bind(
  DriftHermesMessengerRepository repository, {
  String channelId = 'channel-1',
  String displayName = 'Helper',
}) => repository.bindChannel(
  gatewayId: 'gateway-1',
  localDeviceId: _recipient,
  channelId: channelId,
  displayName: displayName,
);

Future<HermesGatewayRecoverySnapshot> _adopt(
  DriftHermesMessengerRepository repository,
) => repository.adoptRecipient(
  const HermesRecipientAdoption(
    gatewayId: 'gateway-1',
    registeredRecipientId: _recipient,
    registeredDeviceGeneration: _generation,
    protocol: HermesRecipientProtocol.version2,
    expectedStoredEpoch: HermesStoredRecipientEpoch(
      recipientId: _recipient,
      deviceGeneration: null,
    ),
  ),
);

Future<void> _makeAvailable(DriftHermesMessengerRepository repository) =>
    repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: _recipient,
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

Future<void> _expectFailure<T>(
  Future<T> future,
  HermesMessengerFailure failure,
) => expectLater(
  future,
  throwsA(
    isA<HermesMessengerException>().having(
      (error) => error.reason,
      'reason',
      failure,
    ),
  ),
);

List<int> _ids(List<HermesConversationMessage> entries) =>
    entries.map((entry) => entry.message.id).toList(growable: false);

Future<List<int>> _orderedMessageIds(
  AppDatabase db, {
  int? conversationId,
}) async {
  final query = db.select(db.messages)
    ..orderBy([
      (table) => OrderingTerm.asc(table.createdAt),
      (table) => OrderingTerm.asc(table.id),
    ]);
  if (conversationId != null) {
    query.where((table) => table.conversationId.equals(conversationId));
  }
  return (await query.get()).map((row) => row.id).toList(growable: false);
}

/// Seeds [count] inbound relay messages in one channel, oldest first.
///
/// [replyToRelayMessageIdOnLast] makes the newest seeded message a reply, so
/// a test can prove the in-join reply lookup reaches outside the window.
Future<void> _seedMessages(
  DriftHermesMessengerRepository repository, {
  required int count,
  int firstSequence = 1,
  String channelId = 'channel-1',
  String? replyToRelayMessageIdOnLast,
}) async {
  final events = <HermesRemoteEvent>[
    for (var index = 0; index < count; index++)
      _event(
        sequence: firstSequence + index,
        eventId: 'seed-event-$channelId-${firstSequence + index}',
        relayMessageId: 'seed-relay-$channelId-${firstSequence + index}',
        channelId: channelId,
        text: 'seeded message ${firstSequence + index}',
        metadata: index == count - 1 && replyToRelayMessageIdOnLast != null
            ? _richMetadata(
                reply: HermesMetadataField<String>.present(
                  replyToRelayMessageIdOnLast,
                ),
              )
            : null,
      ),
  ];
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-1',
    nextCursor: firstSequence + count - 1,
    events: events,
  );
}

/// A second repository over the same database whose device clock reads [now].
DriftHermesMessengerRepository _repositoryAt(AppDatabase db, DateTime now) {
  var next = 0;
  return DriftHermesMessengerRepository(
    db,
    clientMessageIdGenerator: () =>
        'skewed-${now.millisecondsSinceEpoch}-${++next}',
    now: () => now,
  );
}

/// One Hermes message, then the relay's echo of [clientMessageId], then one
/// more Hermes message — all on the relay clock, a minute after noon.
Future<void> _applyOrderingBatch(
  DriftHermesMessengerRepository repository, {
  required String clientMessageId,
  required String text,
}) => repository.applyRemoteEventBatch(
  gatewayId: 'gateway-1',
  nextCursor: 3,
  events: [
    _event(
      sequence: 1,
      eventId: 'order-before',
      relayMessageId: 'order-before-relay',
      text: 'before',
      createdAt: DateTime.utc(2026, 9, 7, 12, 1, 10),
    ),
    _event(
      sequence: 2,
      eventId: 'order-echo',
      relayMessageId: 'order-echo-relay',
      clientMessageId: clientMessageId,
      direction: HermesMessageDirection.outbound,
      text: text,
      createdAt: DateTime.utc(2026, 9, 7, 12, 1, 20),
    ),
    _event(
      sequence: 3,
      eventId: 'order-after',
      relayMessageId: 'order-after-relay',
      text: 'after',
      createdAt: DateTime.utc(2026, 9, 7, 12, 1, 30),
    ),
  ],
);

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}
