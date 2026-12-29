// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/model_access_delivery.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/model_access_fake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  ModelAccessChoice choice() => ModelAccessChoice(
    kind: ModelAccessKind.openRouterKey,
    provider: 'openrouter',
    modelId: 'representative/model',
    requestId: 'ab' * 16,
    defaultRequestId: 'cd' * 16,
    verifyRequestId: 'ef' * 16,
  );

  for (final verdict in AgentVerificationState.values) {
    test(
      'verification ${verdict.wire} has honest state and diagnostics',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fake = FakeModelCredentials()..verificationState = verdict;
        final stages = <ModelAccessState>[];
        var completed = 0;
        final flow = ModelAccessDelivery(
          client: fake.client,
          choice: choice(),
          readKey: () async => 'PRIVATE-KEY-SENTINEL',
          onDelivered: () async {
            completed++;
          },
        );
        flow.addListener(() => stages.add(flow.state));
        addTearDown(flow.dispose);
        await flow.deliver();
        expect(
          stages,
          containsAllInOrder([
            ModelAccessState.saving,
            ModelAccessState.restarting,
            ModelAccessState.verifying,
          ]),
        );
        expect(flow.verified, verdict == AgentVerificationState.verified);
        expect(completed, 1);
        expect(
          flow.state,
          verdict == AgentVerificationState.verified
              ? ModelAccessState.verified
              : ModelAccessState.savedUnverified,
        );
        expect(
          fake.calls
              .firstWhere((c) => c.body['command'] == 'set_api_key')
              .body['makeDefault'],
          false,
        );
        expect(
          fake.calls
              .firstWhere((c) => c.body['command'] == 'set_default')
              .body['model'],
          'representative/model',
        );
        if (verdict != AgentVerificationState.verified) {
          expect(
            logs.join(),
            contains(
              verdict == AgentVerificationState.unknown
                  ? 'api.agent_credentials.degraded'
                  : 'api.agent_credentials.failed',
            ),
          );
          expect(logs.join(), contains('operation=verify'));
          expect(logs.join(), contains('errorCode='));
          if (verdict == AgentVerificationState.unknown) {
            expect(
              logs.join(),
              isNot(contains('api.agent_credentials.failed')),
            );
          }
        }
        expect(logs.join(), isNot(contains('PRIVATE-KEY-SENTINEL')));
      },
    );
  }

  test('saved restart failure is distinct and never verifies', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fake = FakeModelCredentials()
      ..failure = AgentCredentialsFailure.restartFailed
      ..failureCommand = 'set_default';
    final flow = ModelAccessDelivery(
      client: fake.client,
      choice: choice(),
      readKey: () async => 'private-key',
      onDelivered: () async {},
    );
    addTearDown(flow.dispose);
    await flow.deliver();
    expect(flow.state, ModelAccessState.savedRestartFailed);
    expect(flow.verified, false);
    expect(flow.readyWithWarning, true);
    expect(fake.calls.where((c) => c.body['command'] == 'verify'), isEmpty);
    expect(logs.join(), contains('operation=model_restarting'));
    expect(logs.join(), contains('api.agent_credentials.degraded'));
  });

  test(
    'unknown verify reconciles its receipt without another inference',
    () async {
      final fake = FakeModelCredentials();
      var verifies = 0;
      final client = HermesAgentCredentialsClient(
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        readOpenRouterKey: () async => null,
        request: (body, {requestId}) async {
          if (body['command'] == 'verify') {
            verifies++;
            throw const AgentCredentialsException(
              AgentCredentialsFailure.unreachable,
            );
          }
          if (body['command'] == 'status') {
            return {
              'command': 'status',
              'providers': [],
              'default_provider': 'openrouter',
              'default_model': 'representative/model',
              'credential_revision': '11' * 32,
              'action': {
                'state': 'done',
                'result': {
                  'command': 'verify',
                  'state': 'verified',
                  'provider': 'openrouter',
                  'model': 'representative/model',
                  'credential_revision': '11' * 32,
                },
                'code': null,
              },
            };
          }
          return fake.request(body, requestId: requestId);
        },
      );
      final flow = ModelAccessDelivery(
        client: client,
        choice: choice(),
        readKey: () async => 'private-key',
        onDelivered: () async {},
        pollInterval: Duration.zero,
      );
      addTearDown(flow.dispose);
      await flow.deliver();
      expect(flow.verified, true);
      expect(verifies, 1);
    },
  );

  test('legacy delivered OpenRouter choice still needs a model', () {
    final value = choice().toJson()
      ..remove('modelId')
      ..['delivered'] = true;
    final restored = ModelAccessChoice.fromJson(value);
    expect(restored.needsModel, true);
  });

  test(
    'legacy verification ID survives recreation after a lost reply',
    () async {
      final fake = FakeModelCredentials();
      var inferences = 0;
      final legacy = choice().toJson()..remove('verifyRequestId');
      final client = HermesAgentCredentialsClient(
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        readOpenRouterKey: () async => null,
        request: (body, {requestId}) async {
          final result = await fake.request(body, requestId: requestId);
          if (body['command'] == 'verify') {
            inferences++;
            throw const AgentCredentialsException(
              AgentCredentialsFailure.outcomeUnknown,
            );
          }
          return result;
        },
      );
      final first = ModelAccessDelivery(
        client: client,
        choice: ModelAccessChoice.fromJson(legacy),
        readKey: () async => 'private-key',
        onDelivered: () async => fail('lost reply cannot complete'),
      );
      await first.deliver();
      expect(first.state, ModelAccessState.unknown);
      first.dispose();
      legacy['deliveryState'] = 'unknown';
      final restored = ModelAccessDelivery(
        client: client,
        choice: ModelAccessChoice.fromJson(legacy),
        readKey: () async => fail('completed save must not reread a key'),
        onDelivered: () async {},
      );
      addTearDown(restored.dispose);
      await restored.deliver();
      expect(restored.verified, true);
      expect(inferences, 1);
    },
  );

  test(
    'restored unknown delivery reconciles before reading or sending a key',
    () async {
      final fake = FakeModelCredentials();
      var keyReads = 0;
      final saved = choice().toJson()..['deliveryState'] = 'unknown';
      final client = HermesAgentCredentialsClient(
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        readOpenRouterKey: () async => null,
        request: (body, {requestId}) async {
          if (body['command'] == 'status') {
            return {
              'command': 'status',
              'providers': [],
              'default_provider': 'openrouter',
              'default_model': 'representative/model',
              'action': {'state': 'unknown', 'result': null, 'code': null},
            };
          }
          return fake.request(body, requestId: requestId);
        },
      );
      final flow = ModelAccessDelivery(
        client: client,
        choice: ModelAccessChoice.fromJson(saved),
        readKey: () async {
          keyReads++;
          return 'PRIVATE-CHANGED-KEY';
        },
        onDelivered: () async => fail('unknown cannot complete'),
      );
      addTearDown(flow.dispose);
      await flow.deliver();
      expect(flow.state, ModelAccessState.unknown);
      expect(keyReads, 0);
      expect(fake.calls, isEmpty);
    },
  );
  for (final change in ['model', 'provider', 'credential', 'legacy']) {
    test(
      'obsolete $change receipt requires a fresh explicit verification',
      () async {
        final fake = FakeModelCredentials();
        final saved = choice().toJson()..['deliveryState'] = 'unknown';
        final old = await fake.request({
          'command': 'verify',
        }, requestId: 'ef' * 16);
        fake.receipts['ab' * 16] = {'command': 'set_api_key', 'state': 'ok'};
        fake.receipts['cd' * 16] = {'command': 'set_default', 'state': 'ok'};
        if (change == 'legacy') {
          old.remove('credential_revision');
        } else if (change == 'model') {
          fake.defaultModel = 'another/model';
        } else if (change == 'provider') {
          fake.defaultProvider = 'anthropic';
        } else {
          fake.credentialRevision = '22' * 32;
        }
        fake.calls.clear();
        final flow = ModelAccessDelivery(
          client: fake.client,
          choice: ModelAccessChoice.fromJson(saved),
          readKey: () async => fail('must not save twice'),
          onDelivered: () async {},
        );
        addTearDown(flow.dispose);
        await flow.deliver();
        final verifies = fake.calls
            .where((c) => c.body['command'] == 'verify')
            .toList();
        expect(verifies, hasLength(1));
        expect(verifies.single.requestId, isNot('ef' * 16));
        expect(flow.verified, true);
      },
    );
  }
  test(
    'lost fresh verification reconciles its new ID without another inference',
    () async {
      final fake = FakeModelCredentials();
      final selected = choice();
      await fake.request({
        'command': 'verify',
      }, requestId: selected.verifyRequestId);
      fake.receipts[selected.requestId] = {
        'command': 'set_api_key',
        'state': 'ok',
      };
      fake.receipts[selected.defaultRequestId] = {
        'command': 'set_default',
        'state': 'ok',
      };
      fake.credentialRevision = '22' * 32;
      var inferences = 0;
      final ids = <String>[];
      final client = HermesAgentCredentialsClient(
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        readOpenRouterKey: () async => null,
        request: (body, {requestId}) async {
          final result = await fake.request(body, requestId: requestId);
          if (body['command'] == 'verify') {
            inferences++;
            throw const AgentCredentialsException(
              AgentCredentialsFailure.unreachable,
            );
          }
          return result;
        },
      );
      final flow = ModelAccessDelivery(
        client: client,
        choice: ModelAccessChoice.fromJson(
          selected.toJson()..['deliveryState'] = 'unknown',
        ),
        readKey: () async => fail('save already completed'),
        onVerifyRequestId: (id) async => ids.add(id),
        onDelivered: () async {},
        pollInterval: Duration.zero,
      );
      addTearDown(flow.dispose);
      await flow.deliver();
      expect(flow.verified, true);
      expect(inferences, 1);
      expect(ids, hasLength(1));
      expect(ids.single, isNot(selected.verifyRequestId));
    },
  );
}
