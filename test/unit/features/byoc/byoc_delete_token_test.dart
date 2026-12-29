// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import '../../../helpers/silent_error_log_capture.dart';
import 'fixtures.dart';

const _token = 'private-canary-delete-token';

Future<ByocSetupController> _reopened(
  SetupFixture fixture,
  _DeleteCloud cloud, {
  Future<void> Function(String)? removeBinding,
}) async {
  fixture.store.state = ProvisioningState(
    plan: ProvisioningPlan(
      operationId: '0123456789abcdef',
      provider: cloud.provider,
      location: 'fsn1',
      serverType: 'cx23',
      image: 'ubuntu-24.04',
    ),
    phase: ProvisioningPhase.done,
    serverId: '42',
    firewallId: cloud.provider == ByocProvider.hetzner
        ? '7'
        : '12345678-1234-1234-1234-123456789abc',
  );
  cloud.server = const CloudServer('42', CloudServerStatus.running);
  final controller = fixture.controller(removeEncryptedBinding: removeBinding);
  controller.clients[cloud.provider == ByocProvider.hetzner
          ? CloudChoice.hetzner
          : CloudChoice.digitalOcean] =
      cloud;
  addTearDown(controller.dispose);
  await controller.initialize();
  expect(controller.stage, SetupStage.model);
  expect(controller.needsToken, isTrue);
  return controller;
}

void main() {
  for (final provider in ByocProvider.values) {
    test(
      '${provider.name} one-use deletion validates, deletes and erases',
      () async {
        final fixture = SetupFixture();
        final cloud = _DeleteCloud(provider);
        final removed = <String>[];
        final controller = await _reopened(
          fixture,
          cloud,
          removeBinding: (binding) async => removed.add(binding),
        );
        await controller.deleteWithToken('  $_token  ');
        expect(cloud.validationTokens, isEmpty);
        expect(cloud.deletionTokens, [_token, _token, _token]);
        expect(controller.stage, SetupStage.cancelled);
        expect(removed, ['gw-byoc-0123456789abcdef']);
        expect(controller.needsToken, isTrue);
        expect(fixture.tokens.writes, 0);
        expect(fixture.tokens.values, isEmpty);
        expect(controller.busy, isFalse);
        expect(controller.deleting, isFalse);
      },
    );
  }

  for (final unavailable in [false, true]) {
    test(
      'deletion ignores unavailable creation catalog ($unavailable)',
      () async {
        final fixture = SetupFixture();
        final cloud = _DeleteCloud(ByocProvider.hetzner)..catalog = [];
        if (unavailable) {
          cloud.catalogError = const ByocException(
            ByocFailure.permissionMissing,
          );
        }
        final controller = await _reopened(fixture, cloud);
        await controller.deleteWithToken(_token);
        expect(controller.stage, SetupStage.cancelled);
        expect(cloud.validationTokens, isEmpty);
        expect(cloud.deletionTokens, [_token, _token, _token]);
      },
    );
  }

  for (final scenario in ['empty', 'invalid', 'offline', 'timeout']) {
    test(
      '$scenario token validation retains server and logs a safe outcome',
      () async {
        final fixture = SetupFixture();
        final cloud = _DeleteCloud(ByocProvider.hetzner);
        if (scenario == 'invalid') {
          cloud.failure = const ByocException(ByocFailure.invalidToken);
        } else if (scenario == 'unavailable') {
          cloud.catalog = [];
        } else if (scenario == 'offline') {
          cloud.validationError = StateError(_token);
        } else if (scenario == 'timeout') {
          cloud.validationError = const ByocException(
            ByocFailure.unknown,
            timedOut: true,
          );
        }
        final removed = <String>[];
        final controller = await _reopened(
          fixture,
          cloud,
          removeBinding: (binding) async => removed.add(binding),
        );
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        await controller.deleteWithToken(scenario == 'empty' ? '  ' : _token);
        expect(controller.failure, switch (scenario) {
          'empty' || 'invalid' => SetupProblem.invalidToken,
          'unavailable' => SetupProblem.unavailable,
          'timeout' => SetupProblem.timedOut,
          _ => SetupProblem.unknown,
        });
        expect(controller.stage, SetupStage.model);
        expect(controller.serverId, '42');
        expect(cloud.server, isNotNull);
        expect(cloud.deletionTokens, isEmpty);
        expect(removed, isEmpty);
        expect(controller.needsToken, isTrue);
        expect(controller.busy, isFalse);
        expect(fixture.tokens.writes, 0);
        final events = logs.lines.where(
          (line) => line.contains('operation=byoc_delete_token '),
        );
        expect(events, hasLength(2));
        expect(events.first, contains('state=started'));
        expect(events.last, contains('causeType='));
        expect(events.last, contains('errorCode='));
        expect(
          events.last,
          contains('state=${scenario == 'timeout' ? 'timed_out' : 'failed'}'),
        );
        if (scenario == 'empty' || scenario == 'invalid') {
          expect(events.last, contains('reason=byoc_invalid_token'));
        } else if (scenario == 'unavailable') {
          expect(events.last, contains('reason=byoc_location_unavailable'));
        }
        expect(logs.lines.join(), isNot(contains(_token)));
      },
    );
  }

  test(
    'failed deletion clears the one-use token and permits a new prompt',
    () async {
      final fixture = SetupFixture();
      final cloud = _DeleteCloud(ByocProvider.hetzner)
        ..deleteFailure = const ByocException(ByocFailure.permissionMissing);
      final controller = await _reopened(fixture, cloud);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      await controller.deleteWithToken(_token);
      expect(controller.failure, SetupProblem.permissions);
      expect(controller.needsToken, isTrue);
      expect(controller.canDelete, isTrue);
      expect(cloud.server, isNotNull);
      final deletions = cloud.deletionTokens.length;
      await controller.cancel(confirmed: true);
      expect(cloud.deletionTokens, hasLength(deletions));
      expect(
        logs.lines,
        contains(
          allOf(
            contains('operation=byoc_delete '),
            contains('state=failed'),
            contains('reason=delete_permission_missing'),
          ),
        ),
      );
      cloud.deleteFailure = null;
      await controller.deleteWithToken('replacement-canary');
      expect(controller.stage, SetupStage.cancelled);
      expect(controller.needsToken, isTrue);
      expect(fixture.tokens.writes, 0);
      expect(logs.lines.join(), isNot(contains(_token)));
      expect(logs.lines.join(), isNot(contains('replacement-canary')));
    },
  );

  test(
    'retirement during validation cannot start deletion or retain a token',
    () async {
      final fixture = SetupFixture();
      final gate = Completer<void>();
      final cloud = _DeleteCloud(ByocProvider.hetzner)
        ..validationGate = gate.future;
      final controller = await _reopened(fixture, cloud);
      final pending = controller.deleteWithToken(_token);
      expect(controller.busy, isTrue);
      await controller.deleteWithToken('second-canary');
      controller.retire();
      gate.complete();
      await pending;
      expect(cloud.validationTokens, isNot(contains('second-canary')));
      expect(cloud.deletionTokens, isEmpty);
      expect(controller.needsToken, isTrue);
      expect(fixture.tokens.writes, 0);
    },
  );
}

