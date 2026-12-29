// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const syncDeviceSyncDegraded = LogEvent(
  LogSubsystem.sync,
  'device_sync',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncAttachmentHoldObserved = LogEvent(
  LogSubsystem.sync,
  'attachment_hold',
  LogOutcome.observed,
  category: LogCategory.sync,
);

const syncAttachmentHoldTimedOut = LogEvent(
  LogSubsystem.sync,
  'attachment_hold',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncAttachmentHoldDegraded = LogEvent(
  LogSubsystem.sync,
  'attachment_hold',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncRemoteBlobDegraded = LogEvent(
  LogSubsystem.sync,
  'remote_blob',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncRemoteBlobTimedOut = LogEvent(
  LogSubsystem.sync,
  'remote_blob',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const syncStatusDegraded = LogEvent(
  LogSubsystem.sync,
  'status',
  LogOutcome.degraded,
  category: LogCategory.sync,
);

const syncStatusObserved = LogEvent(
  LogSubsystem.sync,
  'status',
  LogOutcome.observed,
  category: LogCategory.sync,
);

/// Retained IDs for historical exports; LoggedDetail observes these as status.
const syncIndicatorStatusReportedFailed = LogEvent(
  LogSubsystem.sync,
  'indicator_status_reported',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncHeaderOfflineStatusReportedFailed = LogEvent(
  LogSubsystem.sync,
  'header_offline_status',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncHeaderStatusReportedFailed = LogEvent(
  LogSubsystem.sync,
  'header_status_reported',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncSidebarStatusReportedFailed = LogEvent(
  LogSubsystem.sync,
  'sidebar_status_reported',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncFooterStatusReportedFailed = LogEvent(
  LogSubsystem.sync,
  'footer_status_reported',
  LogOutcome.failed,
  category: LogCategory.sync,
);

/// Every held-download and source-status diagnostic event.
const syncDiagnosticEvents = <LogEvent>[
  syncDeviceSyncDegraded,
  syncIndicatorStatusReportedFailed,
  syncHeaderOfflineStatusReportedFailed,
  syncHeaderStatusReportedFailed,
  syncSidebarStatusReportedFailed,
  syncFooterStatusReportedFailed,

  syncAttachmentHoldObserved,
  syncAttachmentHoldTimedOut,
  syncAttachmentHoldDegraded,
  syncRemoteBlobDegraded,
  syncRemoteBlobTimedOut,
  syncStatusDegraded,
  syncStatusObserved,
];
