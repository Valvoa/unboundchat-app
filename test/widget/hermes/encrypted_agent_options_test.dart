// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/e2e/application/agent_removal_controller.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../e2e/migration_removal_test_support.dart';

const _binding = 'gw-byoc-0123456789abcdef0123456789abcdef';

void main() {
  for (final routing in ['hosted', 'embedded']) {
    for (final connected in [false, true]) {
      testWidgets(
        'Encrypted $routing agent has rename and remove connected=$connected',
        (tester) async {
          FlutterSecureStorage.setMockInitialValues({});
          await initTestPreferences(
            values: {
              HermesMigrationStore.storageKey: jsonEncode({
                migrationSource: _binding,
              }),
            },
          );
          tester.view.physicalSize = const Size(1280, 1800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final removed = <String>[];
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...migrationManagementOverrides(MigrationRemote()).where(
                  (override) => override.origin != hermesE2eGatewaysProvider,
                ),
                hermesE2eGatewaysProvider.overrideWith(
                  (_) async => {
                    _binding: {
                      'routing': routing,
                      'legacySource': migrationSource,
                    },
                  },
                ),
                cachedAgentProfilesProvider.overrideWithValue({
                  _binding: AgentProfile.hermesDefaults,
                }),
                e2ePushRegistrationProvider.overrideWithValue(null),
                e2eUsableGatewayIdsProvider.overrideWithValue(
                  connected ? {_binding} : {},
                ),
                agentReachabilityProvider.overrideWith(
                  (_, _) => Stream.value(connected),
                ),
                e2eProtocolStateFailureProvider.overrideWith(
                  (_, _) => Stream.value(null),
                ),
                hermesModelAccessSummaryProvider.overrideWith((_, _) => null),
                byocReleasePinsProvider.overrideWithValue(null),
                agentRemovalOperationProvider.overrideWithValue((id) async {
                  removed.add(id);
                  return AgentRemovalOutcome.removedHereOnly;
                }),
              ],
              child: const HermesManagementScreen(),
            ),
          );
          await tester.pumpAndSettle();
          final menu = find.byKey(
            const ValueKey('hermes-gateway-actions-$_binding'),
          );
          expect(menu, findsOneWidget);
          await tester.tap(menu);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Rename'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('agent-rename-field')),
            findsOneWidget,
          );
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(logs.join(), contains('event=model.agent_rename.started'));
          expect(logs.join(), contains('event=model.agent_rename.cancelled'));
          await tester.tap(menu);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Remove this agent').last);
          await tester.pumpAndSettle();
          expect(find.text('Remove this agent?'), findsOneWidget);
          expect(removed, isEmpty);
          await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
          await tester.pumpAndSettle();
          expect(removed, [_binding]);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
