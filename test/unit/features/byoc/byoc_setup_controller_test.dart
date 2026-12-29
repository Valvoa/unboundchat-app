// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';

import 'package:unboundchat/services/byoc/file_provisioning_store.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'fixtures.dart';

void main() {
  test('restart resumes connector wait without a saved cloud token', () async {
    final fixture = SetupFixture();
    fixture.store.state = ProvisioningState(
      plan: ProvisioningPlan(
        operationId: '0123456789abcdef',
        provider: ByocProvider.hetzner,
        location: 'fsn1',
        serverType: 'cx23',
        image: 'ubuntu-24.04',
      ),
      phase: ProvisioningPhase.waitingConnector,
      serverId: '42',
      firewallId: '7',
    );
    var waits = 0;
    fixture.reachability.wait = () async => waits++;
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(waits, 1);
    expect(fixture.store.state!.phase, ProvisioningPhase.done);
    expect(controller.serverId, '42');
    expect(fixture.cloud.serverCreates, 0);
    expect(controller.needsToken, isTrue);
  });

  test(
    'real renderer blocks unsupported setup before any paid create',
    () async {
      final fixture = SetupFixture();
      final controller = ByocSetupController(
        store: fixture.store,
        clients: {CloudChoice.hetzner: fixture.cloud},
        tokens: fixture.tokens,
        modelStore: fixture.modelStore,
        credentialsForGateway: (_) => fixture.credentials,
        reachability: fixture.reachability,
        bootstrap: (plan, limit) async => CloudInitRenderer().render(
          CloudInitParameters(
            connectorVersion: '1.2.3',
            connectorSha256: ''.padLeft(64, 'a'),
            hermesCommit: ''.padLeft(40, 'b'),
            profileName: 'work',
          ),
          maxBytes: limit,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('token-canary', remember: false);
      await chooseFixtureModel(controller);
      await controller.confirmCreate(confirmed: true);
      expect(controller.failure, SetupProblem.conflict);
      expect(fixture.store.state, isNull);
      expect(fixture.cloud.serverCreates, 0);
    },
  );

  test('catalog keeps hardware and internal ids separate', () async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('token-canary', remember: false);
    await chooseFixtureModel(controller);
    expect(controller.selected!.size, 'compact');
    expect(controller.selected!.cores, 1);
    expect(controller.selected!.memoryGb, 2);
    controller.select(controller.offers.firstWhere((o) => o.size == 'cx23'));
    expect(controller.selected!.cores, 2);
    expect(controller.selected!.memoryGb, 4);
    await controller.confirmCreate(confirmed: true);
    expect(fixture.store.state!.plan.serverType, 'cx23');
  });

  test('never spends before explicit confirmation', () async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('token-canary', remember: false);
    await chooseFixtureModel(controller);
    expect(controller.stage, SetupStage.plan);
    expect(controller.needsModelAccess, isFalse);
    expect(fixture.cloud.serverCreates, 0);
    expect(fixture.store.state, isNull);
    await controller.confirmCreate(confirmed: false);
    expect(fixture.cloud.serverCreates, 0);
    await controller.confirmCreate(confirmed: true);
    expect(fixture.cloud.serverCreates, 1);
    expect(controller.stage, SetupStage.done);
    expect(controller.needsModelAccess, isTrue);
  });
  test(
    'restart reads locked journal, shows same server, never creates twice',
    () async {
      final fixture = SetupFixture();
      final dir = await Directory('build').createTemp('byoc-ui-restart-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/progress.json');
      ByocSetupController make() => ByocSetupController(
        store: FileProvisioningStore(file),
        clients: {CloudChoice.hetzner: fixture.cloud},
        tokens: fixture.tokens,
        modelStore: fixture.modelStore,
        credentialsForGateway: (_) => fixture.credentials,
        reachability: fixture.reachability,
        bootstrap: (plan, limit) async => '#cloud-config',
      );
      final first = make();
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('token-canary', remember: false);
      await chooseFixtureModel(first);
      fixture.cloud.boot = () async =>
          throw const ByocException(ByocFailure.unknown, timedOut: true);
      await first.confirmCreate(confirmed: true);
      expect(first.serverId, '42');
      first.dispose();
      final restarted = make();
      await restarted.initialize();
      expect(restarted.serverId, '42');
      expect(restarted.stage, SetupStage.create);
      expect(restarted.needsToken, isTrue);
      fixture.cloud.boot = null;
      await restarted.validateToken('token-canary', remember: false);
      await chooseFixtureModel(restarted);
      expect(restarted.stage, SetupStage.done);
      expect(fixture.cloud.serverCreates, 1);
      restarted.dispose();
    },
  );
  test('saved token restores an interrupted plan without spending', () async {
    final fixture = SetupFixture();
    fixture.store.state = ProvisioningState(
      plan: ProvisioningPlan(
        operationId: '0123456789abcdef',
        provider: ByocProvider.hetzner,
        location: 'fsn1',
        serverType: 'cx23',
        image: 'ubuntu-24.04',
      ),
    );
    fixture.tokens.values[CloudChoice.hetzner] = 'saved-token';
    final controller = fixture.controller();
    await controller.initialize();
    expect(controller.stage, SetupStage.plan);
    expect(controller.needsToken, isFalse);
    expect(fixture.cloud.serverCreates, 0);
    controller.dispose();
  });

  test('a 401 retires the remembered token before the next restart', () async {
    final fixture = _rememberedPlan();
    final cloud = _CatalogCloud()..failure = _unauthorized;
    final first = _controllerWithCatalog(fixture, cloud);
    await first.initialize();
    first.dispose();
    expect(first.failure, SetupProblem.invalidToken);
    expect(first.needsToken, isTrue);
    expect(fixture.tokens.values[CloudChoice.hetzner], isNull);

    final restarted = _controllerWithCatalog(fixture, cloud);
    addTearDown(restarted.dispose);
    await restarted.initialize();
    expect(restarted.stage, SetupStage.create);
    expect(restarted.needsToken, isTrue);
    expect(restarted.failure, isNull);
    expect(cloud.catalogTokens, ['saved-token']);
  });

  test(
    'a 401 preserves a remembered token replaced during the request',
    () async {
      final fixture = _rememberedPlan();
      final cloud = _CatalogCloud()
        ..failure = _unauthorized
        ..onCatalog = () =>
            fixture.tokens.values[CloudChoice.hetzner] = 'replacement';
      final controller = _controllerWithCatalog(fixture, cloud);
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.failure, SetupProblem.invalidToken);
      expect(cloud.catalogTokens, ['saved-token']);
      expect(fixture.tokens.values[CloudChoice.hetzner], 'replacement');
    },
  );

  test('a 401 for a typed replacement preserves the saved token', () async {
    final fixture = _rememberedPlan();
    final cloud = _CatalogCloud();
    final controller = _controllerWithCatalog(fixture, cloud);
    addTearDown(controller.dispose);
    await controller.initialize();
    cloud.failure = _unauthorized;
    await controller.validateToken('typed-token', remember: true);
    expect(controller.failure, SetupProblem.invalidToken);
    expect(cloud.catalogTokens, ['saved-token', 'typed-token']);
    expect(fixture.tokens.values[CloudChoice.hetzner], 'saved-token');
  });

  test(
    'blank input with remember selected preserves the saved token',
    () async {
      final fixture = _rememberedPlan();
      final cloud = _CatalogCloud();
      final controller = _controllerWithCatalog(fixture, cloud);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.validateToken('  ', remember: true);
      expect(controller.failure, SetupProblem.invalidToken);
      expect(cloud.catalogTokens, ['saved-token']);
      expect(fixture.tokens.values[CloudChoice.hetzner], 'saved-token');
    },
  );

  for (final (label, error, problem) in const [
    (
      '403',
      ByocException(ByocFailure.permissionMissing, httpStatus: 403),
      SetupProblem.permissions,
    ),
    (
      'timeout',
      ByocException(ByocFailure.unknown, timedOut: true),
      SetupProblem.timedOut,
    ),
    (
      '503',
      ByocException(ByocFailure.unknown, httpStatus: 503),
      SetupProblem.stoppedBeforeCreate,
    ),
  ]) {
    test('a remembered token survives a catalog $label', () async {
      final fixture = _rememberedPlan();
      final cloud = _CatalogCloud()..failure = error;
      final controller = _controllerWithCatalog(fixture, cloud);
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.failure, problem);
      expect(cloud.catalogTokens, ['saved-token']);
      expect(fixture.tokens.values[CloudChoice.hetzner], 'saved-token');
    });
  }

  test(
    'failed token retirement is logged and preserves the 401 outcome',
    () async {
      final fixture = _rememberedPlan();
      final cloud = _CatalogCloud()..failure = _unauthorized;
      final tokens = _FailingDeleteTokens()
        ..values.addAll(fixture.tokens.values);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final controller = _controllerWithCatalog(fixture, cloud, tokens: tokens);
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.failure, SetupProblem.invalidToken);
      expect(controller.needsToken, isTrue);
      expect(tokens.values[CloudChoice.hetzner], 'saved-token');
      expect(
        lines,
        contains(
          allOf(
            contains('operation=byoc_token_storage '),
            contains('state=failed'),
            contains(
              'errorCode=${AppErrorCode.secureStorageFailureUnclassified}',
            ),
          ),
        ),
      );
      expect(
        lines,
        contains(
          allOf(
            contains('operation=byoc_initialize '),
            contains('errorCode=${AppErrorCode.byocInvalidToken}'),
            contains('httpStatus=401'),
          ),
        ),
      );
      expect(lines.join(), isNot(contains('saved-token')));
    },
  );
  test(
    'confirmed deletion waits for the active cloud call to settle',
    () async {
      final fixture = SetupFixture();
      final controller = fixture.controller();
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('token', remember: false);
      await chooseFixtureModel(controller);
      final boot = Completer<void>();
      fixture.cloud.boot = () => boot.future;
      final created = Completer<void>();
      controller.addListener(() {
        if (controller.serverId != null && !created.isCompleted) {
          created.complete();
        }
      });
      final running = controller.confirmCreate(confirmed: true);
      await created.future;
      final cancellation = controller.cancel(confirmed: true);
      expect(fixture.cloud.deletes, 0);
      boot.complete();
      await running;
      await cancellation;
      expect(fixture.cloud.deletes, 1);
      expect(controller.stage, SetupStage.cancelled);
      controller.dispose();
    },
  );
  test(
    'expired token during create asks for a new token and resumes the same server',
    () async {
      final fixture = SetupFixture();
      final controller = fixture.controller();
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('expired-token', remember: false);
      await chooseFixtureModel(controller);
      fixture.cloud.boot = () async =>
          throw const ByocException(ByocFailure.invalidToken, httpStatus: 401);
      await controller.confirmCreate(confirmed: true);
      expect(controller.needsToken, isTrue);
      expect(controller.failure, SetupProblem.invalidToken);
      fixture.cloud.boot = null;
      await controller.validateToken('new-token', remember: false);
      await chooseFixtureModel(controller);
      expect(controller.stage, SetupStage.done);
      expect(fixture.cloud.serverCreates, 1);
      controller.dispose();
    },
  );
  test(
    'remembered token remains usable to delete a finished server after restart',
    () async {
      final fixture = SetupFixture();
      final first = fixture.controller();
      await first.initialize();
      first.choose(CloudChoice.hetzner);
      await first.validateToken('remembered-token', remember: true);
      await chooseFixtureModel(first);
      await first.confirmCreate(confirmed: true);
      first.dispose();
      final restarted = fixture.controller();
      await restarted.initialize();
      expect(restarted.stage, SetupStage.done);
      expect(restarted.needsToken, isFalse);
      await restarted.cancel(confirmed: true);
      expect(restarted.stage, SetupStage.cancelled);
      expect(fixture.cloud.serverCreates, 1);
      restarted.dispose();
    },
  );
}