class _DeleteCloud extends FakeCloud {
  _DeleteCloud(super.provider);

  final validationTokens = <String>[];
  final deletionTokens = <String>[];
  Object? validationError;
  Object? catalogError;
  Future<void>? validationGate;

  @override
  Future<CloudServer?> readServer(String token, String serverId) async {
    await validationGate;
    if (validationError case final error?) throw error;
    if (failure case final error?) throw error;
    return super.readServer(token, serverId);
  }

  @override
  Future<List<CloudLocation>> listLocations(String token) async {
    validationTokens.add(token);
    if (catalogError case final error?) throw error;
    await validationGate;
    if (validationError case final error?) throw error;
    return super.listLocations(token);
  }

  @override
  Future<List<CloudServerType>> listServerTypes(String token) async {
    validationTokens.add(token);
    return super.listServerTypes(token);
  }

  @override
  Future<List<CloudImage>> listImages(String token) async {
    validationTokens.add(token);
    return super.listImages(token);
  }

  @override
  Future<void> deleteServer(String token, String serverId) async {
    deletionTokens.add(token);
    await super.deleteServer(token, serverId);
  }

  @override
  Future<void> deleteFirewall(String token, String firewallId) async {
    deletionTokens.add(token);
    await super.deleteFirewall(token, firewallId);
  }

  @override
  Future<void> deleteOperationMetadata(String token, String operationId) async {
    deletionTokens.add(token);
    await super.deleteOperationMetadata(token, operationId);
  }
}
