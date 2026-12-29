// SPDX-License-Identifier: MIT
/// Pure assembler for the three cached system-prompt tiers.
///
/// Hermes: agent/system_prompt.py `build_system_prompt_parts`. The prompt is
/// built once per session and rebuilt only after compaction, so the stable
/// tier stays a byte-identical cache prefix. Everything that can vary is an
/// explicit field of [PromptInputs]; the assembler reads no clock, file or
/// setting of its own, which is what makes same-inputs → same-bytes testable.
library;

import 'hermes_prompt_texts.dart';
import 'browser_guidance.dart';

/// Hermes: agent/system_prompt.py `_model_gate` (config values `auto`,
/// `true`/`false` words, or a list of model-id substrings).
final class GuidanceGate {
  const GuidanceGate.auto() : _forced = null, models = null;
  const GuidanceGate.on() : _forced = true, models = null;
  const GuidanceGate.off() : _forced = false, models = null;

  /// Matches when any of [models] is a case-insensitive substring of the
  /// model id.
  const GuidanceGate.models(List<String> this.models) : _forced = null;

  /// Parses a stored setting the way Hermes reads `config.yaml`: a bool
  /// forces the gate, the words true/always/yes/on and false/never/no/off
  /// force it too, a list of strings becomes [GuidanceGate.models], and
  /// anything else (including "auto") is [GuidanceGate.auto].
  factory GuidanceGate.parse(Object? setting) {
    if (setting is bool) {
      return setting ? const GuidanceGate.on() : const GuidanceGate.off();
    }
    if (setting is String) {
      final word = _gateWords[setting.toLowerCase()];
      if (word != null) {
        return word ? const GuidanceGate.on() : const GuidanceGate.off();
      }
    }
    if (setting is List) {
      return GuidanceGate.models(setting.whereType<String>().toList());
    }
    return const GuidanceGate.auto();
  }

  final bool? _forced;
  final List<String>? models;

  static const Map<String, bool> _gateWords = {
    'true': true,
    'always': true,
    'yes': true,
    'on': true,
    'false': false,
    'never': false,
    'no': false,
    'off': false,
  };
}

/// Hermes: agent/system_prompt.py `_model_gate`.
///
/// Custom model lists compare case-insensitively; the built-in [defaults] are
/// already lowercase and compare as-is, exactly like Hermes.
bool modelGate(GuidanceGate gate, String? modelId, List<String> defaults) {
  final forced = gate._forced;
  if (forced != null) return forced;
  final model = (modelId ?? '').toLowerCase();
  final custom = gate.models;
  if (custom != null) {
    return custom.any((pattern) => model.contains(pattern.toLowerCase()));
  }
  return defaults.any(model.contains);
}

/// Hermes: agent/prompt_builder.py `_dynamic_context_file_max_chars`.
///
/// A small slice of the model window (context files share the cached
/// prefix), clamped to [contextFileMaxChars]..[contextFileDynamicCeiling];
/// the flat floor when the window is unknown.
int dynamicContextFileMaxChars(int? contextLengthTokens) {
  if (contextLengthTokens == null || contextLengthTokens <= 0) {
    return contextFileMaxChars;
  }
  final budget =
      (contextLengthTokens * charsPerToken * contextFileWindowFraction).floor();
  final capped = budget < contextFileDynamicCeiling
      ? budget
      : contextFileDynamicCeiling;
  return capped > contextFileMaxChars ? capped : contextFileMaxChars;
}

