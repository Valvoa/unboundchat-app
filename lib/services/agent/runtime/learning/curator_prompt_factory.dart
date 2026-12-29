// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../contracts/model_call.dart';
import '../contracts/prompt_types.dart';
import '../contracts/tool_surface.dart';
import '../prompt/prompt_assembler.dart';

/// Freezes the prompt and tool surface for the curator's LLM pass on
/// [model].
typedef CuratorPromptFactory =
    Future<FrozenPrompt> Function(UnifiedModel model);

/// Hermes' curator fork is a fresh agent restricted to the `skills` toolset
/// with no context files and no memory (agent/curator.py `_run_llm_review`):
/// the default identity, the curator tool surface and the skills index.
class HermesCuratorPromptFactory {
  const HermesCuratorPromptFactory({
    required this.registry,
    required this.models,
    required this.skills,
    required this.texts,
    required this.environment,
    this.platform,
  });

  final ToolRegistry registry;
  final AgentModelResolver models;
  final SkillRepository skills;
  final HermesPromptTexts texts;
  final RuntimeEnvironmentProbe environment;
  final TargetPlatform? platform;

  Future<FrozenPrompt> call(UnifiedModel model) async {
    final surface = await registry.build(
      ToolSurfaceRequest(
        kind: TurnKind.curator,
        conversationId: null,
        projectId: null,
        model: model,
        modelProfile: models.profileFor(model),
        privateChat: false,
        memoryEnabled: false,
        userProfileEnabled: false,
        grantedSshTargets: const [],
        mcpServers: const [],
        connectorAccountsLinked: false,
        platform: platform ?? defaultTargetPlatform,
      ),
    );
    final names = surface.modelVisibleToolNames;
    final now = DateTime.now();
    final assembler = PromptAssembler(texts);
    final tiers = assembler.build(
      PromptBuildInputs(
        model: model,
        toolNames: names,
        identity: texts.defaultIdentity(),
        skillsIndex: await skills.index(availableTools: names),
        env: await environment.facts(
          conversationId: null,
          projectId: null,
          surface: surface,
        ),
        now: now,
      ),
    );
    return assembler.freeze(
      tiers: tiers,
      surface: surface,
      inputsFingerprint: 'curator',
      modelKey: model.uniqueKey,
      now: now,
    );
  }
}
