// SPDX-License-Identifier: MIT
import '../../l10n/app_localizations.dart';

/// How a catalog command reaches the composer draft.
enum HermesCommandInsertion {
  /// The literal is written before whatever the user already typed.
  prependToDraft,

  /// The literal is only useful alone, so the draft has to be empty first.
  requiresEmptyDraft,
}

/// One statically catalogued Hermes slash command.
///
/// The relay protocol never publishes the upstream command list, so the app
/// pins its own ordered copy and a drift test compares it against the recorded
/// [hermesCommandCatalogUpstream] snapshot.
final class HermesCommandSpec {
  const HermesCommandSpec({
    required this.name,
    required this.argsHint,
    required this.insertion,
    required this.tier,
    required this.descriptionOf,
  });

  /// Command name without the leading slash, e.g. `model`.
  final String name;

  /// Upstream argument summary, e.g. `[name]`. Never localized.
  final String? argsHint;

  final HermesCommandInsertion insertion;

  /// 1 for the 16 commands kept from the first catalog, 2 for the rest of the
  /// 49 chat-usable upstream commands.
  final int tier;

  final String Function(AppLocalizations l10n) descriptionOf;

  /// The typed form, e.g. `/model`. Never localized.
  String get literal => '/$name';

  bool get requiresEmptyDraft =>
      insertion == HermesCommandInsertion.requiresEmptyDraft;

  /// What insertion writes into the composer for this command.
  String get insertionText => requiresEmptyDraft ? literal : '$literal ';
}

/// The upstream `hermes-agent` release the catalog was transcribed from.
const hermesCommandCatalogUpstream = 'v2026.8.31';

// Localized description lookups. Top-level functions keep the catalog const:
// an instance getter on AppLocalizations cannot be torn off.
String _stop(AppLocalizations l10n) => l10n.hermesCommandStopDescription;
String _steer(AppLocalizations l10n) => l10n.hermesCommandSteerDescription;
String _queue(AppLocalizations l10n) => l10n.hermesCommandQueueDescription;
String _retry(AppLocalizations l10n) => l10n.hermesCommandRetryDescription;
String _new(AppLocalizations l10n) => l10n.hermesCommandNewDescription;
String _undo(AppLocalizations l10n) => l10n.hermesCommandUndoDescription;
String _status(AppLocalizations l10n) => l10n.hermesCommandStatusDescription;
String _model(AppLocalizations l10n) => l10n.hermesCommandModelDescription;
String _reasoning(AppLocalizations l10n) =>
    l10n.hermesCommandReasoningDescription;
String _background(AppLocalizations l10n) =>
    l10n.hermesCommandBackgroundDescription;
String _resume(AppLocalizations l10n) => l10n.hermesCommandResumeDescription;
String _title(AppLocalizations l10n) => l10n.hermesCommandTitleDescription;
String _compress(AppLocalizations l10n) =>
    l10n.hermesCommandCompressDescription;
String _approve(AppLocalizations l10n) => l10n.hermesCommandApproveDescription;
String _deny(AppLocalizations l10n) => l10n.hermesCommandDenyDescription;
String _help(AppLocalizations l10n) => l10n.hermesCommandHelpDescription;
String _save(AppLocalizations l10n) => l10n.hermesCommandSaveDescription;
String _branch(AppLocalizations l10n) => l10n.hermesCommandBranchDescription;
String _rollback(AppLocalizations l10n) =>
    l10n.hermesCommandRollbackDescription;
String _context(AppLocalizations l10n) => l10n.hermesCommandContextDescription;
String _usage(AppLocalizations l10n) => l10n.hermesCommandUsageDescription;
String _insights(AppLocalizations l10n) =>
    l10n.hermesCommandInsightsDescription;
String _agents(AppLocalizations l10n) => l10n.hermesCommandAgentsDescription;
String _pause(AppLocalizations l10n) => l10n.hermesCommandPauseDescription;
String _diff(AppLocalizations l10n) => l10n.hermesCommandDiffDescription;
String _goal(AppLocalizations l10n) => l10n.hermesCommandGoalDescription;
String _loop(AppLocalizations l10n) => l10n.hermesCommandLoopDescription;
String _refine(AppLocalizations l10n) => l10n.hermesCommandRefineDescription;
String _moa(AppLocalizations l10n) => l10n.hermesCommandMoaDescription;
String _suggestions(AppLocalizations l10n) =>
    l10n.hermesCommandSuggestionsDescription;
String _blueprint(AppLocalizations l10n) =>
    l10n.hermesCommandBlueprintDescription;
