// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final dark in [false, true]) {
    testWidgets('reply list clears the full composer at 200% text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1264, 681);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = buildTestConversation(id: 42);
      final messages = [
        buildTestMessage(
          id: 101,
          conversationId: conversation.id,
          role: MessageRole.assistant,
          content: 'A saved reply with actions.',
        ),
      ];
      await tester.pumpWidget(
        createTestApp(
          theme: dark ? AppTheme.dark : AppTheme.light,
          overrides: [
            ...overrides,
            ...streamOverrides(settled: true),
            selectedModelKeyProvider.overrideWithBuild(
              (ref, notifier) => testModelGpt4o.uniqueKey,
            ),
            paginatedMessagesProvider(
              conversation.id,
            ).overrideWith(() => _FixedPages(conversation.id, messages)),
            conversationProvider(
              conversation.id,
            ).overrideWithValue(AsyncData(conversation)),
            liveConversationProvider(
              conversation.id,
            ).overrideWithValue(AsyncData(conversation)),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              textScaler: TextScaler.linear(2),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: ChatScreen(
                conversationId: conversation.id,
                desktopEmbedded: true,
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
      final list = tester.widget<ScrollablePositionedList>(
        find.byType(ScrollablePositionedList),
      );
      final bottom = list.padding!.resolve(TextDirection.ltr).bottom;
      final composer = tester.getSize(find.byType(ChatInput)).height;
      expect(bottom, greaterThanOrEqualTo(composer + 8));
      final actions = find.byWidgetPredicate(
        (widget) => widget is MessageActions && widget.message.id == 101,
      );
      expect(actions, findsOneWidget);
      expect(
        tester.getRect(actions).bottom,
        lessThanOrEqualTo(tester.getRect(find.byType(ChatInput)).top),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      await tester.runAsync(db.close);
    });
  }
}

class _FixedPages extends PaginatedMessagesNotifier {
  _FixedPages(super.conversationId, this.fixture);

  final List<Message> fixture;

  @override
  PaginatedMessagesState build() =>
      PaginatedMessagesState(messages: fixture, hasMoreMessages: false);
}
