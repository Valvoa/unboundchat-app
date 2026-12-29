// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../domain/runtime/learning_receipt.dart';
import '../../agent_l10n_helpers.dart';
import '../agent_run_status_visuals.dart';
import 'runtime_activity_feed.dart';
import 'runtime_turn_phase.dart';

/// The one-line human title of a tool row.
///
/// Running rows read in the progressive ("Reading example.com"), finished
/// rows in the past tense ("Read 3 pages"), the way chat products narrate
/// tool use. Raw tool names only appear for tools the app has no words for
/// (MCP servers the user connected).
String runtimeToolActivityTitle(
  AppLocalizations l10n,
  RuntimeToolActivityItem item,
) {
  final live =
      item.status == RuntimeActivityStatus.running ||
      item.status == RuntimeActivityStatus.waiting;
  if (!live &&
      item.family == RuntimeToolFamily.code &&
      item.calls.any((call) => call.codeTimedOut)) {
    return l10n.runtimeActivityCodeTimedOut;
  }
  final single = item.calls.length == 1 ? item.calls.single : null;
  final target = single?.target;
  final count = item.calls.length;
  return switch (item.family) {
    RuntimeToolFamily.webRead =>
      item.itemCount == 1 && target != null
          ? (live
                ? l10n.runtimeActivityReadingItem(target)
                : l10n.runtimeActivityReadItem(target))
          : (live
                ? l10n.agentActivityBrowsingWeb
                : l10n.runtimeActivityReadPages(item.itemCount)),
    RuntimeToolFamily.browser =>
      live
          ? (single?.toolName == 'browser_navigate' && target != null
                ? l10n.agentActivityBrowsingWebsite(target)
                : l10n.agentActivityBrowsingWeb)
          : agentBrowserDoneLabel(
                  l10n,
                  toolName: single?.toolName,
                  target: target,
                  arguments: single?.arguments ?? const {},
                ) ??
                l10n.agentActivityDoneBrowsedWeb,
    RuntimeToolFamily.fileRead =>
      target != null
          ? (live
                ? l10n.runtimeActivityReadingItem(target)
                : l10n.runtimeActivityReadItem(target))
          : (live
                ? l10n.agentProgressReadingFile
                : l10n.runtimeActivityReadFiles(count)),
    RuntimeToolFamily.fileWrite =>
      target != null
          ? (live
                ? l10n.agentActivityWritingFile(target)
                : l10n.runtimeActivityWroteFile(target))
          : (live
                ? l10n.agentActivityGeneratingDocument
                : l10n.runtimeActivityWroteFiles(count)),
    RuntimeToolFamily.fileEdit =>
      target != null && !live
          ? l10n.runtimeActivityEditedFile(target)
          : (live
                ? l10n.agentActivityEditingFile
                : l10n.runtimeActivityEditedFiles(count)),
    RuntimeToolFamily.fileSearch =>
      live
          ? l10n.agentActivityListingFiles
          : target != null
          ? l10n.runtimeActivitySearchedFiles(target)
          : l10n.agentActivityDoneListedFiles,
    RuntimeToolFamily.code =>
      live
          ? l10n.runtimeActivityRunningCode
          : l10n.runtimeActivityRanCodeCount(count),
    RuntimeToolFamily.terminal =>
      live
          ? l10n.runtimeActivityRunningCommand
          : l10n.runtimeActivityRanCommands(count),
    RuntimeToolFamily.process =>
      live
          ? l10n.runtimeActivityCheckingProcess
          : l10n.runtimeActivityCheckedProcess,
    RuntimeToolFamily.memory =>
      live ? l10n.agentActivitySavingMemory : _memoryDone(l10n, item),
    RuntimeToolFamily.sessionSearch =>
      live
          ? l10n.runtimeActivitySearchingChats
          : l10n.runtimeActivitySearchedChats,
    RuntimeToolFamily.skillsList =>
      live ? l10n.agentActivityUsingSkill : l10n.agentActivityDoneUsedSkill,
    RuntimeToolFamily.skillView =>
      target != null
          ? (live
                ? l10n.runtimeActivityLoadingSkill(target)
                : l10n.runtimeActivityLoadedSkill(target))
          : (live
                ? l10n.agentActivityUsingSkill
                : l10n.agentActivityDoneUsedSkill),
    RuntimeToolFamily.skillManage =>
      live
          ? l10n.agentActivitySavingSkill
          : target != null
          ? l10n.runtimeActivityUpdatedSkill(target)
          : l10n.agentActivityDoneSavedSkill,
    RuntimeToolFamily.plan =>
      live
          ? l10n.agentActivityPlanningNextStep
          : l10n.agentActivityDoneUpdatedPlan,
    RuntimeToolFamily.clarify =>
      live
          ? l10n.agentActivityWaitingForFeedback
          : l10n.agentActivityDoneAskedQuestion,
    RuntimeToolFamily.delegate =>
      live
          ? l10n.runtimeActivityDelegating(item.itemCount)
          : l10n.runtimeActivityDelegated(item.itemCount),
    RuntimeToolFamily.schedule =>
      live
          ? l10n.runtimeActivityUpdatingSchedule
          : l10n.runtimeActivityUpdatedSchedule,
    RuntimeToolFamily.reminder =>
      live
          ? l10n.agentActivitySettingReminder
          : l10n.agentActivityDoneSetReminder,
    RuntimeToolFamily.notification =>
      live
          ? l10n.runtimeActivitySendingNotification
          : l10n.runtimeActivitySentNotification,
    RuntimeToolFamily.tasks =>
      live
          ? l10n.runtimeActivityUpdatingTasks
          : l10n.runtimeActivityUpdatedTasks,
    RuntimeToolFamily.image =>
      live
          ? l10n.agentActivityCreatingImage
          : l10n.agentActivityDoneCreatedImage,
    RuntimeToolFamily.speech =>
      live
          ? l10n.agentActivityCreatingAudio
          : l10n.agentActivityDoneCreatedAudio,
    RuntimeToolFamily.vision =>
      live ? l10n.agentActivityReadingImage : l10n.agentActivityDoneReadImage,
    RuntimeToolFamily.connector =>
      live
          ? l10n.agentActivityUsingConnector
          : l10n.agentActivityDoneUsedConnector,
    RuntimeToolFamily.other =>
      live
          ? l10n.runtimeActivityUsingTool(item.toolName ?? '')
          : l10n.runtimeActivityUsedTool(item.toolName ?? ''),
  };
}

