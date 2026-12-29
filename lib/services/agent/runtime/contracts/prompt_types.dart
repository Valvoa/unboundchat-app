// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import 'tool_surface.dart';

Object? _canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalJson(value[key]),
    };
  }
  if (value is List) return value.map(_canonicalJson).toList();
  return value;
}

/// Separates stable and changing prompt text so cache boundaries stay clear.
class PromptTiers {
  const PromptTiers({
    required this.stable,
    required this.context,
    required this.volatile,
    this.skillIndexNames,
  });
  final String stable;
  final String context;
  final String volatile;

  /// Private structured evidence from the index supplied to the renderer.
  final List<String>? skillIndexNames;
  String get joined =>
      [stable, context, volatile].where((tier) => tier.isNotEmpty).join('\n\n');
  int get stableChars => stable.length;
}

/// Preserves exact prompt bytes and tool order for repeated or resumed calls.
class FrozenPrompt {
  const FrozenPrompt({
    required this.systemPrompt,
    required this.stableChars,
    required this.toolSchemas,
    required this.surface,
    required this.inputsFingerprint,
    required this.modelKey,
    required this.frozenAt,
    this.skillIndexNames,
  });
  final String systemPrompt;
  final int stableChars;
  final List<Map<String, Object?>> toolSchemas;
  final FrozenToolSurfaceManifest surface;
  final String inputsFingerprint;
  final String modelKey;
  final DateTime frozenAt;

  /// Null for older prompts whose rendered prose has no trusted provenance.
  /// Names stay in local prompt storage, never diagnostic fields.
  final List<String>? skillIndexNames;
  String get fingerprint => sha256
      .convert(
        utf8.encode('$systemPrompt${jsonEncode(_canonicalJson(toolSchemas))}'),
      )
      .toString();
  Map<String, Object?> toJson() => {
    'systemPrompt': systemPrompt,
    'stableChars': stableChars,
    'toolSchemas': toolSchemas,
    'surface': surface.toJson(),
    'inputsFingerprint': inputsFingerprint,
    'modelKey': modelKey,
    'frozenAt': frozenAt.toIso8601String(),
    if (skillIndexNames != null) 'skillIndexNames': skillIndexNames,
  };
  factory FrozenPrompt.fromJson(Map<String, Object?> json) => FrozenPrompt(
    systemPrompt: json['systemPrompt'] as String,
    stableChars: json['stableChars'] as int,
    toolSchemas: (json['toolSchemas'] as List)
        .map((schema) => (schema as Map).cast<String, Object?>())
        .toList(),
    surface: FrozenToolSurfaceManifest.fromJson(
      (json['surface'] as Map).cast<String, Object?>(),
    ),
    inputsFingerprint: json['inputsFingerprint'] as String,
    modelKey: json['modelKey'] as String,
    frozenAt: DateTime.parse(json['frozenAt'] as String),
    skillIndexNames: (json['skillIndexNames'] as List?)?.cast<String>(),
  );
}

enum PromptCacheTtl { fiveMinutes, oneHour }

/// Tells provider adapters where a frozen prompt can be cached.
class PromptCacheDirectives {
  const PromptCacheDirectives({
    this.explicitBreakpoints = false,
    this.systemStableChars,
    this.trailingMessageBreakpoints = 0,
    this.ttl = PromptCacheTtl.fiveMinutes,
    this.promptCacheKey,
  });
  static const none = PromptCacheDirectives();
  final bool explicitBreakpoints;
  final int? systemStableChars;
  final int trailingMessageBreakpoints;
  final PromptCacheTtl ttl;
  final String? promptCacheKey;
}

/// Supplies device and workspace facts for the prompt's changing tier.
class RuntimeEnvironmentFacts {
  const RuntimeEnvironmentFacts({
    required this.platform,
    required this.osVersion,
    required this.appVersion,
    required this.locale,
    required this.timeZoneName,
    required this.sshTargetLabels,
    required this.permissionModeName,
    required this.mounts,
    this.projectName,
  });
  final String platform;
  final String osVersion;
  final String appVersion;
  final String locale;
  final String timeZoneName;
  final List<String> sshTargetLabels;
  final String permissionModeName;
  final List<String> mounts;
  final String? projectName;
}

/// Collects the resolved sources used to assemble one system prompt.
class PromptBuildInputs {
  const PromptBuildInputs({
    required this.model,
    required this.toolNames,
    required this.identity,
    this.visualsLevel = VisualsLevel.normal,
    this.personalityName,
    this.personalityContent,
    this.projectAgentsMd,
    required this.skillsIndex,
    this.memory,
    required this.env,
    required this.now,
  });
  final UnifiedModel model;
  final Set<String> toolNames;
  final String identity;

  /// User preference that controls stable visual-answer guidance.
  final VisualsLevel visualsLevel;
  final String? personalityName;
  final String? personalityContent;
  final String? projectAgentsMd;
  final Map<String, List<SkillIndexEntry>> skillsIndex;
  final FrozenMemorySnapshot? memory;
  final RuntimeEnvironmentFacts env;
  final DateTime now;
}

abstract interface class HermesPromptTexts {
  String defaultIdentity();
  String helpGuidance({required bool skillPointer});
  String taskCompletionGuidance();
  String parallelToolCallGuidance();
  String? toolGuidanceBlock({required Set<String> toolNames});
  String steerChannelNote();
  String? toolUseEnforcementGuidance(
    UnifiedModel model, {
    required bool hasTerminal,
  });
  String? openAiModelExecutionGuidance(
    UnifiedModel model, {
    required bool hasTerminal,
  });
  String platformHint();

  /// Guidance for native visuals, or empty text when disabled.
  String visualAnswersGuidance(VisualsLevel level);
  String securityParagraph();
  String personalityOverlay({required String name, required String content});
  String projectContextFile({
    required String projectName,
    required String agentsMd,
  });
  String skillsIndexBlock(Map<String, List<SkillIndexEntry>> index);
  String timestampLine(DateTime now, {required String timeZoneName});
  String runtimeEnvironmentBlock(RuntimeEnvironmentFacts facts);
  String formatSteerMarker(String text);
  String get summaryPrefix;
  String get summaryEndMarker;
  String get mergedPriorContextHeader;
  String get mergedSummaryDelimiter;
  String compactionInstructions({String? previousSummary, String? focusTopic});
  String get memoryReviewPrompt;
  String get skillReviewPrompt;
  String get combinedReviewPrompt;
  String get curatorReviewPrompt;
  String learnPrompt(String topicOrUrl);
  String refineFocusSuffix(String focus);
}

abstract interface class IdentityService {
  Future<String?> soulDocument();
}

abstract interface class PersonalityResolver {
  Future<({String name, String content})?> forConversation(int conversationId);
}

abstract interface class SkillIndexSource {
  Future<Map<String, List<SkillIndexEntry>>> index({
    required Set<String> availableTools,
    int? projectId,
  });
}

abstract interface class MemorySnapshotSource {
  Future<FrozenMemorySnapshot?> snapshot({
    required bool memoryEnabled,
    required bool userProfileEnabled,
  });
}

abstract interface class RuntimeEnvironmentProbe {
  Future<RuntimeEnvironmentFacts> facts({
    required int? conversationId,
    required int? projectId,
    required ToolSurface surface,
  });
}
