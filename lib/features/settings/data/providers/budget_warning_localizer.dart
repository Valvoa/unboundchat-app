// SPDX-License-Identifier: MIT
import '../../../../l10n/app_localizations.dart';
import 'budget_provider.dart';

/// Render a typed budget warning with the selected app localizations.
String localizeBudgetWarning(
  BudgetWarning? warning,
  AppLocalizations localizations,
) {
  if (warning == null) return localizations.budgetExceeded;
  return switch (warning) {
    // The cap is still enforced; only the reason differs from real overspend.
    BudgetSpendingUnavailableWarning(
      pendingReason: BudgetPendingReason.unsettledCost,
    ) =>
      localizations.budgetPendingCostBlocked,
    BudgetSpendingUnavailableWarning() =>
      localizations.budgetSpendingUnavailableBlocked,
    BudgetLimitsWarning(:final periods, :final source) => _localizeLimits(
      periods,
      source,
      localizations,
    ),
  };
}

String _localizeLimits(
  List<BudgetPeriodWarning> periods,
  BudgetSource source,
  AppLocalizations localizations,
) {
  final lines = periods
      .map((period) => _localizePeriod(period, localizations))
      .toList();
  final sourceLine = switch (source) {
    BudgetSource.openRouter => localizations.budgetSourceOpenRouter,
    BudgetSource.local => localizations.budgetSourceEstimatedOffline,
    BudgetSource.unavailable => null,
  };
  if (sourceLine != null) lines.add(sourceLine);
  return lines.join('\n');
}

String _localizePeriod(
  BudgetPeriodWarning warning,
  AppLocalizations localizations,
) {
  final spent = _formatBudgetMoney(warning.spent);
  final limit = _formatBudgetMoney(warning.limit);
  return switch ((warning.period, warning.level)) {
    (BudgetPeriod.daily, BudgetWarningLevel.exceeded) =>
      localizations.budgetDailyExceeded(spent, limit),
    (BudgetPeriod.daily, BudgetWarningLevel.warning) =>
      localizations.budgetDailyWarning(spent, limit, warning.percent),
    (BudgetPeriod.weekly, BudgetWarningLevel.exceeded) =>
      localizations.budgetWeeklyExceeded(spent, limit),
    (BudgetPeriod.weekly, BudgetWarningLevel.warning) =>
      localizations.budgetWeeklyWarning(spent, limit, warning.percent),
    (BudgetPeriod.monthly, BudgetWarningLevel.exceeded) =>
      localizations.budgetMonthlyExceeded(spent, limit),
    (BudgetPeriod.monthly, BudgetWarningLevel.warning) =>
      localizations.budgetMonthlyWarning(spent, limit, warning.percent),
  };
}

String _formatBudgetMoney(double value) => '\$${value.toStringAsFixed(2)}';
