// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart'
    show ConversationsCompanion, Message, MessagesCompanion;
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_unread_divider.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

Finder _divider() => find.byType(HermesUnreadDivider);

const _answer = 'Final answer from Hermes after thinking';

/// Relay time of the fixture's message [index]; the tail is index 24.
DateTime _fixtureAt(int index) =>
    DateTime.utc(2026, 1, 2).add(Duration(minutes: index));

Future<void> _deliver(
  HermesRichTestFixture fixture,
  int sequence,
  String text, {
  bool edit = false,
}) => fixture.repository.applyRemoteEventBatch(
  gatewayId: 'rich-gateway',
  nextCursor: sequence,
  events: [
    HermesRemoteEvent(
      kind: edit ? HermesRemoteEventKind.edit : HermesRemoteEventKind.message,
      channelId: 'rich-channel',
      eventId: 'draft-event-$sequence',
      relayMessageId: 'draft-message',
      sequence: sequence,
      direction: HermesMessageDirection.inbound,
      text: text,
      createdAt: _fixtureAt(sequence - 1),
    ),
  ],
);

/// The draft after the fixture tail (index 24 is sequence 25), its answer.
Future<void> _draft(HermesRichTestFixture f) => _deliver(f, 26, '💬 Thinking');
Future<void> _answerDraft(HermesRichTestFixture f) =>
    _deliver(f, 27, _answer, edit: true);

const _shownAnswer = 'Earlier answer shown before the draft';

/// One batch: an answer at 100 ms of a second, then a separate draft
/// [draftMs] after that second began. [_answerPairDraft] edits that draft.
Future<void> _deliverAnswerAndDraft(HermesRichTestFixture f, int draftMs) =>
    f.repository.applyRemoteEventBatch(
      gatewayId: 'rich-gateway',
      nextCursor: 27,
      events: [
        for (final (sequence, relayId, text, ms) in [
          (26, 'shown-answer', _shownAnswer, 100),
          (27, 'draft-message', '💬 Thinking', draftMs),
        ])
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'rich-channel',
            eventId: 'draft-event-$sequence',
            relayMessageId: relayId,
            sequence: sequence,
            direction: HermesMessageDirection.inbound,
            text: text,
            createdAt: _fixtureAt(25).add(Duration(milliseconds: ms)),
          ),
      ],
    );
Future<void> _answerPairDraft(HermesRichTestFixture f) =>
    _deliver(f, 28, _answer, edit: true);

Future<void> _seedReadMark(HermesRichTestFixture fixture, DateTime at) =>
    (fixture.db.update(fixture.db.conversations)
          ..where((row) => row.id.equals(fixture.conversation.id)))
        .write(ConversationsCompanion(lastReadAt: Value(at)));

/// Settles the fixture's two queued prompts, so the draft ends the transcript
/// with no prompt still sending.
Future<void> _settleQueuedPrompts(HermesRichTestFixture fixture) =>
    (fixture.db.update(fixture.db.messages)..where(
          (row) =>
              row.id.isIn([fixture.queuedMessageId, fixture.failedMessageId]),
        ))
        .write(const MessagesCompanion(status: Value(MessageStatus.sent)));

Future<bool> _unread(HermesRichTestFixture fixture) async {
  final container = ProviderContainer(
    overrides: [databaseProvider.overrideWithValue(fixture.db)],
  );
  addTearDown(container.dispose);
  return (await container
          .read(conversationUnreadReaderProvider)
          .watchUnseenHermesConversationIds()
          .first)
      .contains(fixture.conversation.id);
}

Future<void> _open(WidgetTester tester, HermesRichTestFixture fixture) async {
  await tester.pumpWidget(
    hermesRichApp(fixture, fixture.repository, fixture.repository),
  );
  await tester.pumpAndSettle();
}

Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

final DateTime _since = DateTime(2026, 9, 18, 10, 30);

/// A row [minute]s after [_since]; row 1 is the read history.
Message _bot(
  int id,
  int minute,
  String content, {
  bool? eligible,
  MessageRole role = MessageRole.assistant,
}) => buildTestMessage(
  id: id,
  role: role,
  createdAt: _since.add(Duration(minutes: minute)),
  content: content,
).copyWith(hermesUnreadEligible: Value(eligible));

Message _readRow() => _bot(1, -5, 'Read');

/// The one divider sits between [above] and [below].
void _expectDividerBetween(WidgetTester tester, Finder above, Finder below) {
  expect(_divider(), findsOneWidget);
  expect(
    tester.getBottomLeft(above).dy,
    lessThanOrEqualTo(tester.getTopLeft(_divider()).dy),
  );
  expect(
    tester.getBottomLeft(_divider()).dy,
    lessThanOrEqualTo(tester.getTopLeft(below).dy),
  );
}

