// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompts/hermes_prompt_texts.dart';
import 'package:unboundchat/services/agent/runtime/prompts/system_prompt_tiers.dart';

const _allTools = {
  'todo_list',
  'clarify',
  'memory',
  'session_search',
  'skills_list',
  'skill_view',
  'skill_manage',
  'delegate_task',
  'execute_code',
  'web_search',
  'read_file',
};

final _clock = PromptClock(
  now: DateTime(2026, 9, 27, 12),
  sessionStart: DateTime(2026, 9, 27, 9),
  utcOffset: const Duration(hours: 2),
  ianaZone: 'Europe/Zagreb',
  zoneAbbreviation: 'CEST',
);

const _environment = RuntimeEnvironmentFacts(
  operatingSystem: 'Android 15',
  deviceClass: PromptDeviceClass.phone,
  permissionMode: PromptPermissionMode.semiAutonomous,
);

final _skillsIndex = renderSkillsIndex(const [
  SkillIndexLine(
    category: 'general',
    name: 'unboundchat-agent',
    description: 'Help with UnboundChat settings and features.',
  ),
]);

PromptInputs _inputs({
  Set<String> tools = _allTools,
  String model = 'anthropic/claude-opus-5',
  String? soul,
  String? personality,
  String? project,
  String? skills,
  String? memoryBlock = 'MEMORY (your personal notes) [10% — 220/2,200 chars]',
  String? userBlock = 'USER PROFILE (who the user is) [5% — 70/1,375 chars]',
  int? contextLength,
  GuidanceGate enforcement = const GuidanceGate.auto(),
  GuidanceGate execution = const GuidanceGate.auto(),
}) => PromptInputs(
  toolNames: tools,
  modelId: model,
  clock: _clock,
  environment: _environment,
  soulText: soul,
  personalityText: personality,
  projectContextText: project,
  skillsIndex: skills ?? _skillsIndex,
  memoryBlock: memoryBlock,
  userBlock: userBlock,
  contextLengthTokens: contextLength,
  toolUseEnforcement: enforcement,
  executionGuidance: execution,
);

/// Asserts [parts] appear in [text] in this order.
void _expectOrder(String text, List<String> parts) {
  var cursor = -1;
  for (final part in parts) {
    final index = text.indexOf(part, cursor + 1);
    expect(index, greaterThan(cursor), reason: 'out of order: $part');
    cursor = index;
  }
}

