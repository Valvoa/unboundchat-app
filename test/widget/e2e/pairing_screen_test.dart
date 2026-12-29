// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

class _Actions implements PairingActions {
  int commits = 0, cancels = 0;
  String? binding;
  @override
  Future<PairingComparison> start(String text, String? binding) async {
    this.binding = binding;
    return PairingComparison(
      sas: 'abcd-1234-5678',
      fingerprint: '0123456789abcdef' * 4,
      expires: DateTime(2099),
    );
  }

  @override
  Future<void> confirm() async {
    commits++;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }
}

void main() {
  for (final dark in [false, true]) {
    for (final width in [360.0, 1280.0]) {
      for (final rtl in [false, true]) {
        testWidgets(
          'pairing consent $dark $width RTL=$rtl large text and reduced motion',
          (tester) async {
            tester.view.physicalSize = Size(width, 1100);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            final actions = _Actions();
            final cFixture =
                E2eControllerFixture<PairingController, PairingState>(
                  () => PairingController((ref) => actions),
                );
            final c = cFixture.notifier;
            final semantics = tester.ensureSemantics();
            await tester.pumpWidget(
              cFixture.scope(
                MaterialApp(
                  locale: Locale(rtl ? 'ar' : 'en'),
                  localizationsDelegates:
                      AppLocalizations.localizationsDelegates,
                  supportedLocales: AppLocalizations.supportedLocales,
                  theme: AppTheme.fromSeed(
                    dark ? Colors.cyan : Colors.amber,
                    dark ? Brightness.dark : Brightness.light,
                  ),
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      textScaler: TextScaler.linear(rtl ? 2 : 1),
                      disableAnimations: true,
                    ),
                    child: child!,
                  ),
                  home: PairingScreen(
                    controllerProvider: cFixture.provider,
                    profiles: const [
                      PairingProfile(
                        binding: 'gw-a',
                        label: 'Family — a long private profile name',
                      ),
                      PairingProfile(binding: 'gw-b', label: 'Work'),
                    ],
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(actions.commits, 0);
            await c.start('public fixture', 'gw-a');
            await tester.pumpAndSettle();
            expect(actions.commits, 0);
            expect(find.text('abcd'), findsOneWidget);
            expect(find.text('01234567'), findsNWidgets(4));
            expect(tester.takeException(), isNull);
            final l = await AppLocalizations.delegate.load(
              Locale(rtl ? 'ar' : 'en'),
            );
            final confirm = find.text(l.e2ePairingConfirm);
            await tester.ensureVisible(confirm);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            await tester.tap(confirm);
            await tester.pumpAndSettle();
            expect(actions.commits, 1);
            expect(find.text(l.e2ePairingSuccess), findsOneWidget);
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox());
            await tester.pump();
            cFixture.container.dispose();
            semantics.dispose();
          },
        );
      }
    }
  }
  testWidgets('cancel and route removal never commit', (tester) async {
    final actions = _Actions();
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController((ref) => actions),
        );
    final controller = controllerFixture.notifier;
    await tester.pumpWidget(
      controllerFixture.scope(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.buildLight(),
          home: PairingScreen(controllerProvider: controllerFixture.provider),
        ),
      ),
    );
    await controller.start('public fixture', null);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(actions.commits, 0);
    expect(actions.cancels, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controllerFixture.container.dispose();
  });
}
