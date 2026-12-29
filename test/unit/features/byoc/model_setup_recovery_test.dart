// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import 'fixtures.dart';
import '../../../helpers/model_access_fake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('paired setup without a saved choice returns to model access', () async {
    final fixture = SetupFixture();
    final first = fixture.controller();
    await first.initialize();
    first.choose(CloudChoice.hetzner);
    await first.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(first);
    await first.confirmCreate(confirmed: true);
    expect(fixture.store.state!.phase, ProvisioningPhase.done);
    first.dispose();
    fixture.modelStore.choices.clear();
    final restored = fixture.controller();
    addTearDown(restored.dispose);
    await restored.initialize();
    expect(restored.stage, SetupStage.model);
    expect(fixture.cloud.serverCreates, 1);
  });

  test(
    'rejected key can be corrected without creating another server',
    () async {
      final fixture = SetupFixture()
        ..credentialFailure = AgentCredentialsFailure.keyRejected;
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('fixture-token', remember: false);
      await chooseFixtureModel(controller);
      await controller.confirmCreate(confirmed: true);
      final rejected = controller.modelChoice!.requestId;
      fixture.credentialFailure = null;
      await controller.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'corrected-fixture-key',
      );
      expect(controller.modelChoice!.requestId, isNot(rejected));
      expect(controller.stage, SetupStage.done);
      expect(fixture.cloud.serverCreates, 1);
    },
  );

  test(
    'legacy delivered provider verifies without requesting another key',
    () async {
      final fixture = SetupFixture();
      final first = fixture.controller();
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('fixture-token', remember: false);
      await chooseFixtureModel(first);
      await first.confirmCreate(confirmed: true);
      final operation = first.operationId!;
      first.dispose();
      fixture.modelStore.choices[operation] = ModelAccessChoice(
        kind: ModelAccessKind.subscription,
        provider: 'openai-codex',
        requestId: 'ab' * 16,
        defaultRequestId: 'cd' * 16,
        delivered: true,
      );
      final fake = FakeModelCredentials()..defaultProvider = 'openai-codex';
      final restored = fixture.controller(modelClient: fake.client);
      addTearDown(restored.dispose);
      await restored.initialize();
      expect(restored.stage, SetupStage.done);
      expect(fake.calls.map((c) => c.body['command']), ['verify']);
      expect(fixture.cloud.serverCreates, 1);
    },
  );
  for (final reason in AgentVerificationState.values.where(
    (state) => state != AgentVerificationState.verified,
  )) {
    test('saved ${reason.wire} completes and survives reopening', () async {
      final fixture = SetupFixture();
      final fake = FakeModelCredentials()..verificationState = reason;
      final first = fixture.controller(modelClient: fake.client);
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('fixture-token', remember: false);
      await chooseFixtureModel(first);
      await first.confirmCreate(confirmed: true);
      expect(first.stage, SetupStage.done);
      expect(first.readyWithModelWarning, true);
      final operation = first.operationId!;
      expect(
        fixture.modelStore.choices[operation]!.verificationReason,
        reason.wire,
      );
      first.dispose();
      final calls = fake.calls.length;
      final restored = fixture.controller(modelClient: fake.client);
      addTearDown(restored.dispose);
      await restored.initialize();
      expect(restored.stage, SetupStage.done);
      expect(restored.readyWithModelWarning, true);
      expect(restored.modelChoice!.verificationReason, reason.wire);
      expect(fake.calls.length, calls);
      expect(fixture.cloud.serverCreates, 1);
    });
  }
}
