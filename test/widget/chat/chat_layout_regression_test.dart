// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/widgets/api_key_required_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets('empty guidance scrolls at 320x640 and 300% text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          theme: theme,
          overrides: overrides,
          child: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(3)),
            child: Scaffold(
              body: ChatEmptyState(hasModel: false, composerHeight: 240),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      final scroll = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView),
      );
      expect(scroll.padding!.resolve(TextDirection.ltr).bottom, 272);
      final guidance = find.text('Select a model to start chatting...');
      await tester.ensureVisible(guidance);
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -1000),
      );
      await tester.pump();
      expect(tester.getRect(guidance).bottom, lessThanOrEqualTo(400));
    });

    testWidgets('API key sheet scrolls to both actions at 200% text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        createTestApp(
          theme: theme,
          overrides: [],
          child: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showAppSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => const ApiKeyRequiredSheet(),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.ensureVisible(find.text('Set Up API Key'));
      await tester.pumpAndSettle();
      expect(find.text('Set Up API Key').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.text('Maybe Later'));
      await tester.pumpAndSettle();
      expect(find.text('Maybe Later').hitTestable(), findsOneWidget);
    });

    testWidgets('API key desktop dialog fits 320x640 at 200% text', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = true;
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        createTestApp(
          theme: theme,
          overrides: [],
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAppSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => const ApiKeyRequiredSheet(),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Set Up API Key'));
      await tester.pumpAndSettle();
      expect(find.text('Set Up API Key').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.text('Maybe Later'));
      await tester.pumpAndSettle();
      expect(find.text('Maybe Later').hitTestable(), findsOneWidget);
    });
  }

  testWidgets('reduced motion switches pill content without AnimatedSize', (
    tester,
  ) async {
    Widget subject(bool visible) => MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: AnimatedButtonGroup(
            visible: visible,
            children: const [Text('Tool')],
          ),
        ),
      ),
    );
    await tester.pumpWidget(subject(true));
    expect(find.byType(AnimatedSize), findsNothing);
    await tester.pumpWidget(subject(false));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(subject(true));
    expect(find.text('Tool'), findsOneWidget);
  });
}
