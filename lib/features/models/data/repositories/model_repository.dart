// SPDX-License-Identifier: MIT
import '../../../../core/config/app_config.dart';
import '../../../../core/config/backend_build_profile.dart';
import '../../../../core/network/http_client_factory.dart';
import '../../../../services/privacy/ai_transfer_consent_provider.dart';
import 'dart:async';

import 'catalog_request_lifetime.dart';
import 'model_preferences_notifiers.dart';

import 'package:flutter/foundation.dart' show mustCallSuper;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/errors/provider_authentication.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../shared/providers/connectivity_provider.dart';

import '../../../../services/api/gemini_service.dart';
import '../../../../services/api/codex_service.dart';
import '../../../../services/api/openai_service.dart';
import '../../../../services/api/openrouter_service.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/failure_diagnosis.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/models/capability_error_classifier.dart';
import '../../../../services/privacy/privacy_settings_provider.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../self_hosted/data/providers/self_hosted_providers.dart';
import '../../../settings/data/providers/model_routing_settings_provider.dart';
import '../../../self_hosted/domain/models/self_hosted_endpoint.dart';
import '../../domain/model_capability.dart';
import '../capabilities/model_capability_resolver.dart';
import '../capabilities/model_capability_table.dart';
import '../providers/model_capability_overrides_provider.dart';

export '../capabilities/model_capability_table.dart'
    show ApiProviderType, isAudioTranscriptionEligible;

export 'model_preferences_notifiers.dart';

part 'unified_model.dart';

/// Async provider for OpenRouter service.
/// Returns a direct OpenRouterService when an API key is configured,
/// or a free-tier proxy-backed service when no key but free tier
/// is available. Returns null only when neither is available.
final asyncOpenRouterServiceProvider = FutureProvider<OpenRouterService?>((
  ref,
) async {
  final identity = ref.watch(localDataIdentityProvider);
  final storage = ref.watch(secureStorageProvider);
  final apiKey = await storage.getApiKey(ApiProvider.openRouter);

  if (apiKey != null) {
    return _withModelRecovery(
      ref,
      identity,
      OpenRouterService(
        httpClientFactory: ref.watch(httpClientFactoryProvider),
        apiKey: apiKey,
        storedCredential: true,
        routingSettingsSource: () =>
            ref.read(modelRoutingSettingsProvider.future),
        consentAdmission: createAiTransferClientAdmission(
          ref,
          () async => await storage.getApiKey(ApiProvider.openRouter) == apiKey,
        ),
      ),
    );
  }

  return (await ref.watch(freeTierOpenRouterServiceProvider.future)).service;
});

/// Content-free reason the free catalog route is withheld.
final freeTierCatalogAvailabilityReasonProvider = FutureProvider<String?>((
  ref,
) async {
  return await watchFreeTierAgentAdded(ref) ? 'agent_connected' : null;
});

/// Keeps the service and its availability from the same status/admission read.
/// Unknown quota and failed admission must never be reported as exhausted.
final freeTierOpenRouterServiceProvider =
    FutureProvider<
      ({OpenRouterService? service, FreeTierAvailability availability})
    >((ref) async {
      // Without a backend there is nothing to admit. Asking for connected
      // agents would make the model list wait on itself: their catalog reads it.
      if (AppConfig.kIsApplePureByok ||
          !BackendBuildProfile.selected.isConfigured) {
        return (service: null, availability: FreeTierAvailability.unavailable);
      }
      final backoff = ref.watch(
        freeTierRetryBackoffProvider('catalog_service'),
      );
      final scheduleRetry = backoff.retryForBuild(
        ref,
        phase: 'catalog_service',
        retry: () {
          ref.invalidate(freeTierStatusProvider);
          ref.invalidateSelf();
        },
      );
      final reason = await ref.watch(
        freeTierCatalogAvailabilityReasonProvider.selectAsync(
          (reason) => reason,
        ),
      );
      if (reason == 'agent_connected') {
        return (service: null, availability: FreeTierAvailability.unavailable);
      }
      final identity = ref.watch(localDataIdentityProvider);
      try {
        // No API key — check if free tier is available
        final status = await bounded(
          ref.watch(freeTierStatusProvider.future),
          within: const Duration(seconds: 20),
          onTimeout: LogEvents.modelCatalogProviderTimedOut,
          fields: {'phase': LogValue.token('free_tier_status')},
        );
        if (!ref.mounted) {
          return (service: null, availability: FreeTierAvailability.unknown);
        }
        final known =
            status.availability == FreeTierAvailability.available ||
            status.availability == FreeTierAvailability.exhausted;
        if (known && !status.hasMessagesRemaining) {
          backoff.reset();
          return (service: null, availability: FreeTierAvailability.exhausted);
        }
        if (status.availability != FreeTierAvailability.available) {
          if (status.availability != FreeTierAvailability.unknown) {
            backoff.reset();
          }
          return (service: null, availability: status.availability);
        }

        // Always a valid UUID (the proxy rejects anything else); shared with
        // analytics so quota identity survives across features.
        final deviceId = await bounded(
          ref.watch(freeTierDeviceIdProvider.future),
          within: const Duration(seconds: 20),
          onTimeout: LogEvents.modelCatalogProviderTimedOut,
          fields: {'phase': LogValue.token('free_tier_identity')},
        );
        if (!ref.mounted) {
          return (service: null, availability: FreeTierAvailability.unknown);
        }
        final admissionToken = await bounded(
          ref.watch(freeTierAdmissionProvider.future),
          within: const Duration(seconds: 20),
          onTimeout: LogEvents.modelCatalogProviderTimedOut,
          fields: {'phase': LogValue.token('free_tier_admission')},
        );
        if (!ref.mounted) {
          return (service: null, availability: FreeTierAvailability.unknown);
        }
        if (admissionToken == null) {
          // Admission owns the retry and rebuilds this provider on recovery.
          return (service: null, availability: FreeTierAvailability.unknown);
        }
        backoff.reset();
        return (
          service: _withModelRecovery(
            ref,
            identity,
            OpenRouterService.freeTier(
              httpClientFactory: ref.watch(httpClientFactoryProvider),
              deviceId: deviceId,
              admissionToken: admissionToken,
              routingSettingsSource: () =>
                  ref.read(modelRoutingSettingsProvider.future),
            ),
          ),
          availability: FreeTierAvailability.available,
        );
      } catch (error) {
        // Each bounded stage already reports its timeout.
        if (error is! TimeoutException) {
          AppLogger.instance.event(
            LogEvents.modelCatalogProviderDegraded,
            fields: {
              'provider': LogValue.name(ApiProviderType.openRouter),
              'phase': LogValue.token('free_tier_service'),
              'errorRuntimeType': LogValue.errorType(error),
            },
            error: error,
          );
        }
        scheduleRetry();
        return (service: null, availability: FreeTierAvailability.unknown);
      }
    });

