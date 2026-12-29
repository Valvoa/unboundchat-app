// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../helpers/silent_error_log_capture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_api_key_edit.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_secure_storage_service.dart';

class _MockPreferences extends Mock implements SharedPreferences {}

void main() {
  late MockSecureStorageService storage;
  late SelfHostedEndpointRepository repo;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    storage = MockSecureStorageService();
    repo = SelfHostedEndpointRepository(secureStorage: storage);

    final secrets = <String, String>{};
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      secrets[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(
      () => storage.read(any()),
    ).thenAnswer((call) async => secrets[call.positionalArguments.single]);
    when(() => storage.delete(any())).thenAnswer((call) async {
      secrets.remove(call.positionalArguments.single);
    });
  });

  test('failed queued endpoint write logs and still propagates', () async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final prefs = _MockPreferences();
    when(() => prefs.reload()).thenAnswer((_) async {});
    when(() => prefs.getString(any())).thenReturn(null);
    when(() => prefs.setString(any(), any())).thenAnswer((_) async => false);
    final subject = SelfHostedEndpointRepository(
      secureStorage: storage,
      preferences: () async => prefs,
    );
    await expectLater(
      subject.addEndpoint(
        name: 'private-canary',
        baseUrl: 'http://localhost:1234',
      ),
      throwsStateError,
    );
    logs.expectFailure(
      event: 'ui.async_dependency.degraded',
      source: 'self_hosted_endpoint_repository',
      type: 'StateError',
    );
  });

  test(
    'routing revision changes only with full URL and is shared across reloads',
    () async {
      final first = await repo.addEndpoint(
        name: 'Endpoint',
        baseUrl: 'https://host.test/tenant-a',
      );
      expect(first.routingRevision, isNotNull);
      await repo.updateEndpoint(
        first.copyWith(name: 'Renamed'),
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );
      expect(
        (await repo.getEndpoints()).single.routingRevision,
        first.routingRevision,
      );
      await repo.updateEndpoint(
        first.copyWith(baseUrl: 'https://host.test/tenant-b'),
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );
      final changed = (await repo.getEndpoints()).single;
      expect(changed.routingRevision, isNot(first.routingRevision));
      await repo.updateEndpoint(
        changed,
        apiKeyEdit: SelfHostedApiKeyEdit.replace('new-key'),
      );
      await repo.toggleEndpoint(first.id, false);
      expect(
        (await repo.getEndpoints()).single.routingRevision,
        changed.routingRevision,
      );
    },
  );

  test(
    'legacy revision migration serializes with another repository edit',
    () async {
      final legacy = SelfHostedEndpoint(
        id: 'legacy',
        name: 'Old',
        baseUrl: 'https://host.test/path',
        createdAt: DateTime(2026),
      );
      SharedPreferences.setMockInitialValues({
        'self_hosted_endpoints': jsonEncode([legacy.toJson()]),
      });
      final another = SelfHostedEndpointRepository(secureStorage: storage);
      final migration = repo.ensureConsentRoutingRevision('legacy');
      final edit = another.updateEndpoint(
        legacy.copyWith(name: 'New'),
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );
      final migrated = await migration;
      await edit;
      final stored = (await repo.getEndpoints()).single;
      expect(stored.name, 'New');
      expect(stored.routingRevision, migrated!.routingRevision);
    },
  );

  test('legacy consent migration rejects failed persistence', () async {
    final legacy = SelfHostedEndpoint(
      id: 'legacy',
      name: 'Old',
      baseUrl: 'https://host.test/path',
      createdAt: DateTime(2026),
    );
    final prefs = _MockPreferences();
    when(() => prefs.reload()).thenAnswer((_) async {});
    when(
      () => prefs.getString('self_hosted_endpoints'),
    ).thenReturn(jsonEncode([legacy.toJson()]));
    when(
      () => prefs.getString('self_hosted_credential_cleanup'),
    ).thenReturn(null);
    when(() => prefs.setString(any(), any())).thenAnswer((_) async => false);
    final failing = SelfHostedEndpointRepository(
      secureStorage: storage,
      preferences: () async => prefs,
    );
    await expectLater(
      failing.ensureConsentRoutingRevision('legacy'),
      throwsStateError,
    );
    expect(
      prefs.getString('self_hosted_endpoints'),
      jsonEncode([legacy.toJson()]),
    );
  });

  test(
    'failed staging publishes no endpoint and journal cleans up on restart',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      when(
        () => storage.write(any(), 'synthetic-failed'),
      ).thenThrow(SecureStorageException('Synthetic write failure'));
      await expectLater(
        repo.addEndpoint(
          name: 'Synthetic',
          baseUrl: 'https://host.test',
          apiKey: 'synthetic-failed',
        ),
        throwsA(isA<SecureStorageException>()),
      );
      logs.expectFailure(
        event: 'ui.async_dependency.degraded',
        source: 'self_hosted_endpoint_repository',
        type: 'ApplicationError',
      );
      final restarted = SelfHostedEndpointRepository(secureStorage: storage);
      expect(await restarted.getEndpoints(), isEmpty);
      verify(
        () => storage.delete(any(that: startsWith('self_hosted_credential_'))),
      ).called(1);
    },
  );

  test(
    'credential cleanup failure keeps durable journal and retries after restart',
    () async {
      final endpoint = await repo.addEndpoint(
        name: 'Synthetic',
        baseUrl: 'https://host.test',
        apiKey: 'synthetic',
      );
      final key = 'self_hosted_credential_${endpoint.credentialId}';
      when(
        () => storage.delete(key),
      ).thenThrow(SecureStorageException('Synthetic delete failure'));
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      await repo.deleteEndpoint(endpoint.id);
      expect(
        logs.lines,
        contains(
          allOf(
            contains(
              'event=model.self_hosted_endpoint_credential_delete.degraded',
            ),
            contains('errorCode=secure_storage_failure_unclassified'),
          ),
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('self_hosted_credential_cleanup'), contains(key));
      when(() => storage.delete(key)).thenAnswer((_) async {});
      final restarted = SelfHostedEndpointRepository(secureStorage: storage);
      expect(await restarted.getEndpoints(), isEmpty);
      expect(prefs.getString('self_hosted_credential_cleanup'), '[]');
      verify(() => storage.delete(key)).called(2);
    },
  );

  _testForeignCleanup(() => storage);

  group('SelfHostedEndpointRepository.getEndpoints', () {
    test('returns empty list when no endpoints are persisted', () async {
      expect(await repo.getEndpoints(), isEmpty);
    });

    test('returns the persisted endpoints (round-trip)', () async {
      await repo.addEndpoint(
        name: 'Local Ollama',
        baseUrl: 'http://localhost:11434',
      );
      await repo.addEndpoint(
        name: 'LM Studio',
        baseUrl: 'http://127.0.0.1:1234',
      );

      final endpoints = await repo.getEndpoints();
      expect(endpoints, hasLength(2));
      expect(
        endpoints.map((e) => e.name).toSet(),
        equals({'Local Ollama', 'LM Studio'}),
      );
    });

    test('propagates malformed persisted JSON without replacing it', () async {
      // Seed corrupt JSON directly.
      SharedPreferences.setMockInitialValues(<String, Object>{
        'self_hosted_endpoints': '{not valid json',
      });

      await expectLater(repo.getEndpoints(), throwsFormatException);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('self_hosted_endpoints'), '{not valid json');
    });
  });

  group('unreadable endpoint storage', () {
    final endpoint = SelfHostedEndpoint(
      id: 'legacy',
      name: 'private-canary',
      baseUrl: 'https://host.test',
      createdAt: DateTime(2026),
    );
    final corruptValues = {
      'invalid JSON': '{not valid json',
      'empty JSON': '',
      'wrong root type': '{}',
      'malformed endpoint': jsonEncode([
        endpoint.toJson(),
        {...endpoint.toJson(), 'createdAt': 'invalid-date'},
      ]),
    };
    final operations = <String, Future<dynamic> Function()>{
      'load': () => repo.getEndpoints(),
      'add': () => repo.addEndpoint(
        name: 'New',
        baseUrl: 'https://new.test',
        apiKey: 'synthetic-secret',
      ),
      'update': () => repo.updateEndpoint(
        endpoint,
        apiKeyEdit: SelfHostedApiKeyEdit.replace('synthetic-secret'),
      ),
      'delete': () => repo.deleteEndpoint(endpoint.id),
      'toggle': () => repo.toggleEndpoint(endpoint.id, false),
      'migrate': () => repo.ensureConsentRoutingRevision(endpoint.id),
    };
    for (final corrupt in corruptValues.entries) {
      for (final operation in operations.entries) {
        test('${operation.key} preserves ${corrupt.key}', () async {
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          final journal = jsonEncode(['self_hosted_key_legacy']);
          SharedPreferences.setMockInitialValues({
            'self_hosted_endpoints': corrupt.value,
            'self_hosted_credential_cleanup': journal,
          });

          await expectLater(operation.value(), throwsA(anything));

          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          expect(prefs.getString('self_hosted_endpoints'), corrupt.value);
          expect(prefs.getString('self_hosted_credential_cleanup'), journal);
          verifyNever(() => storage.write(any(), any()));
          verifyNever(() => storage.delete(any()));
          verifyNever(() => storage.read(any()));
          expect(
            logs.lines,
            contains(
              allOf(
                contains('event=model.self_hosted_endpoint_load.failed'),
                contains('errorRuntimeType='),
                contains('errorCode=operation_invalid_format'),
              ),
            ),
          );

          // A failed read must not poison the serialized queue after repair.
          await prefs.setString('self_hosted_endpoints', '[]');
          expect(await repo.getEndpoints(), isEmpty);
        });
      }
    }
  });

  group('SelfHostedEndpointRepository.addEndpoint', () {
    test('stores the API key in secure storage when provided', () async {
      final endpoint = await repo.addEndpoint(
        name: 'Auth-protected',
        baseUrl: 'https://example.test',
        apiKey: 'sk-secret',
      );

      verify(
        () => storage.write(
          'self_hosted_credential_${endpoint.credentialId}',
          'sk-secret',
        ),
      ).called(1);
    });

    test('does NOT touch secure storage when apiKey is null', () async {
      await repo.addEndpoint(
        name: 'No-auth',
        baseUrl: 'http://localhost:11434',
      );

      verifyNever(() => storage.write(any(), any()));
    });

    test('does NOT touch secure storage when apiKey is empty string', () async {
      await repo.addEndpoint(
        name: 'No-auth',
        baseUrl: 'http://localhost:11434',
        apiKey: '',
      );

      verifyNever(() => storage.write(any(), any()));
    });
  });

  group('SelfHostedEndpointRepository.updateEndpoint', () {
    test('is a no-op when the endpoint ID is not found', () async {
      final stranger = SelfHostedEndpoint.create(
        name: 'Stranger',
        baseUrl: 'http://nope',
      );

      await repo.updateEndpoint(
        stranger,
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );

      verifyNever(() => storage.write(any(), any()));
      expect(await repo.getEndpoints(), isEmpty);
    });

    test('overwrites the persisted endpoint with the new values', () async {
      final original = await repo.addEndpoint(
        name: 'Old name',
        baseUrl: 'http://localhost:11434',
      );

      final renamed = original.copyWith(name: 'New name');
      await repo.updateEndpoint(
        renamed,
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );

      final endpoints = await repo.getEndpoints();
      expect(endpoints, hasLength(1));
      expect(endpoints.single.name, 'New name');
    });

    test('writes new API key when provided as non-empty string', () async {
      final endpoint = await repo.addEndpoint(name: 'X', baseUrl: 'http://x');

      await repo.updateEndpoint(
        endpoint,
        apiKeyEdit: SelfHostedApiKeyEdit.replace('sk-new'),
      );

      verify(
        () => storage.write(
          any(that: startsWith('self_hosted_credential_')),
          'sk-new',
        ),
      ).called(1);
    });

    test('removes the referenced API key when explicitly removed', () async {
      final endpoint = await repo.addEndpoint(
        name: 'X',
        baseUrl: 'http://x',
        apiKey: 'sk-old',
      );
      when(
        () => storage.read('self_hosted_key_${endpoint.id}'),
      ).thenAnswer((_) async => 'sk-old');

      await repo.updateEndpoint(
        endpoint,
        apiKeyEdit: const SelfHostedApiKeyEdit.remove(),
      );

      verify(
        () => storage.delete('self_hosted_credential_${endpoint.credentialId}'),
      ).called(1);
    });

    test('does not touch the key store when apiKey is null', () async {
      final endpoint = await repo.addEndpoint(
        name: 'X',
        baseUrl: 'http://x',
        apiKey: 'sk-original',
      );
      clearInteractions(storage);

      final renamed = endpoint.copyWith(name: 'Renamed');
      await repo.updateEndpoint(
        renamed,
        apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
      );

      verifyNever(() => storage.write(any(), any()));
      verifyNever(() => storage.delete(any()));
    });

    test(
      'does not persist a new origin when replacement key storage fails',
      () async {
        final endpoint = await repo.addEndpoint(
          name: 'Gateway',
          baseUrl: 'https://gateway-a.example/v1',
          apiKey: 'sk-old',
        );
        final storageKey = 'self_hosted_key_${endpoint.id}';
        when(() => storage.read(storageKey)).thenAnswer((_) async => 'sk-old');
        when(
          () => storage.write(any(), 'sk-new'),
        ).thenThrow(Exception('secure storage unavailable'));

        final moved = endpoint.copyWith(
          baseUrl: 'https://gateway-b.example/v1',
        );

        await expectLater(
          repo.updateEndpoint(
            moved,
            apiKeyEdit: SelfHostedApiKeyEdit.replace('sk-new'),
          ),
          throwsA(isA<Exception>()),
        );
        expect(
          (await repo.getEndpoints()).single.baseUrl,
          'https://gateway-a.example/v1',
        );
      },
    );

    test('requires confirmation to keep a key across origins', () async {
      final endpoint = await repo.addEndpoint(
        name: 'Gateway',
        baseUrl: 'https://gateway-a.example/v1',
        apiKey: 'sk-old',
      );
      when(
        () => storage.read('self_hosted_key_${endpoint.id}'),
      ).thenAnswer((_) async => 'sk-old');

      await expectLater(
        repo.updateEndpoint(
          endpoint.copyWith(baseUrl: 'https://gateway-b.example/v1'),
          apiKeyEdit: const SelfHostedApiKeyEdit.keep(),
        ),
        throwsStateError,
      );
      expect(
        (await repo.getEndpoints()).single.baseUrl,
        'https://gateway-a.example/v1',
      );
    });
  });

  group('SelfHostedEndpointRepository.deleteEndpoint', () {
    test('removes the endpoint and its API key', () async {
      final endpoint = await repo.addEndpoint(
        name: 'X',
        baseUrl: 'http://x',
        apiKey: 'sk',
      );

      await repo.deleteEndpoint(endpoint.id);

      expect(await repo.getEndpoints(), isEmpty);
      verify(
        () => storage.delete('self_hosted_credential_${endpoint.credentialId}'),
      ).called(1);
    });

    test('swallows secure-storage delete failures '
        '(key may not exist)', () async {
      final endpoint = await repo.addEndpoint(name: 'X', baseUrl: 'http://x');
      when(() => storage.delete(any())).thenThrow(Exception('not found'));

      // Must not throw — documented in
      // self_hosted_endpoint_repository.dart:152 catch block.
      await repo.deleteEndpoint(endpoint.id);

      expect(await repo.getEndpoints(), isEmpty);
    });

    test('does nothing for a non-existent endpoint id', () async {
      await repo.deleteEndpoint('does-not-exist');
      expect(await repo.getEndpoints(), isEmpty);
    });
  });

  group('SelfHostedEndpointRepository.toggleEndpoint', () {
    test('flips isEnabled flag for the given endpoint', () async {
      final endpoint = await repo.addEndpoint(name: 'X', baseUrl: 'http://x');
      expect(endpoint.isEnabled, isTrue);

      await repo.toggleEndpoint(endpoint.id, false);

      final endpoints = await repo.getEndpoints();
      expect(endpoints.single.isEnabled, isFalse);
    });

    test('is a no-op when the endpoint id is not found', () async {
      await repo.toggleEndpoint('unknown', false);
      expect(await repo.getEndpoints(), isEmpty);
    });
  });

  group('SelfHostedEndpointRepository.getApiKey', () {
    test('returns the secret value from storage', () async {
      final endpoint = await repo.addEndpoint(
        name: 'X',
        baseUrl: 'http://x',
        apiKey: 'sk-1',
      );
      when(
        () => storage.read('self_hosted_key_${endpoint.id}'),
      ).thenAnswer((_) async => 'sk-1');

      expect(await repo.getApiKey(endpoint.id), 'sk-1');
    });

    test('returns null when no key is stored', () async {
      when(() => storage.read(any())).thenAnswer((_) async => null);

      expect(await repo.getApiKey('any-id'), isNull);
    });

    test(
      'propagates storage failures instead of masking them as no-key',
      () async {
        final endpoint = await repo.addEndpoint(
          name: 'X',
          baseUrl: 'https://host.test',
          apiKey: 'synthetic',
        );
        when(
          () => storage.read(any()),
        ).thenThrow(SecureStorageException('Failed to read secure value'));

        expect(
          () => repo.getApiKey(endpoint.id),
          throwsA(isA<SecureStorageException>()),
        );
      },
    );
  });

  group('SelfHostedEndpointRepository.hasEnabledEndpoints', () {
    test('returns false when there are no endpoints', () async {
      expect(await repo.hasEnabledEndpoints(), isFalse);
    });

    test('returns true when at least one endpoint is enabled', () async {
      await repo.addEndpoint(name: 'A', baseUrl: 'http://a');
      await repo.addEndpoint(name: 'B', baseUrl: 'http://b');

      expect(await repo.hasEnabledEndpoints(), isTrue);
    });

    test('returns false when every endpoint is disabled', () async {
      final a = await repo.addEndpoint(name: 'A', baseUrl: 'http://a');
      final b = await repo.addEndpoint(name: 'B', baseUrl: 'http://b');

      await repo.toggleEndpoint(a.id, false);
      await repo.toggleEndpoint(b.id, false);

      expect(await repo.hasEnabledEndpoints(), isFalse);
    });
  });
}

void _testForeignCleanup(MockSecureStorageService Function() storageForTest) {
  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('synthetic-account'),
  ]) {
    test('cleanup drops foreign entries for ${identity.kind.name}', () async {
      final storage = storageForTest();
      const foreign = {
        'unboundchat.pending_local_account_erasure_user_id_v1': 'test-intent',
        'unrelated_key': 'test-value',
      };
      const own = ['self_hosted_key_legacy', 'self_hosted_credential_current'];
      final journalKey = localDataPreferenceKey(
        identity,
        'self_hosted_credential_cleanup',
      );
      SharedPreferences.setMockInitialValues({
        journalKey: jsonEncode([...foreign.keys, ...own]),
      });
      for (final entry in foreign.entries) {
        await storage.write(entry.key, entry.value);
      }
      final subject = SelfHostedEndpointRepository(
        secureStorage: storage,
        identity: identity,
      );
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);

      expect(await subject.getEndpoints(), isEmpty);

      expect(verify(() => storage.delete(captureAny())).captured, own);
      for (final entry in foreign.entries) {
        expect(await storage.read(entry.key), entry.value);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getString(journalKey), '[]');
      expect(logs.lines, isEmpty);
    });
  }
}
