// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';
import '../../services/byoc/provider_fixtures.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';

void main() {
  deletionTimeoutTests();
  for (final choice in CloudChoice.values) {
    test(
      '${choice.name} reopens an already confirmed delete and clears state',
      () async {
        final fixture = SetupFixture();
        fixture.store.state = ProvisioningState(
          plan: ProvisioningPlan(
            operationId: '0123456789abcdef',
            provider: choice == CloudChoice.hetzner
                ? ByocProvider.hetzner
                : ByocProvider.digitalOcean,
            location: 'fsn1',
            serverType: 'cx23',
            image: 'ubuntu-24.04',
          ),
          phase: ProvisioningPhase.cancelling,
          serverId: '42',
          firewallId: choice == CloudChoice.hetzner
              ? '7'
              : '12345678-1234-1234-1234-123456789abc',
        );
        fixture.tokens.values[choice] = 'fixture-token';
        final controller = fixture.controller();
        await controller.initialize();
        expect(controller.stage, SetupStage.cancelled);
        expect(controller.deleting, isFalse);
        expect(fixture.store.state!.phase, ProvisioningPhase.cancelled);
        controller.dispose();
        final reopened = fixture.controller();
        addTearDown(reopened.dispose);
        await reopened.initialize();
        expect(reopened.stage, SetupStage.choose);
        expect(reopened.deleting, isFalse);
      },
    );

    test('${choice.name} delete denial shows and logs permissions', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = SetupFixture();
      final cloud = _DeniedCloud(
        choice == CloudChoice.hetzner
            ? ByocProvider.hetzner
            : ByocProvider.digitalOcean,
      );
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      controller.clients[choice] = cloud;
      await controller.initialize();
      controller.choose(choice);
      await controller.validateToken('fixture-token', remember: true);
      await chooseFixtureModel(controller);
      await controller.confirmCreate(confirmed: true);
      await controller.cancel(confirmed: true);
      expect(controller.failure, SetupProblem.permissions);
      expect(controller.deleting, isFalse);
      expect(controller.needsToken, isFalse);
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_delete') &&
              l.contains('failed') &&
              l.contains('httpStatus=403'),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (l) => l.contains('problem=permissions') && l.contains('errorCode='),
        ),
        isTrue,
      );
    });
  }
}

class _DeniedCloud extends FakeCloud {
  _DeniedCloud(super.provider);
  @override
  Future<void> deleteServer(String token, String serverId) async =>
      throw const ByocException(ByocFailure.invalidToken, httpStatus: 403);
}

void deletionTimeoutTests() {
  for (final choice in CloudChoice.values) {
    for (final stuck in [
      'server',
      'firewall',
      if (choice == CloudChoice.hetzner) 'action_error',
    ]) {
      test('${choice.name} $stuck keeps unknown cleanup and logs it', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture();
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(choice);
        await controller.validateToken('fixture-token', remember: true);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        var firewallDeletes = 0;
        final adapter = FixtureAdapter((request) {
          if (request.uri.path.contains('/actions/')) {
            return reply({
              'action': {
                'status': stuck == 'action_error' ? 'error' : 'running',
                if (stuck == 'action_error') 'error': {'code': 'action_failed'},
              },
            });
          }
          if (request.uri.path.contains('/firewalls/')) {
            if (request.method == 'DELETE') {
              firewallDeletes++;
              return reply({});
            }
            return reply({
              'firewall': {'id': '7'},
            });
          }
          if (request.method == 'DELETE') {
            return reply(
              stuck != 'firewall' && choice == CloudChoice.hetzner
                  ? {
                      'action': {'id': 99},
                    }
                  : {},
            );
          }
          if (stuck == 'server' && choice == CloudChoice.digitalOcean) {
            return reply({
              'droplet': {'id': 42, 'status': 'off'},
            });
          }
          return reply({}, status: 404);
        });
        if (choice == CloudChoice.hetzner) {
          final cloud = HetznerCloudClient(
            adapter: adapter,
            pollAttempts: 2,
            sleep: (_) async {},
          );
          addTearDown(cloud.close);
          controller.clients[choice] = cloud;
        } else {
          final cloud = DigitalOceanClient(
            adapter: adapter,
            pollAttempts: 2,
            sleep: (_) async {},
          );
          addTearDown(cloud.close);
          controller.clients[choice] = cloud;
        }
        await controller.cancel(confirmed: true);
        expect(
          controller.failure,
          stuck == 'action_error'
              ? SetupProblem.unknown
              : SetupProblem.timedOut,
        );
        expect(controller.deleting, isFalse);
        expect(fixture.store.state!.phase, ProvisioningPhase.cancelling);
        expect(firewallDeletes, stuck == 'firewall' ? greaterThan(0) : 0);
        expect(
          logs.any(
            (l) =>
                l.contains('byoc_delete') &&
                l.contains(
                  stuck == 'action_error' ? 'state=failed' : 'state=timed_out',
                ) &&
                l.contains(
                  stuck == 'action_error'
                      ? 'errorCode=byoc_unknown'
                      : 'errorCode=provider_timeout',
                ),
          ),
          isTrue,
        );
        if (stuck == 'action_error') {
          expect(
            logs.any(
              (l) =>
                  l.contains('providerCode=action_failed') &&
                  l.contains('httpStatusClass=2xx'),
            ),
            isTrue,
          );
        }
      });
    }
  }
}
