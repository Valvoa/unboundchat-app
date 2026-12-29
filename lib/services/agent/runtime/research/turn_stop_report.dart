// SPDX-License-Identifier: MIT
import '../../../../l10n/app_localizations.dart';
import 'research_evidence.dart';
import 'turn_work_budget.dart';

/// The answer shown when the closing call cannot answer: one honest line and
/// links to the pages this run read. It never quotes tool output.
String turnStopReport(TurnWorkBudget budget, AppLocalizations l10n) => [
  l10n.agentRuntimeTimeCapNoSummary,
  ?_sourceSection(budget, l10n),
].join('\n\n');

/// The watchdog's text for a turn it ended. An answer already delivered
/// stays and gets only the source links, never the "without an answer"
/// line; with no answer it is [turnStopReport].
String watchdogStopText(
  String? deliveredAnswer,
  TurnWorkBudget budget,
  AppLocalizations l10n,
) => deliveredAnswer == null
    ? turnStopReport(budget, l10n)
    : [deliveredAnswer, ?_sourceSection(budget, l10n)].join('\n\n');

String? _sourceSection(TurnWorkBudget budget, AppLocalizations l10n) =>
    budget.sources.isEmpty
    ? null
    : '## ${l10n.sources}\n\n${renderSourceLinks(budget.sources)}';

/// The summary is a terminal response, not another tool/retry loop.
const turnBudgetSummaryRequest =
    'The active-work time budget has been reached. Answer the user NOW in '
    'their language using only what you have already found. Explain what you '
    'did, what succeeded, what failed and why, what is still missing, and where '
    'you stopped. An interrupted tool or child has UNKNOWN effects; never '
    'claim it succeeded or failed. Do not call tools, retry work, or promise '
    'background work. Give the best partial answer you can and stop.';

/// Existing translated activity labels explain a persisted stage after restart.
String turnStageLabel(String stage, AppLocalizations l10n) => switch (stage) {
  'model' => l10n.agentProgressPlanning,
  'summarizing' => l10n.agentActivitySummarizing,
  'waiting:approval' => l10n.agentProgressWaitingForPermission,
  'waiting:confirmation' => l10n.agentExternalActionWaitingForConfirmation,
  'waiting:question' ||
  'waiting:takeover' => l10n.agentActivityWaitingForFeedback,
  _ when stage.startsWith('tool:') => stage.substring(5),
  _ => l10n.unknown,
};
