// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_hero.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  testWidgets('travel pixels run only while sync is enabled', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: MediaQuery(
            data: MediaQueryData(disableAnimations: false),
            child: SyncHero(enabled: false, busy: false, status: 'Off'),
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('sync-travel-0')), findsNothing);

    // Turn motion on for this behaviour test. The golden harness keeps it off.
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: MediaQuery(
            data: MediaQueryData(disableAnimations: false),
            child: SyncHero(enabled: true, busy: false, status: 'On'),
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('sync-travel-0')), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reduced motion removes travelling pixels', (tester) async {
    await pumpDesignGolden(
      tester,
      home: const Scaffold(
        body: SyncHero(enabled: true, busy: false, status: 'On'),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
    );
    expect(find.byKey(const ValueKey('sync-travel-0')), findsNothing);
  });

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      for (final enabled in [false, true]) {
        final mode = brightness == Brightness.light ? 'light' : 'dark';
        final size = factor == DesignGoldenFormFactor.mobile
            ? 'phone'
            : 'desktop';
        final state = enabled ? 'on' : 'off';
        testWidgets('sync hero $state $mode $size golden', (tester) async {
          prepareDesignGoldenViewport(tester, factor);
          AppMotionFx.debugAmbientLoopsEnabled = false;
          addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = true);
          await pumpDesignGolden(
            tester,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: SyncHero(
                    enabled: enabled,
                    busy: false,
                    status: enabled ? 'Ready' : 'Off',
                    onSyncNow: enabled ? () {} : null,
                  ),
                ),
              ),
            ),
            brightness: brightness,
            formFactor: factor,
          );
          await expectLater(
            find.byType(Scaffold),
            matchesGoldenFile('goldens/sync_hero_${state}_${mode}_$size.png'),
          );
        });
      }
    }
  }
}
