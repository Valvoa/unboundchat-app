// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_md_codec.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';

void main() {
  const codec = SkillMdCodec();

  test('hash-prefixed block content survives comments and round trips', () {
    const source = '''---
# Real comment
name: demo
description: Test
metadata:
  # Nested comment
  notes: |-
    # keep this
    text

      # indented content
  # Comment after the block
  enabled: true
indented_notes: |-
    # block content
    text
  # A genuine comment with less indentation than the block
# Trailing comment
---
Body
''';
    final parsed = codec.parse(source);
    expect(parsed.frontmatter['metadata'], {
      'notes': '# keep this\ntext\n\n  # indented content',
      'enabled': true,
    });
    expect(parsed.frontmatter['indented_notes'], '# block content\ntext');
    expect(
      codec.parse(codec.serialize(parsed)).frontmatter,
      parsed.frontmatter,
    );
  });

  test('blank lines before nested maps and lists retain their values', () {
    const source = '''---
name: demo
description: Test
metadata:

  # A mapping comment
  hermes:

    tags:

      - a
    rows:
      - 

        value: first
      - value: second

        enabled: true
notes: |-

  first

  second
---
Body
''';
    final skill = SkillPackage.fromSkillMd(source);
    expect(skill.tags, ['a']);
    expect((skill.frontmatter['metadata'] as Map)['hermes'], {
      'tags': ['a'],
      'rows': [
        {'value': 'first'},
        {'value': 'second', 'enabled': true},
      ],
    });
    expect(skill.frontmatter['notes'], '\nfirst\n\nsecond');
    expect(
      codec
          .parse(
            codec.serialize(SkillMdDocument(skill.frontmatter, skill.body)),
          )
          .frontmatter,
      skill.frontmatter,
    );
  });

  test('blank lines do not admit malformed indentation or duplicate keys', () {
    for (final yaml in [
      'name: demo\n\n name: other',
      'name: demo\n\nname: other',
      'metadata:\n\n  hermes: yes\n stray: no',
      'notes: |-\n    first\n  invalid dedent',
    ]) {
      expect(() => codec.parse('---\n$yaml\n---\nBody'), throwsFormatException);
    }
  });

  test(
    'all bundled Hermes SKILL.md fixtures survive a semantic round trip',
    () {
      final files = Directory('test/fixtures/skills')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('/SKILL.md'))
          .toList();
      expect(files.length, greaterThanOrEqualTo(58));
      for (final file in files) {
        final source = file.readAsStringSync();
        late SkillMdDocument first;
        late SkillMdDocument second;
        try {
          first = codec.parse(source);
          second = codec.parse(codec.serialize(first));
        } on FormatException catch (error) {
          fail('${file.path}: ${error.message}');
        }
        expect(second.frontmatter, first.frontmatter, reason: file.path);
        expect(second.body, first.body, reason: file.path);
        final skill = SkillPackage.fromSkillMd(source);
        expect(skill.name, isNotEmpty, reason: file.path);
        expect(skill.description, isNotEmpty, reason: file.path);
        expect(skill.tags, isNotEmpty, reason: file.path);
      }
    },
  );

  test('nested maps, block lists, quotes and multiline values survive', () {
    const source = '''---
name: demo
description: "Use when a: b, or [c] appears."
metadata:
  hermes:
    tags:
      - alpha
      - 'beta: gamma'
    requires_tools: [terminal, web_search]
  unknown:
    enabled: true
    rank: 3
notes: |-
  first line

  second line
---
Body
''';
    final first = codec.parse(source);
    final second = codec.parse(codec.serialize(first));
    expect(second.frontmatter, first.frontmatter);
    expect(second.body, first.body);
    expect((first.frontmatter['metadata'] as Map)['unknown'], {
      'enabled': true,
      'rank': 3,
    });
    expect(first.frontmatter['notes'], 'first line\n\nsecond line');
  });

  test('invalid names and missing descriptions fail', () {
    expect(
      () => SkillPackage.fromSkillMd(
        '---\nname: Upper\ndescription: okay\n---\n',
      ),
      throwsFormatException,
    );
    expect(
      () => SkillPackage.fromSkillMd('---\nname: valid\n---\n'),
      throwsFormatException,
    );
  });
}
