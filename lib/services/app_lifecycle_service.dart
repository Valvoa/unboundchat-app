// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/storage/owned_file_lock.dart';
import 'battery/battery_service.dart';
import 'hermes/hermes_media_vault.dart';
import 'analytics/sentry_service.dart';
import 'logging/app_logger.dart';
import 'logging/log_events.dart';
import 'logging/log_fields.dart';
import 'logging/performance_monitor_service.dart';

/// Callback type for lifecycle events
typedef LifecycleCallback = Future<void> Function();

/// Service to track app lifecycle state and current conversation
///
/// Also triggers background sync when app goes to background state.
class AppLifecycleService with WidgetsBindingObserver {
  AppLifecycleService({
    required SentryService sentry,
    required PerformanceMonitorService performanceMonitor,
    bool Function()? retainEngineOnActivityDetach,
  }) : _sentry = sentry,
       _performanceMonitor = performanceMonitor,
       _retainEngineOnActivityDetach =
           retainEngineOnActivityDetach ?? (() => false);

  final bool Function() _retainEngineOnActivityDetach;
  final SentryService _sentry;
  final PerformanceMonitorService _performanceMonitor;

  bool _isInitialized = false;

  /// Set by a retirement fence; any later lifecycle event or lease clears it.
  bool _fencedForRetirement = false;
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  int? _currentOpenConversationId;

  /// Callback triggered when app goes to background
  /// Used to trigger quick sync before app suspension
  LifecycleCallback? _onPauseCallback;

  /// Callback triggered when app returns to foreground (resumed state)
  /// Used for session tracking in engagement analytics
  LifecycleCallback? _onResumeCallback;

  /// Debounce timer to prevent rapid pause/resume triggering multiple syncs
  Timer? _pauseDebounceTimer;

