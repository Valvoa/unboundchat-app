// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import 'manual_pairing_design_capture_test.dart'
    show designManualPairingCommand;
import 'manual_pairing_test_support.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final width in [320.0, 412.0]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'manual pairing $width ${brightness.name} 1.3 reduced motion',
        (tester) async {
          tester.view.physicalSize = Size(width, 640);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final now = DateTime(2026, 10, 30);
          final session = ManualSession(
            ManualPairingWaitingForServer(
              designManualPairingCommand,
              now.add(const Duration(minutes: 10)),
            ),
          );
          final actions = PasteActions();
          final pasteFixture =
              E2eControllerFixture<PairingController, PairingState>(
                () => PairingController((ref) => actions),
              );

          final semantics = tester.ensureSemantics();
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: DesignGoldenFormFactor.mobile,
            textScale: 1.3,
            home: pasteFixture.scope(
              PairingScreen(
                controllerProvider: pasteFixture.provider,
                manualController: session,
                now: () => now,
              ),
            ),
          );
          final l = await AppLocalizations.delegate.load(const Locale('en'));
          expect(find.byType(TextField), findsNothing);
          await tester.ensureVisible(find.text(l.e2eManualPairSelfHostedLink));
          await tester.pump();
          final link = find.bySemanticsLabel(l.e2eManualPairSelfHostedLink);
          expect(tester.getSize(link).height, greaterThanOrEqualTo(44));
          expect(tester.getSemantics(link).flagsCollection.isButton, isTrue);
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(link);
          await tester.tap(link);
          await tester.pump();
          expect(find.byType(TextField), findsOneWidget);
          expect(
            find.text(l.e2eManualPairSelfHostedHeader.toUpperCase()),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await tester.enterText(
            find.byType(TextField),
            'public-paste-fixture',
          );
          await tester.ensureVisible(find.text(l.continueButton));
          await tester.tap(find.text(l.continueButton));
          await tester.pump();
          expect(actions.starts, 1);
          expect(session.cancels, 1);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          pasteFixture.container.dispose();
          session.dispose();
          semantics.dispose();
        },
      );
    }
  }
}
