// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../features/byoc/fixtures.dart';
import 'cloud_init_renderer_test.dart' show sample;

class _Owner extends Mock implements ByocBootPairingOwner {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final stage in [
    'after_grant_render',
    'generation',
    'reserve',
    'reserve_timeout',
  ]) {
    for (final cleanup in ['ok', 'failed', 'timedOut', 'old_relay']) {
      test('$stage preserves primary outcome (cleanup=$cleanup)', () async {
        final vector =
            jsonDecode(
                  File(
                    'protocol/vectors/boot-pairing-v1.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        final input = <String, dynamic>{
          'setup': vector['commit']['transcript']['setup'],
          'setup_signature': 'aa' * 64,
          'secret': vector['secret'],
        };
        final release = sample(profile: 'default');
        final before = CloudInitRenderer().render(
          release.withBootPairing(input),
          maxBytes: 65536,
        );
        final after = CloudInitRenderer().render(
          release.withBootPairing({...input, 'candidate_token': '32' * 32}),
          maxBytes: 65536,
        );
        expect(utf8.encode(after).length - utf8.encode(before).length, 85);
        final owner = _Owner();
        when(
          () => owner.prepare(
            operationId: any(named: 'operationId'),
            url: any(named: 'url'),
            provider: any(named: 'provider'),
          ),
        ).thenAnswer((_) async => input);
        when(
          () => owner.pending(),
        ).thenAnswer((_) async => {...input, 'state': 'pending'});
        when(() => owner.retire()).thenAnswer((_) async {});
        when(
          () => owner.cancelProof(),
        ).thenAnswer((_) async => {'signature': 'proof'});
        final operations = <String>[];
        late BootPairingCoordinator coordinator;
        coordinator = BootPairingCoordinator(
          ownerForPlan: (_) => owner,
          mailbox: (_, _, operation, _) async {
            operations.add(operation);
            if (operation == 'grant') {
              if (stage == 'generation') coordinator.cancelPendingWait();
              return {
                'type': 'boot_grant',
                'grant': '31' * 32,
                'candidate_token': '32' * 32,
              };
            }
            if (operation == 'cancel') {
              if (cleanup == 'timedOut') {
                throw const ByocException(ByocFailure.unknown, timedOut: true);
              }
              if (cleanup == 'old_relay') {
                throw const FormatException('pair_used');
              }
              if (cleanup == 'failed') {
                throw const FormatException('invalid_signature');
              }
              return {'type': 'cancelled'};
            }
            if (stage == 'reserve_timeout') {
              throw const ByocException(
                ByocFailure.unknown,
                timedOut: true,
                fromBootRelay: true,
              );
            }
            throw const ByocException(
              ByocFailure.unknown,
              diagnosis: (
                reason: 'transport_error',
                code: AppErrorCode.providerNetworkError,
              ),
              fromBootRelay: true,
            );
          },
          onPaired: (_, _) async => fail('No VM was created'),
        );
        final fixture = SetupFixture();
        final controller = ByocSetupController(
          store: fixture.store,
          clients: {CloudChoice.hetzner: fixture.cloud},
          tokens: fixture.tokens,
          reachability: coordinator,
          bootstrap: (plan, _) => coordinator.bootstrap(
            plan,
            release,
            'wss://mailbox.example/e2e/v1',
            stage == 'after_grant_render' ? utf8.encode(before).length : 65536,
          ),
        );
        addTearDown(controller.dispose);
        final telemetry = <Map<String, dynamic>>[];
        final analytics = AnalyticsService(
          emitRemotely: true,
          rpc: (_, parameters) async {
            telemetry.add(Map<String, dynamic>.from(parameters));
            return 'recorded';
          },
        );
        await analytics.initialize();
        telemetry.clear();
        AppLogger.instance.installRemoteSink(analytics);
        addTearDown(AppLogger.instance.clearRemoteSink);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('PRIVATE-CLOUD-TOKEN', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        await Future<void>.delayed(Duration.zero);
        final code = switch (stage) {
          'after_grant_render' => 'byoc_user_data_limit',
          'generation' => 'byoc_bootstrap_retired_after_grant',
          'reserve_timeout' => 'provider_timeout',
          _ => 'provider_network_error',
        };
        expect(operations, [
          'grant',
          if (stage.startsWith('reserve')) 'reserve',
          'cancel',
        ]);
        expect(controller.failure, switch (stage) {
          'generation' => SetupProblem.conflict,
          'reserve' || 'reserve_timeout' => SetupProblem.relayUnavailable,
          _ => SetupProblem.stoppedBeforeCreate,
        });
        expect(fixture.cloud.serverCreates, 0);
        expect(fixture.store.state, isNull);
        expect(
          logs,
          contains(
            allOf(
              contains('operation=boot_bootstrap'),
              contains(
                'stage=${stage == 'reserve_timeout' ? 'reserve' : stage}',
              ),
              contains('errorCode=$code'),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('operation=byoc_outcome'),
              contains('errorCode=$code'),
            ),
          ),
        );
        if (cleanup == 'failed') {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.boot_cleanup.failed'),
                contains('errorCode=boot_invalid_signature'),
              ),
            ),
          );
        }
        if (cleanup == 'old_relay') {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.boot_cleanup.failed'),
                contains('errorCode=boot_pair_used'),
              ),
            ),
          );
        }
        if (cleanup == 'timedOut') {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.boot_cleanup.timed_out'),
                contains('errorCode=provider_timeout'),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('event=api.boot_cleanup.failed')));
        }
        final exported = AppLogger.projectSupportLogMetadata(logs.join('\n'));
        expect(
          exported.split('\n'),
          contains(
            allOf(
              contains('operation=byoc_outcome'),
              contains('errorCode=$code'),
            ),
          ),
        );
        expect(
          exported,
          contains('stage=${stage == 'reserve_timeout' ? 'reserve' : stage}'),
        );
        final outcome = telemetry.singleWhere(
          (row) => (row['p_fields'] as Map?)?['operation'] == 'byoc_outcome',
        );
        expect(outcome['p_error_code'], code);
        expect((outcome['p_fields'] as Map)['errorCode'], code);
        if (cleanup != 'old_relay') {
          expect(logs.join(), isNot(contains('pair_used')));
        }
        for (final secret in [
          input['secret'] as String,
          '31' * 32,
          '32' * 32,
          'PRIVATE-CLOUD-TOKEN',
        ]) {
          expect(logs.join(), isNot(contains(secret)));
          expect(exported, isNot(contains(secret)));
          expect(telemetry.toString(), isNot(contains(secret)));
        }
      });
    }
  }
}
