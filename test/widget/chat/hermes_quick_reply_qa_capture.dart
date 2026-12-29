// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

/// Explicit-run review capture of Hermes quick-reply buttons in the real chat.
///
/// Not a `_test.dart` file, so per-change test discovery never runs it. Run
/// it with `--dart-define=HERMES_QA_OUT=build/<dir>` to write one full-screen
/// PNG per state and theme plus a `manifest.json` into that directory. Every
/// press is a real tap; every send outcome is written through the real outbox.
///
/// Adding `--dart-define=HERMES_QA_QUOTE=true` also captures, per theme, the
/// sent answer and a second tap of the same button (`capture quote-` tests).
const _out = String.fromEnvironment('HERMES_QA_OUT');
const _quote = bool.fromEnvironment('HERMES_QA_QUOTE');
const _gateway = 'rich-gateway';
const _longRelayId = 'qa-card-long';
const _retainedRelayId = 'qa-card-retained';
const _scrubbedRelayId = 'qa-card-scrubbed';

/// Every card, oldest first.
const _allCards = [_longRelayId, _retainedRelayId, _scrubbedRelayId];

const _buttons =
    '```buttons\n'
    '[[{"text":"Plan A","send":"Go with plan A"},'
    '{"text":"Plan B","send":"Go with plan B"}]]\n'
    '```';
const _shortCard = 'Which plan should Hermes follow next?\n$_buttons';

// Well over 4,096 scalars, yet inside the 10,000 code units a received
// message may carry.
final _longCard = [
  for (var line = 1; line <= 70; line++)
    'Line $line of a long multi-line answer that keeps going so the card '
        'is far larger than one screen.',
  _buttons,
].join('\n');

final _cardTexts = {
  _longRelayId: _longCard,
  _retainedRelayId: _shortCard,
  _scrubbedRelayId: _shortCard,
};

/// One captured situation: which card is pressed and whether a relay runs.
typedef _QaState = ({String name, String relayId, bool relayRuns});

const List<_QaState> _states = [
  (name: 'retained', relayId: _retainedRelayId, relayRuns: true),
  (name: 'scrubbed', relayId: _scrubbedRelayId, relayRuns: true),
  (name: 'offline-queued', relayId: _retainedRelayId, relayRuns: false),
  (name: 'long', relayId: _longRelayId, relayRuns: true),
];

/// One quote situation: which cards exist and which one is pressed twice.
typedef _QuoteState = ({String name, List<String> cards, String relayId});

const List<_QuoteState> _quoteStates = [
  (name: 'single', cards: [_retainedRelayId], relayId: _retainedRelayId),
  // The retained card is the older of the two identical short cards.
  (name: 'twin', cards: _allCards, relayId: _retainedRelayId),
  (name: 'long', cards: _allCards, relayId: _longRelayId),
];

/// The open chat screen of one capture test.
typedef _QaChat = ({
  HermesRichTestFixture fixture,
  HeldHermesSendRepository repository,
  Map<String, int> cards,
  Set<int> before,
});

