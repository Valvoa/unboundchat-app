// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../e2e/device_key_store.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'service_grant.dart';
import 'cloud_grant_failure.dart';

enum CloudCurrentPlan { free, paid, familyMember }

/// Public display state contains no bearer token or billing identity.
final class CloudPlanState {
  const CloudPlanState.free() : grant = null;
  const CloudPlanState.fromGrant(this.grant);
  final ServiceGrant? grant;

  // v1 grants contain no owner/member role. Do not infer a role from plan.
  CloudCurrentPlan get plan => grant?.limits['paid_writes'] == true
      ? CloudCurrentPlan.paid
      : CloudCurrentPlan.free;
  bool get alertsAllowed => grant?.limits['offline_alerts'] == true;
  Map<String, dynamic> get limits =>
      grant?.limits ??
      const {
        'storage_bytes': 268435456,
        'history_days': 7,
        'devices': 2,
        'servers': 1,
        'members': 1,
        'full_history': false,
        'offline_alerts': false,
        'paid_writes': false,
      };
}

/// One partition's grant. Uses the same non-migrating storage as device keys.
final class CloudGrantCache {
  CloudGrantCache({
    required this.key,
    FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
  }) : _storage = storage;
  final String key;
  final FlutterSecureStorage _storage;
  Future<void>? _pending;
  int _revision = 0;
  bool _hasValue = false;
  String? _value;

  Future<String?> read() =>
      _hasValue ? Future.value(_value) : _storage.read(key: key);

  Future<void> write(String? value) async {
    final previous = _pending;
    final done = Completer<void>();
    _pending = done.future;
    final revision = ++_revision;
    _hasValue = true;
    _value = value;
    try {
      // Secure storage cannot cancel a timed-out mutation. Keep physical writes
      // ordered, but skip superseded queued values and expose the latest intent.
      await previous;
      if (revision != _revision) return;
      if (value == null) {
        await _storage.delete(key: key);
      } else {
        await _storage.write(key: key, value: value);
      }
    } finally {
      done.complete();
    }
  }
}

/// A failed grant never holds a send hostage. Callers take [headers] without
/// awaiting network work; missing authority leaves relay Free admission intact.
final class CloudGrantSession {
  CloudGrantSession({
    required this.fetch,
    required this.deviceKey,
    required this.verifier,
    required this.cache,
    DateTime Function()? now,
    this.budget = const Duration(seconds: 45),
    this.onPlanChanged,
    this.acquisitionEnabled = true,
  }) : _now = now ?? DateTime.now;
  final Future<String> Function() fetch;
  final Future<String> Function() deviceKey;
  final CloudGrantVerifier verifier;
  final CloudGrantCache cache;
  final DateTime Function() _now;
  final Duration budget;
  final bool acquisitionEnabled;
  final Future<void> Function(CloudPlanState)? onPlanChanged;
  final _updates = StreamController<CloudPlanState>.broadcast(sync: true);
  ServiceGrant? _grant;
  String? _token;
  Timer? _timer;
  Timer? _expiry;
  Future<void>? _refresh;
  int _generation = 0;
  bool _active = true, _disposed = false;

  Stream<CloudPlanState> get changes => _updates.stream;
  CloudPlanState get current =>
      !_disposed && _grant != null && _grant!.expiresAt.isAfter(_now())
      ? CloudPlanState.fromGrant(_grant)
      : const CloudPlanState.free();

  Map<String, String> headers() => current.grant == null || _token == null
      ? const {}
      : {'X-Unbound-Service-Grant': _token!};

  Future<void> refresh() {
    if (_disposed || !acquisitionEnabled) return Future.value();
    if (_refresh != null) return _refresh!;
    _generation++;
    return _refresh = _load().whenComplete(() => _refresh = null);
  }

  /// A purchase must not reuse a refresh that started before the store changed.
  Future<void> refreshAfterStoreChange() async {
    await _refresh;
    await refresh();
  }

