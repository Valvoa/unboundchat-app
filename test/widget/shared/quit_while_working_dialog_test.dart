// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/quit_while_working_dialog.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  const keep = ValueKey('quit-working-keep');
  const stop = ValueKey('quit-working-stop');

  Future<Future<QuitChoice>> open(
    WidgetTester tester, {
    int count = 1,
    bool trayAvailable = true,
  }) async {
    await pumpDesignGolden(
      tester,
      home: const Scaffold(body: SizedBox.expand()),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.desktop,
    );
    final result = showQuitWhileWorkingDialog(
      tester.element(find.byType(Scaffold)),
      count: count,
      trayAvailable: trayAvailable,
    );
    await tester.pumpAndSettle();
    return result;
  }

  testWidgets('one running chat names the reply in progress', (tester) async {
    await open(tester);

    expect(
      find.textContaining('stops the reply that is in progress'),
      findsOneWidget,
    );
    expect(find.textContaining('Minimize to Tray'), findsOneWidget);
  });

  testWidgets('several running chats name their count', (tester) async {
    await open(tester, count: 3);

    expect(find.textContaining('stops the 3 replies'), findsOneWidget);
  });

  testWidgets('without a tray the Minimize to Tray hint is hidden', (
    tester,
  ) async {
    await open(tester, trayAvailable: false);

    expect(find.textContaining('Minimize to Tray'), findsNothing);
  });

  testWidgets('Esc keeps working', (tester) async {
    final result = await open(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(await result, QuitChoice.keepWorking);
    expect(find.byKey(keep), findsNothing);
  });

  testWidgets('Stop and quit returns its choice', (tester) async {
    final result = await open(tester);

    await tester.tap(find.byKey(stop));
    await tester.pumpAndSettle();

    expect(await result, QuitChoice.stopAndQuit);
  });

  testWidgets('focus starts on Keep working', (tester) async {
    await open(tester);

    final focused = FocusManager.instance.primaryFocus?.context;
    expect(focused, isNotNull);
    expect(
      find.ancestor(
        of: find.byElementPredicate((element) => element == focused),
        matching: find.byKey(keep),
      ),
      findsOneWidget,
    );
  });
}
