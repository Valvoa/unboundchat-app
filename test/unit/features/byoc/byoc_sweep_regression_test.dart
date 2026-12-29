// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/data/secure_byoc_model_access_store.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../helpers/model_access_fake.dart';
import 'fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('deletion refuses a stalled evidence write and can retry', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture();
    final store = _SlowEvidence();
    final controller = fixture.controller(accessStore: store);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: false);
    await chooseFixtureModel(controller);
    final creating = controller.confirmCreate(confirmed: true);
    await tester.pump();
    final deleting = controller.cancel(confirmed: true);
    await tester.pump();
    await creating;
    await tester.pump(const Duration(seconds: 30));
    expect(controller.deleting, isFalse);
    await deleting;
    expect(controller.failure, SetupProblem.timedOut);
    expect(fixture.cloud.deletes, 0);
    expect(controller.modelDelivery, isNotNull);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=byoc_delete '),
          contains('state=timed_out'),
          contains('errorCode='),
        ),
      ),
    );
    store.release.complete();
    await tester.pump();
    await controller.cancel(confirmed: true);
    expect(controller.stage, SetupStage.cancelled);
    expect(fixture.cloud.deletes, 1);
  });

  testWidgets('deletion reports evidence failure without erasing the owner', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture();
    final store = _SlowEvidence()..reject = true;
    final controller = fixture.controller(accessStore: store);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: false);
    await chooseFixtureModel(controller);
    final creating = controller.confirmCreate(confirmed: true);
    await tester.pump();
    final deleting = controller.cancel(confirmed: true);
    await tester.pump();
    await creating;
    store.release.complete();
    await tester.pump();
    await deleting;
    expect(controller.deleting, isFalse);
    expect(controller.failure, SetupProblem.unknown);
    expect(controller.modelDelivery, isNotNull);
    expect(fixture.cloud.deletes, 0);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=byoc_delete '),
          contains('state=failed'),
          contains('errorRuntimeType='),
          contains('errorCode='),
        ),
      ),
    );
  });

  for (final timesOut in [false, true]) {
    testWidgets(
      'retirement joins evidence writes after immediate cancellation ($timesOut)',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture();
        final store = _SlowEvidence();
        final controller = fixture.controller(accessStore: store);
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('cloud-canary', remember: false);
        await chooseFixtureModel(controller);
        final creating = controller.confirmCreate(confirmed: true);
        await tester.pump();
        expect(store.entered.isCompleted, isTrue);
        final delivery = controller.modelDelivery!;
        final retirement = ByocSetupRetirement()..retain(controller);
        var erased = false;
        Future<void> erase() async {
          await retirement.quiesce();
          store.choices.clear();
          erased = true;
        }

        final cleanup = erase();
        final refusal = timesOut
            ? expectLater(
                cleanup,
                throwsA(
                  isA<ByocException>().having(
                    (error) => error.timedOut,
                    'timedOut',
                    isTrue,
                  ),
                ),
              )
            : null;
        await tester.pump();
        expect(delivery.busy, isFalse);
        await creating;
        await tester.pump(const Duration(seconds: 29));
        final erasedBeforeSettlement = erased;
        Future<void>? retry;
        if (timesOut) {
          await tester.pump(const Duration(seconds: 1));
          await refusal;
          expect(erased, isFalse);
          expect(
            logs,
            contains(
              allOf(
                contains('byoc_retire'),
                contains('timed_out'),
                contains('retryable=true'),
              ),
            ),
          );
          retry = erase();
          await tester.pump();
          expect(erased, isFalse);
        }
        store.release.complete();
        await tester.pump();
        if (timesOut) {
          await retry;
        } else {
          await cleanup;
        }
        expect(erasedBeforeSettlement, isFalse);
        expect(store.choices, isEmpty);
        expect(delivery.connected, isFalse);
        expect(logs, contains(contains('api.agent_credentials.cancelled')));
        expect(
          logs,
          contains(allOf(contains('byoc_retire'), contains('state=ok'))),
        );
      },
    );
  }

  testWidgets('late evidence failure is logged and refuses retirement', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture();
    final store = _SlowEvidence()..reject = true;
    final controller = fixture.controller(accessStore: store);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('cloud-canary', remember: false);
    await chooseFixtureModel(controller);
    final creating = controller.confirmCreate(confirmed: true);
    await tester.pump();
    final retirement = ByocSetupRetirement()..retain(controller);
    final refused = expectLater(retirement.quiesce(), throwsStateError);
    await tester.pump();
    await creating;
    store.release.complete();
    await tester.pump();
    await refused;
    expect(
      logs,
      contains(
        allOf(
          contains('operation=model_access_storage'),
          contains('errorRuntimeType='),
          contains('errorCode='),
        ),
      ),
    );
  });

  testWidgets(
    'reported evidence failure does not permanently block retirement',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = SetupFixture();
      final store = _SlowEvidence()..reject = true;
      store.release.complete();
      final controller = fixture.controller(accessStore: store);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: false);
      await chooseFixtureModel(controller);
      await controller.confirmCreate(confirmed: true);
      expect(controller.failure, isNotNull);
      await (ByocSetupRetirement()..retain(controller)).quiesce();
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_delivery'),
            contains('errorCode='),
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(contains('operation=byoc_retire'), contains('state=ok')),
        ),
      );
    },
  );

  for (final interruption in [
    'key_write',
    'key_ack',
    'choice_write',
    'choice_ack',
  ]) {
    final loseChoiceAck = interruption == 'choice_ack';
    test(
      'interrupted correction keeps exact credential association ($interruption)',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final fixture = SetupFixture();
        final storage = _CredentialStorage();
        final store = SecureByocModelAccessStore(storage);
        final fake = FakeModelCredentials()
          ..failureCommand = 'set_api_key'
          ..failure = AgentCredentialsFailure.keyRejected;
        final first = fixture.controller(
          accessStore: store,
          modelClient: fake.client,
        );
        await first.initialize();
        first.choose(CloudChoice.hetzner);
        await first.validateToken('cloud-canary', remember: false);
        await first.selectModelAccess(
          kind: ModelAccessKind.openRouterKey,
          providerId: 'openrouter',
          modelId: 'representative/model',
          key: 'old-key-canary',
        );
        await first.confirmCreate(confirmed: true);
        final operation = first.operationId!;
        final original = (await store.read(operation))!;
        storage.failKey = interruption == 'key_write';
        storage.loseKeyAck = interruption == 'key_ack';
        storage.failChoice = interruption == 'choice_write';
        storage.loseChoiceAck = loseChoiceAck;
        await first.selectModelAccess(
          kind: ModelAccessKind.apiKey,
          providerId: 'anthropic',
          key: 'new-key-canary',
        );
        first.dispose();
        storage.failKey = false;
        storage.loseKeyAck = false;
        storage.failChoice = false;
        storage.loseChoiceAck = false;
        final published = (await store.read(operation))!;
        expect(published.provider, loseChoiceAck ? 'anthropic' : 'openrouter');
        expect(
          published.requestId,
          loseChoiceAck ? isNot(original.requestId) : original.requestId,
        );
        fake.failure = null;
        final restored = fixture.controller(
          accessStore: store,
          modelClient: fake.client,
        );
        addTearDown(restored.dispose);
        await restored.initialize();
        final write = fake.calls.lastWhere(
          (call) => call.body['command'] == 'set_api_key',
        );
        expect(
          write.body['provider'],
          loseChoiceAck ? 'anthropic' : 'openrouter',
        );
        expect(
          write.body['key'],
          loseChoiceAck ? 'new-key-canary' : 'old-key-canary',
        );
        expect(fixture.cloud.serverCreates, 1);
        expect(storage.values['byoc_model_key_$operation'], isNull);
        expect(
          logs,
          contains(
            allOf(
              contains('operation=byoc_model_choice'),
              contains('state=failed'),
              contains('errorCode='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('old-key-canary')));
        expect(logs.join(), isNot(contains('new-key-canary')));
      },
    );
  }

  test(
    'missing saved key offers correction without replacing the server',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = SetupFixture();
      final fake = FakeModelCredentials();
      final client = HermesAgentCredentialsClient(
        request: fake.request,
        readOpenRouterKey: () async => null,
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      final controller = fixture.controller(modelClient: client);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('cloud-canary', remember: false);
      await chooseFixtureModel(controller);
      final action = controller.modelChoice!.requestId;
      await controller.confirmCreate(confirmed: true);
      expect(
        controller.modelDelivery!.failure,
        AgentCredentialsFailure.keyMissing,
      );
      expect(controller.stage, SetupStage.model);
      expect(controller.modelChoice!.requestId, action);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=model_access_delivery'),
            contains('errorCode='),
          ),
        ),
      );
      await controller.selectModelAccess(
        kind: ModelAccessKind.openRouterKey,
        providerId: 'openrouter',
        modelId: 'representative/model',
        key: 'replacement-canary',
      );
      expect(controller.stage, SetupStage.done);
      expect(controller.modelChoice!.requestId, isNot(action));
      expect(fixture.cloud.serverCreates, 1);
    },
  );
}

class _SlowEvidence extends MemoryModelStore {
  bool reject = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> save(String operationId, ModelAccessChoice choice) async {
    if (choice.deliveryState == ModelAccessState.saving) {
      entered.complete();
      await release.future;
      if (reject) throw StateError('evidence_write_failed');
    }
    await super.save(operationId, choice);
  }
}

class _CredentialStorage extends SecureStorageService {
  final values = <String, String>{};
  bool failKey = false;
  bool loseKeyAck = false;
  bool failChoice = false;
  bool loseChoiceAck = false;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (failKey && key.startsWith('byoc_model_key_')) {
      throw StateError('credential_write_failed');
    }
    if (failChoice && key.startsWith('byoc_model_choice_')) {
      throw StateError('choice_write_failed');
    }
    values[key] = value;
    if (loseKeyAck && key.startsWith('byoc_model_key_')) {
      throw StateError('key_ack_lost');
    }
    if (loseChoiceAck && key.startsWith('byoc_model_choice_')) {
      throw StateError('choice_ack_lost');
    }
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}
