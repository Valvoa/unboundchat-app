// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/hermes/hermes_relay_hint_config.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_rich_answers_sheet.dart';

import '../helpers/test_app.dart';

Widget hintGatewayFixture() => Builder(
  builder: (context) => TextButton(
    onPressed: () => showHermesRichAnswersSheet(context),
    child: const Text('Rich answers in Hermes'),
  ),
);

Future<void> openHint(WidgetTester tester) async {
  await tester.tap(find.text('Rich answers in Hermes'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Future<void> pump(WidgetTester tester, {double scale = 1}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(child: hintGatewayFixture()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('gateway help opens, copies exact YAML and expands the preview', (
    tester,
  ) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pump(tester);
    await openHint(tester);
    expect(find.textContaining('config.yaml'), findsOneWidget);
    expect(find.textContaining('/new'), findsOneWidget);
    await tester.tap(find.text('Copy configuration'));
    await tester.pumpAndSettle();
    expect(clipboard, hermesRelayHintConfigSnippet());
    expect(
      find
          .descendant(
            of: find.byType(HermesRichAnswersSheet),
            matching: find.text('Copied to clipboard'),
          )
          .hitTestable(),
      findsOneWidget,
    );
    expect(find.byType(SelectableText), findsNothing);
    await tester.ensureVisible(find.text('Show configuration'));
    await tester.tap(find.text('Show configuration'));
    await tester.pumpAndSettle();
    expect(find.text(hermesRelayHintConfigSnippet()), findsOneWidget);
    await tester.ensureVisible(find.text('Hide configuration'));
    await tester.tap(find.text('Hide configuration'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Share sends the exact snippet to the system share helper', (
    tester,
  ) async {
    Map<Object?, Object?>? shared;
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      shared = call.arguments as Map<Object?, Object?>;
      return 'dev.fluttercommunity.plus/share/unavailable';
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await pump(tester);
    await openHint(tester);
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(shared?['text'], hermesRelayHintConfigSnippet());
    expect(shared?['originWidth'], greaterThan(0));
    expect(shared?['originHeight'], greaterThan(0));
  });

  testWidgets('help fits at large text and can close', (tester) async {
    await pump(tester, scale: 2);
    await openHint(tester);
    await tester.ensureVisible(find.text('Show configuration'));
    await tester.tap(find.text('Show configuration'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byTooltip('Close'));
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Copy configuration'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