OpenRouterService _withModelRecovery(
  Ref ref,
  LocalDataIdentity identity,
  OpenRouterService service,
) {
  service.onModelUnavailable = (modelId) async {
    if (!ref.mounted || ref.read(localDataIdentityProvider) != identity) return;
    await ref
        .read(modelsNotifierProvider.notifier)
        .refreshRefusedModel(service, modelId);
  };
  return service;
}

/// Async provider for OpenAI service
final asyncOpenAIServiceProvider = FutureProvider<OpenAIService?>((ref) async {
  final storage = ref.watch(secureStorageProvider);
  final apiKey = await storage.getApiKey(ApiProvider.openAi);

  if (apiKey == null) return null;

  return OpenAIService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    apiKey: apiKey,
    storedCredential: true,
    consentAdmission: createAiTransferClientAdmission(
      ref,
      () async => await storage.getApiKey(ApiProvider.openAi) == apiKey,
    ),
    capabilityRejections: ref.watch(capabilityRejectionReporterProvider),
  );
});

/// Async provider for Google Gemini service
final asyncGeminiServiceProvider = FutureProvider<GeminiService?>((ref) async {
  final storage = ref.watch(secureStorageProvider);
  final apiKey = await storage.getApiKey(ApiProvider.google);

  if (apiKey == null) return null;

  return GeminiService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    apiKey: apiKey,
    storedCredential: true,
    capabilityRejections: ref.watch(capabilityRejectionReporterProvider),
    consentAdmission: createAiTransferClientAdmission(
      ref,
      () async => await storage.getApiKey(ApiProvider.google) == apiKey,
    ),
  );
});

/// Why a catalog load produced no models.
///
/// The UI branches on this, never on [ModelsState.error]: that string is a
/// diagnostic assembled from provider messages. Matching it by value would
/// tie the setup screen to English copy that can change independently.
enum ModelCatalogFailure {
  /// No provider is configured at all — an actionable setup state, not an
  /// error.
  missingApiKey(AppErrorCode.modelCatalogMissingApiKey),

  /// The server-backed free path has no confirmed availability yet.
  freeTierUnknown(AppErrorCode.providerFreeTierUnavailable),

  /// The free service definitely refused to register this install (HTTP 429
  /// admission refusal): the network works, so retrying soon does not help.
  freeTierRefused(AppErrorCode.providerFreeTierUnavailable),

  /// Configured providers failed or returned no models;
  /// [ModelsState.error] holds the
  /// diagnostic detail (never shown to the user).
  providerErrors(AppErrorCode.modelCatalogProviderErrors);

  const ModelCatalogFailure(this.errorCode);

  /// Stable, obfuscation-safe code for logs and diagnostics.
  final String errorCode;
}

/// Cached models state
class ModelsState {
  final List<UnifiedModel> models;
  final DateTime? lastFetched;
  final bool isLoading;
  final String? error;
  final ModelCatalogFailure? failure;

  /// True only for provider errors reported by this load's repository owner.
  /// The failure category alone does not prove that diagnostics were emitted
  /// (for example, a configured catalog may return an empty list).
  final bool providerErrorsReported;

  /// The person's own key a provider refused (HTTP 401 or an explicit key
  /// code) in a load that produced no models; null otherwise. Like [failure]
  /// it describes one load and is not carried by [copyWith].
  final ApiProvider? rejectedKeyProvider;

  /// An immutable snapshot of own keys refused during this populated load.
  /// The next load starts with no recorded refusals.
  final Set<ApiProvider> rejectedKeyProviders;

  /// Every failure of a load with no models was the free service refusing the
  /// app's built-in credential: a build/deploy mismatch, never the person's
  /// key. Not carried by [copyWith].
  final bool freeTierAppRejected;

  /// The OpenRouter catalog from the last load, indexed for cross-referencing
  /// direct-provider models; empty when OpenRouter was unavailable.
  final OpenRouterCatalogIndex? openRouterCatalog;

  const ModelsState({
    this.models = const [],
    this.lastFetched,
    this.isLoading = false,
    this.error,
    this.failure,
    this.providerErrorsReported = false,
    this.rejectedKeyProvider,
    this.rejectedKeyProviders = const {},
    this.freeTierAppRejected = false,
    this.openRouterCatalog,
  });

  ModelsState copyWith({
    List<UnifiedModel>? models,
    DateTime? lastFetched,
    bool invalidateCache = false,
    bool? isLoading,
    String? error,
    ModelCatalogFailure? failure,
    bool providerErrorsReported = false,
    ApiProvider? rejectedKeyProvider,
    Set<ApiProvider> rejectedKeyProviders = const {},
    bool freeTierAppRejected = false,
  }) => ModelsState(
    models: models ?? this.models,
    lastFetched: invalidateCache ? null : lastFetched ?? this.lastFetched,
    isLoading: isLoading ?? this.isLoading,
    error: error,
    failure: failure,
    providerErrorsReported: providerErrorsReported,
    rejectedKeyProvider: rejectedKeyProvider,
    rejectedKeyProviders: rejectedKeyProviders,
    freeTierAppRejected: freeTierAppRejected,
    openRouterCatalog: openRouterCatalog,
  );
}

