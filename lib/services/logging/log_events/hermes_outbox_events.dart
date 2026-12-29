// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// A due Hermes retry is held; emitted on the first hold and gate changes.
const syncHermesOutboxHeldObserved = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_held',
  LogOutcome.observed,
  category: LogCategory.sync,
);

/// Outbox admission observations registered by the shared event facade.
const hermesOutboxEvents = <LogEvent>[
  syncHermesOutboxHeldObserved,
  syncHermesOutboxSettlementObserved,
  syncHermesOutboxSettlementDegraded,
  syncHermesOutboxCancelStarted,
  syncHermesOutboxCancelOk,
  syncHermesOutboxCancelFailed,
  syncHermesOutboxResendStarted,
  syncHermesOutboxResendOk,
  syncHermesOutboxResendFailed,
  syncHermesOutboxReviewExitObserved,
  uiHermesOutboxReviewObserved,
  uiHermesOutboxWarningObserved,
  uiHermesOutboxResendDecisionObserved,
];

const syncHermesOutboxCancelStarted = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_cancel',
  LogOutcome.started,
  category: LogCategory.sync,
);

const syncHermesOutboxCancelOk = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_cancel',
  LogOutcome.ok,
  category: LogCategory.sync,
);

const syncHermesOutboxCancelFailed = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_cancel',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncHermesOutboxResendStarted = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_resend',
  LogOutcome.started,
  category: LogCategory.sync,
);

const syncHermesOutboxResendOk = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_resend',
  LogOutcome.ok,
  category: LogCategory.sync,
);

const syncHermesOutboxResendFailed = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_resend',
  LogOutcome.failed,
  category: LogCategory.sync,
);

const syncHermesOutboxReviewExitObserved = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_review_exit',
  LogOutcome.observed,
  category: LogCategory.sync,
);

const uiHermesOutboxReviewObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_outbox_review',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesOutboxWarningObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_outbox_warning',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesOutboxResendDecisionObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_outbox_resend_decision',
  LogOutcome.observed,
  category: LogCategory.ui,
);

/// A deleted message's outbox row was retired after commit.
const syncHermesOutboxSettlementObserved = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_settlement',
  LogOutcome.observed,
  category: LogCategory.sync,
);

/// A structurally invalid outbox row was retired after commit.
const syncHermesOutboxSettlementDegraded = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_settlement',
  LogOutcome.degraded,
  category: LogCategory.sync,
);
