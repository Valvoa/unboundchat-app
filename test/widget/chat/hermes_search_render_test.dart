// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_news_fixture.dart';
import 'helpers/search_span_inspection.dart';

// Phone check 1.5.158: in a Hermes channel, in-chat search showed the found
// answer as raw Markdown (`**…**`, `[label](url)`) until search closed.
void main() {
  setUp(initTestPreferences);
  tearDown(SearchHighlightKey.clear);

  Future<void> pumpHermes(WidgetTester tester, {String query = ''}) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: HermesRichMessageContent(
              promptOwner: Object(),
              searchTarget: SearchNavigationTarget(
                conversationId: 3,
                messageId: 7,
                query: query,
              ),
              message: HermesConversationMessage(
                message: Message(
                  id: 7,
                  conversationId: 3,
                  content: hermesNewsItem,
                  role: MessageRole.assistant,
                  status: MessageStatus.sent,
                  createdAt: DateTime(2026, 10, 10),
                  webSearchUsed: false,
                  localRevision: 1,
                  pendingSync: false,
                  isDeleted: false,
                ),
                textFormat: HermesTextFormat.markdown,
                reply: null,
                reactions: const [],
                relayBinding: null,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// All text the message draws, highlights included.
  String drawnText(WidgetTester tester) => tester
      .widgetList<RichText>(find.byType(RichText))
      .map((text) => text.text.toPlainText(includePlaceholders: false))
      .join(' ');

  testWidgets('a found Hermes answer keeps its rendered look', (tester) async {
    await pumpHermes(tester, query: 'Harbour');

    final searching = drawnText(tester);
    expect(searchSpans(tester, 'Harbour'), hasLength(3));
    expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
    expect(searching, isNot(contains('**')));
    expect(searching, isNot(contains('](')));
    expect(searching, isNot(contains('registry.example.org')));
    expect(searching, contains('Источники: DEMO — Lighthouse Survey'));

    // Closing search draws the same words the open search did.
    await pumpHermes(tester);
    final closed = drawnText(tester);
    for (final words in [
      'Почему важно:',
      'DEMO — Island Lighthouses',
      'Источники:',
    ]) {
      expect(closed, contains(words));
      expect(searching, contains(words));
    }
  });
}
