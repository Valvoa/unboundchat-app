// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';

void main() {
  test(
    'default plain-chat prompt with visuals leaves free-tier headroom',
    () async {
      final proxy = File(
        'supabase/functions/free-tier-proxy/index.ts',
      ).readAsStringSync();
      final matches = RegExp(
        r'const MAX_SYSTEM_INPUT_CHARS = (\d+);',
      ).allMatches(proxy).toList();
      expect(
        matches,
        hasLength(1),
        reason: 'Read the actual proxy system budget.',
      );
      final budget = int.parse(matches.single.group(1)!);
      final defaults = AgentChatSettings.defaults();
      const texts = HermesPromptTextsAdapter();
      final surface = ToolSurface.empty;
      final environment = await const DeviceRuntimeEnvironmentProbe().facts(
        conversationId: null,
        projectId: null,
        surface: surface,
      );
      final tiers = const PromptAssembler(texts).build(
        PromptBuildInputs(
          model: const UnifiedModel(
            id: 'free-tier',
            name: 'Free',
            provider: ApiProviderType.openRouter,
          ),
          toolNames: surface.modelVisibleToolNames,
          identity: texts.defaultIdentity(),
          visualsLevel: defaults.visualsLevel,
          skillsIndex: const {},
          env: environment,
          now: DateTime.utc(2026, 10, 30, 12),
        ),
      );
      expect(tiers.stable, contains('## Visual answers'));
      // Count safety too, conservatively, even when sent as a separate message.
      final prompt = systemPromptWithAiSafetyPolicy(tiers.joined)!;
      // Leave room for runtime-fact variation and future common guidance.
      const margin = 2000;
      expect(
        prompt.length,
        lessThanOrEqualTo(budget - margin),
        reason:
            'Default plain-chat system prompt: ${prompt.length} characters; '
            'proxy budget: $budget; required headroom: $margin characters.',
      );
    },
  );
}
