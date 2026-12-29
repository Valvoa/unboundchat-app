// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiE2ePushDegraded = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiAgentRemovalStarted = LogEvent(
  LogSubsystem.api,
  'agent_removal',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiAgentRemovalOk = LogEvent(
  LogSubsystem.api,
  'agent_removal',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiAgentRemovalFailed = LogEvent(
  LogSubsystem.api,
  'agent_removal',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiAgentRemovalTimedOut = LogEvent(
  LogSubsystem.api,
  'agent_removal',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiAgentRemovalResumed = LogEvent(
  LogSubsystem.api,
  'agent_removal',
  LogOutcome.observed,
  category: LogCategory.api,
);

const apiE2eBindingBlocked = LogEvent(
  LogSubsystem.api,
  'e2e_binding',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiE2eBindingRemovalStarted = LogEvent(
  LogSubsystem.api,
  'e2e_binding_removal',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiE2eBindingRemovalOk = LogEvent(
  LogSubsystem.api,
  'e2e_binding_removal',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2eBindingRemovalFailed = LogEvent(
  LogSubsystem.api,
  'e2e_binding_removal',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiE2eBindingRemovalTimedOut = LogEvent(
  LogSubsystem.api,
  'e2e_binding_removal',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiE2eBindingRemovalDegraded = LogEvent(
  LogSubsystem.api,
  'e2e_binding_removal',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiE2ePushStarted = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiE2ePushOk = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2ePushCachedObserved = LogEvent(
  LogSubsystem.api,
  'e2e_push_cached',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiE2ePushFailed = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiE2ePushObserved = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiE2ePushTimedOut = LogEvent(
  LogSubsystem.api,
  'e2e_push',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiE2ePushUnsupportedDegraded = LogEvent(
  LogSubsystem.api,
  'e2e_push_unsupported',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiE2ePushClearedOk = LogEvent(
  LogSubsystem.api,
  'e2e_push_cleared',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2ePushRotatedObserved = LogEvent(
  LogSubsystem.api,
  'e2e_push_rotated',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiE2eWakeStarted = LogEvent(
  LogSubsystem.api,
  'e2e_wake',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiE2eWakeFetchedOk = LogEvent(
  LogSubsystem.api,
  'e2e_wake_fetched',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2eWakeNotificationProgress = LogEvent(
  LogSubsystem.api,
  'e2e_wake_notification',
  LogOutcome.progress,
  category: LogCategory.api,
);
const apiE2eWakeFailed = LogEvent(
  LogSubsystem.api,
  'e2e_wake',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiE2eWakeTimedOut = LogEvent(
  LogSubsystem.api,
  'e2e_wake',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiE2eWakeDegraded = LogEvent(
  LogSubsystem.api,
  'e2e_wake',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiE2eMailboxDeleteStarted = LogEvent(
  LogSubsystem.api,
  'e2e_mailbox_delete',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiE2eMailboxDeleteOk = LogEvent(
  LogSubsystem.api,
  'e2e_mailbox_delete',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2eMailboxDeleteFailed = LogEvent(
  LogSubsystem.api,
  'e2e_mailbox_delete',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiE2eMailboxDeleteTimedOut = LogEvent(
  LogSubsystem.api,
  'e2e_mailbox_delete',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiE2eNativeWakeOk = LogEvent(
  LogSubsystem.api,
  'e2e_native_wake',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiE2eNativeWakeDegraded = LogEvent(
  LogSubsystem.api,
  'e2e_native_wake',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiAgentNotificationRouteStarted = LogEvent(
  LogSubsystem.api,
  'agent_notification_route',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiAgentNotificationRouteDegraded = LogEvent(
  LogSubsystem.api,
  'agent_notification_route',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiAgentNotificationRouteOk = LogEvent(
  LogSubsystem.api,
  'agent_notification_route',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiAgentNotificationRouteFailed = LogEvent(
  LogSubsystem.api,
  'agent_notification_route',
  LogOutcome.failed,
  category: LogCategory.api,
);

const e2ePushEvents = <LogEvent>[
  apiE2ePushDegraded,
  apiAgentRemovalStarted,
  apiAgentRemovalOk,
  apiAgentRemovalFailed,
  apiAgentRemovalTimedOut,
  apiAgentRemovalResumed,

  apiAgentNotificationRouteStarted,
  apiAgentNotificationRouteDegraded,
  apiAgentNotificationRouteOk,
  apiAgentNotificationRouteFailed,

  apiE2eNativeWakeOk,
  apiE2eNativeWakeDegraded,
  apiE2eBindingBlocked,
  apiE2eMailboxDeleteStarted,
  apiE2eMailboxDeleteOk,
  apiE2eMailboxDeleteFailed,
  apiE2eMailboxDeleteTimedOut,

  apiE2eBindingRemovalStarted,
  apiE2eBindingRemovalOk,
  apiE2eBindingRemovalFailed,
  apiE2eBindingRemovalTimedOut,
  apiE2eBindingRemovalDegraded,
  apiE2ePushStarted,
  apiE2ePushOk,
  apiE2ePushCachedObserved,
  apiE2ePushFailed,
  apiE2ePushObserved,
  apiE2ePushTimedOut,
  apiE2ePushUnsupportedDegraded,
  apiE2ePushClearedOk,
  apiE2ePushRotatedObserved,
  apiE2eWakeStarted,
  apiE2eWakeFetchedOk,
  apiE2eWakeNotificationProgress,
  apiE2eWakeFailed,
  apiE2eWakeTimedOut,
  apiE2eWakeDegraded,
];