/// State notifier that owns the unified model catalog.
///
/// Fetches from every configured provider (OpenRouter, OpenAI, Gemini,
/// self-hosted endpoints) and merges results into a single
/// [UnifiedModel] list exposed via [modelsNotifierProvider]. Cached for
/// 5 minutes during normal use, 1 hour on app start; pass
/// `forceRefresh: true` to bypass.
///
/// ZDR filtering happens downstream in [modelsProvider] — this notifier
/// always holds the full unfiltered catalog.
class ModelsNotifier extends Notifier<ModelsState> {
  late LocalDataIdentity _identity;
  Object? _buildToken;
  late CatalogRequestLifetime _requestLifetime;
  Future<void>? _inFlight;
  Future<void>? _refusalRefresh;
  int _selectionRevision = 0;
  Timer? _retryTimer;
  int _retryStep = 0;
  bool _retryNeeded = false;

  /// Every failure of the last load was the person's own key being refused:
  /// timers and reconnects cannot fix that, so only a person's action or a
  /// key change (which rebuilds this notifier) loads again.
  bool _retryPaused = false;
  final _catalogRoutes = <String, ({String url, String? revision})>{};
  static const _retryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 60),
    Duration(minutes: 5),
  ];

  /// Retains account and disposal fences when subclasses supply initial data.
  @mustCallSuper
  @override
  ModelsState build() {
    _identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _buildToken = token;
    final requestLifetime = _requestLifetime = CatalogRequestLifetime();
    _inFlight = null;
    _refusalRefresh = null;
    _selectionRevision = 0;
    ref.listen(selectedModelKeyProvider, (_, _) => _selectionRevision++);
    _retryTimer?.cancel();
    _retryStep = 0;
    _retryNeeded = false;
    // A rebuild means a key was saved, deleted or synced: the next load
    // decides again whether to pause.
    _retryPaused = false;
    _catalogRoutes.clear();
    ref.onDispose(() {
      if (identical(_buildToken, token)) {
        _buildToken = null;
        requestLifetime.dispose();
        _retryTimer?.cancel();
      }
    });
    ref.listen<bool>(isOnlineProvider, (previous, online) {
      if (!identical(_buildToken, token)) return;
      if (!online) {
        _retryTimer?.cancel();
      } else if (previous == false && _retryNeeded && !_retryPaused) {
        _retryStep = 0;
        _retryCatalog();
      }
    });
    ref.listen(enabledSelfHostedEndpointsProvider, (previous, endpoints) {
      if (!identical(_buildToken, token)) return;
      final previousCount = _catalogRoutes.length;
      _catalogRoutes.removeWhere(
        (id, configuration) => !endpoints.any(
          (endpoint) =>
              endpoint.id == id &&
              endpoint.catalogConfiguration == configuration,
        ),
      );
      final removedCount = previousCount - _catalogRoutes.length;
      if (removedCount == 0) return;
      _retryNeeded = true;
      state = state.copyWith(
        models: _admittedModels(state.models),
        invalidateCache: true,
        error: state.error,
        failure: state.failure,
        providerErrorsReported: state.providerErrorsReported,
        rejectedKeyProvider: state.rejectedKeyProvider,
        rejectedKeyProviders: state.rejectedKeyProviders,
        freeTierAppRejected: state.freeTierAppRejected,
      );
      AppLogger.instance.event(
        LogEvents.modelCatalogLoadObserved,
        fields: {
          'phase': LogValue.token('endpoint_invalidation'),
          'endpointCount': LogValue.count(removedCount),
        },
      );
    });
    // Overrides change without a refetch: re-layer them over the detected
    // capabilities every consumer reads through this state.
    ref.listen<ModelCapabilityOverrides>(modelCapabilityOverridesProvider, (
      _,
      overrides,
    ) {
      if (!identical(_buildToken, token) || state.models.isEmpty) return;
      state = state.copyWith(
        models: [
          for (final model in state.models)
            model.withCapabilityOverrides(overrides),
        ],
        error: state.error,
        failure: state.failure,
        providerErrorsReported: state.providerErrorsReported,
        rejectedKeyProvider: state.rejectedKeyProvider,
        rejectedKeyProviders: state.rejectedKeyProviders,
        freeTierAppRejected: state.freeTierAppRejected,
      );
    });
    return const ModelsState();
  }

  List<UnifiedModel> _admittedModels(Iterable<UnifiedModel> models) {
    final admitted = {
      for (final endpoint in ref.read(enabledSelfHostedEndpointsProvider))
        if (_catalogRoutes[endpoint.id] == endpoint.catalogConfiguration)
          endpoint.id,
    };
    return [
      for (final model in models)
        if (model.provider != ApiProviderType.selfHosted ||
            admitted.contains(model.id.split('/').first))
          model,
    ];
  }

  bool _isCurrent(LocalDataIdentity identity, Object token) {
    return _identity == identity && identical(_buildToken, token);
  }

  /// Refreshes only the refused route, bypassing the ordinary catalog cache.
  /// Concurrent refusals join; failed/late reads retain the last known catalog.
  Future<void> refreshRefusedModel(OpenRouterService service, String modelId) {
    final pending = _refusalRefresh;
    if (pending != null) return pending;
    final token = _buildToken!;
    final completion = Completer<void>();
    _refusalRefresh = completion.future;
    completion.complete(
      _refreshRefusedModel(service, modelId).whenComplete(() {
        if (identical(_buildToken, token)) _refusalRefresh = null;
      }),
    );
    return completion.future;
  }

  Future<void> _refreshRefusedModel(
    OpenRouterService service,
    String modelId,
  ) async {
    final identity = _identity;
    final token = _buildToken!;
    final revision = _selectionRevision;
    final watch = Stopwatch()..start();
    final pending = _inFlight;
    final fields = {
      'model': LogValue.modelId(modelId),
      'accessMode': LogValue.token(service.isFreeTier ? 'free' : 'own_key'),
    };
    AppLogger.instance.event(
      LogEvents.modelRefusalRefreshStarted,
      fields: fields,
    );
    var active = true;
    try {
      final models = await bounded(
        () async {
          if (pending != null) await pending;
          if (!active || !_isCurrent(identity, token)) {
            return <OpenRouterModel>[];
          }
          return service.getModelsWithZdrInfo();
        }(),
        within: const Duration(seconds: 20),
        onTimeout: LogEvents.modelRefusalRefreshTimedOut,
        // The domain catch below reports every failure with the model id.
        reportError: (error, elapsed) => watch.stop(),
      );
      if (!_isCurrent(identity, token) || revision != _selectionRevision) {
        AppLogger.instance.event(
          LogEvents.modelRefusalRefreshCancelled,
          fields: {...fields, 'elapsedMs': LogValue.elapsed(watch.elapsed)},
        );
        return;
      }
      final catalog = OpenRouterCatalogIndex(models);
      final resolver = ModelCapabilityResolver(
        table: ref.read(modelCapabilityTableProvider),
        catalog: catalog,
      );
      final overrides = ref.read(modelCapabilityOverridesProvider);
      state = ModelsState(
        models: [
          for (final model in state.models)
            if (model.provider != ApiProviderType.openRouter)
              if (model.provider == ApiProviderType.openAi ||
                  model.provider == ApiProviderType.google)
                model.withCapabilityOverrides(overrides, resolver: resolver)
              else
                model,
          for (final model in models)
            UnifiedModel.fromOpenRouter(
              model,
              resolver: resolver,
              overrides: overrides,
            ),
        ]..sort((a, b) => a.name.compareTo(b.name)),
        lastFetched: DateTime.now(),
        openRouterCatalog: catalog,
      );
      AppLogger.instance.event(
        LogEvents.modelRefusalRefreshOk,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'survived': LogValue.flag(models.any((model) => model.id == modelId)),
        },
      );
    } catch (error) {
      if (_isCurrent(identity, token) && revision == _selectionRevision) {
        state = state.copyWith(
          error: service.isFreeTier
              ? AppErrorCode.providerFreeTierUnavailable
              : AppErrorCode.modelCatalogProviderErrors,
          failure: service.isFreeTier
              ? ModelCatalogFailure.freeTierUnknown
              : ModelCatalogFailure.providerErrors,
        );
      }
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.modelRefusalRefreshTimedOut
            : LogEvents.modelRefusalRefreshFailed,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          ...failureReasonFields(
            error,
            fallbackCode: service.isFreeTier
                ? AppErrorCode.providerFreeTierUnavailable
                : AppErrorCode.modelCatalogProviderErrors,
          ),
          'reason': LogValue.token(
            failureIsTimedOut(error)
                ? 'deadline_unknown'
                : 'catalog_unavailable',
          ),
        },
      );
    } finally {
      active = false;
    }
  }

  /// Fetches models from configured API providers.
  ///
  /// [forceRefresh] bypasses the five-minute cache; [isAppStart] uses a one-hour
  /// cache. Endpoint configuration changes invalidate their entries immediately.
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) {
    final pending = _refusalRefresh ?? _inFlight;
    if (pending != null) return pending;
    // Cache duration depends on context
    final cacheDuration = isAppStart
        ? const Duration(hours: 1) // On app start, refresh if older than 1 hour
        : const Duration(minutes: 5); // During normal use, cache for 5 min

    // Don't refetch if we have recent data unless forced
    if (!forceRefresh &&
        !_retryNeeded &&
        state.models.isNotEmpty &&
        state.lastFetched != null &&
        DateTime.now().difference(state.lastFetched!) < cacheDuration) {
      return Future<void>.value();
    }
    _retryTimer?.cancel();
    final token = _buildToken!;
    final completion = Completer<void>();
    final load = completion.future;
    _inFlight = load;
    completion.complete(
      _fetchModels(forceRefresh: forceRefresh).whenComplete(() {
        if (!identical(_buildToken, token)) return;
        _inFlight = null;
        if (!_retryNeeded) {
          _retryStep = 0;
          return;
        }
        if (state.failure == ModelCatalogFailure.missingApiKey ||
            _retryPaused ||
            !ref.read(isOnlineProvider)) {
          return;
        }
        final delay = _retryDelays[_retryStep];
        if (_retryStep < _retryDelays.length - 1) _retryStep++;
        _retryTimer = Timer(delay, _retryCatalog);
      }),
    );
    return load;
  }

  void _retryCatalog() {
    // Failed service discovery is cached by FutureProvider. Retry those reads
    // without discarding a quota read already recovering on its own timer.
    if (_inFlight == null) {
      if (ref.read(asyncOpenRouterServiceProvider).hasError &&
          !ref.read(asyncOpenRouterServiceProvider).isLoading) {
        ref.invalidate(asyncOpenRouterServiceProvider);
      }
      if (ref.read(asyncOpenAIServiceProvider).hasError &&
          !ref.read(asyncOpenAIServiceProvider).isLoading) {
        ref.invalidate(asyncOpenAIServiceProvider);
      }
      if (ref.read(asyncGeminiServiceProvider).hasError &&
          !ref.read(asyncGeminiServiceProvider).isLoading) {
        ref.invalidate(asyncGeminiServiceProvider);
      }
      if (ref.read(asyncCodexServiceProvider).hasError &&
          !ref.read(asyncCodexServiceProvider).isLoading) {
        ref.invalidate(asyncCodexServiceProvider);
      }
    }
    runDetachedAction(
      event: LogEvents.modelCatalogProviderTimedOut,
      action: () => fetchModels(),
      fields: {'operation': LogValue.token('recovery_refresh')},
    );
  }

  Future<void> _fetchModels({bool forceRefresh = false}) async {
    final identity = _identity;
    final token = _buildToken!;
    final requestLifetime = _requestLifetime;
    if (!_isCurrent(identity, token)) return;

    final errors = <String>[];
    var otherProviderErrors = false;
    List<SelfHostedEndpoint>? endpoints;
    try {
      endpoints = ref.read(enabledSelfHostedEndpointsProvider);
    } catch (error) {
      errors.add('Self-hosted: $error');
      otherProviderErrors = true;
      AppLogger.instance.event(
        LogEvents.modelCatalogProviderFailed,
        fields: {
          'provider': LogValue.name(ApiProviderType.selfHosted),
          'phase': LogValue.token('endpoint_read'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.modelCatalogProviderErrors,
          ),
        },
        error: error,
        localErrorDetail: false,
      );
    }
    final configurations = endpoints == null
        ? _catalogRoutes
        : {
            for (final endpoint in endpoints)
              endpoint.id: endpoint.catalogConfiguration,
          };
    // Retention is scoped to the exact endpoint configuration. Disabled,
    // removed or rerouted endpoints lose their entries before any fetch waits.
    final cached = <String, List<UnifiedModel>>{};
    String sourceKey(ApiProviderType provider, String? endpointId) =>
        '${provider.name}:${endpointId ?? ''}';
    for (final model in state.models) {
      final endpointId = model.provider == ApiProviderType.selfHosted
          ? model.id.split('/').first
          : null;
      if (endpointId != null &&
          (configurations[endpointId] == null ||
              configurations[endpointId] != _catalogRoutes[endpointId])) {
        continue;
      }
      cached
          .putIfAbsent(sourceKey(model.provider, endpointId), () => [])
          .add(model);
    }
    if (endpoints != null) {
      _catalogRoutes
        ..clear()
        ..addAll(configurations);
    }
    state = state.copyWith(
      models: [for (final models in cached.values) ...models],
      isLoading: true,
      error: null,
    );
    if (forceRefresh) {
      // Admission keeps its persisted capability and nonce; re-read a failed
      // admission as well as quota so Retry can recover the whole free path.
      ref.invalidate(freeTierAdmissionProvider);
      ref.invalidate(freeTierServiceProvider);
      ref.invalidate(freeTierStatusProvider);
      ref.invalidate(freeTierModelsProvider);
      ref.invalidate(freeTierOpenRouterServiceProvider);
      ref.invalidate(asyncOpenRouterServiceProvider);
    }

    var freeTierUnknown = false;
    var configuredCatalogs = 0;
    var emptyCatalog = false;
    // Whose credential each refusal named; the key itself is never read here.
    final rejectedKeys = <ApiProvider>{};
    var keyRejections = 0;
    var appCredentialRejections = 0;
    OpenRouterService? openRouterService;
    _CatalogAccess? accessOf(ApiProviderType provider) => switch (provider) {
      ApiProviderType.openRouter => switch (openRouterService) {
        // The service lookup itself failed, so neither route is known.
        null => _CatalogAccess.unknown,
        final service =>
          service.isFreeTier ? _CatalogAccess.free : _CatalogAccess.ownKey,
      },
      ApiProviderType.openAi || ApiProviderType.google => _CatalogAccess.ownKey,
      ApiProviderType.chatGpt => _CatalogAccess.subscription,
      ApiProviderType.selfHosted => null,
    };
    final allModels = <UnifiedModel>[
      for (final models in cached.values) ...models,
    ];
    var catalog = state.openRouterCatalog ?? OpenRouterCatalogIndex.empty;
    ModelCapabilityResolver resolver() => ModelCapabilityResolver(
      table: ref.read(modelCapabilityTableProvider),
      catalog: catalog,
    );
    ModelCapabilityOverrides overrides() =>
        ref.read(modelCapabilityOverridesProvider);

    // Keep the raw provider results so a later OpenRouter result can enrich
    // direct-provider capabilities without delaying their first publication.
    final results =
        <
          String,
          ({ApiProviderType provider, List<UnifiedModel> Function() resolve})
        >{
          for (final entry in cached.entries)
            entry.key: (
              provider: entry.value.first.provider,
              resolve: () => entry.value,
            ),
        };
    void publish({bool catalogChanged = false}) {
      if (!_isCurrent(identity, token)) return;
      allModels.clear();
      for (final result in results.values) {
        final models = result.resolve();
        allModels.addAll(_admittedModels(models));
        if (catalogChanged &&
            (result.provider == ApiProviderType.openAi ||
                result.provider == ApiProviderType.google)) {
          _logCapabilityResolution(result.provider, models);
        }
      }
      allModels.sort((a, b) => a.name.compareTo(b.name));
      state = ModelsState(
        models: List.unmodifiable(allModels),
        lastFetched: DateTime.now(),
        isLoading: allModels.isEmpty,
        error: errors.isNotEmpty
            ? AppErrorCode.modelCatalogProviderErrors
            : freeTierUnknown
            ? AppErrorCode.providerFreeTierUnavailable
            : null,
        failure: errors.isNotEmpty
            ? ModelCatalogFailure.providerErrors
            : freeTierUnknown
            ? ModelCatalogFailure.freeTierUnknown
            : null,
        providerErrorsReported: errors.isNotEmpty,
        rejectedKeyProviders: allModels.isEmpty
            ? const {}
            : Set.unmodifiable(rejectedKeys),
        openRouterCatalog: catalog,
      );
      AppLogger.instance.event(
        LogEvents.modelCatalogLoadObserved,
        fields: {
          'phase': LogValue.token('publication'),
          'modelCount': LogValue.count(allModels.length),
        },
      );
    }

    Future<void> load<T>({
      required ApiProviderType provider,
      required String label,
      required Future<List<T>?> Function(bool Function() current) fetch,
      required List<UnifiedModel> Function(List<T> models) resolve,
      void Function(List<T> models)? received,
      String? endpointId,
    }) async {
      var active = true;
      bool current() => active && _isCurrent(identity, token);
      final watch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.modelCatalogProviderObserved,
        fields: {
          'provider': LogValue.name(provider),
          'phase': LogValue.token('started'),
          if (endpointId != null) 'endpointId': LogValue.token(endpointId),
        },
      );
      try {
        final models = await requestLifetime.join(
          () => fetch(current),
          within: provider == ApiProviderType.selfHosted
              ? const Duration(seconds: 15)
              : const Duration(seconds: 20),
          // The domain catch below reports fetch and conversion outcomes once.
          reportError: (error, elapsed) => watch.stop(),
        );
        if (!current()) return;
        if (models != null) {
          configuredCatalogs++;
          emptyCatalog |= models.isEmpty;
          received?.call(models);
          final unified = resolve(models);
          results[sourceKey(provider, endpointId)] = (
            provider: provider,
            resolve: () => resolve(models),
          );
          _logCapabilityResolution(provider, unified);
          publish(catalogChanged: provider == ApiProviderType.openRouter);
        } else if (provider != ApiProviderType.openRouter || !freeTierUnknown) {
          // A resolved absent service means deliberate deconfiguration, not
          // a failed lookup. Never keep its cached models behind other stalls.
          results.remove(sourceKey(provider, endpointId));
          if (provider == ApiProviderType.openRouter) {
            catalog = OpenRouterCatalogIndex.empty;
          }
          publish();
        }
        AppLogger.instance.event(
          LogEvents.modelCatalogProviderObserved,
          fields: {
            'provider': LogValue.name(provider),
            'phase': LogValue.token('completed'),
            'modelCount': LogValue.count(models?.length ?? 0),
            'configured': LogValue.flag(models != null),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            if (endpointId != null) 'endpointId': LogValue.token(endpointId),
          },
        );
      } catch (error) {
        if (!current()) return;
        if (provider == ApiProviderType.openRouter &&
            failureIsTimedOut(error) &&
            ref.exists(freeTierOpenRouterServiceProvider)) {
          final freeTier = ref.read(freeTierOpenRouterServiceProvider);
          freeTierUnknown =
              freeTier.isLoading ||
              freeTier.value?.availability == FreeTierAvailability.unknown;
        }
        errors.add('$label: $error');
        otherProviderErrors |= provider != ApiProviderType.openRouter;
        final access = accessOf(provider);
        // Only a typed 401/key-code refusal names the credential; a plain 403
        // may be a network's block page and stays a retried generic failure.
        if (error is ProviderCredentialRefusal && error.credentialRejected) {
          if (access == _CatalogAccess.free) {
            appCredentialRejections++;
          } else if (access == _CatalogAccess.ownKey) {
            keyRejections++;
            rejectedKeys.add(switch (provider) {
              ApiProviderType.openAi => ApiProvider.openAi,
              ApiProviderType.google => ApiProvider.google,
              _ => ApiProvider.openRouter,
            });
          }
        }
        AppLogger.instance.event(
          failureIsTimedOut(error)
              ? LogEvents.modelCatalogProviderTimedOut
              : LogEvents.modelCatalogProviderFailed,
          fields: {
            'provider': LogValue.name(provider),
            if (access != null) 'accessMode': LogValue.token(access.token),
            'cachedCount': LogValue.count(
              cached[sourceKey(provider, endpointId)]?.length ?? 0,
            ),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.modelCatalogProviderErrors,
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            if (endpointId != null) 'endpointId': LogValue.token(endpointId),
          },
          error: error,
          localErrorDetail: false,
        );
        publish();
      } finally {
        active = false;
        watch.stop();
      }
    }

    final jobs = <Future<void> Function()>[
      () => load<OpenRouterModel>(
        provider: ApiProviderType.openRouter,
        label: 'OpenRouter',
        fetch: (current) async {
          final service = await ref.read(asyncOpenRouterServiceProvider.future);
          if (!current()) return null;
          openRouterService = service;
          if (service == null &&
              ref.exists(freeTierOpenRouterServiceProvider)) {
            freeTierUnknown =
                ref
                    .read(freeTierOpenRouterServiceProvider)
                    .value
                    ?.availability ==
                FreeTierAvailability.unknown;
          }
          return service?.getModelsWithZdrInfo();
        },
        received: (models) => catalog = OpenRouterCatalogIndex(models),
        resolve: (models) => [
          for (final model in models)
            UnifiedModel.fromOpenRouter(
              model,
              resolver: resolver(),
              overrides: overrides(),
            ),
        ],
      ),
      () => load<OpenAIModel>(
        provider: ApiProviderType.openAi,
        label: 'OpenAI',
        fetch: (current) async {
          final service = await ref.read(asyncOpenAIServiceProvider.future);
          if (!current()) return null;
          return service?.getModels();
        },
        resolve: (models) => [
          for (final model in models)
            UnifiedModel.fromOpenAI(
              model,
              resolver: resolver(),
              overrides: overrides(),
            ),
        ],
      ),
      () => load<CodexModel>(
        provider: ApiProviderType.chatGpt,
        label: 'ChatGPT',
        fetch: (current) async {
          final service = await ref.read(asyncCodexServiceProvider.future);
          if (!current()) return null;
          return service?.getModels();
        },
        resolve: (models) => [
          for (final model in models)
            UnifiedModel(
              id: model.id,
              name: model.name,
              provider: ApiProviderType.chatGpt,
              contextLength: model.contextLength,
              supportsVision: model.supportsVision,
              supportsReasoning: model.supportsReasoning,
              supportsTools: true,
            ),
        ],
      ),
      () => load<GeminiModel>(
        provider: ApiProviderType.google,
        label: 'Google',
        fetch: (current) async {
          final service = await ref.read(asyncGeminiServiceProvider.future);
          if (!current()) return null;
          return service?.getModels();
        },
        resolve: (models) => [
          for (final model in models)
            UnifiedModel.fromGemini(
              model,
              resolver: resolver(),
              overrides: overrides(),
            ),
        ],
      ),
    ];
    for (final endpoint in endpoints ?? const <SelfHostedEndpoint>[]) {
      jobs.add(
        () => load<SelfHostedModel>(
          provider: ApiProviderType.selfHosted,
          label: 'Self-hosted "${endpoint.name}"',
          endpointId: endpoint.id,
          fetch: (current) async {
            final service = await ref.read(
              selfHostedServiceProvider(endpoint.id).future,
            );
            if (!current()) return null;
            return service?.getModels(
              endpointId: endpoint.id,
              endpointName: endpoint.name,
            );
          },
          resolve: (models) => [
            for (final model in models)
              UnifiedModel.fromSelfHosted(
                model,
                resolver: resolver(),
                overrides: overrides(),
              ),
          ],
        ),
      );
    }

    // Four workers bound fan-out even with many configured local servers.
    var nextJob = 0;
    Future<void> work() async {
      while (_isCurrent(identity, token) && nextJob < jobs.length) {
        final job = jobs[nextJob++];
        await job();
      }
    }

    await Future.wait(List.generate(4, (_) => work()));

    if (!_isCurrent(identity, token)) return;
    _retryNeeded =
        allModels.isEmpty ||
        errors.isNotEmpty ||
        emptyCatalog ||
        freeTierUnknown;
    // Pause only when nothing but refused own keys failed: a network or
    // self-hosted failure beside them can still recover on a timer.
    final paused =
        errors.isNotEmpty &&
        keyRejections == errors.length &&
        !freeTierUnknown &&
        !emptyCatalog;
    if (paused != _retryPaused) {
      AppLogger.instance.event(
        LogEvents.modelCatalogLoadObserved,
        fields: paused
            ? {
                'phase': LogValue.token('retry_paused'),
                'reason': LogValue.token('provider_key_rejected'),
                'providerCount': LogValue.count(rejectedKeys.length),
              }
            : {'phase': LogValue.token('retry_resumed')},
      );
    }
    _retryPaused = paused;
    if (allModels.isEmpty && freeTierUnknown && !otherProviderErrors) {
      // The refusal flag outlives a retried admission; only a settled attempt
      // without a pass may explain this failure as a refusal. Naming the
      // failure must never start an admission that does not exist yet.
      final admission = ref.exists(freeTierAdmissionProvider)
          ? ref.read(freeTierAdmissionProvider)
          : null;
      final refused =
          admission != null &&
          !admission.isLoading &&
          admission.hasValue &&
          admission.value == null &&
          ref.read(freeTierAdmissionRefusedProvider);
      state = state.copyWith(
        isLoading: false,
        error: AppErrorCode.providerFreeTierUnavailable,
        failure: refused
            ? ModelCatalogFailure.freeTierRefused
            : ModelCatalogFailure.freeTierUnknown,
      );
      return;
    }
    if (allModels.isEmpty && (errors.isNotEmpty || configuredCatalogs > 0)) {
      state = state.copyWith(
        isLoading: false,
        error: errors.isEmpty
            ? AppErrorCode.modelCatalogProviderErrors
            : errors.join('; '),
        failure: ModelCatalogFailure.providerErrors,
        providerErrorsReported: errors.isNotEmpty,
        // Named even beside other failures: the key needs the person anyway.
        rejectedKeyProvider: ApiProvider.values
            .where(rejectedKeys.contains)
            .firstOrNull,
        freeTierAppRejected:
            errors.isNotEmpty && appCredentialRejections == errors.length,
      );
      return;
    }

    if (allModels.isEmpty) {
      state = state.copyWith(
        isLoading: false,
        error: 'No API key configured',
        failure: ModelCatalogFailure.missingApiKey,
      );
      return;
    }

    // Sort by name
    allModels.sort((a, b) => a.name.compareTo(b.name));

    AppLogger.instance.event(
      LogEvents.modelCatalogLoadObserved,
      fields: {
        'modelCount': LogValue.count(allModels.length),
        'zdrCount': LogValue.count(
          allModels.where((model) => model.supportsZdr).length,
        ),
      },
    );

    // Overrides may have finished loading while providers were fetched.
    final latestOverrides = overrides();
    state = ModelsState(
      models: [
        for (final model in _admittedModels(allModels))
          model.withCapabilityOverrides(latestOverrides),
      ],
      lastFetched: DateTime.now(),
      isLoading: false,
      error: errors.isNotEmpty
          ? AppErrorCode.modelCatalogProviderErrors
          : freeTierUnknown
          ? AppErrorCode.providerFreeTierUnavailable
          : null,
      failure: errors.isNotEmpty
          ? ModelCatalogFailure.providerErrors
          : freeTierUnknown
          ? ModelCatalogFailure.freeTierUnknown
          : null,
      providerErrorsReported: errors.isNotEmpty,
      rejectedKeyProviders: Set.unmodifiable(rejectedKeys),
      openRouterCatalog: catalog,
    );
  }

  void clearModels() {
    state = const ModelsState();
  }
}

