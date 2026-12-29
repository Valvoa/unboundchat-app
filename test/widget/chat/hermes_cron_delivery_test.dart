// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_time.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_sender_mark.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_tool_activity_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

const _header = 'Cronjob Response: Daily\n(job_id: abc)\n-------------\n\n';
const _footer =
    '\n\nTo stop or manage this job, send me a new message (e.g. "stop reminder Daily").';
const _wrapped = '${_header}Clean answer$_footer';

HermesConversationMessage _entry(
  int id,
  String content, {
  HermesTextFormat format = HermesTextFormat.plain,
  MessageRole role = MessageRole.assistant,
  HermesReplyReference? reply,
}) => HermesConversationMessage(
  message: Message(
    id: id,
    conversationId: 3,
    content: content,
    role: role,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 9, 24, 10, id),
    webSearchUsed: false,
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
  ),
  textFormat: format,
  reply: reply,
  reactions: const [],
  relayBinding: null,
);

Future<void> _pump(
  WidgetTester tester,
  List<HermesConversationMessage> entries, {
  SearchNavigationTarget? target,
  _Clipboard? clipboard,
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
          searchNavigationTarget: target,
        ),
      ),
    ),
  );
  if (target == null) {
    await tester.pumpAndSettle();
  } else {
    // Search pulses while selected; it intentionally never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  }
}

void main() {
  setUp(() => initTestPreferences());
  testWidgets('cron header and body are clean; each delivery opens a block', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, [_entry(1, _wrapped), _entry(2, _wrapped)]);
    expect(find.byIcon(AppIcons.schedule), findsNWidgets(2));
    expect(find.text('Daily'), findsNWidgets(2));
    expect(find.byType(HermesSenderMark), findsNWidgets(2));
    expect(find.text('Clean answer'), findsNWidgets(2));
    for (final noise in [
      'Cronjob Response',
      'job_id',
      'To stop or manage this job',
    ]) {
      expect(find.textContaining(noise), findsNothing);
    }
    expect(find.bySemanticsLabel('Hermes, Scheduled: Daily'), findsNWidgets(2));
    semantics.dispose();
  });
  testWidgets('ordinary nearby assistant messages remain grouped', (
    tester,
  ) async {
    await _pump(tester, [_entry(1, 'First'), _entry(2, 'Second')]);
    expect(find.byType(HermesSenderMark), findsOneWidget);
    expect(find.byIcon(AppIcons.schedule), findsNothing);
  });
  testWidgets('footer chunk has no schedule header; user text stays literal', (
    tester,
  ) async {
    await _pump(tester, [_entry(1, 'First'), _entry(2, 'Last$_footer')]);
    expect(find.text('Last'), findsOneWidget);
    expect(find.byType(HermesSenderMark), findsOneWidget);
    expect(find.byIcon(AppIcons.schedule), findsNothing);
    await _pump(tester, [_entry(3, _wrapped, role: MessageRole.user)]);
    expect(find.text(_wrapped), findsOneWidget);
    expect(find.byIcon(AppIcons.schedule), findsNothing);
  });
  testWidgets('reply preview removes the target wrapper', (tester) async {
    await _pump(tester, [
      _entry(
        2,
        'Reply',
        role: MessageRole.user,
        reply: HermesReplyReference(
          relayMessageId: 'original',
          targetMessage: _entry(1, _wrapped).message,
        ),
      ),
    ]);
    expect(find.text('Clean answer'), findsOneWidget);
    expect(find.textContaining('Cronjob Response'), findsNothing);
  });
  testWidgets('wrapped tool activity is classified from the clean body', (
    tester,
  ) async {
    await _pump(tester, [_entry(1, '$_header💻 terminal()$_footer')]);
    expect(find.byType(HermesToolActivityBubble), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-copy-1')), findsNothing);
    expect(find.textContaining('Cronjob Response'), findsNothing);
  });
  testWidgets('search spanning a wrapper boundary keeps original offsets', (
    tester,
  ) async {
    const start = _header.length - 2;
    await _pump(
      tester,
      [_entry(1, _wrapped, format: HermesTextFormat.markdown)],
      target: const SearchNavigationTarget(
        conversationId: 3,
        messageId: 1,
        query: 'Clean',
        contentRange: SearchTextRange(start: start, end: start + 7),
      ),
    );
    final text = tester.widget<TextBubble>(find.byType(TextBubble));
    expect(text.contentOverride, _wrapped);
    expect(text.highlightRange?.start, start);
    expect(text.highlightRange?.end, start + 7);
  });
  testWidgets('copy uses the clean body', (tester) async {
    final clipboard = _Clipboard();
    when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
    await _pump(tester, [_entry(1, _wrapped)], clipboard: clipboard);
    await tester.tap(find.byKey(const ValueKey('hermes-copy-1')));
    await tester.pumpAndSettle();
    verify(() => clipboard.copyPlainText('Clean answer')).called(1);
  });
  for (final wrapperHit in [false, true]) {
    testWidgets('search translates body offsets; wrapperHit=$wrapperHit', (
      tester,
    ) async {
      final start = wrapperHit ? 0 : _header.length;
      await _pump(
        tester,
        [_entry(1, _wrapped, format: HermesTextFormat.markdown)],
        target: SearchNavigationTarget(
          conversationId: 3,
          messageId: 1,
          query: wrapperHit ? 'Cronjob' : 'Clean',
          contentRange: SearchTextRange(start: start, end: start + 5),
        ),
      );
      final text = tester.widget<TextBubble>(find.byType(TextBubble));
      expect(text.contentOverride, wrapperHit ? _wrapped : 'Clean answer');
      expect(text.highlightRange?.start, 0);
      expect(text.highlightRange?.end, 5);
    });
  }
  for (final always24 in [false, true]) {
    testWidgets('shared timestamp respects alwaysUse24HourFormat=$always24', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(alwaysUse24HourFormat: always24),
            child: Builder(
              builder: (context) => Text(
                formatChatMessageTime(context, DateTime(2026, 9, 24, 17, 5)),
              ),
            ),
          ),
        ),
      );
      expect(find.text(always24 ? '17:05' : '5:05 PM'), findsOneWidget);
    });
  }
}
