// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/core/widgets/section_header.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart'
    show ApiProvider;
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart'
    show RestoreSource;
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/budget_settings_sheet.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/support_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

// Settings copy that used to be hardcoded English. Each case renders a
// non-English locale whose translation differs from English, so restoring
// the literal fails the expectation.

class _MockBudgetNotifier extends Mock implements BudgetNotifier {}

class _PinLockService extends AppLockService {
  @override
  AppLockState build() {
    return const AppLockState(
      settings: AppLockSettings(mode: AppLockMode.pin),
      isResolved: true,
    );
  }

  @override
  Future<int> getPinLength() async => 4;

  @override
  Future<bool> hasPin() async => true;
}

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('desktop settings shell localizes Support and close', (
    tester,
  ) async {
    AppConfig.debugApplePureByokOverride = true;
    addTearDown(() => AppConfig.debugApplePureByokOverride = null);
    final (overrides: overrides, db: _) = createTestOverrides();
    // Japanese keeps the rail header short enough for the test font.
    final l10n = lookupAppLocalizations(const Locale('ja'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ja'),
        overrides: [...overrides, ...streamOverrides()],
        child: const DesktopSettingsShell(
          initialCategory: SettingsCategory.support,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Rail entry plus the category page title.
    expect(find.text(l10n.settingsSupport), findsNWidgets(2));
    expect(find.text(l10n.tipJarTitle), findsOneWidget);
    expect(find.text(l10n.tipJarSettingsSubtitle), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is Interactive && w.semanticLabel == l10n.closeSettings,
      ),
      findsOneWidget,
    );
    expect(find.text('Support'), findsNothing);
  });

  testWidgets('mobile support section header is localized', (tester) async {
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [...overrides, ...streamOverrides()],
        child: const Scaffold(body: SupportSection()),
      ),
    );
    await tester.pump();

    expect(
      find.byWidgetPredicate(
        (w) => w is SectionHeader && w.label == l10n.settingsSupport,
      ),
      findsOneWidget,
    );
    expect(find.text(l10n.tipJarSettingsSubtitle), findsOneWidget);
  });

  testWidgets('lock screen title and keypad backspace are localized', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [appLockServiceProvider.overrideWith(_PinLockService.new)],
        child: LockScreen(onUnlock: () {}),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.lockScreenTitle), findsOneWidget);
    expect(find.bySemanticsLabel(l10n.lockScreenBackspace), findsOneWidget);
    expect(find.text('UnboundChat is Locked'), findsNothing);
    semantics.dispose();
  });

  testWidgets('app lock PIN section header uses the localized PIN label', (
    tester,
  ) async {
    // Arabic spells the PIN mode out ("رمز PIN"), unlike most locales.
    final l10n = lookupAppLocalizations(const Locale('ar'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: [appLockServiceProvider.overrideWith(_PinLockService.new)],
        child: const AppLockSettingsScreen(),
      ),
    );
    await tester.pump();

    expect(
      find.byWidgetPredicate(
        (w) => w is SectionHeader && w.label == l10n.appLockModePin,
      ),
      findsOneWidget,
    );
  });

  testWidgets('budget spending chips are localized', (tester) async {
    final notifier = _MockBudgetNotifier();
    when(() => notifier.dailySpend).thenReturn(0);
    when(() => notifier.weeklySpend).thenReturn(0);
    when(() => notifier.monthlySpend).thenReturn(0);
    when(() => notifier.pendingSpend).thenReturn(const CostReservationTotals());
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: overrides,
        child: Scaffold(
          body: BudgetSettingsSheet(
            budget: const BudgetSettings(),
            notifier: notifier,
            asPane: true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.budgetSpendDay), findsOneWidget);
    expect(find.text(l10n.budgetSpendWeek), findsOneWidget);
    expect(find.text(l10n.budgetSpendMonth), findsOneWidget);
    expect(find.text('Day'), findsNothing);
  });

  testWidgets('restore import section header is localized', (tester) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('fr'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('fr'),
        overrides: [...overrides, ...streamOverrides()],
        child: const RestoreScreen(source: RestoreSource.all),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      find.byWidgetPredicate(
        (w) => w is SectionHeader && w.label == l10n.restoreImportSection,
      ),
      findsOneWidget,
    );
    expect(find.text('IMPORT'), findsNothing);
  });

  testWidgets('API key visibility toggle is localized', (tester) async {
    final semantics = tester.ensureSemantics();
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [...overrides, ...streamOverrides()],
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.bySemanticsLabel(l10n.showApiKey), findsOneWidget);
    semantics.dispose();
  });
}