void main() {
  if (_out.isEmpty) {
    test('quick-reply capture requires HERMES_QA_OUT', () {}, skip: true);
    return;
  }
  final segments = _out.split('/');
  if (segments.length < 2 ||
      segments.first != 'build' ||
      segments.contains('..')) {
    test('HERMES_QA_OUT must be a directory under build/', () {
      fail('HERMES_QA_OUT=$_out is not under build/');
    });
    return;
  }

  final manifest = <String, Object?>{};
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(() async {
    await loadDesignGoldenFonts();
    // Captures start after the one-time disclosure was acknowledged.
    await initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    );
  });
  tearDownAll(() async {
    final file = File('$_out/manifest.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(manifest),
    );
  });

  for (final state in _states) {
    for (final brightness in Brightness.values) {
      final name = '${state.name}-${brightness.name}';
      testWidgets('capture $name', (tester) async {
        final chat = await _openChat(tester, brightness, _allCards);
        final fixture = chat.fixture;
        final repository = chat.repository;
        final cardId = chat.cards[state.relayId]!;

        final outcomes = await _press(
          tester,
          chat,
          _button(cardId),
          relayRuns: state.relayRuns,
        );
        expect(repository.sends, hasLength(1), reason: name);

        final after = await _messageIds(tester, fixture);
        final delivery = await tester.runAsync(
          () => fixture.repository
              .watchConversationDelivery(fixture.conversation.id)
              .first,
        );
        final png = await _capture(tester, '$name.png');
        manifest[name] = {
          'state': state.name,
          'brightness': brightness.name,
          'png': '$name.png',
          'pngBytes': png.lengthSync(),
          'cardRelayMessageId': state.relayId,
          'cardLocalMessageId': cardId,
          'relayRuns': state.relayRuns,
          'heldSends': [
            for (final send in repository.sends)
              {
                'targetLocalMessageId': send.targetLocalMessageId,
                'textLength': send.text.length,
              },
          ],
          'outcomes': outcomes,
          'deliveries': [
            for (final id in after.difference(chat.before))
              {
                'localMessageId': id,
                'status': delivery!.messages[id]?.status.name,
                'reasonCode': delivery.messages[id]?.reasonCode?.name,
              },
          ],
        };
        await disposeHermesScreen(tester);
      });
    }
  }

  if (!_quote) return;
  for (final state in _quoteStates) {
    for (final brightness in Brightness.values) {
      final name = 'quote-${state.name}-${brightness.name}';
      testWidgets('capture $name', (tester) async {
        final chat = await _openChat(tester, brightness, state.cards);
        final fixture = chat.fixture;
        final repository = chat.repository;
        final cardId = chat.cards[state.relayId]!;
        final button = _button(cardId);

        await _press(tester, chat, button, relayRuns: true);
        expect(repository.sends, hasLength(1), reason: name);
        final heldAfterFirstTap = repository.sends.length;
        // A deliberate second press of the same button, not a retry. Its
        // outcome is recorded, not asserted.
        await _press(tester, chat, button, relayRuns: true);
        final heldAfterSecondTap = repository.sends.length;

        final frames = <Map<String, Object?>>[];
        await _reveal(tester, button, 200);
        final card = await _capture(tester, '$name-card.png');
        frames.add({'png': '$name-card.png', 'pngBytes': card.lengthSync()});

        final messages = await tester.runAsync(
          () => fixture.repository
              .watchRichConversationMessages(fixture.conversation.id)
              .first,
        );
        final sent = [
          for (final entry in messages!)
            if (!chat.before.contains(entry.message.id) &&
                entry.message.role == MessageRole.user)
              entry,
        ];
        final delivery = await tester.runAsync(
          () => fixture.repository
              .watchConversationDelivery(fixture.conversation.id)
              .first,
        );
        final newestId = sent.last.message.id;
        final order = [for (final entry in messages) entry.message.id];
        final bubbleText = find
            .descendant(
              of: find.byKey(ValueKey('hermes-message-$newestId')),
              matching: find.byType(HermesRichMessageContent),
            )
            .first;

        // The fixture's fixed clock sorts a sent answer among older rows, so
        // scroll from the card toward wherever the row is. The list is
        // reversed: revealing the row puts the bubble's end at the bottom.
        final newer = order.indexOf(newestId) > order.indexOf(cardId);
        await _reveal(
          tester,
          find.byKey(ValueKey('hermes-message-frame-$newestId')),
          newer ? -200 : 200,
        );
        final sentPng = await _capture(tester, '$name-sent.png');
        frames.add({
          'png': '$name-sent.png',
          'pngBytes': sentPng.lengthSync(),
          'sentTextRect': _rect(tester.getRect(bubbleText)),
        });

        if (state.name == 'long') {
          await Scrollable.ensureVisible(
            tester.element(find.byKey(ValueKey('hermes-message-$newestId'))),
            alignment: 1,
          );
          await tester.pumpAndSettle();
          final top = await _capture(tester, '$name-sent-top.png');
          frames.add({
            'png': '$name-sent-top.png',
            'pngBytes': top.lengthSync(),
            'sentTextRect': _rect(tester.getRect(bubbleText)),
          });
        }

        manifest[name] = {
          'state': 'quote-${state.name}',
          'brightness': brightness.name,
          'cards': state.cards,
          'cardRelayMessageId': state.relayId,
          'cardLocalMessageId': cardId,
          'heldSendsAfterFirstTap': heldAfterFirstTap,
          'heldSendsAfterSecondTap': heldAfterSecondTap,
          'heldSends': [
            for (final send in repository.sends)
              {
                'targetLocalMessageId': send.targetLocalMessageId,
                'text': send.text,
                'textLength': send.text.length,
              },
          ],
          'userMessages': [
            for (final entry in sent)
              {
                'localMessageId': entry.message.id,
                'linkedReply': entry.reply != null,
                'textFormat': entry.textFormat.name,
                'contentLength': entry.message.content.length,
                'status': delivery!.messages[entry.message.id]?.status.name,
                'reasonCode':
                    delivery.messages[entry.message.id]?.reasonCode?.name,
              },
          ],
          'frames': frames,
        };
        await disposeHermesScreen(tester);
      });
    }
  }
}

/// Opens the real chat screen over [relayIds] cards in the mobile viewport.
Future<_QaChat> _openChat(
  WidgetTester tester,
  Brightness brightness,
  List<String> relayIds,
) async {
  prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
  PlatformUI.debugIsDesktopOverride = false;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  final fixture = await HermesRichTestFixture.create(
    tester: tester,
    transferReview: true,
  );
  addTearDown(fixture.dispose);
  final cards = await _ingestCards(fixture, relayIds);
  final before = await _messageIds(tester, fixture);
  final repository = HeldHermesSendRepository(fixture.repository);

  await tester.pumpWidget(
    hermesRichApp(
      fixture,
      repository,
      repository,
      theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
    ),
  );
  await tester.pumpAndSettle();
  await pumpHermesFrames(tester);
  return (
    fixture: fixture,
    repository: repository,
    cards: cards,
    before: before,
  );
}

