// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets('older paging re-arms only after leaving the zone', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    var requests = 0;
    final messages = [
      for (var id = 1; id <= 60; id++)
        buildTestMessage(
          id: id,
          role: MessageRole.assistant,
          content: 'Reply $id.\nSecond line.\nThird line.',
        ),
    ];
    Future<void> mount({bool filteredArrival = false}) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesMessageHistory(
              messages: [
                if (filteredArrival)
                  buildTestMessage(id: 1000, role: MessageRole.tool),
                ...messages,
              ],
              controller: controller,
              hasMoreOlder: true,
              onLoadOlder: () => requests++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> approach() async {
      controller.scrollToMessage(
        messageIndex: 0,
        messageCount: messages.length,
        duration: Duration.zero,
      );
      await tester.pumpAndSettle();
    }

    await mount();
    expect(requests, 0);
    await approach();
    expect(requests, 1);
    await mount(filteredArrival: true);
    await approach();
    expect(requests, 1, reason: 'staying in the zone must not grow again');
    controller.scrollToBottom();
    await tester.pumpAndSettle();
    await approach();
    expect(requests, 2, reason: 'leaving then returning must request again');
    await tester.pump(const Duration(seconds: 1));
    expect(requests, 2);
  });
}
