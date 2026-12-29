// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/design_token_gallery_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';

import '../../helpers/android_edge_to_edge.dart';
import '../../helpers/test_app.dart';

void main() {
  testWidgets('settings frame clears landscape cutout and navigation bar', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 400);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const insets = EdgeInsets.fromLTRB(48, 24, 0, 48);

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: androidEdgeToEdge(
          insets: insets,
          child: SettingsScaffold(
            title: 'Sync',
            child: Column(
              children: [
                const Spacer(),
                FilledButton(onPressed: () {}, child: const Text('Action')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expectInsideAndroidSafeRect(tester, find.text('Sync'), insets: insets);
    expectInsideAndroidSafeRect(tester, find.text('Action'), insets: insets);
  });

  testWidgets('gallery final content clears the Android navigation bar', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 892);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    const insets = EdgeInsets.fromLTRB(0, 48, 0, 48);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: androidEdgeToEdge(
          insets: insets,
          child: const DesignTokenGalleryScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byKey(const ValueKey('design_token_gallery_scroll')),
        matching: find.byType(Scrollable),
      ),
    );
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    expectInsideAndroidSafeRect(
      tester,
      find.byKey(const ValueKey('design_token_gallery_motion')),
      insets: insets,
    );
  });
}
