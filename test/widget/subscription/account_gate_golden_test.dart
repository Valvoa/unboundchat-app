// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/shared/widgets/account_gate_sheet.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_widgets.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'account_gate_fixture.dart';

enum _State {
  signedOut,
  purchase,
  preparing,
  emailPreparing,
  failed,
  restore,
  webRestore,
  alreadyPro,
  storePro,
  upgradePreparing,
  upgradeFailed,
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final form in DesignGoldenFormFactor.values) {
        for (final state in _State.values) {
          if (state == _State.webRestore && !form.isDesktop) continue;
          if (state == _State.restore && form.isDesktop) continue;
          testWidgets(
            'cloud gate $locale ${brightness.name} ${form.name} ${state.name}',
            (tester) async {
              final size = form.isDesktop
                  ? const Size(1280, 1000)
                  : Size(360, state == _State.signedOut ? 1260 : 800);
              tester.view.physicalSize = size;
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.reset);
              final pending = Completer<bool>();
              final fixture = AccountGateFixture()..offersTrial = true;
              final fromUpgrade =
                  state == _State.upgradePreparing ||
                  state == _State.upgradeFailed;
              final preparing =
                  state == _State.preparing ||
                  state == _State.emailPreparing ||
                  state == _State.upgradePreparing;
              final failed =
                  state == _State.failed || state == _State.upgradeFailed;
              if (state == _State.alreadyPro) {
                fixture.prepare = () async => true;
              }
              if (state == _State.storePro && form.isDesktop) {
                fixture.pro = true;
              }
              if (state == _State.storePro) {
                fixture.restoreResult = PurchaseSuccess(
                  SubscriptionStatus.free(),
                );
              }
              if (preparing || failed) {
                fixture.prepare = () => pending.future;
              }
              if (state == _State.emailPreparing) {
                fixture.accountUser = gateEmailUser;
              }
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: form,
                locale: Locale(locale),
                home: fromUpgrade
                    ? const Scaffold(body: UpgradePromptSheet())
                    : const SubscriptionScreen(),
                overrides: fixture.overrides,
              );
              await tester.pumpAndSettle();
              fixture.container = ProviderScope.containerOf(
                tester.element(find.byType(Scaffold)),
              );
              final l10n = AppLocalizations.of(
                tester.element(find.byType(Scaffold)),
              )!;
              expect(find.text(l10n.priceUnavailable), findsNothing);
              if (state == _State.purchase ||
                  state == _State.preparing ||
                  state == _State.emailPreparing ||
                  state == _State.failed ||
                  state == _State.alreadyPro ||
                  fromUpgrade) {
                final cta = find.byType(CtaButton).hitTestable();
                await tester.scrollUntilVisible(
                  cta,
                  250,
                  scrollable: find.byType(Scrollable).first,
                );
                await tester.tap(cta);
                await tester.pumpAndSettle();
                if (state != _State.purchase) {
                  final signIn = find
                      .descendant(
                        of: find.byType(AccountGateSheet),
                        matching: find.byType(CtaButton),
                      )
                      .last;
                  await tester.tap(signIn);
                  await tester.pump();
                  await tester.pump();
                  if (failed) {
                    pending.completeError(
                      StateError('fixture_identity_unavailable'),
                    );
                    await tester.pumpAndSettle();
                  } else if (state == _State.alreadyPro) {
                    await tester.pumpAndSettle();
                  }
                }
              } else if (state == _State.restore ||
                  state == _State.webRestore ||
                  (state == _State.storePro && !form.isDesktop)) {
                final restore = find.byType(RestoreLink).hitTestable();
                await tester.scrollUntilVisible(
                  restore,
                  250,
                  scrollable: find.byType(Scrollable).first,
                );
                await tester.tap(restore);
                await tester.pumpAndSettle();
              }
              expect(tester.takeException(), isNull);
              if (state == _State.purchase ||
                  state == _State.restore ||
                  state == _State.webRestore) {
                expect(find.byType(AccountGateSheet), findsOneWidget);
                expect(
                  find.text(
                    state == _State.purchase
                        ? l10n.cloudGateTitle
                        : l10n.cloudRestoreTitle,
                  ),
                  findsOneWidget,
                );
              } else if (state == _State.alreadyPro ||
                  state == _State.storePro) {
                expect(find.text(l10n.proPlan), findsOneWidget);
              } else if (preparing) {
                expect(
                  find.text(l10n.cloudGatePreparingCheckout),
                  findsOneWidget,
                );
              } else if (failed) {
                expect(find.byType(AccountGateCheckoutWarning), findsOneWidget);
              }
              await expectLater(
                find.byType(Overlay).first,
                matchesGoldenFile(
                  'goldens/cloud_gate_${locale}_${brightness.name}_${form.name}_${state.name}.png',
                ),
              );
              if (preparing) {
                pending.completeError(StateError('fixture_cleanup'));
                await tester.pumpAndSettle();
              }
            },
          );
        }
      }
    }
  }
}
