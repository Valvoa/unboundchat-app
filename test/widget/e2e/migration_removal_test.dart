// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/e2e/presentation/legacy_connection_removal_offer.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import 'manual_pairing_test_support.dart';
import 'migration_removal_test_support.dart';

void main() {
  late List<String> logs;
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final migration in [false, true]) {
    for (final manual in [false, true]) {
      testWidgets(
        'offer requires migration and completed pairing manual=$manual migration=$migration',
        (tester) async {
          final session = ManualPairingController(
            ownerForOperation: (_) => throw StateError('Not started'),
            mailbox: (_, _, _, _) async => throw StateError('Not started'),
            onPaired: (_) async {},
            mailboxUrl: '',
          );
          // Use the real routed page, including its explicit migration argument.
          session.state = manual
              ? const ManualPairingPaired('encrypted')
              : const ManualPairingCancelled();
          final qrFixture =
              E2eControllerFixture<PairingController, PairingState>(
                () => PairingController((ref) => PasteActions()),
                overrides: [
                  ...migrationManagementOverrides(MigrationRemote()),
                  manualPairingControllerProvider.overrideWith(
                    (_, _) => session,
                  ),
                ],
                provider: e2ePairingControllerProvider(
                  migration ? migrationSource : null,
                ),
              );
          final qr = qrFixture.notifier;
          await tester.pumpWidget(
            qrFixture.scope(
              createTestApp(
                overrides: const [],
                child: E2ePairingPage(
                  legacyGatewayId: migration ? migrationSource : null,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byType(LegacyConnectionRemovalOffer),
            migration && manual ? findsOneWidget : findsNothing,
          );
          if (!manual) {
            await qr.start('fixture', null);
            await qr.confirm();
          }
          await tester.pumpAndSettle();
          expect(
            find.byType(LegacyConnectionRemovalOffer),
            migration ? findsOneWidget : findsNothing,
          );
          expect(
            logs.where((s) => s.contains('action=shown')),
            hasLength(migration ? 1 : 0),
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          qrFixture.container.dispose();
          session.dispose();
        },
      );
    }
  }

  Future<AppLocalizations> pumpOffer(
    WidgetTester tester,
    MigrationRemote remote,
  ) async {
    final qrFixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController((ref) => PasteActions()),
      overrides: migrationManagementOverrides(remote),
    );
    final qr = qrFixture.notifier;
    await qr.start('fixture', null);
    await qr.confirm();

    await tester.pumpWidget(
      qrFixture.scope(
        createTestApp(
          overrides: const [],
          child: PairingScreen(
            controllerProvider: qrFixture.provider,
            migrationOffer: const LegacyConnectionRemovalOffer(
              gatewayId: migrationSource,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return AppLocalizations.of(tester.element(find.byType(PairingScreen)))!;
  }

  testWidgets(
    'Remove confirms and revokes only the explicitly chosen gateway',
    (tester) async {
      final remote = MigrationRemote();
      final l = await pumpOffer(tester, remote);
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel(l.hermesMigrationRemoveOld), findsOneWidget);
      semantics.dispose();
      await tester.tap(find.text(l.hermesMigrationRemoveOld));
      await tester.pumpAndSettle();
      expect(find.text(l.agentRemoveConfirmTitle), findsOneWidget);
      expect(find.text(l.agentRemoveSimpleBody(l.hermesAgent)), findsOneWidget);
      expect(remote.revoked, isEmpty);
      await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
      await tester.pumpAndSettle();
      expect(remote.revoked, [migrationSource]);
      expect(find.text(l.hermesActionApplied), findsOneWidget);
      expect(find.text(l.hermesMigrationRemoveOld), findsNothing);
      expect(logs.any((s) => s.contains('action=removed')), isTrue);
    },
  );

  for (final keep in [false, true]) {
    testWidgets('Keep or cancel never revokes keep=$keep', (tester) async {
      final remote = MigrationRemote();
      final l = await pumpOffer(tester, remote);
      if (keep) {
        await tester.tap(find.text(l.hermesMigrationKeep));
      } else {
        await tester.tap(find.text(l.hermesMigrationRemoveOld));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('hermes-dialog-cancel')));
      }
      await tester.pumpAndSettle();
      expect(remote.revoked, isEmpty);
      expect(find.text(l.hermesMigrationDeviceNote), findsOneWidget);
      expect(
        logs.any((s) => s.contains('action=${keep ? 'kept' : 'cancelled'}')),
        isTrue,
      );
    });
  }

  for (final timeout in [false, true]) {
    testWidgets('revoke error remains visible and diagnosed timeout=$timeout', (
      tester,
    ) async {
      final remote = MigrationRemote()
        ..failure = HermesRelayTransportException(
          timeout
              ? HermesRelayTransportFailure.timedOut
              : HermesRelayTransportFailure.remoteRejected,
        );
      final l = await pumpOffer(tester, remote);
      await tester.tap(find.text(l.hermesMigrationRemoveOld));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
      await tester.pumpAndSettle();
      expect(remote.revoked, isEmpty);
      expect(find.text(l.hermesMigrationRemoveOld), findsOneWidget);
      expect(find.text(l.hermesActionUncertain), findsOneWidget);
      expect(
        logs.any(
          (s) =>
              s.contains(
                'api.hermes_management.${timeout ? 'timed_out' : 'degraded'}',
              ) &&
              s.contains('errorCode='),
        ),
        isTrue,
      );
    });
  }

  testWidgets('account authority changing during confirmation cannot revoke', (
    tester,
  ) async {
    final remote = MigrationRemote();
    final l = await pumpOffer(tester, remote);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(PairingScreen)),
    );
    await tester.tap(find.text(l.hermesMigrationRemoveOld));
    await tester.pumpAndSettle();
    container.updateOverrides(
      migrationManagementOverrides(
        remote,
        access: HermesManagementAccess.signedOut,
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(remote.revoked, isEmpty);
  });
}
