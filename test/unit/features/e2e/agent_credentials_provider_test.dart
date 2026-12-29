// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/byoc/data/model_access_delivery.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import '../../../helpers/model_access_fake.dart';
import 'runtime_readiness_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'first post-pairing model delivery joins refreshed runtime before admission',
    () async {
      SharedPreferences.setMockInitialValues({});
      final credentials = FakeModelCredentials();
      final f = await RuntimeReadinessFixture.create(
        credentialsRequest: credentials.request,
      );
      addTearDown(f.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.signInBeforePairing();
      final originalOwner = f.runtime;
      final discovery = Completer<void>();
      final admission = Completer<void>();
      addTearDown(() {
        if (!discovery.isCompleted) discovery.complete();
        if (!admission.isCompleted) admission.complete();
      });
      f.paired = true;
      f.pairingRead = discovery.future;
      f.routeAdmission = admission;
      f.routeAdmissionEntered = Completer<void>();
      // Pairing persists authority, invalidates discovery, and immediately
      // hands off model access while the retained runtime still has no route.
      f.container.invalidate(hermesE2eGatewaysProvider);
      final sub = f.container.listen(
        agentCredentialsClientProvider('gw-vector'),
        (_, _) {},
      );
      addTearDown(sub.close);
      var keyReads = 0;
      var delivered = 0;
      final keyReadStarted = Completer<void>();
      final delivery = ModelAccessDelivery(
        client: sub.read(),
        choice: ModelAccessChoice(
          kind: ModelAccessKind.openRouterKey,
          provider: 'openrouter',
          modelId: 'representative/model',
          requestId: 'ab' * 16,
          defaultRequestId: 'cd' * 16,
        ),
        readKey: () async {
          keyReads++;
          keyReadStarted.complete();
          return 'private-first-model-key-canary';
        },
        onDelivered: () async => delivered++,
      );
      addTearDown(delivery.dispose);
      final work = delivery.deliver();
      await pumpEventQueue();
      expect(keyReads, 0);
      expect(credentials.calls, isEmpty);
      discovery.complete();
      await f.routeAdmissionEntered!.future;
      await keyReadStarted.future;
      await pumpEventQueue();
      expect(originalOwner!.ownsGateway('gw-vector'), isFalse);
      expect(credentials.calls, isEmpty);
      expect(delivery.busy, isTrue);
      admission.complete();
      await work;
      expect(delivery.failure, isNull);
      expect(delivery.state, ModelAccessState.verified);
      expect(delivered, 1);
      expect(keyReads, 1);
      expect(credentials.calls.map((c) => c.body['command']), [
        'providers',
        'set_api_key',
        'status',
        'status',
        'set_default',
        'status',
        'status',
        'verify',
      ]);
      expect(
        await f.container.read(hermesE2eRuntimeProvider.future),
        same(originalOwner),
      );
      expect(f.connections, 1);
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.agent_credentials.ok'),
            contains('operation=model_access_delivery'),
            contains('state=verified'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('provider_authentication_failed')));
      expect(logs.join(), isNot(contains('private-first-model-key-canary')));
    },
  );
  test(
    'real credentials provider recovers status and key handoff after failed startup',
    () async {
      SharedPreferences.setMockInitialValues({});
      final f = await RuntimeReadinessFixture.create();
      addTearDown(f.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.signInWithFailedStartup();
      await f.recoverRoute();
      final sub = f.container.listen(
        agentCredentialsClientProvider('gw-vector'),
        (_, _) {},
      );
      addTearDown(sub.close);
      final client = sub.read();
      expect((await client.status()).providers, isEmpty);
      expect((await client.providers()).single.provider, 'openrouter');
      await client.setApiKey(
        provider: 'openrouter',
        key: 'private-key-canary',
        consent: true,
        requestId: 'cd' * 16,
      );
      expect(logs.join(), contains('event=api.agent_credentials.ok'));
      expect(logs.join(), isNot(contains('private-key-canary')));
      expect(f.connections, 1);
    },
  );
  test(
    'typed local runtime failure keeps its own code and original type',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final cause = StateError('private-runtime-canary');
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async =>
            throw HermesRuntimeNotReadyException(cause),
        readOpenRouterKey: () async => null,
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      await expectLater(
        client.status(),
        throwsA(
          isA<HermesRuntimeNotReadyException>().having(
            (e) => e.cause,
            'original cause',
            same(cause),
          ),
        ),
      );
      expect(logs.join(), contains('errorCode=hermes_runtime_not_ready'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), contains('stage=runtime_not_ready'));
      expect(logs.join(), isNot(contains('provider_authentication_failed')));
      expect(logs.join(), isNot(contains('private-runtime-canary')));
    },
  );
  test(
    'runtime readiness timeout keeps timed-out outcome and original type',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final error = HermesRuntimeNotReadyException(
        TimeoutException('private-timeout-canary'),
      );
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async => throw error,
        readOpenRouterKey: () async => null,
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      await expectLater(client.status(), throwsA(same(error)));
      expect(logs.join(), contains('event=api.agent_credentials.timed_out'));
      expect(logs.join(), contains('errorCode=hermes_runtime_not_ready'));
      expect(logs.join(), contains('errorRuntimeType=TimeoutException'));
      expect(logs.join(), isNot(contains('private-timeout-canary')));
    },
  );
  test(
    'binding providers expose secret-free status and stock capabilities',
    () async {
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async => body['command'] == 'status'
            ? {
                'command': 'status',
                'providers': [
                  {'provider': 'openrouter', 'auth': 'api_key'},
                  {'provider': 'openai-codex', 'auth': 'oauth'},
                ],
                'default_provider': 'openrouter',
                'default_model': 'test/model',
              }
            : {
                'command': 'providers',
                'providers': [
                  {
                    'provider': 'anthropic',
                    'auth_types': ['api_key', 'oauth'],
                    'remote_oauth': false,
                    'oauth_unavailable_code':
                        'credentials_return_code_required',
                  },
                ],
              },
        readOpenRouterKey: () async =>
            throw StateError('status must not read keys'),
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        diagnostic: (event, {required fields}) {},
      );
      final container = ProviderContainer(
        overrides: [
          agentCredentialsClientProvider('gw-test').overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      final status = await container.read(
        agentCredentialsStatusProvider('gw-test').future,
      );
      final providers = await container.read(
        agentCredentialsProvidersProvider('gw-test').future,
      );
      expect(status.providers.map((p) => p.provider), [
        'openrouter',
        'openai-codex',
      ]);
      expect(status.providers.map((p) => p.auth), [
        AgentCredentialAuth.apiKey,
        AgentCredentialAuth.oauth,
      ]);
      expect(status.defaultModel, 'test/model');
      expect(
        providers.single.unavailable,
        AgentCredentialsFailure.returnCodeRequired,
      );
    },
  );
}
