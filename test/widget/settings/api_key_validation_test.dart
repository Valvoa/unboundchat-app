// SPDX-License-Identifier: MIT
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/api_keys_section.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import '../../helpers/test_provider_overrides.dart';
import 'api_key_route_fixtures.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/repositories/api_key_repository_impl.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_secure_storage_service.dart';

class _KeyEndpoint implements HttpClientAdapter {
  _KeyEndpoint(this.status, {this.failure});
  final int status;
  final Object? failure;
  RequestOptions? request;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    if (failure != null) throw failure!;
    // The public catalog ignores bogus credentials, as in E17.
    final responseStatus =
        options.uri.host == 'openrouter.ai' && options.path.endsWith('/models')
        ? 200
        : status;
    return ResponseBody.fromString(
      '{"data":{}}',
      responseStatus,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  for (final settings in [true, false]) {
    testWidgets(
      '${settings ? 'Settings' : 'model screen'} refreshes after deletion',
      (tester) async {
        await initTestPreferences();
        final fixture = createTestOverrides(models: const [], hasApiKey: false);
        addTearDown(fixture.db.close);
        final keys = RouteKeyFixture()..saved = 'synthetic-route-key';
        var catalogReads = 0;
        var statusReads = 0;
        var configuredReads = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides.where(
                (override) =>
                    override.origin != modelsNotifierProvider &&
                    override.origin != secureStorageProvider &&
                    override.origin != hasApiKeyProvider &&
                    override.origin != configuredApiKeysProvider,
              ),
              modelsNotifierProvider.overrideWith(ModelsNotifier.new),
              apiKeyRepositoryProvider.overrideWithValue(keys.repository),
              secureStorageProvider.overrideWithValue(keys.storage),
              hasApiKeyProvider.overrideWith((ref, provider) async {
                statusReads++;
                return keys.repository.hasApiKey(provider);
              }),
              configuredApiKeysProvider.overrideWith((ref) async {
                configuredReads++;
                return keys.repository.getConfiguredKeys();
              }),
              freeTierOpenRouterServiceProvider.overrideWith((_) async {
                catalogReads++;
                return (
                  service: null,
                  availability: FreeTierAvailability.unknown,
                );
              }),
              asyncOpenRouterServiceProvider.overrideWith(
                (ref) async => (await ref.watch(
                  freeTierOpenRouterServiceProvider.future,
                )).service,
              ),
              asyncOpenAIServiceProvider.overrideWith((_) async => null),
              asyncGeminiServiceProvider.overrideWith((_) async => null),
              asyncCodexServiceProvider.overrideWith((_) async => null),
            ],
            child: settings
                ? const Scaffold(
                    body: SingleChildScrollView(child: ApiKeysSection()),
                  )
                : const ModelSelectionScreen(),
          ),
        );
        await tester.pumpAndSettle();
        final context = tester.element(
          find.byType(settings ? ApiKeysSection : ModelSelectionScreen),
        );
        final container = ProviderScope.containerOf(context);
        final subscription = container.listen(
          configuredApiKeysProvider,
          (_, _) {},
        );
        addTearDown(subscription.close);
        await tester.pumpAndSettle();
        await container.read(modelsNotifierProvider.notifier).fetchModels();
        await tester.pumpAndSettle();
        final oldStatusReads = statusReads;
        final oldConfiguredReads = configuredReads;
        final oldCatalogReads = catalogReads;
        final entry = find.text(
          settings ? 'OpenRouter' : AppLocalizationsEn().setUpApiKey,
        );
        await tester.ensureVisible(entry);
        await tester.tap(entry);
        await tester.pumpAndSettle();
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        await deleteRouteKey(tester);
        expect(keys.saved, isNull);
        expect(
          catalogReads,
          greaterThan(oldCatalogReads),
          reason: 'Deletion must refresh the model catalog',
        );
        if (settings) {
          expect(statusReads, greaterThan(oldStatusReads));
          expect(configuredReads, greaterThan(oldConfiguredReads));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }

  for (final provider in ApiProvider.values) {
    for (final scenario in [
      'offline',
      'socket',
      'dns',
      'socket_timeout',
      'timeout',
      'server',
    ]) {
      testWidgets('$provider $scenario validation saves only on timeout', (
        tester,
      ) async {
        final storage = MockSecureStorageService();
        when(() => storage.getApiKey(provider)).thenAnswer((_) async => null);
        when(() => storage.hasApiKey(provider)).thenAnswer((_) async => false);
        when(
          () => storage.saveApiKey(provider, any()),
        ).thenAnswer((_) async {});
        when(() => storage.write(any(), any())).thenAnswer((_) async {});
        final adapter = _KeyEndpoint(
          scenario == 'server' ? 503 : 200,
          failure: switch (scenario) {
            'socket' => const SocketException('Network is unreachable'),
            'dns' => DioException.connectionError(
              requestOptions: RequestOptions(path: '/key'),
              reason: 'Failed host lookup',
              error: const SocketException('Failed host lookup'),
            ),
            'socket_timeout' => DioException(
              requestOptions: RequestOptions(path: '/key'),
              type: DioExceptionType.connectionTimeout,
              error: const SocketException('Network is unreachable'),
            ),
            'timeout' => DioException(
              requestOptions: RequestOptions(path: '/key'),
              type: DioExceptionType.receiveTimeout,
            ),
            _ => null,
          },
        );
        final repository = ApiKeyRepositoryImpl(
          storage: storage,
          dio: Dio()..httpClientAdapter = adapter,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              apiKeyRepositoryProvider.overrideWithValue(repository),
              secureStorageProvider.overrideWithValue(storage),
              isSyncReadyProvider.overrideWithValue(false),
              networkStatusProvider.overrideWithValue(
                scenario == 'offline'
                    ? NetworkStatus.offline
                    : NetworkStatus.online,
              ),
            ],
            child: ApiKeySetupScreen(provider: provider),
          ),
        );
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'dummy-test-key');
        await tester.tap(find.text('Save & Validate'));
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        if (scenario == 'timeout') {
          verify(
            () => storage.saveApiKey(provider, 'dummy-test-key'),
          ).called(1);
          expect(find.text('Key saved. Not yet verified.'), findsWidgets);
        } else {
          verifyNever(() => storage.saveApiKey(provider, 'dummy-test-key'));
          verifyNever(() => storage.write(any(), any()));
          expect(find.text('Key saved. Not yet verified.'), findsNothing);
          expect(
            find.text(
              scenario == 'server'
                  ? "Couldn't verify the API key. Check the key and the connection, then try again."
                  : 'No internet connection',
            ),
            findsWidgets,
          );
        }
        if (scenario == 'offline') expect(adapter.request, isNull);
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    }
  }
  for (final status in [200, 401, 403, 503]) {
    test(
      'Save & Validate uses the authenticated key endpoint ($status)',
      () async {
        final storage = MockSecureStorageService();
        when(
          () => storage.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => null);
        final adapter = _KeyEndpoint(status);
        final dio = Dio()..httpClientAdapter = adapter;
        final repository = ApiKeyRepositoryImpl(storage: storage, dio: dio);
        final result = await repository.validateApiKey(
          ApiProvider.openRouter,
          'dummy-test-key',
        );
        if (status == 403) {
          expect(result, isA<ApiKeyCheckRefused>());
        } else if (status == 401) {
          expect(result, isA<ApiKeyInvalid>());
          expect(result, isNot(isA<ApiKeyCheckRefused>()));
        } else if (status == 503) {
          expect(result, isA<ApiKeyValidationError>());
        } else {
          expect(result, isA<ApiKeyValid>());
        }
        expect(
          adapter.request!.uri.toString(),
          'https://openrouter.ai/api/v1/key',
        );
        expect(
          adapter.request!.headers['Authorization'],
          'Bearer dummy-test-key',
        );
        verifyNever(
          () => storage.saveApiKey(ApiProvider.openRouter, 'dummy-test-key'),
        );
      },
    );
  }
  for (final status in [401, 403]) {
    testWidgets(
      'rejected OpenRouter key stays on setup without being saved ($status)',
      (tester) async {
        final storage = MockSecureStorageService();
        when(
          () => storage.getApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => null);
        when(
          () => storage.hasApiKey(ApiProvider.openRouter),
        ).thenAnswer((_) async => false);
        when(
          () => storage.saveApiKey(ApiProvider.openRouter, 'dummy-test-key'),
        ).thenAnswer((_) async {});
        when(() => storage.write(any(), any())).thenAnswer((_) async {});
        final adapter = _KeyEndpoint(status);
        final repository = ApiKeyRepositoryImpl(
          storage: storage,
          dio: Dio()..httpClientAdapter = adapter,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              apiKeyRepositoryProvider.overrideWithValue(repository),
              secureStorageProvider.overrideWithValue(storage),
              isSyncReadyProvider.overrideWithValue(false),
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
            ],
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const ApiKeySetupScreen(
                      provider: ApiProvider.openRouter,
                    ),
                  ),
                ),
                child: const Text('Keys'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Keys'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.enterText(find.byType(TextField), 'dummy-test-key');
        await tester.tap(find.text('Save & Validate'));
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        final rejected = find.text('This key was rejected by OpenRouter.');
        if (status == 403) {
          expect(
            find.text(AppLocalizationsEn().apiKeyCheckRefused('OpenRouter')),
            findsWidgets,
          );
          expect(rejected, findsNothing);
        } else {
          expect(rejected, findsWidgets);
        }
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        verifyNever(
          () => storage.saveApiKey(ApiProvider.openRouter, 'dummy-test-key'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }
}