String _learn(AppLocalizations l10n) => l10n.hermesCommandLearnDescription;
String _memory(AppLocalizations l10n) => l10n.hermesCommandMemoryDescription;
String _bundles(AppLocalizations l10n) => l10n.hermesCommandBundlesDescription;
String _curator(AppLocalizations l10n) => l10n.hermesCommandCuratorDescription;
String _kanban(AppLocalizations l10n) => l10n.hermesCommandKanbanDescription;
String _init(AppLocalizations l10n) => l10n.hermesCommandInitDescription;
String _personality(AppLocalizations l10n) =>
    l10n.hermesCommandPersonalityDescription;
String _fast(AppLocalizations l10n) => l10n.hermesCommandFastDescription;
String _voice(AppLocalizations l10n) => l10n.hermesCommandVoiceDescription;
String _yolo(AppLocalizations l10n) => l10n.hermesCommandYoloDescription;
String _approvals(AppLocalizations l10n) =>
    l10n.hermesCommandApprovalsDescription;
String _footer(AppLocalizations l10n) => l10n.hermesCommandFooterDescription;
String _whoami(AppLocalizations l10n) => l10n.hermesCommandWhoamiDescription;
String _profile(AppLocalizations l10n) => l10n.hermesCommandProfileDescription;
String _restart(AppLocalizations l10n) => l10n.hermesCommandRestartDescription;
String _update(AppLocalizations l10n) => l10n.hermesCommandUpdateDescription;
String _version(AppLocalizations l10n) => l10n.hermesCommandVersionDescription;
String _debug(AppLocalizations l10n) => l10n.hermesCommandDebugDescription;

/// Chat-usable Hermes commands, most useful first.
///
/// Order is product order, not upstream order: the "?" sheet and the composer
/// autocomplete both render it verbatim.
const hermesCommandCatalog = <HermesCommandSpec>[
  HermesCommandSpec(
    name: 'new',
    argsHint: '[name]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _new,
  ),
  HermesCommandSpec(
    name: 'stop',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _stop,
  ),
  HermesCommandSpec(
    name: 'retry',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _retry,
  ),
  HermesCommandSpec(
    name: 'undo',
    argsHint: '[N]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _undo,
  ),
  HermesCommandSpec(
    name: 'status',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _status,
  ),
  HermesCommandSpec(
    name: 'model',
    argsHint: '[model] [--provider name] [--global|--session] [--refresh]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _model,
  ),
  HermesCommandSpec(
    name: 'reasoning',
    argsHint: '[level|show|hide|full|clamp] [--global]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _reasoning,
  ),
  HermesCommandSpec(
    name: 'steer',
    argsHint: '<prompt>',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _steer,
  ),
  HermesCommandSpec(
    name: 'queue',
    argsHint: '<prompt>',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _queue,
  ),
  HermesCommandSpec(
    name: 'bg',
    argsHint: '<prompt>',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _background,
  ),
  HermesCommandSpec(
    name: 'resume',
    argsHint: '[name]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _resume,
  ),
  HermesCommandSpec(
    name: 'title',
    argsHint: '[name]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 1,
    descriptionOf: _title,
  ),
  HermesCommandSpec(
    name: 'compress',
    argsHint: '[here [N] | focus topic | --preview|--dry-run]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _compress,
  ),
  HermesCommandSpec(
    name: 'approve',
    argsHint: '[session|always]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _approve,
  ),
  HermesCommandSpec(
    name: 'deny',
    argsHint: '[all] [reason]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _deny,
  ),
  HermesCommandSpec(
    name: 'help',
    argsHint: '[skills|<filter>]',
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 1,
    descriptionOf: _help,
  ),
  HermesCommandSpec(
    name: 'save',
    argsHint: '<json|md|html> [filename] [redact]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _save,
  ),
  HermesCommandSpec(
    name: 'branch',
    argsHint: '[name]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _branch,
  ),
  HermesCommandSpec(
    name: 'rollback',
    argsHint: '[number] [--all]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _rollback,
  ),
  HermesCommandSpec(
    name: 'context',
    argsHint: '[all]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _context,
  ),
  HermesCommandSpec(
    name: 'usage',
    argsHint: '[reset [--force]]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _usage,
  ),
  HermesCommandSpec(
    name: 'insights',
    argsHint: '[days]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _insights,
  ),
  HermesCommandSpec(
    name: 'agents',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _agents,
  ),
  HermesCommandSpec(
    name: 'pause',
    argsHint: '[reason | off]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _pause,
  ),
  HermesCommandSpec(
    name: 'diff',
    argsHint: '[staged|all|session] [--stat] [path...]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _diff,
  ),
  HermesCommandSpec(
    name: 'goal',
    argsHint:
        '[text | draft <text> | show | gate add <cmd> | pause | resume | clear | status | wait <pid> | unwait]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _goal,
  ),
  HermesCommandSpec(
    name: 'loop',
    argsHint:
        '[interval] <prompt> [--times N] [--until <condition>] | status | pause | resume | stop',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _loop,
  ),
  HermesCommandSpec(
    name: 'refine',
    argsHint: '[focus instructions]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _refine,
  ),
  HermesCommandSpec(
    name: 'moa',
    argsHint: '<prompt>',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _moa,
  ),
  HermesCommandSpec(
    name: 'suggestions',
    argsHint: '[accept|dismiss N | catalog]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _suggestions,
  ),
  HermesCommandSpec(
    name: 'blueprint',
    argsHint: '[name] [slot=value ...]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _blueprint,
  ),
  HermesCommandSpec(
    name: 'learn',
    argsHint: '<what to learn from>',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _learn,
  ),
  HermesCommandSpec(
    name: 'memory',
    argsHint: '[pending|approve|reject|approval] [id|on|off]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _memory,
  ),
  HermesCommandSpec(
    name: 'bundles',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _bundles,
  ),
  HermesCommandSpec(
    name: 'curator',
    argsHint: '[subcommand]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _curator,
  ),
  HermesCommandSpec(
    name: 'kanban',
    argsHint: '[subcommand]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _kanban,
  ),
  HermesCommandSpec(
    name: 'init',
    argsHint: '[notes]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _init,
  ),
  HermesCommandSpec(
    name: 'personality',
    argsHint: '[name]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _personality,
  ),
  HermesCommandSpec(
    name: 'fast',
    argsHint: '[normal|fast|status] [--global]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _fast,
  ),
  HermesCommandSpec(
    name: 'voice',
    argsHint: '[on|off|tts|status]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _voice,
  ),
  HermesCommandSpec(
    name: 'yolo',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _yolo,
  ),
  HermesCommandSpec(
    name: 'approvals',
    argsHint: '[manual|smart|off]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _approvals,
  ),
  HermesCommandSpec(
    name: 'footer',
    argsHint: '[on|off|status]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _footer,
  ),
  HermesCommandSpec(
    name: 'whoami',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _whoami,
  ),
  HermesCommandSpec(
    name: 'profile',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _profile,
  ),
  HermesCommandSpec(
    name: 'restart',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _restart,
  ),
  HermesCommandSpec(
    name: 'update',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _update,
  ),
  HermesCommandSpec(
    name: 'version',
    argsHint: null,
    insertion: HermesCommandInsertion.requiresEmptyDraft,
    tier: 2,
    descriptionOf: _version,
  ),
  HermesCommandSpec(
    name: 'debug',
    argsHint: '[nous|local]',
    insertion: HermesCommandInsertion.prependToDraft,
    tier: 2,
    descriptionOf: _debug,
  ),
];

