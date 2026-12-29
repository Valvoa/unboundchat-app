// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_identity_tab.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_memory_editor.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_skill_detail.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_skills_tab.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_widgets.dart';

SkillPackage _skill(
  String name, {
  SkillProvenance provenance = SkillProvenance.bundled,
  SkillState state = SkillState.active,
  String description = 'Does a thing.',
  String? category,
  Map<String, SkillFile> files = const {},
}) => SkillPackage(
  name: name,
  category: category,
  frontmatter: {'name': name, 'description': description},
  body: 'Steps.\n',
  provenance: provenance,
  state: state,
  files: files,
);

SystemPrompt _prompt(int id, String name, {bool builtIn = false}) =>
    SystemPrompt(
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
      id: id,
      name: name,
      content: 'x',
      isDefault: false,
      isBuiltIn: builtIn,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );

void main() {
  group('entry budget rules', () {
    const entries = ['First fact.', 'Second fact.'];

    test('counts code points of entries joined by the § delimiter', () {
      final used = runtimeHubStoreChars(entries, delimiter: entryDelimiter);
      expect(used, 'First fact.\n§\nSecond fact.'.runes.length);
      expect(
        runtimeHubCharsAfter(entries, '  Third.  '),
        'First fact.\n§\nSecond fact.\n§\nThird.'.runes.length,
      );
      expect(
        runtimeHubCharsAfter(entries, 'First!', original: 'First fact.'),
        'Second fact.\n§\nFirst!'.runes.length,
      );
    });

    test('reports why an entry cannot be saved', () {
      expect(
        runtimeHubEntryProblem(entries, '   ', limit: 100),
        RuntimeHubEntryProblem.empty,
      );
      expect(
        runtimeHubEntryProblem(entries, 'First fact.', limit: 100),
        RuntimeHubEntryProblem.duplicate,
      );
      expect(
        runtimeHubEntryProblem(
          entries,
          'First fact.',
          limit: 100,
          original: 'First fact.',
        ),
        RuntimeHubEntryProblem.duplicate,
      );
      expect(
        runtimeHubEntryProblem(entries, 'x' * 2001, limit: 5000),
        RuntimeHubEntryProblem.entryTooLong,
      );
      expect(
        runtimeHubEntryProblem(entries, 'x' * 40, limit: 50),
        RuntimeHubEntryProblem.overBudget,
      );
      expect(runtimeHubEntryProblem(entries, 'Third.', limit: 100), isNull);
    });

    test('budget level warns at 80 % and is full at 95 %', () {
      expect(runtimeHubBudgetLevel(0, 2200), RuntimeHubBudgetLevel.normal);
      expect(runtimeHubBudgetLevel(1760, 2200), RuntimeHubBudgetLevel.high);
      expect(runtimeHubBudgetLevel(2090, 2200), RuntimeHubBudgetLevel.full);
    });
  });

  group('skills library', () {
    final all = [
      _skill('mine', provenance: SkillProvenance.user),
      _skill('learned', provenance: SkillProvenance.agent),
      _skill('stock'),
      _skill('outside', provenance: SkillProvenance.imported),
      _skill(
        'old',
        provenance: SkillProvenance.agent,
        state: SkillState.archived,
      ),
    ];

    List<String> names(RuntimeHubSkillFilter filter) => [
      for (final skill in all)
        if (runtimeHubSkillMatchesFilter(skill, filter)) skill.name,
    ];

    test('archived skills only appear under Archived', () {
      expect(names(RuntimeHubSkillFilter.all), [
        'mine',
        'learned',
        'stock',
        'outside',
      ]);
      expect(names(RuntimeHubSkillFilter.archived), ['old']);
      expect(names(RuntimeHubSkillFilter.learned), ['learned']);
      expect(names(RuntimeHubSkillFilter.yours), ['mine']);
      expect(names(RuntimeHubSkillFilter.bundled), ['stock']);
      expect(names(RuntimeHubSkillFilter.imported), ['outside']);
    });

    test('search matches name, description and category', () {
      final skill = _skill(
        'deep-research',
        description: 'Writes a cited report.',
        category: 'research',
      );
      expect(runtimeHubSkillMatchesQuery(skill, 'DEEP'), isTrue);
      expect(runtimeHubSkillMatchesQuery(skill, 'cited'), isTrue);
      expect(runtimeHubSkillMatchesQuery(skill, 'researc'), isTrue);
      expect(runtimeHubSkillMatchesQuery(skill, 'invoice'), isFalse);
      expect(runtimeHubSkillMatchesQuery(skill, '  '), isTrue);
    });

    test('a version diff lists SKILL.md and every changed file', () {
      final before = _skill(
        'demo',
        files: const {
          'references/a.md': SkillFile(
            content: 'A',
            kind: SkillFileKind.references,
          ),
          'scripts/gone.js': SkillFile(
            content: 'x',
            kind: SkillFileKind.scripts,
          ),
        },
      );
      final after = _skill(
        'demo',
        description: 'Does it better.',
        files: const {
          'references/a.md': SkillFile(
            content: 'A',
            kind: SkillFileKind.references,
          ),
          'templates/new.md': SkillFile(
            content: 'N',
            kind: SkillFileKind.templates,
          ),
        },
      );

      final changes = runtimeHubSkillChanges(before, after);

      expect(changes.map((change) => change.title), [
        'SKILL.md',
        'scripts/gone.js',
        'templates/new.md',
      ]);
      expect(changes[1].after, isNull);
      expect(changes[2].before, isNull);
      expect(runtimeHubSkillChanges(after, after), isEmpty);
      expect(runtimeHubSkillChanges(null, after).first.before, isNull);
    });

    test('disposing the provider cancels its active import', () async {
      final container = ProviderContainer();
      final transfer = container.read(runtimeHubSkillTransferProvider);
      final pending = transfer.parseBytes(
        Uint8List.fromList(
          utf8.encode('---\nname: demo\ndescription: Demo\n---\nSteps.'),
        ),
      );
      container.dispose();
      await expectLater(pending, throwsA(isA<SkillImportCancelledException>()));
      await expectLater(
        transfer.parseBytes(Uint8List(0)),
        throwsA(isA<SkillImportCancelledException>()),
      );
    });

    test('disposing the provider cancels its active folder import', () async {
      final root = await Directory.systemTemp.createTemp(
        'skill-transfer-dispose-',
      );
      addTearDown(() => root.delete(recursive: true));
      await File(
        '${root.path}/SKILL.md',
      ).writeAsString('---\nname: demo\ndescription: Demo\n---\nSteps.');
      final container = ProviderContainer();
      final transfer = container.read(runtimeHubSkillTransferProvider);
      final pending = transfer.parseFolder(root.path);
      container.dispose();
      await expectLater(pending, throwsA(isA<SkillImportCancelledException>()));
      await expectLater(
        transfer.parseFolder(root.path),
        throwsA(isA<SkillImportCancelledException>()),
      );
    });

    test('import reads a bare SKILL.md and a ZIP package', () async {
      final transfer = RuntimeHubSkillTransfer();
      const source =
          '---\nname: demo\ndescription: A demo skill.\n---\n\nDo it.\n';
      final plain = await transfer.parseBytes(
        Uint8List.fromList(utf8.encode(source)),
      );
      expect(plain.name, 'demo');

      final zip = Archive()
        ..addFile(ArchiveFile.string('demo/SKILL.md', source))
        ..addFile(ArchiveFile.string('demo/references/notes.md', 'Notes'));
      final packaged = await transfer.parseBytes(
        Uint8List.fromList(ZipEncoder().encode(zip)),
      );
      expect(packaged.files.keys, ['references/notes.md']);

      final exported = await transfer.parseBytes(transfer.exportZip(packaged));
      expect(exported.toSkillMd(), packaged.toSkillMd());
      await expectLater(
        transfer.parseBytes(Uint8List.fromList(utf8.encode('hello'))),
        throwsFormatException,
      );
    });
  });

  group('identity', () {
    test('the SOUL summary skips headings and Markdown marks', () {
      expect(
        runtimeHubSoulSummary(
          '# Who you are\n\nYou are **direct**.\n- Warm, not chatty.\n',
        ),
        'You are direct. Warm, not chatty.',
      );
      expect(runtimeHubSoulSummary('# Only a heading'), 'Only a heading');
    });

    test('own personalities come first and the order never moves', () {
      final sorted = runtimeHubSortPersonalities([
        _prompt(1, 'Tutor', builtIn: true),
        _prompt(2, 'zebra'),
        _prompt(3, 'Coach', builtIn: true),
        _prompt(4, 'Analyst voice'),
      ]);
      expect(sorted.map((prompt) => prompt.name), [
        'Analyst voice',
        'zebra',
        'Coach',
        'Tutor',
      ]);
    });
  });
}
