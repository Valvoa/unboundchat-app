// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/shared/providers/cloud_account_link_provider.dart';
import 'package:unboundchat/shared/widgets/cloud_account_card.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'account_gate_fixture.dart';

class _GoldenLink extends CloudAccountLinkController {
  _GoldenLink(this.fixture);
  final CloudAccountLinkState fixture;
  @override
  CloudAccountLinkState build() => fixture;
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
        for (final phase in CloudAccountPhase.values) {
          testWidgets(
            'Cloud account $locale ${brightness.name} ${form.name} ${phase.name}',
            (tester) async {
              tester.view.physicalSize = Size(
                form.isDesktop ? 1280 : 360,
                phase == CloudAccountPhase.offer ? 1260 : 800,
              );
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.reset);
              final fixture = AccountGateFixture()..pro = true;
              if (phase != CloudAccountPhase.offer) fixture.user = gateUser;
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: form,
                locale: Locale(locale),
                home: const SubscriptionScreen(),
                overrides: [
                  ...fixture.overrides,
                  cloudAccountLinkProvider.overrideWith(
                    () => _GoldenLink(
                      CloudAccountLinkState(
                        phase,
                        deviceStatus: phase == CloudAccountPhase.offer
                            ? null
                            : fixture.status,
                      ),
                    ),
                  ),
                ],
              );
              await tester.pumpAndSettle();
              if (phase == CloudAccountPhase.done) {
                await tester.scrollUntilVisible(
                  find.text(
                    locale == 'en'
                        ? 'Subscription Linked'
                        : 'Подписка привязана',
                  ),
                  250,
                  scrollable: find.byType(Scrollable).first,
                );
                await tester.pumpAndSettle();
                expect(find.byType(CloudAccountCard), findsNothing);
              } else {
                expect(find.byType(CloudAccountCard), findsOneWidget);
              }
              await expectLater(
                find.byType(Overlay).first,
                matchesGoldenFile(
                  'goldens/cloud_account_${locale}_${brightness.name}_${form.name}_${phase.name}.png',
                ),
              );
            },
          );
        }
      }
    }
  }
}
