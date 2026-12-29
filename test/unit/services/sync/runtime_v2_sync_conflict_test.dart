// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show
        Value,
        driftRuntimeOptions,
        BooleanExpressionOperators,
        QueryInterceptor,
        QueryExecutor,
        TransactionExecutor,
        ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';

part 'runtime_v2_final_cas_fixtures.dart';

class _FakeContext extends Fake implements SyncCiphertextContext {}

const _userId = 'runtime-v2-conflict-user';
const _root = 'build/runtime-v2-conflict-test';
const _home = WorkspaceScopeBinding();
final _notes = WorkspacePath.parse('/home/notes.md');

final _payloads = <String, Map<String, dynamic>>{};
final _blobs = <String, Uint8List>{};
var _nextCipher = 0;
var _nextWorld = 0;
// Runs while a pulled workspace blob is being decrypted, after the pull has
// weighed the row and before it writes.
Future<void> Function()? _whileBlobDownloads;
bool _rejectSkillFiles = false;

// Later than any edit the writers stamp with the real clock in these tests.
DateTime _at(int hour) => DateTime.utc(2030, 1, 1, hour);

String _sha(String text) => sha256.convert(utf8.encode(text)).toString();

/// One device: its own database, files and sync service.
final class _Device {
  _Device(this.db, this.files, this.sync);

  final AppDatabase db;
  final Directory files;
  final RuntimeV2SyncService sync;

  DriftWorkspaceFileStore get store {
    final paths = WorkspaceStoragePaths(files);
    return DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
  }

  /// One sync cycle as the app runs it: pull, then push.
  Future<int> cycle() async => await sync.pull() + await sync.pushPending();
}

/// One account: a server and the devices signed in to it.
final class _World {
  _World(this.encryption) : id = _nextWorld++ {
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(server.newClient(userId: _userId));
  }

  final SyncEncryptionService encryption;
  final int id;
  late final FakeSyncServer server;
  late final FakeSupabaseAdapter adapter;
  final devices = <_Device>[];

  _Device device({QueryInterceptor? interceptor}) {
    final native = NativeDatabase.memory();
    final db = AppDatabase.forTesting(
      interceptor == null ? native : native.interceptWith(interceptor),
      localDataIdentity: LocalDataIdentity.authenticated(_userId),
    );
    final files = Directory('$_root/$id/${devices.length}');
    final device = _Device(
      db,
      files,
      RuntimeV2SyncService(
        db: db,
        encryption: encryption,
        supabase: adapter,
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated(_userId),
          currentSupabaseUserId: () => _userId,
        ),
        cursors: CursorManager(db),
        storedResetGeneration: () async => 0,
        blobStore: adapter.createPresignedS3BlobStore(),
        workspaceStorage: WorkspaceStoragePaths(files),
      ),
    );
    devices.add(device);
    return device;
  }

  /// Syncs every device until a whole round moves nothing.
  ///
  /// Returns the rounds that moved something. Resolution must converge, so
  /// a round that never quietens fails instead of looping.
  Future<int> settle() async {
    for (var round = 0; round < 4; round++) {
      var moved = 0;
      for (final device in devices) {
        moved += await device.cycle();
      }
      if (moved == 0) return round;
    }
    fail('Sync did not settle within four rounds.');
  }

  StoredRow? remote(SyncEntityType type, String syncId) =>
      server.findRow(userId: _userId, type: type, syncId: syncId);

  Future<void> close() async {
    for (final device in devices) {
      await device.db.close();
    }
    await (adapter.auth as dynamic).dispose();
  }
}

/// One synced type, driven through its real local writers.
abstract class _Item {
  const _Item();

  String get type;
  SyncEntityType get entity;

  /// The payload field that shows which edit the server holds.
  String get field;
  bool get deletable => true;

  Future<void> create(_Device device);
  Future<void> edit(_Device device, String label);
  Future<void> delete(_Device device);

  /// The live row's content label, or null when there is none.
  Future<String?> read(_Device device);

  /// The live row's sync ID, or of its tombstone when there is no live row.
  Future<String> syncId(_Device device);

  /// Pins the edit time the writers stamped, to the second the store keeps.
  Future<void> stamp(_Device device, DateTime at);

  /// Rows still queued on [device].
  Future<int> pending(_Device device);

  Object? expectedField(String label) => label;

  @override
  String toString() => type;
}

final class _ProjectItem extends _Item {
  const _ProjectItem();
  @override
  String get type => 'project';
  @override
  SyncEntityType get entity => SyncEntityType.folder;
  @override
  String get field => 'name';

  ProjectRepository _repo(_Device d) => ProjectRepository(
    d.db,
    workspaceStorage: () async => WorkspaceStoragePaths(d.files),
  );
  Future<Project?> _live(_Device d) => (d.db.select(
    d.db.projects,
  )..where((t) => t.isDeleted.equals(false))).getSingleOrNull();

  @override
  Future<void> create(_Device d) => _repo(d).createProject(name: 'start');
  @override
  Future<void> edit(_Device d, String label) async =>
      _repo(d).updateProject(id: (await _live(d))!.id, name: label);
  @override
  Future<void> delete(_Device d) async =>
      _repo(d).deleteProject((await _live(d))!.id);
  @override
  Future<String?> read(_Device d) async => (await _live(d))?.name;
  @override
  Future<String> syncId(_Device d) async =>
      (await _live(d))?.syncId ??
      (await d.db.select(d.db.projects).get()).single.syncId!;
  @override
  Future<void> stamp(_Device d, DateTime at) =>
      d.db.update(d.db.projects).write(ProjectsCompanion(updatedAt: Value(at)));
  @override
  Future<int> pending(_Device d) async => (await (d.db.select(
    d.db.projects,
  )..where((t) => t.pendingSync.equals(true))).get()).length;
}

SkillPackage _skill(String body, {String? file}) => SkillPackage(
  name: 'notes',
  frontmatter: const {'name': 'notes', 'description': 'Keep notes'},
  body: body,
  files: {
    if (file != null)
      'references/a.md': SkillFile(
        content: file,
        kind: SkillFileKind.references,
      ),
  },
);

Future<void> _commitSkill(_Device d, SkillPackage package) =>
    DriftSkillRepository(d.db).commit(
      [SkillMutation('notes', package)],
      actor: SkillActor.user,
      reason: 'user_edit',
    );

Future<void> _stampSkill(_Device d, DateTime at) async {
  await d.db
      .update(d.db.agentSkills)
      .write(AgentSkillsCompanion(updatedAt: Value(at)));
  await d.db
      .update(d.db.agentSkillFiles)
      .write(AgentSkillFilesCompanion(updatedAt: Value(at)));
}

Future<int> _pendingSkill(_Device d) async =>
    (await (d.db.select(
      d.db.agentSkills,
    )..where((t) => t.pendingSync.equals(true))).get()).length +
    (await (d.db.select(
      d.db.agentSkillFiles,
    )..where((t) => t.pendingSync.equals(true))).get()).length;

