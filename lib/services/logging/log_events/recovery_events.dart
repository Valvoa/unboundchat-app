// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const recoveryLegacyGuestImportStarted = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_import',
  LogOutcome.started,
  category: LogCategory.storage,
);
const recoveryLegacyGuestImportProgress = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_import',
  LogOutcome.progress,
  category: LogCategory.storage,
);
const recoveryLegacyGuestImportOk = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_import',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const recoveryLegacyGuestImportFailed = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_import',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const recoveryLegacyGuestImportObserved = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_import',
  LogOutcome.observed,
  category: LogCategory.storage,
);
const recoveryLegacyGuestSyncConfirmationStarted = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_sync_confirmation',
  LogOutcome.started,
  category: LogCategory.storage,
);
const recoveryLegacyGuestSyncConfirmationProgress = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_sync_confirmation',
  LogOutcome.progress,
  category: LogCategory.storage,
);
const recoveryLegacyGuestSyncConfirmationOk = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_sync_confirmation',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const recoveryLegacyGuestSyncConfirmationFailed = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_sync_confirmation',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const recoveryLegacyGuestSyncConfirmationObserved = LogEvent(
  LogSubsystem.recovery,
  'legacy_guest_sync_confirmation',
  LogOutcome.observed,
  category: LogCategory.storage,
);
const recoveryDatabaseReplacementStarted = LogEvent(
  LogSubsystem.recovery,
  'database_replacement',
  LogOutcome.started,
  category: LogCategory.storage,
);
const recoveryDatabaseReplacementProgress = LogEvent(
  LogSubsystem.recovery,
  'database_replacement',
  LogOutcome.progress,
  category: LogCategory.storage,
);
const recoveryDatabaseReplacementOk = LogEvent(
  LogSubsystem.recovery,
  'database_replacement',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const recoveryDatabaseReplacementFailed = LogEvent(
  LogSubsystem.recovery,
  'database_replacement',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const recoveryDatabaseReplacementObserved = LogEvent(
  LogSubsystem.recovery,
  'database_replacement',
  LogOutcome.observed,
  category: LogCategory.storage,
);

const recoveryProviderRebuildStarted = LogEvent(
  LogSubsystem.recovery,
  'provider_rebuild',
  LogOutcome.started,
  category: LogCategory.storage,
);
const recoveryProviderRebuildOk = LogEvent(
  LogSubsystem.recovery,
  'provider_rebuild',
  LogOutcome.ok,
  category: LogCategory.storage,
);
const recoveryProviderRebuildFailed = LogEvent(
  LogSubsystem.recovery,
  'provider_rebuild',
  LogOutcome.failed,
  category: LogCategory.storage,
);
const recoveryProviderRebuildTimedOut = LogEvent(
  LogSubsystem.recovery,
  'provider_rebuild',
  LogOutcome.timedOut,
  category: LogCategory.storage,
);

/// Every event declared in this library, in declaration order.
const recoveryEvents = <LogEvent>[
  recoveryLegacyGuestImportStarted,
  recoveryLegacyGuestImportProgress,
  recoveryLegacyGuestImportOk,
  recoveryLegacyGuestImportFailed,
  recoveryLegacyGuestImportObserved,
  recoveryLegacyGuestSyncConfirmationStarted,
  recoveryLegacyGuestSyncConfirmationProgress,
  recoveryLegacyGuestSyncConfirmationOk,
  recoveryLegacyGuestSyncConfirmationFailed,
  recoveryLegacyGuestSyncConfirmationObserved,
  recoveryDatabaseReplacementStarted,
  recoveryDatabaseReplacementProgress,
  recoveryDatabaseReplacementOk,
  recoveryDatabaseReplacementFailed,
  recoveryDatabaseReplacementObserved,
  recoveryProviderRebuildStarted,
  recoveryProviderRebuildOk,
  recoveryProviderRebuildFailed,
  recoveryProviderRebuildTimedOut,
];
