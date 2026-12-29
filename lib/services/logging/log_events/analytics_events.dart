// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Engagement analytics RPC writes are unavailable for the current auth epoch.
const analyticsEngagementRpcDegraded = LogEvent(
  LogSubsystem.analytics,
  'engagement_rpc',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const analyticsCostRecordingDegraded = LogEvent(
  LogSubsystem.analytics,
  'cost_recording',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsCostRecordingBlocked = LogEvent(
  LogSubsystem.analytics,
  'cost_recording',
  LogOutcome.blocked,
  category: LogCategory.performance,
);
const analyticsCostAttributionDegraded = LogEvent(
  LogSubsystem.analytics,
  'cost_attribution',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsCostSettlementDegraded = LogEvent(
  LogSubsystem.analytics,
  'cost_settlement',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// Unreadable cost holds reached the existing hold-age bound.
const analyticsCostUnknownExpiryObserved = LogEvent(
  LogSubsystem.analytics,
  'cost_unknown_expiry',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const analyticsLocalDebugTrace = LogEvent(
  LogSubsystem.analytics,
  'local_debug',
  LogOutcome.trace,
  category: LogCategory.performance,
);

/// A terminal telemetry payload rejection was handled locally.
///
/// This remains info-level and local-only so reporting the transport failure
/// can never recurse through the same remote RPC.
const analyticsRejectObserved = LogEvent(
  LogSubsystem.analytics,
  'reject',
  LogOutcome.observed,
  category: LogCategory.performance,
  localOnly: true,
);
const analyticsInitializationObserved = LogEvent(
  LogSubsystem.analytics,
  'initialization',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const analyticsInitializationTrace = LogEvent(
  LogSubsystem.analytics,
  'initialization',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const analyticsInitializationDegraded = LogEvent(
  LogSubsystem.analytics,
  'initialization',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsInitializationFailed = LogEvent(
  LogSubsystem.analytics,
  'initialization',
  LogOutcome.failed,
  category: LogCategory.performance,
);
const analyticsDeviceInfoDegraded = LogEvent(
  LogSubsystem.analytics,
  'device_info',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsEngagementInitializationObserved = LogEvent(
  LogSubsystem.analytics,
  'engagement_initialization',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const analyticsEngagementMilestoneTrace = LogEvent(
  LogSubsystem.analytics,
  'engagement_milestone',
  LogOutcome.trace,
  category: LogCategory.performance,
);
const analyticsSentryInitializationObserved = LogEvent(
  LogSubsystem.analytics,
  'sentry_initialization',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const analyticsSentryInitializationDegraded = LogEvent(
  LogSubsystem.analytics,
  'sentry_initialization',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsSentryCaptureDegraded = LogEvent(
  LogSubsystem.analytics,
  'sentry_capture',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsSentryCaptureQueueObserved = LogEvent(
  LogSubsystem.analytics,
  'sentry_capture_queue',
  LogOutcome.observed,
  category: LogCategory.performance,
);
const analyticsSentryBreadcrumbDegraded = LogEvent(
  LogSubsystem.analytics,
  'sentry_breadcrumb',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsSentryScrubDegraded = LogEvent(
  LogSubsystem.analytics,
  'sentry_scrub',
  LogOutcome.degraded,
  category: LogCategory.performance,
);
const analyticsCrashProbeObserved = LogEvent(
  LogSubsystem.analytics,
  'crash_probe',
  LogOutcome.observed,
  category: LogCategory.performance,
);

/// A successfully accepted engagement milestone could not be persisted to the
/// local one-shot cache.
const analyticsEngagementMilestonePersistDegraded = LogEvent(
  LogSubsystem.analytics,
  'engagement_milestone_persist',
  LogOutcome.degraded,
  category: LogCategory.performance,
);

/// The unsent remote-log buffer could not be written to durable storage.
///
/// The buffer exists precisely for the failures that kill the process before it
/// can flush, so losing the persisted copy loses the causal first error of an
/// episode.
const analyticsLogBufferPersistDegraded = LogEvent(
  LogSubsystem.analytics,
  'log_buffer_persist',
  LogOutcome.degraded,
  category: LogCategory.performance,
  localOnly: true,
);

/// A persisted remote-log buffer from a previous run was replayed at launch;
/// fields carry how many rows were drained and how many were dropped.
const analyticsLogBufferDrainObserved = LogEvent(
  LogSubsystem.analytics,
  'log_buffer_drain',
  LogOutcome.observed,
  category: LogCategory.performance,
  remote: false,
  localOnly: true,
);

/// A persisted remote-log buffer was found but could not be replayed.
const analyticsLogBufferDrainDegraded = LogEvent(
  LogSubsystem.analytics,
  'log_buffer_drain',
  LogOutcome.degraded,
  category: LogCategory.performance,
  localOnly: true,
);

/// A remote replay call reached its deadline with an unknown server outcome.
const analyticsLogBufferDrainTimedOut = LogEvent(
  LogSubsystem.analytics,
  'log_buffer_drain',
  LogOutcome.timedOut,
  category: LogCategory.performance,
  localOnly: true,
);

const analyticsAsyncOperationDegraded = LogEvent(
  LogSubsystem.analytics,
  'async_operation',
  LogOutcome.degraded,
  category: LogCategory.general,
  localOnly: true,
);
const analyticsAsyncOperationTimedOut = LogEvent(
  LogSubsystem.analytics,
  'async_operation',
  LogOutcome.timedOut,
  category: LogCategory.general,
  localOnly: true,
);

const analyticsRemoteUploadDegraded = LogEvent(
  LogSubsystem.analytics,
  'remote_upload',
  LogOutcome.degraded,
  category: LogCategory.performance,
  localOnly: true,
);

const analyticsRemoteUploadTimedOut = LogEvent(
  LogSubsystem.analytics,
  'remote_upload',
  LogOutcome.timedOut,
  category: LogCategory.performance,
  localOnly: true,
);

const analyticsRemoteUploadObserved = LogEvent(
  LogSubsystem.analytics,
  'remote_upload',
  LogOutcome.observed,
  category: LogCategory.performance,
  localOnly: true,
);

const analyticsRemoteUploadOk = LogEvent(
  LogSubsystem.analytics,
  'remote_upload',
  LogOutcome.ok,
  category: LogCategory.performance,
  localOnly: true,
);

/// A permanently failing saved row was retired after three replay attempts.
const analyticsRemoteUploadBlocked = LogEvent(
  LogSubsystem.analytics,
  'remote_upload',
  LogOutcome.blocked,
  category: LogCategory.performance,
  localOnly: true,
);

/// Every event declared in this library, in declaration order.
const analyticsEvents = <LogEvent>[
  analyticsRemoteUploadDegraded,
  analyticsRemoteUploadTimedOut,
  analyticsRemoteUploadOk,
  analyticsRemoteUploadObserved,
  analyticsRemoteUploadBlocked,

  analyticsAsyncOperationDegraded,
  analyticsAsyncOperationTimedOut,
  analyticsEngagementRpcDegraded,
  analyticsCostRecordingDegraded,
  analyticsCostRecordingBlocked,
  analyticsCostAttributionDegraded,
  analyticsCostSettlementDegraded,
  analyticsCostUnknownExpiryObserved,
  analyticsLocalDebugTrace,
  analyticsRejectObserved,
  analyticsInitializationObserved,
  analyticsInitializationTrace,
  analyticsInitializationDegraded,
  analyticsInitializationFailed,
  analyticsDeviceInfoDegraded,
  analyticsEngagementInitializationObserved,
  analyticsEngagementMilestoneTrace,
  analyticsSentryInitializationObserved,
  analyticsSentryInitializationDegraded,
  analyticsSentryCaptureDegraded,
  analyticsSentryCaptureQueueObserved,
  analyticsSentryBreadcrumbDegraded,
  analyticsSentryScrubDegraded,
  analyticsCrashProbeObserved,
  analyticsEngagementMilestonePersistDegraded,
  analyticsLogBufferPersistDegraded,
  analyticsLogBufferDrainObserved,
  analyticsLogBufferDrainDegraded,
  analyticsLogBufferDrainTimedOut,
];
