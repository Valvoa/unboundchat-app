// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import 'fixtures.dart';

void main() {
  for (final failure in ['none', 'server', 'firewall', 'timeout']) {
    test(
      'Delete server $failure only removes after confirmed full cleanup',
      () async {
        final fixture = SetupFixture();
        final removed = <String>[];
        final controller = fixture.controller(
          removeEncryptedBinding: (id) async {
            expect(fixture.store.state!.phase, ProvisioningPhase.cancelled);
            removed.add(id);
          },
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('token-canary', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        final binding = 'gw-byoc-${controller.operationId}';
        if (failure == 'server' || failure == 'timeout') {
          fixture.cloud.deleteFailure = ByocException(
            ByocFailure.unknown,
            timedOut: failure == 'timeout',
          );
        }
        if (failure == 'firewall') {
          fixture.cloud.firewallDeleteFailure = const ByocException(
            ByocFailure.unknown,
          );
        }
        await controller.cancel(confirmed: true);
        expect(removed, failure == 'none' ? [binding] : isEmpty);
        expect(
          controller.stage,
          failure == 'none' ? SetupStage.cancelled : SetupStage.create,
        );
      },
    );
  }

  test(
    'restart retries local removal from the durable cancelled journal',
    () async {
      final fixture = SetupFixture();
      final first = fixture.controller(
        removeEncryptedBinding: (_) async => throw StateError('injected'),
      );
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('token-canary', remember: false);
      await chooseFixtureModel(first);
      await first.confirmCreate(confirmed: true);
      final binding = 'gw-byoc-${first.operationId}';
      await first.cancel(confirmed: true);
      expect(first.failure, isNotNull);
      expect(fixture.store.state!.phase, ProvisioningPhase.cancelled);
      first.dispose();
      final removed = <String>[];
      final restarted = fixture.controller(
        removeEncryptedBinding: (id) async => removed.add(id),
      );
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(removed, [binding]);
      expect(restarted.stage, SetupStage.choose);
      expect(fixture.cloud.deletes, 1);
    },
  );
}