  Future<void> initialize() async {
    if (_disposed) return;
    AppLogger.instance.event(
      LogEvents.subscriptionCloudLifecycleObserved,
      fields: {'enabled': LogValue.flag(acquisitionEnabled && _active)},
    );
    if (!acquisitionEnabled) {
      _updates.add(current);
      return;
    }
    final generation = _generation;
    try {
      final token = await _storageWithinBudget(cache.read(), 'cache_read');
      if (token != null && !_disposed && generation == _generation) {
        final grant = await _storageWithinBudget(() async {
          return verifier.verifyForDisplay(
            token,
            deviceKey: await deviceKey(),
            now: _now(),
          );
        }(), 'cache_verify');
        if (!_disposed && generation == _generation) {
          _token = token;
          _grant = grant;
          _updates.add(current);
          _scheduleExpiry();
        }
      }
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.subscriptionCloudRefreshTimedOut
            : LogEvents.subscriptionCloudRefreshDegraded,
        fields: {
          'reason': LogValue.token('cache_read'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    }
    if (generation == _generation) await refresh();
  }

  Future<({String? token, ServiceGrant? grant, Object? error})>
  _acquire() async {
    try {
      final token = await fetch();
      final grant = await verifier.verifyForDisplay(
        token,
        deviceKey: await deviceKey(),
        now: _now(),
      );
      return (token: token, grant: grant, error: null);
      // log-hygiene: ignore _load reports acquisition errors; client/verifier failures carry their reporter.
    } on Object catch (error) {
      // A result keeps payload-bearing errors out of bounded's error logger.
      return (token: null, grant: null, error: error);
    }
  }

  Future<void> _load() async {
    _timer?.cancel();
    AppLogger.instance.event(LogEvents.subscriptionCloudRefreshStarted);
    final watch = Stopwatch()..start();
    try {
      final result = await _acquireWithinBudget();
      if (_disposed) return;
      if (result.error case final Object error) throw error;
      await _storageWithinBudget(cache.write(result.token), 'cache_write');
      if (_disposed) return;
      _generation++;
      _token = result.token;
      _grant = result.grant;
      await onPlanChanged?.call(current);
      if (_disposed) return;
      _updates.add(current);
      _scheduleExpiry();
      AppLogger.instance.event(
        LogEvents.subscriptionCloudRefreshOk,
        fields: {
          'plan': LogValue.name(current.plan),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      _generation++;
      final retain =
          error is! CloudGrantRevoked &&
          _grant != null &&
          _grant!.expiresAt.isAfter(_now());
      if (!retain) {
        _expiry?.cancel();
        _token = null;
        _grant = null;
      }
      if (error is! CloudGrantFailureReported || error is CloudGrantRevoked) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.subscriptionCloudRefreshTimedOut
              : LogEvents.subscriptionCloudRefreshDegraded,
          fields: {
            'reason': LogValue.token(
              error is CloudGrantRevoked
                  ? 'revoked'
                  : error is TimeoutException
                  ? 'timeout'
                  : 'unavailable',
            ),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is CloudGrantRevoked
                  ? AppErrorCode.cloudGrantRevoked
                  : AppErrorCode.asyncReadFailed,
            ),
            'retained': LogValue.flag(retain),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
      if (!_disposed) {
        _updates.add(current);
        if (!retain) await _clearCache();
      }
    } finally {
      if (!_disposed && _active) _schedule();
    }
  }

  Future<({String? token, ServiceGrant? grant, Object? error})>
  _acquireWithinBudget() async {
    try {
      return await bounded(
        _acquire(),
        within: budget,
        onTimeout: LogEvents.subscriptionCloudRefreshTimedOut,
        fields: {
          'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
          'errorRuntimeType': LogValue.errorType(TimeoutException('cloud')),
        },
      );
    } on TimeoutException {
      // bounded owns this unknown outcome; _load preserves valid authority.
      throw CloudGrantOperationTimeout();
    }
  }

  Future<T> _storageWithinBudget<T>(Future<T> operation, String reason) =>
      bounded(
        operation,
        within: budget,
        onTimeout: LogEvents.subscriptionCloudRefreshTimedOut,
        reportError: (error, elapsed) => AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.subscriptionCloudRefreshTimedOut
              : LogEvents.subscriptionCloudRefreshDegraded,
          fields: {
            'reason': LogValue.token(reason),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.secureStorageFailureUnclassified,
            ),
            'elapsedMs': LogValue.elapsed(elapsed),
          },
        ),
      );

  Future<void> _clearCache() async {
    try {
      await _storageWithinBudget(cache.write(null), 'cache_clear');
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.subscriptionCloudRefreshTimedOut
            : LogEvents.subscriptionCloudRefreshDegraded,
        fields: {
          'reason': LogValue.token('cache_clear'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.secureStorageFailureUnclassified,
          ),
        },
      );
    }
  }

  void _schedule() {
    final delay =
        _grant?.expiresAt
            .subtract(const Duration(minutes: 1))
            .difference(_now()) ??
        const Duration(minutes: 1);
    _timer = Timer(
      delay > Duration.zero ? delay : const Duration(seconds: 15),
      () => unawaited(refresh()),
    );
  }

  void _scheduleExpiry() {
    _expiry?.cancel();
    if (_grant == null) return;
    final delay = _grant!.expiresAt.difference(_now());
    _expiry = Timer(delay > Duration.zero ? delay : Duration.zero, () {
      _token = null;
      _grant = null;
      if (_disposed) return;
      _updates.add(current);
      AppLogger.instance.event(
        LogEvents.subscriptionCloudRefreshDegraded,
        fields: {
          'reason': LogValue.token('expired'),
          'errorRuntimeType': LogValue.errorType(StateError('cloud_expired')),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    });
  }

  void setActive(bool value) {
    if (_disposed || value == _active) return;
    _active = value;
    _timer?.cancel();
    AppLogger.instance.event(
      LogEvents.subscriptionCloudLifecycleObserved,
      fields: {'enabled': LogValue.flag(value)},
    );
    if (value && acquisitionEnabled) unawaited(refresh());
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _expiry?.cancel();
    _token = null;
    _grant = null;
    unawaited(_updates.close());
  }
}
