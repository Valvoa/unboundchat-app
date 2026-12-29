// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import '../../helpers/test_data_builders.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_actions.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

void main() {
  setUp(initTestPreferences);
  for (final isUser in [false, true]) {
    testWidgets('visual Hermes actions preserve user=$isUser', (tester) async {
      const source =
          '```ui\n{"type":"stats","items":[{"label":"Count","value":"12"}]}\n```';
      final expected = isUser ? source : 'Count: 12';
      final clipboard = _Clipboard();
      when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
      final shares = <MethodCall>[];
      const channel = MethodChannel('dev.fluttercommunity.plus/share');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        shares.add(call);
        return 'dev.fluttercommunity.plus/share/success';
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatClipboardControllerProvider.overrideWithValue(clipboard),
          ],
          child: Scaffold(
            body: HermesMessageActions(
              messageId: 45,
              text: source,
              isUser: isUser,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('hermes-copy-45')));
      await tester.pumpAndSettle();
      verify(() => clipboard.copyPlainText(expected)).called(1);
      await tester.tap(find.byKey(const ValueKey('hermes-share-text-45')));
      await tester.pumpAndSettle();
      expect((shares.single.arguments as Map)['text'], expected);
    });
  }
  testWidgets('Hermes Reply and Copy accept keyboard activation', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    var replies = 0;
    when(() => clipboard.copyPlainText('Hermes text')).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: Scaffold(
          body: HermesMessageActions(
            messageId: 99,
            text: 'Hermes text',
            onReply: () => replies++,
          ),
        ),
      ),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(replies, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    verify(() => clipboard.copyPlainText('Hermes text')).called(1);
    await tester.pumpAndSettle();
  });
  testWidgets(
    'Copy keeps the whole Hermes message literal and Reply is separate',
    (tester) async {
      final clipboard = _Clipboard();
      const text =
          'A full reply\n**literal** ![not loaded](https://invalid.example/image)';
      var replies = 0;
      when(() => clipboard.copyPlainText(text)).thenAnswer((_) async {});
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatClipboardControllerProvider.overrideWithValue(clipboard),
          ],
          child: Scaffold(
            body: HermesMessageActions(
              messageId: 7,
              text: text,
              onReply: () => replies++,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('hermes-copy-7')));
      await tester.pump();
      verify(() => clipboard.copyPlainText(text)).called(1);
      expect(replies, 0);
      await tester.tap(find.byKey(const ValueKey('hermes-reply-7')));
      expect(replies, 1);
      await tester.pumpAndSettle();
    },
  );
  testWidgets('hidden message bodies never get Copy or Share actions', (
    tester,
  ) async {
    final deleted = buildTestMessage(
      id: 1,
      content: 'Retained deleted body',
    ).copyWith(isDeleted: true);
    final unsupported = buildTestMessage(
      id: 2,
      role: MessageRole.system,
      content: 'Internal retained body',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            messages: [deleted, unsupported],
            deliveryByMessageId: const {},
            controller: HermesMessageHistoryController(),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(HermesMessageActions), findsNothing);
    expect(find.text('Retained deleted body'), findsNothing);
    expect(find.text('Internal retained body'), findsNothing);
  });

  test('hermesShareOriginRect falls back instead of throwing', () {
    expect(hermesShareOriginRect(null, null), Rect.zero);

    // A freshly constructed render object is neither attached nor laid out;
    // reading `size` on it would assert. The helper must not touch it.
    final detached = RenderPadding(padding: EdgeInsets.zero);
    expect(
      hermesShareOriginRect(detached, const Size(400, 800)),
      Rect.fromCenter(center: const Offset(200, 400), width: 1, height: 1),
    );
  });

  testWidgets('hermesShareOriginRect anchors on a laid-out render box', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesMessageActions(messageId: 11, text: 'anchored'),
        ),
      ),
    );
    await tester.pump();
    final box = tester.renderObject<RenderBox>(
      find.byType(HermesMessageActions),
    );
    expect(
      hermesShareOriginRect(box, const Size(400, 800)),
      box.localToGlobal(Offset.zero) & box.size,
    );
  });

  testWidgets('tapping Share on a Hermes message shows no error toast', (
    tester,
  ) async {
    final shareCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/share'),
      (call) async {
        shareCalls.add(call);
        return 'dev.fluttercommunity.plus/share/success';
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'),
        null,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesMessageActions(messageId: 12, text: 'shared body'),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hermes-share-text-12')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(shareCalls, isNotEmpty);
    expect(find.text('Unknown error'), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('moved transcript tappables keep their hit-test geometry', (
    tester,
  ) async {
    // The transcript moved to its own file; this proves the bubble's reply
    // action and its reaction chips still lay out, hit-test and animate the
    // same way across frames.
    final replies = <int>[];
    // A Hermes message, not the owner's: Reply only ever answers Hermes, and
    // an unknown emoji on it still renders as a chip.
    final entry = HermesConversationMessage(
      message: buildTestMessage(
        id: 21,
        role: MessageRole.assistant,
        content: 'Moved but still tappable',
      ),
      textFormat: HermesTextFormat.plain,
      reply: null,
      reactions: const [
        HermesReaction(actor: HermesReactionActor.hermes, emoji: '♥'),
      ],
      relayBinding: const HermesRelayMessageBinding(relayMessageId: 'relay-21'),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            messages: const [],
            richMessages: [entry],
            canReply: true,
            onReply: (message) => replies.add(message.message.id),
            controller: HermesMessageHistoryController(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final reaction = find.byKey(const ValueKey('hermes-reaction-hermes-♥'));
    expect(reaction, findsOneWidget);
    await tester.tap(reaction);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(replies, isEmpty);

    await tester.tap(find.byKey(const ValueKey('hermes-reply-21')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(replies, [21]);
    expect(tester.takeException(), isNull);
  });
}
