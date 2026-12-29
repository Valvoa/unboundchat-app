// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'fixtures.dart';

void main() {
  for (final timedOut in [false, true]) {
    test(
      'paired Delete waits for cloud success, then retries relay cleanup from durable tombstone (timeout=$timedOut)',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture();
        var attempts = 0;
        Future<void> remove(String binding) async {
          expect(fixture.cloud.deletes, greaterThan(0));
          expect(fixture.store.state!.phase, ProvisioningPhase.cancelled);
          expect(binding, 'gw-byoc-${fixture.store.state!.plan.operationId}');
          if (++attempts == 1) {
            if (timedOut) throw TimeoutException('relay_timeout');
            throw StateError('relay_offline');
          }
        }

        final controller = fixture.controller(removeEncryptedBinding: remove);
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('token-canary', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        await controller.cancel(confirmed: true);
        expect(attempts, 1);
        expect(
          controller.failure,
          timedOut ? SetupProblem.timedOut : SetupProblem.unknown,
        );
        expect(
          logs.any(
            (line) =>
                line.contains('operation=byoc_delete') &&
                line.contains(timedOut ? 'state=timed_out' : 'state=failed'),
          ),
          isTrue,
        );
        expect(controller.canDelete, isTrue);
        final cloudDeletes = fixture.cloud.deletes;
        if (timedOut) {
          await controller.resume();
          expect(controller.stage, SetupStage.cancelled);
        } else {
          final restarted = fixture.controller(removeEncryptedBinding: remove);
          addTearDown(restarted.dispose);
          await restarted.initialize();
          expect(restarted.stage, SetupStage.choose);
        }
        expect(attempts, 2);
        expect(fixture.cloud.deletes, cloudDeletes);
      },
    );
  }

  test('cloud deletion failure never sends binding_delete', () async {
    final fixture = SetupFixture();
    var removals = 0;
    final controller = fixture.controller(
      removeEncryptedBinding: (_) async => removals++,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('token-canary', remember: false);
    await chooseFixtureModel(controller);
    await controller.confirmCreate(confirmed: true);
    fixture.cloud.deleteFailure = const ByocException(ByocFailure.unknown);
    await controller.cancel(confirmed: true);
    expect(removals, 0);
    expect(fixture.store.state!.phase, ProvisioningPhase.cancelling);
  });
}
