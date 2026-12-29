// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import '../../../helpers/task_reminder_native_fixture.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
part 'sync_generation_reconciliation_fixtures.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(
      SyncGenerationReauthenticationIdentity(
        salt: Uint8List(16),
        fromGeneration: 0,
        toGeneration: 1,
      ),
    );
  });

  test(
    'key import invalidation refreshes all clients and key indicators',
    () async {
      final loads = <String, int>{};
      void loaded(String name) =>
          loads.update(name, (n) => n + 1, ifAbsent: () => 1);
      final container = ProviderContainer(
        overrides: [
          asyncOpenRouterServiceProvider.overrideWith((ref) async {
            loaded('router');
            throw StateError('test no client');
          }),
          asyncOpenAIServiceProvider.overrideWith((ref) async {
            loaded('openai');
            throw StateError('test no client');
          }),
          asyncGeminiServiceProvider.overrideWith((ref) async {
            loaded('google');
            throw StateError('test no client');
          }),
          hasAnyApiKeyProvider.overrideWith((ref) async {
            loaded('any');
            return false;
          }),
          configuredProvidersProvider.overrideWith((ref) async {
            loaded('providers');
            return [];
          }),
          configuredApiKeysProvider.overrideWith((ref) async {
            loaded('configured');
            return [];
          }),
          hasApiKeyProvider.overrideWith((ref, provider) async {
            loaded('has');
            return false;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.listen(asyncOpenRouterServiceProvider, (_, _) {});
      container.listen(asyncOpenAIServiceProvider, (_, _) {});
      container.listen(asyncGeminiServiceProvider, (_, _) {});
      container.listen(hasAnyApiKeyProvider, (_, _) {});
      container.listen(configuredProvidersProvider, (_, _) {});
      container.listen(configuredApiKeysProvider, (_, _) {});
      container.listen(hasApiKeyProvider(ApiProvider.openRouter), (_, _) {});
      await container.pump();
      expect(loads.values, everyElement(1));
      container
          .read(settingsSyncControllerProvider)
          .invalidateApiKeyConsumers();
      await container.pump();
      expect(loads, {
        'router': 2,
        'openai': 2,
        'google': 2,
        'any': 2,
        'providers': 2,
        'configured': 2,
        'has': 2,
      });
    },
  );

  for (final scope in ['home', 'chat', 'legacy']) {
    test(
      'cloud wins gives retained $scope bytes independent ownership',
      () async {
        final fixture = await _ReconciliationFixture.create();
        addTearDown(fixture.dispose);
        final container = fixture.container;
        final db = container.read(databaseProvider);
        final paths = await WorkspaceStoragePaths.forIdentity(
          db.localDataIdentity,
        );
        const uuid = '10000000-0000-4000-8000-000000000001';
        const cloudId = 'retained-cloud-file';
        // Model an interrupted pre-commit copy from a prior process. Recovery
        // must remove only its exact candidates before reopening admission.
        const stage = '40000000-0000-4000-8000-000000000001';
        const orphanUuid = '50000000-0000-4000-8000-000000000001';
        const orphanLocator = '$orphanUuid/pulled-$stage.blob';
        await db
            .into(db.workspacePublicationStages)
            .insert(
              WorkspacePublicationStagesCompanion.insert(
                stageUuid: stage,
                partitionKey: db.localDataIdentity.namespace!,
                capturedGeneration: 0,
                storageKind: 'workspace',
                rootId: 'workspace',
                fileUuid: orphanUuid,
                locator: orphanLocator,
                temporaryLocator: '$orphanLocator.tmp',
                phase: 'planned',
              ),
            );
        final orphan = File(paths.absolute(orphanLocator));
        await orphan.parent.create(recursive: true);
        await orphan.writeAsString('interrupted copy');
        await File('${orphan.path}.tmp').writeAsString('partial copy');
        final conversation = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Cloud parent'));
        final legacy = scope == 'legacy';
        final project = await db
            .into(db.projects)
            .insert(ProjectsCompanion.insert(name: 'Legacy parent'));
        final legacyRoot = await AppDirectories.getProjectVaultsDirectory(
          identity: db.localDataIdentity,
        );
        final current = File(
          legacy
              ? p.join(legacyRoot.path, 'current.blob')
              : paths.pathFor(uuid, 7),
        );
        await current.parent.create(recursive: true);
        await current.writeAsString('retained current');
        final history = File(
          legacy
              ? p.join(legacyRoot.path, 'history.blob')
              : paths.pathFor(uuid, 3),
        );
        await history.writeAsString('retained history');
        final id = await db
            .into(db.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: uuid,
                scope: legacy ? 'project' : scope,
                projectId: Value(legacy ? project : null),
                legacyProjectFileId: Value(legacy ? 900 : null),
                path: 'memory-archive.md',
                name: 'memory-archive.md',
                kind: 'document',
                sizeBytes: 16,
                storagePath: legacy
                    ? current.path
                    : p.relative(current.path, from: paths.root.path),
                origin: 'user',
                currentRevision: const Value(7),
                conversationId: Value(scope == 'chat' ? conversation : null),
                syncId: const Value(cloudId),
                syncDisposition: const Value('localOnly'),
              ),
            );
        await db
            .into(db.workspaceFileRevisions)
            .insert(
              WorkspaceFileRevisionsCompanion.insert(
                fileId: id,
                revisionNumber: 3,
                sizeBytes: 16,
                actor: 'user',
                storagePath: legacy
                    ? history.path
                    : p.relative(history.path, from: paths.root.path),
                legacyProjectFileRevisionId: Value(legacy ? 901 : null),
              ),
            );
        await container
            .read(settingsSyncControllerProvider)
            .applyGenerationCloudWins(
              SettingsGenerationReauthentication(
                salt: Uint8List.fromList(List<int>.filled(32, 7)),
                fromGeneration: 4,
                toGeneration: 5,
              ),
            );
        final rebuilt = container.read(databaseProvider);
        final retained = await rebuilt
            .select(rebuilt.workspaceFiles)
            .getSingle();
        expect(retained.fileUuid, isNot(uuid));
        expect(await orphan.exists(), isFalse);
        expect(await File('${orphan.path}.tmp').exists(), isFalse);
        expect(retained.syncId, null);
        expect(retained.syncDisposition, 'localOnly');
        expect(retained.pendingSync, isFalse);
        expect(retained.currentRevision, 7);
        expect(retained.path, startsWith('recovered/'));
        final revision = await rebuilt
            .select(rebuilt.workspaceFileRevisions)
            .getSingle();
        expect(revision.revisionNumber, 3);
        expect(
          await File(paths.absolute(retained.storagePath)).readAsString(),
          'retained current',
        );
        expect(
          await File(paths.absolute(revision.storagePath)).readAsString(),
          'retained history',
        );
        expect(retained.storagePath, startsWith(retained.fileUuid));
        expect(revision.storagePath, startsWith(retained.fileUuid));
        // The cloud counterpart can now own its original UUID independently.
        await rebuilt
            .into(rebuilt.workspaceFiles)
            .insert(
              WorkspaceFilesCompanion.insert(
                fileUuid: uuid,
                scope: 'home',
                path: 'memory-archive.md',
                name: 'memory-archive.md',
                kind: 'document',
                sizeBytes: 0,
                storagePath: '$uuid/cloud.blob',
                origin: 'sync',
                syncId: const Value(cloudId),
              ),
            );
        await (rebuilt.update(rebuilt.workspaceFiles)
              ..where((t) => t.syncId.equals(cloudId)))
            .write(const WorkspaceFilesCompanion(isDeleted: Value(true)));
        final preserved = await (rebuilt.select(
          rebuilt.workspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(preserved.isDeleted, isFalse);
        expect(
          await rebuilt.select(rebuilt.workspacePublicationStages).get(),
          isEmpty,
        );
      },
    );
  }

  test(
    'reset copy refusal logs and retains the original graph for retry',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      final paths = await WorkspaceStoragePaths.forIdentity(
        db.localDataIdentity,
      );
      const uuid = '20000000-0000-4000-8000-000000000001';
      final current = File(paths.pathFor(uuid, 2));
      await current.parent.create(recursive: true);
      await current.writeAsString('retained');
      final id = await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: uuid,
              scope: 'home',
              path: 'keep.md',
              name: 'keep.md',
              kind: 'document',
              sizeBytes: 8,
              origin: 'user',
              storagePath: p.relative(current.path, from: paths.root.path),
              currentRevision: const Value(2),
              syncId: const Value('old-cloud-id'),
              syncDisposition: const Value('localOnly'),
            ),
          );
      final missing = File(paths.pathFor(uuid, 1));
      await db
          .into(db.workspaceFileRevisions)
          .insert(
            WorkspaceFileRevisionsCompanion.insert(
              fileId: id,
              revisionNumber: 1,
              sizeBytes: 8,
              actor: 'user',
              storagePath: p.relative(missing.path, from: paths.root.path),
            ),
          );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        container
            .read(settingsSyncControllerProvider)
            .applyGenerationCloudWins(
              SettingsGenerationReauthentication(
                salt: Uint8List.fromList(List<int>.filled(32, 7)),
                fromGeneration: 4,
                toGeneration: 5,
              ),
            ),
        throwsStateError,
      );
      final original = await db.select(db.workspaceFiles).getSingle();
      expect(original.fileUuid, uuid);
      expect(original.syncId, 'old-cloud-id');
      expect(await current.readAsString(), 'retained');
      expect(await db.select(db.syncGenerationReconciliations).get(), isEmpty);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        lines.any(
          (line) =>
              line.contains('event=sync.local_orphan_cleanup.degraded') &&
              line.contains('entityType=workspace_reset_preservation') &&
              line.contains('errorCode='),
        ),
        isTrue,
      );
      // Repair the missing source, then retry the same closed maintenance owner.
      await missing.writeAsString('history!');
      expect(
        await container
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation(),
        isTrue,
      );
      final rebuilt = container.read(databaseProvider);
      expect(
        (await rebuilt.select(rebuilt.workspaceFiles).getSingle()).fileUuid,
        isNot(uuid),
      );
    },
  );

  test(
    'reset discards local-only tombstones without requiring deleted bytes',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      const uuid = '30000000-0000-4000-8000-000000000001';
      await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: uuid,
              scope: 'home',
              path: 'deleted.md',
              name: 'deleted.md',
              kind: 'document',
              sizeBytes: 1,
              storagePath: '$uuid/missing.blob',
              origin: 'user',
              syncId: const Value('deleted-cloud-id'),
              syncDisposition: const Value('localOnly'),
              isDeleted: const Value(true),
            ),
          );
      await container
          .read(settingsSyncControllerProvider)
          .applyGenerationCloudWins(
            SettingsGenerationReauthentication(
              salt: Uint8List.fromList(List<int>.filled(32, 7)),
              fromGeneration: 4,
              toGeneration: 5,
            ),
          );
      final rebuilt = container.read(databaseProvider);
      expect(await rebuilt.select(rebuilt.workspaceFiles).get(), isEmpty);
      expect(
        await rebuilt.select(rebuilt.runtimeV2FileCleanupIntents).get(),
        isEmpty,
      );
    },
  );

  _registerRecoveryFixtures();

  test(
    'cloud-wins emits one counts-only decision event before local discard',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      final emittedLines = <String>[];
      AppLogger.instance.installSessionSink(emittedLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Discarded'));
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'conversation',
              entityId: conversationId,
              operation: SyncOperation.update,
              baseRevision: const Value(6),
            ),
          );
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'message',
              entityId: 91,
              operation: SyncOperation.delete,
              baseRevision: const Value(3),
            ),
          );
      await db
          .into(db.syncState)
          .insert(SyncStateCompanion.insert(entityType: 'conversation'));
      final reauthentication = SettingsGenerationReauthentication(
        salt: Uint8List.fromList(List<int>.filled(32, 7)),
        fromGeneration: 4,
        toGeneration: 5,
      );

      await container
          .read(settingsSyncControllerProvider)
          .applyGenerationCloudWins(reauthentication);

      final rebuilt = container.read(databaseProvider);
      expect(await rebuilt.select(rebuilt.conversations).get(), isEmpty);
      expect(await rebuilt.select(rebuilt.syncQueue).get(), isEmpty);
      expect(await rebuilt.select(rebuilt.syncState).get(), isEmpty);
      expect(
        await rebuilt.select(rebuilt.syncGenerationReconciliations).get(),
        isEmpty,
      );
      expect(fixture.secure['sync_reset_generation'], '5');
      expect(
        fixture.secure['sync_encryption_salt'],
        base64Encode(reauthentication.salt),
      );
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );

      final decisionEvents = emittedLines
          .where(
            (line) =>
                line.contains('event=sync.generation_cloud_wins.observed'),
          )
          .toList();
      expect(decisionEvents, hasLength(1));
      expect(decisionEvents.single, contains('fromGeneration=4'));
      expect(decisionEvents.single, contains('toGeneration=5'));
      expect(decisionEvents.single, contains('queueCount=2'));
      expect(decisionEvents.single, contains('conversationCount=1'));
      expect(decisionEvents.single, contains('messageCount=1'));
      expect(decisionEvents.single, isNot(contains('Discarded')));
    },
  );
}
