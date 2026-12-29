// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/data/providers/budget_warning_localizer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_zh.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

final class _TestLocaleNotifier extends LocaleNotifier {
  _TestLocaleNotifier(this.initialLocale);

  final Locale? initialLocale;

  @override
  Locale? build() => initialLocale;

  void select(Locale locale) {
    state = locale;
  }
}

void main() {
  test(
    'budget localizer uses every typed case and standalone source lines',
    () {
      final localizations = lookupAppLocalizations(const Locale('en'));
      final periods = [
        const BudgetPeriodWarning(
          period: BudgetPeriod.daily,
          spent: 12.345,
          limit: 10,
          percent: 123,
          level: BudgetWarningLevel.exceeded,
        ),
        const BudgetPeriodWarning(
          period: BudgetPeriod.weekly,
          spent: 8,
          limit: 10,
          percent: 80,
          level: BudgetWarningLevel.warning,
        ),
        const BudgetPeriodWarning(
          period: BudgetPeriod.monthly,
          spent: 25,
          limit: 20,
          percent: 125,
          level: BudgetWarningLevel.exceeded,
        ),
      ];

      expect(
        localizeBudgetWarning(null, localizations),
        localizations.budgetExceeded,
      );
      expect(
        localizeBudgetWarning(
          const BudgetSpendingUnavailableWarning(),
          localizations,
        ),
        localizations.budgetSpendingUnavailableBlocked,
      );
      expect(
        localizeBudgetWarning(
          BudgetLimitsWarning(
            periods: periods,
            source: BudgetSource.openRouter,
          ),
          localizations,
        ),
        [
          localizations.budgetDailyExceeded(r'$12.35', r'$10.00'),
          localizations.budgetWeeklyWarning(r'$8.00', r'$10.00', 80),
          localizations.budgetMonthlyExceeded(r'$25.00', r'$20.00'),
          localizations.budgetSourceOpenRouter,
        ].join('\n'),
      );
      expect(
        localizeBudgetWarning(
          BudgetLimitsWarning(
            periods: [periods.first],
            source: BudgetSource.local,
          ),
          localizations,
        ),
        [
          localizations.budgetDailyExceeded(r'$12.35', r'$10.00'),
          localizations.budgetSourceEstimatedOffline,
        ].join('\n'),
      );
      expect(
        localizeBudgetWarning(
          BudgetLimitsWarning(
            periods: [periods.first],
            source: BudgetSource.unavailable,
          ),
          localizations,
        ),
        localizations.budgetDailyExceeded(r'$12.35', r'$10.00'),
      );
    },
  );

  test(
    'localizations provider follows locale changes and maps zh-Hant to zh-TW',
    () {
      final localeNotifier = _TestLocaleNotifier(const Locale('en'));
      final container = ProviderContainer(
        overrides: [localeProvider.overrideWith(() => localeNotifier)],
      );
      addTearDown(container.dispose);

      expect(
        container.read(appLocalizationsProvider).budgetExceeded,
        lookupAppLocalizations(const Locale('en')).budgetExceeded,
      );

      localeNotifier.select(const Locale('de'));
      expect(
        container.read(appLocalizationsProvider).budgetExceeded,
        lookupAppLocalizations(const Locale('de')).budgetExceeded,
      );

      localeNotifier.select(
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
      );
      final traditional = container.read(appLocalizationsProvider);
      expect(traditional.runtimeType, AppLocalizationsZhTw);
      expect(traditional.runtimeType, isNot(AppLocalizationsZh));
    },
  );
}
