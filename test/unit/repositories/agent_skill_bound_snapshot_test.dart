// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../helpers/test_database.dart';

SkillPackage _package(String body) => SkillPackage.fromSkillMd(
  '---\nname: example\ndescription: $body\nmetadata:\n  tags: [first, second]\n---\n$body',
);

class _ScopedProjectSkills extends Fake implements WorkspaceFileStore {
  final bodies = <int, String>{1: 'Project one', 2: 'Project two'};
  final support = <String, String>{};
  int revision = 1;
  bool unknownHash = false;
  Future<void> Function(String path)? afterRead;

  Uint8List bytes(WorkspaceScopeBinding scope, WorkspacePath path) =>
      Uint8List.fromList(
        utf8.encode(
          path.name == 'SKILL.md'
              ? _package(bodies[scope.projectId]!).toSkillMd()
              : support[path.relative]!,
        ),
      );

  List<WorkspaceEntry> entries(WorkspaceScopeBinding scope) => [
    for (final path in ['.skills/example/SKILL.md', ...support.keys])
      WorkspaceEntry(
        fileUuid: 'project-${scope.projectId}-$path',
        path: WorkspacePath.parse('/project/$path'),
        kind: WorkspaceEntryKind.file,
        sizeBytes: bytes(scope, WorkspacePath.parse('/project/$path')).length,
        contentHash: unknownHash
            ? null
            : sha256
                  .convert(bytes(scope, WorkspacePath.parse('/project/$path')))
                  .toString(),
        revision: revision,
        updatedAt: DateTime.utc(2026),
      ),
  ];

  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) async => entries(scope).take(limit).toList();

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => entries(scope).where((entry) => entry.path == path).firstOrNull;

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    final captured = bytes(scope, path);
    await afterRead?.call(path.relative);
    return captured;
  }
}