final class _SkillItem extends _Item {
  const _SkillItem();
  @override
  String get type => 'agent_skill';
  @override
  SyncEntityType get entity => SyncEntityType.agentSkill;
  @override
  String get field => 'body';
  @override
  bool get deletable => false;

  Future<AgentSkill?> _live(_Device d) => (d.db.select(
    d.db.agentSkills,
  )..where((t) => t.isDeleted.equals(false))).getSingleOrNull();

  @override
  Future<void> create(_Device d) => DriftSkillRepository(
    d.db,
  ).importPackage(_skill('start'), provenance: SkillProvenance.user);
  @override
  Future<void> edit(_Device d, String label) => _commitSkill(d, _skill(label));
  @override
  Future<void> delete(_Device d) => throw UnsupportedError('no writer');
  @override
  Future<String?> read(_Device d) async => (await _live(d))?.body;
  @override
  Future<String> syncId(_Device d) async => (await _live(d))!.syncId!;
  @override
  Future<void> stamp(_Device d, DateTime at) => _stampSkill(d, at);
  @override
  Future<int> pending(_Device d) => _pendingSkill(d);
}

final class _SkillFileItem extends _Item {
  const _SkillFileItem();
  @override
  String get type => 'agent_skill_file';
  @override
  SyncEntityType get entity => SyncEntityType.agentSkillFile;
  @override
  String get field => 'content';

  Future<AgentSkillFile?> _live(_Device d) => (d.db.select(
    d.db.agentSkillFiles,
  )..where((t) => t.isDeleted.equals(false))).getSingleOrNull();

  @override
  Future<void> create(_Device d) => DriftSkillRepository(d.db).importPackage(
    _skill('Body', file: 'start'),
    provenance: SkillProvenance.user,
  );
  // The head is edited along with it, as every package commit does.
  @override
  Future<void> edit(_Device d, String label) =>
      _commitSkill(d, _skill('Body $label', file: label));
  @override
  Future<void> delete(_Device d) => _commitSkill(d, _skill('Body deleted'));
  @override
  Future<String?> read(_Device d) async => (await _live(d))?.content;
  @override
  Future<String> syncId(_Device d) async =>
      (await _live(d))?.syncId ??
      (await d.db.select(d.db.agentSkillFiles).get()).single.syncId!;
  @override
  Future<void> stamp(_Device d, DateTime at) => _stampSkill(d, at);
  @override
  Future<int> pending(_Device d) => _pendingSkill(d);
}

final class _TaskItem extends _Item {
  const _TaskItem();
  @override
  String get type => 'task';
  @override
  SyncEntityType get entity => SyncEntityType.task;
  @override
  String get field => 'title';

  Future<Task?> _live(_Device d) => (d.db.select(
    d.db.tasks,
  )..where((t) => t.isDeleted.equals(false))).getSingleOrNull();

  @override
  Future<void> create(_Device d) => DriftTasksRepository(
    d.db,
  ).apply(const [TaskCreate(title: 'start')], actor: TaskActor.user);
  @override
  Future<void> edit(_Device d, String label) async =>
      DriftTasksRepository(d.db).apply([
        TaskUpdate(uuid: (await _live(d))!.taskUuid, title: label),
      ], actor: TaskActor.user);
  @override
  Future<void> delete(_Device d) async => DriftTasksRepository(
    d.db,
  ).apply([TaskDelete((await _live(d))!.taskUuid)], actor: TaskActor.user);
  @override
  Future<String?> read(_Device d) async => (await _live(d))?.title;
  @override
  Future<String> syncId(_Device d) async =>
      (await _live(d))?.syncId ??
      (await d.db.select(d.db.tasks).get()).single.syncId!;
  @override
  Future<void> stamp(_Device d, DateTime at) =>
      d.db.update(d.db.tasks).write(TasksCompanion(updatedAt: Value(at)));
  @override
  Future<int> pending(_Device d) async => (await (d.db.select(
    d.db.tasks,
  )..where((t) => t.pendingSync.equals(true))).get()).length;
}

final class _WorkspaceItem extends _Item {
  const _WorkspaceItem();
  @override
  String get type => 'workspace_file';
  @override
  SyncEntityType get entity => SyncEntityType.workspaceFile;
  @override
  String get field => 'content_hash';

  Future<WorkspaceFile?> _live(_Device d) => (d.db.select(
    d.db.workspaceFiles,
  )..where((t) => t.isDeleted.equals(false))).getSingleOrNull();

  @override
  Future<void> create(_Device d) =>
      d.store.writeText(_home, _notes, 'start', actor: WorkspaceActor.user);
  @override
  Future<void> edit(_Device d, String label) =>
      d.store.writeText(_home, _notes, label, actor: WorkspaceActor.user);
  @override
  Future<void> delete(_Device d) =>
      d.store.delete(_home, _notes, actor: WorkspaceActor.user);
  // The bytes, not only the row: they follow the winning edit.
  @override
  Future<String?> read(_Device d) async {
    if (await _live(d) == null) return null;
    return utf8.decode(await d.store.readBytes(_home, _notes));
  }

  @override
  Future<String> syncId(_Device d) async =>
      (await _live(d))?.syncId ??
      (await d.db.select(d.db.workspaceFiles).get()).single.syncId!;
  @override
  Future<void> stamp(_Device d, DateTime at) => d.db
      .update(d.db.workspaceFiles)
      .write(WorkspaceFilesCompanion(updatedAt: Value(at)));
  @override
  Future<int> pending(_Device d) async => (await (d.db.select(
    d.db.workspaceFiles,
  )..where((t) => t.pendingSync.equals(true))).get()).length;
  @override
  Object? expectedField(String label) => _sha(label);
}

const _items = <_Item>[
  _ProjectItem(),
  _SkillItem(),
  _SkillFileItem(),
  _TaskItem(),
  _WorkspaceItem(),
];

