// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../services/byoc/provider_fixtures.dart';
import 'fixtures.dart';

void main() {
  for (final choice in CloudChoice.values) {
    test(
      'F2 ${choice.name} delete permission denial settles and can retry',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture()
          ..credentialFailure = AgentCredentialsFailure.oauthFailed;
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(choice);
        await controller.validateToken('fixture-token', remember: true);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        final resource = controller.resource;
        final firewall = controller.firewallId;
        var deny = true;
        final adapter = FixtureAdapter((request) {
          if (deny) {
            final body = {'code': 'forbidden', 'id': 'forbidden'};
            return reply(
              choice == CloudChoice.hetzner ? {'error': body} : body,
              status: 403,
            );
          }
          return reply({}, status: request.method == 'GET' ? 404 : 204);
        });
        if (choice == CloudChoice.hetzner) {
          final cloud = HetznerCloudClient(
            adapter: adapter,
            sleep: (_) async {},
          );
          addTearDown(cloud.close);
          controller.clients[choice] = cloud;
        } else {
          final cloud = DigitalOceanClient(
            adapter: adapter,
            sleep: (_) async {},
          );
          addTearDown(cloud.close);
          controller.clients[choice] = cloud;
        }
        await controller.cancel(confirmed: true);
        expect(controller.failure, SetupProblem.permissions);
        expect(controller.busy, isFalse);
        expect(controller.deleting, isFalse);
        expect(
          controller.needsToken,
          isFalse,
          reason: 'valid token can gain scope',
        );
        expect(controller.resource, resource);
        expect(controller.serverId, '42');
        expect(controller.firewallId, firewall);
        expect(controller.modelDelivery?.failure, isNull);
        expect(fixture.store.state!.phase, ProvisioningPhase.cancelling);
        expect(
          logs.where((l) => l.contains('operation=byoc_delete ')).last,
          allOf(
            contains('state=failed'),
            contains('problem=permissions'),
            contains('reason=delete_permission_missing'),
            contains('errorCode=byoc_permission_missing'),
          ),
        );
        expect(
          logs.join('\n'),
          isNot(contains('errorCode=byoc_invalid_token')),
        );
        deny = false;
        await controller.resume();
        expect(controller.stage, SetupStage.cancelled);
        expect(controller.failure, isNull);
      },
    );

    test(
      'F3 ${choice.name} new setup retires only confirmed deletes',
      () async {
        final fixture = SetupFixture();
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(choice);
        await controller.validateToken('fixture-token', remember: true);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        final oldId = controller.operationId;
        await controller.cancel(confirmed: false);
        await controller.initialize();
        expect(controller.operationId, oldId);
        expect(controller.stage, SetupStage.done);
        await controller.cancel(confirmed: true);
        expect(controller.stage, SetupStage.cancelled);
        await controller.initialize();
        expect(controller.stage, SetupStage.choose);
        expect(controller.resource, isNull);
        expect(controller.modelChoice, isNull);
        expect(controller.modelDelivery, isNull);
        final reopened = fixture.controller();
        addTearDown(reopened.dispose);
        await reopened.initialize();
        expect(reopened.stage, SetupStage.choose);
        controller.choose(choice);
        await controller.validateToken('fixture-token', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        expect(controller.operationId, isNot(oldId));
        expect(controller.stage, SetupStage.done);
        expect(fixture.store.state!.phase, ProvisioningPhase.done);
      },
    );

    test(
      'F4 ${choice.name} confirmed delete clears old model error and logs ok',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture()
          ..credentialFailure = AgentCredentialsFailure.oauthFailed;
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(choice);
        await controller.validateToken('fixture-token', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        expect(controller.modelDelivery!.failure, isNotNull);
        logs.clear();
        await controller.cancel(confirmed: true);
        expect(controller.stage, SetupStage.cancelled);
        expect(controller.failure, isNull);
        expect(controller.modelDelivery?.failure, isNull);
        expect(
          logs.where((l) => l.contains('operation=byoc_delete ')).last,
          allOf(contains('state=ok'), contains('count=3')),
        );
        expect(
          logs.where(
            (l) =>
                l.contains('operation=byoc_delete ') &&
                l.contains('state=failed'),
          ),
          isEmpty,
        );
        for (final resource in ['server', 'firewall', 'metadata']) {
          expect(
            logs.any(
              (l) =>
                  l.contains('operation=byoc_${resource}_delete_complete ') &&
                  l.contains('state=ok'),
            ),
            isTrue,
          );
        }
      },
    );
  }

  test('F3 unknown delete retains its checkpoint on reopen', () async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(controller);
    await controller.confirmCreate(confirmed: true);
    final operation = controller.operationId;
    final adapter = FixtureAdapter(
      (request) => request.method == 'DELETE'
          ? reply({})
          : reply({
              'server': {'id': 42, 'status': 'off'},
            }),
    );
    final cloud = HetznerCloudClient(adapter: adapter, pollAttempts: 1);
    addTearDown(cloud.close);
    controller.clients[CloudChoice.hetzner] = cloud;
    await controller.cancel(confirmed: true);
    expect(controller.failure, SetupProblem.timedOut);
    final reopened = fixture.controller();
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(reopened.stage, SetupStage.create);
    expect(reopened.operationId, operation);
    expect(reopened.serverId, '42');
    expect(reopened.canDelete, isTrue);
    expect(fixture.store.state!.phase, ProvisioningPhase.cancelling);
  });
}
