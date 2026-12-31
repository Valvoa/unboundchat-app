// SPDX-License-Identifier: MIT
import 'services/background/hermes_background_send_provider.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app.dart';
import 'core/storage/desktop_keyring_probe.dart';
import 'services/storage/desktop_preferences.dart';
import 'services/storage/desktop_store_file.dart';
import 'services/storage/windows_secure_store.dart';
import 'features/agent/data/providers/agent_runtime_provider.dart';
import 'features/home/data/retired_home_preference.dart';
import 'features/onboarding/presentation/widgets/startup_retry_boundary.dart';
import 'services/local_data/startup_wait_controller.dart';
import 'services/security/app_lock_service.dart';
import 'l10n/app_localizations.dart';
import 'core/config/locale_provider.dart';
import 'core/config/theme.dart';
import 'core/config/app_chroma.dart';
import 'core/config/typography.dart';
import 'core/config/theme_provider.dart';
import 'core/local_data/startup_recovery_controller.dart';
import 'shared/widgets/error_boundary.dart';
import 'shared/widgets/first_frame.dart';
import 'shared/widgets/startup_storage_unavailable_app.dart';
import 'core/async/bounded.dart';
import 'core/config/agent_test_config.dart';
import 'core/config/backend_build_profile.dart';
import 'core/config/interaction_budgets.dart';
import 'core/database/database_provider.dart';
import 'core/database/database.dart';
import 'core/errors/exceptions.dart';
import 'core/database/database_encryption.dart';
import 'core/local_data/local_data_identity.dart';
import 'core/local_data/local_data_set_aside.dart';
import 'core/local_data/local_data_partition_controller.dart';
import 'core/metrics/ttfm_metric.dart';
import 'services/analytics/analytics_providers.dart';
import 'services/analytics/analytics_service.dart';
import 'services/analytics/crash_report_classifier.dart';
import 'services/analytics/engagement_analytics_service.dart';
import 'services/analytics/sentry_service.dart';
import 'services/analytics/process_exit_reasons.dart';
import 'services/analytics/settings_snapshot.dart';
import 'services/analytics/unclean_shutdown_marker.dart';
import 'services/background/background_streaming_service.dart';
import 'services/agent/runtime/schedule/schedule_headless.dart' as schedule;
import 'services/e2e/device_key_headless.dart' as e2e;
import 'services/backup/backup_scheduler.dart';
import 'services/backup/backup_service.dart';
import 'services/debug_control/account_lifecycle_handler.dart';
import 'services/debug_control/debug_control_server.dart';
import 'services/debug_control/input_dispatcher.dart';
import 'services/debug_control/log_ring_buffer.dart';
import 'services/debug_control/remote_cleanup_tracker.dart';
import 'services/debug_control/session_logger.dart';
import 'services/debug_control/state_inspector.dart';
import 'services/debug_control/step_recorder.dart';
import 'services/debug_control/widget_inspector.dart' as agent_inspector;
import 'services/deep_link/deep_link_service.dart';
import 'services/sync/sync_providers.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/error_throttle_service.dart';
import 'services/logging/flutter_error_console.dart';
import 'services/logging/log_cleanup_service.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';
import 'services/logging/log_settings_provider.dart';
import 'services/logging/performance_monitor_service.dart';
import 'services/logging/platform_failure_diagnosis.dart';
import 'services/logging/startup_zone_errors.dart';
import 'services/local_data/legacy_guest_workspace_service.dart';
import 'services/local_data/riverpod_local_data_partition_hooks.dart';
import 'services/audio/audio_cue_service.dart';
import 'services/subscription/subscription_providers.dart';
import 'services/sync/sync_auth_service.dart';
import 'services/system_tray/system_tray_service.dart';
import 'services/window/window_state_service.dart';

@pragma('vm:entry-point')
Future<void> agentScheduleHeadlessMain() =>
    schedule.agentScheduleHeadlessMain();

/// Android's read-only, on-device encrypted notification preview entry point.
@pragma('vm:entry-point')
Future<void> hermesE2ePreviewMain() => e2e.hermesE2ePreviewMain();

@pragma('vm:entry-point')
void hermesBackgroundSendMain() {
  installPlatformFailureClassifier();
  BackendBuildProfile.validateSelected();
  _main(backgroundSend: true);
}

void main() {
  installPlatformFailureClassifier();
  BackendBuildProfile.validateSelected();
  _main();
}

/// Reports a Flutter framework error through the app's diagnostics.
@visibleForTesting
void handleFlutterError(
  AnalyticsService analytics,
  FlutterErrorDetails details,
) {
  FlutterError.presentError(consoleSafeFlutterErrorDetails(details));
  // Structured successor to AppLogger.instance.error; Sentry's SDK hook
  // remains the capture owner for this framework failure.
  AppLogger.instance.event(
    LogEvents.uiFrameworkErrorFailed,
    error: details.exception,
    stackTrace: details.stack,
    localErrorDetail: false,
  );
  // Remote logging receives only a stable event name and error type.
  analytics.logFatal('flutter_error', details.exception);
}

/// The services the main launch's zone handler reports with once they exist.
typedef _StartupServices = ({
  AnalyticsService analytics,
  SentryService sentry,
  ErrorThrottleService errorThrottle,
});

