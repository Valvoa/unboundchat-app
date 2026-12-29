// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_secure_storage_service.dart';

/// Answers every request with one fixed status, without a network.
class _StatusAdapter implements HttpClientAdapter {
  _StatusAdapter(this.status);

  final int status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{}',
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  setUpAll(() {
    registerFallbackValue(ApiProvider.openRouter);
  });

  late MockSecureStorageService storage;
  late ApiKeyRepositoryImpl repo;

  setUp(() {
    storage = MockSecureStorageService();
    repo = ApiKeyRepositoryImpl(storage: storage);

    // Default stubs — every test overrides what it cares about.
    when(() => storage.saveApiKey(any(), any())).thenAnswer((_) async {});
    when(() => storage.getApiKey(any())).thenAnswer((_) async => null);
    when(() => storage.deleteApiKey(any())).thenAnswer((_) async {});
    when(() => storage.hasApiKey(any())).thenAnswer((_) async => false);
  });

  group('ApiKeyRepositoryImpl.saveApiKey', () {
    test('delegates to secure storage', () async {
      await repo.saveApiKey(ApiProvider.openRouter, 'sk-test');
      verify(
        () => storage.saveApiKey(ApiProvider.openRouter, 'sk-test'),
      ).called(1);
    });

    test('records the addedAt timestamp for getConfiguredKeys', () async {
      final beforeSave = DateTime.now();
      await repo.saveApiKey(ApiProvider.openRouter, 'sk-test');

      when(
        () => storage.hasApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async => true);

      final configured = await repo.getConfiguredKeys();
      expect(configured, hasLength(1));
      expect(configured.first.provider, ApiProvider.openRouter);
      expect(configured.first.isValid, isTrue);
      expect(
        configured.first.addedAt.isAtSameMomentAs(beforeSave) ||
            configured.first.addedAt.isAfter(beforeSave),
        isTrue,
      );
    });
  });

  group('ApiKeyRepositoryImpl.getApiKey', () {
    test('returns the value from secure storage', () async {
      when(
        () => storage.getApiKey(ApiProvider.openAi),
      ).thenAnswer((_) async => 'sk-real');
      final key = await repo.getApiKey(ApiProvider.openAi);
      expect(key, 'sk-real');
    });

    test('returns null when storage has no key', () async {
      final key = await repo.getApiKey(ApiProvider.google);
      expect(key, isNull);
    });
  });

  group('ApiKeyRepositoryImpl.deleteApiKey', () {
    test('delegates to secure storage and clears the addedAt entry', () async {
      await repo.saveApiKey(ApiProvider.openRouter, 'sk-test');
      await repo.deleteApiKey(ApiProvider.openRouter);

      verify(() => storage.deleteApiKey(ApiProvider.openRouter)).called(1);

      // hasApiKey returns false, so getConfiguredKeys should be empty.
      when(() => storage.hasApiKey(any())).thenAnswer((_) async => false);
      final configured = await repo.getConfiguredKeys();
      expect(configured, isEmpty);
    });
  });

  group('ApiKeyRepositoryImpl.hasApiKey', () {
    test('reflects secure storage true/false', () async {
      when(
        () => storage.hasApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async => true);
      when(
        () => storage.hasApiKey(ApiProvider.openAi),
      ).thenAnswer((_) async => false);

      expect(await repo.hasApiKey(ApiProvider.openRouter), isTrue);
      expect(await repo.hasApiKey(ApiProvider.openAi), isFalse);
    });
  });

  group('ApiKeyRepositoryImpl.getConfiguredKeys', () {
    test('returns one entry per provider that has a key', () async {
      when(
        () => storage.hasApiKey(ApiProvider.openRouter),
      ).thenAnswer((_) async => true);
      when(
        () => storage.hasApiKey(ApiProvider.openAi),
      ).thenAnswer((_) async => true);
      when(
        () => storage.hasApiKey(ApiProvider.google),
      ).thenAnswer((_) async => false);

      final configured = await repo.getConfiguredKeys();
      expect(configured, hasLength(2));
      expect(
        configured.map((k) => k.provider).toSet(),
        equals({ApiProvider.openRouter, ApiProvider.openAi}),
      );
    });

    test('returns an empty list when no providers are configured', () async {
      final configured = await repo.getConfiguredKeys();
      expect(configured, isEmpty);
    });
  });

