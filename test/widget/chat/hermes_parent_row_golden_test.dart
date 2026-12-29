// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_thread_parent_link.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final dark in [false, true]) {
    for (final width in [390.0, 1280.0]) {
      for (final state in ['link', 'plain', 'unavailable']) {
        testWidgets('parent row $state $width dark=$dark', (tester) async {
          tester.view.physicalSize = Size(width, 100);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              theme: dark ? AppTheme.dark : AppTheme.light,
              child: Scaffold(
                body: RepaintBoundary(
                  key: const Key('row'),
                  child: HermesThreadParentLink(
                    title: state == 'unavailable' ? null : 'Saved parent',
                    onOpen: state == 'link' ? () {} : null,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await expectLater(
            find.byKey(const Key('row')),
            matchesGoldenFile(
              'goldens/hermes_parent_row/${state}_${width.toInt()}_${dark ? "dark" : "light"}.png',
            ),
          );
        });
      }
    }
  }
}
