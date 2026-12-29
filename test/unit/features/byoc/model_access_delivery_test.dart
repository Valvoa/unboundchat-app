// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/model_access_delivery.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import 'fixtures.dart';
import '../../../helpers/model_access_fake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final sharedBusy in [false, true]) {
    testWidgets(
      'OAuth lasts through MFA with the 30/minute budget sharedBusy=$sharedBusy',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fake = FakeModelCredentials();
        var seconds = 0, window = 0, count = 8, throttles = 0;
        final sessions = <Object?>[];
        final client = HermesAgentCredentialsClient(
          request: (body, {requestId}) async {
            if (seconds >= window + 60) {
              window = seconds;
              count = 0;
            }
            if (body['command'] == 'oauth_poll') {
              sessions.add(body['session']);
              if (sharedBusy && seconds < 60) count = 30;
            }
            if (count >= 30) {
              throttles++;
              throw AgentCredentialsException.remote(
                'credentials_rate_limited',
              );
            }
            count++;
            return fake.request(body, requestId: requestId);
          },
          readOpenRouterKey: () async => null,
          requireCurrent: () {},
          encryptedConnectorAvailable: () => true,
        );
        var delivered = 0;
        final flow = ModelAccessDelivery(
          client: client,
          choice: ModelAccessChoice(
            kind: ModelAccessKind.subscription,
            provider: 'openai-codex',
            modelId: 'representative/model',
            requestId: 'ab' * 16,
            defaultRequestId: 'cd' * 16,
          ),
          readKey: () async => null,
          onDelivered: () async {
            delivered++;
          },
        );
        addTearDown(flow.dispose);
        unawaited(flow.deliver());
        await tester.pump();
        final expiry = flow.signIn!.expiresAt;
        for (seconds = 1; seconds <= 100; seconds++) {
          if (seconds == 75) fake.authorized = true;
          await tester.pump(const Duration(seconds: 1));
        }
        expect(flow.connected, isTrue);
        expect(delivered, 1);
        expect(flow.failure, isNull);
        expect(fake.starts, 1);
        expect(sessions.toSet(), {flow.signIn!.session});
        expect(flow.signIn!.expiresAt, expiry);
        if (sharedBusy) {
          expect(throttles, inInclusiveRange(1, 5));
          expect(
            logs,
            contains(
              allOf(
                contains('operation=model_oauth_backoff'),
                contains('errorRuntimeType=ApplicationError'),
                contains('connectorCode=credentials_rate_limited'),
              ),
            ),
          );
        } else {
          expect(
            throttles,
            0,
            reason:
                'MFA polling must leave room for initial reads and other commands',
          );
        }
      },
    );
  }

  for (final accountSwitch in [false, true]) {
    testWidgets(
      'OAuth backoff keeps cancellation and account fences switch=$accountSwitch',
      (tester) async {
        final fake = FakeModelCredentials();
        var current = true, polls = 0;
        final client = HermesAgentCredentialsClient(
          request: (body, {requestId}) async {
            if (body['command'] == 'oauth_poll') {
              polls++;
              throw AgentCredentialsException.remote(
                'credentials_rate_limited',
              );
            }
            return fake.request(body, requestId: requestId);
          },
          readOpenRouterKey: () async => null,
          requireCurrent: () {
            if (!current) {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.forbidden,
              );
            }
          },
          encryptedConnectorAvailable: () => true,
        );
        final flow = ModelAccessDelivery(
          client: client,
          choice: ModelAccessChoice(
            kind: ModelAccessKind.subscription,
            provider: 'openai-codex',
            modelId: 'representative/model',
            requestId: 'ab' * 16,
            defaultRequestId: 'cd' * 16,
          ),
          readKey: () async => null,
          onDelivered: () async => fail('retired OAuth cannot finish'),
        );
        addTearDown(flow.dispose);
        unawaited(flow.deliver());
        await tester.pump();
        expect(polls, 1);
        if (accountSwitch) {
          current = false;
        } else {
          unawaited(flow.cancel());
        }
        await tester.pump(const Duration(seconds: 6));
        await tester.pump();
        expect(polls, 1);
        expect(flow.connected, isFalse);
        expect(flow.busy, isFalse);
        expect(
          flow.failure,
          accountSwitch
              ? AgentCredentialsFailure.forbidden
              : AgentCredentialsFailure.cancelled,
        );
        expect(fake.starts, 1);
      },
    );
  }

  test('OAuth throttle wait ends at the original session expiry', () async {
    final fake = FakeModelCredentials();
    var polls = 0;
    final client = HermesAgentCredentialsClient(
      request: (body, {requestId}) async {
        if (body['command'] == 'oauth_start') {
          final result = await fake.request(body, requestId: requestId);
          result['expires_at'] = DateTime.now()
              .add(const Duration(milliseconds: 50))
              .millisecondsSinceEpoch;
          return result;
        }
        polls++;
        throw AgentCredentialsException.remote('credentials_rate_limited');
      },
      readOpenRouterKey: () async => null,
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
    );
    final flow = ModelAccessDelivery(
      client: client,
      choice: ModelAccessChoice(
        kind: ModelAccessKind.subscription,
        provider: 'openai-codex',
        modelId: 'representative/model',
        requestId: 'ab' * 16,
        defaultRequestId: 'cd' * 16,
      ),
      readKey: () async => null,
      onDelivered: () async => fail('expired sign-in cannot complete'),
    );
    addTearDown(flow.dispose);
    await flow.deliver();
    expect(flow.failure, AgentCredentialsFailure.oauthExpired);
    expect(polls, 1);
    expect(fake.starts, 1);
  });

  test(
    'key rejection has one delivery failure and no timeout diagnostic',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials()
        ..failureCommand = 'set_api_key'
        ..failure = AgentCredentialsFailure.keyRejected;
      final flow = _delivery(fake.client, () async => fail('key was rejected'));
      addTearDown(flow.dispose);

      await flow.deliver();

      final terminal = logs.where(
        (line) =>
            line.contains('operation=model_access_delivery ') &&
            !line.contains('event=api.agent_credentials.started'),
      );
      expect(terminal, hasLength(1));
      expect(
        terminal.single,
        allOf(
          contains('event=api.agent_credentials.failed'),
          contains('errorCode=provider_authentication_failed'),
          contains('reason=key_rejected'),
        ),
      );
      expect(logs.join(), isNot(contains('provider_timeout')));
      expect(
        logs.join(),
        isNot(contains('performance.bounded_operation.failed')),
      );
    },
  );

  test(
    'post-boot delivery waits for encrypted gateway admission before reading the key',
    () async {
      var ready = false;
      var reads = 0;
      final fake = FakeModelCredentials();
      final client = HermesAgentCredentialsClient(
        request: fake.request,
        readOpenRouterKey: () async {
          reads++;
          return 'PRIVATE_KEY_CANARY';
        },
        requireCurrent: () {},
        encryptedConnectorAvailable: () => ready,
      );
      final delivery = ModelAccessDelivery(
        client: client,
        choice: ModelAccessChoice(
          kind: ModelAccessKind.savedOpenRouterKey,
          provider: 'openrouter',
          modelId: 'representative/model',
          requestId: 'ab' * 16,
          defaultRequestId: 'cd' * 16,
        ),
        readKey: () async => null,
        onDelivered: () async {},
      );
      addTearDown(delivery.dispose);
      final work = delivery.deliver();
      await Future<void>.delayed(Duration.zero);
      expect(reads, 0);
      expect(fake.calls, isEmpty);
      ready = true;
      await work;
      expect(delivery.connected, isTrue);
      expect(delivery.failure, isNull);
      expect(reads, 1);
      expect(fake.calls.map((c) => c.body['command']), [
        'providers',
        'set_api_key',
        'set_default',
        'verify',
      ]);
    },
  );

  test(
    'readiness timeout stays unknown, logs timedOut and never reads a key',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var reads = 0;
      final delivery = ModelAccessDelivery(
        client: HermesAgentCredentialsClient(
          request: (body, {requestId}) async =>
              throw StateError('must_not_send'),
          readOpenRouterKey: () async {
            reads++;
            return 'PRIVATE_KEY_CANARY';
          },
          requireCurrent: () {},
          encryptedConnectorAvailable: () => false,
        ),
        readinessBudget: const Duration(milliseconds: 1),
        choice: ModelAccessChoice(
          kind: ModelAccessKind.savedOpenRouterKey,
          provider: 'openrouter',
          modelId: 'representative/model',
          requestId: 'ab' * 16,
          defaultRequestId: 'cd' * 16,
        ),
        readKey: () async => null,
        onDelivered: () async => fail('unknown outcome cannot finish'),
      );
      addTearDown(delivery.dispose);
      await delivery.deliver();
      expect(delivery.failure, AgentCredentialsFailure.timedOut);
      expect(delivery.connected, isFalse);
      expect(reads, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('api.agent_credentials.timed_out'),
            contains('operation=model_access_delivery'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
    },
  );

  testWidgets(
    'whole handoff ends UNKNOWN at five minutes and late save cannot make it ready',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final fake = FakeModelCredentials()..mutationGate = Completer<void>();
      var delivered = 0;
      final flow = _delivery(fake.client, () async {
        delivered++;
      });
      var done = false;
      unawaited(
        flow.deliver().then((_) {
          done = true;
        }),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(minutes: 5));
      expect(done, isTrue);
      expect(flow.connected, isFalse);
      expect(flow.failure, AgentCredentialsFailure.outcomeUnknown);
      fake.mutationGate!.complete();
      await tester.pump();
      expect(delivered, 0);
      expect(flow.connected, isFalse);
      final terminal = logs.where(
        (line) =>
            line.contains('operation=model_access_delivery ') &&
            !line.contains('event=api.agent_credentials.started'),
      );
      expect(terminal, hasLength(1));
      expect(
        terminal.single,
        allOf(
          contains('event=api.agent_credentials.timed_out'),
          contains('errorCode=operation_timed_out'),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_delivery'),
            contains('api.agent_credentials.timed_out'),
          ),
        ),
      );
      flow.dispose();
      AppLogger.instance.clearSessionSink();
    },
  );

  testWidgets(
    'uncertain key write retries the same ID and body inside one handoff',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials();
      var reads = 0;
      final writes = <({String? id, Map<String, dynamic> body})>[];
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async {
          if (body['command'] == 'set_api_key') {
            writes.add((id: requestId, body: Map.of(body)));
            if (writes.length == 1) throw TimeoutException('reply lost');
          }
          return fake.request(body, requestId: requestId);
        },
        readOpenRouterKey: () async => 'PRIVATE_KEY_CANARY_${++reads}',
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      var delivered = 0;
      final flow = _delivery(client, () async {
        delivered++;
      }, kind: ModelAccessKind.savedOpenRouterKey);
      unawaited(flow.deliver());
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(flow.connected, isTrue);
      expect(delivered, 1);
      expect(writes, hasLength(2));
      expect(reads, 1);
      expect(writes[0].id, writes[1].id);
      expect(writes[0].body, writes[1].body);
      expect(
        logs,
        contains(
          allOf(
            contains('api.agent_credentials.started'),
            contains('operation=model_access_retry'),
            contains('budgetMs=300000'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
      flow.dispose();
    },
  );

  testWidgets('the same five-minute budget includes the cleanup receipt', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final receipt = Completer<void>();
    final flow = _delivery(FakeModelCredentials().client, () => receipt.future);
    unawaited(flow.deliver());
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(minutes: 5));
    expect(flow.busy, isFalse);
    expect(flow.connected, isFalse);
    expect(flow.failure, AgentCredentialsFailure.outcomeUnknown);
    receipt.complete();
    await tester.pump();
    expect(flow.connected, isFalse);
    expect(logs, contains(contains('api.agent_credentials.timed_out')));
    flow.dispose();
  });

  for (final accountSwitch in [false, true]) {
    testWidgets(
      'cancel/account fence ($accountSwitch) blocks a late key result',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fake = FakeModelCredentials()..mutationGate = Completer<void>();
        var current = true, delivered = 0;
        final client = HermesAgentCredentialsClient(
          request: fake.request,
          readOpenRouterKey: () async => 'PRIVATE_KEY_CANARY',
          requireCurrent: () {
            if (!current) {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.forbidden,
              );
            }
          },
          encryptedConnectorAvailable: () => true,
        );
        final flow = _delivery(client, () async {
          delivered++;
        });
        unawaited(flow.deliver());
        await tester.pump();
        if (accountSwitch) {
          current = false;
        } else {
          unawaited(flow.cancel());
        }
        fake.mutationGate!.complete();
        await tester.pump();
        expect(delivered, 0);
        expect(flow.connected, isFalse);
        expect(
          logs,
          contains(
            allOf(
              contains(
                accountSwitch
                    ? 'api.agent_credentials.failed'
                    : 'api.agent_credentials.cancelled',
              ),
              contains('operation=model_access_delivery'),
              contains('errorRuntimeType='),
              contains('errorCode='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
        expect(logs.join(), isNot(contains('provider_timeout')));
        expect(
          logs.join(),
          isNot(contains('performance.bounded_operation.failed')),
        );
        flow.dispose();
      },
    );
  }

  testWidgets('cancel during provider discovery never sends the queued key', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials();
    final providers = Completer<Map<String, dynamic>>();
    var writes = 0;
    final client = HermesAgentCredentialsClient(
      request: (body, {requestId}) async {
        if (body['command'] == 'providers') return providers.future;
        writes++;
        return fake.request(body, requestId: requestId);
      },
      readOpenRouterKey: () async => 'PRIVATE_KEY_CANARY',
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
    );
    final flow = _delivery(
      client,
      () async => fail('cancelled handoff cannot finish'),
    );
    unawaited(flow.deliver());
    await tester.pump();
    unawaited(flow.cancel());
    await tester.pump();
    providers.complete(await fake.request({'command': 'providers'}));
    await tester.pump();
    expect(writes, 0);
    expect(flow.connected, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('api.agent_credentials.cancelled'),
          contains('operation=model_access_delivery'),
        ),
      ),
    );
    flow.dispose();
  });

  test(
    'an unfinished connector receipt and a late received log never mark ready',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials();
      var writes = 0;
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async {
          if (body['command'] == 'providers') return fake.request(body);
          writes++;
          recordAgentCredentialsReply({
            'command': 'status',
            'providers': <Object?>[],
            'default_provider': null,
            'default_model': null,
          });
          throw AgentCredentialsException.remote('credentials_outcome_unknown');
        },
        readOpenRouterKey: () async => 'PRIVATE_KEY_CANARY',
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      final flow = _delivery(client, () async => fail('UNKNOWN is not ready'));
      addTearDown(flow.dispose);
      await flow.deliver();
      expect(writes, 1);
      expect(flow.connected, isFalse);
      expect(flow.failure, AgentCredentialsFailure.outcomeUnknown);
      expect(
        logs,
        contains(
          allOf(
            contains('api.agent_credentials.degraded'),
            contains('operation=model_access_delivery'),
            contains('errorCode=agent_credentials_outcome_unknown'),
          ),
        ),
      );
      expect(logs, contains(contains('operation=received')));
      expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
    },
  );

  testWidgets(
    'new-code request after uncertainty retains the original mutation ID',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = FakeModelCredentials()
        ..failure = AgentCredentialsFailure.unreachable;
      var renewed = 0;
      final flow = ModelAccessDelivery(
        client: fake.client,
        choice: ModelAccessChoice(
          kind: ModelAccessKind.subscription,
          provider: 'openai-codex',
          requestId: 'ab' * 16,
          defaultRequestId: 'cd' * 16,
        ),
        readKey: () async => null,
        onNewCode: (_) async {
          renewed++;
        },
        onDelivered: () async => fail('unconfirmed OAuth cannot finish'),
      );
      unawaited(flow.deliver());
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(flow.failure, AgentCredentialsFailure.unreachable);
      unawaited(flow.deliver(newCode: true));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(flow.connected, isFalse);
      expect(renewed, 0);
      expect(fake.calls, hasLength(4));
      expect(
        fake.calls
            .where((call) => call.body['command'] == 'oauth_start')
            .map((call) => call.requestId),
        everyElement('ab' * 16),
      );
      expect(
        fake.calls
            .where((call) => call.body['command'] == 'status')
            .every((call) => call.body['action_id'] == 'ab' * 16),
        isTrue,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_new_code_retained'),
            contains('api.agent_credentials.degraded'),
          ),
        ),
      );
      flow.dispose();
    },
  );

  test('saved key read keeps typed errors and secret-free logs', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final client = HermesAgentCredentialsClient(
      request: (body, {requestId}) async => throw StateError('must_not_send'),
      readOpenRouterKey: () async => throw StateError('PRIVATE_KEY_CANARY'),
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
    );
    final flow = _delivery(
      client,
      () async => fail('failed read cannot finish'),
      kind: ModelAccessKind.savedOpenRouterKey,
    );
    addTearDown(flow.dispose);
    await flow.deliver();
    expect(flow.connected, isFalse);
    expect(flow.failure, AgentCredentialsFailure.remoteFailed);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=saved_key_read'),
          contains('api.agent_credentials.failed'),
          contains('errorCode='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_KEY_CANARY')));
  });

  test('retired setup never starts a key handoff after boot settles', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture();
    final entered = Completer<void>(), release = Completer<void>();
    fixture.cloud.boot = () async {
      entered.complete();
      await release.future;
    };
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: true);
    await chooseFixtureModel(controller);
    final work = controller.confirmCreate(confirmed: true);
    await entered.future;
    controller.retire();
    release.complete();
    await work;
    expect(controller.modelDelivery, isNull);
    expect(fixture.credentialCalls, isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=byoc_model_delivery'),
          contains('state=cancelled'),
        ),
      ),
    );
  });

  for (final location in ['plan', 'choice']) {
    test(
      'failed $location save erases the orphan key and retry still delivers',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture();
        fixture.modelStore.failChoiceSaveOnce = location == 'choice';
        final store = location == 'plan'
            ? _RejectFirstPlan()
            : MemoryProgress();
        final controller = fixture.controller(progressStore: store);
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('cloud-canary', remember: true);
        await controller.selectModelAccess(
          kind: ModelAccessKind.openRouterKey,
          providerId: 'openrouter',
          modelId: 'representative/model',
          key: 'pasted-key-canary',
        );
        await controller.confirmCreate(confirmed: true);
        expect(fixture.cloud.serverCreates, 0);
        expect(fixture.modelStore.keys, isEmpty);
        expect(logs, contains(contains('operation=byoc_plan')));
        expect(logs, contains(contains('event=api.provider.failed')));
        await controller.confirmCreate(confirmed: true);
        expect(controller.stage, SetupStage.done);
        expect(fixture.modelStore.keys, isEmpty);
        expect(
          fixture.credentialCalls
              .lastWhere((call) => call.body['command'] == 'set_api_key')
              .body['key'],
          'pasted-key-canary',
        );
        expect(logs.join(), isNot(contains('pasted-key-canary')));
      },
    );
  }

  test('a lost plan acknowledgement keeps the resumable key', () async {
    final fixture = SetupFixture();
    final store = _LosePlanAcknowledgement();
    final pairing = _RetirementProbe();
    final controller = fixture.controller(
      progressStore: store,
      pairing: pairing,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: true);
    await controller.selectModelAccess(
      kind: ModelAccessKind.openRouterKey,
      providerId: 'openrouter',
      modelId: 'representative/model',
      key: 'pasted-key-canary',
    );
    await controller.confirmCreate(confirmed: true);
    expect(fixture.cloud.serverCreates, 0);
    expect(
      fixture.modelStore.keys[controller.operationId],
      'pasted-key-canary',
    );
    await controller.resume();
    await controller.confirmCreate(confirmed: true);
    expect(controller.stage, SetupStage.done);
    expect(fixture.cloud.serverCreates, 1);
    expect(fixture.modelStore.keys, isEmpty);
  });

  test(
    'restart retries the same pasted-key action and erases the delivered key',
    () async {
      final fixture = SetupFixture();
      var controller = fixture.controller();
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      expect(controller.stage, SetupStage.model);
      await controller.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'pasted-key-canary',
      );
      fixture.credentialFailure = AgentCredentialsFailure.unreachable;
      await controller.confirmCreate(confirmed: true);
      final id = controller.operationId!;
      final requestId = fixture.modelStore.choices[id]!.requestId;
      expect(fixture.modelStore.keys[id], 'pasted-key-canary');
      controller.dispose();
      fixture.credentialFailure = null;
      controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.stage, SetupStage.done);
      expect(fixture.modelStore.keys.containsKey(id), isFalse);
      expect(
        fixture.credentialCalls
            .where((c) => c.body['command'] == 'set_api_key')
            .last
            .requestId,
        requestId,
      );
      expect(fixture.cloud.serverCreates, 1);
    },
  );

  test(
    'restart finishes key deletion if cleanup failed after delivery',
    () async {
      final fixture = SetupFixture();
      var controller = fixture.controller();
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: true);
      await controller.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'pasted-key-canary',
      );
      fixture.modelStore.failDeletion = true;
      await controller.confirmCreate(confirmed: true);
      final id = controller.operationId!;
      expect(fixture.modelStore.keys[id], isNotNull);
      controller.dispose();
      fixture.modelStore.failDeletion = false;
      controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(fixture.modelStore.keys.containsKey(id), isFalse);
      expect(controller.stage, SetupStage.done);
    },
  );

  test('refuses a non-allowlisted sign-in URI and logs the refusal', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials();
    final flow = ModelAccessDelivery(
      client: fake.client,
      choice: const ModelAccessChoice(
        kind: ModelAccessKind.subscription,
        provider: 'openai-codex',
        requestId: '0123456789abcdef0123456789abcdef',
        defaultRequestId: '1123456789abcdef0123456789abcdef',
      ),
      readKey: () async => null,
      onDelivered: () async {},
    );
    addTearDown(flow.dispose);
    flow.signIn = AgentOAuthStart.fromJson({
      'session': '0123456789abcdef0123456789abcdef',
      'verification_uri': 'https://evil.example/device',
      'user_code': 'code-canary',
      'expires_at': DateTime.now()
          .add(const Duration(minutes: 10))
          .millisecondsSinceEpoch,
    });
    expect(flow.signInUri(), isNull);
    expect(logs, contains(contains('event=api.agent_credentials.failed')));
    expect(logs.join(), isNot(contains('code-canary')));
    expect(logs.join(), isNot(contains('evil.example')));
    expect(logs, contains(contains('operation=model_sign_in_uri')));
    await flow.cancel();
  });

  test('a renewed OAuth action keeps its request ID across restart', () async {
    final fixture = SetupFixture();
    final fake = FakeModelCredentials()..expired = true;
    var controller = fixture.controller(modelClient: fake.client);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: true);
    await controller.selectModelAccess(
      kind: ModelAccessKind.subscription,
      providerId: 'openai-codex',
    );
    await controller.confirmCreate(confirmed: true);
    final oldId = fixture.modelStore.choices[controller.operationId]!.requestId;
    fake.expired = false;
    fake.pollFailure = AgentCredentialsFailure.unreachable;
    await controller.resume();
    final id = controller.operationId!;
    final renewed = fixture.modelStore.choices[id]!.requestId;
    expect(renewed, isNot(oldId));
    controller.dispose();
    fake.pollFailure = null;
    fake.authorized = true;
    controller = fixture.controller(modelClient: fake.client);
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.stage, SetupStage.done);
    final starts = fake.calls
        .where((call) => call.body['command'] == 'oauth_start')
        .toList();
    expect(starts[1].requestId, renewed);
    expect(starts, hasLength(2));
    expect(
      fake.calls
          .where((call) => call.body['command'] == 'status')
          .map((call) => call.body['action_id']),
      contains(renewed),
    );
  });

  test('allowlist pins provider, scheme, host, port and user info', () {
    for (final uri in [
      'https://evil.example',
      'http://auth.openai.com',
      'https://auth.openai.com.evil.example',
      'https://user@auth.openai.com',
      'https://auth.openai.com:444',
    ]) {
      expect(allowedModelSignInUri('openai-codex', Uri.parse(uri)), isFalse);
    }
    expect(
      allowedModelSignInUri(
        'openai-codex',
        Uri.parse('https://auth.openai.com/codex/device'),
      ),
      isTrue,
    );
    expect(
      allowedModelSignInUri('xai-oauth', Uri.parse('https://auth.x.ai/device')),
      isTrue,
    );
    expect(
      allowedModelSignInUri(
        'minimax-oauth',
        Uri.parse('https://api.minimax.io/oauth/verify'),
      ),
      isTrue,
    );
  });
}

