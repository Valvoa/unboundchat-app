// SPDX-License-Identifier: MIT
import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

late List<Override> _overrides;

final _start = DateTime.utc(2026, 1, 2);
List<Message> _messages(int count) => [
  for (var i = 1; i <= count; i++)
    buildTestMessage(
      id: i,
      role: MessageRole.assistant,
      createdAt: _start.add(Duration(minutes: i)),
      content: 'Message $i. A representative reply with enough text to wrap.',
    ),
];

Future<void> _pump(
  WidgetTester tester,
  HermesMessageHistoryController controller, {
  List<Message>? messages,
  bool ready = true,
  bool reduced = true,
  SearchNavigationTarget? target,
  DateTime? unreadSince,
  TextDirection direction = TextDirection.ltr,
  double siblingHeight = 0,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: _overrides,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: HermesMessageHistory(
                      controller: controller,
                      messages: messages ?? _messages(60),
                      historyReady: ready,
                      searchNavigationTarget: target,
                      unreadSince: unreadSince,
                    ),
                  ),
                  SizedBox(
                    key: const ValueKey('sibling'),
                    height: siblingHeight,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    final setup = createTestOverrides();
    _overrides = setup.overrides;
    addTearDown(setup.db.close);
  });
  for (final direct in [false, true]) {
    testWidgets('existing Hermes animated navigation direct=$direct', (
      tester,
    ) async {
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        reduced: false,
        target: const SearchNavigationTarget(conversationId: 1, messageId: 4),
      );
      await tester.pumpAndSettle();
      if (direct) {
        final list = tester.widget<ScrollablePositionedList>(
          find.byType(ScrollablePositionedList),
        );
        unawaited(
          list.itemScrollController!.scrollTo(
            index: 0,
            duration: const Duration(milliseconds: 250),
          ),
        );
      } else {
        controller.scrollToMessage(
          messageIndex: 59,
          messageCount: 60,
          duration: const Duration(milliseconds: 250),
        );
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final list = tester.widget<ScrollablePositionedList>(
        find.byType(ScrollablePositionedList),
      );
      expect(
        list.itemPositionsNotifier!.itemPositions.value.any(
          (p) => p.index == 0,
        ),
        isTrue,
      );
    });
  }
}
