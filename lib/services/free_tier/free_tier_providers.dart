// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/config/app_config.dart';
import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../core/storage/shared_secure_storage.dart';
import '../../shared/providers/connectivity_provider.dart';
import '../analytics/analytics_providers.dart';
import '../api/openrouter_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../subscription/subscription_providers.dart';
import 'free_tier_service.dart';
import 'agent_free_tier_provider.dart';

export 'agent_free_tier_provider.dart';

export 'free_tier_service.dart' show FreeTierAvailability;

const _analyticsDeviceIdPreferenceKey = 'analytics_device_id';
const _freeTierAdmissionStorageKey =
    'unboundchat.free_tier.install_admission.v1';
const _freeTierAdmissionDeviceStorageKey =
    'unboundchat.free_tier.install_admission_device.v1';
const _freeTierAdmissionNonceStorageKey =
    'unboundchat.free_tier.install_admission_nonce.v1';
const _freeTierAdmissionPattern = r'^[A-Za-z0-9_-]{43}$';
const _freeTierAdmissionNoncePattern =
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';

abstract interface class FreeTierAdmissionStorage {
  Future<String?> read({required String key});

  Future<void> write({required String key, required String? value});

  Future<void> delete({required String key});
}

class _PlatformFreeTierAdmissionStorage implements FreeTierAdmissionStorage {
  const _PlatformFreeTierAdmissionStorage();

  static const _storage = SharedSecureStorage.standard;

  @override
  Future<String?> read({required String key}) => _storage.read(key: key);

  @override
  Future<void> write({required String key, required String? value}) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete({required String key}) => _storage.delete(key: key);
}

typedef FreeTierAdmissionIssuer =
    Future<String> Function({required String deviceId, required String nonce});

/// Time budgets for free-tier admission storage, issuance, the full provider
/// chain, and retry scheduling so every fail-closed stage remains bounded.
class FreeTierAdmissionPolicy {
  const FreeTierAdmissionPolicy({
    this.storageTimeout = InteractionBudgets.storage,
    this.networkTimeout = InteractionBudgets.network,
    this.providerTimeout = InteractionBudgets.network,
    this.retryAfter = InteractionBudgets.retryAfter,
    this.refusalRetryAfter = InteractionBudgets.admissionRefusalRetryAfter,
  });

  final Duration storageTimeout;
  final Duration networkTimeout;
  final Duration providerTimeout;
  final Duration retryAfter;

  /// Retry delay after the server definitely refused admission (HTTP 429).
  final Duration refusalRetryAfter;
}

final freeTierAdmissionStorageProvider = Provider<FreeTierAdmissionStorage>(
  (_) => const _PlatformFreeTierAdmissionStorage(),
);

final freeTierAdmissionIssuerProvider = Provider<FreeTierAdmissionIssuer>((
  ref,
) {
  final factory = ref.watch(httpClientFactoryProvider);
  return ({required deviceId, required nonce}) => FreeTierService(
    httpClientFactory: factory,
    deviceId: deviceId,
  ).issueAdmission(nonce: nonce);
});

final freeTierAdmissionPolicyProvider = Provider<FreeTierAdmissionPolicy>(
  (_) => const FreeTierAdmissionPolicy(),
);

/// Stable UUID shared by analytics and the free-tier proxy.
final freeTierDeviceIdProvider = FutureProvider<String>((ref) async {
  final analyticsDeviceId = ref.watch(analyticsServiceProvider).deviceId;
  if (analyticsDeviceId != null &&
      Uuid.isValidUUID(fromString: analyticsDeviceId)) {
    return analyticsDeviceId;
  }

  try {
    final preferences = await SharedPreferences.getInstance();
    final persistedId = preferences.getString(_analyticsDeviceIdPreferenceKey);
    if (persistedId != null && Uuid.isValidUUID(fromString: persistedId)) {
      return persistedId;
    }

    final generatedId = const Uuid().v4();
    final persisted = await preferences.setString(
      _analyticsDeviceIdPreferenceKey,
      generatedId,
    );
    if (!persisted) {
      AppLogger.instance.event(
        LogEvents.authFreeTierDeviceIdDegraded,
        fields: {'action': LogValue.token('persist')},
      );
    }
    return generatedId;
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.authFreeTierDeviceIdFailed,
      fields: {'action': LogValue.token('load')},
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: true,
    );
    return const Uuid().v4();
  }
});

/// Provider for the FreeTierService instance.
/// Depends on the device ID from AnalyticsService.
final freeTierServiceProvider = FutureProvider<FreeTierService?>((ref) async {
  if (!AppConfig.kServerFreeTierEnabled) return null;
  final admissionToken = await ref.watch(freeTierAdmissionProvider.future);
  if (admissionToken == null) return null;
  // A successful admission already resolved the bounded device-ID stage, so
  // this cached read cannot strand the status chain ahead of the guard.
  final deviceId = await ref.watch(freeTierDeviceIdProvider.future);
  return FreeTierService(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    deviceId: deviceId,
    admissionToken: admissionToken,
  );
});

