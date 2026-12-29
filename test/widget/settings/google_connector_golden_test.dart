// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_consent_plan.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/google_connector_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  final date = DateTime(2026, 9, 28, 10);
  final account = ConnectorAccountSummary(
    id: 1,
    accountUuid: 'golden-account',
    provider: ConnectorProviderType.googleDrive,
    status: ConnectorAccountStatus.connected,
    grantedScopes: requiredGoogleConnectorScopesForOperations([
      GoogleConnectorOperation.calendarEventsRead,
      GoogleConnectorOperation.calendarListRead,
    ]),
    displayEmail: 'marko@example.com',
    createdAt: date,
    updatedAt: date,
  );
  final snapshot = GoogleConnectorSettingsSnapshot(
    accounts: [account],
    primaryAccount: account,
    status: GoogleConnectorSettingsStatus.connected,
    grantedProducts: {
      GoogleConnectorProduct.drive,
      GoogleConnectorProduct.gmail,
      GoogleConnectorProduct.calendar,
    },
    productAccess: {
      for (final product in GoogleConnectorProduct.values)
        product: const GoogleConnectorProductAccess(
          readGranted: true,
          writeGranted: false,
          writeSupported: true,
        ),
    },
    lastRefreshAt: date,
  );

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} Google connector golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              googleConnectorSettingsSnapshotProvider.overrideWithValue(
                AsyncData(snapshot),
              ),
            ],
            home: const GoogleConnectorSettingsScreen(),
          );
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(GoogleConnectorSettingsScreen),
            matchesGoldenFile(
              'goldens/google_connector_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  testWidgets('desktop Google Reconnect dialog with two retained writes', (
    tester,
  ) async {
    const formFactor = DesignGoldenFormFactor.desktop;
    final account = _goldenAccount(date, [
      for (final read in googleConnectorReadOperations)
        if (read != GoogleConnectorOperation.calendarListRead) read,
      GoogleConnectorOperation.gmailDraftCreate,
      GoogleConnectorOperation.calendarEventsWrite,
    ]);
    final snapshot = GoogleConnectorSettingsSnapshot.fromAccounts(
      accounts: [account],
      cursors: [],
    );
    prepareDesignGoldenViewport(tester, formFactor);
    // Keep the entire permission list and actions in the desktop capture.
    tester.view.physicalSize = const Size(2560, 3000);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: formFactor,
      overrides: [
        googleConnectorSettingsSnapshotProvider.overrideWithValue(
          AsyncData(snapshot),
        ),
        googleConnectorSettingsControllerProvider.overrideWith(
          _GoldenConsentController.new,
        ),
      ],
      home: const GoogleConnectorSettingsScreen(),
    );
    await tester.pumpAndSettle();
    final reconnect = find.text('Reconnect');
    await tester.ensureVisible(reconnect);
    await tester.tap(reconnect);
    await tester.pumpAndSettle();

    final l10n = AppLocalizationsEn();
    final dialog = find.byType(AppDialog);
    for (final operation in [
      l10n.googleConnectorOperationGmailDraftCreate,
      l10n.googleConnectorOperationCalendarEventsWrite,
    ]) {
      expect(
        find
            .descendant(
              of: dialog,
              matching: find.text(
                l10n.googleConnectorConsentWriteBody(operation),
              ),
            )
            .hitTestable(),
        findsOneWidget,
      );
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/google_connector_reconnect_light_desktop.png'),
    );
  });
}

ConnectorAccountSummary _goldenAccount(
  DateTime date,
  Iterable<GoogleConnectorOperation> operations,
) => ConnectorAccountSummary(
  id: 1,
  accountUuid: 'golden-account',
  provider: ConnectorProviderType.googleDrive,
  status: ConnectorAccountStatus.connected,
  grantedScopes: requiredGoogleConnectorScopesForOperations(operations),
  displayEmail: 'person@example.test',
  createdAt: date,
  updatedAt: date,
);

class _GoldenConsentController extends GoogleConnectorSettingsController {
  @override
  GoogleConnectorSettingsActionState build() =>
      const GoogleConnectorSettingsActionState();

  @override
  Future<GoogleConnectorConsentPlan> prepareConsent({
    required ConnectorAccountSummary? targetAccount,
    GoogleConnectorProduct? writeProduct,
  }) async => GoogleConnectorConsentPlan(
    targetAccount: targetAccount,
    targetProviderAccountIdHash: 'synthetic-hash',
    writeProduct: writeProduct,
    desktop: true,
  );
}