void _main({bool backgroundSend = false}) {
  // Both entry points can read preferences before logger initialization.
  if (Platform.isWindows || Platform.isLinux) DesktopPreferences.register();
  if (Platform.isWindows) WindowsSecureStore.register();
  AppTypography.registerFontLicenses();
  // TTFM baseline: captured synchronously at process entry so init work
  // doesn't skew the fresh-install time-to-first-message metric (P111).
  final launchedAt = DateTime.now();
  // Monotonic, unlike launchedAt: a wall-clock delta would fold an NTP
  // correction into the startup measurement.
  final startupTotal = Stopwatch()..start();

  // Agent-test harness: a slimmed-down boot path that hosts the local
  // control server and feeds a per-session log directory. Gated by
  // `kDebugMode && --dart-define=AGENT_TEST=true` so a release binary
  // cannot ever take this branch.
  if (AgentTestConfig.isActive) {
    _agentTestMain();
    return;
  }

  // The zone body creates these after its first frame, logger and preference
  // steps. The zone handler reads container only once identityReady is set,
  // and receives its reporting services only through zoneErrors.
  late final ProviderContainer container;
  var identityReady = false;
  final zoneErrors = StartupZoneErrors<_StartupServices>();

  runZonedWithErrorSource(
    () async {
      ensureBindingWithConsoleSafeFlutterErrors();
      final startup = StartupWaitController();
      await paintFirstFrame(
        startupLoadingSurface(null, startup: startup),
        waitForFrame: !backgroundSend,
      );
      final firstFrame = startupTotal.elapsed;

      // Fire-and-forget: records only for fresh installs (no-op once
      // onboarding is completed or the mark already exists).
      _runDetachedStartupStep(
        'first_launch_metric',
        TtfmMetric.markFirstLaunch(launchedAt),
        within: InteractionBudgets.storage,
      );

      // ── Logger admission (storage continues independently) ──
      // File/plugin initialization runs behind the bounded logger buffer.
      final loggerPhase = Stopwatch()..start();
      final loggerSteps = <String, Duration>{};
      Future<T> waitLoggerStep<T>(
        String step,
        Future<T> Function() operation, {
        Duration within = InteractionBudgets.storage,
        void Function()? onRetry,
      }) async {
        final watch = Stopwatch()..start();
        try {
          return await startup.wait(
            step,
            operation,
            within: within,
            onRetry: onRetry,
          );
        } finally {
          loggerSteps[step] = watch.elapsed;
        }
      }

      await waitLoggerStep('logger', AppLogger.instance.start);
      loggerPhase.stop();

      // Riverpod container shared with the widget tree below. Created
      // here so early-init code can read provider-backed services
      // before ChatApp mounts; UncontrolledProviderScope reuses it.
      final preferences = await waitLoggerStep(
        'preferences',
        SharedPreferences.getInstance,
      );
      AppLogger.instance.restoreSettings(preferences);
      container = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
          legacyGuestWorkspacePreferencesProvider.overrideWithValue(
            preferences,
          ),
        ],
      );
      final services = await waitLoggerStep(
        'service_providers',
        () async => (
          analytics: container.read(analyticsServiceProvider),
          sentry: container.read(sentryServiceProvider),
          errorThrottle: container.read(errorThrottleServiceProvider),
        ),
      );
      zoneErrors.publish(services);
      final (:analytics, :sentry, :errorThrottle) = services;

      // Wire AppLogger's remote-analytics sink before any error handlers
      // are installed. AppLogger is exempt from the provider conversion;
      // this hook is how it reaches AnalyticsService without taking a Ref.
      AppLogger.instance.installRemoteSink(analytics);
      AppLogger.instance.installBreadcrumbSink(sentry.addBreadcrumb);

      // A failed Linux keyring must be visible before auth or local-data startup.
      final keyringProbe = await waitLoggerStep(
        'keyring',
        () => Platform.isLinux
            ? probeDesktopKeyring()
            : Future.value(DesktopKeyringProbeResult.available()),
      );
      final keyring = keyringProbe.outcome;
      if (keyring != DesktopKeyringProbeOutcome.available) {
        runApp(
          UncontrolledProviderScope(
            container: container,
            child: StartupStorageUnavailableApp(onClose: () => exit(0)),
          ),
        );
        // This start's receipt: terminal unless the timed-out read succeeds
        // late (the person answers the unlock prompt) and startup goes on.
        startupTotal.stop();
        observeStartupBlockedBySecureStorage(
          keyring,
          loggerSteps: loggerSteps,
          total: startupTotal.elapsed,
        );
        if (!await keyringProbe.lateAvailable) return;
        startupTotal.start();
      }

      // Read the previous run's clean-exit marker before overwriting it, so a
      // hard crash — the whole failure class Windows produces no other signal
      // for — becomes one countable event on the next launch. Detached: the
      // read-then-write pair must stay ordered, but nothing before runApp needs
      // to wait for it. Mobile has no exit path at all, so there the marker
      // also follows foreground/background and Android adds the OS's own
      // record of why the previous process died.
      final uncleanShutdownMarker = UncleanShutdownMarker(
        storage: SharedPreferencesUncleanShutdownMarkerStorage(preferences),
        exitReasons: Platform.isAndroid
            ? const MethodChannelProcessExitReasonSource()
            : null,
      );
      if (Platform.isAndroid || Platform.isIOS) {
        uncleanShutdownMarker.startLifecycleTracking();
      }
      _runDetachedStartupStep('unclean_shutdown_marker', () async {
        final packageInfo = await PackageInfo.fromPlatform();
        await uncleanShutdownMarker.recordLaunch(
          appVersion: packageInfo.version,
          buildNumber: packageInfo.buildNumber,
          platform: Platform.operatingSystem,
        );
      }(), within: InteractionBudgets.storage);

      // Deliver log settings to the running logger for the lifetime of the
      // container. This listener previously lived inside LogSettingsScreen's
      // build method, so a user's choices only reached AppLogger while that
      // screen happened to be mounted — every toggle silently reverted to the
      // boot-time snapshot on navigating away.
      container.listen(logSettingsProvider, (_, next) {
        AppLogger.instance.updateSettings(next);
      }, fireImmediately: true);

      // Supabase initialization restores its persisted local auth session.
      // Select the local partition only after that restoration has completed,
      // and before constructing any database or secure-storage consumer.
      runApp(startupLoadingSurface(container, startup: startup));
      // Retire the device-only landing choice before mounting Home.
      await waitLoggerStep(
        'retired_home_preference',
        cleanupRetiredHomePreference,
      );
      if (Platform.isWindows) {
        await waitLoggerStep(
          'windows_storage',
          () => checkWindowsStoreBeforeAuth(container),
        );
      }
      await waitLoggerStep(
        'auth_restore',
        () => bootstrapOwnedAuthCallbacks(container, analytics),
        within: InteractionBudgets.network,
      );
      await clearPreviousInstallPin(preferences);
      StartupRecoveryController? recoveryOwner;
      final identity = await waitLoggerStep(
        'local_data',
        () => initializeStartupLocalDataIdentity(
          container,
          allowPersistedFallback: false,
          allowBackgroundRecovery: backgroundSend,
          onRecoveryCreated: (owner) {
            recoveryOwner = owner;
            startup.observeRecovery(owner);
          },
        ),
        within: InteractionBudgets.network,
        onRetry: () {
          final owner = recoveryOwner;
          if (owner != null) unawaited(owner.retry());
        },
      );
      identityReady = true;
      await waitLoggerStep(
        'auth_callbacks',
        () => initializeOwnedAuthCallbacks(container),
      );

      // Fire-and-forget: account-scoped startup diagnostics and DB path probe.
      _runDetachedStartupStep(
        'local_data_startup_info',
        AppLogger.instance.observeLocalDataStartupInfo(identity),
        within: InteractionBudgets.storage,
      );
      _runDetachedStartupStep('database_file_resolution', () async {
        await container.read(databaseProvider).resolveDatabaseFile();
        AppLogger.instance.event(LogEvents.storageDatabaseStartupOk);
      }(), within: InteractionBudgets.storage);

      // Fire-and-forget: log cleanup and audio cues (non-critical)
      final logCleanup = container.read(logCleanupServiceProvider);
      logCleanup.initialize();
      _runDetachedStartupStep(
        'log_cleanup',
        logCleanup.runCleanup(),
        within: InteractionBudgets.storage,
      );
      _runDetachedStartupStep(
        'audio_cue_initialization',
        container.read(audioCueServiceProvider).initialize(),
        within: InteractionBudgets.storage,
      );
      // ── Phase 2: Independent services in parallel ──
      final independentServicesPhase = Stopwatch()..start();
      final backupScheduler = BackupScheduler.create();
      await startup.wait(
        'independent_services',
        () => Future.wait([
          container.read(performanceMonitorServiceProvider).initialize(),
          backupScheduler.initialize(),
          if (Platform.isAndroid || Platform.isIOS)
            container.read(backgroundStreamingServiceProvider).initialize(),
        ]),
      );
      independentServicesPhase.stop();
      container.read(hermesBackgroundSendProvider);
      AppLogger.instance.event(
        LogEvents.syncHermesOutboxBackgroundObserved,
        fields: {'backgroundLaunch': LogValue.flag(backgroundSend)},
      );

      // ── Phase 3: Engagement analytics (depends on
      //    AnalyticsService.deviceId from Phase 2) ──
      final engagementAnalyticsPhase = Stopwatch()..start();
      final engagement = container.read(engagementAnalyticsServiceProvider);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _runDetachedStartupStep('engagement_startup_events', () async {
          await analytics.initialize();
          await engagement.initialize();
          await Future.wait([
            engagement.recordInstall(),
            engagement.onSessionStart(),
          ]);
        }(), within: InteractionBudgets.network);
      });
      engagementAnalyticsPhase.stop();

      // ── Phase 4: Desktop services in parallel ──
      final desktopServicesPhase = Stopwatch()..start();
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final systemTray = container.read(systemTrayServiceProvider);
        // Window close and tray Quit ask about the same running work.
        final exitGuard = container.read(desktopExitGuardProvider);
        systemTray.exitGuard = exitGuard;
        await startup.wait(
          'desktop_services',
          () => Future.wait([
            _attributeStartupStep('window_state_initialization', () async {
              await WindowStateService.initialize();
              WindowStateService.addListener(
                WindowStateListener(
                  systemTrayService: systemTray,
                  exitGuard: exitGuard,
                ),
              );
            }()),
            systemTray.initialize(),
          ]),
        );
      }
      // Zero is a truthful duration on mobile, where this phase is skipped.
      desktopServicesPhase.stop();

      // Replace the default red error screen with a user-friendly widget
      // in release mode. Debug mode keeps the default for developer visibility.
      if (kReleaseMode) {
        ErrorWidget.builder = (FlutterErrorDetails details) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text('Something went wrong.', textAlign: TextAlign.center),
            ),
          );
        };
      }

      FlutterError.onError = (details) =>
          handleFlutterError(analytics, details);

      PlatformDispatcher.instance.onError = (error, stack) {
        // Handle permanent auth token revocation gracefully
        // (not a crash — clear broken session so user can re-authenticate)
        if (SyncAuthService.isUnrecoverableAuthError(error)) {
          AppLogger.instance.event(
            LogEvents.authSessionRecoveryDegraded,
            fields: {
              'source': LogValue.token('platform'),
              'reason': LogValue.token('refresh_token_revoked'),
            },
            error: error,
          );
          _handleUnrecoverableAuthError(container);
          return true;
        }

        // Transient auth network errors (e.g., DNS failure during
        // auto token refresh while offline) — log locally, skip Sentry
        if (SyncAuthService.isTransientAuthNetworkError(error)) {
          final throttle = errorThrottle.shouldLogError(
            error,
            eventLabel: 'transient_auth',
          );
          if (throttle.shouldLog) {
            AppLogger.instance.event(
              LogEvents.authSessionRecoveryDegraded,
              fields: {
                'source': LogValue.token('platform'),
                'reason': LogValue.token('transient_network'),
              },
              error: error,
            );
          } else if (throttle.throttleMessage != null) {
            AppLogger.instance.event(
              LogEvents.performanceErrorThrottleDegraded,
              fields: {
                'source': LogValue.token('platform_transient_auth'),

                // Guarded rather than asserted: these are non-null exactly when a

                // throttle message exists, but this runs inside the error handler,

                // and a null here would crash the crash path itself.
                if (throttle.count != null)
                  'count': LogValue.count(throttle.count!),

                if (throttle.errorCode != null)
                  'errorCode': LogValue.errorCode(throttle.errorCode!),
              },
            );
          }
          return true;
        }

        if (_suppressExpectedNonCrash(error, stack, 'Platform error')) {
          return true;
        }

        // Check if this error should be throttled (prevents log flooding)
        final throttleResult = errorThrottle.shouldLogError(
          error,
          eventLabel: 'platform_error',
        );

        if (throttleResult.shouldLog) {
          // Local transports preserve error type and stack shape, never
          // exception text. This is the structured successor to
          // AppLogger.instance.error; Sentry's SDK-owned platform hook
          // captures the crash after this handler returns.
          AppLogger.instance.event(
            LogEvents.uiPlatformErrorFailed,
            error: error,
            stackTrace: stack,
            localErrorDetail: true,
          );
          analytics.logFatal('platform_error', error);
        } else if (throttleResult.throttleMessage != null) {
          // Keep a bounded, countable signal alive while suppression persists.
          AppLogger.instance.event(
            LogEvents.performanceErrorThrottleDegraded,
            fields: {
              'source': LogValue.token('platform_error'),

              // Guarded rather than asserted: these are non-null exactly when a

              // throttle message exists, but this runs inside the error handler,

              // and a null here would crash the crash path itself.
              if (throttleResult.count != null)
                'count': LogValue.count(throttleResult.count!),

              if (throttleResult.errorCode != null)
                'errorCode': LogValue.errorCode(throttleResult.errorCode!),
            },
          );
        }
        // Silently suppress if throttled (no message)

        return true;
      };

      // Initialize Sentry (wraps runApp to capture framework errors)
      // Resolve the lock before ChatApp can cover home with another spinner.
      // A stalled biometric/keystore read keeps this same safe retry surface.
      await startup.wait('app_lock', () => waitForStartupAppLock(container));
      DesktopStore.startup = null;
      await startup.wait(
        'sentry',
        () => sentry.initialize(() {
          runApp(
            UncontrolledProviderScope(
              container: container,
              child: const ErrorBoundary(child: ChatApp()),
            ),
          );
          _scheduleAnalyticsReplayAfterFirstFrame(analytics);
        }),
      );

      // One terminal startup observation. Detached startup steps are
      // deliberately excluded: they are already fire-and-forget, so folding
      // them in would measure the scheduler rather than the startup path.
      startupTotal.stop();
      AppLogger.instance.event(
        LogEvents.performanceStartupObserved,
        fields: startupTimingFields(
          logger: loggerPhase.elapsed,
          firstFrame: backgroundSend ? null : firstFrame,
          loggerSteps: loggerSteps,
          independentServices: independentServicesPhase.elapsed,
          engagementAnalytics: engagementAnalyticsPhase.elapsed,
          desktopServices: desktopServicesPhase.elapsed,
          total: startupTotal.elapsed,
        ),
      );

      // The snapshot reads a dozen preferences and providers, so it lives in
      // its own file and runs detached — it must never delay a frame.
      _runDetachedStartupStep(
        'settings_snapshot',
        emitSettingsSnapshot(
          container: container,
          preferences: preferences,
          identity: identity,
          analytics: analytics,
          sentry: sentry,
        ),
        within: InteractionBudgets.network,
      );
    },
    zoneErrors.handler(
      first: (error, stack) {
        // Handle permanent auth token revocation gracefully
        // (not a crash — clear broken session so user can re-authenticate)
        if (SyncAuthService.isUnrecoverableAuthError(error)) {
          AppLogger.instance.event(
            LogEvents.authSessionRecoveryDegraded,
            fields: {
              'source': LogValue.token('zone'),
              'reason': LogValue.token('refresh_token_revoked'),
            },
            error: error,
          );
          // Startup owns auth/partition recovery until its fence is released.
          if (identityReady) _handleUnrecoverableAuthError(container);
          return true;
        }
        // The report's transient-auth branch needs the throttle service.
        return !SyncAuthService.isTransientAuthNetworkError(error) &&
            _suppressExpectedNonCrash(error, stack, 'Zone error');
      },
      (services, error, stack, tag) {
        final (:analytics, :sentry, :errorThrottle) = services;
        // Transient auth network errors (e.g., DNS failure during
        // auto token refresh while offline) — log locally, skip Sentry
        if (SyncAuthService.isTransientAuthNetworkError(error)) {
          final throttle = errorThrottle.shouldLogError(
            error,
            eventLabel: 'transient_auth',
          );
          if (throttle.shouldLog) {
            AppLogger.instance.event(
              LogEvents.authSessionRecoveryDegraded,
              fields: {
                'source': LogValue.token('zone'),
                'reason': LogValue.token('transient_network'),
              },
              error: error,
            );
          } else if (throttle.throttleMessage != null) {
            AppLogger.instance.event(
              LogEvents.performanceErrorThrottleDegraded,
              fields: {
                'source': LogValue.token('zone_transient_auth'),
                // Guarded rather than asserted: these are non-null exactly when a
                // throttle message exists, but this runs inside the error handler,
                // and a null here would crash the crash path itself.
                if (throttle.count != null)
                  'count': LogValue.count(throttle.count!),
                if (throttle.errorCode != null)
                  'errorCode': LogValue.errorCode(throttle.errorCode!),
              },
            );
          }
          return;
        }

        // Check if this error should be throttled (prevents log flooding)
        final throttleResult = errorThrottle.shouldLogError(
          error,
          eventLabel: 'zone_error',
        );

        if (throttleResult.shouldLog) {
          // Local and remote transports preserve error type and stack shape,
          // never exception text.
          AppLogger.instance.event(
            LogEvents.uiZoneErrorFailed,
            fields: {'stage': LogValue.token('running'), ...sourceField(tag)},
            error: error,
            stackTrace: stack,
            localErrorDetail: true,
          );
          analytics.logFatal('zone_error', error);
          sentry.captureException(error, stack, 'zone_error');
        } else if (throttleResult.throttleMessage != null) {
          // Keep a bounded, countable signal alive while suppression persists.
          AppLogger.instance.event(
            LogEvents.performanceErrorThrottleDegraded,
            fields: {
              'source': LogValue.token('zone_error'),
              // Guarded rather than asserted: these are non-null exactly when a
              // throttle message exists, but this runs inside the error handler,
              // and a null here would crash the crash path itself.
              if (throttleResult.count != null)
                'count': LogValue.count(throttleResult.count!),
              if (throttleResult.errorCode != null)
                'errorCode': LogValue.errorCode(throttleResult.errorCode!),
            },
          );
        }
        // Silently suppress if throttled (no message)
      },
    ),
  );
}

