// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const performanceBoundedOperationTimedOut = LogEvent(
  LogSubsystem.performance,
  'bounded_operation',
  LogOutcome.timedOut,
  category: LogCategory.performance,
);

const performanceBoundedOperationDegraded = LogEvent(
  LogSubsystem.performance,
  'bounded_operation',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

const performanceRenderModeObserved = LogEvent(
  LogSubsystem.performance,
  'render_mode',
  LogOutcome.observed,
  category: LogCategory.general,
);

const performanceRenderModeDegraded = LogEvent(
  LogSubsystem.performance,
  'render_mode',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const performanceEngineReattachObserved = LogEvent(
  LogSubsystem.performance,
  'engine_reattach',
  LogOutcome.observed,
  category: LogCategory.performance,
);

const performanceStartupStepFailed = LogEvent(
  LogSubsystem.performance,
  'startup_step',
  LogOutcome.failed,
  category: LogCategory.performance,
);

/// An owner deliberately retired an outstanding bounded wait.
const performanceBoundedOperationCancelled = LogEvent(
  LogSubsystem.performance,
  'bounded_operation',
  LogOutcome.cancelled,
  category: LogCategory.performance,
);

/// A bounded operation whose caller named a `timedOut` event failed for a
/// reason other than its deadline; `boundedEvent` names that caller event.
const performanceBoundedOperationFailed = LogEvent(
  LogSubsystem.performance,
  'bounded_operation',
  LogOutcome.failed,
  category: LogCategory.performance,
);
const performanceTtfmMarkTrace = LogEvent(
  LogSubsystem.performance,
  'ttfm_mark',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceTtfmMarkOk = LogEvent(
  LogSubsystem.performance,
  'ttfm_mark',
  LogOutcome.ok,
  category: LogCategory.general,
);
const performanceBatteryStateStreamDegraded = LogEvent(
  LogSubsystem.performance,
  'battery_state_stream',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const performanceBatteryInitializationObserved = LogEvent(
  LogSubsystem.performance,
  'battery_initialization',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceBatteryStateObserved = LogEvent(
  LogSubsystem.performance,
  'battery_state',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceBatteryInfoUpdateDegraded = LogEvent(
  LogSubsystem.performance,
  'battery_info_update',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// Battery-saver state could not be queried; callers treat it as unknown.
const performanceBatterySaverQueryTrace = LogEvent(
  LogSubsystem.performance,
  'battery_saver_query',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const performanceLifecycleCallbackObserved = LogEvent(
  LogSubsystem.performance,
  'lifecycle_callback',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceLifecycleCallbackFailed = LogEvent(
  LogSubsystem.performance,
  'lifecycle_callback',
  LogOutcome.failed,
  category: LogCategory.performance,
);

/// Lifecycle callbacks could not be detached because the provider container
/// was already torn down; the owning service is disposed with it.
const performanceLifecycleCallbackCleanupTrace = LogEvent(
  LogSubsystem.performance,
  'lifecycle_callback_cleanup',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const performanceLifecycleTransitionObserved = LogEvent(
  LogSubsystem.performance,
  'lifecycle_transition',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceAppSessionStarted = LogEvent(
  LogSubsystem.performance,
  'app_session',
  LogOutcome.started,
  category: LogCategory.general,
);
const performanceAppUpdateObserved = LogEvent(
  LogSubsystem.performance,
  'app_update',
  LogOutcome.observed,
  category: LogCategory.general,
);
const performanceStartupDetailTrace = LogEvent(
  LogSubsystem.performance,
  'startup_detail',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceAppVersionObserved = LogEvent(
  LogSubsystem.performance,
  'app_version',
  LogOutcome.observed,
  category: LogCategory.general,
);
const performanceAppVersionTrace = LogEvent(
  LogSubsystem.performance,
  'app_version',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceDeviceInfoObserved = LogEvent(
  LogSubsystem.performance,
  'device_info',
  LogOutcome.observed,
  category: LogCategory.general,
);
const performanceDeviceInfoTrace = LogEvent(
  LogSubsystem.performance,
  'device_info',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceSessionSummaryObserved = LogEvent(
  LogSubsystem.performance,
  'session_summary',
  LogOutcome.observed,
  category: LogCategory.general,
  remote: true,
);
const performanceMonitorInitializationObserved = LogEvent(
  LogSubsystem.performance,
  'monitor_initialization',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceDisplayRefreshTrace = LogEvent(
  LogSubsystem.performance,
  'display_refresh',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const performanceFrameJankDegraded = LogEvent(
  LogSubsystem.performance,
  'frame_jank',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const performanceFrameSummaryObserved = LogEvent(
  LogSubsystem.performance,
  'frame_summary',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceMonitoringObserved = LogEvent(
  LogSubsystem.performance,
  'monitoring',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceSessionPerformanceObserved = LogEvent(
  LogSubsystem.performance,
  'session_performance',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceResumeProfileTrace = LogEvent(
  LogSubsystem.performance,
  'resume_profile',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const performanceResumeProfileObserved = LogEvent(
  LogSubsystem.performance,
  'resume_profile',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceResumeWorstFrameObserved = LogEvent(
  LogSubsystem.performance,
  'resume_worst_frame',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const performanceErrorThrottleDegraded = LogEvent(
  LogSubsystem.performance,
  'error_throttle',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const performanceErrorThrottleSummaryTrace = LogEvent(
  LogSubsystem.performance,
  'error_throttle_summary',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceErrorThrottleBucketTrace = LogEvent(
  LogSubsystem.performance,
  'error_throttle_bucket',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceErrorThrottleResetTrace = LogEvent(
  LogSubsystem.performance,
  'error_throttle_reset',
  LogOutcome.trace,
  category: LogCategory.general,
);
const performanceErrorThrottleCleanupTrace = LogEvent(
  LogSubsystem.performance,
  'error_throttle_cleanup',
  LogOutcome.trace,
  category: LogCategory.general,
);

/// The previous run never reached its clean-exit path.
///
/// Emitted at most once per launch, when the durable clean-exit marker written
/// at the previous launch was still false. On Windows this is the only signal a
/// native crash produces at all: there is no native crash backend for that
/// platform, so an access violation in the engine, SQLCipher or a plugin is
/// otherwise completely invisible.
const performanceUncleanShutdownDegraded = LogEvent(
  LogSubsystem.performance,
  'unclean_shutdown',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// The previous mobile process died without a foreground crash signal.
///
/// Android and iOS kill backgrounded processes and replace updated ones with
/// no exit callback, so these deaths are expected. `state` is where the app
/// was last seen, `versionChanged` marks an update relaunch.
const performanceProcessDeathObserved = LogEvent(
  LogSubsystem.performance,
  'process_death',
  LogOutcome.observed,
  category: LogCategory.performance,
);

/// One Android `ApplicationExitInfo` record not logged before.
///
/// Carries the reason, importance, status/signal, main process ID, death time,
/// age and a coarse memory bucket; the platform description is never read.
const performanceProcessExitObserved = LogEvent(
  LogSubsystem.performance,
  'process_exit',
  LogOutcome.observed,
  category: LogCategory.performance,
);

/// The Android exit-reason query failed or timed out for this launch.
const performanceProcessExitDegraded = LogEvent(
  LogSubsystem.performance,
  'process_exit',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// Startup completed; fields carry the elapsed time of each startup phase.
const performanceStartupObserved = LogEvent(
  LogSubsystem.performance,
  'startup',
  LogOutcome.observed,
  category: LogCategory.performance,
  remote: true,
);

/// A start that ended on the secure-storage recovery screen. It replaces
/// [performanceStartupObserved] for that start; one start never logs both.
/// A warning, so it reaches telemetry without a below-warning opt-in.
const performanceStartupBlocked = LogEvent(
  LogSubsystem.performance,
  'startup',
  LogOutcome.blocked,
  category: LogCategory.performance,
);

/// Another Flutter engine launched while the Android process stayed alive.
/// The private process fingerprint is deliberately absent from event fields.
const performanceEngineRecreatedObserved = LogEvent(
  LogSubsystem.performance,
  'engine_recreated',
  LogOutcome.observed,
  category: LogCategory.performance,
);

/// Process identity is unknown because the native query exceeded its deadline.
const performanceProcessFingerprintTimedOut = LogEvent(
  LogSubsystem.performance,
  'process_fingerprint',
  LogOutcome.timedOut,
  category: LogCategory.performance,
);

/// Private logger storage admission completed, independently of the UI.
const performanceLoggerStorageObserved = LogEvent(
  LogSubsystem.performance,
  'logger_storage',
  LogOutcome.observed,
  category: LogCategory.performance,
  remote: true,
);

/// Storage admission failed; the bounded memory buffer remains active.
const performanceLoggerStorageDegraded = LogEvent(
  LogSubsystem.performance,
  'logger_storage',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// The exit drain missed its deadline with local log writes still queued.
///
/// `budgetMs` is the expired deadline (the duration bucket) and `queuedBytes`
/// the bytes waiting when the drain began; both are numbers. The process exits
/// anyway, so whatever was queued may be missing from the next export.
const loggingExitDrainTimedOut = LogEvent(
  LogSubsystem.logging,
  'exit_drain',
  LogOutcome.timedOut,
  category: LogCategory.performance,
);

/// Every event declared in this library, in declaration order.
const performanceEvents = <LogEvent>[
  performanceBoundedOperationTimedOut,
  performanceBoundedOperationDegraded,
  performanceRenderModeObserved,
  performanceRenderModeDegraded,

  performanceEngineReattachObserved,

  performanceStartupStepFailed,
  performanceBoundedOperationCancelled,
  performanceBoundedOperationFailed,
  performanceTtfmMarkTrace,
  performanceTtfmMarkOk,
  performanceBatteryStateStreamDegraded,
  performanceBatteryInitializationObserved,
  performanceBatteryStateObserved,
  performanceBatteryInfoUpdateDegraded,
  performanceBatterySaverQueryTrace,
  performanceLifecycleCallbackObserved,
  performanceLifecycleCallbackFailed,
  performanceLifecycleCallbackCleanupTrace,
  performanceLifecycleTransitionObserved,
  performanceAppSessionStarted,
  performanceAppUpdateObserved,
  performanceStartupDetailTrace,
  performanceAppVersionObserved,
  performanceAppVersionTrace,
  performanceDeviceInfoObserved,
  performanceDeviceInfoTrace,
  performanceSessionSummaryObserved,
  performanceMonitorInitializationObserved,
  performanceDisplayRefreshTrace,
  performanceFrameJankDegraded,
  performanceFrameSummaryObserved,
  performanceMonitoringObserved,
  performanceSessionPerformanceObserved,
  performanceResumeProfileTrace,
  performanceResumeProfileObserved,
  performanceResumeWorstFrameObserved,
  performanceErrorThrottleDegraded,
  performanceErrorThrottleSummaryTrace,
  performanceErrorThrottleBucketTrace,
  performanceErrorThrottleResetTrace,
  performanceErrorThrottleCleanupTrace,
  performanceUncleanShutdownDegraded,
  performanceProcessDeathObserved,
  performanceProcessExitObserved,
  performanceProcessExitDegraded,
  performanceStartupObserved,
  performanceStartupBlocked,
  performanceLoggerStorageObserved,
  performanceLoggerStorageDegraded,
  performanceEngineRecreatedObserved,
  performanceProcessFingerprintTimedOut,
  loggingExitDrainTimedOut,
];
