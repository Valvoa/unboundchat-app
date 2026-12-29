// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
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

/// Service for monitoring battery state
class BatteryService with WidgetsBindingObserver {
  final Battery _battery;
  BatteryInfo _lastKnownInfo = const BatteryInfo(isAvailable: false);
  StreamSubscription<BatteryState>? _stateSubscription;
  bool _initialized = false;
  bool _suspended = false;
  bool _disposed = false;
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
      AppLogger.instance.event(
        LogEvents.performanceBatteryInitializationObserved,
        fields: {
          'available': LogValue.flag(_lastKnownInfo.isAvailable),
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
      final stateSubscription = _stateSubscription;
      if (stateSubscription != null) {
        runDetachedAction(
          event: LogEvents.performanceBatteryStateStreamDegraded,
          within: InteractionBudgets.storage,
          fields: {'phase': LogValue.token('subscription_cleanup')},
          action: stateSubscription.cancel,
        );
      }
      _stateSubscription = null;
      _initialized = true;
      AppLogger.instance.event(
        LogEvents.performanceBatteryInitializationObserved,
        fields: {'available': LogValue.flag(false)},
        error: e,
      );
    }
  }

  void _listen() {
    // Listen for battery state changes
    _stateSubscription = _battery.onBatteryStateChanged.listen(
      (_) => _updateBatteryInfo(),
      onError: (e) {
        AppLogger.instance.event(
          LogEvents.performanceBatteryStateStreamDegraded,
          error: e,
        );
      },
    );
    _refreshTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(_updateBatteryInfo());
    });
    _listening.add(this);
  }

  void _suspend() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    final subscription = _stateSubscription;
    if (subscription == null) return;
    _stateSubscription = null;
    _suspended = true;
    _generation++;
    _refresh = null;
    // The cancel message leaves now, ahead of the retirement reply.
    runDetachedAction(
      event: LogEvents.performanceBatteryStateStreamDegraded,
      within: InteractionBudgets.storage,
      fields: {'phase': LogValue.token('engine_retirement')},
      action: subscription.cancel,
    );
  }

  void _resume() {
    if (!_suspended || _stateSubscription != null) return;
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
    return result.future.whenComplete(
      () => clients.close(LogEvents.performanceBatteryInfoUpdateDegraded),
    );
  }

  Future<void> _queryBatteryInfo(int generation) async {
    try {
      final level = await _platformQuery((bus) => bus.batteryLevel(_battery));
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
      if (_disposed || _suspended || generation != _generation) return;
      _lastKnownInfo = const BatteryInfo(isAvailable: false);
      _updates.add(_lastKnownInfo);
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
    _stateSubscription?.cancel();
    _stateSubscription = null;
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