const _unauthorized = ByocException(ByocFailure.invalidToken, httpStatus: 401);

SetupFixture _rememberedPlan() => SetupFixture()
  ..store.state = ProvisioningState(
    plan: ProvisioningPlan(
      operationId: '0123456789abcdef',
      provider: ByocProvider.hetzner,
      location: 'fsn1',
      serverType: 'cx23',
      image: 'ubuntu-24.04',
    ),
  )
  ..tokens.values[CloudChoice.hetzner] = 'saved-token';

ByocSetupController _controllerWithCatalog(
  SetupFixture fixture,
  _CatalogCloud cloud, {
  ByocTokenStore? tokens,
}) => ByocSetupController(
  store: fixture.store,
  clients: {CloudChoice.hetzner: cloud},
  tokens: tokens ?? fixture.tokens,
  reachability: fixture.reachability,
  bootstrap: (plan, limit) async => '#cloud-config',
);

class _CatalogCloud extends FakeCloud {
  final catalogTokens = <String>[];
  void Function()? onCatalog;

  @override
  Future<List<CloudLocation>> listLocations(String token) {
    catalogTokens.add(token);
    onCatalog?.call();
    return super.listLocations(token);
  }
}

class _FailingDeleteTokens extends MemoryTokens {
  @override
  Future<void> delete(CloudChoice provider) async =>
      throw SecureStorageException('Storage unavailable');
}