String _memoryDone(AppLocalizations l10n, RuntimeToolActivityItem item) {
  final profile = item.calls.every(
    (call) => call.arguments['target'] == 'user',
  );
  final added = item.calls.every(
    (call) => (call.arguments['action'] ?? 'add') == 'add',
  );
  if (!added) return l10n.runtimeActivityUpdatedMemory;
  return profile
      ? l10n.runtimeActivitySavedToProfile
      : l10n.runtimeActivitySavedToMemory;
}

/// Title of one call inside an expanded group.
String runtimeToolCallTitle(AppLocalizations l10n, RuntimeToolCallView call) =>
    runtimeToolActivityTitle(
      l10n,
      RuntimeToolActivityItem(
        key: call.toolCallId,
        family: call.family,
        calls: [call],
      ),
    );

/// Leading glyph of a tool row.
IconData runtimeToolFamilyIcon(RuntimeToolFamily family) => switch (family) {
  RuntimeToolFamily.webRead => AppIcons.language,
  RuntimeToolFamily.browser => AppIcons.travelExplore,
  RuntimeToolFamily.fileRead => AppIcons.descriptionOutlined,
  RuntimeToolFamily.fileWrite => AppIcons.fileEdit,
  RuntimeToolFamily.fileEdit => AppIcons.editOutlined,
  RuntimeToolFamily.fileSearch => AppIcons.fileSearch,
  RuntimeToolFamily.code => AppIcons.code,
  RuntimeToolFamily.terminal || RuntimeToolFamily.process => AppIcons.terminal,
  RuntimeToolFamily.memory => AppIcons.memory,
  RuntimeToolFamily.sessionSearch => AppIcons.history,
  RuntimeToolFamily.skillsList ||
  RuntimeToolFamily.skillView ||
  RuntimeToolFamily.skillManage => AppIcons.bookOpen,
  RuntimeToolFamily.plan => AppIcons.listChecks,
  RuntimeToolFamily.clarify => AppIcons.chatBubbleOutline,
  RuntimeToolFamily.delegate => AppIcons.gitBranch,
  RuntimeToolFamily.schedule => AppIcons.schedule,
  RuntimeToolFamily.reminder => AppIcons.calendarToday,
  RuntimeToolFamily.notification => AppIcons.notifications,
  RuntimeToolFamily.tasks => AppIcons.taskAlt,
  RuntimeToolFamily.image => AppIcons.image,
  RuntimeToolFamily.speech => AppIcons.volumeUp,
  RuntimeToolFamily.vision => AppIcons.imageSearch,
  RuntimeToolFamily.connector || RuntimeToolFamily.other => AppIcons.plug,
};

/// Short status word for semantics and the trailing status slot.
String runtimeActivityStatusLabel(
  AppLocalizations l10n,
  RuntimeActivityStatus status,
) => switch (status) {
  RuntimeActivityStatus.running => l10n.agentRunStepStatusRunning,
  RuntimeActivityStatus.waiting => l10n.agentRunNeedsYou,
  RuntimeActivityStatus.done => l10n.agentRunStepStatusCompleted,
  RuntimeActivityStatus.failed => l10n.agentRunStepStatusFailed,
  RuntimeActivityStatus.denied => l10n.runtimeActivityStatusDenied,
  RuntimeActivityStatus.stopped => l10n.runtimeActivityStatusStopped,
  RuntimeActivityStatus.unknown => l10n.runtimeActivityStatusUnknown,
};

