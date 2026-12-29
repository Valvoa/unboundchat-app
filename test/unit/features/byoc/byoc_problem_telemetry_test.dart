// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';

void main() {
  final lines = <String>[];
  setUp(() {
    lines.clear();
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final provider in CloudChoice.values) {
    for (final remember in [false, true]) {
      for (final input in ['', ' \t\n ']) {
        test(
          '${provider.name} ${input.isEmpty ? 'empty' : 'whitespace'} '
          'token remember=$remember logs invalid token without cloud calls',
          () async {
            final fixture = SetupFixture();
            final cloud = _CountingCloud();
            final controller = fixture.controller();
            controller.clients[provider] = cloud;
            addTearDown(controller.dispose);
            await controller.initialize();
            controller.choose(provider);
            await controller.validateToken(input, remember: remember);
            expect(controller.failure, SetupProblem.invalidToken);
            expect(controller.stage, SetupStage.token);
            expect(controller.needsToken, isTrue);
            expect(controller.busy, isFalse);
            expect(cloud.catalogCalls, 0);
            expect(fixture.store.state, isNull);
            expect(fixture.tokens.writes, 0);
            _expectFailures(lines, 'byoc_token', AppErrorCode.byocInvalidToken);
          },
        );
      }
    }
  }

  test('empty input preserves an already accepted token and stage', () async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('token-canary', remember: false);
    lines.clear();
    await controller.validateToken('', remember: false);
    expect(controller.stage, SetupStage.model);
    expect(controller.needsToken, isFalse);
    expect(controller.failure, SetupProblem.invalidToken);
    _expectFailures(lines, 'byoc_token', AppErrorCode.byocInvalidToken);
  });

  for (final remember in [false, true]) {
    test(
      'token storage failure remember=$remember keeps typed telemetry',
      () async {
        final fixture = SetupFixture();
        final controller = ByocSetupController(
          store: fixture.store,
          clients: {CloudChoice.hetzner: fixture.cloud},
          tokens: _FailingTokens(),
          reachability: fixture.reachability,
          bootstrap: (plan, limit) async => '#cloud-config',
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('token-canary', remember: remember);
        expect(controller.failure, SetupProblem.storage);
        expect(controller.stage, SetupStage.token);
        expect(controller.needsToken, isTrue);
        _expectFailures(
          lines,
          'byoc_token',
          AppErrorCode.secureStorageFailureUnclassified,
        );
        expect(lines.join(), isNot(contains('token-canary')));
      },
    );
  }

  for (final savedToken in [false, true]) {
    test(
      'missing saved offer keeps typed cause savedToken=$savedToken',
      () async {
        final fixture = SetupFixture();
        fixture.store.state = ProvisioningState(
          plan: ProvisioningPlan(
            operationId: '0123456789abcdef',
            provider: ByocProvider.hetzner,
            location: 'retired',
            serverType: 'cx23',
            image: 'ubuntu-24.04',
          ),
        );
        if (savedToken) {
          fixture.tokens.values[CloudChoice.hetzner] = 'token-canary';
        }
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        if (!savedToken) {
          await controller.validateToken('token-canary', remember: false);
        }
        expect(controller.failure, SetupProblem.unavailable);
        expect(controller.stage, SetupStage.create);
        expect(controller.needsToken, isTrue);
        expect(fixture.cloud.serverCreates, 0);
        _expectFailures(
          lines,
          savedToken ? 'byoc_initialize' : 'byoc_token',
          AppErrorCode.byocLocationUnavailable,
        );
      },
    );
  }
}

void _expectFailures(List<String> lines, String operation, String code) {
  for (final expectedOperation in [operation, 'byoc_outcome']) {
    final rows = lines.where(
      (line) =>
          line.contains('api.provider.failed') &&
          line.contains('operation=$expectedOperation ') &&
          line.contains('state=failed'),
    );
    expect(rows, hasLength(1));
    expect(
      rows.single,
      allOf(contains('errorCode=$code'), contains('reason=$code')),
    );
  }
}

class _CountingCloud extends FakeCloud {
  int catalogCalls = 0;
  @override
  Future<List<CloudLocation>> listLocations(String token) async {
    catalogCalls++;
    return super.listLocations(token);
  }
}

class _FailingTokens extends MemoryTokens {
  @override
  Future<void> save(CloudChoice provider, String token) async =>
      throw StateError('token-canary');
  @override
  Future<void> delete(CloudChoice provider) async =>
      throw StateError('token-canary');
}
