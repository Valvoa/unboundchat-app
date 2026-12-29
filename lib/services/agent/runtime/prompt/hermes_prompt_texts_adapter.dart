// SPDX-License-Identifier: MIT
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import '../../../../features/chat/domain/ui_blocks/ui_block_catalog_entry.dart';
import '../../../../features/chat/domain/ui_blocks/ui_block_guidance.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../contracts/prompt_types.dart' as contract;
import '../prompts/hermes_compaction_texts.dart' as compression;
import '../prompts/hermes_learning_texts.dart' as learning;
import '../prompts/hermes_prompt_texts.dart' as texts;
import '../prompts/prompt_environment.dart' as environment;
import '../prompts/skills_index.dart' as skills;
import '../prompts/system_prompt_tiers.dart' as tiers;

/// The only bridge from runtime prompt contracts to the ported Hermes texts.
class HermesPromptTextsAdapter implements contract.HermesPromptTexts {
  const HermesPromptTextsAdapter();

  String summarizeToolResult(
    String name,
    String? arguments,
    String? result, {
    required SessionToolOutcome? outcome,
    required SessionEffect effect,
  }) => compression.summarizeToolResult(
    name,
    arguments,
    result,
    outcome: outcome,
    effect: effect,
  );

  @override
  String defaultIdentity() => texts.defaultAgentIdentity;
  @override
  String helpGuidance({required bool skillPointer}) => skillPointer
      ? texts.unboundChatAgentHelpGuidance
      : texts.unboundChatAgentHelpGuidanceNoSkills;
  @override
  String taskCompletionGuidance() => texts.taskCompletionGuidance;
  @override
  String parallelToolCallGuidance() => texts.parallelToolCallGuidance;
  @override
  String? toolGuidanceBlock({required Set<String> toolNames}) {
    final parts = <String>[
      if (toolNames.any(
        (name) => name.startsWith('web_') || name.startsWith('browser_'),
      ))
        'When an answer depends on web sources, state only what sources you '
            'successfully read support, and say plainly what you could not verify. '
            'Search snippets, failed reads and error pages are leads, not verification. '
            'After a redirect, cite final_url.',
      if (toolNames.contains('memory'))
        texts.buildMemoryGuidance(
          skillManageAvailable: toolNames.contains('skill_manage'),
        ),
      if (toolNames.contains('session_search')) texts.sessionSearchGuidance,
      if (toolNames.contains('skill_manage')) texts.skillsGuidance,
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }

  @override
  String steerChannelNote() => texts.steerChannelNote;
  @override
  String? toolUseEnforcementGuidance(
    UnifiedModel model, {
    required bool hasTerminal,
  }) {
    if (!tiers.modelGate(
      const tiers.GuidanceGate.auto(),
      model.id,
      texts.toolUseEnforcementModels,
    )) {
      return null;
    }
    final google =
        model.id.toLowerCase().contains('gemini') ||
        model.id.toLowerCase().contains('gemma');
    return google
        ? '${texts.toolUseEnforcementGuidance}\n\n${texts.buildGoogleModelOperationalGuidance(terminalAvailable: hasTerminal)}'
        : texts.toolUseEnforcementGuidance;
  }

  @override
  String? openAiModelExecutionGuidance(
    UnifiedModel model, {
    required bool hasTerminal,
  }) =>
      tiers.modelGate(
        const tiers.GuidanceGate.auto(),
        model.id,
        texts.executionGuidanceModels,
      )
      ? texts.buildExecutionGuidance(terminalAvailable: hasTerminal)
      : null;
  @override
  String platformHint() => texts.unboundChatPlatformHint;
  @override
  String visualAnswersGuidance(VisualsLevel level) => uiBlockGuidance(
    uiBlockCatalog,
    visuals: UiBlockVisuals.values.byName(level.name),
  );

  @override
  String securityParagraph() => '';
  @override
  String personalityOverlay({required String name, required String content}) =>
      content.trim();
  @override
  String projectContextFile({
    required String projectName,
    required String agentsMd,
  }) =>
      '${texts.projectContextIntro}${tiers.truncateContextFile('## AGENTS.md ($projectName)\n\n$agentsMd', filename: 'AGENTS.md', readPath: '/project/AGENTS.md')}';
  @override
  String skillsIndexBlock(Map<String, List<SkillIndexEntry>> index) =>
      skills.renderSkillsIndex([
        for (final entry in index.entries)
          for (final skill in entry.value)
            skills.SkillIndexLine(
              category: entry.key,
              name: skill.name,
              description: skill.description57,
            ),
      ]);
  @override
  String timestampLine(DateTime now, {required String timeZoneName}) =>
      environment.buildTimestampLine(
        environment.PromptClock(
          now: now,
          sessionStart: now,
          utcOffset: now.timeZoneOffset,
          ianaZone: timeZoneName,
        ),
      );
  @override
  String runtimeEnvironmentBlock(contract.RuntimeEnvironmentFacts facts) =>
      environment.buildRuntimeEnvironmentBlock(
        environment.RuntimeEnvironmentFacts(
          operatingSystem: '${facts.platform} ${facts.osVersion}',
          deviceClass:
              {
                'android': environment.PromptDeviceClass.phone,
                'ios': environment.PromptDeviceClass.phone,
                'macos': environment.PromptDeviceClass.desktop,
                'windows': environment.PromptDeviceClass.desktop,
                'linux': environment.PromptDeviceClass.desktop,
              }[facts.platform.toLowerCase()] ??
              environment.PromptDeviceClass.desktop,
          permissionMode:
              {
                'ask_every_time': environment.PromptPermissionMode.askEveryTime,
                'semi_autonomous':
                    environment.PromptPermissionMode.semiAutonomous,
                'fully_autonomous':
                    environment.PromptPermissionMode.fullyAutonomous,
              }[facts.permissionModeName] ??
              environment.PromptPermissionMode.askEveryTime,
          appVersion: facts.appVersion,
          sshTargetNames: facts.sshTargetLabels,
          projectMounted: facts.mounts.contains('/project'),
        ),
      );
  @override
  String formatSteerMarker(String text) => texts.formatSteerMarker(text);
  @override
  String get summaryPrefix => compression.summaryPrefix;
  @override
  String get summaryEndMarker => compression.summaryEndMarker;
  @override
  String get mergedPriorContextHeader => compression.mergedPriorContextHeader;
  @override
  String get mergedSummaryDelimiter => compression.mergedSummaryDelimiter;
  @override
  String compactionInstructions({
    String? previousSummary,
    String? focusTopic,
  }) => compression.buildCompactionSummaryPrompt(
    contentToSummarize: '',
    summaryBudgetTokens: 2000,
    hasUserTurn: true,
    previousSummary: previousSummary,
    focusTopic: focusTopic,
  );
  @override
  String get memoryReviewPrompt => learning.memoryReviewPrompt;
  @override
  String get skillReviewPrompt => learning.skillReviewPrompt;
  @override
  String get combinedReviewPrompt => learning.combinedReviewPrompt;
  @override
  String get curatorReviewPrompt => learning.curatorReviewPrompt;
  @override
  String learnPrompt(String topicOrUrl) =>
      learning.buildLearnPrompt(topicOrUrl);
  @override
  String refineFocusSuffix(String focus) => learning.withRefineFocus('', focus);
}
