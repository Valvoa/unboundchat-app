// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthApiException, AuthException;
import 'package:workmanager/workmanager.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/errors/exceptions.dart';
import '../../core/async/bounded.dart';
import '../../shared/providers/connectivity_provider.dart';
import '../app_lifecycle_service.dart';
import '../battery/battery_service.dart';
import '../chat/generated_image_attachment_service.dart';
import '../logging/app_logger.dart';
import '../logging/error_throttle_service.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../subscription/subscription_providers.dart';
import '../storage/secure_storage_provider.dart';
import 'supabase_connectivity_service.dart';
import 'sync_providers.dart';
import 'sync_disabled_diagnostics.dart';
import 'sync_schedule_settings.dart';
import 'sync_scheduler_consent.dart';
import 'sync_scheduler_preferences.dart';
import 'sync_service.dart';

export 'sync_schedule_settings.dart' show SyncScheduleSettings;
export 'sync_providers.dart' show syncConflictCircuitBreakerProvider;

export 'sync_scheduler_consent.dart'
    show readDeviceSyncConsent, isDeviceSyncExplicitlyDisabled;

part 'sync_scheduler_results.dart';

/// Task names for WorkManager
const _kSyncTaskName = 'unboundchat_sync';
const _kSyncTaskUniqueName = 'unboundchat_sync_task';
const _kSyncOneOffTaskName = 'unboundchat_sync_oneoff';

/// Preference keys
const _kLastSyncTimeKey = 'sync_last_sync_time';
const _kSyncScheduleEnabledKey = 'sync_schedule_enabled';
const _kWorkManagerPreferenceKeyInput = 'preference_key';
const _kPendingSyncKey = 'sync_pending';

/// Manages automatic synchronization scheduling
///
/// Handles:
/// - Periodic sync every 15 minutes on mobile (via WorkManager)
/// - In-app periodic sync on desktop (via Timer)
/// - Auto-sync when network reconnects
/// - Respects battery status on mobile
class SyncScheduler with WidgetsBindingObserver {
  final Ref _ref;
  late final _preferences = SyncSchedulerPreferences(
    () => _ref.read(localDataIdentityProvider),
  );
  final SyncConflictCircuitBreaker? _injectedConflictBreaker;
  SyncConflictCircuitBreaker get _conflictBreaker =>
      _injectedConflictBreaker ?? _ref.read(syncConflictCircuitBreakerProvider);
  Timer? _initialCheckTimer;
  Timer? _reconnectTimer;
  final List<ProviderSubscription<Object?>> _recoverySubscriptions = [];
  bool _initialized = false;
  bool _disposed = false;
  Timer? _syncTimer;
  StreamSubscription? _connectivitySubscription;
  bool _isSyncing = false;
  NetworkStatus? _lastNetworkStatus;

  /// Track battery throttle state for transition-only logging
  bool _wasBatteryThrottled = false;

  /// Counter for "not time to sync" log sampling
  int _notYetSyncLogCounter = 0;

  /// Track consecutive offline/unreachable sync attempts for backoff
  int _offlineAttempts = 0;
  DateTime? _lastAttempt;
  SyncResult? _previousResult;
  int _noProgressAttempts = 0;
  bool _observingChanges = false;

  /// Retries begin at one foreground tick and cap at the normal 15-minute
  /// idle interval. This saves battery without delaying explicit user work.
  Duration get retryDelay => Duration(
    seconds: _noProgressAttempts == 0
        ? 0
        : (30 * (1 << (_noProgressAttempts - 1).clamp(0, 5))).clamp(30, 900),
  );

  /// Start of the most recent attempt, including an unsuccessful one.
  DateTime? get lastAttempt => _lastAttempt;

