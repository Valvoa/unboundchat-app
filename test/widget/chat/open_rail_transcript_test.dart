// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('user tail follows the text direction', (tester) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final message = buildTestMessage(id: 801, content: 'A question');

    Future<BorderRadius> radius(TextDirection direction) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            messageAttachmentsProvider(
              801,
            ).overrideWithValue(const AsyncData(<Attachment>[])),
          ],
          child: Directionality(
            textDirection: direction,
            child: Scaffold(body: MessageBubble(message: message)),
          ),
        ),
      );
      await tester.pump();
      final bubble = tester
          .widgetList<Container>(find.byType(Container))
          .map((widget) => widget.decoration)
          .whereType<BoxDecoration>()
          .firstWhere((decoration) => decoration.gradient != null);
      return bubble.borderRadius!.resolve(direction);
    }

    final ltr = await radius(TextDirection.ltr);
    expect(ltr.bottomRight.x, 8);
    expect(ltr.bottomLeft.x, 20);
    final rtl = await radius(TextDirection.rtl);
    expect(rtl.bottomLeft.x, 8);
    expect(rtl.bottomRight.x, 20);
  });

  testWidgets('cancelled user message has a visible status tag', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final message = buildTestMessage(
      id: 803,
      role: MessageRole.user,
      status: MessageStatus.cancelled,
      content: 'Stopped question',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          messageAttachmentsProvider(
            803,
          ).overrideWithValue(const AsyncData(<Attachment>[])),
        ],
        child: Scaffold(body: MessageBubble(message: message)),
      ),
    );
    expect(
      find.text(AppLocalizationsEn().agentChatRunStatusCancelled),
      findsOneWidget,
    );
  });
}
