// SPDX-License-Identifier: MIT
import '../../../helpers/free_tier_test_defaults.dart';
import 'dart:async';
import 'package:unboundchat/core/local_data/local_data_identity.dart';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/test_provider_overrides.dart'
    show SettlementTimerProbe;
import '../../../helpers/mock_secure_storage_service.dart';

final _onlineProvider = StateProvider<bool>((_) => false);

class _StatusService extends Mock implements FreeTierService {}

class _CatalogService extends Mock implements OpenRouterService {}

class _GeminiCatalogService extends Mock implements GeminiService {}

class _Overrides extends ModelCapabilityOverridesNotifier {
  @override
  ModelCapabilityOverrides build() => ModelCapabilityOverrides.none;
}

DioException _admissionFailure({required bool refused}) {
  final request = RequestOptions(path: '/admission');
  if (!refused) {
    return DioException.connectionError(
      requestOptions: request,
      reason: 'synthetic network failure',
    );
  }
  return DioException.badResponse(
    statusCode: 429,
    requestOptions: request,
    response: Response<void>(requestOptions: request, statusCode: 429),
  );
}

void main() {
  setUp(() => AppConfig.debugApplePureByokOverride = false);
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final outcome in [
    'removed',
    'survived',
    'failed',
    'timed_out',
    'provider_timeout',
    'new_selection',
    'account_changed',
  ]) {
    testWidgets('refused catalog recovery: $outcome', (tester) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final pending = Completer<List<OpenRouterModel>>();
        final service = _CatalogService();
        when(() => service.isFreeTier).thenReturn(true);
        var catalogReads = 0;
        when(() => service.getModelsWithZdrInfo()).thenAnswer((_) {
          if (++catalogReads > 1) return pending.future;
          return Future.value([
            for (final id in ['vendor/retired', 'vendor/new'])
              OpenRouterModel.fromJson({
                'id': id,
                'name': id,
                'top_provider': {'context_length': 8192},
              }),
          ]);
        });
        final container = ProviderContainer(
          overrides: [
            ...noSavedFreeTierAgentOverrides(),
            isOnlineProvider.overrideWithValue(false),
            zdrEnabledProvider.overrideWithValue(false),
            enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
            modelCapabilityOverridesProvider.overrideWith(_Overrides.new),
            asyncOpenRouterServiceProvider.overrideWith((_) async => service),
            asyncOpenAIServiceProvider.overrideWith((_) async => null),
            asyncGeminiServiceProvider.overrideWith((_) async => null),
            asyncCodexServiceProvider.overrideWith((_) async => null),
          ],
        );
        addTearDown(container.dispose);
        final initial = container
            .read(modelsNotifierProvider.notifier)
            .fetchModels();
        await clock.flushMicrotasks();
        await initial;
        container.read(selectedModelKeyProvider.notifier).state =
            'openRouter:vendor/retired';
        final notifier = container.read(modelsNotifierProvider.notifier);
        final first = notifier.refreshRefusedModel(service, 'vendor/retired');
        final joined = notifier.refreshRefusedModel(service, 'vendor/retired');
        expect(identical(first, joined), true);
        await clock.flushMicrotasks();
        verify(() => service.getModelsWithZdrInfo()).called(2);
        if (outcome == 'new_selection') {
          container.read(selectedModelKeyProvider.notifier).state =
              'openRouter:vendor/new';
        }
        if (outcome == 'account_changed') {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('new-account'));
          container.read(modelsNotifierProvider);
        }
        if (outcome == 'timed_out') {
          await clock.elapse(const Duration(seconds: 20));
        } else if (outcome == 'provider_timeout') {
          pending.completeError(
            OpenRouterException('catalog timeout', code: ApiErrorCode.timeout),
          );
        } else if (outcome == 'failed') {
          pending.completeError(
            OpenRouterException(
              'catalog unavailable',
              code: ApiErrorCode.serviceUnavailable,
              statusCode: 503,
            ),
          );
        } else {
          pending.complete([
            OpenRouterModel.fromJson({
              'id': outcome == 'survived' ? 'vendor/retired' : 'vendor/new',
              'name': 'Model',
              'top_provider': {'context_length': 8192},
            }),
          ]);
        }
        await first;
        final state = container.read(modelsNotifierProvider);
        if (outcome == 'removed') {
          expect(container.read(selectedModelProvider), isNull);
          expect(state.models.map((m) => m.id), ['vendor/new']);
          expect(lines.join('\n'), contains('survived=false'));
        } else if (outcome == 'new_selection') {
          expect(
            container.read(selectedModelKeyProvider),
            'openRouter:vendor/new',
          );
          expect(container.read(selectedModelProvider)?.id, 'vendor/new');
        } else if (outcome == 'account_changed') {
          expect(container.read(selectedModelKeyProvider), isNull);
          expect(state.models, isEmpty);
        } else if (outcome == 'survived') {
          expect(container.read(selectedModelProvider)?.id, 'vendor/retired');
          expect(lines.join('\n'), contains('survived=true'));
        } else {
          expect(state.failure, ModelCatalogFailure.freeTierUnknown);
          expect(container.read(selectedModelProvider)?.id, 'vendor/retired');
        }
        final event = switch (outcome) {
          'failed' => 'failed',
          'timed_out' || 'provider_timeout' => 'timed_out',
          'new_selection' || 'account_changed' => 'cancelled',
          _ => 'ok',
        };
        expect(
          lines.where(
            (line) => line.contains('event=model.refusal_refresh.started'),
          ),
          hasLength(1),
        );
        final terminal = lines.where(
          (line) => line.contains('event=model.refusal_refresh.$event'),
        );
        expect(terminal, hasLength(1));
        expect(terminal.single, contains('elapsedMs='));
        expect(terminal.single, contains('model=vendor/retired'));
        if (outcome == 'timed_out') {
          pending.complete([]);
          await clock.flushMicrotasks();
          expect(container.read(selectedModelProvider)?.id, 'vendor/retired');
        }
        container.dispose();
      });
    });
  }

  ProviderContainer containerFor(
    _StatusService status, {
    Duration keyLookupDelay = Duration.zero,
    ApiProviderType? failingProvider,
    bool Function()? hasOwnKey,
    OpenRouterService? catalogOverride,
    GeminiService? otherCatalog,
    bool reactiveConnectivity = false,
    FreeTierAdmissionIssuer? admissionIssuer,
    FreeTierAdmissionPolicy admissionPolicy = const FreeTierAdmissionPolicy(),
  }) {
    final catalog = catalogOverride ?? _CatalogService();
    if (catalogOverride == null) {
      when(() => catalog.getModelsWithZdrInfo()).thenAnswer(
        (_) async => [
          OpenRouterModel.fromJson({
            'id': 'synthetic/free-model',
            'name': 'Free model',
            'context_length': 8192,
            'pricing': {'prompt': '0', 'completion': '0'},
          }),
        ],
      );
    }
    return ProviderContainer(
      overrides: [
        ...noSavedFreeTierAgentOverrides(),
        isOnlineProvider.overrideWith(
          (ref) => reactiveConnectivity ? ref.watch(_onlineProvider) : true,
        ),
        zdrEnabledProvider.overrideWithValue(false),
        modelCapabilityOverridesProvider.overrideWith(_Overrides.new),
        freeTierServiceProvider.overrideWith((_) async => status),
        freeTierDeviceIdProvider.overrideWith((_) async => 'synthetic-device'),
        if (admissionIssuer == null)
          freeTierAdmissionProvider.overrideWith(
            (_) async => 'synthetic-admission',
          )
        else ...[
          freeTierAdmissionIssuerProvider.overrideWithValue(admissionIssuer),
          freeTierAdmissionPolicyProvider.overrideWithValue(admissionPolicy),
        ],
        asyncOpenRouterServiceProvider.overrideWith((ref) async {
          if (hasOwnKey?.call() == true) return catalog;
          if (keyLookupDelay > Duration.zero) {
            await Future<void>.delayed(keyLookupDelay);
          }
          final result = await ref.watch(
            freeTierOpenRouterServiceProvider.future,
          );
          return result.service == null ? null : catalog;
        }),
        asyncOpenAIServiceProvider.overrideWith((_) async {
          if (failingProvider == ApiProviderType.openAi) {
            throw StateError('synthetic provider failure');
          }
          return null;
        }),
        asyncGeminiServiceProvider.overrideWith((_) async {
          if (failingProvider == ApiProviderType.google) {
            throw StateError('synthetic provider failure');
          }
          return otherCatalog;
        }),
        asyncCodexServiceProvider.overrideWith((_) async {
          if (failingProvider == ApiProviderType.chatGpt) {
            throw StateError('synthetic provider failure');
          }
          return null;
        }),
        enabledSelfHostedEndpointsProvider.overrideWithValue([
          if (failingProvider == ApiProviderType.selfHosted)
            SelfHostedEndpoint(
              id: 'synthetic-endpoint',
              name: 'Synthetic endpoint',
              baseUrl: 'http://localhost:1234/v1',
              createdAt: DateTime(2026),
            ),
        ]),
        if (failingProvider == ApiProviderType.selfHosted)
          selfHostedServiceProvider('synthetic-endpoint').overrideWith(
            (_) async => throw StateError('synthetic provider failure'),
          ),
      ],
    );
  }

  for (final recovery in ['reconnect', 'backoff']) {
    testWidgets('offline catalog keeps saved key and recovers on $recovery', (
      tester,
    ) async {
      final catalog = _CatalogService();
      when(() => catalog.isFreeTier).thenReturn(false);
      var available = false;
      var calls = 0;
      when(() => catalog.getModelsWithZdrInfo()).thenAnswer((_) async {
        calls++;
        if (!available) throw StateError('synthetic offline');
        return [
          OpenRouterModel.fromJson({
            'id': 'synthetic/saved',
            'name': 'Saved model',
            'pricing': {'prompt': '0', 'completion': '0'},
          }),
        ];
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          ...noSavedFreeTierAgentOverrides(),
          isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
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
      container.read(_onlineProvider.notifier).state = recovery == 'backoff';
      container.read(selectedModelKeyProvider.notifier).state =
          'openRouter:synthetic/saved';
      container.listen(selectedModelProvider, (_, _) {});
      final notifier = container.read(modelsNotifierProvider.notifier);
      final load = notifier.fetchModels(isAppStart: true);
      await tester.pump();
      await load;
      expect(container.read(modelsNotifierProvider).isLoading, isFalse);
      expect(container.read(selectedModelProvider), isNull);
      expect(
        container.read(selectedModelKeyProvider),
        'openRouter:synthetic/saved',
      );
      final failedLogs = logs.join('\n');
      available = true;
      if (recovery == 'reconnect') {
        await tester.pump(const Duration(minutes: 10));
        expect(calls, 1);
        container.read(_onlineProvider.notifier).state = true;
        expect(container.read(isOnlineProvider), isTrue);
        await tester.pump();
      } else {
        await tester.pump(const Duration(seconds: 5));
      }
      await tester.pump();
      expect(container.read(selectedModelProvider)?.id, 'synthetic/saved');
      expect(calls, 2);
      expect(failedLogs, contains('phase=catalog_failed'));
      container.dispose();
    });
  }

  testWidgets('reconnect recovers the catalog after its last screen closes', (
    tester,
  ) async {
    final catalog = _CatalogService();
    when(() => catalog.isFreeTier).thenReturn(false);
    var available = false;
    var calls = 0;
    when(() => catalog.getModelsWithZdrInfo()).thenAnswer((_) async {
      calls++;
      if (!available) throw StateError('synthetic offline');
      return [
        OpenRouterModel.fromJson({
          'id': 'synthetic/closed-screen',
          'name': 'Saved model',
          'pricing': {'prompt': '0', 'completion': '0'},
        }),
      ];
    });
    final container = containerFor(
      _StatusService(),
      hasOwnKey: () => true,
      catalogOverride: catalog,
      reactiveConnectivity: true,
    );
    addTearDown(container.dispose);
    final screen = container.listen(modelsNotifierProvider, (_, _) {});
    container.read(selectedModelKeyProvider.notifier).state =
        'openRouter:synthetic/closed-screen';
    final load = container.read(modelsNotifierProvider.notifier).fetchModels();
    await tester.pump();
    await load;
    screen.close();
    available = true;
    container.read(_onlineProvider.notifier).state = true;
    expect(container.read(isOnlineProvider), isTrue);
    await tester.pump();
    await tester.pump();
    expect(calls, 2);
    expect(
      container.read(selectedModelProvider)?.id,
      'synthetic/closed-screen',
    );
    container.dispose();
  });

  testWidgets('a failed catalog reports failure instead of loading', (
    tester,
  ) async {
    final catalog = _CatalogService();
    when(() => catalog.isFreeTier).thenReturn(false);
    when(
      () => catalog.getModelsWithZdrInfo(),
    ).thenThrow(StateError('synthetic catalog failure'));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = containerFor(
      _StatusService(),
      hasOwnKey: () => true,
      catalogOverride: catalog,
    );
    addTearDown(container.dispose);
    container.read(selectedModelKeyProvider.notifier).state =
        'openRouter:synthetic/saved';
    container.listen(selectedModelProvider, (_, _) {});
    final load = container.read(modelsNotifierProvider.notifier).fetchModels();
    expect(container.read(modelsNotifierProvider).isLoading, isTrue);
    await tester.pump();
    await load;
    expect(container.read(modelsNotifierProvider).isLoading, isFalse);
    expect(
      container.read(modelsNotifierProvider).failure,
      ModelCatalogFailure.providerErrors,
    );
    expect(container.read(selectedModelProvider), isNull);
    expect(logs.join('\n'), contains('phase=catalog_failed'));
    container.dispose();
  });

  testWidgets('free-tier status retries immediately on reconnect', (
    tester,
  ) async {
    final status = _StatusService();
    var calls = 0;
    when(() => status.getStatus()).thenAnswer((_) async {
      if (++calls == 1) throw StateError('synthetic offline');
      return FreeTierStatus.zero();
    });
    final container = ProviderContainer(
      overrides: [
        ...noSavedFreeTierAgentOverrides(),
        isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
        freeTierServiceProvider.overrideWith((_) async => status),
      ],
    );
    addTearDown(container.dispose);
    container.listen(freeTierStatusProvider, (_, _) {});
    await tester.pump();
    expect(
      container.read(freeTierStatusProvider).value?.availability,
      FreeTierAvailability.unknown,
    );
    await tester.pump(const Duration(seconds: 5));
    expect(calls, 1);
    container.read(_onlineProvider.notifier).state = true;
    expect(container.read(isOnlineProvider), isTrue);
    expect(container.read(freeTierStatusProvider).isLoading, isTrue);
    final recovered = container.read(freeTierStatusProvider.future);
    await tester.pump();
    expect((await recovered).availability, FreeTierAvailability.available);
    expect(calls, 2);
    container.dispose();
  });

  testWidgets(
    'a partial catalog recovers the saved free model after status failure',
    (tester) async {
      final status = _StatusService();
      final gemini = _GeminiCatalogService();
      var calls = 0;
      when(() => status.getStatus()).thenAnswer((_) async {
        if (++calls == 1) throw StateError('synthetic status failure');
        return FreeTierStatus.zero();
      });
      when(() => gemini.getModels()).thenAnswer(
        (_) async => const [
          GeminiModel(id: 'synthetic/other', name: 'Other provider model'),
        ],
      );
      final container = containerFor(status, otherCatalog: gemini);
      addTearDown(container.dispose);
      container.listen(freeTierOpenRouterServiceProvider, (_, _) {});
      container.read(selectedModelKeyProvider.notifier).state =
          'openRouter:synthetic/free-model';
      container.listen(selectedModelProvider, (_, _) {});
      final load = container
          .read(modelsNotifierProvider.notifier)
          .fetchModels();
      await tester.pump();
      await load;
      expect(container.read(modelsNotifierProvider).models, hasLength(1));
      expect(container.read(selectedModelProvider), isNull);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(container.read(selectedModelProvider)?.id, 'synthetic/free-model');
      expect(calls, 2);
      container.dispose();
    },
  );

  for (final outage in ['error', 'empty']) {
    testWidgets(
      'a partial catalog retries the missing saved model provider: $outage',
      (tester) async {
        final catalog = _CatalogService();
        when(() => catalog.isFreeTier).thenReturn(false);
        final gemini = _GeminiCatalogService();
        var available = false;
        when(() => catalog.getModelsWithZdrInfo()).thenAnswer((_) async {
          if (!available) {
            if (outage == 'empty') return [];
            throw StateError('synthetic offline');
          }
          return [
            OpenRouterModel.fromJson({
              'id': 'synthetic/saved',
              'name': 'Saved model',
              'pricing': {'prompt': '0', 'completion': '0'},
            }),
          ];
        });
        when(() => gemini.getModels()).thenAnswer(
          (_) async => const [
            GeminiModel(id: 'synthetic/other', name: 'Other provider model'),
          ],
        );
        final container = containerFor(
          _StatusService(),
          hasOwnKey: () => true,
          catalogOverride: catalog,
          otherCatalog: gemini,
        );
        addTearDown(container.dispose);
        container.read(selectedModelKeyProvider.notifier).state =
            'openRouter:synthetic/saved';
        container.listen(selectedModelProvider, (_, _) {});
        final load = container
            .read(modelsNotifierProvider.notifier)
            .fetchModels();
        await tester.pump();
        await load;
        expect(container.read(modelsNotifierProvider).models, hasLength(1));
        expect(container.read(selectedModelProvider), isNull);
        available = true;
        await tester.pump(const Duration(seconds: 5));
        await tester.pump();
        expect(container.read(selectedModelProvider)?.id, 'synthetic/saved');
        expect(container.read(modelsNotifierProvider).models, hasLength(2));
        container.dispose();
      },
    );
  }

  testWidgets(
    'an empty server catalog retries with capped backoff instead of key setup',
    (tester) async {
      final catalog = _CatalogService();
      var calls = 0;
      when(() => catalog.getModelsWithZdrInfo()).thenAnswer((_) async {
        if (++calls < 6) return [];
        return [
          OpenRouterModel.fromJson({
            'id': 'synthetic/empty-recovered',
            'name': 'Recovered catalog',
            'pricing': {'prompt': '0', 'completion': '0'},
          }),
        ];
      });
      final container = containerFor(
        _StatusService(),
        hasOwnKey: () => true,
        catalogOverride: catalog,
      );
      addTearDown(container.dispose);
      final load = container
          .read(modelsNotifierProvider.notifier)
          .fetchModels();
      await tester.pump();
      await load;
      expect(
        container.read(modelsNotifierProvider).failure,
        ModelCatalogFailure.providerErrors,
      );
      for (final seconds in [5, 15, 60, 300, 300]) {
        final before = calls;
        await tester.pump(
          Duration(seconds: seconds) - const Duration(milliseconds: 1),
        );
        expect(calls, before);
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(calls, before + 1);
      }
      expect(
        container.read(modelsNotifierProvider).models.single.id,
        'synthetic/empty-recovered',
      );
      expect(calls, 6);
      container.dispose();
    },
  );

  testWidgets('startup and manual refresh share one pending catalog load', (
    tester,
  ) async {
    final catalog = _CatalogService();
    final pending = Completer<List<OpenRouterModel>>();
    when(
      () => catalog.getModelsWithZdrInfo(),
    ).thenAnswer((_) => pending.future);
    final container = containerFor(
      _StatusService(),
      hasOwnKey: () => true,
      catalogOverride: catalog,
    );
    addTearDown(container.dispose);
    final notifier = container.read(modelsNotifierProvider.notifier);
    final startup = notifier.fetchModels(isAppStart: true);
    await tester.pump();
    final manual = notifier.fetchModels(forceRefresh: true);
    await tester.pump();
    verify(() => catalog.getModelsWithZdrInfo()).called(1);
    pending.complete([
      OpenRouterModel.fromJson({
        'id': 'synthetic/shared',
        'name': 'Shared model',
        'pricing': {'prompt': '0', 'completion': '0'},
      }),
    ]);
    await tester.pump();
    await Future.wait([startup, manual]);
    expect(
      container.read(modelsNotifierProvider).models.single.id,
      'synthetic/shared',
    );
    container.dispose();
  });

  testWidgets('admission-null status stays unknown without a status retry', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      var admissionReads = 0;
      final container = ProviderContainer(
        overrides: [
          ...noSavedFreeTierAgentOverrides(),
          // Platform offline re-probing has its own timers; this assertion
          // covers only admission/status retry ownership.
          connectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.online),
          ),
          isOnlineProvider.overrideWithValue(true),
          freeTierAdmissionProvider.overrideWith((_) async {
            admissionReads++;
            return null;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.listen(freeTierStatusProvider, (_, _) {});
      await clock.flushMicrotasks();
      expect(
        container.read(freeTierStatusProvider).value?.availability,
        FreeTierAvailability.unknown,
      );
      expect(clock.pendingTimers, isEmpty);
      await clock.elapse(const Duration(minutes: 10));
      await clock.flushMicrotasks();
      expect(admissionReads, 1);
    });
  });

  testWidgets('other provider failure takes priority over free-tier unknown', (
    tester,
  ) async {
    final status = _StatusService();
    when(
      () => status.getStatus(),
    ).thenAnswer((_) async => FreeTierStatus.unknown());
    final container = containerFor(
      status,
      failingProvider: ApiProviderType.openAi,
    );
    addTearDown(container.dispose);
    await container.read(modelsNotifierProvider.notifier).fetchModels();
    final state = container.read(modelsNotifierProvider);
    expect(state.failure, ModelCatalogFailure.providerErrors);
    expect(state.error, contains('OpenAI:'));
    expect(state.models, isEmpty);
    container.dispose();
  });

  for (final provider in [
    ApiProviderType.google,
    ApiProviderType.chatGpt,
    ApiProviderType.selfHosted,
  ]) {
    testWidgets('${provider.name} failure takes priority over free unknown', (
      tester,
    ) async {
      final status = _StatusService();
      when(
        () => status.getStatus(),
      ).thenAnswer((_) async => FreeTierStatus.unknown());
      final container = containerFor(status, failingProvider: provider);
      addTearDown(container.dispose);
      await container.read(modelsNotifierProvider.notifier).fetchModels();
      expect(
        container.read(modelsNotifierProvider).failure,
        ModelCatalogFailure.providerErrors,
      );
      container.dispose();
    });
  }

  testWidgets('available status with null admission stays unknown, no retry', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      final container = ProviderContainer(
        overrides: [
          ...noSavedFreeTierAgentOverrides(),
          freeTierStatusProvider.overrideWith(
            (_) async => FreeTierStatus.zero(),
          ),
          freeTierDeviceIdProvider.overrideWith(
            (_) async => 'synthetic-device',
          ),
          freeTierAdmissionProvider.overrideWith((_) async => null),
        ],
      );
      addTearDown(container.dispose);
      container.listen(freeTierOpenRouterServiceProvider, (_, _) {});
      await clock.flushMicrotasks();
      final result = container.read(freeTierOpenRouterServiceProvider).value;
      expect(result?.availability, FreeTierAvailability.unknown);
      expect(result?.service, isNull);
      expect(clock.pendingTimers, isEmpty);
      container.dispose();
    });
  });

  for (final statusValue in [
    FreeTierStatus.exhausted(),
    FreeTierStatus.unavailable(),
  ]) {
    testWidgets('${statusValue.availability} ends in key setup', (
      tester,
    ) async {
      final status = _StatusService();
      when(() => status.getStatus()).thenAnswer((_) async => statusValue);
      final container = containerFor(status);
      addTearDown(container.dispose);
      await container.read(modelsNotifierProvider.notifier).fetchModels();
      final state = container.read(modelsNotifierProvider);
      expect(state.models, isEmpty);
      expect(state.failure, ModelCatalogFailure.missingApiKey);
      // Dispose Riverpod's new catalog subscription before timer invariants.
      container.dispose();
    });
  }

  testWidgets('first refresh after key removal clears a dormant status', (
    tester,
  ) async {
    final status = _StatusService();
    var calls = 0;
    var hasKey = true;
    when(() => status.getStatus()).thenAnswer(
      (_) async =>
          ++calls == 1 ? FreeTierStatus.unknown() : FreeTierStatus.zero(),
    );
    final container = containerFor(status, hasOwnKey: () => hasKey);
    addTearDown(container.dispose);
    await container.read(freeTierStatusProvider.future);
    final notifier = container.read(modelsNotifierProvider.notifier);
    await notifier.fetchModels();
    expect(container.exists(freeTierOpenRouterServiceProvider), isFalse);
    hasKey = false;
    await notifier.fetchModels(forceRefresh: true);
    expect(calls, 2);
    expect(container.read(modelsNotifierProvider).models, hasLength(1));
    expect(container.read(modelsNotifierProvider).failure, isNull);
    container.dispose();
  });

  for (final stage in ['status', 'identity', 'admission']) {
    testWidgets('catalog $stage timeout is logged once', (tester) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final container = ProviderContainer(
          overrides: [
            ...noSavedFreeTierAgentOverrides(),
            freeTierStatusProvider.overrideWith(
              (_) => stage == 'status'
                  ? Completer<FreeTierStatus>().future
                  : Future.value(FreeTierStatus.zero()),
            ),
            freeTierDeviceIdProvider.overrideWith(
              (_) => stage == 'identity'
                  ? Completer<String>().future
                  : Future.value('synthetic-device'),
            ),
            freeTierAdmissionProvider.overrideWith(
              (_) => stage == 'admission'
                  ? Completer<String?>().future
                  : Future.value('synthetic-admission'),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(freeTierOpenRouterServiceProvider, (_, _) {});
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(seconds: 20));
        await clock.flushMicrotasks();
        expect(
          lines.where(
            (line) => line.contains(
              'event=${LogEvents.modelCatalogProviderTimedOut.id}',
            ),
          ),
          hasLength(1),
        );
        expect(
          container.read(freeTierOpenRouterServiceProvider).value?.availability,
          FreeTierAvailability.unknown,
        );
        container.dispose();
        expect(clock.pendingTimers, isEmpty);
      });
    });
  }

  testWidgets('manual refresh re-reads status and loads the free catalog', (
    tester,
  ) async {
    final status = _StatusService();
    var calls = 0;
    when(() => status.getStatus()).thenAnswer(
      (_) async =>
          ++calls == 1 ? FreeTierStatus.unknown() : FreeTierStatus.zero(),
    );
    final container = containerFor(status);
    addTearDown(container.dispose);
    final notifier = container.read(modelsNotifierProvider.notifier);
    await notifier.fetchModels();
    expect(
      container.read(modelsNotifierProvider).failure,
      ModelCatalogFailure.freeTierUnknown,
    );
    await notifier.fetchModels(forceRefresh: true);
    expect(calls, 2);
    expect(container.read(modelsNotifierProvider).models, hasLength(1));
    expect(container.read(modelsNotifierProvider).failure, isNull);
    // Dispose before the widget-test timer invariant, including Riverpod's
    // auto-dispose task from the catalog's advisory connectivity read.
    container.dispose();
  });

  for (final refused in [true, false]) {
    testWidgets('missing admission (refused=$refused) names its failure', (
      tester,
    ) async {
      FlutterSecureStorage.setMockInitialValues({});
      final status = _StatusService();
      when(
        () => status.getStatus(),
      ).thenAnswer((_) async => FreeTierStatus.zero());
      final container = containerFor(
        status,
        admissionIssuer: ({required deviceId, required nonce}) async =>
            throw _admissionFailure(refused: refused),
      );
      addTearDown(container.dispose);
      await container.read(modelsNotifierProvider.notifier).fetchModels();
      expect(container.read(freeTierAdmissionRefusedProvider), refused);
      final state = container.read(modelsNotifierProvider);
      expect(state.models, isEmpty);
      expect(state.isLoading, isFalse);
      expect(
        state.failure,
        refused
            ? ModelCatalogFailure.freeTierRefused
            : ModelCatalogFailure.freeTierUnknown,
      );
      expect(state.error, 'provider_free_tier_unavailable');
      container.dispose();
    });
  }

  testWidgets('unknown availability never starts an absent admission', (
    tester,
  ) async {
    final status = _StatusService();
    when(
      () => status.getStatus(),
    ).thenAnswer((_) async => FreeTierStatus.unknown());
    final container = containerFor(status);
    addTearDown(container.dispose);
    expect(container.exists(freeTierAdmissionProvider), isFalse);
    await container.read(modelsNotifierProvider.notifier).fetchModels();
    final state = container.read(modelsNotifierProvider);
    expect(state.models, isEmpty);
    expect(state.failure, ModelCatalogFailure.freeTierUnknown);
    expect(container.exists(freeTierAdmissionProvider), isFalse);
    container.dispose();
  });

  testWidgets('earlier refusal does not explain a pending admission timeout', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    await SettlementTimerProbe(tester.pump).run((clock) async {
      final status = _StatusService();
      when(
        () => status.getStatus(),
      ).thenAnswer((_) async => FreeTierStatus.zero());
      final pending = Completer<String>();
      var attempts = 0;
      final container = containerFor(
        status,
        admissionIssuer: ({required deviceId, required nonce}) async {
          if (++attempts == 1) throw _admissionFailure(refused: true);
          return pending.future;
        },
        // Let the catalog deadline expire while admission is still pending.
        admissionPolicy: const FreeTierAdmissionPolicy(
          networkTimeout: Duration(minutes: 1),
          providerTimeout: Duration(minutes: 1),
        ),
      );
      addTearDown(container.dispose);
      final notifier = container.read(modelsNotifierProvider.notifier);
      final firstFetch = notifier.fetchModels();
      await clock.flushMicrotasks();
      await firstFetch;
      expect(
        container.read(modelsNotifierProvider).failure,
        ModelCatalogFailure.freeTierRefused,
      );

      final fetch = notifier.fetchModels(forceRefresh: true);
      try {
        await clock.flushMicrotasks();
        expect(attempts, 2);
        final admission = container.read(freeTierAdmissionProvider);
        expect(admission.isLoading, isTrue);
        expect(admission.hasValue, isTrue);
        expect(admission.value, isNull);
        expect(container.read(freeTierAdmissionRefusedProvider), isTrue);

        await clock.elapse(const Duration(seconds: 20));
        await fetch;
        final state = container.read(modelsNotifierProvider);
        expect(state.models, isEmpty);
        expect(state.failure, ModelCatalogFailure.freeTierUnknown);
      } finally {
        pending.complete('synthetic-admission');
        await clock.flushMicrotasks();
        container.dispose();
      }
    });
  });

  for (final first in [FreeTierStatus.unknown(), FreeTierStatus.timedOut()]) {
    testWidgets(
      'launch ${first.timedOut ? 'timeout' : 'failure'} recovers at 5 seconds',
      (tester) async {
        await SettlementTimerProbe(tester.pump).run((clock) async {
          final status = _StatusService();
          var calls = 0;
          when(() => status.getStatus()).thenAnswer(
            (_) async => ++calls == 1 ? first : FreeTierStatus.zero(),
          );
          final container = containerFor(status);
          final subscription = container.listen(
            freeTierOpenRouterServiceProvider,
            (_, _) {},
          );
          final notifier = container.read(modelsNotifierProvider.notifier);
          final firstFetch = notifier.fetchModels();
          await clock.flushMicrotasks();
          await firstFetch;
          expect(calls, 1);
          await clock.elapse(const Duration(seconds: 5));
          await clock.flushMicrotasks();
          final retryFetch = notifier.fetchModels();
          await clock.flushMicrotasks();
          await retryFetch;
          expect(calls, 2);
          expect(container.read(modelsNotifierProvider).models, hasLength(1));
          expect(container.read(modelsNotifierProvider).failure, isNull);
          subscription.close();
          container.dispose();
          expect(clock.pendingTimers.length, 0);
        });
      },
    );
  }
  testWidgets('paused quota read cannot schedule a retry after invalidation', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      final pending = Completer<FreeTierStatus>();
      final status = _StatusService();
      var calls = 0;
      when(() => status.getStatus()).thenAnswer((_) async {
        calls++;
        if (calls == 1) return pending.future;
        return calls == 2 ? FreeTierStatus.unknown() : FreeTierStatus.zero();
      });
      final container = containerFor(status);
      addTearDown(container.dispose);
      final listener = container.listen(freeTierStatusProvider, (_, _) {});
      await clock.flushMicrotasks();
      expect(calls, 1);
      listener.pause();
      container.invalidate(freeTierStatusProvider);
      pending.complete(FreeTierStatus.unknown());
      await clock.flushMicrotasks();
      expect(calls, 1);
      expect(clock.pendingTimers, isEmpty);
      listener.resume();
      await container.read(freeTierStatusProvider.future);
      expect(calls, 2);
      expect(clock.pendingTimers.single.duration, const Duration(seconds: 5));
      await clock.elapse(const Duration(seconds: 5));
      await clock.flushMicrotasks();
      expect(calls, 3);
      expect(clock.pendingTimers, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets(
    'unknown backoff is 5, 15, 60, 300, 300 seconds and cancels on dispose',
    (tester) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final status = _StatusService();
        var calls = 0;
        when(() => status.getStatus()).thenAnswer((_) async {
          calls++;
          return FreeTierStatus.unknown();
        });
        final container = containerFor(status);
        container.listen(freeTierStatusProvider, (_, _) {});
        await clock.flushMicrotasks();
        expect(calls, 1);
        for (final seconds in [5, 15, 60, 300, 300]) {
          final before = calls;
          await clock.elapse(
            Duration(seconds: seconds) - const Duration(milliseconds: 1),
          );
          await clock.flushMicrotasks();
          expect(calls, before);
          await clock.elapse(const Duration(milliseconds: 1));
          await clock.flushMicrotasks();
          expect(calls, before + 1);
        }
        expect(clock.pendingTimers.length, 1);
        container.dispose();
        expect(clock.pendingTimers.length, 0);
        await clock.elapse(const Duration(hours: 1));
        expect(calls, 6);
      });
    },
  );

  for (final known in [
    FreeTierStatus.zero(),
    FreeTierStatus.exhausted(),
    FreeTierStatus.unavailable(),
  ]) {
    testWidgets('definite ${known.availability} stays cached without retry', (
      tester,
    ) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final status = _StatusService();
        var calls = 0;
        when(() => status.getStatus()).thenAnswer((_) async {
          calls++;
          return known;
        });
        final container = containerFor(status);
        container.listen(freeTierStatusProvider, (_, _) {});
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(hours: 1));
        await clock.flushMicrotasks();
        expect(calls, 1);
        expect(clock.pendingTimers.length, 0);
        container.dispose();
      });
    });
  }

  testWidgets('Apple BYOK never reads status and keeps the key setup state', (
    tester,
  ) async {
    AppConfig.debugApplePureByokOverride = true;
    final status = _StatusService();
    final container = containerFor(status);
    addTearDown(container.dispose);
    await container.read(modelsNotifierProvider.notifier).fetchModels();
    expect(
      container.read(modelsNotifierProvider).failure,
      ModelCatalogFailure.missingApiKey,
    );
    expect(
      (await container.read(freeTierStatusProvider.future)).availability,
      FreeTierAvailability.unavailable,
    );
    verifyNever(() => status.getStatus());
  });

  testWidgets('a hanging status becomes unknown and a retry can recover', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      final status = _StatusService();
      var calls = 0;
      final pending = Completer<FreeTierStatus>();
      when(() => status.getStatus()).thenAnswer(
        (_) =>
            ++calls == 1 ? pending.future : Future.value(FreeTierStatus.zero()),
      );
      final container = containerFor(status);
      container.listen(freeTierStatusProvider, (_, _) {});
      await clock.flushMicrotasks();
      await clock.elapse(const Duration(seconds: 20));
      await clock.flushMicrotasks();
      expect(container.read(freeTierStatusProvider).value?.timedOut, isTrue);
      await clock.elapse(const Duration(seconds: 5));
      await clock.flushMicrotasks();
      expect(calls, 2);
      expect(
        container.read(freeTierStatusProvider).value?.availability,
        FreeTierAvailability.available,
      );
      container.dispose();
      pending.complete(FreeTierStatus.zero());
      await clock.flushMicrotasks();
      expect(clock.pendingTimers.length, 0);
    });
  });

  testWidgets('catalog service timeout retries with bounded backoff', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      var calls = 0;
      var available = false;
      final container = ProviderContainer(
        overrides: [
          ...noSavedFreeTierAgentOverrides(),
          freeTierStatusProvider.overrideWith((_) {
            calls++;
            return available
                ? Future.value(FreeTierStatus.zero())
                : Completer<FreeTierStatus>().future;
          }),
          freeTierDeviceIdProvider.overrideWith(
            (_) async => 'synthetic-device',
          ),
          freeTierAdmissionProvider.overrideWith(
            (_) async => 'synthetic-admission',
          ),
        ],
      );
      container.listen(freeTierOpenRouterServiceProvider, (_, _) {});
      await clock.flushMicrotasks();
      for (final delay in [5, 15, 60, 300]) {
        await clock.elapse(const Duration(seconds: 20));
        await clock.flushMicrotasks();
        expect(
          container.read(freeTierOpenRouterServiceProvider).value?.availability,
          FreeTierAvailability.unknown,
        );
        final before = calls;
        await clock.elapse(
          Duration(seconds: delay) - const Duration(milliseconds: 1),
        );
        await clock.flushMicrotasks();
        expect(calls, before);
        if (delay == 300) available = true;
        await clock.elapse(const Duration(milliseconds: 1));
        await clock.flushMicrotasks();
        expect(calls, before + 1);
      }
      expect(
        container.read(freeTierOpenRouterServiceProvider).value?.service,
        isNotNull,
      );
      container.dispose();
      expect(clock.pendingTimers.length, 0);
    });
  });

  testWidgets('own OpenRouter key never reads the free-tier chain', (
    tester,
  ) async {
    final storage = MockSecureStorageService();
    when(
      () => storage.getApiKey(ApiProvider.openRouter),
    ).thenAnswer((_) async => 'synthetic-key');
    var reads = 0;
    final container = ProviderContainer(
      overrides: [
        ...noSavedFreeTierAgentOverrides(),
        secureStorageProvider.overrideWithValue(storage),
        freeTierStatusProvider.overrideWith((_) async {
          reads++;
          return FreeTierStatus.unknown();
        }),
      ],
    );
    addTearDown(container.dispose);
    expect(
      await container.read(asyncOpenRouterServiceProvider.future),
      isNotNull,
    );
    expect(reads, 0);
    expect(container.exists(freeTierOpenRouterServiceProvider), isFalse);
  });
  testWidgets(
    'catalog deadline before status deadline still shows free Retry',
    (tester) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final status = _StatusService();
        final pending = Completer<FreeTierStatus>();
        var calls = 0;
        when(() => status.getStatus()).thenAnswer(
          (_) => ++calls == 1
              ? pending.future
              : Future.value(FreeTierStatus.zero()),
        );
        final container = containerFor(
          status,
          keyLookupDelay: const Duration(seconds: 1),
        );
        final notifier = container.read(modelsNotifierProvider.notifier);
        final firstFetch = notifier.fetchModels();
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(seconds: 1));
        await clock.elapse(const Duration(seconds: 19));
        await firstFetch;
        expect(
          lines.where(
            (line) =>
                line.contains(
                  'event=${LogEvents.modelCatalogProviderTimedOut.id}',
                ) &&
                line.contains('provider=open_router'),
          ),
          hasLength(1),
        );
        expect(
          container.read(modelsNotifierProvider).failure,
          ModelCatalogFailure.freeTierUnknown,
        );
        container.listen(freeTierOpenRouterServiceProvider, (_, _) {});
        await clock.elapse(const Duration(seconds: 1));
        await clock.elapse(const Duration(seconds: 5));
        final retryFetch = notifier.fetchModels();
        await clock.flushMicrotasks();
        await clock.elapse(const Duration(seconds: 1));
        await retryFetch;
        expect(container.read(modelsNotifierProvider).models, hasLength(1));
        container.dispose();
        pending.complete(FreeTierStatus.zero());
        await clock.flushMicrotasks();
        expect(clock.pendingTimers, isEmpty);
      });
    },
  );
}
