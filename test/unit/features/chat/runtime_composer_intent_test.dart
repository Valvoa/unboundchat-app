// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/domain/runtime_v2_message_metadata.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_autocomplete.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';

void main() {
  group('resolveRuntimeComposerSubmission', () {
    test('plain text stays plain', () {
      final result = resolveRuntimeComposerSubmission(text: 'hello there');
      expect(result.text, 'hello there');
      expect(result.hasCommand, isFalse);
    });

    test('an unknown slash word is ordinary text, not a command', () {
      final result = resolveRuntimeComposerSubmission(
        text: '/etc/hosts looks wrong',
        knownSkills: {'etc'},
      );
      expect(result.text, '/etc/hosts looks wrong');
      expect(result.hasCommand, isFalse);
      final unknown = resolveRuntimeComposerSubmission(text: '/nope do it');
      expect(unknown.text, '/nope do it');
      expect(unknown.hasCommand, isFalse);
    });

    test('/deep-research preloads the skill and keeps the question', () {
      final result = resolveRuntimeComposerSubmission(
        text: '/deep-research compare heat pumps',
      );
      expect(result.text, 'compare heat pumps');
      expect(result.preloadSkills, [runtimeDeepResearchSkill]);
      expect(result.command, isNull);
    });

    test('/learn needs a topic; alone it is sent as typed', () {
      final learn = resolveRuntimeComposerSubmission(
        text: '/learn https://example.com/guide',
      );
      expect(learn.command, isA<RuntimeLearnCommand>());
      expect(
        (learn.command! as RuntimeLearnCommand).topicOrUrl,
        'https://example.com/guide',
      );
      final bare = resolveRuntimeComposerSubmission(text: '/learn');
      expect(bare.hasCommand, isFalse);
      expect(bare.text, '/learn');
    });

    test('/refine and /personality take optional arguments', () {
      final refine = resolveRuntimeComposerSubmission(text: '/refine');
      expect((refine.command! as RuntimeRefineCommand).focus, isNull);
      final focused = resolveRuntimeComposerSubmission(
        text: '/refine shorter answers',
      );
      expect(
        (focused.command! as RuntimeRefineCommand).focus,
        'shorter answers',
      );
      final personality = resolveRuntimeComposerSubmission(
        text: '/personality Coach',
      );
      expect((personality.command! as RuntimePersonalityCommand).name, 'Coach');
    });

    test('a known skill becomes a skill command with its instruction', () {
      final result = resolveRuntimeComposerSubmission(
        text: '/tracker log 2 coffees',
        knownSkills: {'tracker'},
      );
      final command = result.command! as RuntimeSkillCommand;
      expect(command.skillName, 'tracker');
      expect(command.args, 'log 2 coffees');
      expect(result.text, 'log 2 coffees');
    });

    test('built-ins win over a skill with the same name', () {
      final result = resolveRuntimeComposerSubmission(
        text: '/learn cooking',
        knownSkills: {'learn'},
      );
      expect(result.command, isA<RuntimeLearnCommand>());
    });

    test('a chip wins over typed text', () {
      final research = resolveRuntimeComposerSubmission(
        text: '/learn this',
        intent: const RuntimeDeepResearchIntent(),
      );
      expect(research.preloadSkills, [runtimeDeepResearchSkill]);
      expect(research.text, '/learn this');
      final skill = resolveRuntimeComposerSubmission(
        text: 'summarize',
        intent: const RuntimeSkillIntent('writer'),
      );
      expect((skill.command! as RuntimeSkillCommand).skillName, 'writer');
      expect(skill.text, 'summarize');
    });
  });

  group('runtimeComposerSuggestions', () {
    const skills = [
      RuntimeComposerSkill(name: 'deep-dive', description: 'Dives deep'),
      RuntimeComposerSkill(name: 'learn', description: 'Shadowed'),
      RuntimeComposerSkill(name: 'tracker', description: 'Tracks things'),
    ];

    test('a bare slash lists built-ins first, then skills', () {
      final names = runtimeComposerSuggestions(
        '/',
        skills,
      ).map((s) => s.name).toList();
      expect(names, [
        'deep-research',
        'learn',
        'refine',
        'personality',
        'deep-dive',
        'tracker',
      ]);
    });

    test('the prefix narrows the list', () {
      expect(runtimeComposerSuggestions('/de', skills).map((s) => s.name), [
        'deep-research',
        'deep-dive',
      ]);
      expect(
        runtimeComposerSuggestions('/tr', skills).single.skill!.description,
        'Tracks things',
      );
    });

    test('prose and finished commands close the panel', () {
      expect(runtimeComposerSuggestions('hi /de', skills), isEmpty);
      expect(runtimeComposerSuggestions('/learn ', skills), isEmpty);
      expect(runtimeComposerSuggestions('', skills), isEmpty);
    });

    test('a large library is capped', () {
      final many = [
        for (var i = 0; i < 80; i++)
          RuntimeComposerSkill(name: 'skill-$i', description: ''),
      ];
      expect(
        runtimeComposerSuggestions('/s', many),
        hasLength(runtimeComposerSuggestionLimit),
      );
    });
  });

  group('isRuntimeV2MessageRequestMetadata', () {
    test('matches only the real top-level key', () {
      expect(
        isRuntimeV2MessageRequestMetadata(
          '{"agentRuntimeVersion":2,"agentRunSyncId":"r"}',
        ),
        isTrue,
      );
      expect(
        isRuntimeV2MessageRequestMetadata(
          '{"modelKey":"m","agentRuntimeVersion":2}',
        ),
        isTrue,
      );
      expect(isRuntimeV2MessageRequestMetadata(null), isFalse);
      expect(isRuntimeV2MessageRequestMetadata('not json'), isFalse);
      expect(
        isRuntimeV2MessageRequestMetadata('{"agentModeVersion":1}'),
        isFalse,
      );
      // User text inside a string value is escaped and never matches.
      expect(
        isRuntimeV2MessageRequestMetadata(
          r'{"systemPrompt":"say {\"agentRuntimeVersion\":2}"}',
        ),
        isFalse,
      );
    });
  });
}
