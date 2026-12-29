// SPDX-License-Identifier: MIT
import '../../../helpers/free_tier_test_defaults.dart';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide Headers;
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/constants/api_constants.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_connection_provider.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/cloud/cloud_grant_configuration.dart';
import 'package:unboundchat/services/cloud/cloud_grant_providers.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart'
    show ApiProvider;
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/mock_services.dart' show MockSyncAuthService;
import '../../../helpers/test_database.dart';

class _RecordingFactory {
  final clients = <Dio>[];
  final requests = <RequestOptions>[];

  Dio create([BaseOptions? options]) {
    final dio = createHttpClient(options);
    dio.httpClientAdapter = _OfflineAdapter(requests);
    clients.add(dio);
    return dio;
  }

  void close() {
    for (final client in clients) {
      client.close(force: true);
    }
  }
}

class _OfflineAdapter implements HttpClientAdapter {
  _OfflineAdapter(this.requests);
  final List<RequestOptions> requests;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      '{"admission_token":"${'a' * 43}","data":[]}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _RecordingFactory factory;
  late ProviderContainer container;
  late AppDatabase db;

  setUpAll(() async {
    registerFallbackValue(ApiProvider.openRouter);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.marko.unboundchat/hermes_fcm/methods'),
          (_) async => <Object>[],
        );
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'synthetic',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      httpClient: MockClient((_) async => http.Response('{}', 200)),
    );
  });
  tearDownAll(() => Supabase.instance.dispose());

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
    factory = _RecordingFactory();
    db = createTestDatabase();
    final storage = MockSecureStorageService();
    when(
      () => storage.getApiKey(any()),
    ).thenAnswer((_) async => 'synthetic-key');
    when(() => storage.readCodexCredentials()).thenAnswer(
      (_) async =>
          '{"access_token":"synthetic-token","refresh_token":"synthetic-refresh"}',
    );
    container = ProviderContainer(
      overrides: [
        ...noSavedFreeTierAgentOverrides(),
        httpClientFactoryProvider.overrideWithValue(factory.create),
        databaseProvider.overrideWithValue(db),
        syncEncryptionProvider.overrideWith(SyncEncryptionService.new),
        syncAuthProvider.overrideWithValue(MockSyncAuthService()),
        cloudGrantConfigurationProvider.overrideWithValue(
          CloudGrantConfiguration.fromKeys({
            'synthetic': base64UrlEncode(
              List<int>.filled(32, 0),
            ).replaceAll('=', ''),
          }),
        ),
        secureStorageProvider.overrideWithValue(storage),
        freeTierStatusProvider.overrideWith((_) async => FreeTierStatus.zero()),
        freeTierAdmissionProvider.overrideWith((_) async => 'a' * 43),
        freeTierDeviceIdProvider.overrideWith((_) async => 'synthetic-device'),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    factory.close();
    await db.close();
    BackendBuildProfile.debugSelectedOverride = null;
    AppConfig.debugApplePureByokOverride = null;
  });

  test(
    'factory preserves supplied options and creates independent clients',
    () {
      const factory = createHttpClient;
      final options = BaseOptions(
        baseUrl: 'https://example.invalid',
        connectTimeout: const Duration(seconds: 7),
        headers: {'X-Synthetic': 'value'},
        followRedirects: false,
      );
      final first = factory(options);
      final second = factory();
      addTearDown(() => first.close(force: true));
      addTearDown(() => second.close(force: true));
      expect(first.options, same(options));
      expect(first, isNot(same(second)));
      expect(second.options.baseUrl, isEmpty);
      expect(second.options.connectTimeout, isNull);
      expect(second.options.receiveTimeout, isNull);
      expect(second.options.sendTimeout, isNull);
      expect(second.interceptors, hasLength(1)); // Dio's implied content type.
    },
  );

  _modelProviderTests(() => container, () => factory);
  _serviceProviderTests(() => container, () => factory);
  _nestedProviderTests(() => container, () => factory);
}

void _modelProviderTests(
  ProviderContainer Function() container,
  _RecordingFactory Function() factory,
) {
  test('OpenRouter provider uses overridden factory', () async {
    expect(
      await container().read(asyncOpenRouterServiceProvider.future),
      isNotNull,
    );
    expect(factory().clients, hasLength(1));
    expect(
      factory().clients.single.options.baseUrl,
      ApiConstants.openRouterBaseUrl,
    );
  });
  test('OpenAI provider uses overridden factory', () async {
    expect(
      await container().read(asyncOpenAIServiceProvider.future),
      isNotNull,
    );
    expect(factory().clients, hasLength(1));
    expect(
      factory().clients.single.options.baseUrl,
      ApiConstants.openAiBaseUrl,
    );
  });
  test('Gemini provider uses overridden factory', () async {
    expect(
      await container().read(asyncGeminiServiceProvider.future),
      isNotNull,
    );
    expect(factory().clients, hasLength(1));
    expect(
      factory().clients.single.options.baseUrl,
      ApiConstants.googleBaseUrl,
    );
  });
  test('Codex auth provider uses overridden factory', () {
    container().read(codexAuthProvider);
    expect(factory().clients, hasLength(1));
    expect(
      factory().clients.single.options.connectTimeout,
      const Duration(seconds: 15),
    );
  });
  test(
    'Codex service provider uses overridden factory for auth and API',
    () async {
      expect(
        await container().read(asyncCodexServiceProvider.future),
        isNotNull,
      );
      expect(factory().clients, hasLength(2));
      expect(
        factory().clients.last.options.baseUrl,
        'https://chatgpt.com/backend-api/codex',
      );
    },
  );
}

