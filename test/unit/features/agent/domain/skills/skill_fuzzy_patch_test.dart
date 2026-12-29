// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_fuzzy_patch.dart';

void main() {
  test('overlaps remain ambiguous without replace_all', () {
    final result = fuzzySkillPatch(' a\n a\n a', 'a\na', 'X');
    expect(result.error, contains('Found 2 matches'));
    expect(result.content, ' a\n a\n a');
  });

  test('disjoint fuzzy spans preserve untouched ranges when shrinking', () {
    final result = fuzzySkillPatch(
      'prefix\n a\n b\nmiddle\n a\n b\nsuffix',
      'a\nb',
      'X',
      replaceAll: true,
    );
    expect(result.error, isNull);
    expect(result.matchCount, 2);
    expect(result.strategy, 'line_trimmed');
    expect(result.content, 'prefix\nX\nmiddle\nX\nsuffix');
  });

  test('growth preserves gaps and admits the exact projected limit', () {
    for (final limit in [14, 15]) {
      final result = fuzzySkillPatch(
        'a x b x c',
        'x',
        'long',
        replaceAll: true,
        maxContentLength: limit,
      );
      if (limit == 14) {
        expect(result.error, contains('size limit'));
        expect(result.content, 'a x b x c');
      } else {
        expect(result.error, isNull);
        expect(result.content, 'a long b long c');
      }
    }
  });

  test('projection uses actual fuzzy spans including normalized Unicode', () {
    final result = fuzzySkillPatch(
      'a\u2014b',
      '--',
      'LONG',
      maxContentLength: 5,
    );
    expect(result.error, contains('size limit'));
    expect(result.content, 'a\u2014b');
    final allowed = fuzzySkillPatch(
      'a\u2014b',
      '--',
      'LONG',
      maxContentLength: 6,
    );
    expect(allowed.error, isNull);
    expect(allowed.content, 'aLONGb');
  });
}
