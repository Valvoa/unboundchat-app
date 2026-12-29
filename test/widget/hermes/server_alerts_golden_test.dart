// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_server_alerts_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/features/subscription/data/providers/server_alert_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
  });
  tearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);
  for (final paid in [true, false]) {
    for (final brightness in Brightness.values) {
      for (final form in DesignGoldenFormFactor.values) {
        testWidgets('alerts paid=$paid ${brightness.name} ${form.name}', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, form);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: form,
            tickerModeEnabled: true,
            overrides: [
              cloudPlansLiveProvider.overrideWithValue(true),
              serverAlertsPaidProvider.overrideWithValue(paid),
            ],
            home: Builder(
              builder: (context) {
                final l = AppLocalizations.of(context)!;
                return SettingsScaffold(
                  title: l.hermes,
                  child: ListView(
                    padding: const EdgeInsets.only(top: AppSpacing.l),
                    children: [
                      SettingsCard(
                        children: [
                          SettingsRow(
                            icon: AppIcons.lock,
                            title: l.hermesModeEncryptedChoiceTitle,
                            subtitle: l.hermesModeEncryptedChoiceBody,
                            subtitleMaxLines: null,
                            onTap: () {},
                          ),
                          SettingsRow(
                            icon: AppIcons.code,
                            title: l.hermesRichAnswersTitle,
                            onTap: () {},
                          ),
                          const HermesServerAlertsRow(),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          );
          if (paid) {
            final container = ProviderScope.containerOf(
              tester.element(find.byType(HermesServerAlertsRow)),
            );
            await tester.runAsync(
              () => container.read(serverAlertsEnabledProvider.future),
            );
          }
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(SettingsScaffold),
            matchesGoldenFile(
              'goldens/server_alerts_${paid ? 'pro' : 'free'}_${brightness.name}_${form.name}.png',
            ),
          );
        });
      }
    }
  }
}
