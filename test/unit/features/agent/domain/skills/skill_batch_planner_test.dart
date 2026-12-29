// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_operation.dart';

class _Store implements SkillStoreView {
  _Store(this.skills);
  final Map<String, SkillPackage> skills;

  @override
  SkillPackage? getPackage(String name) => skills[name];

  @override
  Iterable<String> listNames() => skills.keys;
}

void main() {
  const content =
      '---\nname: demo\ndescription: Use when testing.\n---\nBody\n';

  test('write_file cannot bypass main document admission', () {
    final skill = SkillPackage.fromSkillMd(content);
    final store = _Store({'demo': skill});
    final ledger = SkillReadLedger();
    const write = SkillWriteFile(
      name: 'demo',
      filePath: 'SKILL.md',
      fileContent: content,
    );
    final result = SkillBatchPlanner().apply(
      [
        const SkillWriteFile(
          name: 'demo',
          filePath: 'references/new.md',
          fileContent: 'staged',
        ),
        write,
      ],
      store: store,
      ledger: ledger,
      actor: SkillActor.user,
    );
    expect(result.success, isFalse);
    expect(result.failedIndex, 1);
    expect(result.mutations, isEmpty);
    expect(store.getPackage('demo'), same(skill));
    // Supporting-file operations remain invalid even after a main-doc read.
    ledger.record('demo', 'SKILL.md', content);
    for (final op in [
      write,
      const SkillRemoveFile(name: 'demo', filePath: 'SKILL.md'),
    ]) {
      expect(
        SkillBatchPlanner()
            .apply([op], store: store, ledger: ledger, actor: SkillActor.user)
            .success,
        isFalse,
      );
    }
  });

  test('supporting patches enforce projected size and roll back', () {
    final original = 'x' * 2000;
    final skill = SkillPackage.fromSkillMd(content).copyWith(
      files: {
        'references/a.md': SkillFile(
          content: original,
          kind: SkillFileKind.references,
        ),
      },
    );
    final store = _Store({'demo': skill});
    final ledger = SkillReadLedger()
      ..record('demo', 'references/a.md', original);
    final result = SkillBatchPlanner().apply(
      [
        const SkillWriteFile(
          name: 'demo',
          filePath: 'references/new.md',
          fileContent: 'staged',
        ),
        SkillPatchReplace(
          name: 'demo',
          filePath: 'references/a.md',
          oldString: 'x',
          newString: 'y' * 100,
          replaceAll: true,
        ),
      ],
      store: store,
      ledger: ledger,
      actor: SkillActor.user,
    );
    expect(result.error, contains('size limit'));
    expect(result.failedIndex, 1);
    expect(result.mutations, isEmpty);
    expect(store.getPackage('demo'), same(skill));
    for (final (width, allowed) in [(50, true), (51, false)]) {
      final bounded = SkillBatchPlanner().apply(
        [
          SkillPatchReplace(
            name: 'demo',
            filePath: 'references/a.md',
            oldString: 'x',
            newString: 'y' * width,
            replaceAll: true,
          ),
        ],
        store: store,
        ledger: ledger,
        actor: SkillActor.user,
      );
      expect(bounded.success, allowed);
      if (allowed) {
        expect(
          bounded.mutations.single.package!.files['references/a.md']!.content,
          'y' * 100000,
        );
      }
    }
  });

  test('overlapping fuzzy replacements reject atomically without throwing', () {
    const original = ' a\n a\n a';
    final skill = SkillPackage.fromSkillMd(content).copyWith(
      files: {
        'references/a.md': const SkillFile(
          content: original,
          kind: SkillFileKind.references,
        ),
      },
    );
    final store = _Store({'demo': skill});
    final result = SkillBatchPlanner().apply(
      [
        const SkillWriteFile(
          name: 'demo',
          filePath: 'references/new.md',
          fileContent: 'staged',
        ),
        const SkillPatchReplace(
          name: 'demo',
          filePath: 'references/a.md',
          oldString: 'a\na',
          newString: 'X',
          replaceAll: true,
        ),
      ],
      store: store,
      ledger: SkillReadLedger()..record('demo', 'references/a.md', original),
      actor: SkillActor.user,
    );
    expect(result.error, contains('overlap'));
    expect(result.failedIndex, 1);
    expect(result.mutations, isEmpty);
    expect(store.getPackage('demo'), same(skill));
  });

  test('failed second operation rolls the whole batch back', () {
    final store = _Store({});
    final result = SkillBatchPlanner().apply(
      [
        const SkillCreate(name: 'demo', content: content),
        const SkillPatchReplace(
          name: 'demo',
          oldString: 'missing',
          newString: 'new',
        ),
      ],
      store: store,
      ledger: SkillReadLedger(),
      actor: SkillActor.user,
    );
    expect(result.error, contains('operations[1]'));
    expect(result.mutations, isEmpty);
    expect(store.skills, isEmpty);
  });

  test('a read must match the current content', () {
    final skill = SkillPackage.fromSkillMd(content);
    final store = _Store({'demo': skill});
    final ledger = SkillReadLedger();
    const patch = SkillPatchReplace(
      name: 'demo',
      oldString: 'Body',
      newString: 'Changed',
    );
    final planner = SkillBatchPlanner();
    expect(
      planner
          .apply([patch], store: store, ledger: ledger, actor: SkillActor.user)
          .error,
      contains('skill_view'),
    );
    ledger.record('demo', 'SKILL.md', content);
    expect(
      planner
          .apply([patch], store: store, ledger: ledger, actor: SkillActor.user)
          .error,
      isNull,
    );
    store.skills['demo'] = skill.withSkillMd(
      content.replaceAll('Body', 'Other'),
    );
    expect(
      planner
          .apply([patch], store: store, ledger: ledger, actor: SkillActor.user)
          .error,
      contains('skill_view'),
    );
  });

  test('support file overwrite and remove need exact reads', () {
    final skill = SkillPackage.fromSkillMd(content).copyWith(
      files: {
        'references/a.md': const SkillFile(
          content: 'old',
          kind: SkillFileKind.references,
        ),
      },
    );
    final store = _Store({'demo': skill});
    final ledger = SkillReadLedger();
    final planner = SkillBatchPlanner();
    const write = SkillWriteFile(
      name: 'demo',
      filePath: 'references/a.md',
      fileContent: 'new',
    );
    expect(
      planner
          .apply([write], store: store, ledger: ledger, actor: SkillActor.user)
          .error,
      contains('skill_view'),
    );
    ledger.record('demo', 'references/a.md', 'old');
    expect(
      planner
          .apply([write], store: store, ledger: ledger, actor: SkillActor.user)
          .success,
      isTrue,
    );
    expect(
      planner
          .apply(
            [const SkillRemoveFile(name: 'demo', filePath: 'references/a.md')],
            store: store,
            ledger: ledger,
            actor: SkillActor.user,
          )
          .success,
      isTrue,
    );
    store.skills['demo'] = skill.copyWith(
      files: {
        'references/a.md': const SkillFile(
          content: 'changed',
          kind: SkillFileKind.references,
        ),
      },
    );
    expect(
      planner
          .apply([write], store: store, ledger: ledger, actor: SkillActor.user)
          .error,
      contains('skill_view'),
    );
  });

  test('protected skills refuse autonomous writes', () {
    final ledger = SkillReadLedger()..record('demo', 'SKILL.md', content);
    for (final provenance in [
      SkillProvenance.bundled,
      SkillProvenance.imported,
      SkillProvenance.user,
    ]) {
      final skill = SkillPackage.fromSkillMd(content, provenance: provenance);
      final result = SkillBatchPlanner().apply(
        [
          const SkillPatchReplace(
            name: 'demo',
            oldString: 'Body',
            newString: 'Changed',
          ),
        ],
        store: _Store({'demo': skill}),
        ledger: ledger,
        actor: SkillActor.backgroundReview,
      );
      expect(result.error, contains('Refusing background curator'));
    }
    final pinned = SkillPackage.fromSkillMd(
      content,
      provenance: SkillProvenance.agent,
    ).copyWith();
    final pinnedSkill = SkillPackage(
      name: pinned.name,
      frontmatter: pinned.frontmatter,
      body: pinned.body,
      skillMdSource: content,
      provenance: SkillProvenance.agent,
      pinned: true,
    );
    expect(
      SkillBatchPlanner()
          .apply(
            [
              const SkillPatchReplace(
                name: 'demo',
                oldString: 'Body',
                newString: 'Changed',
              ),
            ],
            store: _Store({'demo': pinnedSkill}),
            ledger: ledger,
            actor: SkillActor.curator,
          )
          .error,
      contains('pinned'),
    );
  });

  test('foreground edit of user skill needs user request', () {
    final skill = SkillPackage.fromSkillMd(content);
    final ledger = SkillReadLedger()..record('demo', 'SKILL.md', content);
    const patch = SkillPatchReplace(
      name: 'demo',
      oldString: 'Body',
      newString: 'Changed',
    );
    final planner = SkillBatchPlanner();
    expect(
      planner
          .apply(
            [patch],
            store: _Store({'demo': skill}),
            ledger: ledger,
            actor: SkillActor.foregroundAgent,
          )
          .error,
      contains('ask the user'),
    );
    expect(
      planner
          .apply(
            [patch],
            store: _Store({'demo': skill}),
            ledger: ledger,
            actor: SkillActor.foregroundAgent,
            userRequested: true,
          )
          .success,
      isTrue,
    );
  });

  test('paths, delete-only, create ordering, and fuzzy ambiguity', () {
    final skill = SkillPackage.fromSkillMd(
      content.replaceAll('Body', 'one one'),
    );
    final store = _Store({'demo': skill});
    final ledger = SkillReadLedger()
      ..record('demo', 'SKILL.md', skill.toSkillMd());
    final planner = SkillBatchPlanner();
    expect(
      planner
          .apply(
            [
              const SkillPatchReplace(
                name: 'demo',
                oldString: 'one',
                newString: 'two',
              ),
            ],
            store: store,
            ledger: ledger,
            actor: SkillActor.user,
          )
          .error,
      contains('Found 2 matches'),
    );
    final all = planner.apply(
      [
        const SkillPatchReplace(
          name: 'demo',
          oldString: 'one',
          newString: 'two',
          replaceAll: true,
        ),
      ],
      store: store,
      ledger: ledger,
      actor: SkillActor.user,
    );
    expect(all.mutations.single.package!.toSkillMd(), contains('two two'));
    for (final path in [
      '../bad',
      '/absolute',
      'references/../bad',
      'C:\\bad',
      'other/a.md',
      'references',
    ]) {
      expect(
        planner
            .apply(
              [SkillWriteFile(name: 'demo', filePath: path, fileContent: 'x')],
              store: store,
              ledger: ledger,
              actor: SkillActor.user,
            )
            .success,
        isFalse,
        reason: path,
      );
    }
    expect(
      planner
          .apply(
            [const SkillDelete(name: 'demo'), const SkillDelete(name: 'demo')],
            store: store,
            ledger: ledger,
            actor: SkillActor.user,
          )
          .error,
      contains('sole'),
    );
    expect(
      planner
          .apply(
            [
              const SkillPatchReplace(
                name: 'demo',
                oldString: 'one one',
                newString: 'two',
              ),
              const SkillCreate(name: 'demo', content: content),
            ],
            store: store,
            ledger: ledger,
            actor: SkillActor.user,
          )
          .error,
      contains('must precede'),
    );
  });

  test('whitespace drift can patch a unique target', () {
    final skill = SkillPackage.fromSkillMd(
      content.replaceAll('Body', 'alpha   beta'),
    );
    final ledger = SkillReadLedger()
      ..record('demo', 'SKILL.md', skill.toSkillMd());
    final result = SkillBatchPlanner().apply(
      [
        const SkillPatchReplace(
          name: 'demo',
          oldString: 'alpha beta',
          newString: 'gamma',
        ),
      ],
      store: _Store({'demo': skill}),
      ledger: ledger,
      actor: SkillActor.user,
    );
    expect(result.success, isTrue);
    expect(result.mutations.single.package!.toSkillMd(), contains('gamma'));
  });
}
