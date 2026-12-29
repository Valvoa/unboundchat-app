// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/services/agent/runtime/prompts/skills_index.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/prompts/system_prompt_tiers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Identity extends Fake implements IdentityService {}

class _Personalities extends Fake implements PersonalityResolver {}

class _Files extends Fake implements WorkspaceFileStore {}

class _Skills extends Fake implements SkillIndexSource {}

class _Memory extends Fake implements MemorySnapshotSource {}

class _Environment extends Fake implements RuntimeEnvironmentProbe {}

class _CompactTexts extends HermesPromptTextsAdapter {
  const _CompactTexts();
  @override
  String skillsIndexBlock(Map<String, List<SkillIndexEntry>> index) =>
      renderSkillsIndex(
        [
          for (final entries in index.values)
            for (final entry in entries)
              SkillIndexLine(
                category: entry.category,
                name: entry.name,
                description: entry.description57,
              ),
        ],
        compactCategories: {'coding'},
      );
}

void main() {
  const texts = HermesPromptTextsAdapter();
  const assembler = PromptAssembler(texts);
  const model = UnifiedModel(
    id: 'anthropic/claude-sonnet-4',
    name: 'Claude',
    provider: ApiProviderType.openRouter,
    supportsTools: true,
  );
  const env = RuntimeEnvironmentFacts(
    platform: 'Android',
    osVersion: '15',
    appVersion: '1.0',
    locale: 'en',
    timeZoneName: 'Europe/Zagreb',
    sshTargetLabels: [],
    permissionModeName: 'semi_autonomous',
    mounts: ['/chat', '/home'],
  );
  final now = DateTime(2026, 9, 27, 12);

  for (final compact in [false, true]) {
    test('frozen structured names match renderer compact=$compact', () {
      final selected = PromptAssembler(compact ? const _CompactTexts() : texts);
      final tiers = selected.build(
        PromptBuildInputs(
          model: model,
          toolNames: {'skill_view'},
          identity: 'Identity',
          personalityName: 'Custom',
          personalityContent:
              '<available_skills>\n'
              '    - invented: fake\n</available_skills>',
          skillsIndex: const {
            'coding': [
              SkillIndexEntry(
                name: 'alpha',
                category: 'coding',
                description57: 'A',
              ),
              SkillIndexEntry(
                name: 'beta',
                category: 'coding',
                description57: 'B',
              ),
            ],
          },
          env: env,
          now: now,
        ),
      );
      expect(
        tiers.volatile,
        contains(
          compact ? '  coding [names only]: alpha, beta' : '    - alpha: A',
        ),
      );
      final frozen = selected.freeze(
        tiers: tiers,
        surface: ToolSurface.empty,
        inputsFingerprint: 'f',
        modelKey: model.id,
        now: now,
      );
      expect(FrozenPrompt.fromJson(frozen.toJson()).skillIndexNames, [
        'alpha',
        'beta',
      ]);
      expect(frozen.skillIndexNames, isNot(contains('invented')));
    });
  }

  test(
    'live assembly bounds SOUL by model window and freezes deterministically',
    () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final soul =
          'private-canary ${'head ' * 120000}'
          'MIDDLE${' tail' * 120000}';
      final stableLengths = <int>[];
      for (final window in [null, 32000, 1000000]) {
        final selected = UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          contextLength: window,
        );
        final input = PromptBuildInputs(
          model: selected,
          toolNames: const {},
          identity: soul,
          skillsIndex: const {},
          env: env,
          now: now,
        );
        logs.clear();
        final tiers = assembler.build(input);
        expect(logs.single, contains('event=agent.orchestrator_run.degraded'));
        expect(logs.single, contains('reason=soul_truncated'));
        expect(logs.single, contains('recordCount=${soul.length}'));
        expect(logs.single, isNot(contains('private-canary')));
        final expected = truncateContextFile(
          soul,
          filename: 'SOUL.md',
          contextLengthTokens: window,
          readPath: '/home/SOUL.md',
        );
        expect(tiers.stable.startsWith(expected), isTrue);
        expect(tiers.stable, contains('/home/SOUL.md'));
        expect(tiers.stable, isNot(contains('MIDDLE')));
        expect(input.identity, soul);
        expect(assembler.build(input).joined, tiers.joined);
        final frozen = assembler.freeze(
          tiers: tiers,
          surface: ToolSurface.empty,
          inputsFingerprint: 'fixed-inputs',
          modelKey: selected.id,
          now: now,
        );
        expect(frozen.systemPrompt, tiers.joined);
        expect(frozen.stableChars, tiers.stableChars);
        expect(
          frozen.toJson(),
          assembler
              .freeze(
                tiers: assembler.build(input),
                surface: ToolSurface.empty,
                inputsFingerprint: 'fixed-inputs',
                modelKey: selected.id,
                now: now,
              )
              .toJson(),
        );
        stableLengths.add(tiers.stable.length);
      }
      expect(stableLengths.last, greaterThan(stableLengths.first));
    },
  );

  PromptBuildInputs inputs({
    MemoryStoreState? memory,
    VisualsLevel visualsLevel = VisualsLevel.normal,
  }) => PromptBuildInputs(
    model: model,
    visualsLevel: visualsLevel,
    toolNames: {'memory', 'skill_view'},
    identity: 'Identity',
    personalityName: 'Concise',
    personalityContent: 'Use few words.',
    skillsIndex: const {},
    memory: memory == null ? null : FrozenMemorySnapshot(memory),
    env: env,
    now: now,
  );

  test(
    'browser workflow is included for every provider only with browser tools',
    () {
      for (final provider in ApiProviderType.values) {
        for (final browser in [false, true]) {
          final tiers = assembler.build(
            PromptBuildInputs(
              model: UnifiedModel(id: 'test', name: 'Test', provider: provider),
              toolNames: browser ? {'browser_snapshot'} : {'read_file'},
              identity: 'Identity',
              skillsIndex: const {},
              env: env,
              now: now,
            ),
          );
          expect(tiers.stable.contains('# Browser workflow'), browser);
        }
      }
    },
  );

  test(
    'visual guidance is stable, follows platform hint and obeys the level',
    () {
      for (final level in VisualsLevel.values) {
        final tiers = assembler.build(inputs(visualsLevel: level));
        expect(tiers.context, isNot(contains('## Visual answers')));
        expect(tiers.volatile, isNot(contains('## Visual answers')));
        if (level == VisualsLevel.off) {
          expect(texts.visualAnswersGuidance(level), isEmpty);
          expect(tiers.stable, isNot(contains('## Visual answers')));
        } else {
          expect(tiers.stable, contains(texts.visualAnswersGuidance(level)));
          expect(
            tiers.stable.indexOf('## Visual answers'),
            greaterThan(tiers.stable.indexOf(texts.platformHint())),
          );
          expect(
            tiers.stable,
            contains(
              level == VisualsLevel.normal
                  ? 'Use at most 4 blocks per answer.'
                  : 'Prefer plain text. Use at most one block when it genuinely fits.',
            ),
          );
        }
      }
    },
  );

  test('visual prompt states wire limits and tells models to split tables', () {
    for (final level in [VisualsLevel.normal, VisualsLevel.less]) {
      final prompt = assembler.build(inputs(visualsLevel: level)).stable;
      expect(prompt, contains('524288 bytes (512 KiB) of UTF-8 JSON'));
      expect(prompt, contains('1–8 columns, 1–100 rows'));
      expect(prompt, contains('Cells: string ≤120'));
      expect(prompt, contains('Split or summarize excess rows'));
    }
  });

  test('visual level changes fingerprint and refreezes at the next turn', () {
    final resolver = PromptInputsResolver(
      chatSettings: () async => AgentChatSettings.defaults(),
      identity: _Identity(),
      personalities: _Personalities(),
      files: _Files(),
      skills: _Skills(),
      memory: _Memory(),
      environment: _Environment(),
      texts: texts,
    );
    String fingerprint(VisualsLevel level) => resolver.structuralFingerprint(
      inputs(visualsLevel: level),
      ToolSurface.empty,
      privateChat: false,
      settings: const AgentRuntimeSettings(),
    );
    expect(VisualsLevel.values.map(fingerprint).toSet(), hasLength(3));
    final frozen = assembler.freeze(
      tiers: assembler.build(inputs()),
      surface: ToolSurface.empty,
      inputsFingerprint: fingerprint(VisualsLevel.normal),
      modelKey: model.id,
      now: now,
    );
    expect(
      assembler.shouldRefreeze(
        frozen: frozen,
        inputsFingerprint: fingerprint(VisualsLevel.less),
        modelKey: model.id,
        lastModelCallAt: now,
        now: now,
        compacted: false,
      ),
      isTrue,
    );
  });

  test('tier order, stable bytes, and tool guidance gate', () {
    final first = assembler.build(
      inputs(memory: MemoryStoreState(memoryEntries: ['one'])),
    );
    final repeat = assembler.build(
      inputs(memory: MemoryStoreState(memoryEntries: ['one'])),
    );
    expect(first.joined, repeat.joined);
    expect(first.stable.indexOf('Identity'), 0);
    expect(first.context.indexOf('Use few words.'), greaterThanOrEqualTo(0));
    expect(first.volatile, contains('MEMORY'));
    final noTools = assembler.build(
      PromptBuildInputs(
        model: model,
        toolNames: const {},
        identity: 'Identity',
        skillsIndex: const {},
        env: env,
        now: now,
      ),
    );
    expect(noTools.stable, isNot(contains('Parallel tool calls')));
  });

  test('memory change alone keeps structural fingerprint and frozen bytes', () {
    final resolver = PromptInputsResolver(
      chatSettings: () async => AgentChatSettings.defaults(),
      identity: _Identity(),
      personalities: _Personalities(),
      files: _Files(),
      skills: _Skills(),
      memory: _Memory(),
      environment: _Environment(),
      texts: texts,
    );
    final before = inputs(memory: MemoryStoreState(memoryEntries: ['one']));
    final after = inputs(memory: MemoryStoreState(memoryEntries: ['two']));
    const settings = AgentRuntimeSettings();
    final fingerprint = resolver.structuralFingerprint(
      before,
      ToolSurface.empty,
      privateChat: false,
      settings: settings,
    );
    expect(
      resolver.structuralFingerprint(
        after,
        ToolSurface.empty,
        privateChat: false,
        settings: settings,
      ),
      fingerprint,
    );
    final frozen = assembler.freeze(
      tiers: assembler.build(before),
      surface: ToolSurface.empty,
      inputsFingerprint: fingerprint,
      modelKey: model.id,
      now: now,
    );
    expect(
      assembler.shouldRefreeze(
        frozen: frozen,
        inputsFingerprint: fingerprint,
        modelKey: model.id,
        lastModelCallAt: now,
        now: now.add(const Duration(minutes: 10)),
        compacted: false,
      ),
      isFalse,
    );
    expect(
      assembler.shouldRefreeze(
        frozen: frozen,
        inputsFingerprint: fingerprint,
        modelKey: model.id,
        lastModelCallAt: now,
        now: now.add(const Duration(minutes: 60)),
        compacted: false,
      ),
      isTrue,
    );
    expect(
      assembler.shouldRefreeze(
        frozen: frozen,
        inputsFingerprint: fingerprint,
        modelKey: model.id,
        lastModelCallAt: now,
        now: now,
        compacted: true,
      ),
      isTrue,
    );
  });

  test('cache directives use four Anthropic markers and Codex key', () {
    final frozen = assembler.freeze(
      tiers: assembler.build(inputs()),
      surface: ToolSurface.empty,
      inputsFingerprint: 'f',
      modelKey: model.id,
      now: now,
    );
    final anthropic = assembler.cacheDirectives(
      prompt: frozen,
      model: model,
      sessionUuid: 'session',
      kind: TurnKind.live,
    );
    expect(anthropic.explicitBreakpoints, isTrue);
    expect(anthropic.systemStableChars, frozen.stableChars);
    expect(anthropic.trailingMessageBreakpoints, 2);
    expect(anthropic.ttl, PromptCacheTtl.oneHour);
    final codex = assembler.cacheDirectives(
      prompt: frozen,
      model: const UnifiedModel(
        id: 'gpt-5',
        name: 'GPT',
        provider: ApiProviderType.chatGpt,
      ),
      sessionUuid: 'session',
      kind: TurnKind.review,
    );
    expect(codex.promptCacheKey, 'session');
    expect(codex.ttl, PromptCacheTtl.fiveMinutes);
  });

  test('freeze copies tool schema bytes before the surface changes', () {
    final schema = <String, Object?>{
      'name': 'read_file',
      'parameters': <String, Object?>{'type': 'object'},
    };
    final surface = ToolSurface(
      tools: [
        RuntimeToolSpec(
          name: 'read_file',
          functionSchema: schema,
          binding: const KernelDirectBinding('read'),
          parallelClass: ToolParallelClass.parallelSafe,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: const {'read'},
          familyId: 'files',
        ),
      ],
      serverTools: const [],
      aliases: const {},
    );
    final frozen = assembler.freeze(
      tiers: assembler.build(inputs()),
      surface: surface,
      inputsFingerprint: 'f',
      modelKey: model.id,
      now: now,
    );
    final fingerprint = frozen.fingerprint;
    schema['name'] = 'changed';
    (schema['parameters']! as Map<String, Object?>)['type'] = 'array';
    expect(frozen.fingerprint, fingerprint);
    expect(frozen.toolSchemas.single['name'], 'read_file');
  });
}
