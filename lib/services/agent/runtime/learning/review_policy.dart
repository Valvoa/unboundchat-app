// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../compression/token_estimator.dart';
import '../contracts/learning.dart';
import '../contracts/prompt_types.dart';
import '../contracts/turn_types.dart';

/// Hermes `_REVIEW_MAX_ITERATIONS` (agent/background_review.py).
const reviewMaxIterations = 16;

/// Hermes `_REVIEW_MAX_INPUT_TOKENS_CAP`.
const reviewMaxInputTokensCap = 600000;

/// Hermes `_REVIEW_INPUT_CONTEXT_FRACTION`.
const reviewInputContextFraction = 0.75;

/// Hermes `_REVIEW_MAX_INPUT_TOKENS_FALLBACK` (unknown context window).
const reviewMaxInputTokensFallback = 120000;

/// The dispatch whitelist every review gets. Hermes: the `skills` toolset
/// plus the read-only file tools (`_review_tool_whitelist`).
const reviewSkillTools = <String>{
  'skills_list',
  'skill_view',
  'skill_manage',
  'read_file',
  'search_files',
};

/// Why a finished turn does or does not spawn a background review.
enum ReviewEligibility {
  eligible,
  notLiveTurn,
  emptyAnswer,
  stoppedEarly,
  privateChat,
  learningOff,
  noTrigger,
}

/// Contract §3.19 "Eligible": all conditions must hold.
ReviewEligibility reviewEligibility({
  required RuntimeTurnScope turn,
  required TurnOutcome outcome,
  required AgentRuntimeSettings settings,
}) {
  if (turn.kind != TurnKind.live) return ReviewEligibility.notLiveTurn;
  if ((outcome.finalText ?? '').trim().isEmpty) {
    return ReviewEligibility.emptyAnswer;
  }
  if (outcome.reason != TurnStopReason.completed &&
      outcome.reason != TurnStopReason.iterationCapSummary &&
      outcome.reason != TurnStopReason.timeCapSummary) {
    return ReviewEligibility.stoppedEarly;
  }
  if (turn.privateChat) return ReviewEligibility.privateChat;
  if (!settings.backgroundLearningEnabled) {
    return ReviewEligibility.learningOff;
  }
  if (!outcome.reviewMemory && !outcome.reviewSkills) {
    return ReviewEligibility.noTrigger;
  }
  return ReviewEligibility.eligible;
}

/// Hermes `_PROMPT_NAME_BY_SCOPE`, as a persisted job kind.
LearningJobKind reviewJobKind({
  required bool reviewMemory,
  required bool reviewSkills,
}) {
  if (reviewMemory && reviewSkills) return LearningJobKind.combinedReview;
  if (reviewMemory) return LearningJobKind.memoryReview;
  return LearningJobKind.skillReview;
}

/// Hermes `_review_tool_whitelist`: memory joins only when the memory trigger
/// fired and a store is on, so a skill-nudge review can never act on the
/// memory tool.
Set<String> reviewDispatchWhitelist({
  required bool reviewMemory,
  required AgentRuntimeSettings settings,
}) {
  final memoryOn = settings.memoryEnabled || settings.userProfileEnabled;
  return {...reviewSkillTools, if (memoryOn && reviewMemory) 'memory'};
}

/// The review's single user message: the chosen prompt (Hermes
/// `_PROMPT_NAME_BY_SCOPE`) with the `/refine` focus, followed by Hermes'
/// tool-restriction sentence (agent/background_review.py `_run_review_fork`).
String reviewUserMessage({
  required HermesPromptTexts texts,
  required bool reviewMemory,
  required bool reviewSkills,
  required Set<String> whitelist,
  String? focus,
}) {
  final prompt = reviewMemory && reviewSkills
      ? texts.combinedReviewPrompt
      : reviewMemory
      ? texts.memoryReviewPrompt
      : texts.skillReviewPrompt;
  final trimmed = focus?.trim() ?? '';
  final focused = trimmed.isEmpty
      ? prompt
      : '$prompt${texts.refineFocusSuffix(trimmed)}';
  final memoryPhrase = whitelist.contains('memory')
      ? 'memory and skill '
      : 'skill ';
  return '$focused\n\nYou can only call ${memoryPhrase}management tools. '
      'Other tools will be denied at runtime — do not attempt them.';
}

/// Hermes `_consolidation_pass`: the curator prompt, then the candidates.
String curatorUserMessage(HermesPromptTexts texts, String candidateList) =>
    '${texts.curatorReviewPrompt}\n\n$candidateList';

/// Hermes `_context_derived_review_input_budget`: 75 % of the review model's
/// context window, capped at 600k tokens; unknown window → 120k.
int reviewInputTokenBudget(int? contextLength) {
  if (contextLength == null || contextLength <= 0) {
    return reviewMaxInputTokensFallback;
  }
  return math.min(
    reviewMaxInputTokensCap,
    math.max(1, (contextLength * reviewInputContextFraction).floor()),
  );
}

/// Rough input tokens of the review's first request: the frozen system
/// prompt, the frozen tool schemas, the replayed parent rows and the review
/// prompt (Hermes' four characters per token).
int estimateReviewRequestTokens({
  required FrozenPrompt prompt,
  required List<SessionMessage> prefix,
  required String userMessage,
  TokenEstimator estimator = const TokenEstimator(),
}) {
  final fixedChars =
      prompt.systemPrompt.length +
      jsonEncode(prompt.toolSchemas).length +
      userMessage.length;
  return (fixedChars / estimator.charsPerToken).ceil() +
      estimator.messages(prefix.where((row) => row.isSentToModel));
}

/// Permissions for an unattended review run. Reads and memory writes are
/// granted up front; everything else is denied, never asked, because no user
/// is present to answer (Hermes `_bg_review_auto_deny`).
AgentPermissionState reviewPermissionState() {
  const granted = <AgentPermissionCategory>{
    AgentPermissionCategory.workspaceMetadataList,
    AgentPermissionCategory.workspaceContentRead,
    AgentPermissionCategory.projectVaultRead,
    AgentPermissionCategory.historyRead,
    AgentPermissionCategory.memoryRead,
    AgentPermissionCategory.memoryWrite,
  };
  return AgentPermissionState(
    grants: granted,
    denials: AgentPermissionCategory.values.toSet().difference(granted),
  );
}
