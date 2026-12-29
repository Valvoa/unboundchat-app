// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';

import '../../../helpers/catalog_key_rejection_fixtures.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';

class _Catalog extends Mock implements OpenRouterService {}

class _Overrides extends ModelCapabilityOverridesNotifier {
  @override
  ModelCapabilityOverrides build() => ModelCapabilityOverrides.none;
}

void main() {
  for (final code in ['auth_error', 'connection_refused', 'timeout']) {
    testWidgets('self-hosted $code survives a provider wrapper', (
      tester,
    ) async {
      AppConfig.debugApplePureByokOverride = false;
      addTearDown(() => AppConfig.debugApplePureByokOverride = null);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        retry: (count, error) => null,
        overrides: [
          isOnlineProvider.overrideWith((_) => true),
          zdrEnabledProvider.overrideWithValue(false),
          modelCapabilityOverridesProvider.overrideWith(_Overrides.new),
          asyncOpenRouterServiceProvider.overrideWith((_) async => null),
          asyncOpenAIServiceProvider.overrideWith((_) async => null),
          asyncGeminiServiceProvider.overrideWith((_) async => null),
          asyncCodexServiceProvider.overrideWith((_) async => null),
          enabledSelfHostedEndpointsProvider.overrideWithValue([
            SelfHostedEndpoint(
              id: 'synthetic',
              name: 'PRIVATE_ENDPOINT_CANARY',
              baseUrl: 'http://localhost:1234/v1',
              createdAt: DateTime(2026),
            ),
          ]),
          selfHostedServiceProvider('synthetic').overrideWith(
            (_) async => throw SelfHostedException(
              'PRIVATE_ENDPOINT_CANARY',
              code: code,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsNotifierProvider.notifier).fetchModels();
      expect(
        container.read(modelsNotifierProvider).failure,
        ModelCatalogFailure.providerErrors,
      );
      final terminal = logs.singleWhere(
        (line) => line.contains(
          'event=model.catalog_provider.${code == 'timeout' ? 'timed_out' : 'failed'}',
        ),
      );
      expect(terminal, contains('provider=self_hosted'));
      final expected = switch (code) {
        'auth_error' => 'provider_authentication_failed',
        'timeout' => 'provider_timeout',
        _ => 'provider_network_error',
      };
      expect(terminal, contains('reason=$expected'));
      expect(terminal, contains('errorCode=$expected'));
      // A local server has no provider access mode to report.
      expect(terminal, isNot(contains('accessMode=')));
      expect(logs.join(), isNot(contains('PRIVATE_ENDPOINT_CANARY')));
      container.dispose();
    });
  }

  for (final auth in [false, true]) {
    testWidgets(
      'configured catalog ${auth ? 'auth rejection' : 'connection refusal'} remains a diagnosed failure',
      (tester) async {
        AppConfig.debugApplePureByokOverride = false;
        addTearDown(() => AppConfig.debugApplePureByokOverride = null);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final catalog = _Catalog();
        when(() => catalog.isFreeTier).thenReturn(false);
        final request = RequestOptions(path: '/PRIVATE_CATALOG_CANARY');
        when(() => catalog.getModelsWithZdrInfo()).thenThrow(
          auth
              ? DioException(
                  requestOptions: request,
                  type: DioExceptionType.badResponse,
                  response: Response(
                    requestOptions: request,
                    statusCode: 401,
                    data: 'PRIVATE_CATALOG_CANARY',
                  ),
                )
              : const SocketException(
                  'PRIVATE_CATALOG_CANARY',
                  osError: OSError('private', 111),
                ),
        );
        final container = ProviderContainer(
          overrides: [
            isOnlineProvider.overrideWith((_) => true),
            zdrEnabledProvider.overrideWithValue(false),
            modelCapabilityOverridesProvider.overrideWith(_Overrides.new),
            asyncOpenRouterServiceProvider.overrideWith((_) async => catalog),
            asyncOpenAIServiceProvider.overrideWith((_) async => null),
            asyncGeminiServiceProvider.overrideWith((_) async => null),
            asyncCodexServiceProvider.overrideWith((_) async => null),
            enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
          ],
        );
        addTearDown(container.dispose);
        await container.read(modelsNotifierProvider.notifier).fetchModels();
        expect(
          container.read(modelsNotifierProvider).failure,
          ModelCatalogFailure.providerErrors,
        );
        final failure = logs.singleWhere(
          (line) => line.contains('event=model.catalog_provider.failed'),
        );
        expect(
          failure,
          contains(
            'reason=${auth ? 'http_auth_rejected' : 'connection_refused'}',
          ),
        );
        expect(
          failure,
          contains(
            'errorCode=${auth ? 'provider_authentication_failed' : 'provider_network_error'}',
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_CATALOG_CANARY')));
        container.dispose();
      },
    );
  }

  group('access mode and retry pause', () {
    setUp(() {
      AppConfig.debugApplePureByokOverride = false;
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    });
    tearDown(() {
      AppConfig.debugApplePureByokOverride = null;
      BackendBuildProfile.debugSelectedOverride = null;
    });

    ProviderContainer catalogContainer(
      CatalogTransport transport, {
      Set<ApiProvider> keys = const {},
      bool freeTier = false,
      List<Override> extra = const [],
    }) {
      final setup = keyRejectedOverrides(
        transport: transport,
        keys: keys,
        freeTier: freeTier,
      );
      addTearDown(setup.db.close);
      final replaced = {for (final override in extra) override.origin};
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          ...setup.overrides.where(
            (override) => !replaced.contains(override.origin),
          ),
          ...extra,
        ],
      );
      addTearDown(container.dispose);
      container.listen(modelsNotifierProvider, (_, _) {});
      return container;
    }

    Future<void> load(
      WidgetTester tester,
      ProviderContainer container, {
      bool forceRefresh = false,
    }) => settleCatalogLoad(
      tester,
      container
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: forceRefresh),
    );

    String providerEnd(List<String> logs, String provider) => logs.lastWhere(
      (line) =>
          line.contains('provider=$provider') &&
          (line.contains('event=model.catalog_provider.failed') ||
              line.contains('event=model.catalog_provider.timed_out')),
    );

    Iterable<String> phase(List<String> logs, String phase) => logs.where(
      (line) =>
          line.contains('event=model.catalog_load.observed') &&
          line.contains('phase=$phase'),
    );

    testWidgets('own-key 401 logs own_key and one retry pause, then its end', (
      tester,
    ) async {
      final logs = captureLogLines();
      final transport = CatalogTransport((_) => keyRejected401);
      final container = catalogContainer(
        transport,
        keys: {ApiProvider.openRouter},
      );

      await load(tester, container);
      final failure = providerEnd(logs, 'open_router');
      expect(failure, contains('event=model.catalog_provider.failed'));
      expect(failure, contains('accessMode=own_key'));
      expect(failure, contains('errorCode=provider_authentication_failed'));
      final paused = phase(logs, 'retry_paused').single;
      expect(paused, contains('reason=provider_key_rejected'));
      expect(paused, contains('providerCount=1'));

      // A manual retry that meets the same rejection keeps the one pause.
      await load(tester, container, forceRefresh: true);
      expect(phase(logs, 'retry_paused'), hasLength(1));
      expect(phase(logs, 'retry_resumed'), isEmpty);

      transport.reply = (_) => catalogWithOneModel;
      await load(tester, container, forceRefresh: true);
      expect(container.read(modelsNotifierProvider).models, isNotEmpty);
      expect(phase(logs, 'retry_resumed'), hasLength(1));
      expect(logs.join('\n'), isNot(contains(keySentinel)));
      container.dispose();
    });

    testWidgets('free-service 401 logs free and app verification, no pause', (
      tester,
    ) async {
      final logs = captureLogLines();
      final container = catalogContainer(
        CatalogTransport((_) => keyRejected401),
        freeTier: true,
      );

      await load(tester, container);
      final failure = providerEnd(logs, 'open_router');
      expect(failure, contains('accessMode=free'));
      expect(failure, contains('reason=app_verification_failed'));
      expect(phase(logs, 'retry_paused'), isEmpty);
      container.dispose();
    });

    testWidgets('a ChatGPT catalog failure logs subscription', (tester) async {
      final logs = captureLogLines();
      final transport = CatalogTransport((_) => keyRejected401);
      // A real ChatGPT service whose session is gone: its catalog read fails.
      final storage = MockSecureStorageService();
      when(() => storage.readCodexCredentials()).thenAnswer((_) async => null);
      when(
        () => storage.localDataIdentity,
      ).thenReturn(const LocalDataIdentity.guest());
      final codex = CodexService(
        auth: CodexAuthService(
          storage: storage,
          httpClientFactory: transport.factory,
        ),
        httpClientFactory: transport.factory,
      );
      final container = catalogContainer(
        transport,
        extra: [asyncCodexServiceProvider.overrideWith((_) async => codex)],
      );

      await load(tester, container);
      expect(
        providerEnd(logs, 'chat_gpt'),
        contains('accessMode=subscription'),
      );
      expect(phase(logs, 'retry_paused'), isEmpty);
      container.dispose();
    });

    testWidgets('an own-key timeout logs own_key on the timed_out event', (
      tester,
    ) async {
      final logs = captureLogLines();
      final openAi = MockOpenAIService();
      when(
        () => openAi.getModels(),
      ).thenThrow(OpenAIException('Connection timeout', code: 'timeout'));
      final container = catalogContainer(
        CatalogTransport((_) => keyRejected401),
        extra: [asyncOpenAIServiceProvider.overrideWith((_) async => openAi)],
      );

      await load(tester, container);
      final timedOut = providerEnd(logs, 'open_ai');
      expect(timedOut, contains('event=model.catalog_provider.timed_out'));
      expect(timedOut, contains('accessMode=own_key'));
      expect(phase(logs, 'retry_paused'), isEmpty);
      container.dispose();
    });

    testWidgets('a failed OpenRouter service lookup logs accessMode=unknown', (
      tester,
    ) async {
      final logs = captureLogLines();
      final container = catalogContainer(
        CatalogTransport((_) => keyRejected401),
        extra: [
          asyncOpenRouterServiceProvider.overrideWith(
            (_) async => throw StateError('synthetic storage failure'),
          ),
        ],
      );

      await load(tester, container);
      expect(providerEnd(logs, 'open_router'), contains('accessMode=unknown'));
      expect(phase(logs, 'retry_paused'), isEmpty);
      container.dispose();
    });
  });
}
