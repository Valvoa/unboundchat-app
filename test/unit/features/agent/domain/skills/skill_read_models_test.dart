// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';

void main() {
  const md = '''---
name: demo
description: Use when testing a skill with a clear trigger and a long summary for the index.
metadata:
  hermes:
    tags: [test]
    requires_tools: [terminal]
---
Body
''';
  test(
    'view gives content, grouped links, a repeat stub, and a fresh read',
    () {
      final original = SkillPackage.fromSkillMd(md);
      final skill = original.copyWith(
        files: {
          'references/a.md': const SkillFile(
            content: 'reference',
            kind: SkillFileKind.references,
          ),
          'scripts/a.js': const SkillFile(
            content: 'script',
            kind: SkillFileKind.scripts,
          ),
        },
      );
      final ledger = SkillReadLedger();
      final session = SkillReadSession(ledger);
      final first = session.view(skill);
      expect(first['content'], md);
      expect((first['linked_files'] as Map)['references'], ['references/a.md']);
      expect(session.view(skill)['status'], 'unchanged');
      expect(
        session.view(skill, filePath: 'scripts/a.js')['content'],
        'script',
      );
      expect(ledger.hasCurrentRead('demo', 'scripts/a.js', 'script'), isTrue);
      session.resetDedup();
      expect(session.view(skill)['content'], md);
    },
  );

  test(
    'repeated script reads return executable bytes in every fresh code cell',
    () {
      final skill = SkillPackage.fromSkillMd(md).copyWith(
        files: {
          'scripts/a.js': const SkillFile(
            content: 'var Sources = {};',
            kind: SkillFileKind.scripts,
          ),
        },
      );
      final session = SkillReadSession(SkillReadLedger());
      expect(
        session.view(skill, filePath: 'scripts/a.js')['content'],
        'var Sources = {};',
      );
      expect(
        session.view(skill, filePath: 'scripts/a.js')['content'],
        'var Sources = {};',
      );
      // Procedure reads still retain the conversational repeat guard.
      session.view(skill);
      expect(session.view(skill)['dedup'], isTrue);
    },
  );

  test('a blank file_path is omitted and SKILL.md reads the main file', () {
    final skill = SkillPackage.fromSkillMd(md);
    for (final blank in ['', '   ']) {
      final session = SkillReadSession(SkillReadLedger());
      final result = session.view(skill, filePath: blank);
      expect(result['success'], isTrue, reason: 'file_path "$blank"');
      expect(result['content'], md);
      expect(result.containsKey('linked_files'), isTrue);
    }
    final ledger = SkillReadLedger();
    final session = SkillReadSession(ledger);
    expect(session.view(skill)['content'], md);
    // Hermes keys the repeat cache by the raw file_path, so an explicit
    // SKILL.md after a bare view is served in full, then deduplicated.
    final explicit = session.view(skill, filePath: 'SKILL.md');
    expect(explicit, {
      'success': true,
      'name': 'demo',
      'file': 'SKILL.md',
      'content': md,
    });
    expect(ledger.hasCurrentRead('demo', 'SKILL.md', md), isTrue);
    final repeat = session.view(skill, filePath: 'SKILL.md');
    expect(repeat['status'], 'unchanged');
    expect(repeat['file'], 'SKILL.md');
  });

  test('a missing file lists what exists and says when nothing does', () {
    final bare = SkillPackage.fromSkillMd(md);
    final session = SkillReadSession(SkillReadLedger());
    final none = session.view(bare, filePath: 'references/api.md');
    expect(none['success'], isFalse);
    expect(
      none['error'],
      "File 'references/api.md' not found in skill 'demo'.",
    );
    expect(none['available_files'], isEmpty);
    expect(none['hint'], contains("Skill 'demo' has no linked files"));
    expect(none['hint'], contains('without file_path'));

    final linked = bare.copyWith(
      files: {
        'references/a.md': const SkillFile(
          content: 'reference',
          kind: SkillFileKind.references,
        ),
      },
    );
    final some = session.view(linked, filePath: 'README.md');
    expect(some['success'], isFalse);
    expect(some['available_files'], {
      'references': ['references/a.md'],
    });
    expect(some['hint'], 'Use one of the available file paths listed above');
  });

  test(
    'exact whitespace paths stay distinct and clean paths accept padding',
    () {
      final skill = SkillPackage.fromSkillMd(md).copyWith(
        files: const {
          'references/guide.md': SkillFile(
            content: 'clean',
            kind: SkillFileKind.references,
          ),
          'references/guide.md ': SkillFile(
            content: 'trailing',
            kind: SkillFileKind.references,
          ),
        },
      );
      final ledger = SkillReadLedger();
      final session = SkillReadSession(ledger);
      for (final path in skill.files.keys) {
        final result = session.view(skill, filePath: path);
        expect(result['success'], isTrue);
        expect(result['file'], path);
        expect(result['content'], skill.files[path]!.content);
        expect(
          ledger.hasCurrentRead('demo', path, skill.files[path]!.content),
          isTrue,
        );
      }
      final padded = session.view(
        skill,
        filePath: '  references/guide.md  ',
        deduplicate: false,
      );
      expect(padded['file'], 'references/guide.md');
      expect(padded['content'], 'clean');
    },
  );

  test('paths outside the skill are refused', () {
    final skill = SkillPackage.fromSkillMd(md);
    final session = SkillReadSession(SkillReadLedger());
    expect(
      session.view(skill, filePath: 'references/../../secret')['error'],
      "Path traversal ('..') is not allowed.",
    );
    for (final path in ['/etc/passwd', r'C:\x', r'\\host\share']) {
      final result = session.view(skill, filePath: path);
      expect(result['success'], isFalse, reason: path);
      expect(result['error'], contains('outside the skill directory'));
    }
  });

  test('list filters category and index hides unavailable tools', () {
    final skill = SkillPackage.fromSkillMd(md, category: 'coding');
    expect(buildSkillsList([skill], category: 'other'), isEmpty);
    expect(buildSkillsList([skill], category: 'coding').single['name'], 'demo');
    expect(buildSkillIndex([skill], availableTools: {})['coding'], isNull);
    final entry = buildSkillIndex(
      [skill],
      availableTools: {'terminal'},
    )['coding']!.single;
    expect(entry.description57.length, 60);
    expect(entry.description57, endsWith('...'));
    expect(
      buildSkillsList([skill.copyWith(state: SkillState.stale)]),
      hasLength(1),
    );
    expect(
      buildSkillIndex(
        [skill.copyWith(state: SkillState.archived)],
        availableTools: {'terminal'},
      ),
      isEmpty,
    );
  });
}