void _serviceProviderTests(
  ProviderContainer Function() container,
  _RecordingFactory Function() factory,
) {
  test('API key repository provider uses overridden factory', () {
    container().read(apiKeyRepositoryProvider);
    expect(factory().clients, hasLength(1));
  });
  test('update provider uses overridden factory', () {
    container().read(appUpdateServiceProvider);
    expect(factory().clients, hasLength(1));
  });
  test('desktop subscription provider uses overridden factory', () {
    container().read(desktopSubscriptionServiceProvider);
    expect(factory().clients, hasLength(1));
    expect(
      factory().clients.single.options.receiveTimeout,
      const Duration(seconds: 10),
    );
  });
  test('diagram provider uses overridden factory', () {
    container().read(diagramRenderServiceProvider);
    expect(factory().clients, hasLength(1));
  });
  test('add-code relay provider uses overridden factory', () {
    container().read(addCodeRelayProvider(Uri.https('example.invalid')));
    expect(factory().clients, hasLength(1));
  });
  test('automatic add relay provider uses overridden factory', () {
    container().read(trustedAddAutoRelayProvider(Uri.https('example.invalid')));
    expect(factory().clients, hasLength(1));
  });
  test('free-tier service provider uses overridden factory', () async {
    expect(await container().read(freeTierServiceProvider.future), isNotNull);
    expect(factory().clients, hasLength(1));
  });
  test('admission issuer captures overridden factory', () async {
    final issuer = container().read(freeTierAdmissionIssuerProvider);
    expect(await issuer(deviceId: 'device', nonce: 'nonce'), 'a' * 43);
    expect(factory().clients, hasLength(1));
    expect(
      factory().requests.single.headers['X-Free-Tier-Admission-Nonce'],
      'nonce',
    );
  });
  test('connection tester captures overridden factory', () async {
    final tester = container().read(selfHostedConnectionTesterProvider);
    await tester.testConnection(
      baseUrl: 'http://127.0.0.1:1',
      apiKey: null,
      endpointId: 'synthetic',
      endpointName: 'Synthetic',
    );
    expect(factory().clients, hasLength(1));
    expect(factory().requests, hasLength(1));
  });
}

void _nestedProviderTests(
  ProviderContainer Function() container,
  _RecordingFactory Function() factory,
) {
  test('free-tier OpenRouter provider uses overridden factory', () async {
    final c = container();
    final subscription = c.listen(freeTierOpenRouterServiceProvider, (_, _) {});
    addTearDown(subscription.close);
    final result = await c.read(freeTierOpenRouterServiceProvider.future);
    expect(result.service, isNotNull);
    expect(factory().clients, isNotEmpty);
    expect(
      factory().clients.last.options.baseUrl,
      ApiConstants.freeTierProxyBaseUrl,
    );
  });
  test('self-hosted saved endpoint provider uses overridden factory', () async {
    final c = container();
    final endpoint = await c
        .read(selfHostedEndpointRepositoryProvider)
        .addEndpoint(name: 'Synthetic', baseUrl: 'http://127.0.0.1:1');
    await c.read(selfHostedEndpointsProvider.future);
    expect(
      await c.read(selfHostedServiceProvider(endpoint.id).future),
      isNotNull,
    );
    expect(factory().clients, hasLength(1));
  });
  test('support repository provider uses overridden factory', () {
    container().read(developerContactRepositoryProvider);
    expect(factory().clients, hasLength(1));
  });
  test('cloud client provider uses overridden factory', () {
    container().read(cloudGrantClientProvider);
    expect(factory().clients, hasLength(1));
    expect(factory().clients.single.options.followRedirects, isFalse);
    expect(
      factory().clients.single.options.sendTimeout,
      const Duration(seconds: 15),
    );
  });
  test(
    'cloud runtime provider forwards overridden factory to lazy transport',
    () async {
      final c = container();
      c
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('synthetic'));
      final session = c.read(cloudGrantSessionProvider);
      await session.initialize();
      await session.refresh();
      expect(factory().clients, hasLength(1));
      expect(factory().clients.single.options.followRedirects, isFalse);
      expect(
        factory().clients.single.options.connectTimeout,
        const Duration(seconds: 10),
      );
    },
  );
  test('remote blob store provider uses overridden factory', () {
    container().read(remoteBlobStoreProvider);
    expect(factory().clients, hasLength(1));
  });
  test('attachment provider reaches overridden blob client', () {
    container().read(attachmentSyncServiceProvider);
    expect(factory().clients, hasLength(1));
  });
  test('sync engine forwards override to runtime-v2 fallback client', () {
    container().read(syncServiceProvider);
    expect(factory().clients, hasLength(2));
  });
  test('standalone attachment fallback accepts container factory', () {
    final c = container();
    AttachmentSyncService(
      db: c.read(databaseProvider),
      encryption: c.read(syncEncryptionProvider.notifier),
      auth: c.read(syncAuthProvider),
      supabase: Supabase.instance.client,
      ownershipGuard: c.read(syncIdentityGuardProvider),
      httpClientFactory: c.read(httpClientFactoryProvider),
    );
    expect(factory().clients, hasLength(1));
  });
  test('standalone runtime-v2 fallback accepts container factory', () {
    final c = container();
    RuntimeV2SyncService(
      db: c.read(databaseProvider),
      encryption: c.read(syncEncryptionProvider.notifier),
      supabase: Supabase.instance.client,
      ownershipGuard: c.read(syncIdentityGuardProvider),
      cursors: CursorManager(c.read(databaseProvider)),
      storedResetGeneration: () async => null,
      httpClientFactory: c.read(httpClientFactoryProvider),
    );
    expect(factory().clients, hasLength(1));
  });
}