void main() {
  late AppDatabase db;
  setUp(() => db = createTestDatabase());
  tearDown(() => db.close());

  test(
    'bound project catalog survives sibling refresh and later source edits',
    () async {
      final files = _ScopedProjectSkills();
      final repository = DriftSkillRepository(db, projectFiles: files);
      await repository.importPackage(
        _package('Global'),
        provenance: SkillProvenance.user,
      );
      final one = await repository.snapshotForScope(projectId: 1);
      final two = await repository.snapshotForScope(projectId: 2);
      await repository.refresh(projectId: 2);
      files.bodies[1] = 'Later source';
      await one.refresh();
      expect(one.getPackage('example')!.body, 'Project one');
      expect((await one.all()).single.body, 'Project one');
      expect(
        (await one.index(
          availableTools: {},
        )).values.single.single.description57,
        'Project one',
      );
      expect(two.getPackage('example')!.body, 'Project two');
      expect(repository.getPackage('example')!.body, 'Project two');
      expect(
        () => one.getPackage('example')!.frontmatter['description'] = 'Changed',
        throwsUnsupportedError,
      );
      final metadata =
          one.getPackage('example')!.frontmatter['metadata'] as Map;
      expect(
        () => (metadata['tags'] as List).add('Changed'),
        throwsUnsupportedError,
      );
      await expectLater(one.refresh(projectId: 2), throwsFormatException);
      await expectLater(
        one.commit(
          [SkillMutation('example', _package('Project overwrite'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      expect((await db.select(db.agentSkills).getSingle()).body, 'Global');
    },
  );

  for (final change in [
    'read replacement',
    'same-content ABA',
    'support membership',
    'earlier head',
  ]) {
    test(
      'bound snapshot refuses $change during project package capture',
      () async {
        final files = _ScopedProjectSkills()
          ..support['.skills/example/references/details.md'] =
              'Original reference';
        files.afterRead = (path) async {
          if (change == 'read replacement' && path.endsWith('SKILL.md')) {
            files.bodies[1] = 'Changed while reading';
          } else if (change == 'same-content ABA' &&
              path.endsWith('SKILL.md')) {
            files.revision++;
          } else if (path.endsWith('details.md')) {
            if (change == 'support membership') {
              files.support['.skills/example/references/added.md'] = 'New file';
            } else if (change == 'earlier head') {
              files.bodies[1] = 'Head changed after its stat check';
            }
          }
        };
        final repository = DriftSkillRepository(db, projectFiles: files);
        await expectLater(
          repository.snapshotForScope(projectId: 1),
          throwsFormatException,
        );
      },
    );
  }

  test('bound project snapshot refuses missing content evidence', () async {
    final files = _ScopedProjectSkills()..unknownHash = true;
    final repository = DriftSkillRepository(db, projectFiles: files);
    await expectLater(
      repository.snapshotForScope(projectId: 1),
      throwsFormatException,
    );
  });

  test(
    'bound global counters target captured content without changing sync intent',
    () async {
      final repository = DriftSkillRepository(
        db,
        projectFiles: _ScopedProjectSkills(),
      );
      await repository.importPackage(
        _package('Global'),
        provenance: SkillProvenance.user,
      );
      await db
          .update(db.agentSkills)
          .write(const AgentSkillsCompanion(pendingSync: Value(false)));
      final before = await db.select(db.agentSkills).getSingle();
      final global = await repository.snapshotForScope();
      final project = await repository.snapshotForScope(projectId: 1);
      await repository.refresh(projectId: 2);
      await global.recordView('example');
      await global.recordUse('example');
      await project.recordUse('example');
      final after = await db.select(db.agentSkills).getSingle();
      expect(after.viewCount, before.viewCount + 1);
      expect(after.useCount, before.useCount + 1);
      expect(after.pendingSync, isFalse);
      expect(after.localRevision, before.localRevision);
      expect(after.updatedAt, before.updatedAt);
      expect(global.getPackage('example')!.body, 'Global');
      expect(global.getPackage('example')!.useCount, before.useCount);
      await global.commit(
        [SkillMutation('example', _package('Changed global'))],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      final changed = await db.select(db.agentSkills).getSingle();
      expect(changed.useCount, after.useCount);
      expect(changed.viewCount, after.viewCount);
      await global.recordUse('example');
      expect(
        (await db.select(db.agentSkills).getSingle()).useCount,
        changed.useCount + 1,
      );
      expect(global.getPackage('example')!.body, 'Changed global');
    },
  );

  test(
    'own sequential writes read back while sibling and external CAS stay fenced',
    () async {
      final repository = DriftSkillRepository(db);
      await repository.importPackage(
        _package('Original'),
        provenance: SkillProvenance.agent,
      );
      final writer = await repository.snapshotForScope();
      final sibling = await repository.snapshotForScope();
      for (final body in ['Own first', 'Own second']) {
        await writer.commit(
          [SkillMutation('example', _package(body))],
          actor: SkillActor.user,
          reason: 'user_edit',
        );
        expect(writer.getPackage('example')!.body, body);
        expect((await writer.all()).single.body, body);
        expect((await db.select(db.agentSkills).getSingle()).body, body);
      }
      expect(sibling.getPackage('example')!.body, 'Original');
      await expectLater(
        sibling.commit(
          [SkillMutation('example', _package('Stale sibling'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      await repository.refresh();
      await repository.commit(
        [SkillMutation('example', _package('External'))],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      await expectLater(
        writer.commit(
          [SkillMutation('example', _package('Stale own'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      expect(writer.getPackage('example')!.body, 'Own second');
      expect((await db.select(db.agentSkills).getSingle()).body, 'External');
    },
  );

  test('failed atomic own batch advances no package or version', () async {
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      _package('Original'),
      provenance: SkillProvenance.agent,
    );
    final writer = await repository.snapshotForScope();
    final before = await db.select(db.agentSkillVersions).get();
    await expectLater(
      writer.commit(
        [
          SkillMutation('example', _package('Rolled back')),
          SkillMutation('different-name', _package('Name mismatch')),
        ],
        actor: SkillActor.user,
        reason: 'user_edit',
      ),
      throwsFormatException,
    );
    expect(writer.getPackage('example')!.body, 'Original');
    expect(writer.getPackage('different-name'), null);
    expect((await db.select(db.agentSkills).getSingle()).body, 'Original');
    expect(await db.select(db.agentSkillVersions).get(), before);
    await writer.commit(
      [SkillMutation('example', _package('Recovery'))],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
    expect(writer.getPackage('example')!.body, 'Recovery');
  });

  test(
    'caller mutation cannot change submitted or acknowledged package bytes',
    () async {
      final repository = DriftSkillRepository(db);
      final writer = await repository.snapshotForScope();
      final package = _package('Frozen input');
      final pending = writer.commit(
        [SkillMutation('example', package)],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      package.frontmatter['description'] = 'Changed after dispatch';
      (package.frontmatter['metadata'] as Map)['tags'] = [
        'Changed after dispatch',
      ];
      await pending;
      expect(writer.getPackage('example')!.description, 'Frozen input');
      expect(
        (await db.select(db.agentSkills).getSingle()).description,
        'Frozen input',
      );
      expect(
        () => writer.getPackage('example')!.frontmatter['description'] =
            'Mutation',
        throwsUnsupportedError,
      );
    },
  );

  test(
    'own archive rollback import and adoption share acknowledged view',
    () async {
      final repository = DriftSkillRepository(db);
      final writer = await repository.snapshotForScope();
      await writer.importPackage(
        _package('Imported'),
        provenance: SkillProvenance.imported,
      );
      expect(
        writer.getPackage('example')!.provenance,
        SkillProvenance.imported,
      );
      await writer.adopt('example');
      expect(writer.getPackage('example')!.provenance, SkillProvenance.user);
      await writer.commit(
        [const SkillMutation('example', null)],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      expect(writer.getPackage('example')!.state, SkillState.archived);
      expect((await writer.all()), isEmpty);
      expect((await writer.all(includeArchived: true)).single.body, 'Imported');
      expect(
        (await db.select(db.agentSkills).getSingle()).state,
        SkillState.archived.name,
      );
      await writer.rollback('example', 1, actor: SkillActor.user);
      expect(writer.getPackage('example')!.state, SkillState.active);
      expect(
        writer.getPackage('example')!.provenance,
        SkillProvenance.imported,
      );
      expect((await db.select(db.agentSkills).getSingle()).body, 'Imported');
    },
  );

  test('stale agent snapshot cannot overwrite same-byte user adoption', () async {
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      _package('Same bytes'),
      provenance: SkillProvenance.agent,
    );
    final staleAgent = await repository.snapshotForScope();
    final before = await db.select(db.agentSkills).getSingle();
    await repository.adopt('example');
    final adopted = await db.select(db.agentSkills).getSingle();
    expect(adopted.contentHash, before.contentHash);
    expect(adopted.provenance, SkillProvenance.user.name);
    Object? refusal;
    try {
      await staleAgent.commit(
        [
          SkillMutation(
            'example',
            SkillPackage.fromSkillMd(
              '---\nname: example\ndescription: Stale agent change\n---\nStale agent change',
              provenance: SkillProvenance.agent,
            ),
          ),
        ],
        actor: SkillActor.foregroundAgent,
        reason: 'skill_manage',
      );
    } catch (error) {
      refusal = error;
    }
    final after = await db.select(db.agentSkills).getSingle();
    final proof = Platform.environment['UNBOUND_SKILL_METADATA_CAS_RECEIPT'];
    if (proof != null) {
      await File(proof).writeAsString(
        jsonEncode({
          'same_byte_adoption': adopted.contentHash == before.contentHash,
          'before_provenance': before.provenance,
          'adopted_provenance': adopted.provenance,
          'after_provenance': after.provenance,
          'after_body_sha256': sha256
              .convert(utf8.encode(after.body))
              .toString(),
          'after_version': after.currentVersion,
          'refusal_type': refusal?.runtimeType.toString(),
          'inference_calls': 0,
        }),
      );
    }
    expect(refusal, isA<FormatException>());
    expect(
      (await db.select(db.agentSkills).getSingle()).provenance,
      SkillProvenance.user.name,
    );
    expect((await db.select(db.agentSkills).getSingle()).body, 'Same bytes');
  });

  for (final change in ['pin', 'archive']) {
    test(
      'same-byte external $change fences bound and nonstrict captured writers',
      () async {
        final repository = DriftSkillRepository(db);
        await repository.importPackage(
          _package('Protected head'),
          provenance: SkillProvenance.agent,
        );
        final nonstrict = DriftSkillRepository(db);
        await nonstrict.refresh();
        final stale = await repository.snapshotForScope();
        final before = await db.select(db.agentSkills).getSingle();
        if (change == 'pin') {
          await repository.setPinned('example', true);
        } else {
          await repository.setState('example', SkillState.archived);
        }
        final protected = await db.select(db.agentSkills).getSingle();
        expect(protected.contentHash, before.contentHash);
        final versions = await db.select(db.agentSkillVersions).get();
        for (final writer in [stale, nonstrict]) {
          await expectLater(
            writer.commit(
              [SkillMutation('example', _package('Stale edit'))],
              actor: SkillActor.user,
              reason: 'user_edit',
            ),
            throwsA(
              isA<FormatException>().having(
                (error) => error.message,
                'recovery advice',
                'Skill changed since it was loaded. '
                    'Retry in a new turn with a fresh skill snapshot.',
              ),
            ),
          );
        }
        expect(
          (await db.select(db.agentSkills).getSingle()).toJson(),
          protected.toJson(),
        );
        expect(await db.select(db.agentSkillVersions).get(), versions);
        final fresh = await repository.snapshotForScope();
        await fresh.commit(
          [
            SkillMutation(
              'example',
              fresh.getPackage('example')!.copyWith(body: 'Fresh user edit'),
            ),
          ],
          actor: SkillActor.user,
          reason: 'user_edit',
        );
        final current = await db.select(db.agentSkills).getSingle();
        expect(current.body, 'Fresh user edit');
        expect(current.pinned, protected.pinned);
        expect(current.state, protected.state);
      },
    );
  }

  test(
    'metadata conflict rolls back preceding heads and version rows atomically',
    () async {
      final repository = DriftSkillRepository(db);
      await repository.importPackage(
        _package('Protected head'),
        provenance: SkillProvenance.agent,
      );
      final stale = await repository.snapshotForScope();
      await repository.adopt('example');
      final head = await db.select(db.agentSkills).getSingle();
      final versions = await db.select(db.agentSkillVersions).get();
      await expectLater(
        stale.commit(
          [
            SkillMutation(
              'other',
              SkillPackage.fromSkillMd(
                '---\nname: other\ndescription: Synthetic\n---\nMust rollback',
              ),
            ),
            SkillMutation('example', _package('Forbidden restore')),
          ],
          actor: SkillActor.foregroundAgent,
          reason: 'skill_manage',
        ),
        throwsFormatException,
      );
      expect(
        (await db.select(db.agentSkills).getSingle()).toJson(),
        head.toJson(),
      );
      expect(await db.select(db.agentSkillVersions).get(), versions);
      expect(stale.getPackage('other'), null);
      final fresh = await repository.snapshotForScope();
      await fresh.commit(
        [
          SkillMutation(
            'example',
            fresh.getPackage('example')!.copyWith(body: 'Authorized user edit'),
          ),
        ],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      expect(
        (await db.select(db.agentSkills).getSingle()).provenance,
        SkillProvenance.user.name,
      );
      expect(
        (await db.select(db.agentSkills).getSingle()).body,
        'Authorized user edit',
      );
    },
  );

  test(
    'bound commit refuses content changed since capture atomically',
    () async {
      final repository = DriftSkillRepository(db);
      await repository.importPackage(
        _package('Original'),
        provenance: SkillProvenance.user,
      );
      final stale = await repository.snapshotForScope();
      await repository.commit(
        [SkillMutation('example', _package('New live'))],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      final before = await db.select(db.agentSkillVersions).get();
      await expectLater(
        stale.commit(
          [SkillMutation('example', _package('Stale edit'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      expect((await db.select(db.agentSkills).getSingle()).body, 'New live');
      expect(await db.select(db.agentSkillVersions).get(), before);
    },
  );

  test(
    'bound missing-name capture refuses overwriting a later creation',
    () async {
      final repository = DriftSkillRepository(db);
      final missing = await repository.snapshotForScope();
      await repository.importPackage(
        _package('New live'),
        provenance: SkillProvenance.user,
      );
      await expectLater(
        missing.commit(
          [SkillMutation('example', _package('Stale create'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      expect((await db.select(db.agentSkills).getSingle()).body, 'New live');
      expect(await db.select(db.agentSkillVersions).get(), hasLength(1));
    },
  );

  test(
    'captured writer remains fenced after same-identity graph reconstruction',
    () async {
      final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final repository = DriftSkillRepository(db, admission: barrier);
      await repository.importPackage(
        _package('Original'),
        provenance: SkillProvenance.user,
      );
      final snapshot = await repository.snapshotForScope();
      await barrier.closeAndWait();
      barrier.open(db.localDataIdentity);
      await expectLater(
        snapshot.commit(
          [SkillMutation('example', _package('Retired edit'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await expectLater(
        snapshot.recordUse('example'),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect((await db.select(db.agentSkills).getSingle()).body, 'Original');
      final rebuilt = DriftSkillRepository(db, admission: barrier);
      await rebuilt.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: current\ndescription: Current\n---\nCurrent',
          category: 'custom',
          provenance: SkillProvenance.user,
        ),
        provenance: SkillProvenance.user,
      );
      expect(await db.select(db.agentSkills).get(), hasLength(2));
    },
  );
}
