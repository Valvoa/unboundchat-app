// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_buttons_bar.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_outbox.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

const _card =
    'Story\n```buttons\n'
    '[[{"text":"Like","send":"/feedback like","silent":true},'
    '{"text":"Dislike","send":"/feedback dislike","silent":true}],'
    '[{"text":"More","send":"Tell me more"}],'
    '[{"text":"Open","url":"https://example.com"}]]\n```';

HermesConversationMessage _entry(
  int id,
  String text, {
  int? replyTo,
  bool user = false,
  String targetBody = _card,
}) => HermesConversationMessage(
  message: Message(
    id: id,
    conversationId: 3,
    content: text,
    role: user ? MessageRole.user : MessageRole.assistant,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 9, 24, 10, id),
    webSearchUsed: false,
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
  ),
  textFormat: HermesTextFormat.markdown,
  reply: replyTo == null
      ? null
      : HermesReplyReference(
          relayMessageId: 'relay-$replyTo',
          targetMessage: _entry(replyTo, targetBody).message,
        ),
  reactions: const [],
  relayBinding: HermesRelayMessageBinding(relayMessageId: 'relay-$id'),
);

Future<void> _pump(
  WidgetTester tester,
  List<HermesConversationMessage> entries, {
  bool canReply = true,
  Future<void> Function(int, String)? onSend,
  ValueChanged<int>? onRetry,
  Map<int, HermesMessageDelivery> deliveries = const {},
  _Clipboard? clipboard,
  SearchNavigationTarget? search,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        if (clipboard != null)
          chatClipboardControllerProvider.overrideWithValue(clipboard),
      ],
      child: Scaffold(
        body: HermesMessageHistory(
          messages: const [],
          richMessages: entries,
          controller: HermesMessageHistoryController(),
          canReply: canReply,
          onSendButton: (id, text) async {
            await onSend?.call(id, text);
            return true;
          },
          onRetry: onRetry,
          deliveryByMessageId: deliveries,
          searchNavigationTarget: search,
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
}

Finder _button(int row, int column) =>
    find.byKey(ValueKey('hermes-button-1-$row-$column'));
bool _selected(WidgetTester tester, int row, int column) {
  final semantics = find.ancestor(
    of: _button(row, column),
    matching: find.byType(Semantics),
  );
  return tester
      .widgetList<Semantics>(semantics)
      .any((s) => s.properties.selected == true);
}

void main() {
  setUp(() => initTestPreferences());
  testWidgets('UI replies require newest assistant and queue availability', (
    tester,
  ) async {
    const choices =
        '```ui\n{"type":"choices","options":[{"label":"WB One"},{"label":"WB Two"}]}\n```';
    final sent = <String>[];
    await _pump(tester, [
      _entry(1, choices),
      _entry(2, 'New answer'),
    ], onSend: (_, text) async => sent.add(text));
    final button = find.widgetWithText(OutlinedButton, 'WB One');
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    await _pump(tester, [_entry(1, choices)], canReply: false);
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    expect(sent, isEmpty);
  });

  testWidgets('UI command choice requires the existing confirmation', (
    tester,
  ) async {
    const choices =
        '```ui\n{"type":"choices","options":[{"label":"WB Reset","reply":"/reset"},{"label":"WB Skip"}]}\n```';
    final sent = <String>[];
    await _pump(tester, [
      _entry(1, choices),
    ], onSend: (_, text) async => sent.add(text));
    await tester.tap(find.text('WB Reset'));
    await tester.pumpAndSettle();
    expect(find.byType(SimpleDialog), findsOneWidget);
    expect(sent, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
  });

  testWidgets('buttons replace the code block and send the exact reply', (
    tester,
  ) async {
    final sent = <(int, String)>[];
    await _pump(tester, [
      _entry(1, _card),
    ], onSend: (id, text) async => sent.add((id, text)));
    expect(find.byType(HermesMessageButtonsBar), findsOneWidget);
    expect(
      tester.widget<TextBubble>(find.byType(TextBubble)).contentOverride,
      'Story',
    );
    await tester.tap(_button(0, 0));
    await tester.pump();
    expect(sent, [(1, '/feedback like')]);
  });
  testWidgets(
    'silent replies stay hidden when only their joined target is loaded',
    (tester) async {
      await _pump(tester, [
        _entry(2, '/feedback like', user: true, replyTo: 1),
      ]);
      expect(find.byKey(const ValueKey('hermes-message-2')), findsNothing);
      expect(find.byType(TextBubble), findsNothing);
    },
  );
  testWidgets('silent press is hidden and selected', (tester) async {
    await _pump(tester, [
      _entry(1, _card),
      _entry(2, '/feedback like', user: true, replyTo: 1),
    ]);
    expect(find.byKey(const ValueKey('hermes-message-2')), findsNothing);
    expect(
      find.byKey(const ValueKey('hermes-reply-preview-relay-1')),
      findsNothing,
    );
    expect(_selected(tester, 0, 0), isTrue);
    expect(find.byIcon(AppIcons.check), findsOneWidget);
  });
  testWidgets('non-silent press stays visible with a clean reply preview', (
    tester,
  ) async {
    await _pump(tester, [
      _entry(1, _card),
      _entry(2, 'Tell me more', user: true, replyTo: 1),
    ]);
    expect(find.byKey(const ValueKey('hermes-message-2')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-reply-preview-relay-1')),
      findsOneWidget,
    );
    expect(find.text('Story'), findsWidgets);
    expect(_selected(tester, 1, 0), isTrue);
  });
  testWidgets('newest press wins within one row; other rows stay selected', (
    tester,
  ) async {
    await _pump(tester, [
      _entry(1, _card),
      _entry(2, '/feedback like', user: true, replyTo: 1),
      _entry(3, '/feedback dislike', user: true, replyTo: 1),
      _entry(4, 'Tell me more', user: true, replyTo: 1),
    ]);
    expect(_selected(tester, 0, 0), isFalse);
    expect(_selected(tester, 0, 1), isTrue);
    expect(_selected(tester, 1, 0), isTrue);
  });
  testWidgets('failed silent press shows error and retries the saved message', (
    tester,
  ) async {
    final retried = <int>[];
    await _pump(
      tester,
      [_entry(1, _card), _entry(2, '/feedback like', user: true, replyTo: 1)],
      onRetry: retried.add,
      deliveries: {
        2: const HermesMessageDelivery(
          localMessageId: 2,
          status: HermesMessageDeliveryStatus.notSent,
          canRetry: true,
          canCancel: true,
        ),
      },
    );
    expect(find.byIcon(AppIcons.warning), findsOneWidget);
    expect(
      find.byTooltip('/feedback like\nNot sent. Tap to retry.'),
      findsOneWidget,
    );
    await tester.tap(_button(0, 0));
    expect(retried, [2]);
  });
  testWidgets('pending and delivered presses do not send twice', (
    tester,
  ) async {
    final sent = <String>[];
    for (final status in [
      HermesMessageDeliveryStatus.sending,
      HermesMessageDeliveryStatus.sent,
    ]) {
      await _pump(
        tester,
        [_entry(1, _card), _entry(2, '/feedback like', user: true, replyTo: 1)],
        onSend: (_, text) async => sent.add(text),
        deliveries: {
          2: HermesMessageDelivery(
            localMessageId: 2,
            status: status,
            canRetry: false,
            canCancel: true,
          ),
        },
      );
      expect(
        find.byType(CircularProgressIndicator),
        status == HermesMessageDeliveryStatus.sending
            ? findsOneWidget
            : findsNothing,
      );
      await tester.tap(_button(0, 0));
    }
    expect(sent, isEmpty);
  });
  testWidgets('built-in commands require confirmation; Cancel sends nothing', (
    tester,
  ) async {
    final sent = <String>[];
    await _pump(tester, [
      _entry(
        1,
        'Action\n```buttons\n[{"text":"Approve","send":"/approve once","silent":true}]\n```',
      ),
    ], onSend: (_, text) async => sent.add(text));
    await tester.tap(_button(0, 0));
    await tester.pumpAndSettle();
    expect(find.text('Send this command to Hermes?'), findsOneWidget);
    expect(find.text('/approve once'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    await tester.tap(_button(0, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(sent, ['/approve once']);
  });
  testWidgets(
    'send disabled without reply authority; URLs still open',
    (tester) async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await _pump(tester, [_entry(1, _card)], canReply: false);
      expect(tester.widget<OutlinedButton>(_button(0, 0)).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(_button(2, 0)).onPressed, isNotNull);
      await tester.tap(_button(2, 0));
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.method == 'launch'), hasLength(1));
      expect(calls.last.arguments, containsPair('url', 'https://example.com'));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets('Copy excludes the block', (tester) async {
    final clipboard = _Clipboard();
    when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
    await _pump(tester, [_entry(1, _card)], clipboard: clipboard);
    await tester.tap(find.byKey(const ValueKey('hermes-copy-1')));
    await tester.pumpAndSettle();
    verify(() => clipboard.copyPlainText('Story')).called(1);
  });
  testWidgets('invalid code stays intact and user text is never parsed', (
    tester,
  ) async {
    const invalid = 'Story\n```buttons\nnot json\n```';
    await _pump(tester, [_entry(1, invalid)]);
    expect(find.byType(HermesMessageButtonsBar), findsNothing);
    expect(
      tester.widget<TextBubble>(find.byType(TextBubble)).contentOverride,
      invalid,
    );
    await _pump(tester, [_entry(2, _card, user: true)]);
    expect(find.byType(HermesMessageButtonsBar), findsNothing);
    expect(
      tester.widget<TextBubble>(find.byType(TextBubble)).contentOverride,
      _card,
    );
  });
  testWidgets(
    'search inside the block keeps the original content and offsets',
    (tester) async {
      final start = _card.indexOf('/feedback');
      await _pump(
        tester,
        [_entry(1, _card)],
        search: SearchNavigationTarget(
          conversationId: 3,
          messageId: 1,
          query: '/feedback',
          contentRange: SearchTextRange(start: start, end: start + 9),
        ),
      );
      final bubble = tester.widget<TextBubble>(find.byType(TextBubble));
      expect(bubble.contentOverride, _card);
      expect(bubble.highlightRange?.start, start);
      expect(find.byType(HermesMessageButtonsBar), findsNothing);
    },
  );
}