  void _resetProgressBackoff() {
    _noProgressAttempts = 0;
    _previousResult = null;
    _lastSyncTriggerTime = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _disposed || !_ref.mounted) {
      return;
    }
    refreshSyncIdentityProbes(_ref);
    final retryOffline =
        _previousResult?.reason == SyncStatusReason.networkErrorWillRetry;
    _resetProgressBackoff();
    if (!retryOffline) return;
    _lastAttempt = null;
    _offlineAttempts = 0;
    runDetachedAction(
      event: LogEvents.syncCycleTimedOut,
      fields: {'trigger': LogValue.token('resume_offline')},
      action: () async {
        if (_ref.read(isOnlineProvider) && (await getSettings()).enabled) {
          await _triggerSync(reason: 'resume_offline');
        }
      },
    );
  }

  void _observeLocalChanges() {
    if (_observingChanges) return;
    _observingChanges = true;
    WidgetsBinding.instance.addObserver(this);
    _recoverySubscriptions.add(
      _ref.listen<AsyncValue<({int revision, bool dataChanged})>>(
        syncLocalChangeProvider,
        (old, next) {
          final change = next.value;
          // Retry bookkeeping only changes the queue. A data edit during a
          // cycle is fresh work too; successful pulls already reset backoff.
          if (change != null && (!_isSyncing || change.dataChanged)) {
            _resetProgressBackoff();
          }
        },
      ),
    );
  }

  /// Debounce rapid sync triggers (periodic + reconnect can fire together)
  DateTime? _lastSyncTriggerTime;

  final DateTime Function() _now;

  SyncScheduler(
    this._ref, {
    SyncConflictCircuitBreaker? conflictBreaker,
    DateTime Function()? now,
  }) : _injectedConflictBreaker = conflictBreaker,
       _now = now ?? DateTime.now;

  @visibleForTesting
  bool get hasActivePeriodicTimer => _syncTimer?.isActive ?? false;

  @visibleForTesting
  void startPeriodicSyncForTesting({bool observeLocalChanges = false}) {
    if (_disposed) return;
    _initialized = true;
    _listenForRecovery();
    if (observeLocalChanges) _observeLocalChanges();
    _startPeriodicSync();
  }

  @visibleForTesting
  Future<void> triggerSyncForTesting({String reason = 'test'}) =>
      _triggerSync(reason: reason);

  @visibleForTesting
  Future<void> checkAndSyncForTesting() => _checkAndSync();

  Future<bool> _explicitlyDisabled(String trigger) =>
      isDeviceSyncDisabledForRef(_ref, trigger);

  /// Initialize the sync scheduler
  Future<void> initialize() async {
    if (_disposed) return;
    AppLogger.instance.event(LogEvents.syncSchedulerStarted);

    // Initialize battery monitoring for power-aware sync
    await _ref.read(batteryServiceProvider).initialize();
    if (_disposed || !_ref.mounted) return;

    // Initialize WorkManager on mobile for background sync
    if (Platform.isAndroid || Platform.isIOS) {
      await _initializeWorkManager();
    }

    if (_disposed || !_ref.mounted) return;
    _initialized = true;
    _listenForRecovery();
    _observeLocalChanges();

    // Start listening for connectivity changes
    _startConnectivityListener();

    // Start in-app periodic sync (for desktop, or as backup for mobile)
    _startPeriodicSync();

    // Check if there's a pending sync from background task
    if (await _preferences.takePendingSync(_kPendingSyncKey)) {
      await _triggerSync(reason: 'pending_from_background');
    }

    // Move historical inline generated images into attachment files so future
    // sync pushes do not keep large base64 bodies in Supabase rows.
    await _migrateEmbeddedGeneratedImages();

    // Load attachment sync setting from storage on startup
    // This ensures photos sync automatically after app restart
    await loadAttachmentSyncSetting();

    // Set up settings sync callbacks
    // These enable immediate push to cloud when user changes any settings
    // Each callback uses debounced push to batch rapid changes
    _ref.read(titleGenSyncCallbackProvider);
    _ref.read(modelSettingsSyncCallbackProvider);
    _ref.read(webSearchSettingsSyncCallbackProvider);
    _ref.read(systemPromptsSyncCallbackProvider);
    _ref.read(chatRetentionSyncCallbackProvider);

    // Subscribe to realtime immediately if sync is ready
    // This enables instant cross-device sync without waiting for first manual sync
    await _ensureRealtimeSubscribed();

    AppLogger.instance.event(
      LogEvents.syncSchedulerOk,
      fields: {'stage': LogValue.token('initialized')},
    );
  }

  Future<void> _migrateEmbeddedGeneratedImages() async {
    try {
      await _ref
          .read(generatedImageAttachmentServiceProvider)
          .migrateEmbeddedGeneratedImages();
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncGeneratedImageMigrationDegraded,
        error: e,
        localErrorDetail: true,
      );
      AppLogger.instance.event(
        LogEvents.syncGeneratedImageMigrationTrace,
        fields: {'hasStackTrace': LogValue.flag(true)},
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Load this partition's attachment sync setting and apply it.
  ///
  /// Public so account-transition tests can hold the secure-storage read at
  /// its await boundary and verify that stale results are discarded.
  Future<void> loadAttachmentSyncSetting() async {
    try {
      final identity = _ref.read(localDataIdentityProvider);
      final authService = _ref.read(syncAuthProvider);
      final enabled = await authService.getAttachmentSyncEnabled();
      if (!_ref.mounted ||
          _ref.read(localDataIdentityProvider) != identity ||
          !identical(_ref.read(syncAuthProvider), authService)) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentSettingTrace,
          fields: {'state': LogValue.token('stale_partition')},
        );
        return;
      }

      // Update the state provider with the stored value
      _ref.read(attachmentSyncEnabledProvider.notifier).state = enabled;

      // Also update the sync service directly
      final syncService = _ref.read(syncServiceProvider);
      syncService.setAttachmentSyncEnabled(enabled);

      AppLogger.instance.event(
        LogEvents.syncAttachmentSettingObserved,
        fields: {'enabled': LogValue.flag(enabled)},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentSettingDegraded,
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Ensure realtime subscription is active for instant cross-device sync
  /// Called on startup and can be called anytime sync becomes ready
  Future<void> _ensureRealtimeSubscribed() async {
    if (await _explicitlyDisabled('realtime_subscribe')) {
      await _ref.read(syncServiceProvider).unsubscribeFromRealtime();
      return;
    }
    if (_disposed || !_ref.mounted) return;
    final isReady = _ref.read(isSyncReadyProvider);
    if (!isReady) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeTrace,
        fields: {'reason': LogValue.token('sync_not_ready')},
      );
      return;
    }

    final isOnline = _ref.read(isOnlineProvider);
    if (!isOnline) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeTrace,
        fields: {'reason': LogValue.token('offline')},
      );
      return;
    }

    // Check if Supabase is reachable before attempting subscription
    final isSupabaseReachable = await _ref
        .read(supabaseConnectivityProvider)
        .isSupabaseReachable();
    if (!isSupabaseReachable) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeTrace,
        fields: {'reason': LogValue.token('server_unreachable')},
      );
      return;
    }

    try {
      final syncService = _ref.read(syncServiceProvider);
      final subscribed = await syncService.subscribeToRealtimeUpdates();
      if (subscribed) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeObserved,
          fields: {'source': LogValue.token('scheduler')},
        );
      }
    } on AuthException catch (e) {
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeDegraded,
        fields: {'reason': LogValue.token('auth_error')},
        error: e,
        localErrorDetail: true,
      );
    } catch (e) {
      final errorStr = e.toString();
      if (errorStr.contains('AuthRetryableFetchException') ||
          errorStr.contains('SocketException') ||
          errorStr.contains('ClientException') ||
          errorStr.contains('host lookup') ||
          errorStr.contains('connection abort') ||
          errorStr.contains('Connection reset') ||
          errorStr.contains('Connection refused')) {
        _ref.read(supabaseConnectivityProvider).markUnreachable();
      }
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeDegraded,
        fields: {'reason': LogValue.token('subscription_error')},
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Initialize WorkManager for background sync on mobile
  Future<void> _initializeWorkManager() async {
    try {
      // Note: WorkManager should already be initialized by BackupScheduler
      // We just register our sync task
      await _scheduleBackgroundSync();
      AppLogger.instance.event(
        LogEvents.syncBackgroundScheduleObserved,
        fields: {'stage': LogValue.token('workmanager_registered')},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncBackgroundScheduleFailed,
        fields: {'stage': LogValue.token('workmanager_registration')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Schedule periodic background sync via WorkManager
  Future<void> _scheduleBackgroundSync() async {
    final settings = await getSettings();
    if (!settings.enabled) {
      await cancelBackgroundSync();
      return;
    }

    await Workmanager().registerPeriodicTask(
      _kSyncTaskUniqueName,
      _kSyncTaskName,
      frequency: Duration(minutes: settings.intervalMinutes),
      inputData: {
        _kWorkManagerPreferenceKeyInput: _preferences.physicalKey(
          _kPendingSyncKey,
        ),
      },
      constraints: Constraints(
        networkType: settings.wifiOnly
            ? NetworkType.unmetered
            : NetworkType.connected,
        requiresBatteryNotLow: true,
      ),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );

    AppLogger.instance.event(
      LogEvents.syncBackgroundScheduleObserved,
      fields: {
        'stage': LogValue.token('periodic_registered'),
        'intervalMinutes': LogValue.count(settings.intervalMinutes),
      },
    );
  }

  /// Cancel background sync task
  Future<void> cancelBackgroundSync() async {
    await Workmanager().cancelByUniqueName(_kSyncTaskUniqueName);
    AppLogger.instance.event(
      LogEvents.syncBackgroundScheduleObserved,
      fields: {'stage': LogValue.token('cancelled')},
    );
  }

  /// Schedule a one-off sync task as safety net
  ///
  /// Used when app goes to background with pending items.
  /// If the quick sync doesn't complete, this task will set a flag
  /// that triggers sync on next app launch.
  Future<void> _scheduleOneOffSyncTask() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      // WorkManager only available on mobile
      return;
    }

    try {
      await Workmanager().registerOneOffTask(
        _kSyncOneOffTaskName,
        _kSyncTaskName, // Reuse the same task name for callback handling
        inputData: {
          _kWorkManagerPreferenceKeyInput: _preferences.physicalKey(
            _kPendingSyncKey,
          ),
        },
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.replace,
      );

      AppLogger.instance.event(
        LogEvents.syncBackgroundScheduleObserved,
        fields: {'stage': LogValue.token('safety_net_registered')},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncBackgroundScheduleFailed,
        fields: {'stage': LogValue.token('safety_net_registration')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Start listening for connectivity changes
  void _startConnectivityListener() {
    _connectivitySubscription?.cancel();

    // The shared zone guard keeps a platform listener-start failure out of the
    // app zone and reports every stream failure before delivering it here.
    _connectivitySubscription = guardedConnectivityChanges().listen(
      (results) async {
        if (_disposed || !_ref.mounted) return;
        final status =
            (results.isEmpty || results.contains(ConnectivityResult.none))
            ? NetworkStatus.offline
            : NetworkStatus.online;

        // Check if we just came online from offline
        if (_lastNetworkStatus == NetworkStatus.offline &&
            status == NetworkStatus.online) {
          AppLogger.instance.event(
            LogEvents.syncSchedulerConnectivityObserved,
            fields: {
              'state': LogValue.token('reconnected'),
              'retryDelay': LogValue.elapsed(const Duration(seconds: 1)),
            },
          );

          // Reset realtime reconnection circuit breaker since network is back
          final syncService = _ref.read(syncServiceProvider);
          syncService.resetRealtimeRetries();

          // Reset offline attempt counter for sync scheduler
          _offlineAttempts = 0;
          _resetProgressBackoff();

          // Delay to let UI settle after resume before starting sync
          _reconnectTimer?.cancel();
          _reconnectTimer = Timer(const Duration(seconds: 1), () async {
            _reconnectTimer = null;
            // A retained engine with no Activity reports detached, which the
            // lifecycle service counts as background: no reconnect sync then.
            if (_disposed ||
                !_ref.mounted ||
                _ref.read(appLifecycleServiceProvider).isInBackground) {
              return;
            }

            // Clear Supabase connectivity cache so we recheck
            _ref.read(supabaseConnectivityProvider).clearCache();

            // Reset error throttling since we're back online
            _ref.read(errorThrottleServiceProvider).reset();

            // Re-establish realtime subscription first
            await _ensureRealtimeSubscribed();
            await _triggerSync(reason: 'network_reconnect');
          });
        }

        _lastNetworkStatus = status;
      },
      // log-hygiene: ignore guardedConnectivityChanges reported this failure.
      onError: (Object _, StackTrace _) {},
    );

    // Get initial status
    final currentStatus = _ref.read(networkStatusProvider);
    _lastNetworkStatus = currentStatus;

    AppLogger.instance.event(
      LogEvents.syncSchedulerConnectivityObserved,
      fields: {'state': LogValue.token('listener_started')},
    );
  }

  void _listenForRecovery() {
    if (_recoverySubscriptions.isNotEmpty) return;
    _recoverySubscriptions.add(
      observeDeviceSyncConsent(
        _ref,
        isActive: () => !_disposed,
        onSwitchedOn: _resetProgressBackoff,
      ),
    );
    void onAllowed(bool? previous, bool next) {
      if (_disposed || !_ref.mounted || previous != false || !next) return;
      if (_ref.read(syncAccessProvider) && _ref.read(isSyncReadyProvider)) {
        _resumePeriodicSync();
      }
    }

    _recoverySubscriptions.add(
      _ref.listen<bool>(isOnlineProvider, (previous, next) {
        if (previous == false && next) {
          _offlineAttempts = 0;
          _resetProgressBackoff();
        }
      }),
    );
    _recoverySubscriptions.add(
      _ref.listen<bool>(syncAccessProvider, onAllowed),
    );
    _recoverySubscriptions.add(
      _ref.listen<bool>(isSyncReadyProvider, onAllowed),
    );
    _recoverySubscriptions.add(
      _ref.listen(localDataIdentityProvider, (previous, next) {
        // Drop work queued for the old account, including its startup check.
        _stopPeriodicSync();
        _lastSyncTriggerTime = null;
        _lastAttempt = null;
        _offlineAttempts = 0;
        _resetProgressBackoff();
        _resumePeriodicSync();
      }),
    );
  }

  void _resumePeriodicSync() {
    if (!_initialized || _disposed || !_ref.mounted || hasActivePeriodicTimer) {
      return;
    }
    _startPeriodicSync();
  }

  void _stopPeriodicSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _initialCheckTimer?.cancel();
    _initialCheckTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  /// Start in-app periodic sync timer.
  void _startPeriodicSync() {
    if (!_initialized || _disposed || !_ref.mounted) return;
    _stopPeriodicSync();

    // Check every 30 seconds; pending uploads can sync before the full interval.
    _syncTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      await _checkAndSync();
    });

    // Keep startup work owned by this scheduler, just like the periodic timer.
    _initialCheckTimer = Timer(const Duration(seconds: 5), () async {
      _initialCheckTimer = null;
      await _checkAndSync();
    });

    AppLogger.instance.event(
      LogEvents.syncBackgroundScheduleObserved,
      fields: {
        'stage': LogValue.token('periodic_timer_started'),
        'interval': LogValue.elapsed(const Duration(seconds: 30)),
      },
    );
  }

  /// Check if sync is needed and execute
  Future<void> _checkAndSync() async {
    if (_disposed || !_ref.mounted || _isSyncing) return;
    if (_ref.read(appLifecycleServiceProvider).isInBackground) return;

    final shouldSync = await _shouldSync();
    if (shouldSync) {
      await _triggerSync(reason: 'periodic');
    }
  }

  /// Check if we should sync based on settings and last sync time
  Future<bool> _shouldSync() async {
    // Check if sync is ready (auth + encryption)
    final isReady = _ref.read(isSyncReadyProvider);
    if (!isReady) return false;

    // Periodic admission retains its positive-enable requirement for absence.
    if (await _explicitlyDisabled('periodic')) return false;
    final enabled = await readDeviceSyncConsent(
      () async =>
          await _ref.read(syncAuthProvider).isSyncEnabled() ? 'true' : 'false',
      'periodic',
      diagnosticScope: _ref.read(secureStorageProvider),
    );
    if (!enabled.readable) {
      _ref.read(syncServiceProvider).reportDeviceConsentReadFailure();
      return false;
    }
    if (enabled.value != 'true') {
      await diagnoseDisabledDeviceSync(_ref);
      return false;
    }

    // Check subscription status (respects 7-day grace period)
    final hasSyncAccess = _ref.read(syncAccessProvider);
    if (!hasSyncAccess) return false;

    // Check if online
    final isOnline = _ref.read(isOnlineProvider);
    if (!isOnline) return false;

    // Check settings
    final settings = await getSettings();
    if (!settings.enabled) return false;

    if (_lastAttempt != null && _now().difference(_lastAttempt!) < retryDelay) {
      return false;
    }

    // If we've had offline attempts, apply exponential backoff
    // This prevents aggressive polling when server is unreachable (e.g., VPN blocking)
    if (_offlineAttempts > 0) {
      // Backoff multiplier: 1, 2, 4, 8, 16 (capped)
      final backoffMultiplier =
          1 << (_offlineAttempts.clamp(0, 4)); // 2^attempts, max 16
      final backoffSeconds =
          30 * backoffMultiplier; // 30s, 60s, 120s, 240s, 480s (8min max)

      // Check if enough time has passed since last attempt
      final lastSync = _lastAttempt;
      if (lastSync != null) {
        final timeSinceSync = _now().difference(lastSync);
        if (timeSinceSync.inSeconds < backoffSeconds) {
          // Only log occasionally to avoid spam
          if (_offlineAttempts <= 3 || _offlineAttempts % 5 == 0) {
            AppLogger.instance.event(
              LogEvents.syncScheduleDecisionTrace,
              fields: {
                'reason': LogValue.token('offline_backoff'),
                'elapsed': LogValue.elapsed(timeSinceSync),
                'backoff': LogValue.elapsed(Duration(seconds: backoffSeconds)),
                'attempt': LogValue.count(_offlineAttempts),
              },
            );
          }
          return false; // Still in backoff period
        }
      }
    }

    // ALWAYS sync if there are pending items (but respect battery for interval)
    final queueManager = _ref.read(syncQueueManagerProvider);
    final pendingCount = await queueManager.getPendingCount();
    if (pendingCount > 0) {
      // Even with pending items, don't sync too aggressively on low battery
      final batteryInfo = _ref.read(batteryServiceProvider).lastKnownInfo;
      if (batteryInfo.shouldReduceSyncAggressiveness) {
        final lastSync = await getLastSyncTime();
        if (lastSync != null) {
          final timeSinceSync = _now().difference(lastSync);
          // On low battery, only sync pending items every 2 minutes instead of 30s
          if (timeSinceSync.inSeconds < 120) {
            AppLogger.instance.event(
              LogEvents.syncScheduleDecisionTrace,
              fields: {
                'reason': LogValue.token('battery_throttled'),
                'pendingCount': LogValue.count(pendingCount),
                'batteryState': LogValue.token(
                  batteryInfo.syncAggressivenessReason,
                ),
                'elapsed': LogValue.elapsed(timeSinceSync),
              },
            );
            return false;
          }
        }
        AppLogger.instance.event(
          LogEvents.syncScheduleDecisionTrace,
          fields: {
            'reason': LogValue.token('pending_low_battery'),
            'pendingCount': LogValue.count(pendingCount),
            'batteryState': LogValue.token(
              batteryInfo.syncAggressivenessReason,
            ),
          },
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncScheduleDecisionTrace,
          fields: {
            'reason': LogValue.token('pending_items'),
            'pendingCount': LogValue.count(pendingCount),
            'batteryState': LogValue.token(
              batteryInfo.syncAggressivenessReason,
            ),
          },
        );
      }
      return true;
    }

    // Check time since last sync
    final lastSync = await getLastSyncTime();
    if (lastSync == null) {
      AppLogger.instance.event(
        LogEvents.syncScheduleDecisionTrace,
        fields: {'reason': LogValue.token('never_synced')},
      );
      return true;
    }

    final timeSinceSync = _now().difference(lastSync);

    // Adjust interval based on battery state
    var effectiveIntervalMinutes = settings.intervalMinutes;
    final batteryInfo = _ref.read(batteryServiceProvider).lastKnownInfo;
    if (batteryInfo.shouldReduceSyncAggressiveness) {
      // Double the sync interval when battery is low
      effectiveIntervalMinutes = settings.intervalMinutes * 2;
      if (!_wasBatteryThrottled) {
        _wasBatteryThrottled = true;
        AppLogger.instance.event(
          LogEvents.syncScheduleDecisionTrace,
          fields: {
            'reason': LogValue.token('battery_interval_adjusted'),
            'intervalMinutes': LogValue.count(settings.intervalMinutes),
            'effectiveMinutes': LogValue.count(effectiveIntervalMinutes),
            'batteryState': LogValue.token(
              batteryInfo.syncAggressivenessReason,
            ),
          },
        );
      }
    } else if (_wasBatteryThrottled) {
      _wasBatteryThrottled = false;
      AppLogger.instance.event(
        LogEvents.syncScheduleDecisionTrace,
        fields: {'reason': LogValue.token('battery_interval_restored')},
      );
    }

    final shouldSync = timeSinceSync.inMinutes >= effectiveIntervalMinutes;
    if (!shouldSync) {
      _notYetSyncLogCounter++;
      // Log 1st, 11th, 21st, etc. to reduce noise
      if (_notYetSyncLogCounter % 10 == 1) {
        AppLogger.instance.event(
          LogEvents.syncScheduleDecisionTrace,
          fields: {
            'reason': LogValue.token('interval_not_elapsed'),
            'elapsed': LogValue.elapsed(timeSinceSync),
            'effectiveMinutes': LogValue.count(effectiveIntervalMinutes),
          },
        );
      }
    } else {
      _notYetSyncLogCounter = 0;
    }
    return shouldSync;
  }

  /// Trigger a sync operation
  Future<void> _triggerSync({required String reason}) async {
    if (_disposed || !_ref.mounted) return;
    if (_isSyncing) {
      AppLogger.instance.event(
        LogEvents.syncCycleTrace,
        fields: {'reason': LogValue.token('already_in_progress')},
      );
      return;
    }

    if (!_conflictBreaker.canStartAutomaticSync()) return;
    if (_lastAttempt != null && _now().difference(_lastAttempt!) < retryDelay) {
      return;
    }

    // Debounce rapid triggers (periodic + reconnect can fire together)
    final now = _now();
    if (_lastSyncTriggerTime != null &&
        now.difference(_lastSyncTriggerTime!).inSeconds < 5) {
      AppLogger.instance.event(
        LogEvents.syncCycleTrace,
        fields: {
          'reason': LogValue.token('trigger_debounced'),
          'trigger': LogValue.token(reason),
          'elapsed': LogValue.elapsed(now.difference(_lastSyncTriggerTime!)),
        },
      );
      return;
    }
    _lastSyncTriggerTime = now;

    // Check if sync is ready
    final isReady = _ref.read(isSyncReadyProvider);
    if (!isReady) {
      AppLogger.instance.event(
        LogEvents.syncCycleTrace,
        fields: {'reason': LogValue.token('sync_not_ready')},
      );
      return;
    }

    if (await _explicitlyDisabled(reason)) return;
    if (_disposed || !_ref.mounted) return;

    if (!_ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncCycleTrace,
        fields: {'reason': LogValue.token('no_write_access')},
      );
      return;
    }

    _lastAttempt = _now();

    // Check if Supabase server is actually reachable
    // This prevents auth token refresh floods when offline
    final isSupabaseReachable = await _ref
        .read(supabaseConnectivityProvider)
        .isSupabaseReachable();
    if (!isSupabaseReachable) {
      _offlineAttempts = (_offlineAttempts + 1).clamp(0, 100);
      // Only log periodically to avoid log spam
      if (_offlineAttempts == 1 || _offlineAttempts % 10 == 0) {
        AppLogger.instance.event(
          LogEvents.syncCycleTrace,
          fields: {
            'reason': LogValue.token('server_unreachable'),
            'attempt': LogValue.count(_offlineAttempts),
          },
        );
      }
      return;
    }

    // Reset offline attempts on successful reachability
    if (_offlineAttempts > 0) {
      AppLogger.instance.event(
        LogEvents.syncSchedulerConnectivityObserved,
        fields: {
          'state': LogValue.token('server_reachable'),
          'attempt': LogValue.count(_offlineAttempts),
        },
      );
      _offlineAttempts = 0;
      _resetProgressBackoff();
    }

    // Ensure token is valid before syncing (handles background expiry)
    final authService = _ref.read(syncAuthProvider);
    if (!await authService.ensureValidToken()) {
      AppLogger.instance.event(
        LogEvents.syncCycleBlocked,
        fields: {'reason': LogValue.token('auth_token_invalid')},
      );
      return;
    }

    _lastAttempt = _now();
    _isSyncing = true;

    try {
      AppLogger.instance.event(
        LogEvents.syncCycleStarted,
        fields: {'trigger': LogValue.token(reason)},
      );

      final syncService = _ref.read(syncServiceProvider);

      // Ensure realtime subscription is active (for instant cross-device sync)
      await syncService.subscribeToRealtimeUpdates();

      final result = await syncService.sync();
      _recordResult(this, result);

      if (result.success) {
        // Quarantine means convergence is incomplete, even after useful work.
        if (!result.isDegraded) await _updateLastSyncTime();
        _resumePeriodicSync();
        if (result.isDegraded) {
          AppLogger.instance.event(
            LogEvents.syncCycleDegraded,
            fields: {
              'pushedCount': LogValue.count(result.pushedCount),
              'pulledCount': LogValue.count(result.pulledCount),
              'quarantinedCount': LogValue.count(result.quarantined.length),
            },
          );
        } else {
          AppLogger.instance.event(
            LogEvents.syncCycleOk,
            fields: {
              'pushedCount': LogValue.count(result.pushedCount),
              'pulledCount': LogValue.count(result.pulledCount),
              'conflictCount': LogValue.count(result.conflictCount),
            },
          );
        }
      } else if (pausesSyncForSubscription(result.reason)) {
        AppLogger.instance.event(
          LogEvents.syncCycleBlocked,
          fields: {'reason': LogValue.name(result.reason!)},
        );
        _stopPeriodicSync();
      } else {
        AppLogger.instance.event(
          result.reason == SyncStatusReason.pendingRetry
              ? LogEvents.syncCycleDegraded
              : LogEvents.syncCycleBlocked,
          fields: {
            if (result.reason != null) 'reason': LogValue.name(result.reason!),
            'hasError': LogValue.flag(result.error != null),
          },
        );
      }
    } on AuthApiException catch (e) {
      // Permanent auth failure — token revoked, not a network issue
      if (e.code == 'refresh_token_not_found') {
        AppLogger.instance.event(
          LogEvents.syncAuthSessionBlocked,
          fields: {
            'trigger': LogValue.token('scheduled_cycle'),
            'reason': LogValue.token('refresh_token_revoked'),
          },
          error: e,
        );
        final authService = _ref.read(syncAuthProvider);
        await authService.handleRevokedSession();
        return;
      }
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      AppLogger.instance.event(
        LogEvents.syncCycleDegraded,
        fields: {'reason': LogValue.token('auth_api_error')},
        error: e,
        localErrorDetail: true,
      );
    } on AuthException catch (e) {
      // Catch Supabase auth exceptions (includes AuthRetryableFetchException)
      // Mark connectivity as failed to prevent immediate retries
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      AppLogger.instance.event(
        LogEvents.syncCycleDegraded,
        fields: {'reason': LogValue.token('auth_network_error')},
        error: e,
        localErrorDetail: true,
      );
    } catch (e, stackTrace) {
      // Check if it's a network-related or auth-retryable error
      final errorStr = e.toString();
      if (errorStr.contains('AuthRetryableFetchException') ||
          errorStr.contains('SocketException') ||
          errorStr.contains('ClientException') ||
          errorStr.contains('host lookup') ||
          errorStr.contains('connection abort') ||
          errorStr.contains('Connection reset') ||
          errorStr.contains('Connection refused')) {
        // Network/auth error - mark Supabase as unreachable
        _ref.read(supabaseConnectivityProvider).markUnreachable();
        AppLogger.instance.event(
          LogEvents.syncCycleDegraded,
          fields: {'reason': LogValue.token('network_auth_error')},
          error: e,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncCycleFailed,
          fields: syncCycleFailureFields(
            e,
            stateCode: AppErrorCode.syncSchedulerStateInvalid,
          ),
          error: e,
          stackTrace: stackTrace,
        );
      }
    } finally {
      _isSyncing = false;
    }
  }

  /// Get sync schedule settings
  Future<SyncScheduleSettings> getSettings() async {
    final prefs = await _preferences.load();
    return SyncScheduleSettings(
      enabled: prefs.getBool(_kSyncScheduleEnabledKey) ?? true,
    );
  }

  /// Save sync schedule settings
  Future<void> saveSettings(SyncScheduleSettings settings) async {
    final prefs = await _preferences.load();
    await prefs.setBool(_kSyncScheduleEnabledKey, settings.enabled);

    // Update background sync
    if (Platform.isAndroid || Platform.isIOS) {
      if (settings.enabled) {
        await _scheduleBackgroundSync();
      } else {
        await cancelBackgroundSync();
      }
    }

    AppLogger.instance.event(
      LogEvents.syncScheduleSettingsObserved,
      fields: {'enabled': LogValue.flag(settings.enabled)},
    );
  }

  /// Get last sync time
  Future<DateTime?> getLastSyncTime() async {
    final prefs = await _preferences.load();
    final timeStr = prefs.getString(_kLastSyncTimeKey);
    if (timeStr == null) return null;
    return DateTime.tryParse(timeStr);
  }

  /// Update last sync time
  Future<void> _updateLastSyncTime() async {
    final prefs = await _preferences.load();
    await prefs.setString(_kLastSyncTimeKey, _now().toIso8601String());
  }

  /// Manually trigger sync (from UI)
  Future<SyncResult> syncNow() async {
    _resetProgressBackoff();
    if (_isSyncing) {
      return SyncResult.failure(SyncBlockReason.alreadyInProgress);
    }

    // Check if sync is ready
    final isReady = _ref.read(isSyncReadyProvider);
    if (!isReady) {
      return SyncResult.failure('Sync not configured');
    }

    if (await _explicitlyDisabled('manual')) {
      return SyncResult(success: false);
    }

    // Check subscription status (respects 7-day grace period)
    final hasSyncAccess = _ref.read(syncAccessProvider);
    if (!hasSyncAccess) {
      AppLogger.instance.event(
        LogEvents.syncCycleStarted,
        fields: {
          'trigger': LogValue.token('manual'),
          'mode': LogValue.token('pull_only'),
        },
      );
    }

    // Check if Supabase server is actually reachable
    final isSupabaseReachable = await _ref
        .read(supabaseConnectivityProvider)
        .isSupabaseReachable();
    if (!isSupabaseReachable) {
      return SyncResult.failure('Unable to reach sync server');
    }

    _lastAttempt = _now();
    _isSyncing = true;

    try {
      AppLogger.instance.event(
        LogEvents.syncCycleStarted,
        fields: {'trigger': LogValue.token('manual')},
      );

      final syncService = _ref.read(syncServiceProvider);
      final result = await syncService.sync();
      _recordResult(this, result);

      if (result.success && !result.isDegraded) {
        await _updateLastSyncTime();
        _resumePeriodicSync();
      } else if (pausesSyncForSubscription(result.reason)) {
        AppLogger.instance.event(
          LogEvents.syncCycleBlocked,
          fields: {
            'trigger': LogValue.token('manual'),
            'reason': LogValue.name(result.reason!),
          },
        );
        _stopPeriodicSync();
        return result;
      }

      return result;
    } on AuthApiException catch (e) {
      if (e.code == 'refresh_token_not_found') {
        AppLogger.instance.event(
          LogEvents.syncAuthSessionBlocked,
          fields: {
            'trigger': LogValue.token('manual_cycle'),
            'reason': LogValue.token('refresh_token_revoked'),
          },
          error: e,
        );
        final authService = _ref.read(syncAuthProvider);
        await authService.handleRevokedSession();
        return SyncResult.failure('Session expired — please sign in again');
      }
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      return SyncResult.failure('Authentication error: ${e.message}');
    } on AuthException catch (e) {
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      return SyncResult.failure('Authentication error: ${e.message}');
    } catch (e) {
      final errorStr = e.toString();
      if (errorStr.contains('AuthRetryableFetchException') ||
          errorStr.contains('SocketException') ||
          errorStr.contains('ClientException') ||
          errorStr.contains('host lookup') ||
          errorStr.contains('connection abort') ||
          errorStr.contains('Connection reset') ||
          errorStr.contains('Connection refused')) {
        _ref.read(supabaseConnectivityProvider).markUnreachable();
        return SyncResult.failure('Network error - please check connection');
      }
      return SyncResult.failure(e.toString());
    } finally {
      _isSyncing = false;
    }
  }

  /// Quick push-only sync for background/lifecycle scenarios
  ///
  /// Optimized for speed when app is going to background:
  /// - Only pushes pending local changes
  /// - Skips pull phase (download)
  /// - Skips attachment sync
  ///
  /// Returns true if sync was triggered, false if skipped (not ready, no items).
  Future<bool> quickPushSync() async {
    if (await _explicitlyDisabled('quick_push')) return false;
    // Don't block if already syncing - let the existing sync finish
    if (_isSyncing) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('already_in_progress'),
        },
      );
      return false;
    }

    // Check if sync is ready
    final isReady = _ref.read(isSyncReadyProvider);
    if (!isReady) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('sync_not_ready'),
        },
      );
      return false;
    }

    // Check subscription status (respects 7-day grace period)
    final hasSyncAccess = _ref.read(syncAccessProvider);
    if (!hasSyncAccess) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('no_sync_access'),
        },
      );
      return false;
    }

    // Check if online
    final isOnline = _ref.read(isOnlineProvider);
    if (!isOnline) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('offline'),
        },
      );
      return false;
    }

    // Check if Supabase server is actually reachable
    final isSupabaseReachable = await _ref
        .read(supabaseConnectivityProvider)
        .isSupabaseReachable();
    if (!isSupabaseReachable) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('server_unreachable'),
        },
      );
      return false;
    }

    // Check if there are pending items
    final queueManager = _ref.read(syncQueueManagerProvider);
    final pendingCount = await queueManager.getPendingCount();
    if (pendingCount == 0) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'mode': LogValue.token('quick'),
          'state': LogValue.token('queue_empty'),
        },
      );
      return false;
    }

    _lastAttempt = _now();
    _isSyncing = true;

    try {
      _logQuickPushStarted(pendingCount);

      final syncService = _ref.read(syncServiceProvider);
      final result = await syncService.pushOnly();
      _recordResult(this, result);

      if (result.success && !result.isDegraded) {
        await _updateLastSyncTime();
        _resumePeriodicSync();
        AppLogger.instance.event(
          LogEvents.syncPushBatchOk,
          fields: {
            'mode': LogValue.token('quick'),
            'pushedCount': LogValue.count(result.pushedCount),
          },
        );
      } else if (pausesSyncForSubscription(result.reason)) {
        AppLogger.instance.event(
          LogEvents.syncPushBatchBlocked,
          fields: {
            'mode': LogValue.token('quick'),
            'reason': LogValue.name(result.reason!),
          },
        );
        _stopPeriodicSync();
        return false;
      } else {
        AppLogger.instance.event(
          result.reason == SyncStatusReason.pendingRetry
              ? LogEvents.syncPushBatchDegraded
              : LogEvents.syncPushBatchBlocked,
          fields: {
            'mode': LogValue.token('quick'),
            if (result.reason != null) 'reason': LogValue.name(result.reason!),
            'hasError': LogValue.flag(result.error != null),
          },
        );
      }

      // Check if there are still pending items after the push
      // If so, schedule a one-off WorkManager task as safety net
      final remainingCount = await queueManager.getPendingCount();
      if (remainingCount > 0) {
        AppLogger.instance.event(
          LogEvents.syncPendingQueueObserved,
          fields: {
            'source': LogValue.token('quick_push'),
            'pendingCount': LogValue.count(remainingCount),
            'stage': LogValue.token('safety_net_schedule'),
          },
        );
        await _scheduleOneOffSyncTask();
      }

      return result.success;
    } on AuthApiException catch (e) {
      if (e.code == 'refresh_token_not_found') {
        AppLogger.instance.event(
          LogEvents.syncAuthSessionBlocked,
          fields: {
            'trigger': LogValue.token('quick_push'),
            'reason': LogValue.token('refresh_token_revoked'),
          },
          error: e,
        );
        final authService = _ref.read(syncAuthProvider);
        await authService.handleRevokedSession();
        return false;
      }
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      AppLogger.instance.event(
        LogEvents.syncPushBatchDegraded,
        fields: {
          'mode': LogValue.token('quick'),
          'reason': LogValue.token('auth_api_error'),
        },
        error: e,
        localErrorDetail: true,
      );
      return false;
    } on AuthException catch (e) {
      _ref.read(supabaseConnectivityProvider).markUnreachable();
      AppLogger.instance.event(
        LogEvents.syncPushBatchDegraded,
        fields: {
          'mode': LogValue.token('quick'),
          'reason': LogValue.token('auth_error'),
        },
        error: e,
        localErrorDetail: true,
      );
      return false;
    } catch (e, stackTrace) {
      // Check if it's a network-related or auth-retryable error
      final errorStr = e.toString();
      if (errorStr.contains('AuthRetryableFetchException') ||
          errorStr.contains('SocketException') ||
          errorStr.contains('ClientException') ||
          errorStr.contains('host lookup') ||
          errorStr.contains('connection abort') ||
          errorStr.contains('Connection reset') ||
          errorStr.contains('Connection refused')) {
        _ref.read(supabaseConnectivityProvider).markUnreachable();
        AppLogger.instance.event(
          LogEvents.syncPushBatchDegraded,
          fields: {
            'mode': LogValue.token('quick'),
            'reason': LogValue.token('network_auth_error'),
          },
          error: e,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncPushFailed,
          fields: {'mode': LogValue.token('quick')},
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      }

      // Even on error, schedule the safety net task if there are pending items
      try {
        final remainingCount = await queueManager.getPendingCount();
        if (remainingCount > 0) {
          await _scheduleOneOffSyncTask();
        }
      } catch (e) {
        // Safety-net reschedule. If it fails the queue still drains via
        // the normal periodic task; log for diagnostics.
        AppLogger.instance.event(
          LogEvents.syncScheduleDecisionTrace,
          fields: {'reason': LogValue.token('safety_net_skipped')},
          error: e,
        );
      }

      return false;
    } finally {
      _isSyncing = false;
    }
  }

  /// Re-register account-bound background markers after an auth transition.
  Future<void> rebindActiveIdentity() async {
    if (Platform.isAndroid || Platform.isIOS) {
      await cancelBackgroundSync();
      await _scheduleBackgroundSync();
    }
  }

  /// Stop the scheduler
  void dispose() {
    _disposed = true;
    if (_observingChanges) WidgetsBinding.instance.removeObserver(this);
    _initialized = false;
    _stopPeriodicSync();
    for (final subscription in _recoverySubscriptions) {
      subscription.close();
    }
    _recoverySubscriptions.clear();
    _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
    AppLogger.instance.event(
      LogEvents.syncSchedulerOk,
      fields: {'stage': LogValue.token('disposed')},
    );
  }
}

/// Riverpod provider for sync scheduler.
final syncSchedulerProvider = Provider<SyncScheduler>((ref) {
  final scheduler = SyncScheduler(ref);

  ref.onDispose(() {
    scheduler.dispose();
  });

  return scheduler;
});

/// Provider for last sync time
final lastSyncTimeProvider = FutureProvider<DateTime?>((ref) async {
  final scheduler = ref.watch(syncSchedulerProvider);
  return scheduler.getLastSyncTime();
});
