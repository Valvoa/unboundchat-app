// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show SocketException;

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../platform/linux_bus_clients.dart';

/// Battery state information for sync optimization
class BatteryInfo {
  /// Battery level (0-100), null if unavailable (e.g., desktop without battery)
  final int? level;

  /// Whether device is currently charging
  final bool isCharging;

  /// Whether battery saver mode is enabled (Android/iOS only)
  final bool isBatterySaverEnabled;

  /// Whether battery info is available on this device
  final bool isAvailable;

  const BatteryInfo({
    this.level,
    this.isCharging = false,
    this.isBatterySaverEnabled = false,
    this.isAvailable = true,
  });

  /// Check if we should reduce sync aggressiveness
  ///
  /// Returns true when:
  /// - Battery is below 20% and not charging
  /// - Battery saver mode is enabled
  bool get shouldReduceSyncAggressiveness {
    if (!isAvailable) return false;

    // If charging, don't reduce aggressiveness
    if (isCharging) return false;

    // Battery saver mode is explicit user intent to save battery
    if (isBatterySaverEnabled) return true;

    // Low battery threshold
    if (level != null && level! < 20) return true;

    return false;
  }

  /// Debug string explaining why sync aggressiveness should/shouldn't be reduced
  String get syncAggressivenessReason {
    if (!isAvailable) return 'battery not available';
    if (isCharging) return 'charging ($level%)';
    if (isBatterySaverEnabled) return 'battery saver ON ($level%)';
    if (level != null && level! < 20) return 'low battery ($level%)';
    return 'normal ($level%)';
  }

  /// Check if we should skip attachment sync entirely
  ///
  /// Returns true when:
  /// - Battery is below 10% and not charging
  /// - Battery saver mode is enabled
  bool get shouldSkipAttachmentSync {
    if (!isAvailable) return false;
    if (isCharging) return false;
    if (isBatterySaverEnabled) return true;
    if (level != null && level! < 10) return true;
    return false;
  }

  @override
  String toString() =>
      'BatteryInfo(level: $level%, charging: $isCharging, '
      'saver: $isBatterySaverEnabled, available: $isAvailable)';
}

/// Why this device is expected to have no battery information.
enum _Absence {
  /// Linux without UPower or without a system bus.
  service,

  /// The system answers that it has no battery, or none it can read.
  battery,
}

/// One subscription to battery changes and the bus client behind it.
class _BatteryWatch {
  final clients = LinuxBusClients();
  late final Zone zone;
  StreamSubscription<BatteryState>? subscription;
}

/// Service for monitoring battery state
class BatteryService with WidgetsBindingObserver {
  final Battery _battery;
  BatteryInfo _lastKnownInfo = const BatteryInfo(isAvailable: false);
  _BatteryWatch? _watch;
  bool _initialized = false;
  bool _suspended = false;
  bool _disposed = false;

  /// What the last query found missing; null after an answer or a failure.
  _Absence? _absence;
  bool _absenceReported = false;
  Timer? _refreshTimer;
  WidgetsBinding? _binding;
  Future<void>? _refresh;
  Future<void>? _initialization;
  int _generation = 0;
  final _updates = StreamController<BatteryInfo>.broadcast();

  BatteryService({Battery? battery}) : _battery = battery ?? Battery();

  static final Set<BatteryService> _listening = {};

  /// The engine is about to be retired. Its charging subscription owns a
  /// native broadcast receiver that only a Dart cancel unregisters; a retired
  /// engine used to leak one per engine into the process.
  static void suspendForEngineRetirement() {
    for (final service in _listening.toList()) {
      service._suspend();
    }
  }

  /// The retirement lost to new work and the engine stays: listen again.
  static void resumeAfterEngineReattach() {
    for (final service in _listening.toList()) {
      service._resume();
    }
  }

  /// Get the last known battery info (fast, doesn't query hardware)
  BatteryInfo get lastKnownInfo => _lastKnownInfo;

