// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../helpers/test_app.dart';
import '../widget/hermes_hint_test.dart' show hintGatewayFixture, openHint;

const _output = 'build/hermes_hint';
const _capture = ValueKey('hermes-hint-capture');

void main() {
  final index = <String>[
    '# Hermes setup help',
    '',
    'Current Flutter UI. Representative gateway, English, 390 logical pixels, '
        'DPR 2, default accent. Expanded captures show the top of the scrollable '
        'guide. No live server or native share sheet is asserted.',
    '',
  ];
  setUpAll(() async {
    await initTestPreferences();
    await loadDesignGoldenFonts();
  });
  tearDownAll(() {
    Directory(_output).createSync(recursive: true);
    File('$_output/index.md').writeAsStringSync('${index.join('\n')}\n');
  });

  for (final brightness in Brightness.values) {
    testWidgets('${brightness.name} 390', (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(780, 1688);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(() {
        PlatformUI.debugIsDesktopOverride = null;
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });
      await tester.pumpWidget(
        RepaintBoundary(
          key: _capture,
          child: createTestApp(
            overrides: const [],
            theme: brightness == Brightness.dark
                ? AppTheme.dark
                : AppTheme.light,
            child: Scaffold(
              appBar: AppBar(title: const Text('Hermes')),
              body: SingleChildScrollView(child: hintGatewayFixture()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> capture(String state) async {
        expect(tester.takeException(), isNull);
        final name = '${brightness.name}_390_$state.png';
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(_capture),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          try {
            await writeScreenshotPng(image, '$_output/$name');
          } finally {
            image.dispose();
          }
        });
        index.add('- [$name]($name)');
      }

      await capture('gateway');
      await openHint(tester);
      await capture('collapsed');
      await tester.tap(find.text('Show configuration'));
      await tester.pumpAndSettle();
      await capture('expanded');
      await tester.tap(find.text('Hide configuration'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy configuration'));
      await tester.pumpAndSettle();
      await capture('copied');
    });
  }
}
