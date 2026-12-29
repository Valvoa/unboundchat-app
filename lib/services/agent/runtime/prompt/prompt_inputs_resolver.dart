// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../contracts/prompt_types.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../identity/runtime_context_file_reader.dart';

/// Reads the current inputs used to build and fingerprint a system prompt.
class PromptInputsResolver {
  PromptInputsResolver({
    required Future<AgentChatSettings> Function() chatSettings,
    required IdentityService identity,
    required PersonalityResolver personalities,
    required WorkspaceFileStore files,
    required SkillIndexSource skills,
    required MemorySnapshotSource memory,
    required RuntimeEnvironmentProbe environment,
    required HermesPromptTexts texts,
    DateTime Function()? clock,
  }) : _chatSettings = chatSettings,
       _identity = identity,
       _personalities = personalities,
       _files = files,
       _skills = skills,
       _memory = memory,
       _environment = environment,
       _texts = texts,
       _clock = clock ?? DateTime.now;
  final Future<AgentChatSettings> Function() _chatSettings;
  final IdentityService _identity;
  final PersonalityResolver _personalities;
  final WorkspaceFileStore _files;
  final SkillIndexSource _skills;
  final MemorySnapshotSource _memory;
  final RuntimeEnvironmentProbe _environment;
  final HermesPromptTexts _texts;
  final DateTime Function() _clock;
  final Expando<({int? projectId, Object? sshTargetIds})> _resolvedStructure =
      Expando();

  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) async {
    final personality = session.conversationId == null
        ? null
        : await _personalities.forConversation(session.conversationId!);
    String? projectAgentsMd;
    if (projectId != null) {
      final path = WorkspacePath.parse('/project/AGENTS.md');
      final scope = WorkspaceScopeBinding(
        projectId: projectId,
        conversationId: session.conversationId,
      );
      try {
        projectAgentsMd = await readRuntimeContextFile(_files, scope, path);
      } on WorkspaceException catch (error) {
        if (error.errorCode != AppErrorCode.workspaceNotFound) rethrow;
      }
    }
    final names = surface.modelVisibleToolNames;
    final identity = await _identity.soulDocument();
    final inputs = PromptBuildInputs(
      model: model,
      visualsLevel: (await _chatSettings()).visualsLevel,
      toolNames: names,
      identity: identity?.trim().isNotEmpty == true
          ? identity!
          : _texts.defaultIdentity(),
      personalityName: personality?.name,
      personalityContent: personality?.content,
      projectAgentsMd: projectAgentsMd,
      skillsIndex: await (skillSource ?? _skills).index(
        availableTools: names,
        projectId: projectId,
      ),
      memory: privateChat
          ? null
          : await _memory.snapshot(
              memoryEnabled: settings.memoryEnabled,
              userProfileEnabled: settings.userProfileEnabled,
            ),
      env: await _environment.facts(
        conversationId: session.conversationId,
        projectId: projectId,
        surface: surface,
      ),
      now: _clock(),
    );
    _resolvedStructure[inputs] = (
      projectId: projectId,
      sshTargetIds: session.state['sshTargetIds'],
    );
    return inputs;
  }

  String structuralFingerprint(
    PromptBuildInputs inputs,
    ToolSurface surface, {
    required bool privateChat,
    required AgentRuntimeSettings settings,
  }) {
    String hash(String? text) =>
        sha256.convert(utf8.encode(text ?? '')).toString();
    final data = [
      '${inputs.model.provider.name}:${inputs.model.id}',
      surface.fingerprint,
      hash(inputs.identity),
      inputs.personalityName ?? '',
      hash(inputs.personalityContent),
      _resolvedStructure[inputs]?.projectId,
      inputs.env.projectName ?? '',
      hash(inputs.projectAgentsMd),
      privateChat,
      settings.memoryEnabled,
      settings.userProfileEnabled,
      _resolvedStructure[inputs]?.sshTargetIds ?? inputs.env.sshTargetLabels,
      inputs.env.locale,
      inputs.visualsLevel.jsonName,
      // Refresh only when the advertised catalog changes. Skill bodies and
      // device-local view/use counters must not churn the frozen prompt.
      hash(_texts.skillsIndexBlock(inputs.skillsIndex)),
    ];
    return sha256.convert(utf8.encode(jsonEncode(data))).toString();
  }
}
