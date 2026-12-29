// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../e2e/migration_removal_test_support.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final known in [false, true]) {
    testWidgets(
      'management shows removal only with local migration knowledge known=$known',
      (tester) async {
        await initTestPreferences(
          values: {
            if (known)
              HermesMigrationStore.storageKey: jsonEncode({
                migrationSource: 'encrypted',
              }),
          },
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final remote = MigrationRemote();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...migrationManagementOverrides(remote),
              e2ePushRegistrationProvider.overrideWithValue(null),
              e2eUsableGatewayIdsProvider.overrideWithValue({}),
              hermesModelAccessSummaryProvider.overrideWith((_, _) => null),
              byocReleasePinsProvider.overrideWithValue(null),
            ],
            child: const HermesManagementScreen(),
          ),
        );
        await tester.pumpAndSettle();
        final l = AppLocalizations.of(
          tester.element(find.byType(HermesManagementScreen)),
        )!;
        expect(
          find.text(l.hermesMigrationReplaced),
          known ? findsOneWidget : findsNothing,
        );
        expect(
          find.byKey(const ValueKey('hermes-migration-remove-$otherSimple')),
          findsNothing,
        );
        if (known) {
          await tester.tap(
            find.byKey(
              const ValueKey('hermes-migration-remove-$migrationSource'),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.text(
              l.agentRemoveSimpleBody(
                '${l.hermes} · …${migrationSource.substring(3)}',
              ),
            ),
            findsOneWidget,
          );
          await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
          await tester.pumpAndSettle();
          expect(remote.revoked, [migrationSource]);
          expect(
            logs.any(
              (s) =>
                  s.contains('action=removed') &&
                  s.contains('source=management'),
            ),
            isTrue,
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final desktop in [false, true]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('Remove stays readable with desktop=$desktop scale=$scale', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = Size(desktop ? 1280 : 360, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        var activated = false;
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              locale: const Locale('ru'),
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: TextScaler.linear(scale)),
                  child: Scaffold(
                    body: HermesGatewaySection(
                      gateway: HermesManagementGatewayRow(
                        gatewayId: migrationSource,
                        availability:
                            HermesManagementGatewayAvailability.available,
                        connected: false,
                        serverCreatedAt: null,
                        recoveryBlocked: false,
                        channels: const [],
                      ),
                      label: 'Домашний сервер',
                      freshness: HermesTopologyFreshness.none,
                      enabled: true,
                      busy: false,
                      replaced: true,
                      onRevokeGateway: () => activated = true,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final l = await AppLocalizations.delegate.load(const Locale('ru'));
          final warning = find.text(l.hermesMigrationReplaced);
          final remove = find.byKey(
            const ValueKey('hermes-migration-remove-$migrationSource'),
          );
          final button = tester.widget<TextButton>(remove);
          expect(button.style!.minimumSize!.resolve({})!.height, 44);
          final head = find.byType(HermesGatewayHead);
          final name = find.descendant(
            of: head,
            matching: find.text('Домашний сервер'),
          );
          final status = find.text(
            'Hermes · ${l.hermesConnectionAtRefresh(l.notConnected)}',
          );
          expect(
            tester.getTopLeft(warning).dy,
            greaterThanOrEqualTo(tester.getBottomLeft(name).dy),
          );
          if (!desktop) {
            expect(
              tester.getTopLeft(status).dy,
              greaterThanOrEqualTo(tester.getBottomLeft(warning).dy),
            );
            expect(
              tester.getTopLeft(remove).dy,
              greaterThanOrEqualTo(tester.getBottomLeft(status).dy),
            );
            expect(tester.getSize(remove).height, greaterThanOrEqualTo(44));
            expect(tester.getTopLeft(remove).dx, tester.getTopLeft(name).dx);
            expect(
              tester.getTopLeft(find.text(l.hermesMigrationRemove)).dx,
              tester.getTopLeft(name).dx,
            );
          } else {
            expect(
              tester.getTopLeft(remove).dx,
              greaterThan(tester.getBottomRight(warning).dx),
            );
          }
          await tester.tap(remove);
          // The row remains mounted after its action; the wired management test
          // above verifies the actual confirmation and exact revoke target.
          expect(
            find.bySemanticsLabel(l.hermesMigrationRemove),
            findsOneWidget,
          );
          expect(activated, isTrue);
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      });
    }
  }
}
