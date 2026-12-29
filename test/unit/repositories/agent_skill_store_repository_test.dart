// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart'
    show Value, QueryInterceptor, QueryExecutor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../helpers/test_database.dart';

void main() {
  test('a skill edit is versioned and can be rolled back', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    final original = SkillPackage.fromSkillMd(
      '---\nname: example\ndescription: First\n---\nFirst body',
    );
    await repository.importPackage(original, provenance: SkillProvenance.user);
    final changed = original.withSkillMd(
      '---\nname: example\ndescription: Second\n---\nSecond body',
    );
    await repository.commit(
      [SkillMutation('example', changed)],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
    expect(repository.getPackage('example')?.body, 'Second body');
    await repository.rollback('example', 1, actor: SkillActor.user);
    expect(repository.getPackage('example')?.body, 'First body');
    expect((await repository.versions('example')).length, 3);
  });

  test('a bundled update never overwrites an edited copy', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    SkillPackage stock(String body) => SkillPackage.fromSkillMd(
      '---\nname: example\ndescription: Stock\n---\n$body',
      provenance: SkillProvenance.bundled,
    );
    await repository.syncBundled({'example': stock('One')});
    final edited = stock('My edit');
    await repository.commit(
      [SkillMutation('example', edited)],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
    await repository.syncBundled({'example': stock('Two')});
    expect(repository.getPackage('example')?.body, 'My edit');
    final row = await (db.select(db.agentSkills)).getSingle();
    expect(row.bundledUpdateAvailable, isTrue);
  });

  test(
    'bundled skills insert, update when clean, and archive when removed',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      SkillPackage stock(String body) => SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Stock\n---\n$body',
        provenance: SkillProvenance.bundled,
      );
      await repository.syncBundled({'example': stock('One')});
      expect(repository.getPackage('example')?.body, 'One');
      await repository.syncBundled({'example': stock('Two')});
      expect(repository.getPackage('example')?.body, 'Two');
      expect((await repository.versions('example')).length, 2);
      await repository.syncBundled({});
      expect(repository.getPackage('example')?.state, SkillState.archived);
    },
  );

  test(
    'bundled updates preserve a user archive until explicit restore',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      SkillPackage stock(String body) => SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Stock\n---\n$body',
        provenance: SkillProvenance.bundled,
      );
      await repository.syncBundled({'example': stock('One')});
      await repository.setPinned('example', true);
      await repository.setState('example', SkillState.archived);
      final original = await db.select(db.agentSkills).getSingle();

      await repository.syncBundled({'example': stock('Two')});

      final updated = await db.select(db.agentSkills).getSingle();
      expect(repository.getPackage('example')?.body, 'Two');
      expect(updated.state, SkillState.archived.name);
      expect(updated.pinned, isTrue);
      expect(updated.syncId, original.syncId);
      expect(updated.bundledKey, original.bundledKey);
      expect(updated.bundledContentHash, updated.contentHash);
      expect(await repository.all(), isEmpty);
      await repository.setState('example', SkillState.active);
      expect((await repository.all()).single.body, 'Two');
    },
  );

  test('import rejects a name installed after its absent-name read', () async {
    final held = _HeldAbsentSkillRead();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(held),
    );
    addTearDown(db.close);
    final importing = DriftSkillRepository(db);
    final competitor = DriftSkillRepository(db);
    SkillPackage package(String body) =>
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\n$body',
        ).copyWith(
          files: {
            'references/guide.md': SkillFile(
              content: body,
              kind: SkillFileKind.references,
            ),
          },
        );
    // Hold the actual absent result, letting another runtime commit before
    // import enters its metadata transaction.
    held.armed = true;
    final pending = importing.importPackage(
      package('Import'),
      provenance: SkillProvenance.user,
    );
    final rejected = expectLater(pending, throwsA(isA<FormatException>()));
    await held.entered.future;
    await competitor.importPackage(
      package('Installed elsewhere'),
      provenance: SkillProvenance.agent,
    );
    held.release.complete();
    await rejected;
    await competitor.refresh();
    final installed = competitor.getPackage('example')!;
    expect(installed.body, 'Installed elsewhere');
    expect(
      installed.files['references/guide.md']?.content,
      'Installed elsewhere',
    );
    expect(installed.provenance, SkillProvenance.agent);
    expect(await competitor.versions('example'), hasLength(1));
  });

  test('project skill shadows a global skill with the same name', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db, projectFiles: _ProjectFiles());
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Global\n---\nGlobal body',
      ),
      provenance: SkillProvenance.user,
    );
    await repository.refresh(projectId: 7);
    expect(repository.getPackage('example')?.body, 'Project body');
    expect(repository.getPackage('example')?.category, 'project');
    await repository.refresh();
    expect(repository.getPackage('example')?.body, 'Global body');
  });

  test('global listing excludes the last refreshed project skill', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db, projectFiles: _ProjectFiles());
    await repository.refresh(projectId: 7);
    expect(repository.getPackage('example')?.category, 'project');
    expect(await repository.all(), isEmpty);
    expect(repository.getPackage('example')?.category, 'project');
  });

  test('pinning and archiving stamp the edit time sync settles conflicts '
      'by', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Test\n---\nBody',
      ),
      provenance: SkillProvenance.user,
    );
    final before = DateTime.utc(2020);
    Future<AgentSkill> afterBackdated(Future<void> Function() edit) async {
      await db
          .update(db.agentSkills)
          .write(
            AgentSkillsCompanion(
              updatedAt: Value(before),
              pendingSync: const Value(false),
            ),
          );
      await edit();
      return db.select(db.agentSkills).getSingle();
    }

    for (final row in [
      await afterBackdated(() => repository.setPinned('example', true)),
      await afterBackdated(
        () => repository.setState('example', SkillState.archived),
      ),
    ]) {
      expect(row.pendingSync, isTrue);
      expect(row.updatedAt.isAfter(before), isTrue);
    }
  });

  test('archived skills remain in the inclusive watch', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: example\ndescription: Test\n---\nBody',
      ),
      provenance: SkillProvenance.user,
    );
    await repository.setState('example', SkillState.archived);
    expect(
      await repository.watchAll(includeArchived: true).first,
      hasLength(1),
    );
    expect(await repository.watchAll().first, isEmpty);
  });

  test(
    'failed second write rolls back the first write and its version',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      SkillPackage package(String name) => SkillPackage.fromSkillMd(
        '---\nname: $name\ndescription: Test\n---\nBody',
      );
      await repository.importPackage(
        package('first'),
        provenance: SkillProvenance.user,
      );
      await repository.importPackage(
        package('second'),
        provenance: SkillProvenance.user,
      );
      await repository.refresh();
      final changed = package(
        'first',
      ).withSkillMd('---\nname: first\ndescription: Test\n---\nChanged');
      await expectLater(
        repository.commit(
          [
            SkillMutation('first', changed),
            SkillMutation('second', package('first')),
          ],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsA(isA<Exception>()),
      );
      await repository.refresh();
      expect(repository.getPackage('first')?.body, 'Body');
      expect((await repository.versions('first')).length, 1);
    },
  );

  test('a support file edit keeps its row and rollback restores it', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    final source =
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\nBody',
        ).copyWith(
          files: const {
            'references/guide.md': SkillFile(
              content: 'Old',
              kind: SkillFileKind.references,
            ),
          },
        );
    await repository.importPackage(source, provenance: SkillProvenance.user);
    final firstRow = await db.select(db.agentSkillFiles).getSingle();
    await repository.commit(
      [
        SkillMutation(
          'example',
          source.copyWith(
            files: const {
              'references/guide.md': SkillFile(
                content: 'New',
                kind: SkillFileKind.references,
              ),
            },
          ),
        ),
      ],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
    final editedRow = await db.select(db.agentSkillFiles).getSingle();
    expect(editedRow.id, firstRow.id);
    expect(editedRow.content, 'New');
    // Never pushed, so the edit joins the queued revision instead of adding
    // one; a push checks the server against exactly one revision below it.
    expect(editedRow.pendingSync, isTrue);
    expect(editedRow.localRevision, firstRow.localRevision);
    await repository.rollback('example', 1, actor: SkillActor.user);
    expect(
      repository.getPackage('example')?.files['references/guide.md']?.content,
      'Old',
    );
  });

  test('index lists skills only when required tools are present', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      SkillPackage(
        name: 'research',
        category: 'research',
        frontmatter: const {
          'name': 'research',
          'description': 'Find facts',
          'metadata': {
            'hermes': {
              'requires_tools': ['web_extract'],
            },
          },
        },
        body: 'Use the web.',
      ),
      provenance: SkillProvenance.user,
    );
    expect(await repository.index(availableTools: const {}), isEmpty);
    final index = await repository.index(availableTools: const {'web_extract'});
    expect(index['research']?.single.name, 'research');
  });
}

class _ProjectFiles extends Fake implements WorkspaceFileStore {
  final bytes = Uint8List.fromList(
    utf8.encode('---\nname: example\ndescription: Project\n---\nProject body'),
  );

  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) async => [
    WorkspaceEntry(
      fileUuid: 'project-skill',
      path: WorkspacePath.parse('/project/.skills/example/SKILL.md'),
      kind: WorkspaceEntryKind.file,
      sizeBytes: bytes.length,
      contentHash: sha256.convert(bytes).toString(),
      revision: 1,
      updatedAt: DateTime.utc(2026),
    ),
  ];

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => (await list(
    scope,
    path,
  )).where((entry) => entry.path == path).firstOrNull;

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => bytes;
}

class _HeldAbsentSkillRead extends QueryInterceptor {
  bool armed = false;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (armed && statement.contains('agent_skills') && rows.isEmpty) {
      armed = false;
      entered.complete();
      await release.future;
    }
    return rows;
  }
}