/// Whose access a catalog failure concerns, as a fixed log token.
enum _CatalogAccess {
  ownKey('own_key'),
  free('free'),
  subscription('subscription'),
  unknown('unknown');

  const _CatalogAccess(this.token);
  final String token;
}

final modelsNotifierProvider = NotifierProvider<ModelsNotifier, ModelsState>(
  ModelsNotifier.new,
);

/// The OpenRouter catalog from the last model load, for cross-referencing a
/// direct Google/OpenAI model to its OpenRouter entry
/// (`crossReference(ApiProviderType.google, 'gemini-3.8-flash')`). Empty
/// until OpenRouter (keyed or free tier) has been listed.
final openRouterCatalogIndexProvider = Provider<OpenRouterCatalogIndex>((ref) {
  return ref.watch(modelsNotifierProvider).openRouterCatalog ??
      OpenRouterCatalogIndex.empty;
});

/// Logs which source decided each capability flag.
///
/// Direct and self-hosted catalogs are small, so each model gets a trace line
/// naming the winning source per flag; the OpenRouter catalog is hundreds of
/// models whose flags are all provider-declared, so it only gets the summary.
void _logCapabilityResolution(
  ApiProviderType provider,
  List<UnifiedModel> models,
) {
  final sourceCounts = <CapabilitySource, int>{};
  for (final model in models) {
    final capabilities = model.capabilities;
    if (capabilities == null) continue;
    for (final decision in capabilities.effective.values) {
      sourceCounts[decision.source] = (sourceCounts[decision.source] ?? 0) + 1;
    }
    if (provider == ApiProviderType.openRouter) continue;
    CapabilityDecision decision(ModelCapability capability) =>
        capabilities.decisionFor(capability)!;
    AppLogger.instance.event(
      LogEvents.modelCapabilityResolutionTrace,
      fields: {
        'provider': LogValue.name(provider),
        'modelId': LogValue.token(model.id),
        'vision': LogValue.flag(decision(ModelCapability.vision).supported),
        'visionSource': LogValue.name(decision(ModelCapability.vision).source),
        'audio': LogValue.flag(decision(ModelCapability.audio).supported),
        'audioSource': LogValue.name(decision(ModelCapability.audio).source),
        'files': LogValue.flag(decision(ModelCapability.files).supported),
        'filesSource': LogValue.name(decision(ModelCapability.files).source),
        'tools': LogValue.flag(decision(ModelCapability.tools).supported),
        'toolsSource': LogValue.name(decision(ModelCapability.tools).source),
      },
    );
  }
  int count(CapabilitySource source) => sourceCounts[source] ?? 0;
  AppLogger.instance.event(
    LogEvents.modelCapabilityResolutionObserved,
    fields: {
      'provider': LogValue.name(provider),
      'modelCount': LogValue.count(models.length),
      'declaredCount': LogValue.count(count(CapabilitySource.providerDeclared)),
      'catalogCount': LogValue.count(count(CapabilitySource.openRouterCatalog)),
      'tableCount': LogValue.count(count(CapabilitySource.bundledTable)),
      'inheritedCount': LogValue.count(
        count(CapabilitySource.familyInheritance),
      ),
      'defaultCount': LogValue.count(count(CapabilitySource.providerDefault)),
      'learnedCount': LogValue.count(count(CapabilitySource.learnedRejection)),
      'userCount': LogValue.count(count(CapabilitySource.userOverride)),
    },
  );
}

