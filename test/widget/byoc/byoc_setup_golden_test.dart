// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import '../../helpers/model_access_fake.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import '../../helpers/design_golden_harness.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final stage in [
    'choose',
    'token',
    'plan',
    'model-saved',
    'model-chosen',
    'model-nokey',
    'model-subscription',
    'model-otherkey',
    'create-signin',
    'create-failed',
    'done',
    'cancelled',
  ]) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets('$stage ${brightness.name} ${formFactor.name}', (
          tester,
        ) async {
          final fixture = SetupFixture();
          final creates = [
            'create-failed',
            'done',
            'cancelled',
            'create-signin',
          ].contains(stage);
          if (creates) {
            fixture.store.state = ProvisioningState(
              plan: ProvisioningPlan(
                operationId: '0123456789abcdef',
                provider: ByocProvider.hetzner,
                location: 'fsn1',
                serverType: 'cx23',
                image: 'ubuntu-24.04',
              ),
            );
          }
          if (creates) {
            fixture.modelStore.choices['0123456789abcdef'] = ModelAccessChoice(
              kind: stage == 'create-signin'
                  ? ModelAccessKind.subscription
                  : ModelAccessKind.savedOpenRouterKey,
              modelId: stage == 'create-signin' ? null : 'representative/model',
              provider: stage == 'create-signin'
                  ? 'openai-codex'
                  : 'openrouter',
              requestId: '0123456789abcdef0123456789abcdef',
              defaultRequestId: '1123456789abcdef0123456789abcdef',
            );
          }
          final fake = FakeModelCredentials();
          final controller = fixture.controller(
            modelClient: stage == 'create-signin' ? fake.client : null,
          );
          addTearDown(controller.dispose);
          await controller.initialize();
          if (stage != 'choose') {
            if (!creates) controller.choose(CloudChoice.hetzner);
            if (stage != 'token') {
              await controller.validateToken('fixture-token', remember: false);
              if (!stage.startsWith('model-')) {
                await chooseFixtureModel(controller);
              }
              if (stage != 'plan' && !stage.startsWith('model-')) {
                if (stage == 'create-failed') {
                  fixture.cloud.boot = () async =>
                      throw const ByocException(ByocFailure.unknown);
                }
                if (stage == 'create-signin') {
                  unawaited(controller.confirmCreate(confirmed: true));
                } else {
                  await controller.confirmCreate(confirmed: true);
                }
              }
            }
          }
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tickerModeEnabled: true,
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              selectedModelProvider.overrideWithValue(
                stage == 'model-chosen' ? setupCatalogModel : null,
              ),
              hasSavedAgentOpenRouterKeyProvider.overrideWith(
                (_) async => stage != 'model-nokey',
              ),
            ],
            home: ByocSetupScreen(
              controller: controller,
              onConversations: () {},
            ),
          );
          if (stage == 'cancelled') {
            // Capture the finished delete on its current route. Reopening a
            // finished route intentionally starts at the provider chooser.
            await controller.cancel(confirmed: true);
            await tester.pumpAndSettle();
          }
          if (stage.startsWith('model-')) {
            final draft = tester
                .widget<ModelAccessPicker>(find.byType(ModelAccessPicker))
                .draft;
            if (stage == 'model-subscription') {
              draft.kind = ModelAccessKind.subscription;
            }
            if (stage == 'model-otherkey') {
              draft.kind = ModelAccessKind.apiKey;
              draft.apiKeyProvider = ModelProviders.apiKeys[1];
            }
            await tester.pump();
          }
          expect(tester.takeException(), isNull);
          await expectLater(
            find.byType(ByocSetupScreen),
            matchesGoldenFile(
              'goldens/byoc_${stage}_${brightness.name}_${formFactor.name}.png',
            ),
          );
          if (stage == 'create-signin') {
            controller.retire();
            await controller.settled;
          }
        });
      }
    }
  }
}
