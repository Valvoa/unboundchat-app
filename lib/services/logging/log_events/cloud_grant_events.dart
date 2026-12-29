// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const subscriptionCloudGrantConfigObserved = LogEvent(
  LogSubsystem.subscription,
  'cloud_grant_config',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionCloudGrantConfigFailed = LogEvent(
  LogSubsystem.subscription,
  'cloud_grant_config',
  LogOutcome.failed,
  category: LogCategory.general,
);

const subscriptionCloudVerifyStarted = LogEvent(
  LogSubsystem.subscription,
  'cloud_verify',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionCloudVerifyOk = LogEvent(
  LogSubsystem.subscription,
  'cloud_verify',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionCloudVerifyFailed = LogEvent(
  LogSubsystem.subscription,
  'cloud_verify',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionCloudOperationStarted = LogEvent(
  LogSubsystem.subscription,
  'cloud_operation',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionCloudOperationOk = LogEvent(
  LogSubsystem.subscription,
  'cloud_operation',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionCloudOperationFailed = LogEvent(
  LogSubsystem.subscription,
  'cloud_operation',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionCloudOperationTimedOut = LogEvent(
  LogSubsystem.subscription,
  'cloud_operation',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const subscriptionCloudRefreshStarted = LogEvent(
  LogSubsystem.subscription,
  'cloud_refresh',
  LogOutcome.started,
  category: LogCategory.general,
);

const subscriptionCloudRefreshOk = LogEvent(
  LogSubsystem.subscription,
  'cloud_refresh',
  LogOutcome.ok,
  category: LogCategory.general,
);

const subscriptionCloudRefreshDegraded = LogEvent(
  LogSubsystem.subscription,
  'cloud_refresh',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const subscriptionCloudRefreshTimedOut = LogEvent(
  LogSubsystem.subscription,
  'cloud_refresh',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const subscriptionCloudLifecycleObserved = LogEvent(
  LogSubsystem.subscription,
  'cloud_lifecycle',
  LogOutcome.observed,
  category: LogCategory.general,
);

const subscriptionCloudFamilyStarted = LogEvent(
  LogSubsystem.subscription,
  'cloud_family',
  LogOutcome.started,
  category: LogCategory.general,
);

const subscriptionCloudFamilyOk = LogEvent(
  LogSubsystem.subscription,
  'cloud_family',
  LogOutcome.ok,
  category: LogCategory.general,
);

const subscriptionCloudFamilyFailed = LogEvent(
  LogSubsystem.subscription,
  'cloud_family',
  LogOutcome.failed,
  category: LogCategory.general,
);

const subscriptionCloudFamilyTimedOut = LogEvent(
  LogSubsystem.subscription,
  'cloud_family',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

const cloudGrantEvents = <LogEvent>[
  subscriptionCloudGrantConfigObserved,
  subscriptionCloudGrantConfigFailed,
  subscriptionCloudFamilyStarted,
  subscriptionCloudFamilyOk,
  subscriptionCloudFamilyFailed,
  subscriptionCloudFamilyTimedOut,

  subscriptionCloudRefreshStarted,
  subscriptionCloudRefreshOk,
  subscriptionCloudRefreshDegraded,
  subscriptionCloudRefreshTimedOut,
  subscriptionCloudLifecycleObserved,

  subscriptionCloudVerifyStarted,
  subscriptionCloudVerifyOk,
  subscriptionCloudVerifyFailed,
  subscriptionCloudOperationStarted,
  subscriptionCloudOperationOk,
  subscriptionCloudOperationFailed,
  subscriptionCloudOperationTimedOut,
];