/// Opaque server-issued installation capability, encrypted at rest.
///
/// A null result is the fail-closed, retryable state: consumers translate it
/// to unknown free-tier availability instead of propagating an exception.
final freeTierAdmissionProvider = FutureProvider<String?>((ref) async {
  if (!AppConfig.kServerFreeTierEnabled) return null;
  AppLogger.instance.event(
    LogEvents.authFreeTierAdmissionTrace,
    fields: {'state': LogValue.token('loading')},
  );
  var disposed = false;
  Timer? retryTimer;
  ref.onDispose(() {
    disposed = true;
    retryTimer?.cancel();
  });
  var retryAfter = const Duration(seconds: 30);
  var refusalRetryAfter = InteractionBudgets.admissionRefusalRetryAfter;

  try {
    final storage = ref.watch(freeTierAdmissionStorageProvider);
    final issueAdmission = ref.watch(freeTierAdmissionIssuerProvider);
    final policy = ref.watch(freeTierAdmissionPolicyProvider);
    retryAfter = policy.retryAfter;
    refusalRetryAfter = policy.refusalRetryAfter;
    final result = await _loadFreeTierAdmission(
      ref: ref,
      storage: storage,
      issueAdmission: issueAdmission,
      policy: policy,
    ).timeout(policy.providerTimeout);
    _recordAdmissionRefusal(ref, refused: false);
    AppLogger.instance.event(
      LogEvents.authFreeTierAdmissionTrace,
      fields: {
        'state': LogValue.token('ready'),
        'source': LogValue.token(result.wasCached ? 'cached' : 'issued'),
      },
    );
    return result.token;
  } catch (error) {
    final stage = switch (error) {
      TimeoutException() => 'timeout',
      _FreeTierAdmissionFailure(:final stage) => stage.logName,
      _ => 'network',
    };
    final causeType = switch (error) {
      _FreeTierAdmissionFailure(:final causeType) => causeType,
      _ => error.runtimeType,
    };
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.authFreeTierAdmissionTimedOut
          : LogEvents.authFreeTierAdmissionDegraded,
      fields: {
        'stage': LogValue.token(stage),
        if (causeType != null) 'causeType': LogValue.errorType(error),
      },
      error: error,
    );
    final refused =
        error is _FreeTierAdmissionFailure &&
        error.stage == _FreeTierAdmissionStage.refused;
    _recordAdmissionRefusal(ref, refused: refused);
    if (disposed) return null;
    retryTimer = Timer(
      refused ? refusalRetryAfter : retryAfter,
      ref.invalidateSelf,
    );
    return null;
  }
});

/// Whether the latest admission attempt was definitely refused by the server
/// (HTTP 429), as opposed to a network, timeout or storage failure.
///
/// [freeTierAdmissionProvider] still yields null for a refusal; this state
/// lets the layer above explain it without inspecting exception types.
final freeTierAdmissionRefusedProvider =
    NotifierProvider<FreeTierAdmissionRefusal, bool>(
      FreeTierAdmissionRefusal.new,
    );

/// Read-only outside this library: only the admission outcome updates it.
class FreeTierAdmissionRefusal extends Notifier<bool> {
  @override
  bool build() => false;

  void _record(bool refused) => state = refused;
}

void _recordAdmissionRefusal(Ref ref, {required bool refused}) {
  if (!ref.mounted) return;
  ref.read(freeTierAdmissionRefusedProvider.notifier)._record(refused);
}

enum _FreeTierAdmissionStage {
  storageRead('storage_read'),
  storageWrite('storage_write'),
  network('network'),
  refused('refused');

  const _FreeTierAdmissionStage(this.logName);

  final String logName;
}

class _FreeTierAdmissionFailure with LoggableError implements Exception {
  const _FreeTierAdmissionFailure(this.stage, {this.causeType});

  final _FreeTierAdmissionStage stage;
  final Type? causeType;

  @override
  String get errorCode => switch (stage) {
    _FreeTierAdmissionStage.storageRead =>
      AppErrorCode.providerFreeTierUnavailable,
    _FreeTierAdmissionStage.storageWrite =>
      AppErrorCode.providerFreeTierUnavailable,
    _FreeTierAdmissionStage.network => AppErrorCode.providerFreeTierUnavailable,
    _FreeTierAdmissionStage.refused => AppErrorCode.providerFreeTierUnavailable,
  };

  @override
  Map<String, LogValue> get fields => {'admissionStage': LogValue.name(stage)};
}

