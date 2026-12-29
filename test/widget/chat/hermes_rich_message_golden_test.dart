// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} production Hermes rich golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          final fixture = await HermesRichTestFixture.create();

          PlatformUI.debugIsDesktopOverride = formFactor.isDesktop;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          await tester.pumpWidget(
            fixture.app(
              theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
              desktopEmbedded: formFactor.isDesktop,
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(HermesMessageHistory), findsOneWidget);
          tester
              .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
              .controller
              .scrollToBottom();
          await tester.pumpAndSettle();

          final root = find.byType(AppCanvas).first;
          expect(find.byType(AppCanvas), findsWidgets);
          expect(find.byType(ChatScreen), findsOneWidget);
          expect(
            find.byKey(const ValueKey('hermes-reply-preview-rich-message-0')),
            findsOneWidget,
          );
          expect(find.text('✓'), findsOneWidget);
          expect(find.text('♥'), findsOneWidget);
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/hermes_rich_${brightness.name}_'
              '${formFactor.name}.png',
            ),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          await fixture.dispose();
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }
  }
}
