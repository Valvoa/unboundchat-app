// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const uiHermesChatActionStarted = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiHermesChatActionOk = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiHermesChatActionFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiHermesChatActionTimedOut = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiHermesChatActionDegraded = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiHermesChatActionCancelled = LogEvent(
  LogSubsystem.ui,
  'hermes_chat_action',
  LogOutcome.cancelled,
  category: LogCategory.ui,
);

const uiHermesAttachmentStarted = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiHermesAttachmentOk = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiHermesAttachmentBlocked = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.blocked,
  category: LogCategory.ui,
);

const uiHermesAttachmentCancelled = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.cancelled,
  category: LogCategory.ui,
);

const uiHermesAttachmentFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiHermesAttachmentTimedOut = LogEvent(
  LogSubsystem.ui,
  'hermes_attachment',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiHermesCapabilitiesObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_capabilities',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesMediaPendingObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_media_pending',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const apiHermesManagementStarted = LogEvent(
  LogSubsystem.api,
  'hermes_management',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesManagementOk = LogEvent(
  LogSubsystem.api,
  'hermes_management',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesManagementDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_management',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesManagementTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_management',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesManagementObserved = LogEvent(
  LogSubsystem.api,
  'hermes_management',
  LogOutcome.observed,
  category: LogCategory.api,
);

const apiHermesPushDepartureStarted = LogEvent(
  LogSubsystem.api,
  'hermes_push_departure',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesPushDepartureOk = LogEvent(
  LogSubsystem.api,
  'hermes_push_departure',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesPushDepartureFailed = LogEvent(
  LogSubsystem.api,
  'hermes_push_departure',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesPushDepartureTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_push_departure',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesEventDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_event',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesEventFailed = LogEvent(
  LogSubsystem.api,
  'hermes_event',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesEventBlocked = LogEvent(
  LogSubsystem.api,
  'hermes_event',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const apiHermesConversationDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_conversation',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesConversationRefreshStarted = LogEvent(
  LogSubsystem.api,
  'hermes_conversation_refresh',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesConversationRefreshOk = LogEvent(
  LogSubsystem.api,
  'hermes_conversation_refresh',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesConversationRefreshFailed = LogEvent(
  LogSubsystem.api,
  'hermes_conversation_refresh',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesConversationRefreshTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_conversation_refresh',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesPromptRefreshStarted = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_refresh',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesPromptRefreshOk = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_refresh',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesPromptRefreshFailed = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_refresh',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesPromptRefreshTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_refresh',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesPromptReconciliationOk = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_reconciliation',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesPromptReconciliationBlocked = LogEvent(
  LogSubsystem.api,
  'hermes_prompt_reconciliation',
  LogOutcome.blocked,
  category: LogCategory.api,
);

const uiHermesHomeNoticeSuppressed = LogEvent(
  LogSubsystem.ui,
  'hermes_home_notice_suppressed',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const chatHermesConversationParent = LogEvent(
  LogSubsystem.chat,
  'hermes_conversation_parent',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatHermesConversationCreated = LogEvent(
  LogSubsystem.chat,
  'hermes_conversation_created',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const hermesChatEvents = <LogEvent>[
  chatHermesConversationParent,
  chatHermesConversationCreated,
  uiHermesMediaPendingObserved,
  uiHermesHomeNoticeSuppressed,
  apiHermesPromptRefreshStarted,
  apiHermesPromptRefreshOk,
  apiHermesPromptRefreshFailed,
  apiHermesPromptRefreshTimedOut,
  apiHermesPromptReconciliationOk,
  apiHermesPromptReconciliationBlocked,

  apiHermesConversationRefreshStarted,
  apiHermesConversationRefreshOk,
  apiHermesConversationRefreshFailed,
  apiHermesConversationRefreshTimedOut,

  uiHermesAttachmentStarted,
  uiHermesAttachmentOk,
  uiHermesAttachmentBlocked,
  uiHermesAttachmentCancelled,
  uiHermesAttachmentFailed,
  uiHermesAttachmentTimedOut,

  apiHermesConversationDegraded,
  apiHermesEventDegraded,
  apiHermesEventFailed,
  apiHermesEventBlocked,
  apiHermesPushDepartureStarted,
  apiHermesPushDepartureOk,
  apiHermesPushDepartureFailed,
  apiHermesPushDepartureTimedOut,
  apiHermesManagementStarted,
  apiHermesManagementOk,
  apiHermesManagementDegraded,
  apiHermesManagementTimedOut,
  apiHermesManagementObserved,

  uiHermesCapabilitiesObserved,
  uiHermesChatActionStarted,
  uiHermesChatActionOk,
  uiHermesChatActionFailed,
  uiHermesChatActionTimedOut,
  uiHermesChatActionDegraded,
  uiHermesChatActionCancelled,
];
