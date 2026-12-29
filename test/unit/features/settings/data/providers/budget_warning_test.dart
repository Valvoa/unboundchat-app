// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';

void main() {
  test('zero caps produce exceeded warnings without nonfinite percentages', () {
    for (final spent in [0.0, 1.0]) {
      final warning = _limits(
        BudgetWarning.fromBudget(
          status: BudgetStatus.exceeded,
          source: BudgetSource.local,
          settings: const BudgetSettings(
            dailyLimit: 0,
            weeklyLimit: 0,
            monthlyLimit: 0,
            blockOnExceed: true,
          ),
          dailySpend: spent,
          weeklySpend: spent,
          monthlySpend: spent,
        ),
      );
      expect(warning.periods, hasLength(3));
      expect(
        warning.periods.every(
          (p) => p.level == BudgetWarningLevel.exceeded && p.percent == 100,
        ),
        isTrue,
      );
    }
  });

  test('nonfinite or negative caps cannot masquerade as usable budgets', () {
    for (final cap in [double.nan, double.infinity, -1.0]) {
      expect(
        BudgetWarning.fromBudget(
          status: BudgetStatus.exceeded,
          source: BudgetSource.local,
          settings: BudgetSettings(dailyLimit: cap),
          dailySpend: 1,
          weeklySpend: 0,
          monthlySpend: 0,
        ),
        isA<BudgetSpendingUnavailableWarning>(),
      );
    }
  });

  test('typed warning preserves every budget state and period rule', () {
    expect(
      BudgetWarning.fromBudget(
        status: BudgetStatus.ok,
        source: BudgetSource.local,
        settings: const BudgetSettings(dailyLimit: 10),
        dailySpend: 9,
        weeklySpend: 0,
        monthlySpend: 0,
      ),
      isNull,
    );

    expect(
      BudgetWarning.fromBudget(
        status: BudgetStatus.unavailable,
        source: BudgetSource.unavailable,
        settings: const BudgetSettings(dailyLimit: 10),
        dailySpend: 0,
        weeklySpend: 0,
        monthlySpend: 0,
      ),
      isA<BudgetSpendingUnavailableWarning>(),
    );

    final dailyExceeded = _limits(
      BudgetWarning.fromBudget(
        status: BudgetStatus.exceeded,
        source: BudgetSource.openRouter,
        settings: const BudgetSettings(dailyLimit: 10),
        dailySpend: 10,
        weeklySpend: 0,
        monthlySpend: 0,
      ),
    );
    expect(dailyExceeded.source, BudgetSource.openRouter);
    expect(dailyExceeded.periods, hasLength(1));
    expect(
      dailyExceeded.periods.single,
      isA<BudgetPeriodWarning>()
          .having((value) => value.period, 'period', BudgetPeriod.daily)
          .having((value) => value.spent, 'spent', 10)
          .having((value) => value.limit, 'limit', 10)
          .having((value) => value.percent, 'percent', 100)
          .having((value) => value.level, 'level', BudgetWarningLevel.exceeded),
    );

    final thresholdWarning = _limits(
      BudgetWarning.fromBudget(
        status: BudgetStatus.warning,
        source: BudgetSource.local,
        settings: const BudgetSettings(dailyLimit: 10, alertThreshold: 0.8),
        dailySpend: 8,
        weeklySpend: 0,
        monthlySpend: 0,
      ),
    );
    expect(thresholdWarning.periods.single.percent, 80);
    expect(thresholdWarning.periods.single.level, BudgetWarningLevel.warning);

    final allPeriods = _limits(
      BudgetWarning.fromBudget(
        status: BudgetStatus.exceeded,
        source: BudgetSource.local,
        settings: const BudgetSettings(
          dailyLimit: 10,
          weeklyLimit: 20,
          monthlyLimit: 30,
        ),
        dailySpend: 10,
        weeklySpend: 18,
        monthlySpend: 45,
      ),
    );
    expect(allPeriods.periods.map((value) => value.period), [
      BudgetPeriod.daily,
      BudgetPeriod.weekly,
      BudgetPeriod.monthly,
    ]);
    expect(allPeriods.periods.map((value) => value.level), [
      BudgetWarningLevel.exceeded,
      BudgetWarningLevel.warning,
      BudgetWarningLevel.exceeded,
    ]);
    expect(allPeriods.periods.map((value) => value.percent), [100, 90, 150]);

    final nullLimitSkipped = _limits(
      BudgetWarning.fromBudget(
        status: BudgetStatus.exceeded,
        source: BudgetSource.local,
        settings: const BudgetSettings(weeklyLimit: 10),
        dailySpend: 100,
        weeklySpend: 10,
        monthlySpend: 100,
      ),
    );
    expect(nullLimitSkipped.periods.map((value) => value.period), [
      BudgetPeriod.weekly,
    ]);
  });
}

BudgetLimitsWarning _limits(BudgetWarning? warning) {
  expect(warning, isA<BudgetLimitsWarning>());
  return warning! as BudgetLimitsWarning;
}