/// Snapshot commands deliberately kept out of [hermesCommandCatalog].
///
/// `start` is a platform ping with no user value and `topic` is Telegram-only;
/// both stay out permanently. Stock refuses `sethome` on generic relay routes,
/// including the connector, so it stays available only when typed manually.
const hermesCommandPermanentExclusions = <String>{'start', 'topic', 'sethome'};

/// Snapshot commands Hermes v1.1.0 only answers with their new name.
const hermesCommandRetired = <String>{
  'sessions',
  'commands',
  'egress',
  'subgoal',
  'heartbeat',
  'codex-runtime',
  'topup',
  'platform',
  'reload-mcp',
  'reload-skills',
};

/// Snapshot commands still awaiting a localized description.
///
/// Empty since every included upstream command has a translation. The drift
/// test still counts it, so a future upstream addition has to be triaged
/// here, into [hermesCommandCatalog], or into
/// [hermesCommandPermanentExclusions].
const hermesCommandPendingLocalization = <String>{};

/// Matches a draft that is nothing but a partially typed command.
final hermesCommandDraftPattern = RegExp(r'^/[a-z-]*$', caseSensitive: false);

/// Catalog entries whose name starts with the draft's typed prefix.
///
/// Returns an empty list unless the WHOLE draft is a bare command prefix, so a
/// slash inside ordinary prose never opens the autocomplete.
List<HermesCommandSpec> hermesCommandMatches(String draft) {
  if (!hermesCommandDraftPattern.hasMatch(draft)) return const [];
  final prefix = draft.substring(1).toLowerCase();
  if (prefix.isEmpty) return hermesCommandCatalog;
  return hermesCommandCatalog
      .where((command) => command.name.startsWith(prefix))
      .toList(growable: false);
}