class _FreeTierAdmissionResult {
  const _FreeTierAdmissionResult({
    required this.token,
    required this.wasCached,
  });

  final String token;
  final bool wasCached;
}

Future<T> _runAdmissionStage<T>({
  required _FreeTierAdmissionStage stage,
  required Duration timeout,
  required Future<T> Function() operation,
}) async {
  try {
    return await operation().timeout(timeout);
  } on TimeoutException {
    rethrow;
  } catch (error) {
    final refused =
        stage == _FreeTierAdmissionStage.network &&
        error is DioException &&
        error.response?.statusCode == 429;
    throw _FreeTierAdmissionFailure(
      refused ? _FreeTierAdmissionStage.refused : stage,
      causeType: error.runtimeType,
    );
  }
}

Future<_FreeTierAdmissionResult> _loadFreeTierAdmission({
  required Ref ref,
  required FreeTierAdmissionStorage storage,
  required FreeTierAdmissionIssuer issueAdmission,
  required FreeTierAdmissionPolicy policy,
}) async {
  final deviceId = await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageRead,
    timeout: policy.storageTimeout,
    operation: () => ref.watch(freeTierDeviceIdProvider.future),
  );
  final existing = await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageRead,
    timeout: policy.storageTimeout,
    operation: () => storage.read(key: _freeTierAdmissionStorageKey),
  );
  final existingDeviceId = await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageRead,
    timeout: policy.storageTimeout,
    operation: () => storage.read(key: _freeTierAdmissionDeviceStorageKey),
  );
  if (existing != null &&
      existingDeviceId == deviceId &&
      RegExp(_freeTierAdmissionPattern).hasMatch(existing)) {
    return _FreeTierAdmissionResult(token: existing, wasCached: true);
  }

  var nonce = await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageRead,
    timeout: policy.storageTimeout,
    operation: () => storage.read(key: _freeTierAdmissionNonceStorageKey),
  );
  if (nonce == null ||
      !RegExp(
        _freeTierAdmissionNoncePattern,
        caseSensitive: false,
      ).hasMatch(nonce)) {
    nonce = const Uuid().v4();
    await _runAdmissionStage(
      stage: _FreeTierAdmissionStage.storageWrite,
      timeout: policy.storageTimeout,
      operation: () =>
          storage.write(key: _freeTierAdmissionNonceStorageKey, value: nonce),
    );
  }
  final token = await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.network,
    timeout: policy.networkTimeout,
    operation: () => issueAdmission(deviceId: deviceId, nonce: nonce!),
  );
  await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageWrite,
    timeout: policy.storageTimeout,
    operation: () =>
        storage.write(key: _freeTierAdmissionStorageKey, value: token),
  );
  await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageWrite,
    timeout: policy.storageTimeout,
    operation: () =>
        storage.write(key: _freeTierAdmissionDeviceStorageKey, value: deviceId),
  );
  await _runAdmissionStage(
    stage: _FreeTierAdmissionStage.storageWrite,
    timeout: policy.storageTimeout,
    operation: () => storage.delete(key: _freeTierAdmissionNonceStorageKey),
  );
  return _FreeTierAdmissionResult(token: token, wasCached: false);
}

/// Retry state survives invalidation of the failed read, but is container-local.
final freeTierRetryBackoffProvider =
    Provider.family<FreeTierRetryBackoff, String>(
      (_, _) => FreeTierRetryBackoff(),
    );

/// Slow down repeated unknown results without caching a network fault forever.
class FreeTierRetryBackoff {
  static const _delays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 60),
    Duration(minutes: 5),
  ];
  int _step = 0;

  /// A confirmed answer gives the next outage a short first retry again.
  void reset() => _step = 0;

  /// Bind before the first await. A paused, invalidated build can still
  /// report mounted until the next build replaces its Ref.
  void Function() retryForBuild(
    Ref ref, {
    required String phase,
    void Function()? retry,
  }) {
    var disposed = false;
    Timer? timer;
    ref.onDispose(() {
      disposed = true;
      timer?.cancel();
    });
    return () {
      if (disposed) return;
      final delay = _delays[_step];
      if (_step < _delays.length - 1) _step++;
      AppLogger.instance.event(
        LogEvents.authFreeTierRetryDegraded,
        fields: {
          'phase': LogValue.token(phase),
          'retryAfterSeconds': LogValue.count(delay.inSeconds),
        },
      );
      timer = Timer(delay, () {
        if (!ref.read(isOnlineProvider)) return;
        AppLogger.instance.event(
          LogEvents.authFreeTierRetryStarted,
          fields: {'phase': LogValue.token(phase)},
        );
        (retry ?? ref.invalidateSelf)();
      });
    };
  }
}

