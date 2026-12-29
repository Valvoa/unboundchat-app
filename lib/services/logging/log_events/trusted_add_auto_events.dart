// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const addAutoDiscoverStarted = LogEvent(
  LogSubsystem.add_auto,
  'discover',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoDiscoverOk = LogEvent(
  LogSubsystem.add_auto,
  'discover',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoDiscoverDegraded = LogEvent(
  LogSubsystem.add_auto,
  'discover',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoDiscoverBlocked = LogEvent(
  LogSubsystem.add_auto,
  'discover',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoDiscoverTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'discover',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoNegotiateStarted = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoNegotiateProgress = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoNegotiateOk = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoNegotiateDegraded = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoNegotiateBlocked = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoNegotiateCancelled = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoNegotiateTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoNegotiateFailed = LogEvent(
  LogSubsystem.add_auto,
  'negotiate',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoPublishStarted = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoPublishProgress = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoPublishOk = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoPublishDegraded = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoPublishBlocked = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoPublishCancelled = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoPublishTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoPublishFailed = LogEvent(
  LogSubsystem.add_auto,
  'publish',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoTicketStarted = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoTicketProgress = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoTicketOk = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoTicketDegraded = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoTicketBlocked = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoTicketCancelled = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoTicketTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoTicketFailed = LogEvent(
  LogSubsystem.add_auto,
  'ticket',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoChainStarted = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoChainProgress = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoChainOk = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoChainDegraded = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoChainBlocked = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoChainCancelled = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoChainTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoChainFailed = LogEvent(
  LogSubsystem.add_auto,
  'chain',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoProofStarted = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoProofProgress = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoProofOk = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoProofDegraded = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoProofBlocked = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoProofCancelled = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoProofTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoProofFailed = LogEvent(
  LogSubsystem.add_auto,
  'proof',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoAuthorizeStarted = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoAuthorizeProgress = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoAuthorizeOk = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoAuthorizeDegraded = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoAuthorizeBlocked = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoAuthorizeCancelled = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoAuthorizeTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoAuthorizeFailed = LogEvent(
  LogSubsystem.add_auto,
  'authorize',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoPlanStarted = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoPlanProgress = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoPlanOk = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoPlanDegraded = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoPlanBlocked = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoPlanCancelled = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoPlanTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoPlanFailed = LogEvent(
  LogSubsystem.add_auto,
  'plan',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoCommitStarted = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoCommitProgress = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoCommitOk = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoCommitDegraded = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoCommitBlocked = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoCommitCancelled = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoCommitTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoCommitFailed = LogEvent(
  LogSubsystem.add_auto,
  'commit',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoReadStarted = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoReadProgress = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoReadOk = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoReadDegraded = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoReadBlocked = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoReadCancelled = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoReadTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoReadFailed = LogEvent(
  LogSubsystem.add_auto,
  'read',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoNoticeStarted = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoNoticeProgress = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoNoticeOk = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoNoticeDegraded = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoNoticeBlocked = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoNoticeCancelled = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoNoticeTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoNoticeFailed = LogEvent(
  LogSubsystem.add_auto,
  'notice',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoCancelStarted = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoCancelProgress = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoCancelOk = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoCancelDegraded = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoCancelBlocked = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoCancelCancelled = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoCancelTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoCancelFailed = LogEvent(
  LogSubsystem.add_auto,
  'cancel',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoCleanupStarted = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoCleanupProgress = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoCleanupOk = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoCleanupDegraded = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoCleanupBlocked = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoCleanupCancelled = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoCleanupTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoCleanupFailed = LogEvent(
  LogSubsystem.add_auto,
  'cleanup',
  LogOutcome.failed,
  category: LogCategory.api,
);
const addAutoInstallStarted = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.started,
  category: LogCategory.api,
);
const addAutoInstallProgress = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.progress,
  category: LogCategory.api,
);
const addAutoInstallOk = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.ok,
  category: LogCategory.api,
);
const addAutoInstallDegraded = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const addAutoInstallBlocked = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const addAutoInstallCancelled = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.cancelled,
  category: LogCategory.api,
);
const addAutoInstallTimedOut = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const addAutoInstallFailed = LogEvent(
  LogSubsystem.add_auto,
  'install',
  LogOutcome.failed,
  category: LogCategory.api,
);

const trustedAddAutoEvents = <LogEvent>[
  addAutoDiscoverStarted,
  addAutoDiscoverOk,
  addAutoDiscoverDegraded,
  addAutoDiscoverBlocked,
  addAutoDiscoverTimedOut,
  addAutoNegotiateStarted,
  addAutoNegotiateProgress,
  addAutoNegotiateOk,
  addAutoNegotiateDegraded,
  addAutoNegotiateBlocked,
  addAutoNegotiateCancelled,
  addAutoNegotiateTimedOut,
  addAutoNegotiateFailed,
  addAutoPublishStarted,
  addAutoPublishProgress,
  addAutoPublishOk,
  addAutoPublishDegraded,
  addAutoPublishBlocked,
  addAutoPublishCancelled,
  addAutoPublishTimedOut,
  addAutoPublishFailed,
  addAutoTicketStarted,
  addAutoTicketProgress,
  addAutoTicketOk,
  addAutoTicketDegraded,
  addAutoTicketBlocked,
  addAutoTicketCancelled,
  addAutoTicketTimedOut,
  addAutoTicketFailed,
  addAutoChainStarted,
  addAutoChainProgress,
  addAutoChainOk,
  addAutoChainDegraded,
  addAutoChainBlocked,
  addAutoChainCancelled,
  addAutoChainTimedOut,
  addAutoChainFailed,
  addAutoProofStarted,
  addAutoProofProgress,
  addAutoProofOk,
  addAutoProofDegraded,
  addAutoProofBlocked,
  addAutoProofCancelled,
  addAutoProofTimedOut,
  addAutoProofFailed,
  addAutoAuthorizeStarted,
  addAutoAuthorizeProgress,
  addAutoAuthorizeOk,
  addAutoAuthorizeDegraded,
  addAutoAuthorizeBlocked,
  addAutoAuthorizeCancelled,
  addAutoAuthorizeTimedOut,
  addAutoAuthorizeFailed,
  addAutoPlanStarted,
  addAutoPlanProgress,
  addAutoPlanOk,
  addAutoPlanDegraded,
  addAutoPlanBlocked,
  addAutoPlanCancelled,
  addAutoPlanTimedOut,
  addAutoPlanFailed,
  addAutoCommitStarted,
  addAutoCommitProgress,
  addAutoCommitOk,
  addAutoCommitDegraded,
  addAutoCommitBlocked,
  addAutoCommitCancelled,
  addAutoCommitTimedOut,
  addAutoCommitFailed,
  addAutoReadStarted,
  addAutoReadProgress,
  addAutoReadOk,
  addAutoReadDegraded,
  addAutoReadBlocked,
  addAutoReadCancelled,
  addAutoReadTimedOut,
  addAutoReadFailed,
  addAutoNoticeStarted,
  addAutoNoticeProgress,
  addAutoNoticeOk,
  addAutoNoticeDegraded,
  addAutoNoticeBlocked,
  addAutoNoticeCancelled,
  addAutoNoticeTimedOut,
  addAutoNoticeFailed,
  addAutoCancelStarted,
  addAutoCancelProgress,
  addAutoCancelOk,
  addAutoCancelDegraded,
  addAutoCancelBlocked,
  addAutoCancelCancelled,
  addAutoCancelTimedOut,
  addAutoCancelFailed,
  addAutoCleanupStarted,
  addAutoCleanupProgress,
  addAutoCleanupOk,
  addAutoCleanupDegraded,
  addAutoCleanupBlocked,
  addAutoCleanupCancelled,
  addAutoCleanupTimedOut,
  addAutoCleanupFailed,
  addAutoInstallStarted,
  addAutoInstallProgress,
  addAutoInstallOk,
  addAutoInstallDegraded,
  addAutoInstallBlocked,
  addAutoInstallCancelled,
  addAutoInstallTimedOut,
  addAutoInstallFailed,
];
