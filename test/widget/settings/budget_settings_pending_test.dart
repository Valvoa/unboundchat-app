// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/budget_settings_sheet.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pixel_meter.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../helpers/test_app.dart';

/// Only the figures the sheet reads; never attached to a container.
class _Budget extends BudgetNotifier {
  _Budget(this.pendingSpend);

  @override
  final CostReservationTotals pendingSpend;

  @override
  double get dailySpend => 0.42;

  @override
  double get weeklySpend => 0.42;

  @override
  double get monthlySpend => 0.42;
}

class _WarningBudget extends _Budget {
  _WarningBudget() : super(const CostReservationTotals());

  @override
  double get monthlySpend => 8.5;
}

class _SavingBudget extends _Budget {
  _SavingBudget() : super(const CostReservationTotals());
  final result = Completer<BudgetSaveOutcome>();
  int saves = 0;
  @override
  Future<BudgetSaveOutcome> updateSettings(
    BudgetSettings settings, {
    LocalDataIdentity? expectedIdentity,
  }) {
    saves++;
    return result.future;
  }
}

void main() {
  const locale = Locale('de');
  final de = lookupAppLocalizations(locale);

  Future<void> pumpSheet(
    WidgetTester tester,
    CostReservationTotals pending,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        locale: locale,
        overrides: const [],
        child: Scaffold(
          body: BudgetSettingsSheet(
            budget: const BudgetSettings(dailyLimit: 1, isResolved: true),
            notifier: _Budget(pending),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  for (final fails in [false, true]) {
    testWidgets(
      'sheet waits for persistence and ${fails ? 'allows retry on failure' : 'closes on success'}',
      (tester) async {
        await initTestPreferences();
        final budget = _SavingBudget();
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        body: BudgetSettingsSheet(
                          budget: const BudgetSettings(
                            dailyLimit: 1,
                            isResolved: true,
                          ),
                          notifier: budget,
                        ),
                      ),
                    ),
                  ),
                  child: const Text('Open budget'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open budget'));
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(BudgetSettingsSheet)),
        )!;
        await tester.ensureVisible(find.text(l10n.save));
        await tester.tap(find.text(l10n.save));
        await tester.pump();
        expect(find.byType(BudgetSettingsSheet), findsOneWidget);
        expect(find.text(l10n.settingsSaved), findsNothing);
        await tester.tap(find.text(l10n.save));
        expect(budget.saves, 1);
        if (fails) {
          budget.result.complete(BudgetSaveOutcome.failed);
        } else {
          budget.result.complete(BudgetSaveOutcome.saved);
        }
        await tester.pumpAndSettle();
        expect(
          find.byType(BudgetSettingsSheet),
          fails ? findsOneWidget : findsNothing,
        );
        if (fails) {
          expect(find.textContaining('Failed to save'), findsOneWidget);
        }
      },
    );
  }

  testWidgets('priced pending cost is shown apart from settled spend', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpSheet(
      tester,
      const CostReservationTotals(daily: 0.1, weekly: 0.1, monthly: 0.1),
    );

    final pendingText = de.budgetPendingAmount(r'$0.10');
    expect(find.text(r'$0.42'), findsNWidgets(4));
    expect(find.text(pendingText), findsNWidgets(3));
    expect(find.text(de.budgetPendingNote), findsOneWidget);
    expect(
      find.bySemanticsLabel('${de.budgetSpendDay}, \$0.42, $pendingText'),
      findsOneWidget,
    );
    semantics.dispose();
  });

  testWidgets('a hold without a known price is shown as pending', (
    tester,
  ) async {
    await pumpSheet(tester, const CostReservationTotals(unpricedDaily: true));

    expect(find.text(de.budgetPendingUnpriced), findsOneWidget);
    expect(find.text(de.budgetPendingNote), findsOneWidget);
  });

  testWidgets('nothing pending shows only settled spend', (tester) async {
    await pumpSheet(tester, const CostReservationTotals());

    expect(find.text(r'$0.42'), findsNWidgets(4));
    expect(find.textContaining('+'), findsNothing);
    expect(find.text(de.budgetPendingUnpriced), findsNothing);
    expect(find.text(de.budgetPendingNote), findsNothing);
  });

  testWidgets('meter turns warning above eighty percent', (tester) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: BudgetSettingsSheet(
            budget: const BudgetSettings(monthlyLimit: 10, isResolved: true),
            notifier: _WarningBudget(),
          ),
        ),
      ),
    );
    final meter = tester.widget<SegmentMeter>(find.byType(SegmentMeter));
    expect(
      meter.fillColor,
      tester.element(find.byType(SegmentMeter)).chroma.warning,
    );
  });
}