/// Known quota stays cached until a message or manual refresh invalidates it.
/// Unknown reads retry with backoff; Apple BYOK never starts a server read.
final freeTierStatusProvider = FutureProvider<FreeTierStatus>((ref) async {
  if (!AppConfig.kServerFreeTierEnabled) {
    return FreeTierStatus.unavailable();
  }
  final backoff = ref.watch(freeTierRetryBackoffProvider('status'));
  final scheduleRetry = backoff.retryForBuild(ref, phase: 'status');
  FreeTierStatus? settledStatus;
  ref.listen<bool>(isOnlineProvider, (previous, online) {
    if (previous == false &&
        online &&
        settledStatus?.availability == FreeTierAvailability.unknown) {
      backoff.reset();
      ref.invalidate(freeTierAdmissionProvider);
      ref.invalidateSelf();
    }
  });
  var admissionNotReady = false;
  FreeTierStatus status;
  try {
    status = await bounded(
      Future<FreeTierStatus>.sync(() async {
        final service = await ref.watch(freeTierServiceProvider.future);
        if (service == null) {
          admissionNotReady = true;
          return FreeTierStatus.unknown();
        }
        return service.getStatus();
      }),
      within: const Duration(seconds: 20),
      onTimeout: LogEvents.authFreeTierStatusTimedOut,
    );
    // log-hygiene: ignore bounded reports the status read failure.
  } catch (error) {
    status = error is TimeoutException
        ? FreeTierStatus.timedOut()
        : FreeTierStatus.unknown();
  }
  if (!ref.mounted) return status;
  settledStatus = status;
  // Admission owns its retry and rebuilds this chain when it changes. A
  // second timer would only re-read its cached null capability.
  if (admissionNotReady) return status;
  if (status.availability == FreeTierAvailability.unknown) {
    scheduleRetry();
  } else {
    backoff.reset();
  }
  return status;
});

/// Fetches the filtered model list available in free tier.
final freeTierModelsProvider = FutureProvider<List<OpenRouterModel>>((
  ref,
) async {
  if (!AppConfig.kServerFreeTierEnabled) {
    return const <OpenRouterModel>[];
  }
  final service = await ref.watch(freeTierServiceProvider.future);
  if (service == null) return const <OpenRouterModel>[];
  return service.getModels();
});

/// Whether the app is currently in free tier mode:
/// no API keys configured AND free tier not yet exhausted.
/// Always false on Apple platforms — there is no server-proxied free tier.
final isFreeTierModeProvider = FutureProvider<bool>((ref) async {
  if (!AppConfig.kServerFreeTierEnabled) return false;

  final hasApiKey = await ref.watch(hasAnyApiKeyProvider.future);
  if (hasApiKey) return false;

  if (await watchFreeTierAgentAdded(ref)) return false;

  final status = await ref.watch(freeTierStatusProvider.future);
  return status.availability == FreeTierAvailability.available &&
      status.hasMessagesRemaining;
});

/// Whether free-tier quota and upsell framing may be shown to the user.
final freeTierQuotaPresentationProvider = FutureProvider<bool>((ref) async {
  final proAccess = ref.watch(
    entitlementAccessProvider.select((state) => state.pro),
  );
  if (proAccess == EntitlementDecision.granted) return false;

  // The server-backed quota is authoritative for this route even when cloud
  // subscription verification is unavailable (including signed-out desktop).
  final mayPresent = await ref.watch(
    isFreeTierModeProvider.selectAsync((mode) => mode),
  );
  traceFreeTierStatus(
    'quota_presentation',
    proAccess: proAccess,
    visible: mayPresent,
    agentAdded:
        ref.exists(freeTierAgentAddedProvider) &&
        ref.read(freeTierAgentAddedProvider).asData?.value == true,
  );
  return mayPresent;
});

/// Current server-backed free-tier availability, including unknown status.
final freeTierAvailabilityProvider = FutureProvider<FreeTierAvailability>((
  ref,
) async {
  if (!AppConfig.kServerFreeTierEnabled) {
    return FreeTierAvailability.unavailable;
  }
  final status = await ref.watch(freeTierStatusProvider.future);
  return status.availability;
});

/// Whether the user can send messages at all:
/// either has an API key OR has free tier messages remaining.
/// On Apple platforms this is true only if the user has configured at
/// least one API key.
final canSendMessagesProvider = FutureProvider<bool>((ref) async {
  final hasApiKey = await ref.watch(hasAnyApiKeyProvider.future);
  if (hasApiKey) return true;

  if (!AppConfig.kServerFreeTierEnabled) return false;

  final status = await ref.watch(freeTierStatusProvider.future);
  return status.availability == FreeTierAvailability.available &&
      status.hasMessagesRemaining;
});
