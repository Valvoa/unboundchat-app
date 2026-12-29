// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/budget_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../helpers/test_app.dart';

class _Budget extends BudgetNotifier {
  int saves = 0;
  BudgetSettings? submitted;
  final completion = Completer<BudgetSaveOutcome>();
  @override
  CostReservationTotals get pendingSpend => const CostReservationTotals();
  @override
  double get dailySpend => 0;
  @override
  double get weeklySpend => 0;
  @override
  double get monthlySpend => 0;
  @override
  Future<BudgetSaveOutcome> updateSettings(
    BudgetSettings settings, {
    LocalDataIdentity? expectedIdentity,
  }) {
    saves++;
    submitted = settings;
    return completion.future;
  }
}

void main() {
  final l10n = AppLocalizationsEn();
  Future<void> open(WidgetTester tester, _Budget budget) async {
    await initTestPreferences();
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                builder: (_) => BudgetSettingsSheet(
                  budget: const BudgetSettings(dailyLimit: 10, weeklyLimit: 20),
                  notifier: budget,
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  for (final field in [0, 1, 2]) {
    for (final invalid in ['1,50', 'NaN', 'Infinity', '-1', 'not a number']) {
      testWidgets(
        'invalid amount $invalid in field $field keeps editor and limit',
        (tester) async {
          final budget = _Budget();
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await open(tester, budget);
          await tester.enterText(find.byType(EditableText).at(field), invalid);
          await tester.tap(find.text(l10n.save));
          await tester.pumpAndSettle();
          expect(budget.saves, 0);
          expect(find.text(l10n.uiBlockInvalidNumber), findsOneWidget);
          expect(find.byType(BudgetSettingsSheet), findsOneWidget);
          expect(logs.join('\n'), contains('phase=amount_validation'));
          expect(
            logs.join('\n'),
            contains('errorCode=operation_invalid_argument'),
          );
        },
      );
    }
  }

  for (final outcome in [
    BudgetSaveOutcome.failed,
    BudgetSaveOutcome.ownerChanged,
    BudgetSaveOutcome.unknown,
  ]) {
    testWidgets(
      'save awaits storage, prevents duplicates, and retains editor on $outcome',
      (tester) async {
        final budget = _Budget();
        await open(tester, budget);
        await tester.enterText(find.byType(EditableText).at(0), '0');
        await tester.enterText(find.byType(EditableText).at(1), '');
        await tester.tap(find.text(l10n.save));
        await tester.pump();
        await tester.tap(find.text(l10n.save));
        await tester.pump();
        expect(budget.saves, 1);
        expect(budget.submitted!.dailyLimit, 0);
        expect(budget.submitted!.weeklyLimit, isNull);
        expect(find.text(l10n.settingsSaved), findsNothing);
        expect(find.byType(BudgetSettingsSheet), findsOneWidget);
        budget.completion.complete(outcome);
        await tester.pumpAndSettle();
        expect(find.byType(BudgetSettingsSheet), findsOneWidget);
        expect(
          find.text(
            outcome == BudgetSaveOutcome.unknown
                ? l10n.runtimeFaultTimeout
                : l10n.failedToSave(l10n.unknownError),
          ),
          findsOneWidget,
        );
        expect(find.text(l10n.settingsSaved), findsNothing);
      },
    );
  }

  testWidgets('confirmed save closes editor and reports success', (
    tester,
  ) async {
    final budget = _Budget();
    await open(tester, budget);
    await tester.tap(find.text(l10n.save));
    await tester.pump();
    expect(find.byType(BudgetSettingsSheet), findsOneWidget);
    budget.completion.complete(BudgetSaveOutcome.saved);
    await tester.pumpAndSettle();
    expect(find.byType(BudgetSettingsSheet), findsNothing);
    expect(find.text(l10n.settingsSaved), findsOneWidget);
  });
}