Widget _history(List<Message> messages, HermesMessageHistoryController c) =>
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesMessageHistory(
          messages: messages,
          controller: c,
          unreadSince: _since,
        ),
      ),
    );

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(
    () => initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    ),
  );

  for (final sending in [true, false]) {
    testWidgets('W1 an answer to a draft the reader left becomes unread once '
        '(${sending ? 'a prompt still sending' : 'every prompt delivered'})', (
      tester,
    ) async {
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      if (!sending) await _settleQueuedPrompts(fixture);
      await _seedReadMark(fixture, _fixtureAt(24));

      await _open(tester, fixture);
      await _draft(fixture);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(_divider(), findsNothing);
      await _disposeScreen(tester);

      await _answerDraft(fixture);
      expect(await _unread(fixture), isTrue);

      await _open(tester, fixture);
      final answer = find.text(_answer);
      // Directly above the answer: below the previous transcript row.
      _expectDividerBetween(
        tester,
        find.textContaining(
          'Reply with authoritative metadata',
          skipOffstage: false,
        ),
        answer,
      );
      // The opening shows the divider and the answer on screen.
      final viewport = tester.getRect(find.byType(HermesMessageHistory));
      expect(viewport.contains(tester.getCenter(_divider())), isTrue);
      expect(viewport.contains(tester.getCenter(answer)), isTrue);
      await _disposeScreen(tester);
      expect(await _unread(fixture), isFalse);
    });
  }

  // Prompts are delivered before visit 1, before visit 2, or never.
  for (final deliveredBefore in [1, 2, null]) {
    for (final draftMs in [700, 1700]) {
      testWidgets('W8 a read answer, then a separate draft at $draftMs ms '
          '(prompts delivered before visit: ${deliveredBefore ?? 'never'})', (
        tester,
      ) async {
        final fixture = await HermesRichTestFixture.create();
        addTearDown(fixture.dispose);
        await _seedReadMark(fixture, _fixtureAt(24));
        await _deliverAnswerAndDraft(fixture, draftMs);
        final tail = find.textContaining(
          'Reply with authoritative metadata',
          skipOffstage: false,
        );
        final shown = find.text(_shownAnswer);

        var unread = true;
        for (var visit = 1; visit <= 3; visit++) {
          if (visit == deliveredBefore) await _settleQueuedPrompts(fixture);
          await _open(tester, fixture);
          if (unread) {
            _expectDividerBetween(tester, tail, shown);
          } else {
            expect(_divider(), findsNothing, reason: 'visit $visit');
          }
          await _disposeScreen(tester);
          // Limit: in one shared second the cursor cannot reach the shown
          // answer while an earlier prompt is still sending.
          unread =
              draftMs < 1000 &&
              (deliveredBefore == null || visit < deliveredBefore);
          expect(await _unread(fixture), unread, reason: 'after visit $visit');
        }

        await _answerPairDraft(fixture);
        expect(await _unread(fixture), isTrue);
        await _open(tester, fixture);
        final answer = find.text(_answer);
        final viewport = tester.getRect(find.byType(HermesMessageHistory));
        expect(viewport.contains(tester.getCenter(answer)), isTrue);
        if (draftMs > 1000) {
          _expectDividerBetween(tester, shown, answer);
        } else if (unread) {
          _expectDividerBetween(tester, tail, shown);
        } else {
          // As in W7, one second cannot be split: no divider at all.
          expect(_divider(), findsNothing);
        }
        await _disposeScreen(tester);
        expect(await _unread(fixture), isFalse);
      });
    }
  }

  testWidgets('W2 an abandoned draft never shows a divider or a dot', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    await _draft(fixture);

    for (var visit = 1; visit <= 3; visit++) {
      await _open(tester, fixture);
      expect(_divider(), findsNothing, reason: 'visit $visit');
      await _disposeScreen(tester);
      expect(await _unread(fixture), isFalse, reason: 'after visit $visit');
    }
  });

  testWidgets('W3 a draft answered while the reader watches gets no divider', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    await _seedReadMark(fixture, _fixtureAt(24));
    await _open(tester, fixture);
    expect(_divider(), findsNothing);

    Future<void> pumpFrames(String step) async {
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(_divider(), findsNothing, reason: '$step, frame $frame');
      }
    }

    await _draft(fixture);
    await pumpFrames('draft');
    await _answerDraft(fixture);
    await pumpFrames('answer');
    await tester.pumpAndSettle();
    expect(_divider(), findsNothing);
    expect(find.text(_answer), findsOneWidget);
    expect(await _unread(fixture), isFalse);
    await _disposeScreen(tester);
  });

  testWidgets('W4 progress before an answer: the divider is above the answer', (
    tester,
  ) async {
    await tester.pumpWidget(
      _history([
        _readRow(),
        _bot(2, 1, 'Asked', role: MessageRole.user),
        _bot(3, 2, '💬 Working', eligible: false),
        _bot(4, 3, 'The answer', eligible: true),
      ], HermesMessageHistoryController()),
    );
    await tester.pump();
    _expectDividerBetween(
      tester,
      find.text('💬 Working'),
      find.text('The answer'),
    );
  });

  testWidgets('W5 a lifecycle ack alone opens no divider', (tester) async {
    await tester.pumpWidget(
      _history([
        _readRow(),
        _bot(2, 1, '❌ Cancelled', eligible: false),
      ], HermesMessageHistoryController()),
    );
    await tester.pump();
    expect(_divider(), findsNothing);
  });

  testWidgets(
    'W6 a draft turning eligible during the visit keeps the divider',
    (tester) async {
      final controller = HermesMessageHistoryController();
      for (final (draft, eligible) in [
        ('💬 Draft A', false),
        ('Draft A answered', true),
      ]) {
        await tester.pumpWidget(
          _history([
            _readRow(),
            _bot(2, 1, draft, eligible: eligible),
            _bot(3, 2, 'Answer B', eligible: true),
          ], controller),
        );
        await tester.pump();
        _expectDividerBetween(tester, find.text(draft), find.text('Answer B'));
      }
    },
  );

  testWidgets(
    'limit: an answer in the unreadSince second gets no divider (W7)',
    (tester) async {
      // The dot does light for this answer: U1 in
      // hermes_draft_read_mark_test.dart leaves last_read_at in its second.
      await tester.pumpWidget(
        _history([
          _readRow(),
          _bot(2, 0, 'Answer in the same second', eligible: true),
        ], HermesMessageHistoryController()),
      );
      await tester.pump();
      expect(_divider(), findsNothing);
    },
  );
}
