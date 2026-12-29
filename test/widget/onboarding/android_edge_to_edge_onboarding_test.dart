// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';

import '../../helpers/android_edge_to_edge.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('onboarding controls clear tall bars and a side cutout', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 892);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await initTestPreferences(values: {'app_locale': 'en'});
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    const insets = EdgeInsets.fromLTRB(18, 48, 0, 48);

    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: androidEdgeToEdge(
          insets: insets,
          child: OnboardingScreen(onComplete: () {}),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expectInsideAndroidSafeRect(
      tester,
      find.byKey(const ValueKey('onboarding_skip')),
      insets: insets,
    );
    expectInsideAndroidSafeRect(tester, find.text('Continue'), insets: insets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('migration progress clears status bar, cutout, and nav bar', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 400);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const insets = EdgeInsets.fromLTRB(48, 24, 0, 24);

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: androidEdgeToEdge(
          insets: insets,
          child: const LegacyGuestImportProgressOverlay(phase: 1, value: 0.5),
        ),
      ),
    );
    await tester.pump();

    expectInsideAndroidSafeRect(
      tester,
      find.byKey(const ValueKey('legacy-guest-import-progress')),
      insets: insets,
    );
  });
}
