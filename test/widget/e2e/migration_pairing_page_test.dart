// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/e2e/presentation/migration_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import 'manual_pairing_test_support.dart';
import 'migration_removal_test_support.dart';

void main() {
  testWidgets('migration wizard scopes both pairing paths to the legacy id', (
    tester,
  ) async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
    const source = 'gw-enrolled-simple';
    final manualSources = <String?>[], qrSources = <String?>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...migrationManagementOverrides(MigrationRemote()),
          manualPairingControllerProvider.overrideWith((ref, legacySource) {
            manualSources.add(legacySource);
            final controller = ManualPairingController(
              ownerForOperation: (_) => throw StateError('Already paired'),
              mailbox: (_, _, _, _) async => throw StateError('Already paired'),
              onPaired: (_) async {},
              mailboxUrl: 'wss://mailbox.example/e2e/v1',
            )..state = const ManualPairingPaired('gw-encrypted');
            ref.onDispose(controller.dispose);
            return controller;
          }),
          e2ePairingControllerProvider.overrideWith2((legacySource) {
            qrSources.add(legacySource);
            final controller = PairingController((ref) => PasteActions());
            return controller;
          }),
        ],
        child: const HermesE2eMigrationScreen(
          legacyGatewayId: source,
          label: 'Hermes',
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(
      tester.element(find.byType(HermesE2eMigrationScreen)),
    )!;
    await tester.tap(find.text(l.e2ePairingTitle));
    await tester.pumpAndSettle();
    expect(manualSources, [source]);
    expect(qrSources, [source]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
