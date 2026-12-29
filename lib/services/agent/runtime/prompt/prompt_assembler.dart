// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../contracts/prompt_types.dart';
import '../prompts/browser_guidance.dart';
import '../prompts/system_prompt_tiers.dart' show truncateContextFile;
import '../contracts/model_call.dart';
import '../contracts/tool_surface.dart';

/// Builds and freezes the stable, contextual, and changing prompt tiers.
class PromptAssembler {
  const PromptAssembler(this._texts);
  final HermesPromptTexts _texts;

  PromptTiers build(PromptBuildInputs inputs) {
    final identity = truncateContextFile(
      inputs.identity,
      filename: 'SOUL.md',
      contextLengthTokens: inputs.model.contextLength,
      readPath: '/home/SOUL.md',
    );
    if (identity.length < inputs.identity.length) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {
          'reason': LogValue.token('soul_truncated'),
          'recordCount': LogValue.count(inputs.identity.length),
          'keptChars': LogValue.count(identity.length),
        },
      );
    }
    final tools = inputs.toolNames;
    final hasTools = tools.isNotEmpty;
    final skillPointer =
        tools.contains('skill_view') &&
        inputs.skillsIndex.values
            .expand((list) => list)
            .any((skill) => skill.name == 'unboundchat-agent');
    String join(Iterable<String?> parts) => parts
        .map((part) => part?.trim() ?? '')
        .where((part) => part.isNotEmpty)
        .join('\n\n');
    final stable = join([
      identity,
      _texts.helpGuidance(skillPointer: skillPointer),
      if (hasTools) _texts.taskCompletionGuidance(),
      if (hasTools) _texts.parallelToolCallGuidance(),
      _texts.toolGuidanceBlock(toolNames: tools),
      if (hasTools) _texts.steerChannelNote(),
      if (hasTools)
        _texts.toolUseEnforcementGuidance(
          inputs.model,
          hasTerminal: tools.contains('terminal'),
        ),
      if (hasTools)
        _texts.openAiModelExecutionGuidance(
          inputs.model,
          hasTerminal: tools.contains('terminal'),
        ),
      buildBrowserGuidance(
        tools,
        browsingSkillAvailable: inputs.skillsIndex.values
            .expand((list) => list)
            .any((skill) => skill.name == 'web'),
      ),
      _texts.platformHint(),
      _texts.visualAnswersGuidance(inputs.visualsLevel),
      _texts.securityParagraph(),
    ]);
    final context = join([
      if (inputs.personalityName != null && inputs.personalityContent != null)
        _texts.personalityOverlay(
          name: inputs.personalityName!,
          content: inputs.personalityContent!,
        ),
      if (inputs.projectAgentsMd != null &&
          inputs.projectAgentsMd!.trim().isNotEmpty)
        _texts.projectContextFile(
          projectName: inputs.env.projectName ?? 'Project',
          agentsMd: inputs.projectAgentsMd!,
        ),
    ]);
    final volatile = join([
      if (tools.contains('skill_view') || tools.contains('skills_list'))
        _texts.skillsIndexBlock(inputs.skillsIndex),
      inputs.memory?.memoryBlock,
      inputs.memory?.userBlock,
      _texts.timestampLine(inputs.now, timeZoneName: inputs.env.timeZoneName),
      _texts.runtimeEnvironmentBlock(inputs.env),
    ]);
    return PromptTiers(
      stable: stable,
      context: context,
      volatile: volatile,
      skillIndexNames: List.unmodifiable([
        if (tools.contains('skill_view') || tools.contains('skills_list'))
          for (final entries in inputs.skillsIndex.values)
            for (final entry in entries) entry.name,
      ]),
    );
  }

  FrozenPrompt freeze({
    required PromptTiers tiers,
    required ToolSurface surface,
    required String inputsFingerprint,
    required String modelKey,
    required DateTime now,
  }) {
    final snapshot = FrozenPrompt(
      systemPrompt: tiers.joined,
      stableChars: tiers.stableChars,
      toolSchemas: surface.functionSchemas,
      surface: surface.toManifest(),
      inputsFingerprint: inputsFingerprint,
      modelKey: modelKey,
      frozenAt: now,
      skillIndexNames: tiers.skillIndexNames,
    );
    return FrozenPrompt.fromJson(
      (jsonDecode(jsonEncode(snapshot.toJson())) as Map)
          .cast<String, Object?>(),
    );
  }

  /// Call at a turn boundary. A write to memory or skills does not enter this check.
  bool shouldRefreeze({
    required FrozenPrompt? frozen,
    required String inputsFingerprint,
    required String modelKey,
    required DateTime? lastModelCallAt,
    required DateTime now,
    required bool compacted,
  }) =>
      frozen == null ||
      compacted ||
      frozen.inputsFingerprint != inputsFingerprint ||
      frozen.modelKey != modelKey ||
      lastModelCallAt == null ||
      now.difference(lastModelCallAt) >= const Duration(minutes: 60);

  PromptCacheDirectives cacheDirectives({
    required FrozenPrompt prompt,
    required UnifiedModel model,
    required String sessionUuid,
    required TurnKind kind,
  }) => cacheForModel(
    prompt: prompt,
    model: model,
    sessionUuid: sessionUuid,
    kind: kind,
    route: model.provider == ApiProviderType.chatGpt
        ? PromptCacheRoute.codexKey
        : model.provider == ApiProviderType.openRouter &&
              model.id.startsWith('anthropic/')
        ? PromptCacheRoute.anthropicExplicit
        : model.provider == ApiProviderType.openRouter &&
              model.id.startsWith('google/gemini')
        ? PromptCacheRoute.geminiExplicit
        : PromptCacheRoute.implicitPrefix,
  );

  static PromptCacheDirectives cacheForModel({
    required FrozenPrompt prompt,
    required UnifiedModel model,
    required String sessionUuid,
    required TurnKind kind,
    required PromptCacheRoute route,
  }) {
    final ttl = kind == TurnKind.live
        ? PromptCacheTtl.oneHour
        : PromptCacheTtl.fiveMinutes;
    if (route == PromptCacheRoute.none) return PromptCacheDirectives.none;
    if (route == PromptCacheRoute.codexKey &&
        model.provider == ApiProviderType.chatGpt) {
      return PromptCacheDirectives(ttl: ttl, promptCacheKey: sessionUuid);
    }
    if (model.provider != ApiProviderType.openRouter) {
      return PromptCacheDirectives(ttl: ttl);
    }
    final explicit =
        route == PromptCacheRoute.anthropicExplicit ||
        route == PromptCacheRoute.geminiExplicit;
    return PromptCacheDirectives(
      ttl: ttl,
      explicitBreakpoints: explicit,
      systemStableChars: explicit ? prompt.stableChars : null,
      trailingMessageBreakpoints: explicit ? 2 : 0,
    );
  }
}