/// Provider for all models (unfiltered)
final allModelsProvider = Provider<List<UnifiedModel>>((ref) {
  final state = ref.watch(modelsNotifierProvider);
  return state.models;
});

/// Provider for filtered models based on privacy settings
/// When ZDR is enabled, only shows models that support Zero Data Retention
final modelsProvider = Provider<List<UnifiedModel>>((ref) {
  final state = ref.watch(modelsNotifierProvider);
  final zdrEnabled = ref.watch(zdrEnabledProvider);

  if (!zdrEnabled) {
    // ZDR disabled - show all models
    return state.models;
  }

  // ZDR enabled - filter to only ZDR-compatible models
  final filtered = state.models.where((m) => m.supportsZdr).toList();

  AppLogger.instance.event(
    LogEvents.modelZdrFilterTrace,
    fields: {
      'visibleCount': LogValue.count(filtered.length),
      'modelCount': LogValue.count(state.models.length),
    },
  );

  return filtered;
});

/// Provider for selected model unique key (provider:id format)
final selectedModelKeyProvider =
    NotifierProvider<SelectedModelKeyNotifier, String?>(
      SelectedModelKeyNotifier.new,
    );

/// Selected model key, reset when the local-data identity changes.
class SelectedModelKeyNotifier extends Notifier<String?> {
  @override
  String? build() {
    ref.watch(localDataIdentityProvider);
    return null;
  }

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  String? get state => super.state;