void _runDetachedStartupStep<T>(
  String step,
  Future<T> future, {
  required Duration within,
}) {
  runDetachedAction(
    event: LogEvents.performanceStartupStepFailed,
    within: within,
    fields: {'step': LogValue.token(step)},
    action: () async {
      await future;
    },
  );
}

void _scheduleAnalyticsReplayAfterFirstFrame(AnalyticsService analytics) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    _runDetachedStartupStep(
      'analytics_remote_replay',
      () async {
        await analytics.initialize();
        await analytics.replayAfterStartup();
      }(),
      within: InteractionBudgets.network + InteractionBudgets.storage,
    );
  });
}

Future<T> _attributeStartupStep<T>(String step, Future<T> future) {
  return future.onError((Object error, StackTrace stackTrace) {
    AppLogger.instance.event(
      LogEvents.performanceStartupStepFailed,
      fields: {'step': LogValue.token(step)},
      error: error,
      stackTrace: stackTrace,
    );
    Error.throwWithStackTrace(error, stackTrace);
  });
}

bool _suppressExpectedNonCrash(
  Object error,
  StackTrace? stackTrace,
  String source,
) {
  final reason = CrashReportClassifier.suppressionReason(error, stackTrace);
  if (reason == null) return false;

  AppLogger.instance.event(
    LogEvents.uiExpectedNonCrashDegraded,
    fields: {
      'source': LogValue.token(source),
      'reason': LogValue.token(reason),
    },
  );
  return true;
}