/// Title of a provider web-search row.
String runtimeSearchTitle(
  AppLocalizations l10n,
  RuntimeSearchActivityItem item,
) {
  if (item.queries.isEmpty) {
    return item.live
        ? l10n.agentProgressSearchingWeb
        : l10n.agentActivityDoneSearchedWeb;
  }
  final quoted = item.queries.map((query) => '“$query”').join(', ');
  return item.live
      ? l10n.agentActivitySearchingFor(quoted)
      : l10n.runtimeActivitySearched(quoted);
}

/// One sentence explaining why a turn failed.
String runtimeFailureExplanation(
  AppLocalizations l10n,
  RuntimeFailureReason? reason,
) => switch (reason) {
  RuntimeFailureReason.auth => l10n.apiKeyRejected,
  RuntimeFailureReason.model => l10n.runtimeActivityFailedModel,
  RuntimeFailureReason.modelUnavailable =>
    l10n.runtimeActivityFailedModelUnavailable,
  RuntimeFailureReason.invalidRequest =>
    l10n.agentFailureRecoveryTryDifferentApproach,
  RuntimeFailureReason.freeTierRejected => l10n.freeTierUnavailableError,
  RuntimeFailureReason.freeTierAppVerification =>
    l10n.freeTierAppVerificationError,
  RuntimeFailureReason.context => l10n.runtimeActivityFailedContext,
  RuntimeFailureReason.freeTierContext =>
    l10n.runtimeActivityFailedContextFreeTier,
  RuntimeFailureReason.contentPolicy => l10n.runtimeActivityFailedContentPolicy,
  RuntimeFailureReason.storage => l10n.runtimeActivityFailedStorage,
  RuntimeFailureReason.repeating => l10n.runtimeActivityFailedRepeating,
  RuntimeFailureReason.budget => l10n.runtimeActivityFailedBudget,
  RuntimeFailureReason.account => l10n.runtimeActivityFailedAccount,
  RuntimeFailureReason.consent => l10n.runtimeActivityFailedConsent,
  RuntimeFailureReason.background => l10n.runtimeActivityFailedBackground,
  RuntimeFailureReason.unknown || null => l10n.agentRuntimeTurnFailed,
};

/// "Worked for 42s · 5 steps".
String runtimeWorkedForLabel(
  AppLocalizations l10n, {
  required Duration elapsed,
  required int steps,
}) => l10n.agentRunWorkedFor(runtimeActivityDuration(l10n, elapsed), steps);

/// The receipt line for one learning action ("Updated skill: web-research").
///
/// Built from the action kind so it reads in the user's language; the
/// runtime's English label is the fallback when the skill name is missing.
String runtimeLearningActionLabel(
  AppLocalizations l10n,
  LearningAction action,
) {
  final name = action.skillName;
  return switch (action.kind) {
    LearningActionKind.skillCreated when name != null =>
      l10n.runtimeActivityReceiptSkillCreated(name),
    LearningActionKind.skillPatched ||
    LearningActionKind.skillFileWritten ||
    LearningActionKind.skillFileRemoved when name != null =>
      l10n.runtimeActivityUpdatedSkill(name),
    LearningActionKind.skillDeleted when name != null =>
      l10n.runtimeActivityReceiptSkillDeleted(name),
    LearningActionKind.skillMarkedStale when name != null =>
      l10n.runtimeActivityReceiptSkillStale(name),
    LearningActionKind.skillArchived when name != null =>
      l10n.runtimeActivityReceiptSkillArchived(name),
    LearningActionKind.memoryAdded => l10n.runtimeActivitySavedToMemory,
    LearningActionKind.userProfileAdded => l10n.runtimeActivitySavedToProfile,
    LearningActionKind.memoryProposalStaged =>
      l10n.runtimeActivityReceiptProposal,
    _ => action.label,
  };
}

/// Leading glyph of a learning receipt.
IconData runtimeLearningActionIcon(LearningActionKind kind) => switch (kind) {
  LearningActionKind.memoryAdded ||
  LearningActionKind.memoryProposalStaged => AppIcons.memory,
  LearningActionKind.userProfileAdded => AppIcons.personOutline,
  LearningActionKind.skillCreated ||
  LearningActionKind.skillPatched ||
  LearningActionKind.skillFileWritten ||
  LearningActionKind.skillFileRemoved ||
  LearningActionKind.skillDeleted ||
  LearningActionKind.skillMarkedStale ||
  LearningActionKind.skillArchived => AppIcons.bookOpen,
};

/// Completed steps can finish before the first whole second has elapsed.
String runtimeActivityDuration(AppLocalizations l10n, Duration duration) =>
    duration.inSeconds < 1
    ? l10n.runtimeDurationUnderSecond
    : formatAgentRunDuration(duration);