  /// Initialize the lifecycle observer
  void initialize() {
    if (_isInitialized) return;
    WidgetsBinding.instance.addObserver(this);
    _isInitialized = true;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null) didChangeAppLifecycleState(state);
  }

  /// Set the callback to trigger when app goes to background
  ///
  /// This is called from the main app to connect sync functionality.
  void setOnPauseCallback(LifecycleCallback? callback) {
    _onPauseCallback = callback;
    AppLogger.instance.event(
      LogEvents.performanceLifecycleCallbackObserved,
      fields: {
        'callback': LogValue.token('pause'),
        'registered': LogValue.flag(callback != null),
      },
    );
  }

  /// Set the callback to trigger when app returns to foreground
  ///
  /// Used for session tracking in engagement analytics.
  void setOnResumeCallback(LifecycleCallback? callback) {
    _onResumeCallback = callback;
    AppLogger.instance.event(
      LogEvents.performanceLifecycleCallbackObserved,
      fields: {
        'callback': LogValue.token('resume'),
        'registered': LogValue.flag(callback != null),
      },
    );
  }

  /// Clear a callback only if [callback] is still the registered one, so a
  /// disposing widget cannot clobber a successor's registration.
  void clearOnPauseCallback(LifecycleCallback callback) {
    if (identical(_onPauseCallback, callback)) {
      setOnPauseCallback(null);
    }
  }

  void clearOnResumeCallback(LifecycleCallback callback) {
    if (identical(_onResumeCallback, callback)) {
      setOnResumeCallback(null);
    }
  }

  /// Dispose the lifecycle observer
  void dispose() {
    if (!_isInitialized) return;
    _pauseDebounceTimer?.cancel();
    _pauseDebounceTimer = null;
    _onPauseCallback = null;
    _onResumeCallback = null;
    WidgetsBinding.instance.removeObserver(this);
    _isInitialized = false;
  }

  /// The native holder asks before destroying this engine (Android idle
  /// retirement). Fences file owners and the battery receiver now, while the
  /// isolate is alive. Returns true only when an earlier ask already fenced,
  /// nothing reattached since, and every engine file owner has closed: a
  /// descriptor left open by a dying isolate stays locked until process exit.
  bool prepareEngineDestroy() {
    final settled = _fencedForRetirement && OwnedFileLock.isEngineDetached;
    _fenceEngineFileOwners();
    BatteryService.suspendForEngineRetirement();
    _fencedForRetirement = true;
    return settled && !OwnedFileLock.hasOpenEngineLocks;
  }

  /// A retirement that lost to new engine work (a lease admitted after the
  /// fence). The engine stays, so its file owners and receivers must too.
  void cancelEngineRetirement() {
    if (!_fencedForRetirement && !OwnedFileLock.isEngineDetached) return;
    _reattachEngine(_lifecycleState);
  }

  void _fenceEngineFileOwners() {
    try {
      HermesMediaVault.detachEngine();
    } finally {
      for (final failure in OwnedFileLock.detachEngine()) {
        AppLogger.instance.event(
          failure.purpose == OwnedFileLockPurpose.workspacePublication
              ? LogEvents.storageWorkspacePublicationDetachDegraded
              : LogEvents.storageEngineLockDetachDegraded,
          fields: {'stage': LogValue.token('engine_detach')},
          error: failure.error,
        );
      }
    }
  }

  void _reattachEngine(AppLifecycleState state) {
    final wasFenced = _fencedForRetirement;
    _fencedForRetirement = false;
    if (wasFenced) BatteryService.resumeAfterEngineReattach();
    if (!OwnedFileLock.isEngineDetached) return;
    OwnedFileLock.reattachEngine();
    HermesMediaVault.reattachEngine();
    AppLogger.instance.event(
      LogEvents.performanceEngineReattachObserved,
      fields: {'toState': LogValue.name(state)},
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached &&
        !_retainEngineOnActivityDetach()) {
      // This must run before telemetry or async callbacks: the isolate may die
      // as soon as the detached notification returns.
      _fenceEngineFileOwners();
    } else if (OwnedFileLock.isEngineDetached || _fencedForRetirement) {
      _reattachEngine(state);
    }
    final previousState = _lifecycleState;
    _lifecycleState = state;

    // Skip no-op transitions (e.g., initial resumed → resumed at startup)
    if (previousState == state) return;

    AppLogger.instance.event(
      LogEvents.performanceLifecycleTransitionObserved,
      fields: {
        'fromState': LogValue.name(previousState),
        'toState': LogValue.name(state),
      },
    );
    _sentry.setTag('lifecycle_state', state.name);

    // Desktop does not reach paused. Treat its inactive/hidden sequence as
    // one background entry; mobile still waits for paused before syncing.
    if (_isPauseState(state) && !_isPauseState(previousState)) {
      _onAppPaused();
    }

    // Trigger resume callback when app returns to foreground
    if (state == AppLifecycleState.resumed &&
        previousState != AppLifecycleState.resumed) {
      _onAppResumed();
    }
  }

  bool _isPauseState(AppLifecycleState state) {
    final isDesktop = switch (defaultTargetPlatform) {
      TargetPlatform.linux ||
      TargetPlatform.macOS ||
      TargetPlatform.windows => true,
      _ => false,
    };
    return state == AppLifecycleState.paused ||
        (isDesktop &&
            (state == AppLifecycleState.inactive ||
                state == AppLifecycleState.hidden));
  }

  /// Called when app transitions to resumed state
  void _onAppResumed() {
    // Start resume performance profiling to diagnose post-resume jank
    _performanceMonitor.beginResumeProfile();

    if (_onResumeCallback != null) {
      AppLogger.instance.event(
        LogEvents.performanceLifecycleCallbackObserved,
        fields: {
          'callback': LogValue.token('resume'),
          'phase': LogValue.token('invoke'),
        },
      );
      _onResumeCallback!().catchError((e, stackTrace) {
        AppLogger.instance.event(
          LogEvents.performanceLifecycleCallbackFailed,
          fields: {'callback': LogValue.token('resume')},
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      });
    }
  }

  /// Called when app enters a background state for its platform
  void _onAppPaused() {
    // Cancel any pending debounce timer
    _pauseDebounceTimer?.cancel();

    // Debounce to prevent rapid pause/resume cycles from triggering multiple syncs
    // Wait 100ms to ensure this is a real pause, not a transient state
    _pauseDebounceTimer = Timer(const Duration(milliseconds: 100), () async {
      // Only trigger if still in background state
      if (!isInForeground && _onPauseCallback != null) {
        AppLogger.instance.event(
          LogEvents.performanceLifecycleCallbackObserved,
          fields: {
            'callback': LogValue.token('pause'),
            'phase': LogValue.token('invoke'),
          },
        );
        try {
          await _onPauseCallback!();
        } catch (e, stackTrace) {
          AppLogger.instance.event(
            LogEvents.performanceLifecycleCallbackFailed,
            fields: {'callback': LogValue.token('pause')},
            error: e,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        }
      }
    });
  }

  /// Check if the app is currently in foreground
  bool get isInForeground => _lifecycleState == AppLifecycleState.resumed;

  /// Check if the app is in background
  bool get isInBackground =>
      _lifecycleState == AppLifecycleState.paused ||
      _lifecycleState == AppLifecycleState.inactive ||
      _lifecycleState == AppLifecycleState.hidden ||
      _lifecycleState == AppLifecycleState.detached;

  /// Get the currently open conversation ID
  int? get currentOpenConversationId => _currentOpenConversationId;

  /// Set the currently open conversation (call when entering a chat)
  void setCurrentConversation(int? conversationId) {
    _currentOpenConversationId = conversationId;
  }

  /// Check if a specific conversation is currently open and visible
  bool isConversationOpen(int conversationId) {
    return isInForeground && _currentOpenConversationId == conversationId;
  }
}

/// Provider for [AppLifecycleService]. Constructed once per Riverpod
/// container; observer is removed and timers cancelled on dispose.
final Provider<AppLifecycleService> appLifecycleServiceProvider =
    Provider<AppLifecycleService>((ref) {
      final service = AppLifecycleService(
        // Android's process holder owns the engine and retires it only through
        // the prepareDestroy handshake (prepareEngineDestroy), so an Activity
        // detach there is never isolate death, with or without a lease.
        retainEngineOnActivityDetach: () => Platform.isAndroid,
        sentry: ref.watch(sentryServiceProvider),
        performanceMonitor: ref.watch(performanceMonitorServiceProvider),
      );
      ref.onDispose(service.dispose);
      return service;
    });
