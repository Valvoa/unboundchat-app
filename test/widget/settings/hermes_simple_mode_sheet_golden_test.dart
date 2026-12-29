// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/presentation/migration_screen.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_simple_mode_sheet.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets(
    'Simple mode carries the synced name into the existing encryption flow',
    (tester) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentDisplayNamesProvider.overrideWithValue({
              'representative-agent': 'Private agent',
            }),
            hermesE2eGatewaysProvider.overrideWith((ref) async => {}),
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.unconfigured,
            ),
            hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
            hermesCachedManagementTopologyProvider.overrideWith(
              (ref) => Stream.value(HermesCachedManagementTopology(const [])),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => showHermesSimpleModeSheet(
                  context,
                  ref,
                  gatewayId: 'representative-agent',
                  onAction: (_) {},
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn on end-to-end encryption'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<HermesE2eMigrationScreen>(
              find.byType(HermesE2eMigrationScreen),
            )
            .label,
        'Private agent',
      );
    },
  );
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('Simple mode ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            hermesE2eGatewaysProvider.overrideWith((ref) async => {}),
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.unconfigured,
            ),
            hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
            hermesCachedManagementTopologyProvider.overrideWith(
              (ref) => Stream.value(HermesCachedManagementTopology(const [])),
            ),
          ],
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, child) => TextButton(
                onPressed: () => showHermesSimpleModeSheet(
                  context,
                  ref,
                  gatewayId: 'representative-agent',
                  onAction: (_) {},
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(Overlay).first,
          matchesGoldenFile(
            'goldens/hermes_simple_mode_sheet_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
