// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import 'manual_pairing_design_capture_test.dart'
    show designManualPairingCommand, manualPairingDesign;
import 'manual_pairing_test_support.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final state in ['waiting', 'revealed', 'expired', 'paired']) {
    for (final brightness in Brightness.values) {
      for (final desktop in [false, true]) {
        final name =
            '${state}_${brightness.name}_${desktop ? 'desktop' : 'phone'}';
        testWidgets('approved composition and live screen $name', (
          tester,
        ) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          tester.view.physicalSize = desktop
              ? const Size(1280, 800)
              : const Size(360, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          const boundary = ValueKey('manual-pairing-golden');
          Future<void> pump(Widget page) async {
            await tester.pumpWidget(
              ProviderScope(
                child: RepaintBoundary(
                  key: boundary,
                  child: MaterialApp(
                    debugShowCheckedModeBanner: false,
                    theme: AppTheme.fromSeed(
                      AccentPresets.all[0].color,
                      brightness,
                    ),
                    localizationsDelegates:
                        AppLocalizations.localizationsDelegates,
                    supportedLocales: AppLocalizations.supportedLocales,
                    builder: (context, child) => MediaQuery(
                      data: MediaQuery.of(
                        context,
                      ).copyWith(disableAnimations: true),
                      child: child!,
                    ),
                    home: page,
                  ),
                ),
              ),
            );
            await tester.pump(const Duration(seconds: 2));
          }

          // Both the owner's composition and the wired screen must match the
          // same baseline. This catches layout drift in either direction.
          await pump(
            Builder(
              builder: (context) => manualPairingDesign(
                AppLocalizations.of(context)!,
                context,
                state,
              ),
            ),
          );
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/manual_pairing_$name.png'),
          );
          final approved = await tester.runAsync(
            () => tester
                .firstRenderObject<RenderRepaintBoundary>(find.byKey(boundary))
                .toImage(),
          );
          addTearDown(approved!.dispose);
          final now = DateTime(2026, 10, 24, 12);
          final session = ManualSession(
            ManualPairingWaitingForServer(
              designManualPairingCommand,
              now.add(const Duration(minutes: 10)),
            ),
          );
          final pasteFixture =
              E2eControllerFixture<PairingController, PairingState>(
                () => PairingController((ref) => PasteActions()),
              );

          await pump(
            pasteFixture.scope(
              PairingScreen(
                controllerProvider: pasteFixture.provider,
                manualController: session,
                now: () => now,
              ),
            ),
          );
          if (state == 'revealed') {
            final l = await AppLocalizations.delegate.load(const Locale('en'));
            await tester.tap(find.text(l.e2eManualPairSelfHostedLink));
            await tester.pump();
          }
          if (state == 'expired') {
            session.show(const ManualPairingExpired());
          }
          if (state == 'paired') {
            session.show(const ManualPairingPaired('fixture-binding'));
          }
          await tester.pump(const Duration(seconds: 2));
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/manual_pairing_$name.png'),
          );
          await expectLater(
            find.byKey(boundary),
            matchesReferenceImage(approved),
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          pasteFixture.container.dispose();
          session.dispose();
        });
      }
    }
  }
}
