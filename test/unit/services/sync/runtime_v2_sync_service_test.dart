// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/conversation_child_cleanup.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/agent/runtime/learning/skill_curator.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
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
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_payload.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../agent/runtime/learning/learning_rig.dart';

part 'runtime_v2_stock_identity_fixtures.dart';

class _FakeContext extends Fake implements SyncCiphertextContext {}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  const userId = 'runtime-v2-sync-user';
  const taskId = '00000000-0000-4000-8000-000000000001';
  const fileId = '00000000-0000-4000-8000-000000000002';
  const hash =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  late AppDatabase first;
  late AppDatabase second;
  late FakeSyncServer server;
  late FakeSupabaseAdapter firstAdapter;
  late FakeSupabaseAdapter secondAdapter;
  late MockSyncEncryptionService encryption;
  late RuntimeV2SyncService firstSync;
  late RuntimeV2SyncService secondSync;
  late Directory firstFiles;
  late Directory secondFiles;
  final encryptedPayloads = <String, Map<String, dynamic>>{};
  final encryptedBlobs = <String, Uint8List>{};
  var nextCipher = 0;
  // A payload with this name fails to encrypt, standing in for any row error.
  String? brokenName;
  // Runs while a pulled workspace blob is being decrypted, after the pull
  // has checked the row and before it writes.
  Future<void> Function()? whileBlobDownloads;

  DriftWorkspaceFileStore workspaceStore(AppDatabase db, Directory files) {
    final paths = WorkspaceStoragePaths(files);
    return DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
  }

  _registerStockIdentityFixtures(
    first: () => first,
    second: () => second,
    firstSync: () => firstSync,
    secondSync: () => secondSync,
    adapter: () => firstAdapter,
    encryption: () => encryption,
  );

  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    registerFallbackValue(_FakeContext());
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'v3:fallback', nonce: 'nonce'),
    );
    registerFallbackValue(<String, Object?>{});
    registerFallbackValue(Uint8List(0));
  });

  setUp(() {
    encryptedPayloads.clear();
    encryptedBlobs.clear();
    nextCipher = 0;
    brokenName = null;
    whileBlobDownloads = null;
    first = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated(userId),
    );
    second = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated(userId),
    );
    server = FakeSyncServer.entitled();
    firstAdapter = FakeSupabaseAdapter(server.newClient(userId: userId));
    secondAdapter = firstAdapter;
    encryption = MockSyncEncryptionService();
    when(() => encryption.authorizedWriteFormat).thenReturn(3);
    when(
      () => encryption.encryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final payload = call.positionalArguments.first as Map;
      if (brokenName != null && payload['name'] == brokenName) {
        throw StateError('runtime_v2_test_failure');
      }
      final cipher = 'v3:runtime-v2-${++nextCipher}';
      encryptedPayloads[cipher] = Map<String, dynamic>.from(payload);
      return EncryptedSyncData(encryptedContent: cipher, nonce: 'nonce');
    });
    when(
      () => encryption.decryptJson(any(), context: any(named: 'context')),
    ).thenAnswer((call) async {
      final cipher = (call.positionalArguments.first as EncryptedSyncData)
          .encryptedContent;
      return Map<String, dynamic>.from(encryptedPayloads[cipher]!);
    });
    when(
      () => encryption.encryptAttachmentData(
        any(),
        context: any(named: 'context'),
      ),
    ).thenAnswer((call) async {
      final cipher = 'v3:blob-${++nextCipher}';
      encryptedBlobs[cipher] = Uint8List.fromList(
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
      final cipher = (call.positionalArguments.first as EncryptedSyncData)
          .encryptedContent;
      final hook = whileBlobDownloads;
      whileBlobDownloads = null;
      await hook?.call();
      return encryptedBlobs[cipher]!;
    });
    firstFiles = Directory('build/runtime-v2-sync-test/first');
    secondFiles = Directory('build/runtime-v2-sync-test/second');
    firstSync = RuntimeV2SyncService(
      db: first,
      encryption: encryption,
      supabase: firstAdapter,
      ownershipGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(userId),
        currentSupabaseUserId: () => userId,
      ),
      cursors: CursorManager(first),
      storedResetGeneration: () async => 0,
      blobStore: firstAdapter.createPresignedS3BlobStore(),
      workspaceStorage: WorkspaceStoragePaths(firstFiles),
    );
    secondSync = RuntimeV2SyncService(
      db: second,
      encryption: encryption,
      supabase: secondAdapter,
      ownershipGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(userId),
        currentSupabaseUserId: () => userId,
      ),
      cursors: CursorManager(second),
      storedResetGeneration: () async => 0,
      blobStore: secondAdapter.createPresignedS3BlobStore(),
      workspaceStorage: WorkspaceStoragePaths(secondFiles),
    );
  });

  tearDown(() async {
    await first.close();
    await second.close();
    await (firstAdapter.auth as dynamic).dispose();
    final files = Directory('build/runtime-v2-sync-test');
    if (await files.exists()) await files.delete(recursive: true);
  });

  test(
    'old curator undo conflicts after a synced archive and restore',
    () async {
      final deviceA = await LearningRig.create(db: first);
      await deviceA.seedSkill('idle-skill');
      final now = DateTime.now().toUtc();
      await first
          .update(first.agentSkills)
          .write(
            AgentSkillsCompanion(
              useCount: const Value(1),
              lastUsedAt: Value(now.subtract(const Duration(days: 15))),
            ),
          );
      deviceA.schedule.last = now.subtract(curatorInterval);
      await deviceA.coordinator.maybeRunCurator(now: now);
      final receipt =
          (await deviceA.coordinator.watchCuratorReceipts().first).single;
      final action = receipt.actions.single;
      expect(action.kind.name, 'skillMarkedStale');
      final originalVersion = action.versionNumber!;

      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      final deviceB = DriftSkillRepository(second);
      await deviceB.refresh();
      expect(deviceB.getPackage('idle-skill')!.state, SkillState.stale);
      // The other device archives, then undoes its archive through the same
      // state setter used by the UI. A sees only the final, stale publication.
      await deviceB.setState('idle-skill', SkillState.archived);
      await deviceB.setState('idle-skill', SkillState.stale);
      expect(await secondSync.pushPending(), 1);
      expect(await firstSync.pull(), 1);
      expect(await firstSync.pull(), 0, reason: 'replay is not another edit');
      final head = await first.select(first.agentSkills).getSingle();
      expect(head.state, 'stale');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await expectLater(
        deviceA.coordinator.undo(receipt, action),
        throwsA(
          isA<LearningActionException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.agentLearningUndoConflict,
          ),
        ),
      );
      expect(head.currentVersion, originalVersion + 1);
      expect(
        (await first.select(first.agentSkills).getSingle()).state,
        'stale',
      );
      expect(
        (await deviceA.coordinator.watchCuratorReceipts().first).single.actions,
        hasLength(1),
        reason: 'conflict must not resolve the old receipt',
      );
      expect(logs.join('\n'), contains('agent.runtime_learning_undo.blocked'));
      expect(
        logs.join('\n'),
        contains('errorCode=agent_learning_undo_conflict'),
      );
    },
  );

  test(
    '300 new rows across all runtime types require 900 metadata RTTs',
    () async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      for (var i = 0; i < 60; i++) {
        await first
            .into(first.projects)
            .insert(
              ProjectsCompanion.insert(
                name: 'project-$i',
                pendingSync: const Value(true),
              ),
            );
        final skill = await first
            .into(first.agentSkills)
            .insert(
              AgentSkillsCompanion.insert(
                name: 'skill-$i',
                description: 'Fixture',
                frontmatterJson: '{}',
                body: 'Fixture',
                provenance: 'user',
                contentHash: hash,
                createdBy: 'user',
                updatedBy: 'user',
                pendingSync: const Value(true),
              ),
            );
        await first
            .into(first.agentSkillFiles)
            .insert(
              AgentSkillFilesCompanion.insert(
                skillId: skill,
                path: 'references/fixture.txt',
                kind: 'references',
                content: 'Fixture',
                sizeBytes: 7,
                contentHash: hash,
                pendingSync: const Value(true),
              ),
            );
        final uuid = '90000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
        await first
            .into(first.tasks)
            .insert(
              TasksCompanion.insert(
                taskUuid: uuid,
                title: 'task-$i',
                pendingSync: const Value(true),
              ),
            );
        final locator = await WorkspaceStoragePaths(
          firstFiles,
        ).writeAtomic(uuid, 1, bytes);
        await first
            .into(first.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: uuid,
                scope: 'home',
                path: 'fixture-$i.txt',
                name: 'fixture-$i.txt',
                kind: 'document',
                sizeBytes: bytes.length,
                storagePath: locator,
                contentHash: Value(sha256.convert(bytes).toString()),
                origin: 'user',
                pendingSync: const Value(true),
                syncDisposition: const Value('eligible'),
              ),
            );
      }
      final reads = <String, int>{};
      final writes = <String, int>{};
      var simulated = Duration.zero;
      const tables = {
        'sync_folders',
        'sync_agent_skills',
        'sync_agent_skill_files',
        'sync_tasks',
        'sync_workspace_files',
      };
      // The shared-clock experiment in runtime_v2_first_sync_latency_test.dart
      // models response latency. This production witness checks its 3-RTT/row
      // assumption against all five live row types, including workspace blobs.
      Future<void> response(String table, Map<String, int> counts) async {
        if (!tables.contains(table)) return;
        counts.update(table, (value) => value + 1, ifAbsent: () => 1);
        simulated += const Duration(milliseconds: 100);
      }

      firstAdapter.beforeSelect = (table) => response(table, reads);
      firstAdapter.beforeUpsert = (table) => response(table, writes);
      expect(await firstSync.pushPending(), 300);
      expect(reads, {for (final table in tables) table: 120});
      expect(writes, {for (final table in tables) table: 60});
      expect(simulated, const Duration(seconds: 90));
      // No retries, no hidden row left behind after the measured first sync.
      expect(await firstSync.pushPending(), 0);
      expect(simulated, const Duration(seconds: 90));
    },
  );

  group('workspace orphan resolution', () {
    Future<void> seed({
      required String scope,
      String? parent,
      String? attachment,
    }) async {
      encryptedPayloads['v3:orphan-fixture'] = {
        'scope': scope,
        'scope_sync_id': parent,
        'attachment_sync_id': attachment,
        'path': 'private.md',
        'name': 'private.md',
      };
      await firstAdapter.from('sync_workspace_files').upsert({
        'user_id': userId,
        'sync_id': 'workspace-orphan',
        'encrypted_data': 'v3:orphan-fixture',
        'nonce': 'nonce',
        'revision': 1,
        'is_deleted': false,
      });
    }

    for (final scope in ['chat', 'project', 'attachment']) {
      test(
        'confirmed missing $scope parent advances only local cursor',
        () async {
          await seed(
            scope: scope == 'attachment' ? 'home' : scope,
            parent: scope == 'attachment' ? null : 'absent-parent',
            attachment: scope == 'attachment' ? 'absent-attachment' : null,
          );
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final horizon = await secondSync.capturePullHorizon();
          final result = await secondSync.pullPhase(
            RuntimeV2SyncPhase.dependents,
            horizon,
          );
          expect(result.deferredCount, 0);
          expect(result.failedCount, 0);
          expect(result.quarantined, isEmpty);
          expect(
            (await CursorManager(second).getCursor('workspace_file')).changeSeq,
            horizon,
          );
          expect(await second.select(second.workspaceFiles).get(), isEmpty);
          final remote = await firstAdapter
              .from('sync_workspace_files')
              .select();
          expect(remote.single['is_deleted'], isFalse);
          expect(
            lines.any(
              (line) =>
                  line.contains('event=sync.parent_resolution.degraded') &&
                  line.contains('reason=parent_absent_remote') &&
                  line.contains('disposition=skip_local_pull'),
            ),
            isTrue,
          );
          expect(lines.join(), isNot(contains('private.md')));
          final again = await secondSync.pullPhase(
            RuntimeV2SyncPhase.dependents,
            horizon,
          );
          expect(again.deferredCount, 0);
        },
      );
    }

    for (final tombstoned in [false, true]) {
      test(
        'remote chat parent deleted=$tombstoned is classified without parsing it',
        () async {
          await firstAdapter.from('sync_conversations').upsert({
            'user_id': userId,
            'sync_id': 'scope-parent',
            'encrypted_data': 'unparseable-private-payload',
            'nonce': 'nonce',
            'revision': 1,
            'is_deleted': false,
          });
          if (tombstoned) {
            await firstAdapter.from('sync_conversations').upsert({
              'user_id': userId,
              'sync_id': 'scope-parent',
              'encrypted_data': 'unparseable-private-payload',
              'nonce': 'nonce',
              'revision': 2,
              'base_revision': 1,
              'is_deleted': true,
            });
          }
          await seed(scope: 'chat', parent: 'scope-parent');
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final horizon = await secondSync.capturePullHorizon();
          final result = await secondSync.pullPhase(
            RuntimeV2SyncPhase.dependents,
            horizon,
          );
          expect(result.deferredCount, tombstoned ? 0 : 1);
          expect(result.failedCount, 0);
          expect(
            lines.any(
              (line) => line.contains(
                tombstoned
                    ? 'reason=parent_tombstoned'
                    : 'reason=deferred_parent',
              ),
            ),
            isTrue,
          );
          final cursor = await CursorManager(
            second,
          ).getCursor('workspace_file');
          expect(cursor.changeSeq, tombstoned ? horizon : horizon - BigInt.one);
          expect(
            (await firstAdapter.from('sync_workspace_files').select())
                .single['is_deleted'],
            isFalse,
          );
        },
      );
    }

    for (final identity in [null, '']) {
      test(
        'malformed parent identity is quarantined, not skipped: $identity',
        () async {
          await seed(scope: 'chat', parent: identity);
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final horizon = await secondSync.capturePullHorizon();
          final result = await secondSync.pullPhase(
            RuntimeV2SyncPhase.dependents,
            horizon,
          );
          expect(result.failedCount, 1);
          expect(result.deferredCount, 0);
          expect(result.quarantined, hasLength(1));
          expect(
            (await CursorManager(second).getCursor('workspace_file')).changeSeq,
            horizon - BigInt.one,
          );
          expect(
            lines.any(
              (line) =>
                  line.contains('event=sync.pull.degraded') &&
                  line.contains('reason=runtime_apply_failed') &&
                  line.contains('errorCode=sync_pull_outcome_unknown'),
            ),
            isTrue,
          );
          expect(
            lines.any((line) => line.contains('disposition=skip_local_pull')),
            isFalse,
          );
        },
      );
    }

    test(
      'parent probe transport failure keeps the child and logs its failure',
      () async {
        await seed(scope: 'chat', parent: 'unavailable-parent');
        firstAdapter.beforeSelect = (table) {
          if (table == 'sync_conversations') {
            throw StateError('probe_unavailable');
          }
        };
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final horizon = await secondSync.capturePullHorizon();
        final result = await secondSync.pullPhase(
          RuntimeV2SyncPhase.dependents,
          horizon,
        );
        expect(result.failedCount, 1);
        expect(result.quarantined, hasLength(1));
        expect(
          (await CursorManager(second).getCursor('workspace_file')).changeSeq,
          horizon - BigInt.one,
        );
        expect(
          lines.any(
            (line) =>
                line.contains('event=sync.pull.degraded') &&
                line.contains('errorCode=sync_pull_outcome_unknown') &&
                line.contains('reason=runtime_apply_failed'),
          ),
          isTrue,
        );
      },
    );
  });

  test('project uses folder channel and pulls with description', () async {
    await first
        .into(first.projects)
        .insert(
          ProjectsCompanion.insert(
            name: 'Notes',
            description: const Value('A place for ideas'),
            pendingSync: const Value(true),
          ),
        );

    expect(await firstSync.pushPending(), 1);
    final remote = server.findRow(
      userId: userId,
      type: SyncEntityType.folder,
      syncId: (await first.select(first.projects).getSingle()).syncId!,
    );
    expect(encryptedPayloads[remote!.encryptedContent]!['kind'], 'project');
    final folderId = await second
        .into(second.folders)
        .insert(
          FoldersCompanion.insert(name: 'Notes', syncId: Value(remote.syncId)),
        );
    final otherProjectId = await second
        .into(second.projects)
        .insert(ProjectsCompanion.insert(name: 'Other'));
    final unlinkedId = await second
        .into(second.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Unlinked',
            folderId: Value(folderId),
          ),
        );
    final linkedId = await second
        .into(second.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Already linked',
            folderId: Value(folderId),
            projectId: Value(otherProjectId),
          ),
        );
    expect(await secondSync.pull(), 1);
    final projects = await second.select(second.projects).get();
    final received = projects.singleWhere(
      (project) => project.syncId == remote.syncId,
    );
    expect(received.description, 'A place for ideas');
    expect(
      (await (second.select(
        second.conversations,
      )..where((t) => t.id.equals(unlinkedId))).getSingle()).projectId,
      received.id,
    );
    expect(
      (await (second.select(
        second.conversations,
      )..where((t) => t.id.equals(linkedId))).getSingle()).projectId,
      otherProjectId,
    );
    final newlyLinkedConversation = await (second.select(
      second.conversations,
    )..where((t) => t.id.equals(unlinkedId))).getSingle();
    expect(
      await secondSync.folderSyncIdForConversation(newlyLinkedConversation),
      remote.syncId,
    );
    final waitingConversation = await (second.select(
      second.conversations,
    )..where((t) => t.id.equals(linkedId))).getSingle();
    await expectLater(
      secondSync.folderSyncIdForConversation(waitingConversation),
      throwsStateError,
    );
    expect(await secondSync.pull(), 0);
  });

  test('skill head arrives before its support file', () async {
    final skillId = await first
        .into(first.agentSkills)
        .insert(
          AgentSkillsCompanion.insert(
            name: 'notes',
            description: 'Keep notes',
            frontmatterJson: '{}',
            body: 'Use notes.',
            provenance: 'user',
            contentHash: hash,
            createdBy: 'user',
            updatedBy: 'user',
            localRevision: const Value(1),
            pendingSync: const Value(true),
          ),
        );
    await first
        .into(first.agentSkillFiles)
        .insert(
          AgentSkillFilesCompanion.insert(
            skillId: skillId,
            path: 'references/example.txt',
            kind: 'references',
            content: 'Example',
            sizeBytes: 7,
            contentHash: hash,
            localRevision: const Value(1),
            pendingSync: const Value(true),
          ),
        );
    final order = <String>[];
    firstAdapter.beforeUpsert = order.add;

    expect(await firstSync.pushPending(), 2);
    expect(order, ['sync_agent_skills', 'sync_agent_skill_files']);
    expect(await secondSync.pull(), 2);
    final receivedSkill = await second.select(second.agentSkills).getSingle();
    final receivedFile = await second
        .select(second.agentSkillFiles)
        .getSingle();
    expect(receivedFile.skillId, receivedSkill.id);
    expect(receivedFile.content, 'Example');
  });

  test('task round trip keeps reminder time but not notification ID', () async {
    final reminder = DateTime.utc(2026, 10, 5);
    final id = await first
        .into(first.tasks)
        .insert(
          TasksCompanion.insert(
            taskUuid: taskId,
            title: 'Call home',
            remindAt: Value(reminder),
            reminderNotificationId: const Value(123),
            pendingSync: const Value(true),
          ),
        );

    expect(await firstSync.pushPending(), 1);
    final remote = server.findRow(
      userId: userId,
      type: SyncEntityType.task,
      syncId: taskId,
    );
    expect(
      encryptedPayloads[remote!.encryptedContent]!.containsKey(
        'reminder_notification_id',
      ),
      isFalse,
    );
    expect(await secondSync.pull(), 1);
    final received = await second.select(second.tasks).getSingle();
    expect(received.remindAt?.toUtc(), reminder);
    expect(received.reminderNotificationId, isNull);

    await (first.update(first.tasks)..where((t) => t.id.equals(id))).write(
      const TasksCompanion(
        isDeleted: Value(true),
        pendingSync: Value(true),
        localRevision: Value(2),
      ),
    );
    expect(await firstSync.pushPending(), 1);
    expect(await secondSync.pull(), 1);
    expect((await second.select(second.tasks).getSingle()).isDeleted, isTrue);
  });

  test(
    'a newer remote edit replaces an older pending local task edit',
    () async {
      await first
          .into(first.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: taskId,
              title: 'Original',
              pendingSync: const Value(true),
            ),
          );
      await firstSync.pushPending();
      await secondSync.pull();
      await (second.update(
        second.tasks,
      )..where((t) => t.taskUuid.equals(taskId))).write(
        TasksCompanion(
          title: const Value('Local'),
          updatedAt: Value(DateTime.utc(2026, 9, 29, 10)),
          pendingSync: const Value(true),
          localRevision: const Value(2),
        ),
      );
      await (first.update(
        first.tasks,
      )..where((t) => t.taskUuid.equals(taskId))).write(
        TasksCompanion(
          title: const Value('Remote'),
          updatedAt: Value(DateTime.utc(2026, 9, 29, 11)),
          pendingSync: const Value(true),
          localRevision: const Value(2),
        ),
      );
      expect(await firstSync.pushPending(), 1);

      expect(await secondSync.pull(), 1);
      final row = await second.select(second.tasks).getSingle();
      expect(row.title, 'Remote');
      expect(row.pendingSync, isFalse);
      expect(await secondSync.pushPending(), 0);
    },
  );

  test('missing bytes require explicit repair before renewed upload', () async {
    final store = workspaceStore(first, firstFiles);
    const home = WorkspaceScopeBinding();
    final path = WorkspacePath.parse('/home/repair.md');
    await store.writeText(
      home,
      path,
      'Lost current fixture',
      actor: WorkspaceActor.user,
    );
    final row = await first.select(first.workspaceFiles).getSingle();
    final current = File(
      WorkspaceStoragePaths(firstFiles).absolute(row.storagePath),
    );
    await current.delete();
    final firstOutcome = await firstSync.pushPhase(
      RuntimeV2SyncPhase.dependents,
    );
    expect(firstOutcome.changedCount, 0);
    final missing = await first.select(first.workspaceFiles).getSingle();
    expect(missing.syncDisposition, 'repairRequired');
    expect(missing.pendingSync, isTrue);
    expect(missing.storagePath, row.storagePath);
    expect(missing.contentHash, row.contentHash);
    // A locator merely reappearing is not an explicit content/admission repair.
    await current.writeAsBytes(utf8.encode('Lost current fixture'));
    final stillHeld = await firstSync.pushPhase(RuntimeV2SyncPhase.dependents);
    expect(stillHeld.changedCount, 0);
    expect(
      (await first.select(first.workspaceFiles).getSingle()).syncDisposition,
      'repairRequired',
    );
    await store.writeText(
      home,
      path,
      'Explicit replacement',
      actor: WorkspaceActor.user,
    );
    expect(
      (await first.select(first.workspaceFiles).getSingle()).syncDisposition,
      'eligible',
    );
    expect(
      (await firstSync.pushPhase(RuntimeV2SyncPhase.dependents)).changedCount,
      1,
    );
    expect(
      (await first.select(first.workspaceFiles).getSingle()).syncDisposition,
      'acknowledged',
    );
    expect(await secondSync.pull(), 1);
    expect(
      utf8.decode(
        await workspaceStore(second, secondFiles).readBytes(home, path),
      ),
      'Explicit replacement',
    );
  });

  test('workspace current blob round trips without revision history', () async {
    final bytes = Uint8List.fromList('hello'.codeUnits);
    final storage = WorkspaceStoragePaths(firstFiles);
    final locator = await storage.writeAtomic(fileId, 1, bytes);
    await first
        .into(first.workspaceFiles)
        .insert(
          WorkspaceFilesCompanion.insert(
            fileUuid: fileId,
            scope: 'home',
            path: 'notes.txt',
            name: 'notes.txt',
            kind: 'document',
            sizeBytes: bytes.length,
            storagePath: locator,
            contentHash: Value(sha256.convert(bytes).toString()),
            origin: 'user',
            pendingSync: const Value(true),
          ),
        );

    expect(await firstSync.pushPending(), 1);
    final committed = await firstAdapter
        .from('sync_workspace_files')
        .select('blob_path')
        .eq('user_id', userId);
    expect(
      committed.single['blob_path'],
      startsWith('$userId/.sync-generation/0/'),
      reason: 'committed bytes must belong to the locally adopted generation',
    );
    expect(await secondSync.pull(), 1);
    final received = await second.select(second.workspaceFiles).getSingle();
    expect(received.path, 'notes.txt');
    expect(
      await File(
        WorkspaceStoragePaths(secondFiles).absolute(received.storagePath),
      ).readAsString(),
      'hello',
    );
    expect(
      await second.select(second.workspaceFileRevisions).get(),
      hasLength(1),
    );
  });

  test(
    'cipher migration moves a workspace blob before advancing its row',
    () async {
      const syncId = 'cipher-migration-file';
      const oldPath = '$userId/workspace/$syncId/1/v2/file.bin';
      const newPath = '$userId/workspace/$syncId/1/v3/file.bin';
      final blobStore = firstAdapter.createPresignedS3BlobStore();
      final plaintext = Uint8List.fromList('workspace bytes'.codeUnits);
      encryptedBlobs['v2:old-blob'] = plaintext;
      encryptedPayloads['v2:old-metadata'] = {'path': 'notes.txt'};
      final oldWire = Uint8List(12 + 'v2:old-blob'.length)
        ..setRange(12, 12 + 'v2:old-blob'.length, 'v2:old-blob'.codeUnits);
      await blobStore.putObject(oldPath, oldWire);
      await blobStore.putObject(
        '$userId/workspace/orphan/1/v2/file.bin',
        oldWire,
      );
      await firstAdapter.from('sync_workspace_files').upsert({
        'user_id': userId,
        'sync_id': syncId,
        'encrypted_data': 'v2:old-metadata',
        'nonce': 'nonce',
        'blob_path': oldPath,
        'is_deleted': false,
        'revision': 1,
        'base_revision': -1,
        'updated_at': DateTime.utc(2026, 9, 28).toIso8601String(),
      });
      when(() => encryption.authorizedWriteFormat).thenReturn(3);
      when(() => encryption.isCurrentCiphertext(any())).thenAnswer(
        (call) => (call.positionalArguments.first as EncryptedSyncData)
            .encryptedContent
            .startsWith('v3:'),
      );

      await firstSync.migrateWorkspaceCiphertext();

      final rows = await firstAdapter
          .from('sync_workspace_files')
          .select('sync_id,encrypted_data,blob_path,revision')
          .eq('user_id', userId);
      expect(rows.single['encrypted_data'], startsWith('v3:'));
      final physicalPath = rows.single['blob_path'] as String;
      expect(physicalPath, startsWith('$userId/.sync-generation/0/'));
      expect(physicalPath, endsWith('/workspace/$syncId/1/v3/file.bin'));
      expect(rows.single['revision'], 1);
      expect(await blobStore.listObjectKeys(prefix: oldPath), isEmpty);
      expect(
        await blobStore.listObjectKeys(prefix: '$userId/workspace/orphan/'),
        isEmpty,
      );
      final newWire = await blobStore.getObject(physicalPath);
      expect(
        encryptedBlobs[String.fromCharCodes(newWire.sublist(12))],
        plaintext,
      );
      // A legacy writer's path claim is insufficient to prove the ciphertext.
      await blobStore.putObject(newPath, oldWire);
      await firstAdapter
          .from('sync_workspace_files')
          .update({'blob_path': newPath, 'base_revision': 1, 'revision': 2})
          .eq('sync_id', syncId);
      await expectLater(
        firstSync.migrateWorkspaceCiphertext(),
        throwsStateError,
      );
    },
  );

  group('the memory archive keeps no history', () {
    const home = WorkspaceScopeBinding();
    final archive = WorkspacePath.parse('/home/memory-archive.md');
    final notes = WorkspacePath.parse('/home/notes.md');
    late DriftWorkspaceFileStore mine;
    late RemoteBlobStore cloud;

    setUp(() {
      mine = workspaceStore(first, firstFiles);
      cloud = firstAdapter.createPresignedS3BlobStore();
    });

    Future<void> write(WorkspacePath path, String text) async {
      final entry = await mine.stat(home, path);
      await mine.writeText(
        home,
        path,
        text,
        actor: WorkspaceActor.user,
        expectedRevision: entry?.revision,
      );
    }

    Future<List<String>> cloudKeys() =>
        cloud.listObjectKeys(prefix: '$userId/');

    /// Every blob a device keeps for any workspace file, as text.
    Future<List<String>> blobsOn(Directory root) async => [
      if (await root.exists())
        for (final entity in root.listSync(recursive: true))
          if (entity is File) await entity.readAsString(),
    ];

    test(
      'sz6vg proof a rolled-back archive apply holds the pull cursor',
      () async {
        const originalText = 'original archive';
        const replacementText = 'replacement archive';
        await write(archive, originalText);
        expect(await firstSync.pushPending(), 1);
        expect(await secondSync.pull(), 1);
        final original = await second.select(second.workspaceFiles).getSingle();
        final cursors = CursorManager(second);
        final originalSeq = (await cursors.getCursor(
          'workspace_file',
        )).changeSeq!;

        // Leave a gap so the failed pull must write a new safe cursor.
        server.forceChangeHead(userId: userId, head: originalSeq.toInt() + 1);
        await write(archive, replacementText);
        expect(await firstSync.pushPending(), 1);
        final horizon = await secondSync.capturePullHorizon();
        final remote =
            (await firstAdapter
                    .from('sync_workspace_files')
                    .select('sync_id,change_seq')
                    .eq('user_id', userId)
                    .lte('change_seq', horizon.toString()))
                .single;
        final replacementSeq = BigInt.parse('${remote['change_seq']}');
        final replacementRevision = original.currentRevision + 1;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        // The revision insert follows the current-row update in the same transaction.
        await second.customStatement('''
        CREATE TRIGGER reject_archive_replacement
        BEFORE INSERT ON workspace_file_revisions
        WHEN NEW.file_id = ${original.id}
          AND NEW.revision_number = $replacementRevision
        BEGIN
          SELECT RAISE(ROLLBACK, 'archive replacement rejected');
        END
      ''');
        final failed = await secondSync.pullPhase(
          RuntimeV2SyncPhase.dependents,
          horizon,
        );
        expect(failed.changedCount, 0);
        expect(failed.failedCount, 1);
        final quarantine = failed.quarantined.single;
        expect(quarantine.entityType, 'workspace_file');
        expect(quarantine.step, 'runtime_apply');
        expect(
          lines.any(
            (line) =>
                line.contains('event=sync.pull.degraded') &&
                line.contains('reason=runtime_apply_failed'),
          ),
          isTrue,
        );
        final retained = await second.select(second.workspaceFiles).getSingle();
        expect(retained.currentRevision, original.currentRevision);
        expect(retained.extractedText == originalText, isTrue);
        final secondPaths = WorkspaceStoragePaths(secondFiles);
        final retainedBlob = File(secondPaths.absolute(retained.storagePath));
        expect(await retainedBlob.readAsString() == originalText, isTrue);
        final heldSeq = (await cursors.getCursor('workspace_file')).changeSeq;
        expect(heldSeq, greaterThan(originalSeq));
        expect(heldSeq, replacementSeq - BigInt.one);

        await second.customStatement('DROP TRIGGER reject_archive_replacement');
        expect(await secondSync.pull(), 1);
        final replaced = await second.select(second.workspaceFiles).getSingle();
        expect(replaced.currentRevision, replacementRevision);
        expect(replaced.extractedText == replacementText, isTrue);
        final replacedBlob = File(secondPaths.absolute(replaced.storagePath));
        expect(await replacedBlob.readAsString() == replacementText, isTrue);
        expect(
          (await cursors.getCursor('workspace_file')).changeSeq,
          replacementSeq,
        );
      },
    );

    test('an edit leaves one copy in the cloud and one on a device that '
        'pulls it', () async {
      await write(archive, '### Coffee\nBlack.\n\n### Hosting\nHetzner.\n');
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);

      await write(archive, '### Coffee\nBlack.\n');
      await mine.forgetOlderRevisions(home, archive);
      expect(await firstSync.pushPending(), 1);

      final row =
          (await firstAdapter
                  .from('sync_workspace_files')
                  .select('blob_path')
                  .eq('user_id', userId))
              .single;
      expect(await cloudKeys(), [row['blob_path']]);
      expect(await secondSync.pull(), 1);
      final file = await second.select(second.workspaceFiles).getSingle();
      final revisions = await second
          .select(second.workspaceFileRevisions)
          .get();
      expect(revisions.single.revisionNumber, file.currentRevision);
      final kept = await blobsOn(secondFiles);
      expect(kept, ['### Coffee\nBlack.\n']);
      expect((await blobsOn(firstFiles)).join(), isNot(contains('Hetzner')));
    });

    test('a deletion removes every copy in the cloud and on a device that '
        'pulls it', () async {
      await write(archive, '### Hosting\nHetzner.\n');
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);

      // What deleting every old memory does to the file.
      await write(archive, '');
      await mine.delete(home, archive, actor: WorkspaceActor.user);
      await mine.forgetOlderRevisions(home, archive);
      expect(await firstSync.pushPending(), 1);

      expect(await cloudKeys(), isEmpty);
      expect(await secondSync.pull(), 1);
      final file = await second.select(second.workspaceFiles).getSingle();
      expect(file.isDeleted, isTrue);
      expect(file.extractedText, isNull);
      expect(await second.select(second.workspaceFileRevisions).get(), isEmpty);
      expect((await blobsOn(secondFiles)).join(), isNot(contains('Hetzner')));
      expect((await blobsOn(firstFiles)).join(), isNot(contains('Hetzner')));
    });

    test('an ordinary file keeps its history', () async {
      await write(notes, 'first');
      expect(await firstSync.pushPending(), 1);
      await write(notes, 'second');
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);

      expect(await cloudKeys(), hasLength(2));
      expect(await mine.revisions(home, notes), hasLength(2));
      expect(secondSync.remoteCleanupPendingCount, 0);
      expect(
        await secondSync.refreshRemoteCleanupPendingCount(),
        0,
        reason: 'intentional published history is not cleanup debt',
      );
      await (cloud as GenerationRemoteBlobStore).putGenerationObject(
        '$userId/workspace/orphan/1/v3/file.bin',
        Uint8List(4),
        resetGeneration: 0,
      );
      expect(
        await secondSync.refreshRemoteCleanupPendingCount(),
        1,
        reason: 'unknown unpublished upload debt survives a fresh service',
      );
    });
  });

  group('one pending row cannot hold the push', () {
    Future<int> insertSkill(String name) => first
        .into(first.agentSkills)
        .insert(
          AgentSkillsCompanion.insert(
            name: name,
            description: 'Skill',
            frontmatterJson: '{}',
            body: 'Body',
            provenance: 'user',
            contentHash: hash,
            createdBy: 'user',
            updatedBy: 'user',
            localRevision: const Value(1),
            pendingSync: const Value(true),
          ),
        );
    Future<void> insertSkillFile(int skillId) => first
        .into(first.agentSkillFiles)
        .insert(
          AgentSkillFilesCompanion.insert(
            skillId: skillId,
            path: 'references/a.txt',
            kind: 'references',
            content: 'A',
            sizeBytes: 1,
            contentHash: hash,
            localRevision: const Value(1),
            pendingSync: const Value(true),
          ),
        );

    test('a failing row is left pending and the rows after it still '
        'push', () async {
      brokenName = 'broken';
      final broken = await insertSkill('broken');
      final fine = await insertSkill('fine');
      await insertSkillFile(broken);
      await insertSkillFile(fine);
      await first
          .into(first.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: taskId,
              title: 'Later type',
              pendingSync: const Value(true),
            ),
          );

      // The fine skill, its file and the task; the broken skill's file waits
      // for its parent, which the server has never seen.
      expect(await firstSync.pushPending(), 3);
      final skills = await first.select(first.agentSkills).get();
      expect(
        {for (final skill in skills) skill.name: skill.pendingSync},
        {'broken': true, 'fine': false},
      );
      final files = await first.select(first.agentSkillFiles).get();
      expect(
        {for (final file in files) file.skillId: file.pendingSync},
        {broken: true, fine: false},
      );
      expect((await first.select(first.tasks).getSingle()).pendingSync, false);

      brokenName = null;
      expect(await firstSync.pushPending(), 2);
      expect(await secondSync.pull(), 5);
      expect(await second.select(second.agentSkillFiles).get(), hasLength(2));
    });

    test('a parent already on the server does not hold its children while '
        'its own edit fails', () async {
      final projectId = await first
          .into(first.projects)
          .insert(
            ProjectsCompanion.insert(
              name: 'Shared',
              pendingSync: const Value(true),
            ),
          );
      expect(await firstSync.pushPending(), 1);
      brokenName = 'Mine';
      await (first.update(
        first.projects,
      )..where((t) => t.id.equals(projectId))).write(
        const ProjectsCompanion(
          name: Value('Mine'),
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      final bytes = Uint8List.fromList('plan'.codeUnits);
      await first
          .into(first.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: fileId,
              scope: 'project',
              projectId: Value(projectId),
              path: 'plan.md',
              name: 'plan.md',
              kind: 'document',
              sizeBytes: bytes.length,
              storagePath: await WorkspaceStoragePaths(
                firstFiles,
              ).writeAtomic(fileId, 1, bytes),
              contentHash: Value(sha256.convert(bytes).toString()),
              origin: 'agent',
              pendingSync: const Value(true),
            ),
          );

      expect(await firstSync.pushPending(), 1);
      expect(
        (await first.select(first.projects).getSingle()).pendingSync,
        true,
      );
      expect(
        (await first.select(first.workspaceFiles).getSingle()).pendingSync,
        false,
      );
    });

    group('v58 pointer rows', () {
      late Directory runDir;
      var legacyId = 0;

      setUp(() async {
        final originalPaths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(
          p.join(Directory('build/runtime-v2-sync-test').absolute.path, 'app'),
        );
        AppDirectories.clearCache();
        addTearDown(() {
          PathProviderPlatform.instance = originalPaths;
          AppDirectories.clearCache();
        });
        runDir = await AppDirectories.getAgentWorkspaceDirectory(
          'run-1',
          identity: first.localDataIdentity,
        );
      });

      Future<int> insertPointer(
        String uuid,
        String name,
        File source, {
        int? sizeBytes,
        String? contentHash,
      }) async => first
          .into(first.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: uuid,
              scope: 'home',
              path: name,
              name: name,
              kind: 'document',
              sizeBytes: sizeBytes ?? source.lengthSync(),
              storagePath: source.path,
              contentHash: Value(
                contentHash ??
                    sha256.convert(source.readAsBytesSync()).toString(),
              ),
              origin: 'agent',
              legacyAgentWorkspaceFileId: Value(++legacyId),
              pendingSync: const Value(true),
            ),
          );

      test('a pending run-file pointer adopts its bytes and uploads', () async {
        final source = File(p.join(runDir.path, 'old.txt'))
          ..writeAsStringSync('old run bytes');
        final id = await insertPointer(fileId, 'old.txt', source);

        expect(await firstSync.pushPending(), 1);
        final pushed = await (first.select(
          first.workspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(pushed.pendingSync, isFalse);
        expect(p.isAbsolute(pushed.storagePath), isFalse);
        expect(
          await File(
            WorkspaceStoragePaths(firstFiles).absolute(pushed.storagePath),
          ).readAsString(),
          'old run bytes',
        );
        expect(await secondSync.pull(), 1);
        final received = await second.select(second.workspaceFiles).getSingle();
        expect(
          await File(
            WorkspaceStoragePaths(secondFiles).absolute(received.storagePath),
          ).readAsString(),
          'old run bytes',
        );
      });

      test('a pointer that can never upload leaves the queue once and does '
          'not block the rows after it', () async {
        const missingId = '00000000-0000-4000-8000-000000000003';
        const hugeId = '00000000-0000-4000-8000-000000000004';
        final gone = File(p.join(runDir.path, 'gone.txt'));
        final huge = File(p.join(runDir.path, 'huge.bin'))
          ..writeAsStringSync('stand-in');
        final missing = await insertPointer(
          missingId,
          'gone.txt',
          gone,
          sizeBytes: 4,
          contentHash: hash,
        );
        final oversized = await insertPointer(
          hugeId,
          'huge.bin',
          huge,
          sizeBytes: 30 * 1024 * 1024,
        );
        final fine = File(p.join(runDir.path, 'fine.txt'))
          ..writeAsStringSync('fine');
        await insertPointer(fileId, 'fine.txt', fine);

        expect(await firstSync.pushPending(), 1);
        final rows = {
          for (final row in await first.select(first.workspaceFiles).get())
            row.id: row,
        };
        expect(rows[missing]!.pendingSync, isFalse);
        expect(rows[missing]!.storagePath, gone.path);
        expect(rows[oversized]!.pendingSync, isFalse);
        expect(rows.values.where((row) => row.pendingSync), isEmpty);
        expect(await firstSync.pushPending(), 0);
      });

      test('an edit made while a pointer is found unuploadable keeps its '
          'sync claim', () async {
        const goneId = '00000000-0000-4000-8000-000000000005';
        final gone = File(p.join(runDir.path, 'gone.txt'));
        final id = await insertPointer(
          goneId,
          'gone.txt',
          gone,
          sizeBytes: 4,
          contentHash: hash,
        );
        final store = workspaceStore(first, firstFiles);
        var edited = false;
        firstAdapter.beforeSelect = (table) async {
          if (table != 'sync_workspace_files' || edited) return;
          edited = true;
          await store.writeText(
            const WorkspaceScopeBinding(),
            WorkspacePath.parse('/home/gone.txt'),
            'rewritten',
            actor: WorkspaceActor.user,
          );
        };

        expect(await firstSync.pushPending(), 0);
        expect(edited, isTrue);
        final row = await (first.select(
          first.workspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(row.pendingSync, isTrue);
        firstAdapter.beforeSelect = null;
        expect(await firstSync.pushPending(), 1);
        expect(await secondSync.pull(), 1);
        final received = await second.select(second.workspaceFiles).getSingle();
        expect(
          await File(
            WorkspaceStoragePaths(secondFiles).absolute(received.storagePath),
          ).readAsString(),
          'rewritten',
        );
      });
    });
  });

  group('a queued row holds one revision above the server', () {
    const home = WorkspaceScopeBinding();
    final notes = WorkspacePath.parse('/home/notes.md');

    StoredRow stored(SyncEntityType type, String syncId) =>
        server.findRow(userId: userId, type: type, syncId: syncId)!;
    Map<String, dynamic> payloadOf(StoredRow row) =>
        encryptedPayloads[row.encryptedContent]!;
    String sha(String text) => sha256.convert(utf8.encode(text)).toString();

    Future<String> receivedText(AppDatabase db, Directory files) async {
      final row = await db.select(db.workspaceFiles).getSingle();
      return File(
        WorkspaceStoragePaths(files).absolute(row.storagePath),
      ).readAsString();
    }

    test(
      'two edits to a synced workspace file push its latest bytes',
      () async {
        final store = workspaceStore(first, firstFiles);
        await store.writeText(home, notes, 'one', actor: WorkspaceActor.agent);
        expect(await firstSync.pushPending(), 1);

        await store.writeText(home, notes, 'two', actor: WorkspaceActor.agent);
        await store.writeText(
          home,
          notes,
          'three',
          actor: WorkspaceActor.agent,
        );
        expect(await firstSync.pushPending(), 1);

        final row = await first.select(first.workspaceFiles).getSingle();
        expect(row.pendingSync, isFalse);
        final remote = stored(SyncEntityType.workspaceFile, row.syncId!);
        expect(remote.revision, 2);
        expect(row.localRevision, 2);
        expect(payloadOf(remote)['content_hash'], sha('three'));
        expect(await secondSync.pull(), 1);
        expect(await receivedText(second, secondFiles), 'three');

        // A delete after more edits is still one revision.
        await store.writeText(home, notes, 'four', actor: WorkspaceActor.agent);
        await store.delete(home, notes, actor: WorkspaceActor.agent);
        expect(await firstSync.pushPending(), 1);
        final deleted = stored(SyncEntityType.workspaceFile, row.syncId!);
        expect(deleted.revision, 3);
        expect(deleted.isDeleted, isTrue);
      },
    );

    test('two edits to a synced project push, then its delete', () async {
      final projects = ProjectRepository(
        first,
        workspaceStorage: () async => WorkspaceStoragePaths(firstFiles),
      );
      final project = await projects.createProject(name: 'Draft');
      expect(await firstSync.pushPending(), 1);

      await projects.updateProject(id: project.id, name: 'Second');
      await projects.updateProject(id: project.id, name: 'Third');
      expect(await firstSync.pushPending(), 1);
      final remote = stored(SyncEntityType.folder, project.syncId!);
      expect(remote.revision, 2);
      expect(payloadOf(remote)['name'], 'Third');

      await projects.updateProject(id: project.id, description: 'Notes');
      await projects.deleteProject(project.id);
      expect(await firstSync.pushPending(), 1);
      final deleted = stored(SyncEntityType.folder, project.syncId!);
      expect(deleted.revision, 3);
      expect(deleted.isDeleted, isTrue);
      final row = await first.select(first.projects).getSingle();
      expect(row.pendingSync, isFalse);
    });

    test('two edits to a synced task push, including two in one '
        'batch', () async {
      final tasks = DriftTasksRepository(first);
      final created = await tasks.apply(const [
        TaskCreate(title: 'Draft'),
      ], actor: TaskActor.user);
      final uuid = created.changed.single.uuid;
      expect(await firstSync.pushPending(), 1);

      await tasks.apply([
        TaskUpdate(uuid: uuid, title: 'Second'),
      ], actor: TaskActor.user);
      await tasks.apply([
        TaskUpdate(uuid: uuid, title: 'Third'),
        TaskUpdate(uuid: uuid, notes: 'Both in one batch'),
      ], actor: TaskActor.agent);
      expect(await firstSync.pushPending(), 1);
      final remote = stored(SyncEntityType.task, uuid);
      expect(remote.revision, 2);
      expect(payloadOf(remote)['title'], 'Third');
      expect(payloadOf(remote)['notes'], 'Both in one batch');

      await tasks.apply([TaskComplete(uuid)], actor: TaskActor.user);
      await tasks.apply([TaskDelete(uuid)], actor: TaskActor.user);
      expect(await firstSync.pushPending(), 1);
      expect(stored(SyncEntityType.task, uuid).isDeleted, isTrue);
      expect(stored(SyncEntityType.task, uuid).revision, 3);
    });

    test('two edits to a synced skill and its file push', () async {
      final skills = DriftSkillRepository(first);
      SkillPackage package(String body, String reference) => SkillPackage(
        name: 'notes',
        frontmatter: const {'name': 'notes', 'description': 'Keep notes'},
        body: body,
        files: {
          'references/a.md': SkillFile(
            content: reference,
            kind: SkillFileKind.references,
          ),
        },
      );
      await skills.importPackage(
        package('One', 'first'),
        provenance: SkillProvenance.user,
      );
      expect(await firstSync.pushPending(), 2);

      for (final (body, reference) in [('Two', 'second'), ('Three', 'third')]) {
        await skills.commit(
          [SkillMutation('notes', package(body, reference))],
          actor: SkillActor.user,
          reason: 'user_edit',
        );
      }
      await skills.setPinned('notes', true);
      expect(await firstSync.pushPending(), 2);

      final head = await first.select(first.agentSkills).getSingle();
      final file = await first.select(first.agentSkillFiles).getSingle();
      expect(head.pendingSync, isFalse);
      expect(file.pendingSync, isFalse);
      final remoteHead = stored(SyncEntityType.agentSkill, head.syncId!);
      final remoteFile = stored(SyncEntityType.agentSkillFile, file.syncId!);
      expect(remoteHead.revision, 2);
      expect(payloadOf(remoteHead)['body'], 'Three');
      expect(payloadOf(remoteHead)['pinned'], isTrue);
      expect(remoteFile.revision, 2);
      expect(payloadOf(remoteFile)['content'], 'third');
    });

    test('an edit made while its push is in flight stays queued', () async {
      final store = workspaceStore(first, firstFiles);
      await store.writeText(home, notes, 'one', actor: WorkspaceActor.agent);
      expect(await firstSync.pushPending(), 1);
      await store.writeText(home, notes, 'two', actor: WorkspaceActor.agent);
      var edited = false;
      firstAdapter.afterUpsert = (table) async {
        if (edited) return;
        edited = true;
        await store.writeText(home, notes, 'three', actor: WorkspaceActor.user);
      };

      expect(await firstSync.pushPending(), 1);
      expect(edited, isTrue);
      var row = await first.select(first.workspaceFiles).getSingle();
      final remote = stored(SyncEntityType.workspaceFile, row.syncId!);
      expect(payloadOf(remote)['content_hash'], sha('two'));
      expect(row.pendingSync, isTrue);
      expect(row.contentHash, sha('three'));

      expect(await firstSync.pushPending(), 1);
      row = await first.select(first.workspaceFiles).getSingle();
      expect(row.pendingSync, isFalse);
      final latest = stored(SyncEntityType.workspaceFile, row.syncId!);
      expect(latest.revision, 3);
      expect(payloadOf(latest)['content_hash'], sha('three'));
    });

    test('a task edit made while its push is in flight stays queued', () async {
      final tasks = DriftTasksRepository(first);
      final created = await tasks.apply(const [
        TaskCreate(title: 'Draft'),
      ], actor: TaskActor.user);
      final uuid = created.changed.single.uuid;
      var edited = false;
      firstAdapter.afterUpsert = (table) async {
        if (edited) return;
        edited = true;
        await tasks.apply([
          TaskUpdate(uuid: uuid, title: 'Edited meanwhile'),
        ], actor: TaskActor.user);
      };

      expect(await firstSync.pushPending(), 1);
      expect((await first.select(first.tasks).getSingle()).pendingSync, isTrue);
      expect(await firstSync.pushPending(), 1);
      final row = await first.select(first.tasks).getSingle();
      expect(row.pendingSync, isFalse);
      expect(
        payloadOf(stored(SyncEntityType.task, uuid))['title'],
        'Edited meanwhile',
      );
    });

    // Edit times are pinned: the stored clock has one-second resolution.
    Future<void> stampTasks(AppDatabase db, DateTime at) =>
        db.update(db.tasks).write(TasksCompanion(updatedAt: Value(at)));

    test('queued edits newer than another device\'s write go up on top of '
        'it', () async {
      final mine = DriftTasksRepository(first);
      final theirs = DriftTasksRepository(second);
      final created = await mine.apply(const [
        TaskCreate(title: 'Shared'),
      ], actor: TaskActor.user);
      final uuid = created.changed.single.uuid;
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      await theirs.apply([
        TaskUpdate(uuid: uuid, title: 'Theirs'),
      ], actor: TaskActor.user);
      await stampTasks(second, DateTime.utc(2026, 9, 29, 10));
      expect(await secondSync.pushPending(), 1);

      await mine.apply([
        TaskUpdate(uuid: uuid, title: 'Mine once'),
      ], actor: TaskActor.user);
      await mine.apply([
        TaskUpdate(uuid: uuid, title: 'Mine twice'),
      ], actor: TaskActor.user);
      await stampTasks(first, DateTime.utc(2026, 9, 29, 11));
      expect(await firstSync.pushPending(), 1);

      final remote = stored(SyncEntityType.task, uuid);
      expect(payloadOf(remote)['title'], 'Mine twice');
      expect(remote.revision, 3);
      final row = await first.select(first.tasks).getSingle();
      expect(row.pendingSync, isFalse);
      expect(row.localRevision, 3);
    });

    test('a pull keeps newer edits queued here and the next push sends '
        'them on top', () async {
      final mine = DriftTasksRepository(first);
      final theirs = DriftTasksRepository(second);
      final created = await mine.apply(const [
        TaskCreate(title: 'Shared'),
      ], actor: TaskActor.user);
      final uuid = created.changed.single.uuid;
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      await mine.apply([
        TaskUpdate(uuid: uuid, title: 'Remote'),
      ], actor: TaskActor.user);
      await stampTasks(first, DateTime.utc(2026, 9, 29, 10));
      expect(await firstSync.pushPending(), 1);

      await theirs.apply([
        TaskUpdate(uuid: uuid, title: 'Local once'),
      ], actor: TaskActor.user);
      await theirs.apply([
        TaskUpdate(uuid: uuid, title: 'Local twice'),
      ], actor: TaskActor.user);
      await stampTasks(second, DateTime.utc(2026, 9, 29, 11));
      expect(await secondSync.pull(), 0);
      var row = await second.select(second.tasks).getSingle();
      expect(row.title, 'Local twice');
      expect(row.pendingSync, isTrue);
      // Rebased onto the other device's revision 2.
      expect(row.localRevision, 3);

      expect(await secondSync.pushPending(), 1);
      row = await second.select(second.tasks).getSingle();
      expect(row.pendingSync, isFalse);
      expect(
        payloadOf(stored(SyncEntityType.task, uuid))['title'],
        'Local twice',
      );
      expect(await firstSync.pull(), 1);
      expect(
        (await first.select(first.tasks).getSingle()).title,
        'Local twice',
      );
    });
  });

  group('a task migrated from a legacy memory', () {
    // The same synced memory, as it sits on each device before cutover.
    Future<void> insertSyncedMemory(AppDatabase db, String memoryUuid) =>
        db.customStatement(
          'INSERT INTO agent_memories (memory_uuid, type, title, summary, '
          'details_json, scope, sync_id, pending_sync, local_revision, '
          'created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, 0, 3, ?, ?)',
          [
            memoryUuid,
            'task',
            'Pay bill',
            'Tomorrow',
            '{"due_at":"2026-10-01T09:00:00Z"}',
            'global',
            '00000000-0000-4000-8000-0000000000aa',
            1790000000,
            1790000100,
          ],
        );
    Future<void> migrate(AppDatabase db, Directory files) async {
      await RuntimeV2DataMigrator(
        db,
        workspaceStore(db, files),
        DriftMemoryRepository(db),
      ).runPending();
    }

    for (final memoryUuid in [
      '11111111-1111-4111-8111-111111111111',
      'td_tool-data-sync-id',
    ]) {
      test('uploads once and converges when both devices migrate it '
          '($memoryUuid)', () async {
        await insertSyncedMemory(first, memoryUuid);
        await insertSyncedMemory(second, memoryUuid);
        await migrate(first, firstFiles);
        await migrate(second, secondFiles);

        final mine = await first.select(first.tasks).getSingle();
        expect(mine.pendingSync, isTrue);
        expect(await firstSync.pushPending(), 1);
        // The second device's own copy meets the uploaded one as the same
        // row, whichever it does first.
        expect(await secondSync.pushPending(), 1);
        expect(await secondSync.pull(), 0);
        expect(await firstSync.pull(), 0);

        for (final db in [first, second]) {
          final task = await db.select(db.tasks).getSingle();
          expect(task.syncId, mine.syncId);
          expect(task.pendingSync, isFalse);
          expect(task.localRevision, 1);
        }
        final remote = server.findRow(
          userId: userId,
          type: SyncEntityType.task,
          syncId: mine.syncId!,
        );
        expect(remote!.revision, 1);
      });
    }
  });

  group('a pulled deletion under a parent deleted here', () {
    Future<int> insertConversation(AppDatabase db) => db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Chat',
            syncId: const Value('00000000-0000-4000-8000-0000000000cc'),
          ),
        );

    test(
      'project files follow a deleted project to the other device',
      () async {
        final projects = ProjectRepository(
          first,
          workspaceStorage: () async => WorkspaceStoragePaths(firstFiles),
        );
        final project = await projects.createProject(name: 'Doomed');
        final bytes = Uint8List.fromList('plan'.codeUnits);
        await first
            .into(first.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: fileId,
                scope: 'project',
                projectId: Value(project.id),
                path: 'plan.md',
                name: 'plan.md',
                kind: 'document',
                sizeBytes: bytes.length,
                storagePath: await WorkspaceStoragePaths(
                  firstFiles,
                ).writeAtomic(fileId, 1, bytes),
                contentHash: Value(sha256.convert(bytes).toString()),
                origin: 'agent',
                pendingSync: const Value(true),
              ),
            );
        expect(await firstSync.pushPending(), 2);
        expect(await secondSync.pull(), 2);

        await projects.deleteProject(project.id);
        expect(await firstSync.pushPending(), 2);
        expect(await secondSync.pull(), 2);

        expect(
          (await second.select(second.projects).getSingle()).isDeleted,
          true,
        );
        final file = await second.select(second.workspaceFiles).getSingle();
        expect(file.isDeleted, isTrue);
        expect(file.pendingSync, isFalse);
        expect(await secondSync.pull(), 0);
      },
    );

    test('a chat file edit is skipped and its deletion applies once the '
        'chat is deleted here', () async {
      final firstChat = await insertConversation(first);
      final secondChat = await insertConversation(second);
      final store = workspaceStore(first, firstFiles);
      final chatScope = WorkspaceScopeBinding(conversationId: firstChat);
      final path = WorkspacePath.parse('/chat/notes.md');
      await store.writeText(
        chatScope,
        path,
        'one',
        actor: WorkspaceActor.agent,
      );
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      // The chat's tombstone reached this device without its files.
      await (second.update(second.conversations)
            ..where((t) => t.id.equals(secondChat)))
          .write(const ConversationsCompanion(isDeleted: Value(true)));

      await store.writeText(
        chatScope,
        path,
        'two',
        actor: WorkspaceActor.agent,
      );
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 0);
      await store.delete(chatScope, path, actor: WorkspaceActor.agent);
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      expect(
        (await second.select(second.workspaceFiles).getSingle()).isDeleted,
        isTrue,
      );
    });

    test('a task edit and deletion still apply after its chat is deleted '
        'here', () async {
      final firstChat = await insertConversation(first);
      final secondChat = await insertConversation(second);
      final tasks = DriftTasksRepository(first);
      final created = await tasks.apply(
        const [TaskCreate(title: 'From chat')],
        actor: TaskActor.agent,
        sourceConversationId: firstChat,
      );
      final uuid = created.changed.single.uuid;
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      expect(
        (await second.select(second.tasks).getSingle()).sourceConversationId,
        secondChat,
      );
      await (second.update(second.conversations)
            ..where((t) => t.id.equals(secondChat)))
          .write(const ConversationsCompanion(isDeleted: Value(true)));
      await second.deleteConversationChildrenCascade(secondChat);

      await tasks.apply([
        TaskUpdate(uuid: uuid, title: 'Renamed'),
      ], actor: TaskActor.user);
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      var received = await second.select(second.tasks).getSingle();
      expect(received.title, 'Renamed');
      expect(received.sourceConversationId, isNull);

      await tasks.apply([TaskDelete(uuid)], actor: TaskActor.user);
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      received = await second.select(second.tasks).getSingle();
      expect(received.isDeleted, isTrue);
    });

    test('a skill file tombstone applies under a skill deleted here', () async {
      final skills = DriftSkillRepository(first);
      await skills.importPackage(
        SkillPackage(
          name: 'notes',
          frontmatter: const {'name': 'notes', 'description': 'Keep notes'},
          body: 'Body',
          files: const {
            'references/a.md': SkillFile(
              content: 'A',
              kind: SkillFileKind.references,
            ),
          },
        ),
        provenance: SkillProvenance.user,
      );
      expect(await firstSync.pushPending(), 2);
      expect(await secondSync.pull(), 2);
      await second
          .update(second.agentSkills)
          .write(const AgentSkillsCompanion(isDeleted: Value(true)));

      final file = await first.select(first.agentSkillFiles).getSingle();
      await (first.update(
        first.agentSkillFiles,
      )..where((t) => t.id.equals(file.id))).write(
        AgentSkillFilesCompanion(
          isDeleted: const Value(true),
          localRevision: Value(file.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
      expect(await firstSync.pushPending(), 1);
      expect(await secondSync.pull(), 1);
      expect(
        (await second.select(second.agentSkillFiles).getSingle()).isDeleted,
        isTrue,
      );
    });
  });

  test('a newer local edit made while a pulled blob downloads is kept and '
      'goes up next', () async {
    final notes = WorkspacePath.parse('/home/notes.md');
    const home = WorkspaceScopeBinding();
    final mine = workspaceStore(first, firstFiles);
    final theirs = workspaceStore(second, secondFiles);
    await mine.writeText(home, notes, 'one', actor: WorkspaceActor.agent);
    expect(await firstSync.pushPending(), 1);
    expect(await secondSync.pull(), 1);
    final firstPull = await second.select(second.workspaceFiles).getSingle();
    await mine.writeText(home, notes, 'remote', actor: WorkspaceActor.agent);
    await first
        .update(first.workspaceFiles)
        .write(WorkspaceFilesCompanion(updatedAt: Value(DateTime.utc(2020))));
    expect(await firstSync.pushPending(), 1);

    whileBlobDownloads = () =>
        theirs.writeText(home, notes, 'local', actor: WorkspaceActor.user);
    expect(await secondSync.pull(), 0);

    final row = await second.select(second.workspaceFiles).getSingle();
    expect(row.pendingSync, isTrue);
    expect(row.localRevision, 3);
    expect(row.contentHash, sha256.convert(utf8.encode('local')).toString());
    // The bytes, not only the extracted text, are still the local edit's.
    expect(utf8.decode(await theirs.readBytes(home, notes)), 'local');
    final blobs = Directory(
      p.join(secondFiles.path, row.fileUuid),
    ).listSync().map((entry) => p.basename(entry.path));
    // Local and pulled publications both have unique pulled-* locators. Only
    // the first installed pull and the newer local edit own surviving bytes.
    expect(blobs.toSet(), {
      p.basename(firstPull.storagePath),
      p.basename(row.storagePath),
    });
    expect(firstPull.storagePath, isNot(row.storagePath));
    expect(
      await File(
        p.join(secondFiles.path, firstPull.storagePath),
      ).readAsString(),
      'one',
    );
    expect(
      await second.select(second.workspacePublicationStages).get(),
      isEmpty,
    );

    expect(await secondSync.pushPending(), 1);
    expect(await firstSync.pull(), 1);
    expect(utf8.decode(await mine.readBytes(home, notes)), 'local');
  });
}
