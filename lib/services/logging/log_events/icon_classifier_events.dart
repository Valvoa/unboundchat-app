// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const modelIconClassifierLoadStarted = LogEvent(
  LogSubsystem.model,
  'icon_classifier_load',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelIconClassifierLoadOk = LogEvent(
  LogSubsystem.model,
  'icon_classifier_load',
  LogOutcome.ok,
  category: LogCategory.model,
);
const modelIconClassifierLoadFailed = LogEvent(
  LogSubsystem.model,
  'icon_classifier_load',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelIconClassifierLoadTimedOut = LogEvent(
  LogSubsystem.model,
  'icon_classifier_load',
  LogOutcome.timedOut,
  category: LogCategory.model,
);
const modelIconClassifierChooseStarted = LogEvent(
  LogSubsystem.model,
  'icon_classifier_choose',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelIconClassifierChooseOk = LogEvent(
  LogSubsystem.model,
  'icon_classifier_choose',
  LogOutcome.ok,
  category: LogCategory.model,
);
const modelIconClassifierPersistStarted = LogEvent(
  LogSubsystem.model,
  'icon_classifier_persist',
  LogOutcome.started,
  category: LogCategory.model,
);
const modelIconClassifierPersistOk = LogEvent(
  LogSubsystem.model,
  'icon_classifier_persist',
  LogOutcome.ok,
  category: LogCategory.model,
);
const modelIconClassifierPersistFailed = LogEvent(
  LogSubsystem.model,
  'icon_classifier_persist',
  LogOutcome.failed,
  category: LogCategory.model,
);
const modelIconClassifierPersistCancelled = LogEvent(
  LogSubsystem.model,
  'icon_classifier_persist',
  LogOutcome.cancelled,
  category: LogCategory.model,
);
const modelIconClassifierFallbackDegraded = LogEvent(
  LogSubsystem.model,
  'icon_classifier_fallback',
  LogOutcome.degraded,
  category: LogCategory.model,
);

const modelIconClassifierPersistTimedOut = LogEvent(
  LogSubsystem.model,
  'icon_classifier_persist',
  LogOutcome.timedOut,
  category: LogCategory.model,
);

const modelIconClassifierBackfillStarted = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.started,
  category: LogCategory.model,
);

const modelIconClassifierBackfillProgress = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.progress,
  category: LogCategory.model,
);

const modelIconClassifierBackfillOk = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.ok,
  category: LogCategory.model,
);

const modelIconClassifierBackfillFailed = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.failed,
  category: LogCategory.model,
);

const modelIconClassifierBackfillCancelled = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.cancelled,
  category: LogCategory.model,
);

const modelIconClassifierBackfillTimedOut = LogEvent(
  LogSubsystem.model,
  'icon_classifier_backfill',
  LogOutcome.timedOut,
  category: LogCategory.model,
);

const iconClassifierEvents = <LogEvent>[
  modelIconClassifierBackfillTimedOut,
  modelIconClassifierBackfillCancelled,
  modelIconClassifierBackfillFailed,
  modelIconClassifierBackfillOk,
  modelIconClassifierBackfillProgress,
  modelIconClassifierBackfillStarted,
  modelIconClassifierPersistTimedOut,
  modelIconClassifierLoadStarted,
  modelIconClassifierLoadOk,
  modelIconClassifierLoadFailed,
  modelIconClassifierLoadTimedOut,
  modelIconClassifierChooseStarted,
  modelIconClassifierChooseOk,
  modelIconClassifierPersistStarted,
  modelIconClassifierPersistOk,
  modelIconClassifierPersistFailed,
  modelIconClassifierPersistCancelled,
  modelIconClassifierFallbackDegraded,
];
