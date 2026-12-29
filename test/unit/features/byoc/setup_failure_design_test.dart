// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';

void main() {
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('relay refusals retain origin and differ from cloud rate limits', () {
    for (final error in [
      const ByocException(
        ByocFailure.unknown,
        fromBootRelay: true,
        httpStatus: 429,
      ),
      const ByocException(
        ByocFailure.unknown,
        relayError: BootRelayError.quotaExceeded,
      ),
      const ByocException(
        ByocFailure.unknown,
        relayError: BootRelayError.limitExceeded,
      ),
    ]) {
      expect(
        mapByocProblem(error, resourceCreated: false),
        SetupProblem.relayLimit,
      );
    }
    for (final error in [
      const ByocException(
        ByocFailure.unknown,
        fromBootRelay: true,
        httpStatus: 503,
      ),
      const ByocException(
        ByocFailure.unknown,
        relayError: BootRelayError.temporarilyUnavailable,
      ),
      const ByocException(
        ByocFailure.unknown,
        fromBootRelay: true,
        timedOut: true,
      ),
    ]) {
      expect(
        mapByocProblem(error, resourceCreated: false),
        SetupProblem.relayUnavailable,
      );
    }
    expect(
      mapByocProblem(
        const ByocException(
          ByocFailure.agentLimitReached,
          relayError: BootRelayError.quotaExceeded,
        ),
        resourceCreated: false,
      ),
      SetupProblem.agentLimitReached,
    );
    expect(
      mapByocProblem(
        const ByocException(ByocFailure.rateLimited, httpStatus: 429),
        resourceCreated: false,
      ),
      SetupProblem.rateLimited,
    );
    expect(
      mapByocProblem(StateError('private-canary'), resourceCreated: false),
      SetupProblem.stoppedBeforeCreate,
    );
    expect(mapByocProblem(StateError('private-canary')), SetupProblem.unknown);
    expect(
      mapByocProblem(
        const BootAdmissionException(BootAdmissionFailure.invalid),
        resourceCreated: false,
      ),
      SetupProblem.stoppedBeforeCreate,
    );
  });

  test('relay refusal after resources exist never claims nothing billed', () {
    expect(
      mapByocProblem(
        const ByocException(
          ByocFailure.unknown,
          fromBootRelay: true,
          httpStatus: 429,
        ),
      ),
      SetupProblem.unknown,
    );
  });

  test('an unacknowledged cloud write is not proof of no resources', () async {
    final f = SetupFixture();
    f.store.state = ProvisioningState(
      plan: ProvisioningPlan(
        operationId: '0123456789abcdef',
        provider: ByocProvider.hetzner,
        location: 'fsn1',
        serverType: 'compact',
        image: 'ubuntu-24.04',
      ),
      phase: ProvisioningPhase.creatingFirewall,
    );
    final c = f.controller();
    addTearDown(c.dispose);
    await c.initialize();
    expect(c.resourceCreated, isTrue);
  });

  for (final largest in [false, true]) {
    test(
      'resumed failure refreshes catalog and retains size largest=$largest',
      () async {
        final f = SetupFixture();
        final first = f.controller();
        await first.initialize();
        first.choose(CloudChoice.hetzner);
        await first.validateToken('private-token-canary', remember: true);
        await first.selectModelAccess(
          kind: ModelAccessKind.apiKey,
          providerId: 'anthropic',
          key: 'private-model-key-canary',
        );
        if (largest) {
          first.select(first.offers.firstWhere((o) => o.memoryGb == 4));
        }
        f.reachability.wait = () async =>
            throw const ByocBootstrapException('install', 'out_of_memory');
        await first.confirmCreate(confirmed: true);
        first.dispose();
        final c = f.controller();
        addTearDown(c.dispose);
        await c.initialize();
        expect(c.offers, isEmpty);
        expect(c.failure, SetupProblem.bootstrap);
        expect(logs.join(), contains('elapsedKnown=false'));
        if (largest) {
          f.cloud.deleteFailure = const ByocException(
            ByocFailure.permissionMissing,
          );
          await c.deleteAndRetry(bigger: true);
          expect(c.hasSavedPlan, isTrue);
          expect(c.failure, SetupProblem.permissions);
          f.cloud.deleteFailure = null;
        }
        await c.deleteAndRetry(bigger: true);
        expect(c.stage, SetupStage.plan);
        expect(c.selected!.region, 'fsn1');
        expect(c.selected!.memoryGb, 4);
        expect(c.modelChoice!.provider, 'anthropic');
        final quote = c.selected!;
        f.reachability.wait = () async =>
            throw const ByocBootstrapException('install', 'download_failed');
        await c.confirmCreate(confirmed: true);
        expect(f.modelStore.keys[c.operationId], 'private-model-key-canary');
        expect(c.selected, quote);
        expect(logs.join(), isNot(contains('private-model-key-canary')));
      },
    );
  }

  for (final code in [
    'out_of_memory',
    'disk_full',
    'download_failed',
    'timed_out',
    'untrusted-canary',
  ]) {
    for (final freshToken in [false, true]) {
      test(
        'bootstrap $code recovery freshToken=$freshToken deletes then quotes',
        () async {
          final f = SetupFixture();
          final c = f.controller();
          addTearDown(c.dispose);
          await c.initialize();
          c.choose(CloudChoice.hetzner);
          await c.validateToken('private-token-canary', remember: false);
          await chooseFixtureModel(c);
          final original = c.selected!;
          f.reachability.wait = () async =>
              throw ByocBootstrapException('install', code);
          await c.confirmCreate(confirmed: true);
          expect(c.failure, SetupProblem.bootstrap);
          expect(
            c.bootstrapFailure!.code,
            code == 'untrusted-canary'
                ? SetupBootstrapCode.other
                : SetupBootstrapCode.values.firstWhere(
                    (v) => bootstrapCodeToken(v) == code,
                  ),
          );
          expect(c.busy, isFalse);
          expect(
            logs.join(),
            allOf(
              contains(
                code == 'timed_out'
                    ? 'event=ui.byoc_bootstrap.timed_out'
                    : 'event=ui.byoc_bootstrap.failed',
              ),
              contains('arrival=early_report'),
              contains('stage=install'),
              contains('elapsedMs='),
            ),
          );
          if (code == 'timed_out') {
            expect(
              logs.join(),
              isNot(contains('event=ui.byoc_bootstrap.failed')),
            );
            expect(logs.join(), contains('errorCode=byoc_bootstrap_timed_out'));
            expect(
              logs.join(),
              isNot(contains('event=performance.bounded_operation.failed')),
            );
          }
          expect(logs.join(), isNot(contains('untrusted-canary')));
          if (freshToken) c.needsToken = true;
          await c.deleteAndRetry(
            bigger: c.bootstrapFailure!.needsBiggerServer,
            token: freshToken ? 'private-token-canary' : null,
          );
          expect(f.cloud.deletes, 1);
          expect(
            f.cloud.serverCreates,
            1,
            reason: 'Recovery never authorizes another paid create',
          );
          expect(c.stage, SetupStage.plan);
          expect(c.hasSavedPlan, isFalse);
          expect(c.selected!.region, original.region);
          expect(
            c.selected!.memoryGb,
            code == 'out_of_memory' || code == 'disk_full'
                ? 4
                : original.memoryGb,
          );
          expect(c.modelChoice, isNotNull);
          expect(c.needsToken, isFalse);
          expect(c.bootstrapFailure, isNull);
          expect(logs.join(), isNot(contains('private-token-canary')));
          expect(logs.join(), contains('operation=byoc_delete'));
        },
      );
    }
  }
  for (final freshToken in [false, true]) {
    test(
      'missing recovery quote keeps resources freshToken=$freshToken',
      () async {
        final f = SetupFixture();
        final c = f.controller();
        addTearDown(c.dispose);
        await c.initialize();
        c.choose(CloudChoice.hetzner);
        await c.validateToken('fixture-token', remember: false);
        await chooseFixtureModel(c);
        f.reachability.wait = () async =>
            throw const ByocBootstrapException('install', 'out_of_memory');
        await c.confirmCreate(confirmed: true);
        f.cloud.catalog = (await f.cloud.listServerTypes(
          'fixture-token',
        )).where((t) => t.id != c.selected!.size).toList();
        c.needsToken = freshToken;
        await c.deleteAndRetry(
          bigger: true,
          token: freshToken ? 'fixture-token' : null,
        );
        expect(c.failure, SetupProblem.unavailable);
        expect(c.hasSavedPlan, isTrue);
        expect(c.stage, SetupStage.create);
        expect(f.cloud.deletes, 0);
        expect(logs.join(), contains('errorCode=byoc_location_unavailable'));
      },
    );
  }

  test(
    'retry keeps model access when binding cleanup needs another attempt',
    () async {
      final f = SetupFixture();
      var cleanupFails = true;
      final c = f.controller(
        removeEncryptedBinding: (_) async {
          if (cleanupFails) throw StateError('private-cleanup-canary');
        },
      );
      addTearDown(c.dispose);
      await c.initialize();
      c.choose(CloudChoice.hetzner);
      await c.validateToken('fixture-token', remember: false);
      await c.selectModelAccess(
        kind: ModelAccessKind.apiKey,
        providerId: 'anthropic',
        key: 'private-model-key-canary',
      );
      f.reachability.wait = () async =>
          throw const ByocBootstrapException('install', 'out_of_memory');
      await c.confirmCreate(confirmed: true);
      await c.deleteAndRetry(bigger: true);
      expect(c.stage, SetupStage.create);
      expect(c.modelChoice!.provider, 'anthropic');
      expect(logs.join(), contains('operation=byoc_delete'));
      expect(logs.join(), contains('state=failed'));
      expect(logs.join(), isNot(contains('private-cleanup-canary')));
      cleanupFails = false;
      await c.deleteAndRetry(bigger: true);
      expect(c.stage, SetupStage.plan);
      expect(c.modelChoice!.provider, 'anthropic');
      await c.confirmCreate(confirmed: true);
      expect(f.modelStore.keys[c.operationId], 'private-model-key-canary');
      expect(logs.join(), isNot(contains('private-model-key-canary')));
    },
  );

  test(
    'failed delete preserves the paid operation and reports the error',
    () async {
      final f = SetupFixture();
      final c = f.controller();
      addTearDown(c.dispose);
      await c.initialize();
      c.choose(CloudChoice.hetzner);
      await c.validateToken('private-token-canary', remember: false);
      await chooseFixtureModel(c);
      f.reachability.wait = () async =>
          throw const ByocBootstrapException('swap', 'disk_full');
      await c.confirmCreate(confirmed: true);
      f.cloud.deleteFailure = const ByocException(
        ByocFailure.permissionMissing,
      );
      await c.deleteAndRetry(bigger: true);
      expect(c.hasSavedPlan, isTrue);
      expect(c.stage, SetupStage.create);
      expect(c.failure, SetupProblem.permissions);
      expect(
        logs.join(),
        allOf(
          contains('operation=byoc_delete'),
          contains('byoc_permission_missing'),
        ),
      );
    },
  );
}
