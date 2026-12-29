// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

import '../../../helpers/mock_secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final account = LocalDataIdentity.authenticated('synthetic-account');
  final erase = Provider<Future<void>>(
    (ref) => eraseAiTransferConsentAccount(ref, account),
  );

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'startup purges only legacy Hermes scopes and second run is a no-op',
    () async {
      final persistence = _MemoryPersistence();
      final ordinary = AiTransferConsentScope(
        destination: 'openai',
        purpose: AiTransferPurpose.chat,
        data: {AiTransferData.text},
        disclosureRevision: 1,
        configurationGeneration: 'config',
      );
      final hermes = AiTransferConsentScope(
        destination: 'hermes:old-gateway',
        purpose: AiTransferPurpose.chat,
        data: {AiTransferData.text},
        disclosureRevision: 1,
        configurationGeneration: 'config',
      );
      final key = 'account.${account.namespace}';
      final otherKey =
          'account.${LocalDataIdentity.authenticated("other").namespace}';
      final seed = jsonEncode({
        'version': 3,
        'grants': [
          {'scope': ordinary.toJson(), 'instanceId': 'a' * 64},
          {'scope': hermes.toJson(), 'instanceId': 'b' * 64},
        ],
      });
      persistence.values[key] = seed;
      persistence.values[otherKey] = seed;
      ProviderContainer startup() => ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          aiTransferConsentApplePlatformProvider.overrideWithValue(false),
          aiTransferConsentStoreProvider.overrideWithValue(
            AiTransferConsentStore(persistence),
          ),
        ],
      );
      final first = startup();
      await first.read(legacyHermesConsentCleanupProvider(null).future);
      first.dispose();
      final saved = jsonDecode(persistence.values[key]!) as Map;
      expect((saved['grants'] as List).map((g) => g['scope']['destination']), [
        'openai',
      ]);
      expect(persistence.values[otherKey], seed);
      final writes = persistence.writes;
      final second = startup();
      await second.read(legacyHermesConsentCleanupProvider(null).future);
      second.dispose();
      expect(persistence.writes, writes);
    },
  );

  test('startup cleanup is safe with empty or unavailable storage', () async {
    for (final unavailable in [false, true]) {
      final persistence = _MemoryPersistence()..unavailable = unavailable;
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          aiTransferConsentStoreProvider.overrideWithValue(
            AiTransferConsentStore(persistence),
          ),
        ],
      );
      await expectLater(
        container.read(legacyHermesConsentCleanupProvider(null).future),
        completes,
      );
      container.dispose();
      expect(persistence.writes, 0);
    }
  });

  for (final failure in ['error', 'timeout']) {
    test('startup purge $failure does not disable ordinary consent', () async {
      final persistence = _MemoryPersistence();
      final store = AiTransferConsentStore(
        persistence,
        deadline: const Duration(milliseconds: 10),
      );
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          aiTransferConsentApplePlatformProvider.overrideWithValue(true),
          aiTransferConsentStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);
      if (failure == 'timeout') {
        persistence.heldRead = Completer<String?>();
      } else {
        persistence.unavailable = true;
      }
      await container.read(legacyHermesConsentCleanupProvider(null).future);
      expect(store.available(account), isTrue);
      persistence.unavailable = false;
      persistence.heldRead?.complete(null);
      persistence.heldRead = null;
      final service = container.read(aiTransferConsentServiceProvider)!;
      final scope = AiTransferConsentScope(
        destination: 'openai',
        purpose: AiTransferPurpose.chat,
        data: {AiTransferData.text},
        disclosureRevision: 1,
        configurationGeneration: 'apple-ai-sharing-v2',
      );
      expect(await service.approve(service.beginReview(scope)), isTrue);
      expect(await service.isAllowed(scope), isTrue);
      container.invalidate(legacyHermesConsentCleanupProvider(null));
      await container.read(legacyHermesConsentCleanupProvider(null).future);
      expect(store.available(account), isTrue);
    });
  }

  test(
    'non-Apple ordinary consent keeps its store without client enforcement',
    () async {
      final values = <String, String>{};
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls++;
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final key = args['key'] as String;
            switch (call.method) {
              case 'read':
                return values[key];
              case 'write':
                values[key] = args['value'] as String;
                return null;
              case 'delete':
                values.remove(key);
                return null;
              default:
                fail('Unexpected storage enumeration');
            }
          });
      final ordinary = Provider(
        (ref) => createAiTransferClientAdmission(ref, () async => true),
      );
      ProviderContainer makeContainer() => ProviderContainer(
        overrides: [
          aiTransferConsentApplePlatformProvider.overrideWithValue(false),
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
        ],
      );
      final first = makeContainer();
      expect(first.read(ordinary), isNull);
      expect(calls, 0);
      final service = first.read(aiTransferConsentServiceProvider)!;
      final scope = AiTransferConsentScope(
        destination: 'openai',
        purpose: AiTransferPurpose.agent,
        data: {AiTransferData.text, AiTransferData.history},
        disclosureRevision: 1,
        configurationGeneration: 'apple-ai-sharing-v2',
        routingContext: 'synthetic-provider-route',
      );
      expect(await service.approve(service.beginReview(scope)), isTrue);
      final original = await service.grantInstanceId(
        scope,
        service.beginOperation(),
      );
      expect(original, matches(RegExp(r'^[a-f0-9]{64}$')));
      first.dispose();
      final restarted = makeContainer();
      addTearDown(restarted.dispose);
      final restored = restarted.read(aiTransferConsentServiceProvider)!;
      expect(
        await restored.grantInstanceId(scope, restored.beginOperation()),
        original,
      );
      expect(restarted.read(ordinary), isNull);
      await restored.revoke(scope: scope);
      expect(await restored.isAllowed(scope), isFalse);
      expect(
        await restored.grantInstanceId(scope, restored.beginOperation()),
        isNull,
      );
      await restarted.read(erase);
      expect(values, isEmpty);
      // This method-channel fixture proves the Dart lifecycle only. Native
      // platform persistence remains a separate device qualification.
    },
  );

  test(
    'actual erasure hook stops on consent failure before credential cleanup',
    () async {
      final persistence = _ErasurePersistence();
      final database = _Database();
      final credentials = MockSecureStorageService();
      when(() => database.localDataIdentity).thenReturn(account);
      when(() => credentials.localDataIdentity).thenReturn(account);
      final hooks = Provider<RiverpodLocalDataPartitionHooks>(
        RiverpodLocalDataPartitionHooks.new,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          localDataPartitionHooksProvider.overrideWithValue(_QuiescenceHooks()),
          taskReminderServiceProvider.overrideWithValue(
            AgentReminderService(
              channelName: () => 'Synthetic tasks',
              channelDescription: () => 'Synthetic reminders',
              platform: TargetPlatform.linux,
            ),
          ),
          secureStorageProvider.overrideWithValue(credentials),
          aiTransferConsentStoreProvider.overrideWithValue(
            AiTransferConsentStore(persistence),
          ),
        ],
      );
      addTearDown(container.dispose);
      final erasing = Completer<void>();
      final refused = expectLater(
        erasing.future,
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      final maintenance = container
          .read(localDataPartitionControllerProvider.notifier)
          .runQuiescentMaintenance(
            expectedIdentity: account,
            isCurrent: () => true,
            mutate: () async {
              try {
                await container.read(hooks).eraseActiveAccountData(account);
                erasing.complete();
              } catch (error, stack) {
                erasing.completeError(error, stack);
                rethrow;
              }
            },
            finalize: () async =>
                fail('Consent failure must block finalization'),
          );
      await persistence.started.future.timeout(const Duration(seconds: 2));
      verifyNever(() => credentials.deleteAccountNamespace());
      persistence.finish.complete();
      await refused;
      final result = await maintenance;
      expect(result.success, isFalse);
      expect(result.committed, isFalse);
      expect(
        () => container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(account),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      verifyNever(() => credentials.deleteAccountNamespace());
    },
  );

  test(
    'identity provider transition closes old reviews and retains shared coordinator',
    () async {
      final persistence = _MemoryPersistence();
      final store = AiTransferConsentStore(persistence);
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          aiTransferConsentStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);
      final old = container.read(aiTransferConsentServiceProvider)!
        ..configure('config-1');
      final scope = AiTransferConsentScope(
        destination: 'openai',
        purpose: AiTransferPurpose.chat,
        data: {AiTransferData.text},
        disclosureRevision: 1,
        configurationGeneration: 'config-1',
      );
      final review = old.beginReview(scope);
      (container.read(localDataIdentityProvider.notifier) as _Identity).change(
        const LocalDataIdentity.guest(),
      );
      final next = container.read(aiTransferConsentServiceProvider)!
        ..configure('config-1');
      expect(await old.approve(review), isFalse);
      expect(await next.isAllowed(scope), isFalse);
      expect(identical(next.store, old.store), isTrue);
    },
  );

  test(
    'existing backup/sync API-key exporter cannot see consent namespace',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final values = <String, String>{};
      final queriedNamespaces = <String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final options = Map<String, dynamic>.from(args['options'] as Map);
            final namespace = options['accountName'] as String;
            queriedNamespaces.add(namespace);
            final key = '$namespace/${args['key']}';
            switch (call.method) {
              case 'read':
                return values[key];
              case 'write':
                values[key] = args['value'] as String;
                return null;
              case 'delete':
                values.remove(key);
                return null;
              default:
                fail('Unexpected storage enumeration');
            }
          });
      final dedicated = AppleAiTransferConsentPersistence();
      await dedicated.write(
        'account.${account.namespace}',
        'synthetic consent record',
      );
      queriedNamespaces.clear();
      final credentials = SecureStorageService(localDataIdentity: account);
      expect(await credentials.exportAllApiKeys(), isEmpty);
      expect(
        queriedNamespaces,
        isNot(contains(AppleAiTransferConsentPersistence.namespace)),
      );
      expect(
        await dedicated.read('account.${account.namespace}'),
        'synthetic consent record',
      );
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    test(
      '$platform uses device-only dedicated namespace for every operation',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final values = <String, String>{};
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              final arguments = Map<String, dynamic>.from(
                call.arguments as Map,
              );
              final options = Map<String, dynamic>.from(
                arguments['options'] as Map,
              );
              expect(
                options['accountName'],
                AppleAiTransferConsentPersistence.namespace,
              );
              expect(options['accessibility'], 'first_unlock_this_device');
              expect(options['synchronizable'], 'false');
              if (platform == TargetPlatform.macOS) {
                expect(options['usesDataProtectionKeychain'], 'true');
              }
              final key = arguments['key'] as String;
              switch (call.method) {
                case 'read':
                  return values[key];
                case 'write':
                  values[key] = arguments['value'] as String;
                  return null;
                case 'delete':
                  values.remove(key);
                  return null;
                default:
                  fail('Unscoped native operation ${call.method}');
              }
            });
        final store = AiTransferConsentStore(
          AppleAiTransferConsentPersistence(),
        );
        final service = AiTransferConsentService(
          identity: account,
          store: store,
          identityIsCurrent: () => true,
        )..configure('synthetic-config');
        final scope = AiTransferConsentScope(
          destination: 'openai',
          purpose: AiTransferPurpose.chat,
          data: {AiTransferData.text},
          disclosureRevision: 1,
          configurationGeneration: 'synthetic-config',
        );
        expect(await service.approve(service.beginReview(scope)), isTrue);
        await store.eraseAccount(account);
        expect(values, isEmpty);
        expect(
          calls.map((call) => call.method),
          containsAll(['write', 'read', 'delete']),
        );
      },
    );
  }

  test(
    'erasure adapter awaits native deletion/readback and propagates failure',
    () async {
      final persistence = _ErasurePersistence();
      final store = AiTransferConsentStore(persistence);
      final container = ProviderContainer(
        overrides: [aiTransferConsentStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      var complete = false;
      final erasing = container.read(erase).then((_) {
        complete = true;
      });
      await persistence.started.future;
      expect(complete, isFalse);
      persistence.finish.complete();
      await expectLater(
        erasing,
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(complete, isFalse);
      expect(store.available(account), isFalse);
    },
  );
}

class _ErasurePersistence implements AiTransferConsentPersistence {
  final started = Completer<void>();
  final finish = Completer<void>();
  @override
  Future<void> delete(String key) async {
    started.complete();
    await finish.future;
    throw StateError('Synthetic native delete failure');
  }

  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async =>
      throw UnimplementedError();
}

class _Database extends Mock implements AppDatabase {}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.initial);
  final LocalDataIdentity initial;
  @override
  LocalDataIdentity build() => initial;
  void change(LocalDataIdentity identity) {
    state = identity;
  }
}

class _MemoryPersistence implements AiTransferConsentPersistence {
  int writes = 0;
  bool unavailable = false;
  Completer<String?>? heldRead;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async {
    if (unavailable) throw StateError('Synthetic unavailable store');
    return heldRead == null ? values[key] : await heldRead!.future;
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _QuiescenceHooks extends Fake implements LocalDataPartitionHooks {
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
}