  /// Current snapshot followed by hardware refreshes, including level-only changes.
  Stream<BatteryInfo> get changes => Stream.multi((controller) {
    final subscription = _updates.stream.listen(
      controller.add,
      onDone: controller.close,
    );
    controller.add(_lastKnownInfo);
    // This subscription owns only an in-memory feed, with no async teardown.
    controller.onCancel = () {
      unawaited(subscription.cancel());
    };
  });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_suspended && !_disposed) {
      unawaited(_updateBatteryInfo());
    }
  }

  /// Initialize battery monitoring
  Future<void> initialize() {
    if (_initialized || _disposed) return Future.value();
    return _initialization ??= _initialize();
  }

  Future<void> _initialize() async {
    try {
      // Check if battery is available (desktop PCs might not have one)
      await _updateBatteryInfo();

      if (_disposed) return;
      _binding = WidgetsBinding.instance;
      _binding!.addObserver(this);
      _listen();

      _initialized = true;
      if (_absence != null) _absenceReported = true;
      AppLogger.instance.event(
        LogEvents.performanceBatteryInitializationObserved,
        fields: {
          'available': LogValue.flag(_lastKnownInfo.isAvailable),
          if (_absence case final absence?)
            'reason': LogValue.token(
              absence == _Absence.service ? 'service_absent' : 'no_battery',
            ),
          if (_lastKnownInfo.level case final level?)
            'level': LogValue.number(level),
          'charging': LogValue.flag(_lastKnownInfo.isCharging),
          'batterySaver': LogValue.flag(_lastKnownInfo.isBatterySaverEnabled),
        },
      );
    } catch (e) {
      _binding?.removeObserver(this);
      _refreshTimer?.cancel();
      _refreshTimer = null;
      // Battery not available on this device (common on desktops)
      _lastKnownInfo = const BatteryInfo(isAvailable: false);
      _listening.remove(this);
      _endWatch(LogValue.token('subscription_cleanup'));
      _initialized = true;
      AppLogger.instance.event(
        LogEvents.performanceBatteryInitializationObserved,
        fields: {'available': LogValue.flag(false)},
        error: e,
      );
    }
  }

  void _listen() {
    // Without the service only the poll runs; it subscribes once one answers.
    if (_absence != _Absence.service) _subscribe();
    _refreshTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(_updateBatteryInfo());
    });
    _listening.add(this);
  }

  /// Listens for battery state changes, in a zone this service owns.
  ///
  /// The Linux plugin connects in an unawaited `onListen`, so a failed connect
  /// never reaches the stream: it escapes into the listening zone. Such a
  /// subscription is dead; the next answered poll opens a new one.
  void _subscribe() {
    final watch = _watch = _BatteryWatch();
    runZonedGuarded(
      () {
        watch.zone = Zone.current;
        watch.subscription = watch.clients
            .batteryChanges(_battery)
            .listen(
              (_) => _updateBatteryInfo(),
              // log-hygiene: ignore silent only for an absence already reported
              onError: _reportStreamFailure,
            );
      },
      (error, stackTrace) {
        _reportStreamFailure(error, stackTrace);
        if (!identical(watch, _watch)) return;
        if (isLinuxBusMissing(error)) watch.clients.abandon();
        _endWatch(LogValue.token('subscription_cleanup'));
      },
    );
  }

  /// Cancels the current watch, then closes its bus client: the Linux plugin
  /// does not hear of the cancel. The cancel message leaves before this returns.
  /// With a [phase], a cancel that never finishes is reported under it.
  void _endWatch([LogValue? phase]) {
    final watch = _watch;
    if (watch == null) return;
    _watch = null;
    // In the zone of the watch, which also owns what a late connect leaks.
    watch.zone.run(() {
      if (watch.subscription case final subscription?) {
        if (phase == null) {
          unawaited(subscription.cancel());
        } else {
          runDetachedAction(
            event: LogEvents.performanceBatteryStateStreamDegraded,
            within: InteractionBudgets.storage,
            fields: {'phase': phase},
            action: subscription.cancel,
          );
        }
      }
      watch.clients.close(LogEvents.performanceBatteryStateStreamDegraded);
    });
  }

  void _reportStreamFailure(Object error, StackTrace stackTrace) {
    if (isLinuxServiceAbsent(error)) {
      _reportAbsence(_Absence.service);
      return;
    }
    AppLogger.instance.event(
      LogEvents.performanceBatteryStateStreamDegraded,
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// An absence is expected, so it is one quiet event per start. Before
  /// [initialize] ends, its own event carries the reason.
  void _reportAbsence(_Absence absence) {
    if (!_initialized || _absenceReported) return;
    _absenceReported = true;
    AppLogger.instance.event(
      LogEvents.performanceBatteryStateObserved,
      fields: {
        'reason': LogValue.token(
          absence == _Absence.service ? 'service_absent' : 'no_battery',
        ),
      },
    );
  }

  void _suspend() {
    if (_refreshTimer == null) return;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _suspended = true;
    _generation++;
    _refresh = null;
    // The cancel message leaves now, ahead of the retirement reply.
    _endWatch(LogValue.token('engine_retirement'));
  }

  void _resume() {
    if (!_suspended || _watch != null) return;
    _suspended = false;
    _listen();
    runDetachedAction(
      event: LogEvents.performanceBatteryInfoUpdateDegraded,
      within: InteractionBudgets.storage,
      action: _updateBatteryInfo,
    );
  }

  /// Update battery info from hardware
  Future<void> _updateBatteryInfo() {
    if (_disposed || _suspended) return Future.value();
    // State events, resume and polling may arrive together. Share one query.
    final active = _refresh;
    if (active != null) return active;
    late final Future<void> refresh;
    refresh = _queryBatteryInfo(_generation).whenComplete(() {
      if (identical(_refresh, refresh)) _refresh = null;
    });
    return _refresh = refresh;
  }

  /// Runs one platform [query] with a deadline, in a zone this service owns.
  ///
  /// On Linux without a system D-Bus the plugin leaks its failed connect as an
  /// unhandled error in the calling zone, and the query never completes. The
  /// first failure in this zone, leaked or not, fails the query, which
  /// [_queryBatteryInfo] reports; a later one is reported here. None reaches
  /// the caller's zone. The deadline settles the query itself, so a failure
  /// that arrives after it is a later one and is still reported. However the
  /// query ends, the bus clients it opened are closed.
  Future<T> _platformQuery<T>(
    Future<T> Function(LinuxBusClients clients) query,
  ) {
    final clients = LinuxBusClients();
    final result = Completer<T>();
    final deadline = Timer(InteractionBudgets.storage, () {
      if (result.isCompleted) return;
      result.completeError(
        TimeoutException(
          'Battery query not completed',
          InteractionBudgets.storage,
        ),
      );
    });
    unawaited(
      runZonedGuarded(
        () async {
          final value = await query(clients);
          if (result.isCompleted) return;
          deadline.cancel();
          result.complete(value);
        },
        (error, stackTrace) {
          if (!result.isCompleted) {
            deadline.cancel();
            result.completeError(error, stackTrace);
            return;
          }
          AppLogger.instance.event(
            LogEvents.performanceBatteryInfoUpdateDegraded,
            fields: failureReasonFields(
              error,
              fallbackCode: AppErrorCode.boundedOperationFailed,
            ),
            error: error,
            stackTrace: stackTrace,
          );
        },
      ),
    );
    return result.future
        .onError<SocketException>((error, stackTrace) {
          clients.abandon();
          Error.throwWithStackTrace(error, stackTrace);
        }, test: isLinuxBusMissing)
        .whenComplete(
          () => clients.close(LogEvents.performanceBatteryInfoUpdateDegraded),
        );
  }

  /// The battery level, or null when the system answers that it has no battery.
  Future<int?> _queryLevel() async {
    try {
      return await _platformQuery((bus) => bus.batteryLevel(_battery));
    } on PlatformException {
      if (defaultTargetPlatform != TargetPlatform.windows) rethrow;
      // The Windows plugin refuses a level both when GetSystemPowerStatus
      // fails and when that call reports no readable battery. The saver query
      // is the same call without the battery test: it fails in the first case,
      // and that failure is the one to report.
      await _platformQuery((_) => _battery.isInBatterySaveMode);
      return null;
    }
  }

  /// Publishes that no battery information is available.
  void _publishUnavailable(_Absence? absence) {
    _absence = absence;
    if (absence != null) _reportAbsence(absence);
    _lastKnownInfo = const BatteryInfo(isAvailable: false);
    _updates.add(_lastKnownInfo);
  }

  Future<void> _queryBatteryInfo(int generation) async {
    try {
      final level = await _queryLevel();
      if (level == null) {
        if (_disposed || _suspended || generation != _generation) return;
        // The service answered: a battery inserted later signals a change.
        if (_refreshTimer != null && _watch == null) _subscribe();
        _publishUnavailable(_Absence.battery);
        return;
      }
      final state = await _platformQuery((bus) => bus.batteryState(_battery));

      // Battery saver mode only available on mobile
      bool isBatterySaver = false;
      if (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS) {
        try {
          isBatterySaver = await _platformQuery(
            (_) => _battery.isInBatterySaveMode,
          );
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.performanceBatterySaverQueryTrace,
            error: error,
            stackTrace: stackTrace,
          );
          // Not all devices support the battery-saver API.
        }
      }

      if (_disposed || _suspended || generation != _generation) return;
      _absence = null;
      if (_refreshTimer != null && _watch == null) _subscribe();
      final previousInfo = _lastKnownInfo;
      _lastKnownInfo = BatteryInfo(
        level: level,
        isCharging:
            state == BatteryState.charging ||
            state == BatteryState.full ||
            state == BatteryState.connectedNotCharging,
        isBatterySaverEnabled: isBatterySaver,
        isAvailable: true,
      );

      _updates.add(_lastKnownInfo);

      // Log significant state changes
      if (previousInfo.isAvailable) {
        final chargingChanged =
            previousInfo.isCharging != _lastKnownInfo.isCharging;
        final saverChanged =
            previousInfo.isBatterySaverEnabled !=
            _lastKnownInfo.isBatterySaverEnabled;
        final levelCrossedThreshold =
            (previousInfo.level ?? 100) >= 20 &&
                (_lastKnownInfo.level ?? 100) < 20 ||
            (previousInfo.level ?? 0) < 20 && (_lastKnownInfo.level ?? 0) >= 20;

        final attachmentPolicyChanged =
            previousInfo.shouldSkipAttachmentSync !=
            _lastKnownInfo.shouldSkipAttachmentSync;
        if (chargingChanged ||
            saverChanged ||
            levelCrossedThreshold ||
            attachmentPolicyChanged) {
          AppLogger.instance.event(
            LogEvents.performanceBatteryStateObserved,
            fields: {
              'reason': LogValue.token(
                _lastKnownInfo.isCharging
                    ? 'charging'
                    : _lastKnownInfo.isBatterySaverEnabled
                    ? 'battery_saver'
                    : _lastKnownInfo.shouldReduceSyncAggressiveness
                    ? 'low_battery'
                    : 'normal',
              ),
              'reduceSync': LogValue.flag(
                _lastKnownInfo.shouldReduceSyncAggressiveness,
              ),
              'skipAttachments': LogValue.flag(
                _lastKnownInfo.shouldSkipAttachmentSync,
              ),
            },
          );
        }
      }
    } catch (e) {
      final absent = isLinuxServiceAbsent(e);
      if (!absent) {
        AppLogger.instance.event(
          LogEvents.performanceBatteryInfoUpdateDegraded,
          fields: {
            ...failureReasonFields(
              e,
              fallbackCode: AppErrorCode.boundedOperationFailed,
            ),
            'timedOut': LogValue.flag(failureIsTimedOut(e)),
          },
          error: e,
        );
      }
      if (_disposed || _suspended || generation != _generation) return;
      _publishUnavailable(absent ? _Absence.service : null);
    }
  }

  /// Get fresh battery info (queries hardware)
  Future<BatteryInfo> getBatteryInfo() async {
    await _updateBatteryInfo();
    return _lastKnownInfo;
  }

  /// Dispose of resources
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _binding?.removeObserver(this);
    _refreshTimer?.cancel();
    _refreshTimer = null;
    unawaited(_updates.close());
    _listening.remove(this);
    _endWatch();
    _suspended = false;
    _initialized = false;
  }
}

/// Provider for battery service
final batteryServiceProvider = Provider<BatteryService>((ref) {
  final service = BatteryService();
  ref.onDispose(service.dispose);
  return service;
});

/// Provider for current battery info (refreshes periodically)
final batteryInfoProvider = StreamProvider<BatteryInfo>((ref) async* {
  final service = ref.watch(batteryServiceProvider);
  await service.initialize();
  yield* service.changes;
});

/// Provider for quick access to whether sync should be reduced
final shouldReduceSyncProvider = Provider<bool>((ref) {
  final service = ref.watch(batteryServiceProvider);
  final info = ref.watch(batteryInfoProvider).value ?? service.lastKnownInfo;
  return info.shouldReduceSyncAggressiveness;
});
