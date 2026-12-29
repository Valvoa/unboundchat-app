// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_page.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_add_page.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/model_access_fake.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final state in ['list', 'empty', 'add']) {
    for (final brightness in Brightness.values) {
      for (final form in DesignGoldenFormFactor.values) {
        testWidgets('$state ${brightness.name} ${form.name}', (tester) async {
          final fake = FakeModelCredentials();
          if (state == 'empty') {
            fake.configured.clear();
            fake.defaultProvider = null;
          }
          prepareDesignGoldenViewport(tester, form);
          await pumpDesignGolden(
            tester,
            tickerModeEnabled: true,
            brightness: brightness,
            formFactor: form,
            overrides: [
              selectedModelProvider.overrideWithValue(null),
              agentCredentialsClientProvider(
                'gw-test',
              ).overrideWithValue(fake.client),
              hasSavedAgentOpenRouterKeyProvider.overrideWith(
                (_) async => true,
              ),
            ],
            home: state == 'add'
                ? const HermesModelAddPage(gatewayId: 'gw-test')
                : const HermesModelAccessPage(gatewayId: 'gw-test'),
          );
          final root = state == 'add'
              ? find.byType(HermesModelAddPage)
              : find.byType(HermesModelAccessPage);
          final container = ProviderScope.containerOf(tester.element(root));
          await tester.runAsync(() async {
            if (state == 'add') {
              await container.read(
                agentCredentialsProvidersProvider('gw-test').future,
              );
              await container.read(hasSavedAgentOpenRouterKeyProvider.future);
            } else {
              await container.read(
                agentCredentialsStatusProvider('gw-test').future,
              );
            }
          });
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/model_access_${state}_${brightness.name}_${form.name}.png',
            ),
          );
        });
      }
    }
  }
}
