// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';

import '../../unit/features/byoc/fixtures.dart';
import 'byoc_setup_screen_test.dart' show loadPreviewFonts, pumpSetup;

void main() {
  setUpAll(loadPreviewFonts);

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('money and hardware use $locale', (tester) async {
      final fixture = SetupFixture();
      fixture.cloud.catalog = [
        const CloudServerType(
          id: 'cx23',
          cores: 2,
          memoryGb: 4,
          architecture: 'x86',
          locations: ['fsn1'],
          prices: [
            CloudPrice(
              hourly: '0.011',
              monthly: '6.8625',
              monthlyIpv4: '0.625',
              currency: 'EUR',
            ),
          ],
        ),
      ];
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('token-canary', remember: false);
      await chooseFixtureModel(controller);
      await pumpSetup(tester, controller, locale: locale, width: 360, scale: 2);
      final l = await AppLocalizations.delegate.load(locale);
      final price = NumberFormat.simpleCurrency(
        locale: locale.toString(),
        name: 'EUR',
      ).format(7.4875);
      expect(find.text(l.byocMonthlyCost(price)), findsWidgets);
      expect(find.text(l.byocAutoPairNotice), findsOneWidget);
      expect(find.textContaining('EUR3'), findsNothing);
      expect(find.text('compact'), findsNothing);
      expect(controller.selected!.cores, 2);
      expect(controller.selected!.memoryGb, 4);
      expect(fixture.cloud.serverCreates, 0);
      expect(tester.takeException(), isNull);
    });
  }

  for (final quote in [
    (currency: 'EUR', expected: '€3.00 per month'),
    (currency: 'USD', expected: r'$3.00 per month'),
    (currency: 'JPY', expected: '¥3 per month'),
  ]) {
    testWidgets('uses API currency ${quote.currency}', (tester) async {
      final fixture = SetupFixture();
      fixture.ocean.catalog = [
        CloudServerType(
          id: 's-2vcpu-4gb',
          cores: 2,
          memoryGb: 4,
          architecture: 'x86',
          prices: [
            CloudPrice(hourly: '0.01', monthly: '3', currency: quote.currency),
          ],
          locations: ['fsn1'],
        ),
      ];
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.digitalOcean);
      await controller.validateToken('token-canary', remember: false);
      await chooseFixtureModel(controller);
      await pumpSetup(tester, controller);
      expect(find.text(quote.expected), findsWidgets);
      expect(find.text('2 vCPU · 4 GB of RAM'), findsWidgets);
      expect(fixture.ocean.serverCreates, 0);
    });
  }
}
