// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'desktop_attachment_menu_test.dart'
    show
        DesktopAttachmentFixture,
        openDesktopAttachmentMenu,
        settleAttachmentAction;

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final image in [false, true]) {
        testWidgets(
          'approved attachment menu $locale ${brightness.name} $image',
          (tester) async {
            PlatformUI.debugIsDesktopOverride = true;
            addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
            final fixture = DesktopAttachmentFixture(tester);
            await fixture.initialize(image: image);
            await tester.pumpWidget(
              fixture.host(
                hermes: !image,
                image: image,
                locale: Locale(locale),
                brightness: brightness,
              ),
            );
            await settleAttachmentAction(
              tester,
              () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
            );
            await openDesktopAttachmentMenu(
              tester,
              image ? 'secondary' : 'menu_key',
            );
            await expectLater(
              find.byType(AppSurface),
              matchesGoldenFile(
                'goldens/desktop_attachment_menu_'
                '${image ? 'image' : 'file'}_${locale}_${brightness.name}.png',
              ),
            );
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox());
            await tester.pumpAndSettle();
          },
        );
      }
    }
  }
}
