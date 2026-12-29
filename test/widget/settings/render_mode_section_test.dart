// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import '../../helpers/silent_error_log_capture.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/render_mode_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';
import 'package:unboundchat/features/settings/data/providers/render_mode_provider.dart';

void main() {
  const channel = MethodChannel('com.marko.unboundchat/render_mode');
  final calls = <MethodCall>[];
  var stored = 'texture';
  var failWrite = false;

  setUp(() {
    calls.clear();
    stored = 'texture';
    failWrite = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'getMode') {
            return stored;
          }
          if (call.method == 'setMode') {
            if (failWrite) {
              throw PlatformException(code: 'render_mode_write_failed');
            }
            stored = call.arguments as String;
            return null;
          }
          throw MissingPluginException();
        });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> pump(
    WidgetTester tester, {
    Brightness brightness = Brightness.light,
    Color accent = Colors.cyan,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.fromSeed(accent, brightness),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: SingleChildScrollView(child: RenderModeSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  RadioCard<AndroidRenderMode> choice(
    WidgetTester tester,
    AndroidRenderMode mode,
  ) => tester
      .widgetList<RadioCard<AndroidRenderMode>>(
        find.byType(RadioCard<AndroidRenderMode>),
      )
      .singleWhere((card) => card.value == mode);

  testWidgets('reads native choice and writes both modes with readback', (
    tester,
  ) async {
    stored = 'surface';
    await pump(tester);
    expect(calls.single.method, 'getMode');
    expect(
      choice(tester, AndroidRenderMode.surface).groupValue,
      AndroidRenderMode.surface,
    );
    expect(find.textContaining('fully close the app'), findsOneWidget);

    await tester.tap(find.text('Texture (default)'));
    await tester.pumpAndSettle();
    expect(calls.map((call) => call.method), ['getMode', 'setMode', 'getMode']);
    expect(calls[1].arguments, 'texture');
    expect(
      choice(tester, AndroidRenderMode.texture).groupValue,
      AndroidRenderMode.texture,
    );

    await tester.tap(find.text('Surface'));
    await tester.pumpAndSettle();
    expect(calls[3].arguments, 'surface');
    expect(
      choice(tester, AndroidRenderMode.surface).groupValue,
      AndroidRenderMode.surface,
    );
  });

  for (final platform in TargetPlatform.values.where(
    (p) => p != TargetPlatform.android,
  )) {
    testWidgets(
      'hidden and no channel calls on $platform',
      (tester) async {
        await pump(tester);
        expect(find.textContaining('Applies after restart.'), findsNothing);
        expect(find.byType(RadioCard<AndroidRenderMode>), findsNothing);
        expect(calls, isEmpty);
      },
      variant: TargetPlatformVariant({platform}),
    );
  }

  testWidgets('keyboard focus and activation save the selected mode', (
    tester,
  ) async {
    await pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(stored, 'surface');
    expect(calls.where((call) => call.method == 'setMode'), hasLength(1));
  });

  testWidgets('failed save is visible and Retry reloads the native value', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await pump(tester);
    failWrite = true;
    await tester.tap(find.text('Surface'));
    await tester.pumpAndSettle();
    expect(find.text('Something went wrong'), findsOneWidget);
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'render_mode_section',
    );
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(RadioCard<AndroidRenderMode>), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(
      choice(tester, AndroidRenderMode.texture).groupValue,
      AndroidRenderMode.texture,
    );
  });

  testWidgets(
    'dark, narrow, large text and reduced motion keep both choices usable',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await pump(tester, brightness: Brightness.dark, accent: Colors.orange);
      expect(tester.takeException(), isNull);
      final semantics = tester.ensureSemantics();
      expect(
        tester.getSemantics(find.text('Texture (default)')).label,
        contains('Texture (default)'),
      );
      semantics.dispose();
      await tester.ensureVisible(find.text('Surface'));
      await tester.tap(find.text('Surface'));
      await tester.pumpAndSettle();
      expect(stored, 'surface');
      expect(tester.takeException(), isNull);
    },
  );
}
