// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_server_alerts_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/features/subscription/data/providers/server_alert_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/notifications/server_alert_settings.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/test_app.dart';

class _Subscription extends Mock implements SharedSubscriptionController {}

class _Storage extends Mock implements FlutterSecureStorage {}

void main() {
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() {
    PaywallCopy.debugShowPaidFeatureRemindersOverride = null;
  });

  Future<void> pump(
    WidgetTester tester, {
    required bool paid,
    ServerAlertSettings? settings,
    bool live = true,
  }) async {
    final subscription = _Subscription();
    when(() => subscription.isSignedIn).thenReturn(true);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          cloudPlansLiveProvider.overrideWithValue(live),
          serverAlertsPaidProvider.overrideWithValue(paid),
          if (settings != null)
            serverAlertSettingsProvider.overrideWithValue(settings),
          hasAnyApiKeyProvider.overrideWithValue(const AsyncData(true)),
          sharedSubscriptionControllerProvider.overrideWithValue(subscription),
          sharedMonthlyPackageProvider.overrideWithValue(const AsyncData(null)),
          sharedYearlyPackageProvider.overrideWithValue(const AsyncData(null)),
          sharedTrialAvailableProvider.overrideWithValue(false),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(true),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
        ],
        child: const Scaffold(
          body: SettingsCard(children: [HermesServerAlertsRow()]),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('paid toggle off and on persists; reload sees the choice', (
    tester,
  ) async {
    final settings = ServerAlertSettings(
      identity: const LocalDataIdentity.guest(),
    );
    await pump(tester, paid: true, settings: settings);
    final row = find.byKey(const ValueKey('hermes-server-alerts'));
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect((await settings.read()).enabled, isFalse);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect((await settings.read()).enabled, isTrue);
    expect(tester.widget<SettingsToggleRow>(row).value, isTrue);
  });

  testWidgets(
    'free row opens the existing upgrade prompt and logs its source',
    (tester) async {
      PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await pump(tester, paid: false);
      await tester.tap(
        find.byKey(const ValueKey('hermes-server-alerts-upgrade')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      expect(logs, contains(contains('source=hermes_server_alerts')));
    },
  );

  testWidgets('hidden for everyone until cloud plans are live', (tester) async {
    for (final paid in [true, false]) {
      await pump(tester, paid: paid, live: false);
      expect(
        find.byKey(const ValueKey('hermes-server-alerts-upgrade')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hermes-server-alerts')), findsNothing);
    }
  });

  testWidgets('free row is hidden when the build has no paywall', (
    tester,
  ) async {
    PaywallCopy.debugShowPaidFeatureRemindersOverride = false;
    await pump(tester, paid: false);
    expect(
      find.byKey(const ValueKey('hermes-server-alerts-upgrade')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('hermes-server-alerts')), findsNothing);
  });

  testWidgets('failed toggle keeps the prior choice and logs the failure', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final storage = _Storage();
    when(
      () => storage.read(key: any(named: 'key')),
    ).thenAnswer((_) async => null);
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenThrow(StateError('storage_fault'));
    await pump(
      tester,
      paid: true,
      settings: ServerAlertSettings(
        identity: const LocalDataIdentity.guest(),
        storage: storage,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hermes-server-alerts')));
    await tester.pumpAndSettle();
    expect(logs, contains(contains('operation=settings_toggle')));
    expect(logs, contains(contains('event=api.server_alert.failed')));
    expect(
      tester
          .widget<SettingsToggleRow>(
            find.byKey(const ValueKey('hermes-server-alerts')),
          )
          .value,
      isTrue,
    );
  });
}
