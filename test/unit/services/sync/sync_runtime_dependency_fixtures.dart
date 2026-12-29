// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

class _DependencyPaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _DependencyPaths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
  @override
  Future<String?> getApplicationCachePath() async => root.path;
}

class _DependencyBattery extends Fake implements BatteryService {
  BatteryInfo info = const BatteryInfo(level: 5);
  @override
  BatteryInfo get lastKnownInfo => info;
}

void _registerRuntimeDependencyFixtures() {
  test(
    'real empty receiver preserves deferred attachment obligations and one horizon',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'sync-dependency-cohort-',
      );
      final originalPaths = PathProviderPlatform.instance;
      addTearDown(() async {
        PathProviderPlatform.instance = originalPaths;
        AppDirectories.clearCache();
        if (await root.exists()) await root.delete(recursive: true);
      });
      final sourceRoot = await Directory(p.join(root.path, 'source')).create();
      final receiverRoot = await Directory(
        p.join(root.path, 'receiver'),
      ).create();
      void selectRoot(Directory selected) {
        PathProviderPlatform.instance = _DependencyPaths(selected);
        AppDirectories.clearCache();
      }

      selectRoot(sourceRoot);
      final sourcePaths = WorkspaceStoragePaths(
        Directory(p.join(sourceRoot.path, 'workspace')),
      );
      final receiverPaths = WorkspaceStoragePaths(
        Directory(p.join(receiverRoot.path, 'workspace')),
      );
      final source = await _buildSut(
        includeRuntimeV2: true,
        includeAttachments: true,
        workspaceStorage: sourcePaths,
      );
      final battery = _DependencyBattery();
      final receiver = await _buildSut(
        includeRuntimeV2: true,
        includeAttachments: true,
        workspaceStorage: receiverPaths,
        batteryService: battery,
        sharedServer: source.server,
        sharedAdapter: source.adapter,
      );
      addTearDown(() => _teardown(receiver));
      addTearDown(() => _teardown(source));
      final projects = ProjectRepository(
        source.db,
        workspaceStorage: () async => sourcePaths,
      );
      final project = await projects.createProject(name: 'Dependency project');
      await source.db.customStatement(
        "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
      );
      final store = DriftWorkspaceFileStore(
        source.db,
        sourcePaths,
        legacyProjects: LegacyProjectMountBackend(projects),
      );
      final chat = await ConversationRepositoryImpl(
        source.db,
      ).createConversation(title: 'Dependency chat', projectId: project.id);
      await source.db
          .update(source.db.conversations)
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await source.queueManager.enqueueConversation(
        conversationId: chat.id,
        operation: SyncOperation.create,
      );
      final message = await insertTestMessage(
        source.db,
        conversationId: chat.id,
        content: 'Dependency message',
      );
      await source.db
          .update(source.db.messages)
          .write(const MessagesCompanion(pendingSync: Value(true)));
      await source.queueManager.enqueueMessage(
        messageId: message.id,
        operation: SyncOperation.create,
      );
      expect(
        (await DriftTasksRepository(source.db).apply(
          const [TaskCreate(title: 'Linked task')],
          actor: TaskActor.user,
          sourceConversationId: chat.id,
        )).success,
        isTrue,
      );
      final attachedPath = WorkspacePath.parse('/project/attached.md');
      final healthyPath = WorkspacePath.parse('/project/healthy.md');
      final binding = WorkspaceScopeBinding(projectId: project.id);
      await store.writeText(
        binding,
        attachedPath,
        'Attachment-owned bytes',
        actor: WorkspaceActor.user,
      );
      await store.writeText(
        binding,
        healthyPath,
        'Healthy independent bytes',
        actor: WorkspaceActor.user,
      );
      final attachmentFile = await File(
        p.join(sourceRoot.path, 'original-attachment.md'),
      ).writeAsString('Attachment-owned bytes');
      final attachment = await source.db
          .into(source.db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: attachmentFile.path,
              fileName: 'attached.md',
              type: AttachmentType.document,
              fileSize: await attachmentFile.length(),
            ),
          );
      await source.db.customStatement(
        'UPDATE workspace_files SET attachment_id=? WHERE path=?',
        [attachment, 'attached.md'],
      );
      source.service.setAttachmentSyncEnabled(true);
      final uploaded = await source.service.sync();
      expect(uploaded.success, isTrue, reason: uploaded.error);
      final uploadedAttachment = await source.db
          .select(source.db.attachments)
          .getSingle();
      expect(uploadedAttachment.syncId, isNotNull);
      final sourceFiles = await source.db
          .select(source.db.workspaceFiles)
          .get();
      expect(sourceFiles, hasLength(2));
      expect(sourceFiles.every((row) => !row.pendingSync), isTrue);
      final cloudFiles = await source.adapter
          .from('sync_workspace_files')
          .select();
      expect(cloudFiles, hasLength(2));
      expect(
        await receiver.adapter.from('sync_workspace_files').select(),
        cloudFiles,
        reason:
            'Both native devices must read one complete cloud metadata/blob backend',
      );
      await sourceRoot.delete(recursive: true);
      selectRoot(receiverRoot);
      var horizons = 0;
      Future<BigInt> serverHorizon() async => BigInt.parse(
        (await receiver.client.getSyncChangeHorizon())['committed_head']
            .toString(),
      );
      receiver.adapter.beforeSyncChangeHorizon = () {
        horizons++;
      };
      for (final enabled in [false, true]) {
        receiver.service.setAttachmentSyncEnabled(enabled);
        final before = horizons;
        final deferred = await receiver.service.sync();
        expect(horizons - before, 1);
        expect(
          await receiver.db.select(receiver.db.attachments).get(),
          isEmpty,
        );
        expect(
          await receiver.db.select(receiver.db.projects).get(),
          hasLength(1),
        );
        expect(
          await receiver.db.select(receiver.db.conversations).get(),
          hasLength(1),
        );
        expect(
          await receiver.db.select(receiver.db.messages).get(),
          hasLength(1),
        );
        final task = await receiver.db.select(receiver.db.tasks).getSingle();
        final receivedChat = await receiver.db
            .select(receiver.db.conversations)
            .getSingle();
        expect(task.sourceConversationId, receivedChat.id);
        final files = await receiver.db
            .select(receiver.db.workspaceFiles)
            .get();
        expect(files, hasLength(1));
        expect(files.single.path, 'healthy.md');
        expect(
          await File(
            receiverPaths.absolute(files.single.storagePath),
          ).readAsString(),
          'Healthy independent bytes',
        );
        expect(deferred.success, isFalse);
        expect(deferred.reason, SyncStatusReason.pendingDependencies);
        expect(receiver.service.currentStatus.state, SyncState.idle);
        expect(receiver.service.currentStatus.pendingChanges, 1);
        expect(deferred.quarantined, isEmpty);
        expect(
          (await CursorManager(
            receiver.db,
          ).getCursor('workspace_file')).changeSeq,
          lessThan(await serverHorizon()),
        );
      }
      battery.info = const BatteryInfo(level: 100, isCharging: true);
      final before = horizons;
      final completed = await receiver.service.sync();
      expect(horizons - before, 1);
      expect(completed.success, isTrue, reason: completed.error);
      expect(receiver.service.currentStatus.pendingChanges, 0);
      final files = await receiver.db.select(receiver.db.workspaceFiles).get();
      expect(files, hasLength(2));
      final restored = files.singleWhere((row) => row.path == 'attached.md');
      expect(
        await File(receiverPaths.absolute(restored.storagePath)).readAsString(),
        'Attachment-owned bytes',
      );
      final restoredAttachment = await receiver.db
          .select(receiver.db.attachments)
          .getSingle();
      expect(restored.attachmentId, restoredAttachment.id);
      expect(
        await File(restoredAttachment.filePath).readAsString(),
        'Attachment-owned bytes',
      );
      expect(
        (await CursorManager(
          receiver.db,
        ).getCursor('workspace_file')).changeSeq,
        await serverHorizon(),
      );
    },
  );

  for (final pushOnly in [false, true]) {
    test(
      'detached repair obligation reports content repair pushOnly=$pushOnly',
      () async {
        final sut = await _buildSut(includeRuntimeV2: true);
        addTearDown(() => _teardown(sut));
        await sut.db
            .into(sut.db.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: '123e4567-e89b-42d3-a456-426614174009',
                scope: 'home',
                path: 'repair.md',
                name: 'repair.md',
                kind: 'document',
                sizeBytes: 4,
                storagePath: 'unavailable/file-1',
                origin: 'user',
                syncDisposition: const Value('repairRequired'),
                pendingSync: const Value(false),
              ),
            );
        final result = pushOnly
            ? await sut.service.pushOnly()
            : await sut.service.sync();
        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.localRepairRequired);
        expect(result.error, SyncStatusReason.localRepairRequired.code);
        expect(result.repairRequiredCount, 1);
        expect(sut.service.currentStatus.state, SyncState.error);
        expect(
          sut.service.currentStatus.reason,
          SyncStatusReason.localRepairRequired,
        );
        expect(sut.service.currentStatus.repairRequiredCount, 1);
        final retained = await sut.db.select(sut.db.workspaceFiles).getSingle();
        expect(retained.pendingSync, isFalse);
        expect(retained.syncId, isNull);
        expect(retained.syncDisposition, 'repairRequired');
      },
    );
  }

  test(
    'two devices converge task intent without adopting native IDs or prompting',
    () async {
      final native = TaskReminderNativeFixture();
      var permission = false;
      var prompts = 0;
      final source = await _buildSut(includeRuntimeV2: true);
      final receiver = await _buildSut(
        includeRuntimeV2: true,
        sharedServer: source.server,
        sharedAdapter: source.adapter,
        taskReminders: AgentReminderService(
          channelName: () => 'Tasks',
          channelDescription: () => 'Fixture',
          platform: TargetPlatform.android,
          notifications: native,
          notificationPermissionStatus: () async => permission,
          requestNotificationPermission: () async {
            prompts++;
            return permission;
          },
        ),
      );
      addTearDown(() => _teardown(receiver));
      addTearDown(() => _teardown(source));
      final due = DateTime.now()
          .toUtc()
          .copyWith(millisecond: 0, microsecond: 0)
          .add(const Duration(hours: 4));
      await source.db
          .into(source.db.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: '123e4567-e89b-42d3-a456-426614174000',
              title: 'Two device task',
              remindAt: Value(due),
              dueAt: Value(due),
              pendingSync: const Value(true),
              reminderNotificationId: const Value(17),
            ),
          );
      expect((await source.service.pushOnly()).success, isTrue);
      final refused = await receiver.service.sync();
      expect(refused.success, isTrue, reason: refused.error);
      expect(refused.unavailableDeviceReminders, greaterThan(0));
      expect(
        receiver.service.currentStatus.unavailableDeviceReminders,
        greaterThan(0),
      );
      final received = await receiver.db.select(receiver.db.tasks).getSingle();
      expect(received.remindAt!.isAtSameMomentAs(due), isTrue);
      expect(received.reminderNotificationId, isNull);
      expect(received.pendingSync, isFalse);
      final cursor = await CursorManager(receiver.db).getCursor('task');
      expect(cursor.changeSeq, greaterThan(BigInt.zero));
      expect(prompts, 0);
      permission = true;
      expect((await receiver.service.sync()).success, isTrue);
      expect(native.requests, hasLength(1));
      expect(native.requests.single.id, isNot(17));
      expect(
        (await receiver.db.select(receiver.db.tasks).getSingle())
            .reminderNotificationId,
        native.requests.single.id,
      );
      final original = await source.db.select(source.db.tasks).getSingle();
      await (source.db.update(
        source.db.tasks,
      )..where((t) => t.id.equals(original.id))).write(
        TasksCompanion(
          status: const Value('done'),
          updatedAt: Value(DateTime.now().toUtc()),
          localRevision: const Value(2),
          pendingSync: const Value(true),
        ),
      );
      expect((await source.service.pushOnly()).success, isTrue);
      expect((await receiver.service.sync()).success, isTrue);
      expect(native.requests, isEmpty);
      final completed = await receiver.db.select(receiver.db.tasks).getSingle();
      expect(completed.status, 'done');
      expect(completed.remindAt!.isAtSameMomentAs(due), isTrue);
      expect(completed.reminderNotificationId, isNull);
      expect(prompts, 0);
    },
  );

  test(
    'empty receiver applies project chat before linked runtime task',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      final timestamp = DateTime.utc(2026, 1, 1);
      const projectSyncId = 'ee762ec5-5158-4883-a3fb-d847140c3311';
      const chatSyncId = '90ab85c7-bcc0-4cea-87e1-06290870f441';
      const taskSyncId = 'e6b00510-b9c0-407f-bc79-4a6a913125a2';

      Future<void> seedRuntime(
        SyncEntityType type,
        String table,
        String syncId,
        Map<String, Object?> payload,
      ) async {
        final encrypted = await sut.encryption.encryptJson(
          payload,
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: table,
            recordId: syncId,
            revision: 1,
          ),
        );
        final result = await sut.client.push(
          type: type,
          batch: [
            EncryptedRow(
              syncId: syncId,
              encryptedContent: encrypted.encryptedContent,
              nonce: encrypted.nonce,
            ),
          ],
        );
        expect(result.acceptedSyncIds, contains(syncId));
      }

      await seedRuntime(
        SyncEntityType.folder,
        'sync_folders',
        projectSyncId,
        RuntimeV2SyncPayload.project(
          name: 'Receiving project',
          icon: null,
          description: null,
          createdAt: timestamp,
          updatedAt: timestamp,
        ),
      );
      final chat = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: chatSyncId,
        folderSyncId: projectSyncId,
      );
      expect(
        (await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [chat],
        )).acceptedSyncIds,
        contains(chatSyncId),
      );
      await seedRuntime(
        SyncEntityType.task,
        'sync_tasks',
        taskSyncId,
        RuntimeV2SyncPayload.task(
          uuid: 'a2a19807-c739-483d-a7b4-185c81d22cbe',
          title: 'Linked receiving task',
          notes: null,
          dueAt: null,
          allDay: false,
          priority: 'none',
          status: 'open',
          completedAt: null,
          remindAt: null,
          sourceConversationSyncId: chatSyncId,
          sortOrder: 0,
          legacyMemoryUuid: null,
          createdBy: 'user',
          createdAt: timestamp,
          updatedAt: timestamp,
          deletedAt: null,
        ),
      );
      expect(await sut.db.select(sut.db.conversations).get(), isEmpty);

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      final project = await sut.db.select(sut.db.projects).getSingle();
      final receivedChat = await sut.db
          .select(sut.db.conversations)
          .getSingle();
      final task = await sut.db.select(sut.db.tasks).getSingle();
      expect(receivedChat.projectId, project.id);
      expect(task.sourceConversationId, receivedChat.id);
      expect(task.pendingSync, isFalse);
    },
  );

  test(
    'missing runtime parent holds cursor while healthy later rows apply',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      final timestamp = DateTime.utc(2026, 1, 1);
      for (final (id, source) in [
        (
          '73dcfa27-b520-4e1c-9a52-3e2ae3c22001',
          'b68b07c3-dd9b-4f59-9b17-7361d1738811',
        ),
        ('73dcfa27-b520-4e1c-9a52-3e2ae3c22002', null),
      ]) {
        final encrypted = await sut.encryption.encryptJson(
          RuntimeV2SyncPayload.task(
            uuid: id,
            title: 'Receiving task fixture',
            notes: null,
            dueAt: null,
            allDay: false,
            priority: 'none',
            status: 'open',
            completedAt: null,
            remindAt: null,
            sourceConversationSyncId: source,
            sortOrder: 0,
            legacyMemoryUuid: null,
            createdBy: 'user',
            createdAt: timestamp,
            updatedAt: timestamp,
            deletedAt: null,
          ),
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_tasks',
            recordId: id,
            revision: 1,
          ),
        );
        expect(
          (await sut.client.push(
            type: SyncEntityType.task,
            batch: [
              EncryptedRow(
                syncId: id,
                encryptedContent: encrypted.encryptedContent,
                nonce: encrypted.nonce,
              ),
            ],
          )).acceptedSyncIds,
          contains(id),
        );
      }

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      expect(result.isDegraded, isFalse);
      expect(result.quarantined, isEmpty);
      expect(result.reason, SyncStatusReason.pendingDependencies);
      expect(result.remainingPendingCount, 1);
      final task = await sut.db.select(sut.db.tasks).getSingle();
      expect(task.syncId, '73dcfa27-b520-4e1c-9a52-3e2ae3c22002');
      expect(task.pendingSync, isFalse);
      final cursor = await CursorManager(sut.db).getCursor('task');
      expect(cursor.changeSeq, BigInt.zero);
      expect(sut.service.currentStatus.state, SyncState.idle);
      expect(
        sut.service.currentStatus.reason,
        SyncStatusReason.pendingDependencies,
      );
      expect(sut.service.currentStatus.pendingChanges, 1);

      // The obligation is consumed only when the actual remote parent arrives.
      // Replay the held task cursor through the real combined SyncService.
      const parentId = 'b68b07c3-dd9b-4f59-9b17-7361d1738811';
      final parentRow = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: parentId,
      );
      expect(
        (await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [parentRow],
        )).acceptedSyncIds,
        contains(parentId),
      );
      final horizon = BigInt.parse(
        (await sut.client.getSyncChangeHorizon())['committed_head'].toString(),
      );
      final settled = await sut.service.sync();
      expect(settled.success, isTrue, reason: settled.error);
      expect(settled.quarantined, isEmpty);
      expect(settled.remainingPendingCount, 0);
      final receivedParent = await sut.db
          .select(sut.db.conversations)
          .getSingle();
      final tasks = await sut.db.select(sut.db.tasks).get();
      expect(tasks, hasLength(2));
      expect(
        tasks
            .singleWhere(
              (row) => row.syncId == '73dcfa27-b520-4e1c-9a52-3e2ae3c22001',
            )
            .sourceConversationId,
        receivedParent.id,
      );
      expect(tasks.every((row) => !row.pendingSync), isTrue);
      expect(
        (await CursorManager(sut.db).getCursor('task')).changeSeq,
        horizon,
      );
      expect(sut.service.currentStatus.state, SyncState.idle);
      expect(sut.service.currentStatus.reason, SyncStatusReason.complete);
      expect(sut.service.currentStatus.pendingChanges, 0);
    },
  );
  test(
    'task-only runtime denial uses established server write status',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      await sut.db
          .into(sut.db.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: '6b51a812-6107-4c60-ae38-2f93c810d111',
              title: 'Denied task fixture',
              pendingSync: const Value(true),
            ),
          );
      sut.adapter.beforeUpsert = (table) {
        if (table == 'sync_tasks') {
          throw const PostgrestException(
            code: '42501',
            message: 'sync_write_denied',
          );
        }
      };
      final result = await sut.service.sync();
      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.serverWriteDenied);
      expect(
        sut.service.currentStatus.reason,
        SyncStatusReason.serverWriteDenied,
      );
      expect(sut.service.currentStatus.pendingChanges, 1);
      expect(
        (await sut.db.select(sut.db.tasks).getSingle()).pendingSync,
        isTrue,
      );
    },
  );

  test(
    'healthy runtime rows settle alongside a visible failed task-only row',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      final names = ['Failed fixture', 'Healthy fixture'];
      for (var index = 0; index < names.length; index++) {
        final name = names[index];
        await sut.db
            .into(sut.db.tasks)
            .insert(
              TasksCompanion.insert(
                taskUuid: '6b51a812-6107-4c60-ae38-2f93c810d11$index',
                title: name,
                pendingSync: const Value(true),
              ),
            );
      }
      var first = true;
      sut.adapter.beforeUpsert = (table) {
        if (table == 'sync_tasks' && first) {
          first = false;
          throw StateError('synthetic row failure');
        }
      };
      final result = await sut.service.sync();
      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.pendingRetry);
      expect(sut.service.currentStatus.pendingChanges, 1);
      final rows = await sut.db.select(sut.db.tasks).get();
      expect(
        {for (final task in rows) task.title: task.pendingSync},
        {'Failed fixture': true, 'Healthy fixture': false},
      );
    },
  );

  test(
    'server cleanup stays observable without blocking full or push-only sync',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      final blobs =
          sut.adapter.createPresignedS3BlobStore() as GenerationRemoteBlobStore;
      await blobs.putGenerationObject(
        'user-abc/workspace/orphan/1/v3/file.bin',
        Uint8List(4),
        resetGeneration: 0,
      );
      for (final run in [sut.service.sync, sut.service.pushOnly]) {
        final result = await run();
        expect(result.success, isTrue);
        expect(result.isDegraded, isFalse);
        expect(result.remainingWork.serverCleanup, 1);
        expect(result.remainingPendingCount, 0);
        expect(sut.service.currentStatus.pendingChanges, 0);
        expect(sut.service.currentStatus.state, SyncState.idle);
      }
    },
  );
}
