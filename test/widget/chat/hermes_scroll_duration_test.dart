// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);
  for (final reduced in [false, true]) {
    testWidgets('Hermes clamped scroll honours duration reduced=$reduced', (
      tester,
    ) async {
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: Scaffold(
              body: HermesMessageHistory(
                messages: [
                  for (var id = 1; id <= 20; id++)
                    buildTestMessage(
                      id: id,
                      role: MessageRole.assistant,
                      content: id == 20
                          ? List.filled(50, 'Reply line.').join(' ')
                          : 'Reply $id',
                    ),
                ],
                controller: controller,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('hermes-message-20'));
      final resting = tester.getTopLeft(target).dy;
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      position.jumpTo(position.pixels + 150);
      await tester.pumpAndSettle();
      final before = tester.getTopLeft(target).dy;
      expect(before, greaterThan(resting + 100));
      controller.scrollToMessage(
        messageIndex: 19,
        messageCount: 20,
        duration: const Duration(seconds: 1),
      );
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final during = tester.getTopLeft(target).dy;
      if (reduced) {
        expect(during, closeTo(resting, 2));
      } else {
        expect(during, lessThan(before));
        expect(during, greaterThan(resting + 10));
      }
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(target).dy, closeTo(resting, 2));
    });

    testWidgets('Hermes message scroll honours duration reduced=$reduced', (
      tester,
    ) async {
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final messages = [
        for (var id = 1; id <= 20; id++)
          buildTestMessage(
            id: id,
            role: MessageRole.assistant,
            content: id == 20
                ? List.filled(250, 'Long reply line.').join(' ')
                : 'Reply $id',
          ),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: Scaffold(
              body: HermesMessageHistory(
                messages: messages,
                controller: controller,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('hermes-message-20'));
      final before = tester.getTopLeft(target).dy;
      expect(before, lessThan(-100));
      controller.scrollToMessage(
        messageIndex: 19,
        messageCount: 20,
        duration: const Duration(seconds: 1),
      );
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final during = tester.getTopLeft(target).dy;
      if (reduced) {
        expect(during, closeTo(12, 2));
      } else {
        expect(during, greaterThan(before));
        expect(during, lessThan(10));
      }
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(target).dy, closeTo(12, 2));
    });
  }
}