/// Slimmed-down entry point used when `AgentTestConfig.isActive`.
///
/// Skips Sentry, RevenueCat, system tray, deep links, engagement analytics,
/// and the foreground-task / window-state services so a session boots in
/// under a second. Hosts the [DebugControlServer] on `127.0.0.1:8765`
/// before [runApp] returns, so the launcher script can poll the port to
/// know the app is ready.
void _agentTestMain() {
  // The session logger exists only after the first frame.
  final zoneErrors = StartupZoneErrors<SessionLogger>();

  runZonedGuarded(
    () async {
      ensureBindingWithConsoleSafeFlutterErrors();
      final startup = StartupWaitController();
      await paintFirstFrame(startupLoadingSurface(null, startup: startup));

      // 1. Open session directory FIRST so subsequent log lines are
      // captured. AppLogger.init() can then forward into our sink. The
      // SessionLogger + LogRingBuffer are constructed eagerly BEFORE
      // the ProviderContainer because the AppLogger session sink must
      // be installed before any log line is emitted, and the static
      // `attachIfActive` helper on SessionLogger relies on the
      // registered binding being in place before any API service is
      // built. Both are then registered as `overrideWithValue` so any
      // downstream `ref.read(sessionLoggerProvider)` returns the same
      // instance.
      final ringBuffer = LogRingBuffer();
      final sessionLogger = SessionLogger(ringBuffer: ringBuffer);
      zoneErrors.publish(sessionLogger);
      SessionLogger.registerForStaticHelpers(sessionLogger);
      await startup.wait('session_logger', sessionLogger.start);

      // 2. Logger + the minimum services we still need.
      await startup.wait('logger', AppLogger.instance.start);
      AppLogger.instance.installSessionSink(sessionLogger.writeAppLog);
      AppLogger.instance.event(LogEvents.toolsHarnessObserved);

      // 3. Riverpod container with deterministic Pro override and
      // pre-constructed debug-control instances overridden in.
      final preferences = await startup.wait(
        'preferences',
        SharedPreferences.getInstance,
      );
      AppLogger.instance.restoreSettings(preferences);
      final container = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
          agentTestProOverrideProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          logRingBufferProvider.overrideWithValue(ringBuffer),
          sessionLoggerProvider.overrideWithValue(sessionLogger),
          legacyGuestWorkspacePreferencesProvider.overrideWithValue(
            preferences,
          ),
        ],
      );

      // Keep the debug entry point behind the same auth and recovery gate.
      final keyringProbe = await startup.wait(
        'keyring',
        () => Platform.isLinux
            ? probeDesktopKeyring()
            : Future.value(DesktopKeyringProbeResult.available()),
      );
      final keyring = keyringProbe.outcome;
      if (keyring != DesktopKeyringProbeOutcome.available) {
        runApp(
          UncontrolledProviderScope(
            container: container,
            child: StartupStorageUnavailableApp(onClose: () => exit(0)),
          ),
        );
        if (!await keyringProbe.lateAvailable) return;
      }
      runApp(startupLoadingSurface(container, startup: startup));
      // Retire the device-only landing choice before mounting Home.
      await startup.wait(
        'retired_home_preference',
        cleanupRetiredHomePreference,
      );
      if (Platform.isWindows) {
        await startup.wait(
          'windows_storage',
          () => checkWindowsStoreBeforeAuth(container),
        );
      }
      await startup.wait(
        'auth_restore',
        () => bootstrapOwnedAuthCallbacks(
          container,
          container.read(analyticsServiceProvider),
        ),
        within: InteractionBudgets.network,
      );
      await clearPreviousInstallPin(preferences);
      StartupRecoveryController? recoveryOwner;
      final identity = await startup.wait(
        'local_data',
        () => initializeStartupLocalDataIdentity(
          container,
          allowPersistedFallback: true,
          onRecoveryCreated: (owner) {
            recoveryOwner = owner;
            startup.observeRecovery(owner);
          },
        ),
        within: InteractionBudgets.network,
        onRetry: () {
          final owner = recoveryOwner;
          if (owner != null) unawaited(owner.retry());
        },
      );
      await startup.wait(
        'auth_callbacks',
        () => initializeOwnedAuthCallbacks(container),
      );
      _runDetachedStartupStep(
        'agent_test_local_data_startup_info',
        AppLogger.instance.observeLocalDataStartupInfo(identity),
        within: InteractionBudgets.storage,
      );
      _runDetachedStartupStep(
        'agent_test_database_file_resolution',
        container.read(databaseProvider).resolveDatabaseFile(),
        within: InteractionBudgets.storage,
      );

      // 4. Wire framework + zone errors into the session error log.
      FlutterError.onError = (details) {
        FlutterError.presentError(consoleSafeFlutterErrorDetails(details));
        sessionLogger.writeError(
          'FlutterError',
          details.exception,
          details.stack,
        );
        AppLogger.instance.event(
          LogEvents.uiFrameworkErrorFailed,
          error: details.exception,
          stackTrace: details.stack,
          localErrorDetail: true,
        );
      };
      PlatformDispatcher.instance.onError = (error, stack) {
        sessionLogger.writeError('PlatformError', error, stack);
        AppLogger.instance.event(
          LogEvents.uiPlatformErrorFailed,
          error: error,
          stackTrace: stack,
          localErrorDetail: true,
        );
        return true;
      };

      // 5. Build inspectors + start the control server.
      final widgetInspector = agent_inspector.WidgetInspector(
        repaintBoundaryKey: AgentTestConfig.repaintBoundaryKey,
        sessionLogger: sessionLogger,
      );
      final stateInspector = StateInspector(container);
      final inputDispatcher = InputDispatcher(
        navigatorKey: AgentTestConfig.navigatorKey,
      );
      final accountLifecycleHandler = AccountLifecycleHandler(
        container: container,
      );
      final stepRecorder = StepRecorder(
        widgetInspector: widgetInspector,
        sessionLogger: sessionLogger,
        ringBuffer: ringBuffer,
      );
      RemoteCleanupTracker.instance.attachSessionLogger(sessionLogger);
      RemoteCleanupTracker.instance.reset();
      final server = DebugControlServer(
        container: container,
        widgetInspector: widgetInspector,
        stateInspector: stateInspector,
        inputDispatcher: inputDispatcher,
        accountLifecycleHandler: accountLifecycleHandler,
        stepRecorder: stepRecorder,
        sessionLogger: sessionLogger,
        ringBuffer: ringBuffer,
      );
      await startup.wait('control_server', server.start);
      await startup.wait('app_lock', () => waitForStartupAppLock(container));
      DesktopStore.startup = null;

      // 6. Run the app under the existing container — no Sentry wrap.
      runApp(
        UncontrolledProviderScope(
          container: container,
          child: const ErrorBoundary(child: ChatApp()),
        ),
      );
      _scheduleAnalyticsReplayAfterFirstFrame(
        container.read(analyticsServiceProvider),
      );
    },
    zoneErrors.handler((sessionLogger, error, stack, _) {
      sessionLogger.writeError('ZoneError', error, stack);
      AppLogger.instance.event(
        LogEvents.uiZoneErrorFailed,
        fields: {'stage': LogValue.token('running')},
        error: error,
        stackTrace: stack,
        localErrorDetail: true,
      );
    }),
  );
}