  @override
  set state(String? value) => super.state = value;

  @override
  bool updateShouldNotify(String? previous, String? next) =>
      !identical(previous, next);
}

/// Provider for selected model details
final selectedModelProvider = Provider<UnifiedModel?>((ref) {
  final modelKey = ref.watch(selectedModelKeyProvider);
  if (modelKey == null) return null;

  final models = ref.watch(modelsProvider);

  // Distinguish "list still loading" from "key genuinely absent". At cold
  // start `modelsProvider` is briefly empty; resolving against it would emit a
  // scary "send will be blocked" warning and flash "Select model" in the UI
  // even though the saved key is valid and resolves a moment later once the
  // list populates. Defer quietly in that transient case.
  if (models.isEmpty) {
    AppLogger.instance.event(
      LogEvents.modelSelectionResolutionTrace,
      fields: {
        'phase': LogValue.token(
          ref.watch(modelsNotifierProvider).failure != null
              ? 'catalog_failed'
              : ref.watch(modelsNotifierProvider).isLoading
              ? 'catalog_loading'
              : 'catalog_empty',
        ),
        'modelId': LogValue.token(modelKey),
        'candidateCount': LogValue.count(0),
      },
    );
    return null;
  }

  for (final model in models) {
    if (model.uniqueKey == modelKey) return model;
  }

  // Belt-and-suspenders: try a case-insensitive match on the provider
  // segment (everything before the first colon). The model id after
  // the colon stays exact — those are server-defined identifiers we
  // shouldn't fuzz. This rescues stale prefs keys that pre-date the
  // current `ApiProviderType.name` casing, plus any harness/test code
  // that constructs the key with a lowercase provider guess.
  final colonIdx = modelKey.indexOf(':');
  if (colonIdx > 0) {
    final providerLower = modelKey.substring(0, colonIdx).toLowerCase();
    final tail = modelKey.substring(colonIdx + 1);
    for (final m in models) {
      if (m.provider.name.toLowerCase() == providerLower && m.id == tail) {
        AppLogger.instance.event(
          LogEvents.modelSelectionResolutionObserved,
          fields: {
            'phase': LogValue.token('case_insensitive_provider'),
            'modelId': LogValue.token(modelKey),
          },
        );
        return m;
      }
    }
  }

  final zdrEnabled = ref.read(zdrEnabledProvider);
  _closestModelKey(modelKey, models);
  AppLogger.instance.event(
    LogEvents.modelSelectionResolutionDegraded,
    fields: {
      'modelId': LogValue.token(modelKey),
      'candidateCount': LogValue.count(models.length),
      'zdrEnabled': LogValue.flag(zdrEnabled),
    },
  );
  return null;
});

/// Find the candidate `uniqueKey` whose suffix (after the first colon)
/// best matches the suffix of [target]. Used only to enrich the
/// resolver's failure-mode warning with a one-line hint about the
/// canonical key format the caller probably meant.
String? _closestModelKey(String target, List<UnifiedModel> models) {
  if (models.isEmpty) return null;
  final colon = target.indexOf(':');
  final targetTail = colon > 0
      ? target.substring(colon + 1).toLowerCase()
      : target.toLowerCase();
  String? best;
  for (final m in models) {
    if (m.id.toLowerCase() == targetTail) return m.uniqueKey;
    if (best == null && m.id.toLowerCase().contains(targetTail)) {
      best = m.uniqueKey;
    }
  }
  return best;
}

/// Provider for recent models with full model data
final recentModelsWithDataProvider = Provider<List<UnifiedModel>>((ref) {
  final recentKeys = ref.watch(recentModelsProvider);
  final allModels = ref.watch(modelsProvider);

  final modelsByKey = {for (final model in allModels) model.uniqueKey: model};
  return recentKeys
      .map((key) => modelsByKey[key])
      .whereType<UnifiedModel>()
      .toList();
});
