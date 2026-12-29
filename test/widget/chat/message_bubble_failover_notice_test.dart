// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  Future<void> pumpBubble(WidgetTester tester, String? metadata) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageAttachmentsProvider.overrideWith(
            (_, _) => Stream.value(const <Attachment>[]),
          ),
        ],
        child: Scaffold(
          body: MessageBubble(
            message: Message(
              id: 1,
              conversationId: 1,
              content: 'Answer',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: 'gemini-3.8-flash',
              createdAt: DateTime(2026, 9, 23),
              webSearchUsed: false,
              requestMetadata: metadata,
              localRevision: 0,
              pendingSync: false,
              isDeleted: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  const notice =
      'Answered via OpenRouter because Google Gemini was temporarily '
      'unavailable.';

  testWidgets('a failed-over reply names the provider that answered', (
    tester,
  ) async {
    await pumpBubble(
      tester,
      '{"providerFailover":{"from":"google","to":"openRouter",'
      '"modelId":"google/gemini-3.8-flash"}}',
    );

    expect(find.text(notice), findsOneWidget);
    expect(find.bySemanticsLabel(notice), findsOneWidget);
    await dispose(tester);
  });

  testWidgets('an ordinary reply shows no notice', (tester) async {
    await pumpBubble(tester, null);

    expect(find.textContaining('Answered via'), findsNothing);
    await dispose(tester);
  });
}