/// Reuses the app's existing loading boundary without constructing ChatApp.
@visibleForTesting
Widget startupLoadingSurface(
  ProviderContainer? container, {
  StartupWaitController? startup,
}) {
  final child = Consumer(
    builder: (context, ref, child) {
      final settings = ref.watch(themeSettingsProvider);
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: ref.watch(localeProvider),
        localeListResolutionCallback: AppLocales.resolvePreferredLocales,
        supportedLocales: AppLocales.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        theme: settings.seedColor == null
            ? AppTheme.buildLight()
            : AppTheme.fromSeed(settings.seedColor!, Brightness.light),
        darkTheme: settings.seedColor == null
            ? AppTheme.buildDark()
            : AppTheme.fromSeed(settings.seedColor!, Brightness.dark),
        themeMode: settings.themeMode,
        home: startup == null
            ? const Scaffold(body: LocalDataBoundary(isError: false))
            : ListenableBuilder(
                listenable: startup,
                builder: (context, child) {
                  final failure = container == null
                      ? null
                      : _startupDatabaseFailures[container];
                  final failed = startup.state == StartupWaitState.failed;
                  return Scaffold(
                    backgroundColor: failed ? context.chroma.canvas : null,
                    body: startup.needsRetry
                        ? StartupRetryBoundary(
                            onRetry: startup.retry,
                            reason: failure?.error.reason.token,
                            errorCode:
                                failure?.error.errorCode ?? startup.errorCode,
                            error: startup.error,
                            step: startup.step,
                            failedAttempts: startup.attempt,
                            retryUnavailable: startup.retryUnavailable,
                            databaseFailure: failure?.error,
                            confirmationReason: failure?.windowsRecovery == null
                                ? null
                                : AppLocalizations.of(
                                    context,
                                  )!.startupStartFreshDeviceKeys,
                            onStartFresh:
                                container == null ||
                                    failure?.error.identity == null
                                ? null
                                : () => _setAsideStartupLocalData(
                                    container,
                                    reason: failure?.error.reason.token,
                                    expectedActiveIdentity:
                                        failure?.activeIdentity,
                                    expectedFailure: failure?.error,
                                  ),
                            isSlow: startup.state == StartupWaitState.slow,
                            restartRequired:
                                failed && startup.step == 'auth_restore',
                            onCloseApp: () => exit(0),
                          )
                        : const LocalDataBoundary(isError: false),
                  );
                },
              ),
      );
    },
  );
  return container == null
      ? ProviderScope(child: child)
      : UncontrolledProviderScope(container: container, child: child);
}