void main() {
  test('browser rules follow the tool surface on every model', () {
    for (final model in ['openai/gpt-5', 'anthropic/claude', 'google/gemini']) {
      final prompt = buildSystemPromptTiers(
        _inputs(tools: {'browser_snapshot'}, model: model),
      ).stable;
      expect(prompt, contains('# Browser workflow'));
      expect(prompt, contains('fresh observation'));
      expect(prompt, contains('Unknown effects'));
      expect(
        buildSystemPromptTiers(_inputs(model: model)).stable,
        isNot(contains('# Browser workflow')),
      );
    }
  });

  group('tier ordering mirrors Hermes build_system_prompt_parts', () {
    test('stable tier order', () {
      final tiers = buildSystemPromptTiers(_inputs(model: 'openai/gpt-5.4'));
      _expectOrder(tiers.stable, [
        defaultAgentIdentity,
        unboundChatAgentHelpGuidance,
        taskCompletionGuidance,
        parallelToolCallGuidance,
        buildMemoryGuidance(),
        sessionSearchGuidance,
        skillsGuidance,
        steerChannelNote,
        toolUseEnforcementGuidance,
        buildExecutionGuidance(terminalAvailable: false),
        asyncHandoffGuidance,
        unboundChatPlatformHint,
      ]);
      expect(tiers.stable, startsWith(defaultAgentIdentity));
      expect(tiers.stable, endsWith(unboundChatPlatformHint));
    });

    test('the tool guidance block joins its parts with one space', () {
      final stable = buildSystemPromptTiers(_inputs()).stable;
      expect(
        stable,
        contains(
          '${buildMemoryGuidance()} $sessionSearchGuidance $skillsGuidance',
        ),
      );
    });

    test('context and volatile tiers', () {
      final tiers = buildSystemPromptTiers(
        _inputs(personality: 'Be a patient tutor.', project: 'Use tabs.'),
      );
      expect(
        tiers.context,
        'Be a patient tutor.\n\n'
        '# Project Context\n\n'
        'The following project context files have been loaded and should be '
        'followed:\n\n'
        '## AGENTS.md\n\nUse tabs.',
      );
      _expectOrder(tiers.volatile, [
        '## Skills\n',
        'MEMORY (your personal notes)',
        'USER PROFILE (who the user is)',
        'Conversation started: Sunday, September 27, 2026',
        'Model: anthropic/claude-opus-5',
        runtimeEnvironmentHeading,
        runtimeEnvironmentEnd,
      ]);
      expect(tiers.volatile, endsWith(runtimeEnvironmentEnd));
      expect(
        tiers.full,
        '${tiers.stable}\n\n${tiers.context}\n\n${tiers.volatile}',
      );
    });

    test('empty context tier is skipped in the full prompt', () {
      final tiers = buildSystemPromptTiers(_inputs());
      expect(tiers.context, isEmpty);
      expect(tiers.full, '${tiers.stable}\n\n${tiers.volatile}');
    });

    test('SOUL replaces the default identity', () {
      final tiers = buildSystemPromptTiers(_inputs(soul: '  I am Ada.  '));
      expect(tiers.stable, startsWith('I am Ada.\n\n'));
      expect(tiers.stable, isNot(contains(defaultAgentIdentity)));
    });
  });

  group('gating', () {
    test('no tools: no tool guidance, steer, skills index or models', () {
      final tiers = buildSystemPromptTiers(
        _inputs(tools: const {}, model: 'openai/gpt-5.4'),
      );
      expect(tiers.stable, isNot(contains(taskCompletionGuidance)));
      expect(tiers.stable, isNot(contains(parallelToolCallGuidance)));
      expect(tiers.stable, isNot(contains(steerChannelNote)));
      expect(tiers.stable, isNot(contains('# Tool-use enforcement')));
      expect(tiers.stable, isNot(contains('# Execution discipline')));
      expect(tiers.stable, contains(unboundChatAgentHelpGuidanceNoSkills));
      expect(tiers.volatile, isNot(contains('## Skills')));
    });

    test('each guidance part follows its tool', () {
      final stable = buildSystemPromptTiers(
        _inputs(tools: const {'read_file'}),
      ).stable;
      expect(stable, contains(taskCompletionGuidance));
      expect(stable, isNot(contains(sessionSearchGuidance)));
      expect(stable, isNot(contains(skillsGuidance)));
      expect(stable, isNot(contains('persistent memory')));
      expect(stable, isNot(contains(asyncHandoffGuidance)));
    });

    test('memory guidance narrows with the stores', () {
      final inputs = PromptInputs(
        toolNames: const {'memory'},
        modelId: 'x',
        clock: _clock,
        environment: _environment,
        memoryEnabled: false,
        memoryBlock: 'MEMORY BLOCK',
        userBlock: 'USER BLOCK',
      );
      final tiers = buildSystemPromptTiers(inputs);
      expect(
        tiers.stable,
        contains(
          buildMemoryGuidance(
            memoryEnabled: false,
            skillManageAvailable: false,
          ),
        ),
      );
      expect(tiers.volatile, isNot(contains('MEMORY BLOCK')));
      expect(tiers.volatile, contains('USER BLOCK'));
    });

    test('gpt gets enforcement and execution guidance', () {
      final stable = buildSystemPromptTiers(
        _inputs(model: 'openai/gpt-5.4'),
      ).stable;
      expect(stable, contains(toolUseEnforcementGuidance));
      expect(stable, contains('# Execution discipline'));
      expect(stable, isNot(contains('# Google model operational')));
    });

    test('claude gets neither', () {
      final stable = buildSystemPromptTiers(_inputs()).stable;
      expect(stable, isNot(contains(toolUseEnforcementGuidance)));
      expect(stable, isNot(contains('# Execution discipline')));
      expect(stable, isNot(contains('# Google model operational')));
    });

    test('gemini gets enforcement plus the Google block, not execution', () {
      final stable = buildSystemPromptTiers(
        _inputs(model: 'google/gemini-3-pro'),
      ).stable;
      _expectOrder(stable, [
        toolUseEnforcementGuidance,
        '# Google model operational directives',
      ]);
      expect(stable, isNot(contains('# Execution discipline')));
    });

    test('execution guidance follows the terminal tool', () {
      final stable = buildSystemPromptTiers(
        _inputs(
          tools: {..._allTools, 'terminal', 'process'},
          model: 'deepseek/deepseek-v4',
        ),
      ).stable;
      expect(stable, contains(buildExecutionGuidance(terminalAvailable: true)));
    });

    test('config gates force or list models like Hermes _model_gate', () {
      final forcedOff = buildSystemPromptTiers(
        _inputs(
          model: 'openai/gpt-5.4',
          enforcement: GuidanceGate.parse('never'),
          execution: GuidanceGate.parse(false),
        ),
      ).stable;
      expect(forcedOff, isNot(contains(toolUseEnforcementGuidance)));
      expect(forcedOff, isNot(contains('# Execution discipline')));

      final forcedOn = buildSystemPromptTiers(
        _inputs(execution: GuidanceGate.parse('YES')),
      ).stable;
      expect(forcedOn, contains('# Execution discipline'));

      expect(
        modelGate(GuidanceGate.parse(['Claude']), 'anthropic/claude-x', []),
        isTrue,
      );
      expect(
        modelGate(GuidanceGate.parse('auto'), 'mistral-large', ['mistral']),
        isTrue,
      );
      expect(modelGate(GuidanceGate.parse(null), null, ['gpt']), isFalse);
    });

    test('help guidance needs skill_view and the skill in the index', () {
      final withSkill = buildSystemPromptTiers(_inputs()).stable;
      expect(withSkill, contains(unboundChatAgentHelpGuidance));

      final noView = buildSystemPromptTiers(
        _inputs(tools: {..._allTools}..remove('skill_view')),
      ).stable;
      expect(noView, contains(unboundChatAgentHelpGuidanceNoSkills));

      final noSkill = buildSystemPromptTiers(
        _inputs(
          skills: renderSkillsIndex(const [
            SkillIndexLine(category: 'x', name: 'other', description: 'd'),
          ]),
        ),
      ).stable;
      expect(noSkill, contains(unboundChatAgentHelpGuidanceNoSkills));
    });
  });

  group('byte stability', () {
    test('same inputs produce identical bytes', () {
      final first = buildSystemPromptTiers(_inputs(project: 'Rules.'));
      final second = buildSystemPromptTiers(_inputs(project: 'Rules.'));
      expect(second.full, first.full);
      expect(second.stable, first.stable);
    });

    test('memory only changes the volatile tier', () {
      final before = buildSystemPromptTiers(_inputs());
      final after = buildSystemPromptTiers(
        _inputs(memoryBlock: 'MEMORY (your personal notes) [changed]'),
      );
      expect(after.stable, before.stable);
      expect(after.context, before.context);
      expect(after.volatile, isNot(before.volatile));
    });

    test('tool set iteration order does not matter', () {
      final a = buildSystemPromptTiers(_inputs(tools: {'memory', 'read_file'}));
      final b = buildSystemPromptTiers(_inputs(tools: {'read_file', 'memory'}));
      expect(b.full, a.full);
    });
  });

  group('context-file truncation (Hermes _truncate_content)', () {
    test('content at the cap is untouched; one more char truncates', () {
      final atCap = 'a' * contextFileMaxChars;
      expect(truncateContextFile(atCap, filename: 'AGENTS.md'), atCap);

      final over = '${'h' * 14000}${'m' * 2001}${'t' * 4000}';
      expect(over.length, contextFileMaxChars + 1);
      final truncated = truncateContextFile(
        over,
        filename: 'AGENTS.md',
        readPath: '/project/AGENTS.md',
      );
      expect(
        truncated,
        '${'h' * 14000}'
        '\n\n[...truncated AGENTS.md: kept 14000+4000 of 20001 chars. The '
        'middle is omitted — if you need the full instructions, read the '
        'complete file with the read_file tool: /project/AGENTS.md]\n\n'
        '${'t' * 4000}',
      );
    });

    test('dynamic cap: floor, window slice and ceiling', () {
      expect(dynamicContextFileMaxChars(null), 20000);
      expect(dynamicContextFileMaxChars(0), 20000);
      expect(dynamicContextFileMaxChars(32000), 20000);
      expect(dynamicContextFileMaxChars(200000), 48000);
      expect(dynamicContextFileMaxChars(1000000), 240000);
      expect(dynamicContextFileMaxChars(10000000), 500000);
    });

    test('the assembler truncates project context with the window cap', () {
      final project = 'x' * 30000;
      final small = buildSystemPromptTiers(_inputs(project: project));
      expect(
        small.context,
        contains('[...truncated AGENTS.md: kept 14000+4000'),
      );
      final large = buildSystemPromptTiers(
        _inputs(project: project, contextLength: 200000),
      );
      expect(large.context, isNot(contains('[...truncated')));
    });

    test('a cut never splits a surrogate pair', () {
      const emoji = '😀';
      final text = 'a' * 13999 + emoji + 'b' * 7000;
      final truncated = truncateContextFile(
        text,
        filename: 'f',
        maxChars: 20000,
      );
      expect(truncated, isNot(contains('\uD83D\n')));
      expect(truncated.startsWith('a' * 13999), isTrue);
      expect(truncated.codeUnitAt(13999), isNot(0xD83D));
    });
  });
}
