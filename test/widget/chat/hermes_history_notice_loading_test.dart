// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/test_app.dart';

const _gapNotice =
    'Some earlier activity from this agent may be missing. Messages saved on this device are still here.';

Future<void> _pump(WidgetTester tester, {required bool historyReady}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesMessageHistory(
          messages: const [],
          richMessages: const [],
          controller: HermesMessageHistoryController(),
          historyReady: historyReady,
          statusNotice: _gapNotice,
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() => initTestPreferences());

  testWidgets(
    'a history-gap notice never flashes before the transcript loads',
    (tester) async {
      await _pump(tester, historyReady: false);
      expect(find.text(_gapNotice), findsNothing);
    },
  );

  testWidgets('a loaded but empty history still shows the gap notice', (
    tester,
  ) async {
    await _pump(tester, historyReady: true);
    expect(find.text(_gapNotice), findsOneWidget);
  });
}
