// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_key_setup_strip.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final locale in ['en', 'ru']) {
    for (final width in locale == 'en' ? [320, 412] : [320]) {
      for (final brightness in Brightness.values) {
        for (final count in [10, 2]) {
          final name = '${width}_${locale}_${brightness.name}_$count';
          testWidgets('key setup strip $name', (tester) async {
            tester.view.physicalSize = Size(width.toDouble(), 640);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            const boundary = ValueKey('strip');
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: DesignGoldenFormFactor.mobile,
              locale: Locale(locale),
              home: Scaffold(
                body: Column(
                  children: [
                    RepaintBoundary(
                      key: boundary,
                      child: Builder(
                        builder: (context) {
                          final l = AppLocalizations.of(context)!;
                          return ChatKeySetupStrip(
                            icon: count <= 2
                                ? AppIcons.warningAmberRounded
                                : AppIcons.autoAwesome,
                            message: l.freeMessagesRemaining(count),
                            actionLabel: l.setUpApiKeyForMore,
                            warning: count <= 2,
                            onAction: () {},
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
            await expectLater(
              find.byKey(boundary),
              matchesGoldenFile('goldens/chat_key_setup_strip_$name.png'),
            );
            expect(tester.takeException(), isNull);
          });
        }
      }
    }
  }
}
