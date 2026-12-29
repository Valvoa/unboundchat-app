// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/test_app.dart';

class _Controller extends Mock implements SharedSubscriptionController {}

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
    hasIntroductoryPrice: true,
  ),
);

void main() {
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  for (final (reduce, cancelled, trial) in [
    (false, false, true),
    (true, false, true),
    (false, true, true),
    (false, false, false),
  ]) {
    testWidgets(
      'rain only follows a successful trial; reduced=$reduce cancelled=$cancelled trial=$trial',
      (tester) async {
        final controller = _Controller();
        when(() => controller.isSignedIn).thenReturn(true);
        when(() => controller.purchase(_yearly)).thenAnswer(
          (_) async => SharedSubscriptionActionResult.fromService(
            cancelled
                ? const PurchaseCancelled()
                : PurchaseSuccess(SubscriptionStatus.free()),
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              hasAnyApiKeyProvider.overrideWith((_) async => true),
              sharedSubscriptionControllerProvider.overrideWithValue(
                controller,
              ),
              sharedMonthlyPackageProvider.overrideWith((_) async => null),
              sharedYearlyPackageProvider.overrideWith((_) async => _yearly),
              sharedTrialAvailableProvider.overrideWithValue(trial),
              sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
              sharedSubscriptionLinkedProvider.overrideWithValue(true),
            ],
            child: MaterialApp(
              theme: AppTheme.light,
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(disableAnimations: reduce),
                child: PixelFxHost(child: child!),
              ),
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => unawaited(
                      showAppSheet<void>(
                        context: context,
                        isScrollControlled: true,
                        builder: (_) => const UpgradePromptSheet(),
                      ),
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final primary = find.byType(CtaButton).first;
        await tester.ensureVisible(primary);
        await tester.tap(primary);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        verify(() => controller.purchase(_yearly)).called(1);
        final host = tester.state<PixelFxHostState>(find.byType(PixelFxHost));
        expect(
          host.debugParticleCount,
          reduce || cancelled || !trial ? 0 : greaterThan(0),
        );
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