/// Hermes: agent/prompt_builder.py `_truncate_content`.
///
/// Keeps 70% of the cap from the head and 20% from the tail around Hermes'
/// marker, which tells the model how to recover the omitted middle.
///
/// Adapted: cut points never split a UTF-16 surrogate pair (Python slices
/// code points, Dart slices code units), and the truncation warning Hermes
/// queues for its chat status line is left to the caller.
String truncateContextFile(
  String content, {
  required String filename,
  int? maxChars,
  int? contextLengthTokens,
  String? readPath,
}) {
  final limit = maxChars ?? dynamicContextFileMaxChars(contextLengthTokens);
  if (content.length <= limit) return content;
  final headChars = (limit * contextTruncateHeadRatio).floor();
  final tailChars = (limit * contextTruncateTailRatio).floor();
  final marker =
      '\n\n[...truncated $filename: kept $headChars+$tailChars of '
      '${content.length} chars. The middle is omitted — if you need the full '
      'instructions, read the complete file with the read_file tool: '
      '${readPath ?? filename}]\n\n';
  var headEnd = headChars;
  if (headEnd > 0 && _isHighSurrogate(content.codeUnitAt(headEnd - 1))) {
    headEnd -= 1;
  }
  var tailStart = content.length - tailChars;
  if (tailStart < content.length &&
      _isLowSurrogate(content.codeUnitAt(tailStart))) {
    tailStart += 1;
  }
  return content.substring(0, headEnd) + marker + content.substring(tailStart);
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// Everything the system prompt depends on, captured once per session.
final class PromptInputs {
  const PromptInputs({
    required this.toolNames,
    required this.modelId,
    required this.clock,
    required this.environment,
    this.soulText,
    this.soulReadPath,
    this.personalityText,
    this.projectContextText,
    this.projectContextLabel = 'AGENTS.md',
    this.projectContextReadPath = '/project/AGENTS.md',
    this.contextLengthTokens,
    this.skillsIndex,
    this.memoryBlock,
    this.userBlock,
    this.memoryEnabled = true,
    this.userProfileEnabled = true,
    this.toolUseEnforcement = const GuidanceGate.auto(),
    this.executionGuidance = const GuidanceGate.auto(),
    this.providerName,
    this.platformLabel,
  });

  /// Names of the tools frozen for this session.
  final Set<String> toolNames;
  final String modelId;
  final PromptClock clock;
  final RuntimeEnvironmentFacts environment;

  /// The user's agent identity document (Hermes' SOUL.md). Replaces
  /// [defaultAgentIdentity] when non-blank.
  final String? soulText;

  /// Where the full identity document can be read when it is truncated.
  final String? soulReadPath;

  /// Per-chat personality overlay (Hermes' caller `system_message`).
  final String? personalityText;

  /// The attached project's AGENTS.md text, already read by the caller.
  final String? projectContextText;
  final String projectContextLabel;
  final String projectContextReadPath;

  /// Model context window in tokens; scales the context-file cap.
  final int? contextLengthTokens;

  /// The rendered `## Skills` block (see [renderSkillsIndex]).
  final String? skillsIndex;

  /// Rendered MEMORY block from the session's frozen memory snapshot.
  final String? memoryBlock;

  /// Rendered USER PROFILE block from the session's frozen memory snapshot.
  final String? userBlock;
  final bool memoryEnabled;
  final bool userProfileEnabled;
  final GuidanceGate toolUseEnforcement;
  final GuidanceGate executionGuidance;

  /// Optional trailer values for the timestamp line.
  final String? providerName;
  final String? platformLabel;
}

/// The assembled prompt: three cache tiers and their concatenation.
final class SystemPromptTiers {
  const SystemPromptTiers({
    required this.stable,
    required this.context,
    required this.volatile,
    required this.full,
  });

  final String stable;
  final String context;
  final String volatile;
  final String full;
}

const Set<String> _skillsTools = {'skills_list', 'skill_view', 'skill_manage'};

/// Hermes: agent/system_prompt.py `build_system_prompt_parts` and
/// `build_system_prompt`.
///
/// Order, gating and joining mirror Hermes, with browser guidance added
/// only when the frozen surface contains browser tools:
/// - stable: identity (SOUL or default) → help guidance slot → task
///   completion and parallel calls (only with tools) → tool guidance block
///   (memory + session search + skills guidance joined by a space) → steer
///   note → enforcement (+ Google block for gemini/gemma) → execution
///   guidance → async handoff (with `delegate_task`) → browser guidance →
///   platform hint (last,
///   as Hermes places it for sessions without a workspace snapshot).
/// - context: personality overlay → project context.
/// - volatile: skills index (only with a skills tool) → MEMORY → USER →
///   timestamp line → runtime environment block.
///
/// Each tier drops blank parts, trims the rest and joins them with a blank
/// line; the full prompt joins the non-empty tiers the same way.
SystemPromptTiers buildSystemPromptTiers(PromptInputs inputs) {
  final tools = inputs.toolNames;
  final hasTools = tools.isNotEmpty;
  final terminalAvailable = tools.contains('terminal');

  // ── Stable tier ──
  final soul = inputs.soulText?.trim() ?? '';
  final stable = <String?>[
    soul.isEmpty
        ? defaultAgentIdentity
        : truncateContextFile(
            soul,
            filename: 'SOUL.md',
            contextLengthTokens: inputs.contextLengthTokens,
            readPath: inputs.soulReadPath,
          ),
  ];
  final skillsIndex = tools.any(_skillsTools.contains)
      ? (inputs.skillsIndex ?? '')
      : '';
  // Hermes checks the rendered index, not the skill list, so the pointer can
  // never name a skill the model cannot see.
  final helpGuidance =
      tools.contains('skill_view') &&
          skillsIndex.contains('- $unboundChatAgentSkillName:')
      ? unboundChatAgentHelpGuidance
      : unboundChatAgentHelpGuidanceNoSkills;
  stable.add(helpGuidance);
  if (hasTools) {
    stable
      ..add(taskCompletionGuidance)
      ..add(parallelToolCallGuidance);
  }
  stable.add(_toolGuidanceBlock(inputs));
  if (hasTools) {
    stable.add(steerChannelNote);
    if (modelGate(
      inputs.toolUseEnforcement,
      inputs.modelId,
      toolUseEnforcementModels,
    )) {
      stable.add(toolUseEnforcementGuidance);
      final model = inputs.modelId.toLowerCase();
      if (model.contains('gemini') || model.contains('gemma')) {
        stable.add(
          buildGoogleModelOperationalGuidance(
            terminalAvailable: terminalAvailable,
          ),
        );
      }
    }
    if (modelGate(
      inputs.executionGuidance,
      inputs.modelId,
      executionGuidanceModels,
    )) {
      stable.add(buildExecutionGuidance(terminalAvailable: terminalAvailable));
    }
    // After the persistence blocks so their "keep working" rule cannot turn
    // the required end-of-turn handoff into polling.
    if (tools.contains('delegate_task')) stable.add(asyncHandoffGuidance);
  }
  stable.add(
    buildBrowserGuidance(
      tools,
      browsingSkillAvailable: skillsIndex.contains('- web:'),
    ),
  );
  stable.add(unboundChatPlatformHint);

  // ── Context tier ──
  final context = <String?>[inputs.personalityText, _projectContext(inputs)];

  // ── Volatile tier ──
  final volatile = <String?>[
    skillsIndex,
    if (inputs.memoryEnabled) inputs.memoryBlock,
    if (inputs.userProfileEnabled) inputs.userBlock,
    buildTimestampLine(
      inputs.clock,
      model: inputs.modelId,
      provider: inputs.providerName,
      platform: inputs.platformLabel,
    ),
    buildRuntimeEnvironmentBlock(inputs.environment),
  ];

  final stableText = _joinTier(stable);
  final contextText = _joinTier(context);
  final volatileText = _joinTier(volatile);
  return SystemPromptTiers(
    stable: stableText,
    context: contextText,
    volatile: volatileText,
    full: [
      stableText,
      contextText,
      volatileText,
    ].where((tier) => tier.isNotEmpty).join('\n\n'),
  );
}

/// Hermes: agent/system_prompt.py `_tool_guidance_block`.
String? _toolGuidanceBlock(PromptInputs inputs) {
  final tools = inputs.toolNames;
  final parts = <String>[
    if (tools.contains('memory'))
      buildMemoryGuidance(
        memoryEnabled: inputs.memoryEnabled,
        profileEnabled: inputs.userProfileEnabled,
        skillManageAvailable: tools.contains('skill_manage'),
      ),
    if (tools.contains('session_search')) sessionSearchGuidance,
    if (tools.contains('skill_manage')) skillsGuidance,
  ].where((part) => part.isNotEmpty).toList();
  return parts.isEmpty ? null : parts.join(' ');
}

/// Hermes: agent/prompt_builder.py `_context_section` and
/// `build_context_files_prompt` for a single AGENTS.md.
///
/// Adapted: Hermes also threat-scans project files and walks a directory
/// chain; the project folder here holds exactly one AGENTS.md that the user
/// owns, and the caller passes its text.
String? _projectContext(PromptInputs inputs) {
  final content = inputs.projectContextText?.trim() ?? '';
  if (content.isEmpty) return null;
  final label = inputs.projectContextLabel;
  final section = truncateContextFile(
    '## $label\n\n$content',
    filename: label,
    contextLengthTokens: inputs.contextLengthTokens,
    readPath: inputs.projectContextReadPath,
  );
  return '$projectContextIntro$section';
}

/// Hermes: agent/system_prompt.py `_join_tier`.
String _joinTier(List<String?> parts) => parts
    .map((part) => part?.trim() ?? '')
    .where((part) => part.isNotEmpty)
    .join('\n\n');