class _RejectFirstPlan extends MemoryProgress {
  bool reject = true;
  @override
  Future<void> save(ProvisioningState value) async {
    if (reject) {
      reject = false;
      throw StateError('journal_unavailable');
    }
    await super.save(value);
  }
}

class _LosePlanAcknowledgement extends MemoryProgress {
  bool lose = true;
  @override
  Future<void> save(ProvisioningState value) async {
    await super.save(value);
    if (lose) {
      lose = false;
      throw StateError('plan_acknowledgement_lost');
    }
  }
}

class _RetirementProbe extends FakeReachability
    implements RetirableConnectorReachability {
  int retired = 0;
  @override
  Future<void> retire(ProvisioningPlan plan) async {
    retired++;
  }

  @override
  void cancelPendingWait() {}
}

ModelAccessDelivery _delivery(
  HermesAgentCredentialsClient client,
  Future<void> Function() onDelivered, {
  ModelAccessKind kind = ModelAccessKind.openRouterKey,
}) => ModelAccessDelivery(
  client: client,
  choice: ModelAccessChoice(
    kind: kind,
    provider: 'openrouter',
    modelId: 'representative/model',
    requestId: 'ab' * 16,
    defaultRequestId: 'cd' * 16,
  ),
  readKey: () async => 'PRIVATE_KEY_CANARY',
  onDelivered: onDelivered,
);
