// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_widgets.dart';

import '../../helpers/design_golden_harness.dart';

const _monthly = BillingPackage(
  r'$rc_monthly',
  BillingPeriod.monthly,
  BillingProduct(
    'pro_monthly',
    'Monthly Pro',
    'Monthly Pro',
    5,
    '€5.00',
    'EUR',
    subscriptionPeriod: 'P1M',
  ),
);
const _yearly = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_yearly',
    'Yearly Pro',
    'Yearly Pro',
    40,
    '€40.00',
    'EUR',
    subscriptionPeriod: 'P1Y',
  ),
);

class _PlanPreview extends StatelessWidget {
  const _PlanPreview({this.rtl = false});
  final bool rtl;

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: context.chroma.canvas,
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Align(
          alignment: Alignment.topCenter,
          child: PlanGrid(
            selectedId: 'yearly',
            onSelect: (_) {},
            monthly: _monthly,
            yearly: _yearly,
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    testWidgets('priced plan grid ${brightness.name} mobile golden', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: const _PlanPreview(),
      );
      await expectLater(
        find.byType(Scaffold),
        matchesGoldenFile('goldens/planGrid_${brightness.name}_mobile.png'),
      );
    });
  }
  testWidgets('priced plan grid light mobile RTL golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const _PlanPreview(rtl: true),
    );
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/planGrid_light_mobile_rtl.png'),
    );
  });
}
