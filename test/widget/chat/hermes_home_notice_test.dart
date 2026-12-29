// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/hermes_home_notice.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets(
    'stock notice is hidden, user quote and real answer stay; logs contain no content',
    (tester) async {
      await initTestPreferences();
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final entries = [
        for (final (id, role, text) in [
          (1, MessageRole.assistant, stockHermesRelayHomeNotice),
          (2, MessageRole.user, stockHermesRelayHomeNotice),
          (3, MessageRole.assistant, 'PRIVATE_ANSWER_SENTINEL'),
        ])
          HermesConversationMessage(
            message: buildTestMessage(id: id, role: role, content: text),
            textFormat: HermesTextFormat.plain,
            reply: null,
            reactions: const [],
            relayBinding: null,
          ),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: fixture.overrides,
          child: Scaffold(
            body: HermesMessageHistory(
              messages: entries.map((e) => e.message).toList(),
              richMessages: entries,
              controller: controller,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(stockHermesRelayHomeNotice), findsOneWidget);
      expect(find.textContaining('PRIVATE_ANSWER_SENTINEL'), findsOneWidget);
      final suppressed = logs.where(
        (line) =>
            line.contains('event=ui.hermes_home_notice_suppressed.observed'),
      );
      expect(suppressed, hasLength(1));
      expect(suppressed.single, isNot(contains('PRIVATE_ANSWER_SENTINEL')));
      expect(suppressed.single, isNot(contains('/sethome')));
    },
  );
}