final _startupDatabaseFailures =
    Expando<
      ({
        DatabaseEncryptionException error,
        LocalDataIdentity activeIdentity,
        Future<bool> Function()? windowsRecovery,
        bool Function() hasSession,
      })
    >();

/// Stop before auth can mistake an inaccessible session for a signed-out
/// device. Retry always rechecks DPAPI before any database is opened.
@visibleForTesting
Future<void> checkWindowsStoreBeforeAuth(ProviderContainer container) async {
  _startupDatabaseFailures[container] = null;
  final recovery = await WindowsSecureStore().checkForRecovery();
  if (recovery == null) return;
  const guest = LocalDataIdentity.guest();
  // Bind a fresh failure to this attempt. Confirmation checks its identity.
  final error = const DatabaseEncryptionException(
    'The device key store cannot be read',
    reason: DatabaseEncryptionReason.missingKey,
  ).forIdentity(guest);
  _startupDatabaseFailures[container] = (
    error: error,
    activeIdentity: guest,
    windowsRecovery: recovery,
    hasSession: () => true, // Guest recovery runs before authentication.
  );
  throw error;
}

Future<bool> _setAsideStartupLocalData(
  ProviderContainer container, {
  String? reason,
  LocalDataIdentity? expectedActiveIdentity,
  DatabaseEncryptionException? expectedFailure,
  LocalDataIdentity? pendingIdentity,
  bool Function()? isCurrent,
}) async {
  var serviceStarted = false;
  final watch = Stopwatch()..start();
  try {
    if (!(isCurrent?.call() ?? true)) {
      throw StateError('Startup set-aside authority expired');
    }
    final activeIdentity = container.read(localDataIdentityProvider);
    final identity = reason == null
        ? pendingIdentity ?? activeIdentity
        : expectedFailure?.identity;
    final initial = _startupDatabaseFailures[container];
    if (reason != null &&
        (activeIdentity != expectedActiveIdentity ||
            initial?.activeIdentity != expectedActiveIdentity ||
            !identical(initial?.error, expectedFailure))) {
      throw StateError('Startup failure authority changed');
    }
    if (identity == null) {
      throw StateError('Startup failure has no partition identity');
    }
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    if (reason == null && !await LocalDataSetAside.hasPending(file)) {
      return true;
    }
    final package = await PackageInfo.fromPlatform();
    final windowsRecovery = initial?.windowsRecovery;
    if (windowsRecovery != null && reason != null) {
      final plain = await DatabaseEncryptionManager.hasPlaintextHeader(file);
      final current = _startupDatabaseFailures[container];
      if (plain ||
          container.exists(databaseProvider) ||
          !identical(current?.error, expectedFailure)) {
        throw StateError('Windows startup recovery unavailable');
      }
      try {
        if (!await windowsRecovery()) return true;
      } on DesktopStoreFailure catch (failure) {
        // The store logged this refusal. Recheck on the Retry-only path
        // instead of keeping a stale Start fresh action on screen.
        if (failure.reason == 'dpapi_refused') return true;
        rethrow;
      }
      serviceStarted = true;
      await LocalDataSetAside().run(
        database: file,
        identity: identity,
        reason: reason,
        appVersion: '${package.version}+${package.buildNumber}',
      );
      return true;
    }
    void checkAuthority() {
      final failed = _startupDatabaseFailures[container];
      if (!(isCurrent?.call() ?? true) ||
          container.read(localDataIdentityProvider) != activeIdentity ||
          (reason != null &&
              (!identical(failed?.error, expectedFailure) ||
                  failed?.hasSession() != true))) {
        throw StateError('Startup set-aside authority changed');
      }
    }

    serviceStarted = true;
    await LocalDataSetAside().run(
      database: file,
      identity: identity,
      reason: reason,
      appVersion: '${package.version}+${package.buildNumber}',
      checkAuthority: checkAuthority,
      withClosedPartition: (preserve) async {
        // Rebuilding an unopened account would hide the lost-key prompt.
        if (reason == null &&
            identity.isAuthenticated &&
            !container.exists(databaseProvider)) {
          await preserve();
          return;
        }
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .replaceActiveDatabase(
              install: () async {
                checkAuthority();
                await preserve();
              },
              canResumePreviousDatabase: (_) => false,
            );
        if (!result.success) {
          throw StateError('Startup set-aside partition operation failed');
        }
      },
    );
    return true;
  } catch (error, stack) {
    if (!serviceStarted) {
      AppLogger.instance.event(
        LogEvents.storageLocalDataSetAsideFailed,
        fields: {
          'reason': LogValue.token(reason ?? 'unknown'),
          'partitionKind': LogValue.token(
            expectedFailure?.identity == null
                ? 'unknown'
                : expectedFailure!.identity!.isGuest
                ? 'guest'
                : 'account',
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'filesMoved': LogValue.count(0),
          'totalBytes': LogValue.count(0),
          'keySetAside': LogValue.flag(false),
          'errorCode': LogValue.errorCode(AppErrorCode.localDataSetAsideFailed),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stack,
      );
    }
    return false;
  }
}

/// Shared production/debug startup boundary, also exercised with fake recovery.
@visibleForTesting
Future<LocalDataIdentity> initializeStartupLocalDataIdentity(
  ProviderContainer container, {
  required bool allowPersistedFallback,
  StartupRecoveryController? recovery,
  SupabaseClient? restoredClient,
  void Function(StartupRecoveryController owner)? onRecoveryCreated,
  Future<void> Function(
    LocalDataAccountErasureIntent intent, {
    required bool retryHermesCleanup,
  })?
  deleteRemoteAccount,
  bool? isolateSurvivesActivityDetach,
  bool allowBackgroundRecovery = false,
  Future<bool> Function(LocalDataIdentity identity)? hasPendingSetAside,
}) async {
  // Android's process holder owns the engine and retires it only through its
  // prepareDestroy handshake, so an Activity detach there (Home under Don't
  // keep activities, a picker, another host taking over) is background, not
  // isolate death. Elsewhere detached still ends this isolate's authority.
  _startupDatabaseFailures[container] = null;
  final survivesDetach = isolateSurvivesActivityDetach ?? Platform.isAndroid;
  SupabaseClient? client = restoredClient;
  try {
    client ??= Supabase.instance.client;
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.storageLocalDataClientObserved,
      fields: {'available': LogValue.flag(false)},
      // A build without a backend has no client by design, not by failure.
      error: BackendBuildProfile.selected.isConfigured ? error : null,
    );
  }

  StartupRecoveryController? activeOwner;
  var authEpoch = 0;
  var observedUserId = client?.auth.currentUser?.id;
  int? localSignOutEpoch;
  var detached = false;
  // Subscribe before starting recovery, including the first intent read.
  final authChanges = client?.auth.onAuthStateChange.listen(
    (event) {
      final userId = event.session?.user.id;
      if (userId == observedUserId) return;
      observedUserId = userId;
      // The same cutover may finish its own local sign-out. Any other change,
      // including A -> B -> A, retires it permanently.
      if (userId == null && localSignOutEpoch == authEpoch) return;
      authEpoch++;
      activeOwner?.invalidate();
    },
    onError: (Object error, StackTrace stackTrace) {
      detached = true;
      authEpoch++;
      activeOwner?.invalidate();
      AppLogger.instance.event(
        LogEvents.storageLocalDataPartitionRetryFailed,
        error: error,
        stackTrace: stackTrace,
      );
    },
  );
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      if (state == AppLifecycleState.detached && !survivesDetach) {
        detached = true;
        activeOwner?.invalidate();
      } else {
        activeOwner?.setForeground(
          allowBackgroundRecovery || state == AppLifecycleState.resumed,
        );
      }
    },
  );
  Future<void>? previousAttempt;
  try {
    while (!detached) {
      final capturedEpoch = authEpoch;
      final capturedUserId = client?.auth.currentUser?.id;
      var expectedUserId = capturedUserId;
      bool current() =>
          !detached &&
          capturedEpoch == authEpoch &&
          client?.auth.currentUser?.id == expectedUserId;
      final owner =
          recovery ??
          createStartupAccountRecovery(
            container,
            isCurrent: current,
            waitForPreviousAttempt: previousAttempt,
            restoredUserId: capturedUserId,
            deleteRemoteAccount:
                deleteRemoteAccount ??
                (client == null
                    ? null
                    : (intent, {required retryHermesCleanup}) =>
                          SyncAuthService.resumeRemoteAccountDeletionForIntent(
                            client!,
                            intent,
                            retryHermesCleanup: retryHermesCleanup,
                          )),
            clearRestoredAuthStorage: client == null
                ? null
                : (intent) async {
                    if (!current()) {
                      throw StateError('Startup recovery authority expired');
                    }
                    // The durable intent can belong to a different account than the
                    // restored session. Finishing that intent must not sign it out.
                    final erasedUserId = intent.identity.userId;
                    if (erasedUserId != capturedUserId ||
                        capturedUserId == null) {
                      return;
                    }
                    // No await may separate this identity check and signOut.
                    localSignOutEpoch = capturedEpoch;
                    expectedUserId = null;
                    try {
                      await client!.auth.signOut(scope: SignOutScope.local);
                    } catch (error) {
                      // A failed local sign-out must not retire its own retry
                      // authority. It still cannot adopt a replacement session.
                      final remainingUserId = client!.auth.currentUser?.id;
                      if (capturedEpoch == authEpoch &&
                          (remainingUserId == capturedUserId ||
                              remainingUserId == null)) {
                        expectedUserId = remainingUserId;
                      }
                      localSignOutEpoch = null;
                      rethrow;
                    }
                    if (!current()) {
                      throw StateError('Startup recovery authority expired');
                    }
                  },
          );
      recovery = null;
      activeOwner = owner;
      onRecoveryCreated?.call(owner);
      final state = WidgetsBinding.instance.lifecycleState;
      owner.setForeground(
        allowBackgroundRecovery ||
            state == null ||
            state == AppLifecycleState.resumed,
      );
      try {
        unawaited(owner.retry());
        if (!await owner.whenReady || !owner.isReady || !current()) {
          if (capturedEpoch != authEpoch && !detached) continue;
          throw StateError('Startup recovery authority expired');
        }
        // The listener remains live through every mandatory continuation.
        final identityNotifier = container.read(
          localDataIdentityProvider.notifier,
        );
        final identity = client != null
            ? expectedUserId == null
                  ? const LocalDataIdentity.guest()
                  : LocalDataIdentity.authenticated(expectedUserId!)
            : allowPersistedFallback
            ? await identityNotifier.initializeFromPersistedIdentity()
            : const LocalDataIdentity.guest();
        if (!current()) continue;
        // Account startup also opens Guest. Resume either partition's durable
        // consent before opening it, even if its main file has already moved.
        for (final pendingIdentity in {
          const LocalDataIdentity.guest(),
          identity,
        }) {
          final pendingSetAside =
              await (hasPendingSetAside?.call(pendingIdentity) ??
                  AppDatabase.getDatabaseFile(
                    identity: pendingIdentity,
                  ).then(LocalDataSetAside.hasPending));
          if (!current()) break;
          if (pendingSetAside) {
            if (container.read(localDataIdentityProvider) != identity) {
              if (container.exists(localDataPartitionControllerProvider)) {
                throw StateError('Pending set-aside identity is not active');
              }
              await identityNotifier.activate(identity);
            }
            if (!current()) break;
            if (!await _setAsideStartupLocalData(
              container,
              pendingIdentity: pendingIdentity,
              isCurrent: current,
            )) {
              throw StateError('Startup set-aside remains incomplete');
            }
          }
        }
        if (!current()) continue;
        if (container.exists(localDataPartitionControllerProvider)) {
          // Keep the old identity in place until the serialized switch owns it.
          final partition = await container
              .read(localDataPartitionControllerProvider.notifier)
              .finishStartupRecovery(identity, isCurrent: current);
          if (!current()) continue;
          if (!partition.isReady || partition.activeIdentity != identity) {
            throw StateError('Startup partition remains blocked');
          }
        } else {
          await identityNotifier.activate(identity);
          if (!current()) continue;
          await container
              .read(localDataSyncConfirmationProvider.notifier)
              .activate(identity);
          if (!current()) continue;
        }
        final partitionController = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        await container.read(backupServiceProvider).recoverPendingRestore();
        if (!current()) continue;
        await resumePendingSyncGenerationReconciliation(
          container,
          isCurrent: current,
        );
        if (!current()) continue;
        await reconcileStartupTaskReminders(container, isCurrent: current);
        if (!current()) continue;
        if (client != null) {
          // Interactive sign-in switches partitions itself after verification.
          container
              .read(authDepartureCoordinatorProvider)
              .followAuthenticatedIdentity(partitionController, client.auth);
        }
        AppLogger.instance.event(
          LogEvents.storageLocalDataPartitionOk,
          fields: {'identityKind': LogValue.name(identity.kind)},
        );
        return identity;
      } catch (error) {
        if (!retireStartup(error, detached, capturedEpoch, authEpoch)) rethrow;
      } finally {
        // Carry this real settlement into the next gate, not its timeout.
        previousAttempt = owner.whenSettled;
        owner.dispose();
        activeOwner = null;
      }
    }
    throw StateError('Startup recovery authority expired');
  } on DatabaseEncryptionException catch (error) {
    _startupDatabaseFailures[container] = (
      error: error,
      activeIdentity: container.read(localDataIdentityProvider),
      windowsRecovery: null,
      hasSession: () =>
          error.identity?.isGuest == true ||
          (error.identity?.isAuthenticated == true &&
              client?.auth.currentUser?.id == error.identity?.userId),
    );
    if (container.exists(databaseProvider)) {
      try {
        await container.read(databaseProvider).close();
      } on DatabaseEncryptionException catch (closeError) {
        // Drift's failed LazyDatabase returns its settled open error from
        // close too. It never acquired a native handle in this case.
        if (!identical(closeError, error)) rethrow;
        AppLogger.instance.event(
          LogEvents.storageDatabaseCloseDegraded,
          error: closeError,
        );
      }
    }
    // Drift caches a failed lazy open. Retire only after its real failure has
    // settled; a deadline alone never permits replacing a live key/migration.
    // Retry opens the same files with the same stored key, without erasing data.
    container.invalidate(databaseProvider);
    rethrow;
  } finally {
    detached = true;
    lifecycle.dispose();
    if (authChanges != null) {
      runDetachedAction(
        event: LogEvents.storageLocalDataObserverCleanupDegraded,
        within: InteractionBudgets.storage,
        action: authChanges.cancel,
      );
    }
  }
}

void _handleUnrecoverableAuthError(ProviderContainer container) {
  _runDetachedStartupStep(
    'unrecoverable_auth_recovery',
    recoverUnrecoverableAuthSession(container),
    within: InteractionBudgets.storage,
  );
}