void main() {
  late MockSyncEncryptionService encryption;
  late _World world;
  late _Device a;
  late _Device b;

  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    registerFallbackValue(_FakeContext());
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'v3:fallback', nonce: 'nonce'),
    );
    registerFallbackValue(<String, Object?>{});
    registerFallbackValue(Uint8List(0));
  });

  _World newWorld() {
    final created = _World(encryption);
    addTearDown(created.close);
    return created;
  }

  setUp(() {
    _payloads.clear();
    _blobs.clear();
    _whileBlobDownloads = null;
    _rejectSkillFiles = false;
    encryption = MockSyncEncryptionService();
    when(() => encryption.authorizedWriteFormat).thenReturn(3);
    when(
      () => encryption.encryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final cipher = 'v3:runtime-v2-${++_nextCipher}';
      _payloads[cipher] = Map<String, dynamic>.from(
        call.positionalArguments.first as Map,
      );
      return EncryptedSyncData(encryptedContent: cipher, nonce: 'nonce');
    });
    when(
      () => encryption.decryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final payload =
          _payloads[(call.positionalArguments.first as EncryptedSyncData)
              .encryptedContent]!;
      if (_rejectSkillFiles && payload.containsKey('skill_sync_id')) {
        throw StateError('simulated interrupted skill support pull');
      }
      return Map<String, dynamic>.from(payload);
    });
    when(
      () => encryption.encryptAttachmentData(
        any(),
        context: any(named: 'context'),
      ),
    ).thenAnswer((call) async {
      final cipher = 'v3:blob-${++_nextCipher}';
      _blobs[cipher] = Uint8List.fromList(
        call.positionalArguments.first as Uint8List,
      );
      return EncryptedSyncData(
        encryptedContent: cipher,
        nonce: base64Encode(Uint8List(12)),
      );
    });
    when(
      () => encryption.decryptAttachmentData(
        any(),
        context: any(named: 'context'),
      ),
    ).thenAnswer((call) async {
      final hook = _whileBlobDownloads;
      _whileBlobDownloads = null;
      await hook?.call();
      return _blobs[(call.positionalArguments.first as EncryptedSyncData)
          .encryptedContent]!;
    });
    world = newWorld();
    a = world.device();
    b = world.device();
    addTearDown(() async {
      final files = Directory(_root);
      if (await files.exists()) await files.delete(recursive: true);
    });
  });

  /// [item] exists on both devices, synced.
  Future<void> shared(_Item item) async {
    await item.create(a);
    expect(await a.sync.pushPending(), greaterThan(0));
    expect(await b.sync.pull(), greaterThan(0));
  }

  /// Both devices hold [expected] (null: deleted), and so does the server.
  Future<void> expectConverged(_Item item, String? expected) async {
    expect(await item.read(a), expected, reason: 'first device');
    expect(await item.read(b), expected, reason: 'second device');
    expect(await item.pending(a), 0);
    expect(await item.pending(b), 0);
    final syncId = await item.syncId(a);
    expect(await item.syncId(b), syncId);
    final remote = world.remote(item.entity, syncId)!;
    expect(remote.isDeleted, expected == null);
    if (expected != null) {
      expect(
        _payloads[remote.encryptedContent]![item.field],
        item.expectedField(expected),
      );
    }
  }

  test(
    'retained graph skill revival republishes acknowledged descendants',
    () async {
      await _commitSkill(a, _skill('start', file: 'Acknowledged reference'));
      expect(await a.sync.pushPending(), 2);
      await b.sync.pull();
      final old = await a.db.select(a.db.agentSkills).getSingle();
      await (b.db.update(
        b.db.agentSkills,
      )..where((t) => t.syncId.equals(old.syncId!))).write(
        AgentSkillsCompanion(
          isDeleted: const Value(true),
          pendingSync: const Value(true),
          localRevision: const Value(2),
          updatedAt: Value(_at(10)),
        ),
      );
      await b.sync.pushPending();
      await _commitSkill(
        a,
        _skill('Newer retained edit', file: 'Acknowledged reference'),
      );
      await _stampSkill(a, _at(11));
      await a.sync.pushPending();
      final revived = await a.db.select(a.db.agentSkills).getSingle();
      expect(revived.syncId, isNot(old.syncId));
      final third = world.device();
      final outcome = await third.sync.pullPhase(
        RuntimeV2SyncPhase.parents,
        await third.sync.capturePullHorizon(),
      );
      expect(outcome.quarantined, isEmpty);
      final head = await (third.db.select(
        third.db.agentSkills,
      )..where((t) => t.isDeleted.equals(false))).getSingle();
      final support =
          await (third.db.select(third.db.agentSkillFiles)..where(
                (t) => t.skillId.equals(head.id) & t.isDeleted.equals(false),
              ))
              .get();
      expect(head.syncId, revived.syncId);
      expect(support, hasLength(1));
      expect(support.single.content, 'Acknowledged reference');
    },
  );

  for (final newerChildDeletion in [false, true]) {
    test(
      'project identity revival republishes retained workspace graph newerChildDeletion=$newerChildDeletion',
      () async {
        await a.db.customStatement(
          "INSERT INTO app_data_migrations (migration_key,status) "
          "VALUES ('workspace_project_files_v1','completed')",
        );
        const projectItem = _ProjectItem();
        await projectItem.create(a);
        final old = await a.db.select(a.db.projects).getSingle();
        final binding = WorkspaceScopeBinding(projectId: old.id);
        final path = WorkspacePath.parse('/project/retained.md');
        await a.store.writeText(
          binding,
          path,
          'Retained project bytes',
          actor: WorkspaceActor.user,
        );
        expect(await a.sync.pushPending(), 2);
        await b.sync.pull();
        await projectItem.delete(b);
        await projectItem.stamp(b, _at(10));
        if (newerChildDeletion) {
          await b.db
              .update(b.db.workspaceFiles)
              .write(WorkspaceFilesCompanion(updatedAt: Value(_at(12))));
        }
        await b.sync.pushPending();
        await projectItem.edit(a, 'New retained project');
        await projectItem.stamp(a, _at(11));
        await a.sync.pushPending();
        final revived = await a.db.select(a.db.projects).getSingle();
        expect(revived.syncId, isNot(old.syncId));
        if (revived.legacyFolderId case final folderId?) {
          final mirror = await (a.db.select(
            a.db.folders,
          )..where((row) => row.id.equals(folderId))).getSingle();
          expect(mirror.syncId, revived.syncId);
          expect(mirror.pendingSync, isFalse);
        }
        final third = world.device();
        await third.db.customStatement(
          "INSERT INTO app_data_migrations (migration_key,status) "
          "VALUES ('workspace_project_files_v1','completed')",
        );
        final horizon = await third.sync.capturePullHorizon();
        final parents = await third.sync.pullPhase(
          RuntimeV2SyncPhase.parents,
          horizon,
        );
        final dependents = await third.sync.pullPhase(
          RuntimeV2SyncPhase.dependents,
          horizon,
        );
        expect(parents.quarantined, isEmpty);
        expect(dependents.quarantined, isEmpty);
        final project = await (third.db.select(
          third.db.projects,
        )..where((row) => row.isDeleted.equals(false))).getSingle();
        final retained = await (third.db.select(
          third.db.workspaceFiles,
        )..where((row) => row.isDeleted.equals(false))).get();
        expect(project.syncId, revived.syncId);
        if (newerChildDeletion) {
          expect(retained, isEmpty);
          return;
        }
        final file = retained.single;
        expect(file.projectId, project.id);
        expect(
          utf8.decode(
            await third.store.readBytes(
              WorkspaceScopeBinding(projectId: project.id),
              path,
            ),
          ),
          'Retained project bytes',
        );
      },
    );
  }

  for (final reverse in [false, true]) {
    test(
      'legacy memory migration before archived status converges order=$reverse',
      () async {
        for (final device in [a, b]) {
          await device.db.customStatement(
            'INSERT INTO agent_memories '
            '(memory_uuid,type,title,summary,scope,sync_id,created_at,updated_at) '
            "VALUES ('legacy-note','preference','Style','Short answers',"
            "'global','note-sync',1700000000,1700000000)",
          );
          // Both migrate while the source is still active locally: neither
          // has received the other device's archived status or workspace file.
          expect(
            await RuntimeV2DataMigrator(
              device.db,
              device.store,
              DriftMemoryRepository(device.db),
            ).runPending(),
            isEmpty,
          );
        }
        final archive = WorkspacePath.parse('/home/memory-archive.md');
        final original = (await a.store.readText(_home, archive)).text;
        expect(original, contains('Short answers'));
        final first = await a.store.stat(_home, archive);
        final second = await b.store.stat(_home, archive);
        expect(second!.fileUuid, isNot(first!.fileUuid));
        await (reverse ? b : a).sync.pushPending();
        await (reverse ? a : b).sync.pushPending();
        final third = world.device();
        await world.settle();
        for (final device in [a, b, third]) {
          final live = await (device.db.select(
            device.db.workspaceFiles,
          )..where((row) => row.isDeleted.equals(false))).get();
          expect(live, hasLength(1));
          expect(live.single.path, 'memory-archive.md');
          expect(live.single.pendingSync, false);
          expect((await device.store.readText(_home, archive)).text, original);
          expect(
            (await device.db.select(device.db.workspaceFiles).get()).where(
              (row) => row.path.contains('(conflict'),
            ),
            isEmpty,
          );
        }
        expect(
          await world.adapter.createPresignedS3BlobStore().listObjectKeys(
            prefix: '$_userId/',
          ),
          hasLength(1),
        );
      },
    );

    test(
      'memory singleton arbitrates retained identities without history order=$reverse',
      () async {
        final archive = WorkspacePath.parse('/home/memory-archive.md');
        await a.store.writeText(
          _home,
          archive,
          'Older independent memories',
          actor: WorkspaceActor.user,
        );
        await a.db
            .update(a.db.workspaceFiles)
            .write(WorkspaceFilesCompanion(updatedAt: Value(_at(10))));
        await b.store.writeText(
          _home,
          archive,
          'Newest independent memories',
          actor: WorkspaceActor.user,
        );
        await b.db
            .update(b.db.workspaceFiles)
            .write(WorkspaceFilesCompanion(updatedAt: Value(_at(11))));
        await (reverse ? b : a).sync.pushPending();
        await (reverse ? a : b).sync.pushPending();
        final third = world.device();
        final pulled = await third.sync.pullPhase(
          RuntimeV2SyncPhase.dependents,
          await third.sync.capturePullHorizon(),
        );
        expect(pulled.quarantined, isEmpty);
        final initial = await (third.db.select(
          third.db.workspaceFiles,
        )..where((row) => row.isDeleted.equals(false))).get();
        expect(initial, hasLength(1));
        expect(initial.single.path, 'memory-archive.md');
        expect(
          (await third.store.readText(_home, archive)).text,
          'Newest independent memories',
        );
        // Reload before publishing the persisted loser retirement.
        final reloaded = RuntimeV2SyncService(
          db: third.db,
          encryption: encryption,
          supabase: world.adapter,
          ownershipGuard: SyncIdentityGuard(
            identity: third.db.localDataIdentity,
            currentSupabaseUserId: () => _userId,
          ),
          cursors: CursorManager(third.db),
          storedResetGeneration: () async => 0,
          blobStore: world.adapter.createPresignedS3BlobStore(),
          workspaceStorage: WorkspaceStoragePaths(third.files),
        );
        await reloaded.pushPending();
        await world.settle();
        final cloud = world.adapter.createPresignedS3BlobStore();
        expect(await cloud.listObjectKeys(prefix: '$_userId/'), hasLength(1));
        for (final device in world.devices) {
          final live = await (device.db.select(
            device.db.workspaceFiles,
          )..where((row) => row.isDeleted.equals(false))).get();
          expect(live, hasLength(1));
          expect(
            (await device.store.readText(_home, archive)).text,
            'Newest independent memories',
          );
          final physical = device.files.existsSync()
              ? device.files.listSync(recursive: true).whereType<File>()
              : <File>[];
          expect(
            [for (final file in physical) await file.readAsString()],
            ['Newest independent memories'],
          );
        }
        final retiredIdentity = initial.single.syncId;
        await third.store.delete(_home, archive, actor: WorkspaceActor.user);
        await third.db
            .update(third.db.workspaceFiles)
            .write(WorkspaceFilesCompanion(updatedAt: Value(_at(12))));
        await third.sync.pushPending();
        await world.settle();
        expect(await cloud.listObjectKeys(prefix: '$_userId/'), isEmpty);
        await third.store.writeText(
          _home,
          archive,
          'Explicitly recreated memories',
          actor: WorkspaceActor.user,
        );
        await (third.db.update(third.db.workspaceFiles)
              ..where((row) => row.isDeleted.equals(false)))
            .write(WorkspaceFilesCompanion(updatedAt: Value(_at(13))));
        await third.sync.pushPending();
        await world.settle();
        final recreated = await (third.db.select(
          third.db.workspaceFiles,
        )..where((row) => row.isDeleted.equals(false))).getSingle();
        expect(recreated.syncId, isNot(retiredIdentity));
        expect(await cloud.listObjectKeys(prefix: '$_userId/'), hasLength(1));
        expect(
          (await a.store.readText(_home, archive)).text,
          'Explicitly recreated memories',
        );
      },
    );

    test(
      'retained graph same-path files preserve both bytes order=$reverse',
      () async {
        await a.store.writeText(
          _home,
          _notes,
          'First independent file',
          actor: WorkspaceActor.user,
        );
        await b.store.writeText(
          _home,
          _notes,
          'Second independent file',
          actor: WorkspaceActor.user,
        );
        await (reverse ? b : a).sync.pushPending();
        await (reverse ? a : b).sync.pushPending();
        final third = world.device();
        final outcome = await third.sync.pullPhase(
          RuntimeV2SyncPhase.dependents,
          await third.sync.capturePullHorizon(),
        );
        expect(outcome.quarantined, isEmpty);
        final rows = await (third.db.select(
          third.db.workspaceFiles,
        )..where((t) => t.isDeleted.equals(false))).get();
        expect(rows, hasLength(2));
        expect(rows.map((row) => row.path).toSet(), hasLength(2));
        final bytes = <String>{};
        for (final row in rows) {
          bytes.add(
            utf8.decode(
              await third.store.readBytes(
                _home,
                WorkspacePath.parse('/home/${row.path}'),
              ),
            ),
          );
        }
        expect(bytes, {'First independent file', 'Second independent file'});
        await world.settle();
        for (final device in world.devices) {
          final retained = await (device.db.select(
            device.db.workspaceFiles,
          )..where((t) => t.isDeleted.equals(false))).get();
          expect(
            retained.map((row) => row.path).toSet(),
            rows.map((row) => row.path).toSet(),
          );
        }
      },
    );
  }

  for (final reverse in [false, true]) {
    test(
      'independent skill name collisions preserve both packages order=$reverse',
      () async {
        await _commitSkill(a, _skill('First recipe', file: 'First reference'));
        await _commitSkill(
          b,
          _skill('Second recipe', file: 'Second reference'),
        );
        await (reverse ? b : a).sync.pushPending();
        await (reverse ? a : b).sync.pushPending();
        final third = world.device();
        final outcome = await third.sync.pullPhase(
          RuntimeV2SyncPhase.parents,
          await third.sync.capturePullHorizon(),
        );
        expect(outcome.quarantined, isEmpty);
        final heads = await (third.db.select(
          third.db.agentSkills,
        )..where((row) => row.isDeleted.equals(false))).get();
        expect(heads, hasLength(2));
        expect(heads.map((head) => head.name).toSet(), hasLength(2));
        expect(heads.map((head) => head.body).toSet(), {
          'First recipe',
          'Second recipe',
        });
        for (final head in heads) {
          final files =
              await (third.db.select(third.db.agentSkillFiles)..where(
                    (row) =>
                        row.skillId.equals(head.id) &
                        row.isDeleted.equals(false),
                  ))
                  .get();
          expect(
            files.single.content,
            head.body == 'First recipe'
                ? 'First reference'
                : 'Second reference',
          );
        }
        await world.settle();
        for (final device in world.devices) {
          final retained = await (device.db.select(
            device.db.agentSkills,
          )..where((row) => row.isDeleted.equals(false))).get();
          expect(
            retained.map((head) => head.name).toSet(),
            heads.map((head) => head.name).toSet(),
          );
        }
      },
    );
  }

  test(
    'renamed skill cohort survives interrupted child pull and stays editable',
    () async {
      await _commitSkill(a, _skill('First recipe', file: 'First reference'));
      await _commitSkill(b, _skill('Second recipe', file: 'Second reference'));
      final localCounters = DriftSkillRepository(a.db);
      await localCounters.refresh();
      await localCounters.recordView('notes');
      await localCounters.recordUse('notes');
      await a.sync.pushPending();
      await b.sync.pushPending();
      final third = world.device();
      _rejectSkillFiles = true;
      final interrupted = await third.sync.pullPhase(
        RuntimeV2SyncPhase.parents,
        await third.sync.capturePullHorizon(),
      );
      expect(interrupted.quarantined, hasLength(2));
      expect(
        interrupted.quarantined.every(
          (row) => row.entityType == 'agent_skill_file',
        ),
        isTrue,
      );
      expect(await third.db.select(third.db.agentSkills).get(), hasLength(2));
      _rejectSkillFiles = false;
      final reloaded = RuntimeV2SyncService(
        db: third.db,
        encryption: world.encryption,
        supabase: world.adapter,
        ownershipGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated(_userId),
          currentSupabaseUserId: () => _userId,
        ),
        cursors: CursorManager(third.db),
        storedResetGeneration: () async => 0,
        blobStore: world.adapter.createPresignedS3BlobStore(),
        workspaceStorage: WorkspaceStoragePaths(third.files),
      );
      expect(
        (await reloaded.pullPhase(
          RuntimeV2SyncPhase.parents,
          await reloaded.capturePullHorizon(),
        )).quarantined,
        isEmpty,
      );
      final repository = DriftSkillRepository(third.db);
      await repository.refresh();
      final renamed = (await third.db.select(third.db.agentSkills).get())
          .singleWhere((head) => head.name != 'notes');
      final package = repository.getPackage(renamed.name)!;
      expect(package.frontmatter['name'], renamed.name);
      expect(SkillPackage.fromSkillMd(package.toSkillMd()).name, renamed.name);
      expect(package.files, hasLength(1));
      await repository.commit(
        [
          SkillMutation(
            renamed.name,
            package.copyWith(body: 'Editable after reload'),
          ),
        ],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      expect(
        (await third.db.select(third.db.agentSkills).get())
            .singleWhere((head) => head.id == renamed.id)
            .body,
        'Editable after reload',
      );
      final source = await a.db.select(a.db.agentSkills).getSingle();
      expect(source.viewCount, 1);
      expect(source.useCount, 1);
    },
  );

  _registerFinalRuntimeCasFixtures(world: () => world, source: () => a);

  group('two devices edit one row offline: the newest edit wins', () {
    for (final item in _items) {
      for (final secondIsNewer in [true, false]) {
        for (final pullFirst in [true, false]) {
          final winner = secondIsNewer ? 'second' : 'first';
          final order = pullFirst ? 'pulls' : 'pushes';
          test('$item: the $winner device\'s edit wins when the second '
              '$order first', () async {
            await shared(item);
            await item.edit(a, 'alpha');
            await item.stamp(a, _at(secondIsNewer ? 10 : 11));
            await item.edit(b, 'beta');
            await item.stamp(b, _at(secondIsNewer ? 11 : 10));

            await a.cycle();
            if (pullFirst) {
              await b.sync.pull();
              await b.sync.pushPending();
            } else {
              await b.sync.pushPending();
              await b.sync.pull();
            }
            expect(await world.settle(), lessThanOrEqualTo(2));

            await expectConverged(item, secondIsNewer ? 'beta' : 'alpha');
          });
        }
      }
    }
  });

  group('an edit and a deletion: the newest wins', () {
    for (final item in _items.where((item) => item.deletable)) {
      for (final deletionIsNewer in [true, false]) {
        for (final deleterFirst in [true, false]) {
          final winner = deletionIsNewer ? 'deletion' : 'edit';
          final first = deleterFirst ? 'deleting' : 'editing';
          test('$item: the newer $winner wins when the $first device syncs '
              'first', () async {
            await shared(item);
            await item.edit(a, 'alpha');
            await item.stamp(a, _at(deletionIsNewer ? 10 : 11));
            await item.delete(b);
            await item.stamp(b, _at(deletionIsNewer ? 11 : 10));

            if (deleterFirst) {
              await b.cycle();
              await a.cycle();
            } else {
              await a.cycle();
              await b.cycle();
            }
            expect(await world.settle(), lessThanOrEqualTo(2));

            await expectConverged(item, deletionIsNewer ? null : 'alpha');
          });
        }
      }
    }

    test('a newer edit of a deleted task comes back as a new row, since the '
        'server never undeletes', () async {
      const item = _TaskItem();
      await shared(item);
      final original = await item.syncId(a);
      await item.edit(a, 'alpha');
      await item.stamp(a, _at(11));
      await item.delete(b);
      await item.stamp(b, _at(10));
      await b.cycle();
      await a.cycle();
      await world.settle();

      final revived = await item.syncId(a);
      expect(revived, isNot(original));
      expect(world.remote(item.entity, original)!.isDeleted, isTrue);
      // The editing device's row took the new identity; the deleting device
      // keeps its tombstone beside the revived task.
      final mine = await a.db.select(a.db.tasks).getSingle();
      expect(mine.taskUuid, revived);
      expect(mine.isDeleted, isFalse);
      final theirs = await b.db.select(b.db.tasks).get();
      expect(theirs.singleWhere((row) => row.isDeleted).syncId, original);
      expect(theirs.singleWhere((row) => !row.isDeleted).taskUuid, revived);
    });
  });

  test('a support file added back after its deletion synced goes up as a '
      'new row', () async {
    const item = _SkillFileItem();
    await shared(item);
    await item.delete(a);
    expect(await a.sync.pushPending(), 2);
    final original = await item.syncId(a);
    expect(world.remote(item.entity, original)!.isDeleted, isTrue);

    // The same path again: the store undeletes the old row.
    await item.edit(a, 'again');
    expect(await a.sync.pushPending(), 2);
    expect(await item.syncId(a), isNot(original));
    expect(await world.settle(), lessThanOrEqualTo(1));
    await expectConverged(item, 'again');
  });

  test('two edits in the same second settle on the same winner whichever '
      'device syncs first', () async {
    const taskUuid = '00000000-0000-4000-8000-0000000000f1';
    Future<String> play({required bool firstSyncsFirst}) async {
      final other = newWorld();
      final one = other.device();
      final two = other.device();
      await one.db
          .into(one.db.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: taskUuid,
              title: 'start',
              createdAt: Value(_at(1)),
              updatedAt: Value(_at(1)),
              pendingSync: const Value(true),
            ),
          );
      await one.sync.pushPending();
      await two.sync.pull();
      const item = _TaskItem();
      await item.edit(one, 'alpha');
      await item.stamp(one, _at(10));
      await item.edit(two, 'beta');
      await item.stamp(two, _at(10));
      if (firstSyncsFirst) {
        await one.cycle();
        await two.cycle();
      } else {
        await two.cycle();
        await one.cycle();
      }
      expect(await other.settle(), lessThanOrEqualTo(2));
      final winner = await item.read(one);
      expect(await item.read(two), winner);
      expect(await item.pending(one) + await item.pending(two), 0);
      return winner!;
    }

    final firstOrder = await play(firstSyncsFirst: true);
    final secondOrder = await play(firstSyncsFirst: false);
    expect(firstOrder, isIn(['alpha', 'beta']));
    expect(secondOrder, firstOrder);
  });

  test(
    'S1 .35 migrated home files and tasks reach B without re-migration',
    () async {
      await a.db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope,'
        'sync_id,details_json,source_label) VALUES '
        "('legacy-task','task','Pay bill','Tomorrow','global','task-sync',"
        "NULL,NULL),"
        "('legacy-note','preference','Style','Short answers','global',"
        "'note-sync',NULL,NULL),"
        "('legacy-record','record','Lunch','Soup','global','record-sync',"
        "'{\"category\":\"meals\",\"data\":{\"food\":\"Soup\"}}','meals')",
      );
      RuntimeV2DataMigrator migrator(_Device device) => RuntimeV2DataMigrator(
        device.db,
        device.store,
        DriftMemoryRepository(device.db),
      );
      expect(await migrator(a).runPending(), isEmpty);
      final paths = [
        WorkspacePath.parse('/home/memory-archive.md'),
        WorkspacePath.parse('/home/trackers/meals.csv'),
      ];
      final original = {
        for (final path in paths)
          path.display: utf8.decode(await a.store.readBytes(_home, path)),
      };
      expect(original[paths.first.display], contains('Short answers'));
      expect(original[paths.last.display], contains('Soup'));
      // The legacy lane delivers A's archived rows before the runtime lane.
      // B must skip them and receive A's actual migrated outputs instead.
      final sources = await (a.db.select(
        a.db.agentMemories,
      )..where((t) => t.syncId.isNotNull())).get();
      for (final row in sources) {
        expect(row.status.name, 'archived');
        await b.db
            .into(b.db.agentMemories)
            .insert(
              row
                  .toCompanion(false)
                  .copyWith(
                    id: const Value.absent(),
                    pendingSync: const Value(false),
                  ),
            );
      }
      expect(await migrator(b).runPending(), isEmpty);
      expect(await b.db.select(b.db.tasks).get(), isEmpty);
      expect(await b.db.select(b.db.workspaceFiles).get(), isEmpty);
      expect(await a.sync.pushPending(), 3);
      expect(await b.sync.pull(), 3);
      final task = await b.db.select(b.db.tasks).getSingle();
      expect(task.title, 'Pay bill');
      expect(task.legacyMemoryUuid, 'legacy-task');
      expect(task.syncId, 'task-sync');
      expect(task.pendingSync, isFalse);
      for (final path in paths) {
        expect(
          utf8.decode(await b.store.readBytes(_home, path)),
          original[path.display],
        );
      }
      final filesBefore = await b.db.select(b.db.workspaceFiles).get();
      final memoryBefore = await DriftMemoryRepository(b.db).loadState();
      expect(await migrator(b).runPending(), isEmpty);
      expect(await b.db.select(b.db.workspaceFiles).get(), filesBefore);
      expect(await b.db.select(b.db.tasks).get(), [task]);
      expect(
        (await DriftMemoryRepository(b.db).loadState()).memoryEntries,
        memoryBefore.memoryEntries,
      );
      expect(await b.sync.pushPending(), 0);
      // A user can remove the archive without the next pass rebuilding it.
      await b.store.delete(_home, paths.first, actor: WorkspaceActor.user);
      expect(await migrator(b).runPending(), isEmpty);
      expect(await b.store.stat(_home, paths.first), isNull);
    },
  );

  test('S1 .29(a) lost ack then a newer edit reaches both devices', () async {
    const item = _TaskItem();
    await item.create(a);
    var committed = false;
    world.adapter.afterUpsert = (table) {
      if (table == 'sync_tasks') committed = true;
    };
    world.adapter.beforeSelect = (table) {
      if (table == 'sync_tasks' && committed) {
        committed = false;
        throw FakeNetworkException('lost ack');
      }
    };
    expect(await a.sync.pushPending(), 0);
    final syncId = await item.syncId(a);
    expect(world.remote(item.entity, syncId)!.revision, 1);
    expect(await item.pending(a), 1);
    world.adapter.afterUpsert = null;
    world.adapter.beforeSelect = null;
    expect(await b.sync.pull(), 1);
    expect(await item.read(b), 'start');
    await item.edit(a, 'later');
    await item.stamp(a, _at(12));
    expect(await a.sync.pushPending(), 1);
    expect(await b.sync.pull(), 1);
    await expectConverged(item, 'later');
    expect(world.remote(item.entity, syncId)!.revision, 2);
    expect(await world.settle(), 0);
  });

  for (final pullFirst in [true, false]) {
    test('S1 .29(b) local-only A edit at T1 loses to B at T2 '
        '(pull first: $pullFirst)', () async {
      const item = _WorkspaceItem();
      await shared(item);
      final syncId = await item.syncId(a);
      await item.edit(a, 'oversized edit');
      // The text editor has its own smaller cap. Seed a real oversized
      // store-owned file, as a binary import or older client can leave here.
      final oversized = Uint8List(25 * 1024 * 1024 + 1);
      final edited = await a.db.select(a.db.workspaceFiles).getSingle();
      await File(
        WorkspaceStoragePaths(a.files).absolute(edited.storagePath),
      ).writeAsBytes(oversized);
      await a.db
          .update(a.db.workspaceFiles)
          .write(
            WorkspaceFilesCompanion(
              sizeBytes: Value(oversized.length),
              contentHash: Value(sha256.convert(oversized).toString()),
            ),
          );
      expect(await a.sync.pushPending(), 0);
      final localOnly = await a.db.select(a.db.workspaceFiles).getSingle();
      expect(localOnly.syncDisposition, 'localOnly');
      expect(localOnly.pendingSync, isFalse);
      expect(localOnly.localRevision, 1);
      expect(world.remote(item.entity, syncId)!.revision, 1);
      await item.edit(a, 'older A edit');
      await item.stamp(a, _at(10));
      await item.edit(b, 'newer B edit');
      await item.stamp(b, _at(11));
      expect(await b.sync.pushPending(), 1);
      expect(world.remote(item.entity, syncId)!.revision, 2);
      if (pullFirst) expect(await a.sync.pull(), 1);
      // Taking B's newer row during push does not upload anything.
      expect(await a.sync.pushPending(), 0);
      await world.settle();
      await expectConverged(item, 'newer B edit');
      expect(world.remote(item.entity, syncId)!.revision, 2);
      final revisions = await a.db.select(a.db.workspaceFileRevisions).get();
      expect(
        revisions.map((row) => row.contentHash),
        contains(_sha('older A edit')),
      );
    });
  }

  test(
    'S1 .29(b) push-only newer oversized A edit stays current after pull',
    () async {
      const item = _WorkspaceItem();
      await shared(item);
      final syncId = await item.syncId(a);
      await item.edit(b, 'older B edit');
      await item.stamp(b, _at(11));
      expect(await b.sync.pushPending(), 1);
      expect(world.remote(item.entity, syncId)!.revision, 2);

      await item.edit(a, 'newer A edit');
      await item.stamp(a, _at(12));
      // Seed store-owned bytes beyond the sync cap, as an import or older
      // client can do; the text editor's smaller cap cannot create this case.
      final oversized = Uint8List(25 * 1024 * 1024 + 1)
        ..fillRange(0, 25 * 1024 * 1024 + 1, 65);
      final hash = sha256.convert(oversized).toString();
      final edited = await a.db.select(a.db.workspaceFiles).getSingle();
      await File(
        WorkspaceStoragePaths(a.files).absolute(edited.storagePath),
      ).writeAsBytes(oversized);
      await a.db
          .update(a.db.workspaceFiles)
          .write(
            WorkspaceFilesCompanion(
              sizeBytes: Value(oversized.length),
              contentHash: Value(hash),
            ),
          );

      // Push-only sync sees B's revision before A has pulled it. A wins by
      // edit time, then the cap prevents uploading A's newer bytes.
      expect(await a.sync.pushPending(), 0);
      final localOnly = await a.db.select(a.db.workspaceFiles).getSingle();
      expect(localOnly.syncDisposition, 'localOnly');
      expect(localOnly.pendingSync, isFalse);
      final pulled = await a.sync.pull();
      final current = await a.db.select(a.db.workspaceFiles).getSingle();
      expect(current.contentHash, hash);
      expect(current.currentRevision, edited.currentRevision);
      expect(current.localRevision, 2);
      expect(current.syncDisposition, 'localOnly');
      expect(current.pendingSync, isFalse);
      final bytes = await a.store.readBytes(
        _home,
        _notes,
        maxBytes: oversized.length,
      );
      expect(bytes.length, oversized.length);
      expect(sha256.convert(bytes).toString(), hash);
      expect(pulled, 0);
      expect(await item.read(b), 'older B edit');
      expect(world.remote(item.entity, syncId)!.revision, 2);
      expect(await world.settle(), 0);
    },
  );

  test('S1 .29(b) a newer edit after local-only still wins', () async {
    const item = _WorkspaceItem();
    await shared(item);
    await item.edit(a, 'too large');
    // Size alone exercises the early cap; the two-device loss test above
    // also covers the full oversized bytes.
    await a.db
        .update(a.db.workspaceFiles)
        .write(
          const WorkspaceFilesCompanion(sizeBytes: Value(26 * 1024 * 1024)),
        );
    expect(await a.sync.pushPending(), 0);
    await item.edit(a, 'newer A edit');
    await item.stamp(a, _at(12));
    await item.edit(b, 'older B edit');
    await item.stamp(b, _at(11));
    expect(await b.sync.pushPending(), 1);
    expect(await a.sync.pull(), 0);
    expect(await a.sync.pushPending(), 1);
    await world.settle();
    await expectConverged(item, 'newer A edit');
    expect(world.remote(item.entity, await item.syncId(a))!.revision, 3);
  });

  test('S1 .29(b) local-only without another local edit can pull B', () async {
    const item = _WorkspaceItem();
    await shared(item);
    await item.edit(a, 'too large');
    await a.db
        .update(a.db.workspaceFiles)
        .write(
          const WorkspaceFilesCompanion(sizeBytes: Value(26 * 1024 * 1024)),
        );
    expect(await a.sync.pushPending(), 0);
    await item.edit(b, 'newer B edit');
    await item.stamp(b, _at(12));
    expect(await b.sync.pushPending(), 1);
    expect(await a.sync.pull(), 1);
    await expectConverged(item, 'newer B edit');
    expect(await world.settle(), 0);
  });

  test(
    'S1 .29(b) a never-uploaded local-only file can queue its first upload',
    () async {
      const item = _WorkspaceItem();
      await item.create(a);
      await a.db
          .update(a.db.workspaceFiles)
          .write(
            const WorkspaceFilesCompanion(sizeBytes: Value(26 * 1024 * 1024)),
          );
      expect(await a.sync.pushPending(), 0);
      final localOnly = await a.db.select(a.db.workspaceFiles).getSingle();
      expect(localOnly.localRevision, 0);
      expect(localOnly.syncDisposition, 'localOnly');
      await item.edit(a, 'small first upload');
      expect(await a.sync.pushPending(), 1);
      expect(await b.sync.pull(), 1);
      await expectConverged(item, 'small first upload');
      expect(world.remote(item.entity, await item.syncId(a))!.revision, 1);
      expect(await world.settle(), 0);
    },
  );

  test('a row an older build queued two revisions ahead goes up', () async {
    const item = _TaskItem();
    await shared(item);
    final syncId = await item.syncId(a);
    // Before lane D every edit bumped the revision, so a twice-edited row
    // sat at confirmed + 2 and no push could ever match it.
    await a.db
        .update(a.db.tasks)
        .write(
          TasksCompanion(
            title: const Value('stuck'),
            updatedAt: Value(_at(12)),
            localRevision: const Value(3),
            pendingSync: const Value(true),
          ),
        );

    expect(await a.sync.pushPending(), 1);
    final row = await a.db.select(a.db.tasks).getSingle();
    expect(row.pendingSync, isFalse);
    expect(row.localRevision, 2);
    expect(world.remote(item.entity, syncId)!.revision, 2);
    expect(await world.settle(), lessThanOrEqualTo(1));
    await expectConverged(item, 'stuck');
  });

  test('the losing device never uploads its workspace bytes', () async {
    const item = _WorkspaceItem();
    await shared(item);
    await item.edit(a, 'alpha');
    await item.stamp(a, _at(11));
    await item.edit(b, 'beta');
    await item.stamp(b, _at(10));
    await a.cycle();
    await b.sync.pushPending();
    await world.settle();

    await expectConverged(item, 'alpha');
    final objects = await world.adapter
        .createPresignedS3BlobStore()
        .listObjectKeys(prefix: '$_userId/');
    // The first upload and the winner's; the loser's bytes stayed home.
    expect(objects, hasLength(2));
    // The loser keeps its own edit as an older revision.
    final loser = await b.db.select(b.db.workspaceFileRevisions).get();
    expect(
      loser.map((revision) => revision.contentHash),
      containsAll([_sha('beta'), _sha('alpha')]),
    );
  });

  test('a winning upload whose row write fails leaves the other device\'s '
      'bytes intact', () async {
    const item = _WorkspaceItem();
    await shared(item);
    await item.edit(a, 'alpha');
    await item.stamp(a, _at(10));
    await item.edit(b, 'beta');
    await item.stamp(b, _at(11));
    await a.cycle();
    var failed = false;
    world.adapter.beforeUpsert = (table) {
      if (table != 'sync_workspace_files' || failed) return;
      failed = true;
      throw StateError('runtime_v2_test_failure');
    };
    // The newer edit uploads its bytes, then its row write fails.
    expect(await b.sync.pushPending(), 0);
    expect(failed, isTrue);

    final third = world.device();
    expect(await third.sync.pull(), 1);
    expect(await item.read(third), 'alpha');
    expect(await world.settle(), lessThanOrEqualTo(2));
    await expectConverged(item, 'beta');
    expect(await item.read(third), 'beta');
  });

  test('an older local edit made while a pulled blob downloads gives way, '
      'and stays as an older revision', () async {
    const item = _WorkspaceItem();
    await shared(item);
    await item.edit(a, 'remote');
    await item.stamp(a, _at(11));
    expect(await a.sync.pushPending(), 1);

    _whileBlobDownloads = () async {
      await item.edit(b, 'local');
      await item.stamp(b, _at(10));
    };
    expect(await b.sync.pull(), 1);

    expect(await item.read(b), 'remote');
    expect(await item.pending(b), 0);
    final revisions = await b.db.select(b.db.workspaceFileRevisions).get();
    expect(
      revisions.map((revision) => revision.contentHash),
      containsAll([_sha('local'), _sha('remote')]),
    );
    expect(await world.settle(), 0);
  });

  test('a skill file that wins lands under a skill deleted by the newer '
      'head edit as the parent-deleted rules say', () async {
    const item = _SkillFileItem();
    await shared(item);
    await item.edit(a, 'alpha');
    await item.stamp(a, _at(10));
    await a.cycle();
    // The second device's head deletion is newer; its file edit is older.
    await item.edit(b, 'beta');
    await b.db
        .update(b.db.agentSkills)
        .write(
          AgentSkillsCompanion(
            isDeleted: const Value(true),
            updatedAt: Value(_at(11)),
          ),
        );
    await b.db
        .update(b.db.agentSkillFiles)
        .write(AgentSkillFilesCompanion(updatedAt: Value(_at(9))));

    await b.cycle();
    expect(await world.settle(), lessThanOrEqualTo(2));
    for (final device in [a, b]) {
      final skill = await device.db.select(device.db.agentSkills).getSingle();
      expect(skill.isDeleted, isTrue);
      expect(await item.pending(device), 0);
      expect(await item.read(device), 'alpha');
    }
    final skill = await b.db.select(b.db.agentSkills).getSingle();
    expect(
      world.remote(SyncEntityType.agentSkill, skill.syncId!)!.isDeleted,
      isTrue,
    );
  });

  group('a project whose server row is still a legacy folder', () {
    const folderSyncId = '00000000-0000-4000-8000-0000000000fd';

    Future<int> legacyProject(DateTime editedAt) async {
      final folderId = await a.db
          .into(a.db.folders)
          .insert(
            FoldersCompanion.insert(
              name: 'Old name',
              syncId: const Value(folderSyncId),
            ),
          );
      return a.db
          .into(a.db.projects)
          .insert(
            ProjectsCompanion.insert(
              name: 'Local name',
              createdAt: Value(_at(1)),
              updatedAt: Value(editedAt),
              legacyFolderId: Value(folderId),
              localRevision: const Value(1),
              pendingSync: const Value(true),
            ),
          );
    }

    // An older build renamed the folder twice; revision 2 is not this
    // device's base.
    Future<void> renamedFolder(DateTime renamedAt) async {
      for (final (revision, name) in [(1, 'Old name'), (2, 'Folder name')]) {
        final cipher = 'v3:folder-$revision';
        _payloads[cipher] = {
          'name': name,
          'icon': null,
          'created_at': _at(1).toIso8601String(),
          'updated_at': renamedAt.toIso8601String(),
        };
        await world.adapter.from('sync_folders').upsert({
          'user_id': _userId,
          'sync_id': folderSyncId,
          'encrypted_data': cipher,
          'nonce': 'nonce',
          'is_deleted': false,
          'revision': revision,
          'base_revision': revision == 1 ? -1 : 1,
          'updated_at': renamedAt.toIso8601String(),
        });
      }
    }

    test('a newer folder rename is adopted and goes up as a project', () async {
      final id = await legacyProject(_at(10));
      await renamedFolder(_at(11));

      expect(await a.sync.pushPending(), 1);
      final project = await (a.db.select(
        a.db.projects,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(project.name, 'Folder name');
      expect(project.pendingSync, isFalse);
      final remote = world.remote(SyncEntityType.folder, folderSyncId)!;
      expect(remote.revision, 3);
      expect(_payloads[remote.encryptedContent]!['kind'], 'project');
      expect(_payloads[remote.encryptedContent]!['name'], 'Folder name');
    });

    test('a newer project edit goes up on top of the folder', () async {
      final id = await legacyProject(_at(12));
      await renamedFolder(_at(11));

      expect(await a.sync.pushPending(), 1);
      final project = await (a.db.select(
        a.db.projects,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(project.name, 'Local name');
      expect(project.pendingSync, isFalse);
      final remote = world.remote(SyncEntityType.folder, folderSyncId)!;
      expect(_payloads[remote.encryptedContent]!['name'], 'Local name');
    });
  });
}
