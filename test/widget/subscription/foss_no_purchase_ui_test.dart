// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:unboundchat/features/tip_jar/presentation/screens/tip_jar_sheet.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() => AppConfig.debugFossOverride = true);
  tearDown(() => AppConfig.debugFossOverride = null);

  for (final dark in [false, true]) {
    testWidgets(
      'FOSS hides every purchase route before reading products (dark=$dark)',
      (tester) async {
        expect(AppConfig.kSubscriptionsEnabled, isFalse);
        expect(AppConfig.kTipJarEnabled, isFalse);
        expect(PaywallCopy.showPaidFeatureReminders, isFalse);
        expect(aboutSectionTiles().whereType<CheckForUpdatesTile>(), isEmpty);
        for (final screen in <Widget>[
          const SubscriptionScreen(),
          const UpgradePromptSheet(),
          const TipJarSheet(),
          const CheckForUpdatesTile(),
        ]) {
          await tester.pumpWidget(
            createTestApp(
              theme: dark ? ThemeData.dark() : null,
              overrides: [
                revenueCatServiceProvider.overrideWith(
                  (_) => throw StateError('Billing was read'),
                ),
                tipProductsProvider.overrideWith(
                  (_) => throw StateError('Tips were read'),
                ),
              ],
              child: Scaffold(body: screen),
            ),
          );
          await tester.pump();
          expect(find.byType(Text), findsNothing);
          expect(tester.takeException(), isNull);
        }
      },
    );
  }
}