Finder _button(int cardId) => find.byKey(ValueKey('hermes-button-$cardId-0-0'));

/// Scrolls the transcript by [delta] steps until [finder] is on screen.
Future<void> _reveal(WidgetTester tester, Finder finder, double delta) async {
  await tester.scrollUntilVisible(
    finder,
    delta,
    scrollable: find
        .descendant(
          of: find.byType(HermesMessageHistory),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
}

/// Taps [button] once, releases every send that tap held, and settles; with
/// [relayRuns] the relay then plays every claimable attempt.
Future<List<Map<String, Object?>>> _press(
  WidgetTester tester,
  _QaChat chat,
  Finder button, {
  required bool relayRuns,
}) async {
  await _reveal(tester, button, 200);
  final held = chat.repository.sends.length;
  await tester.tap(button);
  await settleHermesSend(tester);
  for (final send in chat.repository.sends.skip(held)) {
    send.release.complete();
  }
  await settleHermesSend(tester);
  await tester.pumpAndSettle();

  final outcomes = relayRuns
      ? await _runOutbox(tester, chat.fixture)
      : const <Map<String, Object?>>[];
  await settleHermesSend(tester);
  await tester.pumpAndSettle();
  return outcomes;
}

Map<String, double> _rect(Rect rect) => {
  'left': rect.left,
  'top': rect.top,
  'right': rect.right,
  'bottom': rect.bottom,
};

/// Ingests the [relayIds] button cards, oldest first, through the real remote
/// event path after the fixture's own transcript, and returns their local
/// message ids.
Future<Map<String, int>> _ingestCards(
  HermesRichTestFixture fixture,
  List<String> relayIds,
) async {
  final createdAt = DateTime.utc(2026, 1, 2, 1);
  final contents = {for (final id in relayIds) id: _cardTexts[id]!};
  final first = fixture.localIdsByRelayId.length + 1;
  final events = <HermesRemoteEvent>[
    for (final (index, entry) in contents.entries.indexed)
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: 'rich-channel',
        eventId: 'qa-event-${entry.key}',
        relayMessageId: entry.key,
        sequence: first + index,
        direction: HermesMessageDirection.inbound,
        text: entry.value,
        createdAt: createdAt.add(Duration(minutes: index)),
      ),
  ];
  await fixture.repository.applyRemoteEventBatch(
    gatewayId: _gateway,
    nextCursor: first + events.length - 1,
    events: events,
  );
  final messages = await fixture.repository
      .watchRichConversationMessages(fixture.conversation.id)
      .first;
  return {
    for (final entry in messages)
      if (entry.relayBinding?.relayMessageId case final relayId?
          when contents.containsKey(relayId))
        relayId: entry.message.id,
  };
}

Future<Set<int>> _messageIds(
  WidgetTester tester,
  HermesRichTestFixture fixture,
) async {
  final messages = await tester.runAsync(
    () => fixture.repository
        .watchRichConversationMessages(fixture.conversation.id)
        .first,
  );
  return {for (final entry in messages!) entry.message.id};
}

/// Plays the relay for every claimable attempt: a reply to the scrubbed card
/// gets the relay's reply-target refusal, as the outbox pump records it;
/// everything else is accepted. The loop ends when nothing is claimable.
Future<List<Map<String, Object?>>> _runOutbox(
  WidgetTester tester,
  HermesRichTestFixture fixture,
) async {
  final applied = <Map<String, Object?>>[];
  for (var pass = 0; pass < 8; pass++) {
    final batch = await tester.runAsync(
      () => fixture.repository.claimEligibleOutboxAttempts(_gateway),
    );
    if (batch!.attempts.isEmpty) break;
    for (final attempt in batch.attempts) {
      final refused = attempt.replyToRelayMessageId == _scrubbedRelayId;
      final outcome = refused
          ? const HermesOutboxOutcome.permanent(
              HermesOutboxReasonCode.replyTargetUnavailable,
            )
          : HermesOutboxOutcome.accepted(
              HermesOutboxAcceptance(
                relayMessageId: 'qa-accepted-${attempt.outboxId}',
                eventId: 'qa-accepted-event-${attempt.outboxId}',
                sequence: 1000 + attempt.outboxId,
              ),
            );
      final finished = await tester.runAsync(
        () => fixture.repository.finishOutboxAttempt(attempt, outcome),
      );
      applied.add({
        'localMessageId': attempt.localMessageId,
        'replyToRelayMessageId': attempt.replyToRelayMessageId,
        'outcome': outcome.kind.name,
        'reasonCode': outcome.reasonCode?.name,
        'finished': finished,
      });
    }
  }
  return applied;
}

/// Writes the whole rendered screen, not one widget, as a PNG under [_out].
Future<File> _capture(WidgetTester tester, String name) async {
  final file = File('$_out/$name');
  await tester.runAsync(() async {
    final image = await captureImage(tester.binding.rootElement!);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
  expect(file.existsSync(), isTrue, reason: name);
  expect(file.lengthSync(), greaterThan(0), reason: name);
  return file;
}
