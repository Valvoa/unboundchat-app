// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../tool/store_screenshots/composition.dart';
import '../../../tool/store_screenshots/content.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../store_screenshots/fixtures.dart';

// Review pictures of the Devices screen right after one tap on a remove
// button, at phone width in light and dark. The name deliberately does not
// end in _test.dart, so the sharded runner and affected checks never run it;
// it only renders when DEVICES_QA_RUN names the checkout being captured.
// The data is the synthetic store fixture, never a real account or device.
const _run = String.fromEnvironment('DEVICES_QA_RUN');
const _rootKey = ValueKey('devices-remove-qa');

void main() {
  if (_run.isEmpty) {
    test('capture requires --dart-define=DEVICES_QA_RUN', () {}, skip: true);
    return;
  }
  if (_run != 'master' && _run != 'merge') {
    test('DEVICES_QA_RUN must be master or merge', () {
      fail('Unsupported DEVICES_QA_RUN value: $_run');
    });
    return;
  }
  // The value is one of two fixed names, so nothing is written elsewhere.
  const out = 'build/devices-remove-qa/$_run';
  final manifest = <String, Object?>{};

  setUpAll(loadDesignGoldenFonts);
  tearDownAll(() async {
    final file = File('$out/manifest.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(manifest),
    );
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('devices after remove tap: ${brightness.name}', (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      await initTestPreferences();
      final content = StoreContent.load('en');
      final fixture = await StoreFixture.create(
        content,
        4,
        StoreTarget.playPhone,
      );
      PlatformUI.debugIsDesktopOverride = false;
      tester.view.physicalSize = const Size(720, 1600);
      tester.view.devicePixelRatio = 2;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        PlatformUI.debugIsDesktopOverride = null;
      });
      try {
        // The boundary wraps MaterialApp so the dialog overlay is captured.
        await tester.pumpWidget(
          ProviderScope(
            overrides: fixture.overrides,
            child: RepaintBoundary(
              key: _rootKey,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
                locale: const Locale('en'),
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: true),
                  child: child!,
                ),
                home: fixture.screen(4, desktop: false),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final remove = find.descendant(
          of: find.byKey(const ValueKey('laptop')),
          matching: find.byIcon(Icons.link_off),
        );
        expect(remove, findsOneWidget);
        await tester.tap(remove);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Record what the tap did without assuming which revision is built.
        final screen = tester.element(find.byType(E2eDevicesScreen));
        final dialogOpen = Navigator.of(screen, rootNavigator: true).canPop();
        final state = ProviderScope.containerOf(screen).read(fixture.devices);

        final name = 'devices_after_tap_${brightness.name}.png';
        final file = File('$out/$name');
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(_rootKey),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          try {
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await file.parent.create(recursive: true);
            await file.writeAsBytes(bytes!.buffer.asUint8List());
          } finally {
            image.dispose();
          }
        });
        expect(file.existsSync(), isTrue, reason: file.path);
        final size = file.lengthSync();
        expect(size, greaterThan(0), reason: file.path);
        manifest[brightness.name] = {
          'dialogOpen': dialogOpen,
          'result': state.result?.name,
          'rows': state.devices.length,
          'png': name,
          'bytes': size,
        };
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(fixture.dispose);
        await tester.pump(const Duration(milliseconds: 1));
      }
    });
  }
}
