// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart' show HermesRichTestFixture;
import 'helpers/search_span_inspection.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

const _source =
    '**важно:** Существенное [guide](https://hidden.test) '
    '![image](https://image.test)';

Finder get _searchField => find.descendant(
  of: find.byType(ConversationSearchBar),
  matching: find.byType(TextField),
);

Future<void> _checkMatches(WidgetTester tester) async {
  await tester.enterText(_searchField, 'важно: Существенное');
  await pumpHermesFrames(tester, 8);
  expect(find.text('1 of 1'), findsOneWidget);
  expect(
    find.descendant(
      of: find.byType(TextBubble),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is RichText &&
            widget.text.toPlainText().contains('важно: Существенное'),
      ),
    ),
    findsOneWidget,
  );
  expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
  for (final query in ['hidden.test', 'image.test', '**']) {
    await tester.enterText(_searchField, query);
    await pumpHermesFrames(tester, 8);
    expect(find.text('No matches'), findsOneWidget, reason: query);
  }
}

void main() {
  final closes = <Future<void> Function()>[];
  setUp(initTestPreferences);
  tearDown(() async {
    for (final close in closes) {
      await close();
    }
    closes.clear();
  });
  tearDown(SearchHighlightKey.clear);

  testWidgets('local search counts only rendered matches across bold', (
    tester,
  ) async {
    final (:db, :overrides) = createTestOverrides();
    closes.add(db.close);
    try {
      final conversation = await insertTestConversation(db);
      await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: _source,
        role: MessageRole.assistant,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: withoutMotion(ChatScreen(conversationId: conversation.id)),
        ),
      );
      await pumpHermesFrames(tester, 8);
      await tester.tap(find.byIcon(AppIcons.search));
      await pumpHermesFrames(tester, 8);
      await _checkMatches(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(db.close);
    }
  });

  testWidgets('Hermes search counts only rendered matches across bold', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create();
    closes.add(fixture.db.close);
    final repository = ControlledHermesRepository(fixture.repository);
    try {
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await pumpHermesFrames(tester, 8);
      final base = fixture.richMessages.last;
      repository.emitRich([
        HermesConversationMessage(
          message: base.message.copyWith(content: _source),
          textFormat: HermesTextFormat.markdown,
          reply: null,
          reactions: const [],
          relayBinding: base.relayBinding,
        ),
      ]);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester, 8);
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await pumpHermesFrames(tester, 8);
      // Opening search creates a complete transcript subscription.
      repository.emitRich([richMessageWithContent(base, _source)]);
      await pumpHermesFrames(tester, 8);
      await _checkMatches(tester);
    } finally {
      await disposeHermesScreen(tester);
      await repository.dispose();
    }
  });
  testWidgets('Hermes find indexes the visible scheduled body', (tester) async {
    final fixture = await HermesRichTestFixture.create();
    closes.add(fixture.db.close);
    final repository = ControlledHermesRepository(fixture.repository);
    const source =
        'Cronjob Response: needle\n(job_id: abc)\n-------------\n\n'
        '**needle** needle\n\nTo stop or manage this job, send me a new message (e.g. "stop reminder needle").';
    final message = richMessageWithContent(fixture.richMessages.last, source);
    try {
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await pumpHermesFrames(tester, 8);
      repository.emitRich([message]);
      repository.emitDelivery(availableDelivery());
      await pumpHermesFrames(tester, 8);
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await pumpHermesFrames(tester, 8);
      repository.emitRich([message]);
      await pumpHermesFrames(tester, 8);
      await tester.enterText(_searchField, 'needle');
      await pumpHermesFrames(tester, 8);
      expect(find.text('1 of 2'), findsOneWidget);
      await tester.tap(find.byTooltip('Next match'));
      await pumpHermesFrames(tester, 8);
      expect(find.text('2 of 2'), findsOneWidget);
      final chroma = tester.element(find.byType(TextBubble)).chroma;
      expect(
        searchSpans(
          tester,
          'needle',
        ).map((span) => span.style!.backgroundColor),
        [chroma.accentContainer, chroma.accent],
      );
      await tester.enterText(_searchField, 'Cronjob');
      await pumpHermesFrames(tester, 8);
      expect(find.text('No matches'), findsOneWidget);
    } finally {
      await disposeHermesScreen(tester);
      await repository.dispose();
    }
  });
}