  group('ApiKeyRepositoryImpl.validateApiKey refused checks', () {
    const key = 'sk-sentinel-key-must-not-appear';
    late List<String> lines;

    setUp(() {
      lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      // Release builds attach the provider diagnostics; a refused check
      // must stay out of them there too.
      ApiLoggingInterceptor.debugForceAttach = true;
    });

    tearDown(() {
      ApiLoggingInterceptor.debugForceAttach = false;
      AppLogger.instance.clearSessionSink();
    });

    Future<ApiKeyValidationResult> check(ApiProvider provider, int status) {
      final dio = Dio()..httpClientAdapter = _StatusAdapter(status);
      return ApiKeyRepositoryImpl(
        storage: storage,
        dio: dio,
      ).validateApiKey(provider, key);
    }

    List<String> validationRows() => lines
        .where(
          (line) => line.contains(
            'event=${LogEvents.settingsApiKeyValidationDegraded.id} ',
          ),
        )
        .toList();

    void expectNoProviderFailureOrSecret() {
      for (final line in lines) {
        expect(line, isNot(contains(LogEvents.apiProviderFailed.id)));
        expect(line, isNot(contains('sentinel')));
        expect(line, isNot(contains('openrouter.ai')));
        expect(line, isNot(contains('api.openai.com')));
        expect(line, isNot(contains('googleapis')));
      }
    }

    test('a 403 from OpenRouter reports one key_rejected event', () async {
      final result = await check(ApiProvider.openRouter, 403);

      expect(
        result,
        isA<ApiKeyInvalid>().having(
          (invalid) => invalid.message,
          'message',
          'API key does not have access',
        ),
      );
      final rows = validationRows();
      expect(rows, hasLength(1), reason: lines.join('\n'));
      expect(rows.single, contains('provider=open_router'));
      expect(rows.single, contains('reason=key_rejected'));
      expect(rows.single, contains('statusCode=403'));
      expect(rows.single, contains('errorCode=provider_authentication_failed'));
      expectNoProviderFailureOrSecret();
    });

    test('a 200 reports nothing', () async {
      final result = await check(ApiProvider.openRouter, 200);

      expect(result, isA<ApiKeyValid>());
      expect(validationRows(), isEmpty, reason: lines.join('\n'));
      expectNoProviderFailureOrSecret();
    });

    test('a 500 reports one unexpected_status event', () async {
      final result = await check(ApiProvider.openRouter, 500);

      expect(
        result,
        isA<ApiKeyValidationError>().having(
          (error) => error.message,
          'message',
          'Unexpected response: 500',
        ),
      );
      final rows = validationRows();
      expect(rows, hasLength(1), reason: lines.join('\n'));
      expect(rows.single, contains('reason=unexpected_status'));
      expect(rows.single, contains('statusCode=500'));
      expect(rows.single, contains('errorCode=provider_api_error'));
      expectNoProviderFailureOrSecret();
    });

    for (final (provider, status, reason) in [
      (ApiProvider.openRouter, 401, 'key_rejected'),
      (ApiProvider.openAi, 401, 'key_rejected'),
      (ApiProvider.openAi, 403, 'unexpected_status'),
      (ApiProvider.google, 400, 'key_rejected'),
      (ApiProvider.google, 403, 'key_rejected'),
      (ApiProvider.google, 401, 'unexpected_status'),
    ]) {
      test('${provider.name} $status reports one $reason event', () async {
        final result = await check(provider, status);

        expect(
          result,
          reason == 'key_rejected'
              ? isA<ApiKeyInvalid>()
              : isA<ApiKeyValidationError>(),
        );
        final rows = validationRows();
        expect(rows, hasLength(1), reason: lines.join('\n'));
        expect(rows.single, contains('reason=$reason'));
        expect(rows.single, contains('statusCode=$status'));
        expectNoProviderFailureOrSecret();
      });
    }
  });
}
