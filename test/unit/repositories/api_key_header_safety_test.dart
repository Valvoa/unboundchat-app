// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';

import '../../helpers/mock_secure_storage_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnosis.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

/// The real dart:io client. A test binding, once initialized, would answer
/// every request with a fake 400 and hide the header failure.
final class _LoopbackHttp extends HttpOverrides {}

Future<T> _loopback<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, _LoopbackHttp());

const _key = 'sk-or-v1-fixture-key-not-real';

void main() {
  setUpAll(() => registerFallbackValue(ApiProvider.openRouter));
  late HttpServer server;
  late List<String?> authorizations;
  late List<String> lines;
  late Map<ApiProvider, String> keys;
  late Map<String, String> values;

  MockSecureStorageService storageDouble() {
    final storage = MockSecureStorageService();
    when(
      () => storage.read(any()),
    ).thenAnswer((call) async => values[call.positionalArguments.single]);
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      values[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => storage.saveApiKey(any(), any())).thenAnswer((call) async {
      keys[call.positionalArguments[0] as ApiProvider] =
          call.positionalArguments[1] as String;
    });
    when(
      () => storage.getApiKey(any()),
    ).thenAnswer((call) async => keys[call.positionalArguments.single]);
    when(() => storage.hasApiKey(any())).thenAnswer(
      (call) async => keys.containsKey(call.positionalArguments.single),
    );
    return storage;
  }

  setUp(() async {
    keys = {};
    values = {};
    authorizations = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final authorization = request.headers.value('authorization');
      authorizations.add(authorization);
      request.response.statusCode = authorization == 'Bearer $_key' ? 200 : 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"data":{}}');
      await request.response.close();
    });
    lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    // Release builds attach the provider diagnostics that produced the row.
    ApiLoggingInterceptor.debugForceAttach = true;
  });

  tearDown(() async {
    ApiLoggingInterceptor.debugForceAttach = false;
    AppLogger.instance.clearSessionSink();
    await server.close(force: true);
  });

  /// The production Dio stack, pointed at loopback instead of openrouter.ai.
  Dio loopbackDio() => Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final target = Uri.parse(options.path);
          options.path = Uri.parse(
            'http://127.0.0.1:${server.port}',
          ).replace(path: target.path).toString();
          handler.next(options);
        },
      ),
    );

  void expectNoKeyMaterial() {
    for (final line in lines) {
      expect(line, isNot(contains('fixture-key')));
      expect(line, isNot(contains('\u200B')));
      expect(line.toLowerCase(), isNot(contains('u200b')));
    }
  }

  test('mechanism: a zero-width character in the key fails the header as '
      'operation_invalid_format before any request is sent', () async {
    final dio = Dio();
    ApiLoggingInterceptor.attachTo(dio);
    final failure = await _loopback(() async {
      try {
        await dio.get<Object?>(
          'http://127.0.0.1:${server.port}/api/v1/key',
          options: Options(headers: {'Authorization': 'Bearer $_key\u200B'}),
        );
      } on DioException catch (error) {
        return error;
      }
      return null;
    });
    expect(failure?.type, DioExceptionType.unknown);
    expect(failure?.error, isA<FormatException>());
    expect(
      diagnoseFailure(failure!, fallbackCode: 'unused').code,
      AppErrorCode.operationInvalidFormat,
    );
    expect(authorizations, isEmpty);
    final rows = lines
        .where(
          (line) => line.contains('event=${LogEvents.apiProviderFailed.id} '),
        )
        .toList();
    expect(rows, hasLength(1), reason: lines.join('\n'));
    expect(rows.single, contains('errorCode=operation_invalid_format'));
    expectNoKeyMaterial();
  });

  test('a key with an inner invisible character is refused before any '
      'request', () async {
    final repository = ApiKeyRepositoryImpl(
      storage: storageDouble(),
      dio: loopbackDio(),
    );
    final result = await _loopback(
      () => repository.validateApiKey(
        ApiProvider.openRouter,
        'sk-or-v1-fixture\u200B-key-not-real',
      ),
    );
    expect(result, isA<ApiKeyInvalid>());
    expect(authorizations, isEmpty);
    final rows = lines.where((line) => line.contains('errorCode=')).toList();
    expect(rows, hasLength(1), reason: lines.join('\n'));
    expect(
      rows.single,
      contains('event=${LogEvents.settingsApiKeyValidationDegraded.id} '),
    );
    expect(rows.single, contains('provider=open_router'));
    expect(rows.single, contains('reason=key_invalid_characters'));
    expect(rows.single, contains('errorCode=operation_invalid_argument'));
    expectNoKeyMaterial();
  });

  test('a pasted key loses surrounding invisible characters before it is '
      'checked and saved', () async {
    final storage = storageDouble();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(
          ApiKeyRepositoryImpl(storage: storage, dio: loopbackDio()),
        ),
        secureStorageProvider.overrideWithValue(storage),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final result = await _loopback(
      () => container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(
            ApiProvider.openRouter,
            '\u200B\u00A0$_key\r\n\u200B',
          ),
    );
    expect(result, isA<ApiKeyValid>());
    expect(authorizations, ['Bearer $_key']);
    expect(keys[ApiProvider.openRouter], _key);
    expect(lines.where((line) => line.contains('errorCode=')), isEmpty);
    expectNoKeyMaterial();
  });

  test('rejecting an illegal stored key keeps the invalid-key outcome '
      'and reports once', () async {
    keys[ApiProvider.openRouter] = 'sk-or-v1-fixture\u200B-key-not-real';
    final storage = storageDouble();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(
          ApiKeyRepositoryImpl(storage: storage, dio: loopbackDio()),
        ),
        secureStorageProvider.overrideWithValue(storage),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, keys[ApiProvider.openRouter]!);
    expect(result, isA<ApiKeyStoredKeyRejected>());
    expect(authorizations, isEmpty);
    expect(lines.where((line) => line.contains('errorCode=')), hasLength(1));
    expectNoKeyMaterial();
  });

  test('one controller validation failure emits one degraded row', () async {
    final storage = storageDouble();
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.reject(
              DioException(
                requestOptions: options,
                error: StateError('fixture transport unavailable'),
              ),
            );
          },
        ),
      );
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(
          ApiKeyRepositoryImpl(storage: storage, dio: dio),
        ),
        secureStorageProvider.overrideWithValue(storage),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, _key);
    expect(result, isA<ApiKeyValidationError>());
    final rows = lines.where(
      (line) => line.contains(
        'event=${LogEvents.settingsApiKeyValidationDegraded.id} ',
      ),
    );
    expect(rows, hasLength(1));
    expect(
      lines.where((line) => line.contains('event=settings.api_key_validate.')),
      hasLength(1),
    );
    expect(authorizations, isEmpty);
    expectNoKeyMaterial();
  });

  for (final provider in ApiProvider.values) {
    test(
      'whitespace-only stored ${provider.name} key stays configured and recoverable',
      () async {
        keys[provider] = ' \t\r\n';
        final storage = storageDouble();
        var freeTierReads = 0;
        final container = ProviderContainer(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            freeTierOpenRouterServiceProvider.overrideWith((ref) async {
              freeTierReads++;
              throw StateError('free tier must not be used');
            }),
          ],
        );
        addTearDown(container.dispose);
        final serviceProvider = switch (provider) {
          ApiProvider.openRouter => asyncOpenRouterServiceProvider,
          ApiProvider.openAi => asyncOpenAIServiceProvider,
          ApiProvider.google => asyncGeminiServiceProvider,
        };
        final service = await container.read(serviceProvider.future);
        expect(container.read(serviceProvider).hasError, isFalse);
        expect(service, isNotNull);
        final Future<Object?> request;
        switch (provider) {
          case ApiProvider.openRouter:
            final router = await container.read(
              asyncOpenRouterServiceProvider.future,
            );
            expect(router!.isFreeTier, isFalse);
            request = router.getModels();
          case ApiProvider.openAi:
            request = (await container.read(
              asyncOpenAIServiceProvider.future,
            ))!.getModels();
          case ApiProvider.google:
            request = (await container.read(
              asyncGeminiServiceProvider.future,
            ))!.getModels();
        }
        await expectLater(
          request,
          throwsA(
            isA<LoggableError>().having(
              (error) => error.errorCode,
              'authentication',
              AppErrorCode.providerAuthenticationFailed,
            ),
          ),
        );
        expect(freeTierReads, 0);
        expect(authorizations, isEmpty);
        expect(
          lines.where((line) => line.contains('phase=key_load')),
          hasLength(1),
        );
        expectNoKeyMaterial();
      },
    );
  }

  test(
    'whitespace-only self-hosted key builds a recoverable configured client',
    () async {
      final endpoint = SelfHostedEndpoint(
        id: 'whitespace',
        name: 'Fixture',
        baseUrl: 'https://localhost:1234/v1',
        credentialId: 'fixture',
        createdAt: DateTime.utc(2026),
      );
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({
        'self_hosted_endpoints': jsonEncode([endpoint.toJson()]),
      });
      values['self_hosted_credential_fixture'] = ' \t\r\n';
      final storage = storageDouble();
      final container = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(storage)],
      );
      addTearDown(container.dispose);
      await container.read(selfHostedEndpointsProvider.future);
      final service = await container.read(
        selfHostedServiceProvider(endpoint.id).future,
      );
      expect(service, isNotNull);
      expect(
        container.read(selfHostedServiceProvider(endpoint.id)).hasError,
        isFalse,
      );
      await expectLater(
        service!.getModels(
          endpointId: endpoint.id,
          endpointName: endpoint.name,
        ),
        throwsA(
          isA<SelfHostedException>().having(
            (error) => error.errorCode,
            'authentication',
            AppErrorCode.providerAuthenticationFailed,
          ),
        ),
      );
      expect(
        lines.where((line) => line.contains('phase=key_load')),
        hasLength(1),
      );
      final connection = await service.testConnection(
        endpointId: endpoint.id,
        endpointName: endpoint.name,
      );
      expect(connection.isSuccess, isFalse);
      expect(connection.message, 'Authentication failed. Check your API key.');
      expect(
        lines.where((line) => line.contains('phase=key_load')),
        hasLength(1),
      );
      expect(authorizations, isEmpty);
    },
  );

  test('only printable ASCII keys are header safe', () {
    expect(isHeaderSafeApiKey(_key), isTrue);
    for (final key in [
      '',
      'sk-or-v1 fixture',
      'sk-or-v1\tfixture',
      'sk-or-v1\nfixture',
      'sk-or-v1\u00A0fixture',
      'sk-or-v1\u2013fixture',
      'sk-or-v1\u200Dfixture',
    ]) {
      expect(isHeaderSafeApiKey(key), isFalse, reason: key.codeUnits.join());
    }
    expect(normalizeApiKeyInput('\uFEFF\u2060 $_key \u200C\t'), _key);
    expect(normalizeApiKeyInput('a\u200Bb'), 'a\u200Bb');
    expect(normalizeApiKeyInput('\u0085\u2003$_key\u202F\u3000'), _key);
  });
}
