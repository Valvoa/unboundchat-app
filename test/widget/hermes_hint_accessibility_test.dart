// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_rich_answers_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../helpers/test_app.dart';
import 'hermes_hint_test.dart' show hintGatewayFixture, openHint;

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets(
      'large text fits ${locale.toLanguageTag()} with reduced motion',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.platformDispatcher.clearTextScaleFactorTestValue();
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
        });
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            locale: locale,
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showHermesRichAnswersSheet(context),
                  child: const Text('Open fixture'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open fixture'));
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(HermesRichAnswersSheet));
        final l10n = AppLocalizations.of(context)!;
        expect(MediaQuery.textScalerOf(context).scale(10), 20);
        expect(MediaQuery.disableAnimationsOf(context), isTrue);
        await tester.ensureVisible(find.text(l10n.hermesRichAnswersShow));
        await tester.tap(find.text(l10n.hermesRichAnswersShow));
        await tester.pumpAndSettle();
        expect(find.byType(SelectableText), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final width in [760.0, 1280.0]) {
    for (final brightness in Brightness.values) {
      testWidgets('sheet fits $width ${brightness.name} at accent extremes', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = width == 1280;
        tester.view.physicalSize = Size(width, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final accent =
            AccentPresets.all[brightness == Brightness.light ? 5 : 6].color;
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            theme: AppTheme.fromSeed(accent, brightness),
            child: Scaffold(
              body: SingleChildScrollView(child: hintGatewayFixture()),
            ),
          ),
        );
        await openHint(tester);
        await tester.tap(find.text('Show configuration'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('keyboard can reach Copy and activate it', (tester) async {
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
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(child: hintGatewayFixture()),
        ),
      ),
    );
    await openHint(tester);
    var reachedCopy = false;
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final button = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<CtaButton>();
      if (button?.label == 'Copy configuration') {
        reachedCopy = true;
        break;
      }
    }
    expect(reachedCopy, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(
      clipboard,
      startsWith('platform_hints:\n  relay:\n    append: |-\n'),
    );
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<CtaButton>()
          ?.label,
      'Copy configuration',
    );
  });

  for (final copy in [true, false]) {
    testWidgets('${copy ? 'Copy' : 'Share'} errors stay visible', (
      tester,
    ) async {
      final channel = copy
          ? SystemChannels.platform
          : const MethodChannel('dev.fluttercommunity.plus/share');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (!copy || call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'fixture_failure');
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SingleChildScrollView(child: hintGatewayFixture()),
          ),
        ),
      );
      await openHint(tester);
      await tester.tap(find.text(copy ? 'Copy configuration' : 'Share'));
      await tester.pumpAndSettle();
      expect(
        find
            .descendant(
              of: find.byType(HermesRichAnswersSheet),
              matching: find.text(
                copy ? 'Could not copy to the clipboard.' : 'Unknown error',
              ),
            )
            .hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }
}
