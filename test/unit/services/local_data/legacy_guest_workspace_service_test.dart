// SPDX-License-Identifier: MIT
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show Value, QueryExecutor, QueryInterceptor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart' show any, when;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthClientOptions, SupabaseClient;
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/system_prompt_sync_identity.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/data/repositories/tool_data_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/local_data/workspace_ownership_label.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart'
    show MockSyncAuthService, MockSyncService;
import '../../../helpers/sync_switch_on.dart';
import '../../../helpers/production_v34_database_fixture.dart';
import '../../../helpers/sync_fixtures.dart'
    show createTestEncryptionService, initTestEncryption;
import '../../../helpers/test_database.dart';
import '../../../helpers/test_data_builders.dart';

part 'legacy_guest_runtime_import_regressions.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);
const _testAppVersion = '1.5.98+500';

class _RuntimePlatformPaths extends PathProviderPlatform {
  _RuntimePlatformPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late File guestFile;
  late File targetFile;
  late Directory guestAttachments;
  late Directory targetAttachments;
  late Directory guestAgentWorkspaces;
  late Directory targetAgentWorkspaces;
  late Directory guestProjectVaults;
  late Directory targetProjectVaults;
  late Directory guestRuntimeWorkspace;
  late Directory targetRuntimeWorkspace;
  late LocalDataIdentity targetIdentity;
  late SyncIdentityGuard guard;
  late Map<String, String> secureStore;
  String? failSecureWriteKey;

  SecureStorageService secureStorage(LocalDataIdentity identity) =>
      SecureStorageService(
        localDataIdentity: identity,
        argon2idParameters: _testArgon2idParameters,
      );

  Future<void> configureGuestBackup({
    required SecureStorageService guestStorage,
    bool scheduled = true,
  }) async {
    await guestStorage.saveBackupEncryptionKey('guest backup passphrase');
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool('backup_encryption_enabled', true);
    await writeScheduledBackupSettingsForIdentity(
      preferences,
      const LocalDataIdentity.guest(),
      ScheduledBackupSettings(
        enabled: scheduled,
        frequency: BackupFrequency.daily,
        preferredHour: 4,
        preferredMinute: 30,
        wifiOnly: false,
        targets: const {BackupTarget.local},
      ),
    );
  }

  Future<void> seedFreshTargetBackupDefaults() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(
      localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
      false,
    );
    final scheduler = MobileBackupScheduler(
      identity: targetIdentity,
      workManager: _RecordingMobileBackupWorkManager(),
    );
    await scheduler.saveSettings(const ScheduledBackupSettings());
    await scheduler.rebindActiveIdentity();
  }

  LegacyGuestWorkspaceService buildService(
    AppDatabase database, {
    Future<bool> Function()? hasAnyRemoteSyncRows,
    Future<void> Function()? beforePrepare,
    Future<void> Function()? afterPrepare,
    Future<void> Function()? afterInstall,
    Future<bool> Function()? isSyncConfirmationRequired,
    Future<void> Function()? clearSyncConfirmation,
    LegacyPortableDatabaseSnapshotCreator? portableSnapshotCreator,
    LocalDataDatabaseFileResolver? databaseFileResolver,
    LegacyGuestChoiceWriter? choiceWriter,
    AppLogger? diagnosticLogger,
    Future<String?> Function()? installSecretReader,
    LegacyGuestAppVersionReader? appVersionReader,
    LegacyGuestImportProgressReporter? progressReporter,
    SecureStorageService? guestSecureStorage,
    SecureStorageService? targetSecureStorage,
    LegacyDatabaseReplacement? replaceDatabase,
    bool platformWorkspaceRoots = false,
  }) {
    return LegacyGuestWorkspaceService(
      installSecretReader: installSecretReader ?? () async => null,
      appVersionReader: appVersionReader ?? () async => _testAppVersion,
      progressReporter: progressReporter,
      targetIdentity: targetIdentity,
      targetDatabase: database,
      syncQueueManager: SyncQueueManager(database),
      ownershipGuard: guard,
      replaceDatabase:
          replaceDatabase ??
          ({
            required prepare,
            required install,
            required canResumePreviousDatabase,
            finalizeBeforeCommit,
            rollbackSidecars,
            onStage,
          }) async {
            var installAttempted = false;
            try {
              await onStage?.call(
                LocalDataDatabaseReplacementStage.preparingReplacement,
              );
              await beforePrepare?.call();
              await prepare();
              await afterPrepare?.call();
              installAttempted = true;
              await install();
              await afterInstall?.call();
              await finalizeBeforeCommit?.call();
              return const LocalDataPartitionOperationResult.success();
            } catch (error) {
              if (installAttempted) {
                await rollbackSidecars?.call();
              }
              return LocalDataPartitionOperationResult.failed(
                recoveredPreviousDatabase: canResumePreviousDatabase(error),
                errorCode: error.runtimeType.toString(),
              );
            }
          },
      hasAnyRemoteSyncRows: hasAnyRemoteSyncRows ?? () async => false,
      databaseFileResolver:
          databaseFileResolver ??
          (identity) async => identity.isGuest ? guestFile : targetFile,
      encryptedSnapshotCreator: (source, destination, _) async {
        if (await destination.exists()) await destination.delete();
        await source.copy(destination.path);
      },
      portableSnapshotCreator:
          portableSnapshotCreator ??
          (source, destination, _) async {
            if (await destination.exists()) await destination.delete();
            await source.copy(destination.path);
          },
      attachmentRootResolver: (identity) async =>
          identity.isGuest ? guestAttachments : targetAttachments,
      agentWorkspaceRootResolver: (identity) async =>
          identity.isGuest ? guestAgentWorkspaces : targetAgentWorkspaces,
      projectVaultRootResolver: (identity) async =>
          identity.isGuest ? guestProjectVaults : targetProjectVaults,
      workspaceRootResolver: platformWorkspaceRoots
          ? null
          : (identity) async => identity.isGuest
                ? guestRuntimeWorkspace
                : targetRuntimeWorkspace,
      isSyncConfirmationRequired: isSyncConfirmationRequired,
      clearSyncConfirmation: clearSyncConfirmation,
      choiceWriter: choiceWriter,
      diagnosticLogger: diagnosticLogger,
      guestSecureStorage: guestSecureStorage,
      targetSecureStorage: targetSecureStorage,
    );
  }

  Future<LegacyGuestImportResult> runStartupAutomaticImport(
    LegacyGuestWorkspaceService service,
  ) async {
    final container = ProviderContainer(
      overrides: [
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
      ],
    );
    try {
      return await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();
    } finally {
      container.dispose();
    }
  }

  Future<LegacyGuestSyncConfirmationResult> runStartupOwnedMirrorResume(
    LegacyGuestWorkspaceService service,
  ) async {
    final container = ProviderContainer(
      overrides: [
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
      ],
    );
    try {
      return await container
          .read(legacyGuestWorkspaceOwnedMirrorResumerProvider)
          .call();
    } finally {
      container.dispose();
    }
  }

  Future<void> expectSuccessfulAutomaticImport({
    required LegacyGuestWorkspaceService service,
    required LegacyGuestImportResult result,
    required List<int> guestBytesBefore,
    required int expectedMeaningfulRows,
    required _WorkspaceCounts expectedCounts,
    required int expectedCopiedAssets,
    // A user-confirmed import completes identically to an automatic one; only
    // the recorded choice differs. Cloud-linked pre-label workspaces take the
    // confirmed path by design.
    LegacyGuestWorkspaceChoice expectedChoice =
        LegacyGuestWorkspaceChoice.automaticImportCompleted,
  }) async {
    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    expect(result.importedRowCount, expectedMeaningfulRows);
    expect(result.copiedAssetCount, expectedCopiedAssets);
    expect(result.rollbackSnapshotRetained, isTrue);
    expect(result.requiresSyncConfirmation, isTrue);
    expect(await service.getChoice(), expectedChoice);
    expect(await guestFile.readAsBytes(), guestBytesBefore);

    final recoverySnapshot = File(
      p.join(
        root.path,
        'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
      ),
    );
    await AppDatabase.validateRestoreCandidate(recoverySnapshot);
    final rollbackSnapshot = File(
      '${targetFile.path}.pre-legacy-import.snapshot',
    );
    expect(await rollbackSnapshot.exists(), isTrue);
    await AppDatabase.validateRestoreCandidate(
      rollbackSnapshot,
      requireCurrentSchema: true,
    );

    final preferences = await SharedPreferences.getInstance();
    final checkpointKey = preferences.getKeys().singleWhere(
      (key) => key.contains('legacy_guest_import_checkpoint_v1'),
    );
    final checkpoint =
        jsonDecode(preferences.getString(checkpointKey)!)
            as Map<String, dynamic>;
    expect(
      checkpoint['stage'],
      LegacyGuestImportStage.persistingCompletion.name,
    );
    expect(checkpoint['status'], 'completed');
    expect(checkpoint['count'], expectedMeaningfulRows);

    final imported = await _openDatabase(targetFile, targetIdentity);
    expect(await _workspaceCounts(imported), expectedCounts);
    expect(await imported.select(imported.syncQueue).get(), isEmpty);
    await imported.close();
  }

  ProviderContainer buildAutomaticImportContainer(
    LegacyGuestWorkspaceService service,
    SentryService sentry, {
    LegacyGuestWorkspaceChoice? choice,
    bool automaticImportEligible = true,
  }) {
    return ProviderContainer(
      overrides: [
        legacyGuestWorkspaceDetectionProvider.overrideWith(
          (ref) async => LegacyGuestWorkspaceDetection(
            hasLegacyData: true,
            rowCount: 1,
            targetIsEmpty: true,
            choice: choice,
            automaticImportEligible: automaticImportEligible,
          ),
        ),
        legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
        sentryServiceProvider.overrideWithValue(sentry),
      ],
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secureStore = <String, String>{};
    failSecureWriteKey = null;
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final arguments =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          final key = arguments['key'] as String?;
          switch (call.method) {
            case 'read':
              return secureStore[key];
            case 'write':
              if (key == failSecureWriteKey) {
                throw PlatformException(code: 'forced_secure_write_failure');
              }
              secureStore[key!] = arguments['value'] as String;
              return null;
            case 'delete':
              secureStore.remove(key);
              return null;
            case 'readAll':
              return Map<String, String>.from(secureStore);
            case 'deleteAll':
              secureStore.clear();
              return null;
            case 'containsKey':
              return secureStore.containsKey(key);
            default:
              return null;
          }
        });
    root = await Directory.systemTemp.createTemp('legacy-guest-import-test-');
    guestFile = File(p.join(root.path, 'chatapp.sqlite'));
    targetIdentity = LocalDataIdentity.authenticated('target-user-id');
    targetFile = File(
      p.join(root.path, 'chatapp.account.${targetIdentity.namespace}.sqlite'),
    );
    guestAttachments = Directory(p.join(root.path, 'attachments'));
    targetAttachments = Directory(
      p.join(root.path, 'attachments', 'accounts', targetIdentity.namespace),
    );
    guestAgentWorkspaces = Directory(p.join(root.path, 'agent_workspaces'));
    targetAgentWorkspaces = Directory(
      p.join(
        root.path,
        'agent_workspaces',
        'accounts',
        targetIdentity.namespace,
      ),
    );
    guestProjectVaults = Directory(p.join(root.path, 'project_vaults'));
    targetProjectVaults = Directory(
      p.join(root.path, 'project_vaults', 'accounts', targetIdentity.namespace),
    );
    guestRuntimeWorkspace = Directory(
      p.join(root.path, 'workspace_v2', 'guest'),
    );
    targetRuntimeWorkspace = Directory(
      p.join(root.path, 'workspace_v2', 'accounts', targetIdentity.namespace),
    );
    await guestRuntimeWorkspace.create(recursive: true);
    await targetRuntimeWorkspace.create(recursive: true);
    await guestAttachments.create(recursive: true);
    await targetAttachments.create(recursive: true);
    await guestAgentWorkspaces.create(recursive: true);
    await targetAgentWorkspaces.create(recursive: true);
    await guestProjectVaults.create(recursive: true);
    await targetProjectVaults.create(recursive: true);
    guard = SyncIdentityGuard(
      identity: targetIdentity,
      currentSupabaseUserId: () => 'target-user-id',
    );
  });

  tearDown(() async {
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  for (final imported in [false, true]) {
    test(
      'lost settings block upload until import check, imported $imported',
      () async {
        SharedPreferences.setMockInitialValues({
          'desktop_settings_lost_v1': true,
        });
        final database = await _openDatabase(targetFile, targetIdentity);
        addTearDown(database.close);
        if (imported) {
          await database.customStatement(
            "INSERT INTO sync_state (entity_type, sync_enabled) VALUES ('__legacy_guest_import_v1__', 0)",
          );
        }
        final gate = SharedPreferencesLocalDataSyncConfirmationPersistence();
        expect(await gate.isRequired(targetIdentity), isTrue);
        expect(await gate.isRequired(const LocalDataIdentity.guest()), isFalse);
        final service = buildService(database);
        await service.detect();
        expect(await gate.isRequired(targetIdentity), imported);
        if (imported) {
          expect((await service.confirmSync()).confirmed, isTrue);
          expect(await gate.isRequired(targetIdentity), isFalse);
        }
        expect(
          await gate.isRequired(LocalDataIdentity.authenticated('second')),
          isTrue,
        );
      },
    );
  }

  for (final childLink in [false, true]) {
    test(
      childLink
          ? 'runtime import refuses a child link below its trusted root'
          : 'runtime import trusts its root below a linked ancestor',
      () async {
        final real = guestRuntimeWorkspace;
        final alias = await Link(
          p.join(root.path, 'runtime-alias'),
        ).create(real.parent.path);
        guestRuntimeWorkspace = Directory(p.join(alias.path, 'guest'));
        final guest = await _openDatabase(
          guestFile,
          const LocalDataIdentity.guest(),
        );
        await _seedRuntimeFile(guest, guestRuntimeWorkspace);
        final outside = await File(
          p.join(root.path, 'outside-runtime.blob'),
        ).writeAsBytes([4, 5, 6]);
        if (childLink) {
          final row = (await guest.select(guest.workspaceFiles).get()).single;
          final source = File(
            WorkspaceStoragePaths(
              guestRuntimeWorkspace,
            ).absolute(row.storagePath),
          );
          await source.delete();
          await Link(source.path).create(outside.path);
        }
        await guest.close();
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(target);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();
        if (childLink) {
          expect(
            result.outcome,
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
          expect(await outside.readAsBytes(), [4, 5, 6]);
          expect(await target.select(target.workspaceFiles).get(), isEmpty);
          await target.close();
          return;
        }
        expect(result.succeeded, isTrue, reason: result.outcome.name);
        final imported = await _openDatabase(targetFile, targetIdentity);
        addTearDown(imported.close);
        final row =
            (await imported.select(imported.workspaceFiles).get()).single;
        expect(
          await File(
            WorkspaceStoragePaths(
              targetRuntimeWorkspace,
            ).absolute(row.storagePath),
          ).readAsBytes(),
          [4, 5, 6],
        );
      },
    );
  }

  for (final parentLink in [false, true]) {
    test(
      'platform runtime import ${parentLink ? 'refuses a linked storage parent' : 'trusts an aliased app root'}',
      () async {
        final oldPaths = PathProviderPlatform.instance;
        AppDirectories.clearCache();
        addTearDown(() {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = oldPaths;
        });
        if (parentLink) {
          final outside = await guestRuntimeWorkspace.parent.rename(
            p.join(root.path, 'outside-workspace'),
          );
          await Link(p.join(root.path, 'workspace_v2')).create(outside.path);
          PathProviderPlatform.instance = _RuntimePlatformPaths(root.path);
        } else {
          final alias = await Link(
            p.join(root.path, 'app-alias'),
          ).create(root.path);
          PathProviderPlatform.instance = _RuntimePlatformPaths(alias.path);
        }
        final guest = await _openDatabase(
          guestFile,
          const LocalDataIdentity.guest(),
        );
        await _seedRuntimeFile(guest, guestRuntimeWorkspace);
        await guest.close();
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(target, platformWorkspaceRoots: true);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();
        if (parentLink) {
          expect(
            result.outcome,
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
          expect(
            await File(
              p.join(
                root.path,
                'outside-workspace',
                'guest',
                _runtimeUuid,
                '2.blob',
              ),
            ).readAsBytes(),
            [4, 5, 6],
          );
          await target.close();
        } else {
          expect(result.succeeded, isTrue, reason: result.outcome.name);
          final imported = await _openDatabase(targetFile, targetIdentity);
          addTearDown(imported.close);
          final row =
              (await imported.select(imported.workspaceFiles).get()).single;
          expect(
            await File(
              WorkspaceStoragePaths(
                targetRuntimeWorkspace,
              ).absolute(row.storagePath),
            ).readAsBytes(),
            [4, 5, 6],
          );
        }
      },
    );
  }

  _runtimeImportRegressions(
    () => _RuntimeImportFixture(
      guestFile: guestFile,
      targetFile: targetFile,
      identity: targetIdentity,
      guestRoot: guestRuntimeWorkspace,
      targetRoot: targetRuntimeWorkspace,
      guestProjectRoot: guestProjectVaults,
      buildService: buildService,
    ),
  );

  for (final completed in [false, true]) {
    test(
      'orphan sweep reclaims three killed imports completed=$completed',
      () async {
        final target = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: targetIdentity,
        );
        addTearDown(target.close);
        final service = buildService(target);
        if (completed) {
          await service.recordChoice(
            LegacyGuestWorkspaceChoice.importCompleted,
          );
        }
        final stages = [
          for (final token in ['111-1000', '222-2000', '333-3000'])
            File('${targetFile.path}.legacy-import-stage-$token'),
        ];
        for (final stage in stages) {
          await stage.writeAsBytes(List.filled(4096, 42));
        }
        await service.detect();
        for (final stage in stages) {
          expect(await stage.exists(), isFalse, reason: stage.path);
        }
      },
    );
  }

  test('orphan sweep preserves unrelated files and non-files', () async {
    final target = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: targetIdentity,
    );
    addTearDown(target.close);
    final service = buildService(target);
    final retained = [
      targetFile,
      File('${targetFile.path}-wal'),
      File('${targetFile.path}-shm'),
      File('${targetFile.path}.pre-legacy-import.snapshot'),
      File(
        p.join(
          root.path,
          'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
        ),
      ),
      File(
        p.join(root.path, 'chatapp.other.sqlite.legacy-import-stage-999-9999'),
      ),
      File('${targetFile.path}.legacy-import-stage-notatoken'),
    ];
    for (final file in retained) {
      await file.writeAsString('keep');
    }
    final directory = await Directory(
      '${targetFile.path}.legacy-import-stage-444-4000',
    ).create();
    final link = await Link(
      '${targetFile.path}.legacy-import-stage-555-5000',
    ).create(retained.last.path);
    final orphan = await File(
      '${targetFile.path}.legacy-import-stage-111-1000',
    ).writeAsString('orphan');
    await service.detect();
    for (final file in retained) {
      expect(await file.readAsString(), 'keep');
    }
    expect(await directory.exists(), isTrue);
    expect(await link.exists(), isTrue);
    expect(await orphan.exists(), isFalse);
  });

  test('orphan sweep failure does not block completed detection', () async {
    final target = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: targetIdentity,
    );
    addTearDown(target.close);
    final service = buildService(
      target,
      databaseFileResolver: (identity) async {
        throw const FileSystemException('forced resolver failure');
      },
    );
    await service.recordChoice(LegacyGuestWorkspaceChoice.importCompleted);
    expect(
      (await service.detect()).choice,
      LegacyGuestWorkspaceChoice.importCompleted,
    );
  });

  test('orphan sweep returns quietly for a missing directory', () async {
    final target = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: targetIdentity,
    );
    addTearDown(target.close);
    final service = buildService(
      target,
      databaseFileResolver: (identity) async {
        return File(p.join(root.path, 'absent', p.basename(targetFile.path)));
      },
    );
    await service.recordChoice(LegacyGuestWorkspaceChoice.importCompleted);
    expect(
      (await service.detect()).choice,
      LegacyGuestWorkspaceChoice.importCompleted,
    );
  });

  test(
    'guest adoption strips authority only from installed portable candidate',
    () async {
      const original =
          '{"hermesTransferBinding":{"grant":"guest-device"},"ordinary":null,"nested":{"hermesTransferBinding":7}}';
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(guest);
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'guest history',
        syncId: 'guest-sync-id',
        requestMetadata: original,
      );
      await guest.close();
      final before = await guestFile.readAsBytes();
      final target = await _openDatabase(targetFile, targetIdentity);
      addTearDown(target.close);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();
      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(result.rollbackSnapshotRetained, isTrue);
      expect(await guestFile.readAsBytes(), before);
      final installed = await _openDatabase(targetFile, targetIdentity);
      try {
        final adopted = await (installed.select(
          installed.messages,
        )..where((row) => row.id.equals(message.id))).getSingle();
        expect(adopted.content, 'guest history');
        expect(
          adopted.requestMetadata,
          '{"ordinary":null,"nested":{"hermesTransferBinding":7}}',
        );
        expect(
          adopted.syncId,
          isNull,
        ); // Existing cross-account adoption contract.
      } finally {
        await installed.close();
      }
      final recovery = File(
        p.join(
          root.path,
          'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
        ),
      );
      await AppDatabase.inspectFileReadOnly(recovery, (candidate) async {
        final rows = await candidate.select(candidate.messages).get();
        expect(
          rows.singleWhere((row) => row.id == message.id).requestMetadata,
          original,
        );
      });
    },
  );

  test(
    'failed guest preparation leaves source and target authority unchanged',
    () async {
      const original =
          '{"hermesTransferBinding":{"grant":"guest-device"},"keep":true}';
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(guest);
      await insertTestMessage(
        guest,
        conversationId: conversation.id,
        requestMetadata: original,
      );
      await guest.close();
      final before = await guestFile.readAsBytes();
      final target = await _openDatabase(targetFile, targetIdentity);
      addTearDown(target.close);
      final service = buildService(
        target,
        afterPrepare: () async {
          throw StateError('candidate publication refused');
        },
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();
      expect(result.succeeded, isFalse);
      expect(await guestFile.readAsBytes(), before);
      expect(await target.select(target.messages).get(), isEmpty);
      final recovery = File(
        p.join(
          root.path,
          'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
        ),
      );
      await AppDatabase.inspectFileReadOnly(recovery, (candidate) async {
        expect(
          (await candidate.select(candidate.messages).get())
              .single
              .requestMetadata,
          original,
        );
      });
    },
  );

  test('orphan sweep preserves the live import stage during detect', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest);
    await guest.close();
    final target = await _openDatabase(targetFile, targetIdentity);
    addTearDown(target.close);
    late LegacyGuestWorkspaceService service;
    File? activeStage;
    service = buildService(
      target,
      portableSnapshotCreator: (source, destination, _) async {
        await source.copy(destination.path);
        activeStage = destination;
        await service.detect();
        expect(await destination.exists(), isTrue);
      },
    );
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
    final result = await service.importGuestWorkspace();
    expect(activeStage, isNotNull);
    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    expect(await activeStage!.exists(), isFalse);
  });

  test(
    'owned stage cleanup preserves unrelated stages across asset directories',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(guest);
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
      );
      final stale = <File>[];
      final unrelated = <File>[];
      for (var i = 0; i < 3; i++) {
        final bytes = [1, 2, i];
        final source = await File(
          p.join(guestAttachments.path, 'asset$i.txt'),
        ).writeAsBytes(bytes);
        final id = await guest
            .into(guest.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: message.id,
                filePath: source.path,
                fileName: 'asset$i.txt',
                type: AttachmentType.document,
                fileSize: bytes.length,
              ),
            );
        final destination = File(
          p.join(
            targetAttachments.path,
            'messages',
            '${message.id}',
            'attachments',
            '$id',
            'file',
            '${sha256.convert(bytes).toString().substring(0, 16)}-asset$i.txt',
          ),
        );
        await destination.parent.create(recursive: true);
        stale.add(
          await File('${destination.path}.import-123').writeAsString('stale'),
        );
        unrelated.add(
          await File(
            p.join(destination.parent.path, 'unrelated.import-123'),
          ).writeAsString('keep'),
        );
      }
      final runId = await guest
          .into(guest.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Run',
              query: 'Import',
              status: AgentRunStatus.completed,
            ),
          );
      final source = await File(
        p.join(guestAgentWorkspaces.path, 'source.txt'),
      ).writeAsBytes([4, 5, 6]);
      final id = await guest
          .into(guest.agentWorkspaceFiles)
          .insert(
            AgentWorkspaceFilesCompanion.insert(
              runId: runId,
              filePath: source.path,
              fileName: 'source.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: 3,
            ),
          );
      final destination = File(
        p.join(
          targetAgentWorkspaces.path,
          'workspace-files',
          '$id',
          '${sha256.convert([4, 5, 6]).toString().substring(0, 16)}-source.txt',
        ),
      );
      await destination.parent.create(recursive: true);
      stale.add(
        await File('${destination.path}.import-123').writeAsString('stale'),
      );
      await guest.close();
      final target = await _openDatabase(targetFile, targetIdentity);
      addTearDown(target.close);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();
      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(result.copiedAssetCount, 4);
      for (final file in stale) {
        expect(await file.exists(), isFalse);
      }
      for (final file in unrelated) {
        expect(await file.readAsString(), 'keep');
      }
    },
  );

  test('successful import reports stage entries in pipeline order', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Progress stage order');
    await guest.close();
    final reports = <LegacyGuestImportProgress>[];
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target, progressReporter: reports.add);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();

    expect(result.succeeded, isTrue);
    final stageEntries = <LegacyGuestImportStage>[];
    for (final report in reports) {
      if (stageEntries.isEmpty || stageEntries.last != report.stage) {
        stageEntries.add(report.stage);
      }
    }
    expect(stageEntries, [
      LegacyGuestImportStage.validatingSource,
      LegacyGuestImportStage.creatingRecoverySnapshot,
      LegacyGuestImportStage.inspectingRecoverySnapshot,
      LegacyGuestImportStage.verifyingEmptyTarget,
      LegacyGuestImportStage.creatingPortableStage,
      LegacyGuestImportStage.openingPortableStage,
      LegacyGuestImportStage.preparingAttachmentFiles,
      LegacyGuestImportStage.preparingAgentFiles,
      LegacyGuestImportStage.preparingProjectFiles,
      LegacyGuestImportStage.disablingImportedSync,
      LegacyGuestImportStage.validatingPortableStage,
      LegacyGuestImportStage.recheckingTarget,
      LegacyGuestImportStage.preservingBuiltInPrompts,
      LegacyGuestImportStage.validatingPreparedDatabase,
      LegacyGuestImportStage.creatingTargetRollback,
      LegacyGuestImportStage.copyingOwnedFiles,
      LegacyGuestImportStage.markingSyncConfirmation,
      LegacyGuestImportStage.replacingDatabaseFile,
      LegacyGuestImportStage.persistingCompletion,
    ]);
  });

  test('owned file progress advances from zero through the total', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final conversation = await insertTestConversation(
      guest,
      title: 'File progress',
    );
    final message = await insertTestMessage(
      guest,
      conversationId: conversation.id,
      content: 'Two files',
    );
    for (var index = 0; index < 2; index++) {
      final source = File(p.join(guestAttachments.path, 'file-$index.txt'));
      await source.writeAsBytes([index, index + 1]);
      await guest
          .into(guest.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: source.path,
              fileName: p.basename(source.path),
              type: AttachmentType.document,
              fileSize: 2,
            ),
          );
    }
    await guest.close();
    final reports = <LegacyGuestImportProgress>[];
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target, progressReporter: reports.add);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();

    expect(result.succeeded, isTrue);
    final fileReports = reports
        .where(
          (report) =>
              report.stage == LegacyGuestImportStage.copyingOwnedFiles &&
              report.processed != null,
        )
        .toList();
    expect(fileReports.map((report) => report.processed), [0, 1, 2]);
    expect(fileReports.map((report) => report.total).toSet(), {2});
  });

  test('every import stage maps to a user-facing phase', () {
    final mappedPhases = {
      for (final stage in LegacyGuestImportStage.values) stage.phase,
    };

    expect(mappedPhases, LegacyGuestImportPhase.values.toSet());
    for (final stage in LegacyGuestImportStage.values) {
      expect(stage.phase, isA<LegacyGuestImportPhase>());
    }
  });

  test('unversioned exhausted attempts belong to an older version', () async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(
      localDataPreferenceKey(
        targetIdentity,
        'legacy_guest_workspace_automatic_attempt_count_v1',
      ),
      2,
    );
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);

    final detection = await service.detect();

    expect(detection.automaticImportAttemptsExhausted, isTrue);
    expect(detection.automaticImportAttemptsExhaustedOnCurrentVersion, isFalse);
    expect(
      detection.automaticImportAttemptsExhaustedOnOlderOrUnknownVersion,
      isTrue,
    );
    await target.close();
  });

  test('current-version exhausted attempts remain current failures', () async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(
      localDataPreferenceKey(
        targetIdentity,
        'legacy_guest_workspace_automatic_attempt_count_v1',
      ),
      2,
    );
    await preferences.setString(
      localDataPreferenceKey(
        targetIdentity,
        'legacy_guest_workspace_automatic_attempt_version_v1',
      ),
      _testAppVersion,
    );
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);

    final detection = await service.detect();

    expect(detection.automaticImportAttemptsExhausted, isTrue);
    expect(detection.automaticImportAttemptsExhaustedOnCurrentVersion, isTrue);
    expect(
      detection.automaticImportAttemptsExhaustedOnOlderOrUnknownVersion,
      isFalse,
    );
    await target.close();
  });

  test(
    'detection offers import only while the account target is empty',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Quarantined Guest content');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final emptyDetection = await service.detect();
      expect(emptyDetection.hasLegacyData, isTrue);
      expect(emptyDetection.targetIsEmpty, isTrue);
      expect(emptyDetection.automaticImportEligible, isTrue);

      await insertTestConversation(target, title: 'Existing account content');
      final occupiedDetection = await service.detect();
      expect(occupiedDetection.hasLegacyData, isTrue);
      expect(occupiedDetection.targetIsEmpty, isFalse);
      expect(occupiedDetection.automaticImportEligible, isFalse);
      await target.close();
    },
  );

  test('each meaningful table makes an empty target occupied', () async {
    final target = AppDatabase.forTesting(
      NativeDatabase.memory(logStatements: true),
      localDataIdentity: targetIdentity,
    );
    addTearDown(target.close);
    final service = buildService(target);
    final statements = <String>[];
    final empty = await runZoned(
      service.detect,
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => statements.add(line),
      ),
    );
    expect(empty.targetIsEmpty, isTrue);
    expect(statements.any((line) => line.contains('SELECT EXISTS(')), isTrue);
    expect(statements.any((line) => line.contains('SELECT COUNT(*)')), isFalse);
    await target.customStatement('PRAGMA foreign_keys = OFF');
    await target.customStatement('PRAGMA ignore_check_constraints = ON');

    const tables = <String>[
      'folders',
      'conversations',
      'messages',
      'attachments',
      'citations',
      'search_images',
      'cost_events',
      'projects',
      'agent_runs',
      'agent_run_steps',
      'agent_workspace_files',
      'agent_artifact_revisions',
      'agent_run_sources',
      'agent_memories',
      'project_files',
      'project_file_revisions',
      'connector_accounts',
      'connector_items',
      'connector_sync_cursors',
      'tool_data',
      'system_prompts',
      'agent_skill_recipes',
    ];
    await runZoned(
      () async {
        for (final table in tables) {
          final columns = await target
              .customSelect('PRAGMA table_info($table)')
              .get();
          final required = columns.where((column) {
            return column.read<int>('notnull') == 1 &&
                column.read<int>('pk') == 0 &&
                column.data['dflt_value'] == null;
          }).toList();
          final names = <String>[
            ...required.map((column) => column.read<String>('name')),
            if (table == 'system_prompts' || table == 'agent_skill_recipes')
              'is_built_in',
            if (table == 'system_prompts') 'is_deleted',
          ];
          final values = <String>[
            ...required.map((column) {
              final type = column.read<String>('type').toUpperCase();
              if (type.contains('INT') || type.contains('BOOL')) return '1';
              if (type.contains('BLOB')) return "x'01'";
              if (type.contains('REAL') || type.contains('DOUBLE')) return '1';
              return "'fixture'";
            }),
            if (table == 'system_prompts' || table == 'agent_skill_recipes')
              '0',
            if (table == 'system_prompts') '0',
          ];
          await target.customStatement(
            'INSERT INTO $table (${names.join(', ')}) VALUES (${values.join(', ')})',
          );
          expect(
            (await service.detect()).targetIsEmpty,
            isFalse,
            reason: table,
          );
          await target.customStatement('DELETE FROM $table');
          expect((await service.detect()).targetIsEmpty, isTrue, reason: table);
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {},
      ),
    );
  });

  group('Guest backup carry-over', () {
    test(
      'confirmed workspace import activates account encryption and schedule',
      () async {
        final guest = await _openDatabase(
          guestFile,
          const LocalDataIdentity.guest(),
        );
        await insertTestConversation(guest, title: 'Guest conversation');
        await guest.close();
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(guestStorage: guestStorage);
        await seedFreshTargetBackupDefaults();
        final preferences = await SharedPreferences.getInstance();
        expect(await targetStorage.hasBackupEncryptionKey(), isFalse);
        expect(
          preferences.getBool(
            localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          ),
          isFalse,
        );
        expect(
          hasScheduledBackupConfiguration(preferences, targetIdentity),
          isTrue,
        );
        expect(
          readScheduledBackupSettingsForIdentity(
            preferences,
            targetIdentity,
          ).enabled,
          isFalse,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );

        final detection = await service.detect();
        expect(detection.hasBackupConfiguration, isTrue);
        expect(detection.automaticImportEligible, isFalse);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();

        expect(
          result.outcome,
          LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
        );
        expect(await targetStorage.hasBackupEncryptionKey(), isTrue);
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isTrue,
        );
        expect(
          preferences.getBool(
            localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          ),
          isTrue,
        );
        final importedSchedule = readScheduledBackupSettingsForIdentity(
          preferences,
          targetIdentity,
        );
        expect(importedSchedule.enabled, isTrue);
        expect(importedSchedule.frequency, BackupFrequency.daily);
        expect(importedSchedule.preferredHour, 4);

        final workManager = _RecordingMobileBackupWorkManager();
        await MobileBackupScheduler(
          identity: targetIdentity,
          workManager: workManager,
        ).rebindActiveIdentity();
        expect(workManager.registrations, hasLength(1));
      },
    );

    test(
      'false account encryption preference alone does not block carry-over',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final preferences = await SharedPreferences.getInstance();
        await preferences.setBool(
          localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          false,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();

        expect(result.outcome, LegacyGuestImportOutcome.imported);
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isTrue,
        );
        await target.close();
      },
    );

    test(
      'disabled default account schedule alone does not block carry-over',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final scheduler = MobileBackupScheduler(
          identity: targetIdentity,
          workManager: _RecordingMobileBackupWorkManager(),
        );
        await scheduler.saveSettings(const ScheduledBackupSettings());
        await scheduler.rebindActiveIdentity();
        final preferences = await SharedPreferences.getInstance();
        expect(
          hasScheduledBackupConfiguration(preferences, targetIdentity),
          isTrue,
        );
        expect(
          readScheduledBackupSettingsForIdentity(
            preferences,
            targetIdentity,
          ).enabled,
          isFalse,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();

        expect(result.outcome, LegacyGuestImportOutcome.imported);
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isTrue,
        );
        await target.close();
      },
    );

    test(
      'orphaned account verifier and marker alone do not block carry-over',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        await targetStorage.write(
          'backup_encryption_verifier',
          'orphaned verifier',
        );
        await targetStorage.write(
          'backup_v2_keywrap_migrated_at',
          '2026-07-29T00:00:00.000Z',
        );
        expect(
          await targetStorage.hasAnyBackupEncryptionConfiguration(),
          isTrue,
        );
        expect(await targetStorage.hasBackupEncryptionKey(), isFalse);
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();

        expect(result.outcome, LegacyGuestImportOutcome.imported);
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isTrue,
        );
        await target.close();
      },
    );

    test('account key material alone blocks carry-over', () async {
      final guestStorage = secureStorage(const LocalDataIdentity.guest());
      final targetStorage = secureStorage(targetIdentity);
      await configureGuestBackup(guestStorage: guestStorage);
      await targetStorage.saveBackupEncryptionKey('account passphrase');
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        guestSecureStorage: guestStorage,
        targetSecureStorage: targetStorage,
      );

      final detection = await service.detect();
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();

      expect(detection.hasTargetBackupConflict, isTrue);
      expect(
        result.outcome,
        LegacyGuestImportOutcome.backupConfigurationConflict,
      );
      expect(
        await targetStorage.verifyBackupEncryptionPassword(
          'account passphrase',
        ),
        isTrue,
      );
      expect(
        await targetStorage.verifyBackupEncryptionPassword(
          'guest backup passphrase',
        ),
        isFalse,
      );
      await target.close();
    });

    test(
      'enabled account encryption preference alone blocks carry-over',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(guestStorage: guestStorage);
        final preferences = await SharedPreferences.getInstance();
        await preferences.setBool(
          localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          true,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );

        final detection = await service.detect();
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();

        expect(detection.hasTargetBackupConflict, isTrue);
        expect(
          result.outcome,
          LegacyGuestImportOutcome.backupConfigurationConflict,
        );
        expect(await targetStorage.hasBackupEncryptionKey(), isFalse);
        expect(
          preferences.getBool(
            localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          ),
          isTrue,
        );
        await target.close();
      },
    );

    test('enabled account schedule alone blocks carry-over', () async {
      final guestStorage = secureStorage(const LocalDataIdentity.guest());
      final targetStorage = secureStorage(targetIdentity);
      await configureGuestBackup(guestStorage: guestStorage);
      final preferences = await SharedPreferences.getInstance();
      const accountSchedule = ScheduledBackupSettings(
        enabled: true,
        frequency: BackupFrequency.monthly,
        preferredHour: 6,
        targets: {BackupTarget.local},
      );
      await writeScheduledBackupSettingsForIdentity(
        preferences,
        targetIdentity,
        accountSchedule,
      );
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        guestSecureStorage: guestStorage,
        targetSecureStorage: targetStorage,
      );

      final detection = await service.detect();
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();

      expect(detection.hasTargetBackupConflict, isTrue);
      expect(
        result.outcome,
        LegacyGuestImportOutcome.backupConfigurationConflict,
      );
      expect(await targetStorage.hasBackupEncryptionKey(), isFalse);
      expect(
        readScheduledBackupSettingsForIdentity(
          preferences,
          targetIdentity,
        ).frequency,
        BackupFrequency.monthly,
      );
      await target.close();
    });

    test(
      'validated backup material is importable with no Guest database file',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );

        final detection = await service.detect();

        expect(await guestFile.exists(), isFalse);
        expect(detection.hasLegacyData, isTrue);
        expect(detection.rowCount, 0);
        expect(detection.hasBackupConfiguration, isTrue);
        expect(detection.automaticImportEligible, isFalse);

        await guestStorage.deleteBackupEncryptionKey();
        final inconsistentDetection = await service.detect();
        expect(inconsistentDetection.hasLegacyData, isFalse);
        expect(inconsistentDetection.hasBackupConfiguration, isFalse);
        await target.close();
      },
    );

    test(
      'partial secure-storage failure restores an empty account bundle',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await guestStorage.write(
          'backup_encryption_key',
          'guest backup passphrase',
        );
        await guestStorage.ensureBackupEncryptionVerifier();
        final verifier = secureStore['backup_encryption_verifier']!;
        await configureGuestBackup(guestStorage: guestStorage);
        await guestStorage.write('backup_encryption_verifier', verifier);
        failSecureWriteKey = targetStorage.physicalKeyForTesting(
          'backup_encryption_verifier',
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();

        expect(
          result.outcome,
          LegacyGuestImportOutcome.installFailedRolledBack,
        );
        expect(
          await targetStorage.hasAnyBackupEncryptionConfiguration(),
          false,
        );
        final preferences = await SharedPreferences.getInstance();
        expect(
          preferences.containsKey(
            localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          ),
          isFalse,
        );
        expect(
          hasScheduledBackupConfiguration(preferences, targetIdentity),
          isFalse,
        );
        expect(await guestStorage.hasBackupEncryptionKey(), isTrue);
        await target.close();
      },
    );

    test(
      'interrupted sidecar carry-over rolls back the key it installed',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
          replaceDatabase:
              ({
                required prepare,
                required install,
                required canResumePreviousDatabase,
                finalizeBeforeCommit,
                rollbackSidecars,
                onStage,
              }) async {
                await prepare();
                await install();
                return const LocalDataPartitionOperationResult.failed(
                  recoveredPreviousDatabase: false,
                  errorCode: 'simulated_process_interruption',
                );
              },
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final interrupted = await service.importGuestWorkspace();

        expect(
          interrupted.outcome,
          LegacyGuestImportOutcome.installFailedBlocked,
        );
        expect(await targetStorage.hasBackupEncryptionKey(), isTrue);

        final detectionAfterRestart = await service.detect();

        expect(detectionAfterRestart.hasBackupConfiguration, isTrue);
        expect(
          await targetStorage.hasAnyBackupEncryptionConfiguration(),
          false,
        );
        expect(
          await targetStorage.read('legacy_guest_backup_carryover_journal_v1'),
          isNull,
        );
        final preferences = await SharedPreferences.getInstance();
        expect(
          hasScheduledBackupConfiguration(preferences, targetIdentity),
          isFalse,
        );
        await target.close();
      },
    );

    test(
      'stale carry-over journal preserves a replacement account key',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final diagnosticFile = File(
          p.join(root.path, 'backup-carryover-ownership-diagnostics.txt'),
        );
        await diagnosticFile.create();
        final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          diagnosticLogger: diagnosticLogger,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
          replaceDatabase:
              ({
                required prepare,
                required install,
                required canResumePreviousDatabase,
                finalizeBeforeCommit,
                rollbackSidecars,
                onStage,
              }) async {
                await prepare();
                await install();
                return const LocalDataPartitionOperationResult.failed(
                  recoveredPreviousDatabase: false,
                  errorCode: 'simulated_process_interruption',
                );
              },
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        await service.importGuestWorkspace();
        final journal = await targetStorage.read(
          'legacy_guest_backup_carryover_journal_v1',
        );
        final decodedJournal = jsonDecode(journal!) as Map<String, dynamic>;
        expect(decodedJournal['version'], 2);
        expect(decodedJournal['targetInitiallyUnconfigured'], isTrue);
        expect(decodedJournal['ownershipSalt'], isA<String>());
        expect(decodedJournal['installedKeyMaterialDigest'], isA<String>());
        final installedKeyMaterialKey = targetStorage.physicalKeyForTesting(
          'backup_v3_key_material',
        );
        final installedKeyMaterial = secureStore[installedKeyMaterialKey]!;
        expect(journal, isNot(contains(installedKeyMaterial)));

        await targetStorage.saveBackupEncryptionKey(
          'replacement account passphrase',
        );
        final preferences = await SharedPreferences.getInstance();
        await preferences.setBool(
          localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          true,
        );
        const replacementSchedule = ScheduledBackupSettings(
          enabled: true,
          frequency: BackupFrequency.monthly,
          preferredHour: 7,
          targets: {BackupTarget.local},
        );
        await writeScheduledBackupSettingsForIdentity(
          preferences,
          targetIdentity,
          replacementSchedule,
        );

        await service.detect();

        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'replacement account passphrase',
          ),
          isTrue,
        );
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isFalse,
        );
        expect(
          preferences.getBool(
            localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          ),
          isTrue,
        );
        final retainedSchedule = readScheduledBackupSettingsForIdentity(
          preferences,
          targetIdentity,
        );
        expect(retainedSchedule.enabled, replacementSchedule.enabled);
        expect(retainedSchedule.frequency, replacementSchedule.frequency);
        expect(
          retainedSchedule.preferredHour,
          replacementSchedule.preferredHour,
        );
        expect(retainedSchedule.targets, replacementSchedule.targets);
        expect(
          await targetStorage.read('legacy_guest_backup_carryover_journal_v1'),
          journal,
        );
        await diagnosticLogger.waitForPendingWrites();
        expect(
          await diagnosticFile.readAsString(),
          contains(
            'event=storage.legacy_guest_journal.degraded '
            'check=installed_key_mismatch',
          ),
        );
        await target.close();
      },
    );

    test('legacy journal preserves an unowned account key', () async {
      final guestStorage = secureStorage(const LocalDataIdentity.guest());
      final targetStorage = secureStorage(targetIdentity);
      await configureGuestBackup(guestStorage: guestStorage, scheduled: false);
      await targetStorage.saveBackupEncryptionKey('account passphrase');
      const legacyJournal = '{"version":1}';
      await targetStorage.write(
        'legacy_guest_backup_carryover_journal_v1',
        legacyJournal,
      );
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        guestSecureStorage: guestStorage,
        targetSecureStorage: targetStorage,
      );

      await service.detect();

      expect(
        await targetStorage.verifyBackupEncryptionPassword(
          'account passphrase',
        ),
        isTrue,
      );
      expect(
        await targetStorage.read('legacy_guest_backup_carryover_journal_v1'),
        legacyJournal,
      );
      await target.close();
    });

    test(
      'existing account backup configuration is never overwritten',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(guestStorage: guestStorage);
        await targetStorage.saveBackupEncryptionKey('account passphrase');
        final preferences = await SharedPreferences.getInstance();
        const accountSchedule = ScheduledBackupSettings(
          enabled: false,
          frequency: BackupFrequency.monthly,
          targets: {BackupTarget.local},
        );
        await preferences.setBool(
          localDataPreferenceKey(targetIdentity, 'backup_encryption_enabled'),
          true,
        );
        await writeScheduledBackupSettingsForIdentity(
          preferences,
          targetIdentity,
          accountSchedule,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );

        final detection = await service.detect();
        expect(detection.hasTargetBackupConflict, isTrue);
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
        final result = await service.importGuestWorkspace();

        expect(
          result.outcome,
          LegacyGuestImportOutcome.backupConfigurationConflict,
        );
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'account passphrase',
          ),
          isTrue,
        );
        expect(
          await targetStorage.verifyBackupEncryptionPassword(
            'guest backup passphrase',
          ),
          isFalse,
        );
        expect(
          readScheduledBackupSettingsForIdentity(
            preferences,
            targetIdentity,
          ).frequency,
          BackupFrequency.monthly,
        );
        await target.close();
      },
    );

    test('automatic choice cannot import secret-bearing Guest state', () async {
      final guestStorage = secureStorage(const LocalDataIdentity.guest());
      final targetStorage = secureStorage(targetIdentity);
      await configureGuestBackup(guestStorage: guestStorage);
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        guestSecureStorage: guestStorage,
        targetSecureStorage: targetStorage,
      );
      await service.recordChoice(
        LegacyGuestWorkspaceChoice.automaticImportRequested,
      );

      final detection = await service.detect();
      final result = await service.importGuestWorkspace();

      expect(detection.automaticImportEligible, isFalse);
      expect(result.outcome, LegacyGuestImportOutcome.explicitChoiceRequired);
      expect(await targetStorage.hasAnyBackupEncryptionConfiguration(), false);
      await target.close();
    });

    test(
      'archive encrypted as Guest restores with imported account material',
      () async {
        final guestStorage = secureStorage(const LocalDataIdentity.guest());
        final targetStorage = secureStorage(targetIdentity);
        await configureGuestBackup(
          guestStorage: guestStorage,
          scheduled: false,
        );
        final guestMaterial = await guestStorage
            .getBackupEncryptionKeyMaterial();
        final encryption = BackupEncryptionService(
          argon2idParameters: _testArgon2idParameters,
        );
        final archive = Uint8List.fromList(
          utf8.encode('portable encrypted Guest archive'),
        );
        final encrypted = await encryption.createWrappedEncryptedBackup(
          archiveData: archive,
          keyMaterial: guestMaterial!,
        );
        final target = await _openDatabase(targetFile, targetIdentity);
        final service = buildService(
          target,
          guestSecureStorage: guestStorage,
          targetSecureStorage: targetStorage,
        );
        await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

        final result = await service.importGuestWorkspace();
        final accountMaterial = await targetStorage
            .getBackupEncryptionKeyMaterial();
        final restored = await encryption.extractBackupData(
          fileData: encrypted,
          keyMaterial: accountMaterial,
        );

        expect(result.outcome, LegacyGuestImportOutcome.imported);
        expect(
          readScheduledBackupSettingsForIdentity(
            await SharedPreferences.getInstance(),
            targetIdentity,
          ).enabled,
          isFalse,
        );
        expect(restored, archive);
        await target.close();
      },
    );
  });

  test(
    'completed detection resolves only the account database for cleanup',
    () async {
      final target = await _openDatabase(targetFile, targetIdentity);
      final resolvedIdentities = <LocalDataIdentity>[];
      final service = buildService(
        target,
        databaseFileResolver: (identity) async {
          resolvedIdentities.add(identity);
          return identity.isGuest ? guestFile : targetFile;
        },
      );
      await service.recordChoice(
        LegacyGuestWorkspaceChoice.automaticImportCompleted,
      );

      final detection = await service.detect();

      expect(
        detection.choice,
        LegacyGuestWorkspaceChoice.automaticImportCompleted,
      );
      expect(detection.hasLegacyData, isFalse);
      expect(detection.automaticImportEligible, isFalse);
      expect(resolvedIdentities, [targetIdentity]);
      await target.close();
    },
  );

  test('upgrade matrix: v34 signed-in sync-disabled local-only data imports '
      'without upload work', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final conversation = await insertTestConversation(
      guest,
      title: 'Production v34 local-only conversation',
    );
    await insertTestMessage(
      guest,
      conversationId: conversation.id,
      content: 'Local-only message',
    );
    await rewindToProductionV34(guest);
    await guest.close();
    final guestBytesBefore = await guestFile.readAsBytes();

    final target = await _openDatabase(targetFile, targetIdentity);
    final diagnosticFile = File(
      p.join(root.path, 'v34-automatic-import-diagnostics.txt'),
    );
    await diagnosticFile.create();
    final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
    final service = buildService(target, diagnosticLogger: diagnosticLogger);

    final detection = await service.detect();
    expect(detection.automaticImportEligible, isTrue);
    expect(detection.rowCount, 2);
    final result = await runStartupAutomaticImport(service);

    await expectSuccessfulAutomaticImport(
      service: service,
      result: result,
      guestBytesBefore: guestBytesBefore,
      expectedMeaningfulRows: 2,
      expectedCounts: const _WorkspaceCounts(
        conversations: 1,
        messages: 1,
        attachments: 0,
      ),
      expectedCopiedAssets: 0,
    );

    final imported = await _openDatabase(targetFile, targetIdentity);
    expect(
      (await imported.select(imported.conversations).get()).single.title,
      'Production v34 local-only conversation',
    );
    expect(
      (await imported.select(imported.conversations).get()).single.pendingSync,
      isFalse,
    );
    expect(
      (await imported.select(imported.messages).get()).single.pendingSync,
      isFalse,
    );
    expect(
      await imported
          .customSelect('PRAGMA user_version')
          .map((row) => row.read<int>('user_version'))
          .getSingle(),
      AppDatabase.currentSchemaVersion,
    );
    expect(await imported.select(imported.syncQueue).get(), isEmpty);
    final uploadGate = await imported
        .customSelect(
          "SELECT sync_enabled FROM sync_state "
          "WHERE entity_type = '__legacy_guest_import_v1__'",
        )
        .getSingle();
    expect(uploadGate.read<int>('sync_enabled'), 0);
    await imported.close();

    await diagnosticLogger.waitForPendingWrites();
    final diagnostics = await diagnosticFile.readAsString();
    expect(
      diagnostics,
      contains('stage=opening_portable_stage status=completed'),
    );
    expect(
      diagnostics,
      isNot(contains('stage=opening_portable_stage status=failed')),
    );
  });

  test(
    'a matching subscription cache no longer authorises importing synced data',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(
        guest,
        title: 'Owned legacy conversation',
        syncId: 'remote-conversation',
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.none,
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final detection = await buildService(target).detect();

      // The cache is the only account identifier the legacy schema carries and
      // sign-out deletes it, so a workspace belonging to another account can
      // present a cache naming only this one. Synced data now requires either
      // a durable ownership label or an explicit user decision.
      expect(detection.automaticImportEligible, isFalse);
      await target.close();
    },
  );

  test('a durable ownership label restores automatic migration', () async {
    const secret = 'dGVzdC1pbnN0YWxsLXNlY3JldC0zMi1ieXRlcy1sb25nISE=';
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(
      guest,
      title: 'Owned legacy conversation',
      syncId: 'remote-conversation',
    );
    await guest
        .into(guest.workspaceOwners)
        .insert(
          WorkspaceOwnersCompanion.insert(
            ownerLabel: WorkspaceOwnershipLabel.compute(
              installSecret: secret,
              userId: targetIdentity.userId!,
            ),
          ),
        );
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final detection = await buildService(
      target,
      installSecretReader: () async => secret,
    ).detect();

    expect(detection.automaticImportEligible, isTrue);
    await target.close();
  });

  test(
    'a label belonging to another account blocks automatic migration',
    () async {
      const secret = 'dGVzdC1pbnN0YWxsLXNlY3JldC0zMi1ieXRlcy1sb25nISE=';
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(
        guest,
        title: 'Another account conversation',
        syncId: 'remote-conversation',
      );
      await guest
          .into(guest.workspaceOwners)
          .insert(
            WorkspaceOwnersCompanion.insert(
              ownerLabel: WorkspaceOwnershipLabel.compute(
                installSecret: secret,
                userId: 'someone-else-0000-4000-8000-000000000009',
              ),
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final detection = await buildService(
        target,
        installSecretReader: () async => secret,
      ).detect();

      expect(detection.automaticImportEligible, isFalse);
      await target.close();
    },
  );

  test(
    'upgrade matrix: v34 sync-enabled owned cloud rows restore exact identity',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Previously synced conversation',
        syncId: 'owned-remote-conversation',
      );
      await (guest.update(
        guest.conversations,
      )..where((row) => row.id.equals(conversation.id))).write(
        const ConversationsCompanion(
          localRevision: Value(7),
          pendingSync: Value(true),
        ),
      );
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'Previously synced message',
        syncId: 'owned-remote-message',
      );
      await (guest.update(guest.messages)
            ..where((row) => row.id.equals(message.id)))
          .write(const MessagesCompanion(localRevision: Value(5)));
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: conversation.id,
        syncId: 'owned-remote-conversation',
        operation: SyncOperation.update,
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              // The missing main file is cloud-linked, so automatic recovery
              // also requires proof that this signed-in account owns it.
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await rewindToProductionV34(guest);
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final detection = await service.detect();
      // A production v34 database predates ownership labels and cannot carry
      // one, so a cloud-linked workspace from that era is exactly the
      // ambiguous case: the subscription cache naming this account is not
      // proof, because sign-out would have deleted another account's row and
      // left its data behind. The migration itself is unchanged — it just
      // requires the user to confirm it.
      expect(detection.automaticImportEligible, isFalse);
      expect(detection.rowCount, 2);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final import = await service.importGuestWorkspace();
      await expectSuccessfulAutomaticImport(
        expectedChoice: LegacyGuestWorkspaceChoice.importCompleted,
        service: service,
        result: import,
        guestBytesBefore: guestBytesBefore,
        expectedMeaningfulRows: 2,
        expectedCounts: const _WorkspaceCounts(
          conversations: 1,
          messages: 1,
          attachments: 0,
        ),
        expectedCopiedAssets: 0,
      );
      expect(import.requiresSyncConfirmation, isTrue);

      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        isNull,
      );
      expect(
        (await imported.select(imported.messages).get()).single.syncId,
        isNull,
      );
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      final localReadAt = DateTime.utc(2026, 7, 23, 0, 30);
      await (imported.update(
        imported.conversations,
      )).write(ConversationsCompanion(lastReadAt: Value(localReadAt)));

      final confirmationService = buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      );
      final confirmation = await runStartupOwnedMirrorResume(
        confirmationService,
      );

      expect(confirmation.confirmed, isTrue);
      expect(confirmation.enqueuedCount, 1);
      final restored =
          (await imported.select(imported.conversations).get()).single;
      expect(restored.syncId, 'owned-remote-conversation');
      expect(restored.kind, ConversationKind.local);
      expect(restored.localRevision, 7);
      expect(restored.pendingSync, isTrue);
      expect(restored.lastReadAt?.toUtc(), localReadAt);
      final restoredMessage =
          (await imported.select(imported.messages).get()).single;
      expect(restoredMessage.syncId, 'owned-remote-message');
      expect(restoredMessage.localRevision, 5);
      expect(restoredMessage.pendingSync, isFalse);
      final restoredQueue =
          (await imported.select(imported.syncQueue).get()).single;
      expect(restoredQueue.syncId, 'owned-remote-conversation');
      expect(restoredQueue.operation, SyncOperation.update);
      // migration_v39.dart: existing queue bases "remain unknown deliberately"
      // until they can be reconciled against the server.
      expect(restoredQueue.baseRevision, isNull);
      expect(
        await confirmationService.resumeOwnedRemoteMirror(),
        isA<LegacyGuestSyncConfirmationResult>().having(
          (result) => result.outcome,
          'outcome',
          LegacyGuestSyncConfirmationOutcome.notRequired,
        ),
      );
      await imported.close();
    },
  );

  test(
    'owned mirror recovery treats absent newer sync tables as empty',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Schema v19 owned conversation',
        syncId: 'owned-v19-conversation',
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: conversation.id,
        syncId: 'owned-v19-conversation',
        operation: SyncOperation.update,
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.customStatement('DROP TABLE tool_data');
      await guest.customStatement('DROP TABLE cost_events');
      await guest.customStatement('DROP TABLE agent_memories');
      await guest.customStatement('PRAGMA user_version = 19');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final importService = buildService(target);
      await importService.recordChoice(
        LegacyGuestWorkspaceChoice.importRequested,
      );
      final import = await importService.importGuestWorkspace();
      expect(
        import.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );

      final imported = await _openDatabase(targetFile, targetIdentity);
      final confirmation = await buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(confirmation.confirmed, isTrue);
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        'owned-v19-conversation',
      );
      expect(await imported.select(imported.syncQueue).get(), hasLength(1));
      await imported.close();
    },
  );

  test(
    'pre-v39 owned queue restore marks every ambiguous row attempted',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Pre-v39 queued conversation',
        syncId: 'pre-v39-conversation',
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: conversation.id,
        syncId: 'pre-v39-conversation',
        operation: SyncOperation.update,
        hasAttemptedWrite: false,
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.customStatement(
        'ALTER TABLE sync_queue DROP COLUMN has_attempted_write',
      );
      await guest.customStatement('PRAGMA user_version = 38');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final importService = buildService(target);
      await importService.recordChoice(
        LegacyGuestWorkspaceChoice.importRequested,
      );
      await importService.importGuestWorkspace();

      final imported = await _openDatabase(targetFile, targetIdentity);
      final confirmation = await buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(confirmation.confirmed, isTrue);
      expect(
        (await imported.select(imported.syncQueue).get())
            .single
            .hasAttemptedWrite,
        isTrue,
      );
      await imported.close();
    },
  );

  test(
    'post-v39 owned queue restore preserves explicit attempt markers',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final first = await insertTestConversation(
        guest,
        title: 'Never attempted create',
      );
      final second = await insertTestConversation(
        guest,
        title: 'Attempted create',
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: first.id,
        operation: SyncOperation.create,
        hasAttemptedWrite: false,
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: second.id,
        operation: SyncOperation.create,
        hasAttemptedWrite: true,
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final importService = buildService(target);
      await importService.recordChoice(
        LegacyGuestWorkspaceChoice.importRequested,
      );
      await importService.importGuestWorkspace();

      final imported = await _openDatabase(targetFile, targetIdentity);
      final confirmation = await buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(confirmation.confirmed, isTrue);
      final queue = await imported.select(imported.syncQueue).get()
        ..sort((left, right) => left.entityId.compareTo(right.entityId));
      expect(
        queue.map((row) => row.hasAttemptedWrite),
        orderedEquals([false, true]),
      );
      await imported.close();
    },
  );

  test(
    'pre-v40 inference quarantine is equivalent but remains disabled',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Previously synced conversation',
        syncId: 'owned-remote-conversation',
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: conversation.id,
        syncId: 'owned-remote-conversation',
        operation: SyncOperation.update,
        baseRevision: 1,
      );
      await guest
          .into(guest.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: 'agent.profile.global',
              type: AgentMemoryType.profile,
              title: 'User profile',
              summary: 'Legacy inferred profile',
              scope: AgentMemoryScope.global,
              sourceKind: const Value(AgentMemorySourceKind.agentRun),
              includeInHydration: const Value(true),
            ),
          );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.customStatement('PRAGMA user_version = 39');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final import = await service.importGuestWorkspace();
      expect(import.requiresSyncConfirmation, isTrue);

      final imported = await _openDatabase(targetFile, targetIdentity);
      var profile =
          (await imported.select(imported.agentMemories).get()).single;
      expect(profile.includeInHydration, isFalse);
      expect(profile.updatedBy, 'migration');

      final confirmation = await buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(confirmation.confirmed, isTrue);
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        'owned-remote-conversation',
      );
      profile = (await imported.select(imported.agentMemories).get()).single;
      expect(profile.includeInHydration, isFalse);
      expect(profile.updatedBy, 'migration');
      await imported.close();
    },
  );

  test(
    'post-import memory re-enable still blocks owned mirror resume',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(
        guest,
        title: 'Previously synced conversation',
        syncId: 'owned-remote-conversation',
      );
      await guest
          .into(guest.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: 'agent.profile.global',
              type: AgentMemoryType.profile,
              title: 'User profile',
              summary: 'Legacy inferred profile',
              scope: AgentMemoryScope.global,
              sourceKind: const Value(AgentMemorySourceKind.agentRun),
              includeInHydration: const Value(true),
            ),
          );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.customStatement('PRAGMA user_version = 39');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      await service.importGuestWorkspace();

      final imported = await _openDatabase(targetFile, targetIdentity);
      await (imported.update(imported.agentMemories)).write(
        const AgentMemoriesCompanion(
          includeInHydration: Value(true),
          updatedBy: Value('user'),
        ),
      );
      final confirmation = await buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(
        confirmation.outcome,
        LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
      );
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        isNull,
      );
      await imported.close();
    },
  );

  test(
    'owned mirror restoration fails closed after imported content changes',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(
        guest,
        title: 'Original synced title',
        syncId: 'owned-remote-conversation',
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      await service.importGuestWorkspace();

      final imported = await _openDatabase(targetFile, targetIdentity);
      await (imported.update(imported.conversations)).write(
        ConversationsCompanion(
          title: const Value('Edited after import'),
          kind: const Value(ConversationKind.hermesRelay),
          updatedAt: Value(DateTime.utc(2026, 7, 23)),
        ),
      );
      final diagnosticFile = File(
        p.join(root.path, 'owned-mirror-content-mismatch.txt'),
      );
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final confirmation = await buildService(
        imported,
        diagnosticLogger: diagnosticLogger,
        hasAnyRemoteSyncRows: () async => true,
      ).resumeOwnedRemoteMirror();

      expect(
        confirmation.outcome,
        LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
      );
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        isNull,
      );
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      await diagnosticLogger.waitForPendingWrites();
      final diagnostics = await diagnosticFile.readAsString();
      expect(
        diagnostics,
        contains(
          'stage=owned_sync_mismatch_column_conversations_kind '
          'status=observed',
        ),
      );
      expect(
        diagnostics,
        contains(
          'stage=owned_sync_mismatch_column_conversations_title '
          'status=observed',
        ),
      );
      expect(
        diagnostics,
        contains(
          'stage=owned_sync_mismatch_column_conversations_updated_at '
          'status=observed',
        ),
      );
      expect(diagnostics, isNot(contains('Edited after import')));
      expect(diagnostics, isNot(contains('Original synced title')));
      await imported.close();
    },
  );

  test(
    'owned mirror restoration resumes after confirmation cleanup fails',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Crash-safe identity restoration',
        syncId: 'owned-remote-conversation',
      );
      await insertTestSyncQueueItem(
        guest,
        entityType: 'conversation',
        entityId: conversation.id,
        syncId: 'owned-remote-conversation',
        operation: SyncOperation.update,
        baseRevision: 1,
      );
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final importService = buildService(target);
      await importService.recordChoice(
        LegacyGuestWorkspaceChoice.importRequested,
      );
      await importService.importGuestWorkspace();

      final imported = await _openDatabase(targetFile, targetIdentity);
      var failCleanup = true;
      var confirmationRequired = true;
      LegacyGuestWorkspaceService recoveryService() => buildService(
        imported,
        hasAnyRemoteSyncRows: () async => true,
        isSyncConfirmationRequired: () async => confirmationRequired,
        clearSyncConfirmation: () async {
          if (failCleanup) throw StateError('simulated cleanup interruption');
          confirmationRequired = false;
        },
      );

      await expectLater(
        recoveryService().resumeOwnedRemoteMirror(),
        throwsA(isA<StateError>()),
      );
      expect(await imported.select(imported.syncQueue).get(), hasLength(1));
      expect(
        (await imported.select(imported.conversations).get()).single.syncId,
        'owned-remote-conversation',
      );

      failCleanup = false;
      final resumed = await recoveryService().resumeOwnedRemoteMirror();
      expect(resumed.confirmed, isTrue);
      expect(resumed.enqueuedCount, 1);
      expect(confirmationRequired, isFalse);
      expect(await imported.select(imported.syncQueue).get(), hasLength(1));
      await imported.close();
    },
  );

  test('different cached account keeps migration explicit', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Ambiguous legacy data');
    await guest
        .into(guest.subscriptionCache)
        .insert(
          SubscriptionCacheCompanion.insert(
            userId: 'different-user-id',
            status: SubscriptionPlanStatus.none,
          ),
        );
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final detection = await buildService(target).detect();

    expect(detection.hasLegacyData, isTrue);
    expect(detection.automaticImportEligible, isFalse);
    await target.close();
  });

  test('multiple cached accounts keep migration explicit', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Multiply owned legacy data');
    await guest.batch((batch) {
      batch.insertAll(guest.subscriptionCache, [
        SubscriptionCacheCompanion.insert(
          userId: targetIdentity.userId!,
          status: SubscriptionPlanStatus.none,
        ),
        SubscriptionCacheCompanion.insert(
          userId: 'different-user-id',
          status: SubscriptionPlanStatus.none,
        ),
      ]);
    });
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final detection = await buildService(target).detect();

    expect(detection.hasLegacyData, isTrue);
    expect(detection.automaticImportEligible, isFalse);
    await target.close();
  });

  test('ownerless cloud-linked data keeps migration explicit', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(
      guest,
      title: 'Previously synced without owner cache',
      syncId: 'remote-conversation',
    );
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final detection = await buildService(target).detect();

    expect(detection.hasLegacyData, isTrue);
    expect(detection.automaticImportEligible, isFalse);
    await target.close();
  });

  test('older schema without ownership tables remains detectable', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Older local-only data');
    await guest.customStatement('DROP TABLE subscription_cache');
    await guest.customStatement('DROP TABLE sync_queue');
    await guest.customStatement('DROP TABLE sync_state');
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final detection = await buildService(target).detect();

    expect(detection.hasLegacyData, isTrue);
    expect(detection.automaticImportEligible, isTrue);
    await target.close();
  });

  test(
    'previously approved import resumes despite ambiguous owner cache',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Previously approved data');
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: 'different-user-id',
              status: SubscriptionPlanStatus.none,
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final detection = await service.detect();

      expect(detection.automaticImportEligible, isTrue);
      await target.close();
    },
  );

  test('keep-separate choice prevents automatic migration', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Separate Guest data');
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.keepGuestOnly);
    final detection = await service.detect();

    expect(detection.automaticImportEligible, isFalse);
    await target.close();
  });

  test(
    'target persona tombstone blocks Guest replacement and is preserved',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest data');
      const personaSyncId = 'f0c9b1ad-dc80-4bf4-a4d2-c015c88b0c71';
      await guest
          .into(guest.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'Guest persona',
              content: 'Body',
              syncId: const Value(personaSyncId),
              localRevision: const Value(9),
              pendingSync: const Value(false),
            ),
          );
      await guest.close();
      final target = await _openDatabase(targetFile, targetIdentity);
      addTearDown(target.close);
      await target
          .into(target.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'Deleted target persona',
              content: 'Body',
              isDeleted: const Value(true),
            ),
          );
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();
      expect(
        result.outcome,
        LegacyGuestImportOutcome.unsupportedTargetConflict,
      );
      final persona = await (target.select(
        target.systemPrompts,
      )..where((row) => row.name.equals('Deleted target persona'))).getSingle();
      expect(persona.isDeleted, isTrue);
      expect(await target.select(target.conversations).get(), isEmpty);
    },
  );

  test(
    'legacy built-ins with shifted ids and a missing newer key import safely',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final originalBuiltIns = await (guest.select(
        guest.systemPrompts,
      )..where((prompt) => prompt.isBuiltIn.equals(true))).get();
      final referencedBuiltIn = originalBuiltIns.first;
      final missingBuiltIn = originalBuiltIns.last;
      await guest.customStatement(
        'UPDATE system_prompts SET id = id + 100 WHERE is_built_in = 1',
      );
      final shiftedReferencedId = referencedBuiltIn.id + 100;
      await guest.customStatement('DELETE FROM system_prompts WHERE id = ?', [
        missingBuiltIn.id + 100,
      ]);
      await guest
          .into(guest.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Long-lived Guest conversation',
              systemPromptId: Value(shiftedReferencedId),
            ),
          );
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final targetBuiltIns = await (target.select(
        target.systemPrompts,
      )..where((prompt) => prompt.isBuiltIn.equals(true))).get();
      final expectedContentByKey = {
        for (final prompt in targetBuiltIns) prompt.builtInKey!: prompt.content,
      };
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(await guestFile.readAsBytes(), guestBytesBefore);
      final imported = await _openDatabase(targetFile, targetIdentity);
      final importedConversation =
          (await imported.select(imported.conversations).get()).single;
      expect(importedConversation.title, 'Long-lived Guest conversation');
      expect(importedConversation.systemPromptId, shiftedReferencedId);
      final referencedPrompt = await (imported.select(
        imported.systemPrompts,
      )..where((prompt) => prompt.id.equals(shiftedReferencedId))).getSingle();
      expect(referencedPrompt.builtInKey, referencedBuiltIn.builtInKey);
      final importedBuiltIns = await (imported.select(
        imported.systemPrompts,
      )..where((prompt) => prompt.isBuiltIn.equals(true))).get();
      expect(importedBuiltIns, hasLength(targetBuiltIns.length));
      for (final prompt in importedBuiltIns) {
        expect(prompt.content, expectedContentByKey[prompt.builtInKey]);
      }
      final insertedMissing = importedBuiltIns.singleWhere(
        (prompt) => prompt.builtInKey == missingBuiltIn.builtInKey,
      );
      expect(insertedMissing.id, isNot(missingBuiltIn.id));
      await imported.close();
    },
  );

  test(
    'missing built-in never overwrites a colliding staged custom prompt',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final displacedBuiltIn = (await (guest.select(
        guest.systemPrompts,
      )..where((prompt) => prompt.isBuiltIn.equals(true))).get()).first;
      await (guest.delete(
        guest.systemPrompts,
      )..where((prompt) => prompt.id.equals(displacedBuiltIn.id))).go();
      await guest
          .into(guest.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              id: Value(displacedBuiltIn.id),
              name: 'Guest custom prompt',
              content: 'Guest custom content wins the occupied id',
              isBuiltIn: const Value(false),
            ),
          );
      await guest
          .into(guest.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Conversation using the custom prompt',
              systemPromptId: Value(displacedBuiltIn.id),
            ),
          );
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final targetContent = displacedBuiltIn.content;
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      final imported = await _openDatabase(targetFile, targetIdentity);
      final customAtCollision = await (imported.select(
        imported.systemPrompts,
      )..where((prompt) => prompt.id.equals(displacedBuiltIn.id))).getSingle();
      expect(customAtCollision.isBuiltIn, isFalse);
      expect(customAtCollision.name, 'Guest custom prompt');
      expect(
        customAtCollision.content,
        'Guest custom content wins the occupied id',
      );
      final insertedBuiltIn =
          await (imported.select(imported.systemPrompts)..where(
                (prompt) =>
                    prompt.builtInKey.equals(displacedBuiltIn.builtInKey!),
              ))
              .getSingle();
      expect(insertedBuiltIn.id, isNot(displacedBuiltIn.id));
      expect(insertedBuiltIn.content, targetContent);
      expect(
        (await imported.select(imported.conversations).get())
            .single
            .systemPromptId,
        displacedBuiltIn.id,
      );
      await imported.close();
    },
  );

  test(
    'edited account built-in blocks Guest replacement without losing its edit',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest data');
      // The account has no row for this key, so the guest seed survives.
      const guestOnlyKey = 'assistant';
      // The guest has no row for this key, so the account copy is inserted.
      const accountOnlyKey = 'tutor';
      // The account has a pending edit of this one that must stay pending.
      const accountEditedKey = 'writer';
      await (guest.delete(
        guest.systemPrompts,
      )..where((prompt) => prompt.builtInKey.equals(accountOnlyKey))).go();
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      await (target.delete(
        target.systemPrompts,
      )..where((prompt) => prompt.builtInKey.equals(guestOnlyKey))).go();
      await (target.update(
        target.systemPrompts,
      )..where((prompt) => prompt.builtInKey.equals(accountEditedKey))).write(
        const SystemPromptsCompanion(
          content: Value('Account edit'),
          localRevision: Value(4),
          pendingSync: Value(true),
        ),
      );
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.unsupportedTargetConflict,
      );
      final accountEdited =
          await (target.select(target.systemPrompts)
                ..where((prompt) => prompt.builtInKey.equals(accountEditedKey)))
              .getSingle();
      expect(accountEdited.content, 'Account edit');
      expect(accountEdited.pendingSync, isTrue);
      expect(accountEdited.localRevision, 4);
      expect(await target.select(target.conversations).get(), isEmpty);
      await target.close();
    },
  );

  test('an edited guest built-in imports as a pending local edit', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Guest data');
    const key = 'coder';
    await (guest.update(guest.systemPrompts)
          ..where((prompt) => prompt.builtInKey.equals(key)))
        .write(const SystemPromptsCompanion(content: Value('Guest edit')));
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();

    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    final imported = await _openDatabase(targetFile, targetIdentity);
    addTearDown(imported.close);
    final prompt = await (imported.select(
      imported.systemPrompts,
    )..where((prompt) => prompt.builtInKey.equals(key))).getSingle();
    expect(prompt.content, 'Guest edit');
    expect(prompt.syncId, builtInSystemPromptSyncId(key));
    expect(prompt.pendingSync, isTrue);
  });

  test('guest default choice on a built-in stays queued for cloud', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Guest data');
    const key = 'coder';
    final guestPrompt = await (guest.select(
      guest.systemPrompts,
    )..where((prompt) => prompt.builtInKey.equals(key))).getSingle();
    await SystemPromptRepository(guest).setDefaultPrompt(guestPrompt.id);
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    await (target.delete(
      target.systemPrompts,
    )..where((prompt) => prompt.builtInKey.equals(key))).go();
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
    expect(
      (await service.importGuestWorkspace()).outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );

    final imported = await _openDatabase(targetFile, targetIdentity);
    addTearDown(imported.close);
    final persona = await (imported.select(
      imported.systemPrompts,
    )..where((prompt) => prompt.builtInKey.equals(key))).getSingle();
    expect(persona.isDefault, isTrue);
    expect(persona.pendingSync, isTrue);
    final cloudDocument = await SystemPromptRepository(
      imported,
    ).exportPromptsDocument();
    expect(
      (cloudDocument['builtInStates'] as List).single['isDefault'],
      isTrue,
    );
  });

  for (final accountHasSeed in [false, true]) {
    test('a guest-imported unedited built-in never overrides another device '
        'edit (account seed: $accountHasSeed)', () async {
      const key = 'coder';
      // Device A edited the built-in and synced it at revision 1.
      final aDb = createTestDatabase();
      addTearDown(aDb.close);
      final deviceA = SystemPromptRepository(aDb);
      final aRow = (await deviceA.getBuiltInPrompts()).singleWhere(
        (prompt) => prompt.builtInKey == key,
      );
      await deviceA.updatePrompt(id: aRow.id, content: 'Device A edit');
      await (aDb.update(aDb.systemPrompts)
            ..where((prompt) => prompt.id.equals(aRow.id)))
          .write(SystemPromptsCompanion(updatedAt: Value(DateTime.utc(2030))));
      final aDocument = await deviceA.exportPromptsDocument();
      expect(
        (aDocument['builtInStates'] as List).single,
        containsPair('revision', 1),
      );

      // Device B's guest seed is newer than A's edit, so only its seed
      // status, not its clock, can keep it from winning.
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest data');
      await (guest.update(guest.systemPrompts)
            ..where((prompt) => prompt.builtInKey.equals(key)))
          .write(SystemPromptsCompanion(updatedAt: Value(DateTime.utc(2031))));
      await guest.close();
      final target = await _openDatabase(targetFile, targetIdentity);
      if (!accountHasSeed) {
        await (target.delete(
          target.systemPrompts,
        )..where((prompt) => prompt.builtInKey.equals(key))).go();
      }
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      expect(
        (await service.importGuestWorkspace()).outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      final imported = await _openDatabase(targetFile, targetIdentity);
      addTearDown(imported.close);
      final deviceB = SystemPromptRepository(imported);

      List<Map<String, dynamic>> states(Map<String, dynamic> document) =>
          (document['builtInStates'] as List)
              .cast<Map<String, dynamic>>()
              .where((state) => state['builtInKey'] == key)
              .toList();
      Future<SystemPrompt> row(SystemPromptRepository repository) async =>
          (await repository.getBuiltInPrompts()).singleWhere(
            (prompt) => prompt.builtInKey == key,
          );

      // B uploading before it has pulled carries no seed content.
      final bBeforePull = await deviceB.exportPromptsDocument();
      expect(states(bBeforePull), isEmpty);
      await deviceA.importPromptsDocument(bBeforePull);
      expect((await row(deviceA)).content, 'Device A edit');

      // B pulling A's document adopts the edit without re-queueing it.
      await deviceB.importPromptsDocument(aDocument);
      final bRow = await row(deviceB);
      expect(bRow.content, 'Device A edit');
      expect(bRow.syncId, builtInSystemPromptSyncId(key));
      expect(bRow.localRevision, 1);
      expect(bRow.pendingSync, isFalse);

      final bAfterPull = await deviceB.exportPromptsDocument();
      expect(states(bAfterPull), states(aDocument));
      await deviceA.importPromptsDocument(bAfterPull);
      expect((await row(deviceA)).content, 'Device A edit');
      expect(await deviceB.exportPromptsDocument(), bAfterPull);
    });
  }

  test(
    'target built-in preflight conflict returns a terminal result',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest remains recoverable');
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final targetBuiltIn = (await (target.select(
        target.systemPrompts,
      )..where((prompt) => prompt.isBuiltIn.equals(true))).get()).first;
      await (target.update(target.systemPrompts)
            ..where((prompt) => prompt.id.equals(targetBuiltIn.id)))
          .write(const SystemPromptsCompanion(builtInKey: Value(null)));
      final service = buildService(target);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.unsupportedTargetConflict,
      );
      expect(await guestFile.readAsBytes(), guestBytesBefore);
      expect((await target.select(target.conversations).get()), isEmpty);
      await target.close();
    },
  );

  test(
    'late backup preflight conflict cannot escape as a raw exception',
    () async {
      final guestStorage = secureStorage(const LocalDataIdentity.guest());
      final targetStorage = secureStorage(targetIdentity);
      await configureGuestBackup(guestStorage: guestStorage, scheduled: false);
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        guestSecureStorage: guestStorage,
        targetSecureStorage: targetStorage,
        replaceDatabase:
            ({
              required prepare,
              required install,
              required canResumePreviousDatabase,
              finalizeBeforeCommit,
              rollbackSidecars,
              onStage,
            }) async {
              await targetStorage.saveBackupEncryptionKey(
                'late account backup passphrase',
              );
              await prepare();
              return const LocalDataPartitionOperationResult.success();
            },
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.backupConfigurationConflict,
      );
      expect(await guestStorage.hasBackupEncryptionKey(), isTrue);
      expect(
        await targetStorage.verifyBackupEncryptionPassword(
          'late account backup passphrase',
        ),
        isTrue,
      );
      await target.close();
    },
  );

  test('unsupported staged asset conflict returns a terminal result', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final conversation = await insertTestConversation(
      guest,
      title: 'Guest asset conflict',
    );
    final message = await insertTestMessage(
      guest,
      conversationId: conversation.id,
      content: 'Attachment remains in Guest',
    );
    final sourceBytes = <int>[1, 9, 6, 8];
    final source = File(p.join(guestAttachments.path, 'conflict.txt'));
    await source.writeAsBytes(sourceBytes);
    final attachmentId = await guest
        .into(guest.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: source.path,
            fileName: p.basename(source.path),
            type: AttachmentType.document,
            fileSize: sourceBytes.length,
          ),
        );
    await guest.close();
    final guestBytesBefore = await guestFile.readAsBytes();
    final digest = sha256.convert(sourceBytes).toString().substring(0, 16);
    final conflictingTarget = File(
      p.join(
        targetAttachments.path,
        'messages',
        '${message.id}',
        'attachments',
        '$attachmentId',
        'file',
        '$digest-${p.basename(source.path)}',
      ),
    );
    await conflictingTarget.parent.create(recursive: true);
    const targetBytes = <int>[4, 2];
    await conflictingTarget.writeAsBytes(targetBytes);

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();

    expect(result.outcome, LegacyGuestImportOutcome.unsupportedFileAssets);
    expect(await guestFile.readAsBytes(), guestBytesBefore);
    expect(await source.readAsBytes(), sourceBytes);
    expect(await conflictingTarget.readAsBytes(), targetBytes);
    expect((await target.select(target.conversations).get()), isEmpty);
    await target.close();
  });

  test('empty-target import preserves Guest snapshot, rebases attachments, '
      'and waits for explicit sync confirmation', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final conversation = await insertTestConversation(
      guest,
      title: 'Guest conversation',
      syncId: 'guest-cloud-conversation',
    );
    await (guest.update(guest.conversations)
          ..where((row) => row.id.equals(conversation.id)))
        .write(const ConversationsCompanion(pendingSync: Value(true)));
    final message = await insertTestMessage(
      guest,
      conversationId: conversation.id,
      content: 'Guest message',
      syncId: 'guest-cloud-message',
    );
    await (guest.update(guest.messages)
          ..where((row) => row.id.equals(message.id)))
        .write(const MessagesCompanion(pendingSync: Value(true)));
    final attachmentSource = File(
      p.join(guestAttachments.path, 'legacy-document.txt'),
    );
    await attachmentSource.writeAsBytes([1, 3, 3, 7]);
    final attachmentId = await guest
        .into(guest.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: attachmentSource.path,
            fileName: 'legacy-document.txt',
            type: AttachmentType.document,
            fileSize: 4,
            syncId: const Value('guest-cloud-attachment'),
          ),
        );
    await guest.close();
    final attachmentDigest = sha256
        .convert([1, 3, 3, 7])
        .toString()
        .substring(0, 16);
    final targetAttachment = File(
      p.join(
        targetAttachments.path,
        'messages',
        '${message.id}',
        'attachments',
        '$attachmentId',
        'file',
        '$attachmentDigest-legacy-document.txt',
      ),
    );
    final guestBytesBefore = await guestFile.readAsBytes();
    final guestSnapshot = File(
      p.join(
        root.path,
        'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
      ),
    );
    await guestSnapshot.writeAsString('incomplete snapshot');

    final target = await _openDatabase(targetFile, targetIdentity);
    var enteredPrepare = false;
    var completedPrepare = false;
    var targetAssetExistedBeforePrepare = true;
    List<int>? preparedAssetBytes;
    final service = buildService(
      target,
      beforePrepare: () async {
        enteredPrepare = true;
        targetAssetExistedBeforePrepare = await targetAttachment.exists();
      },
      afterPrepare: () async {
        completedPrepare = true;
        preparedAssetBytes = await targetAttachment.readAsBytes();
      },
    );
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();
    expect(enteredPrepare, isTrue);
    expect(completedPrepare, isTrue);
    expect(targetAssetExistedBeforePrepare, isFalse);
    expect(preparedAssetBytes, [1, 3, 3, 7]);
    expect(await targetAttachment.readAsBytes(), [1, 3, 3, 7]);

    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    expect(result.requiresSyncConfirmation, isTrue);
    expect(
      await service.getChoice(),
      LegacyGuestWorkspaceChoice.importCompleted,
    );
    final preferences = await SharedPreferences.getInstance();
    final checkpointKey = preferences.getKeys().singleWhere(
      (key) => key.contains('legacy_guest_import_checkpoint_v1'),
    );
    final checkpoint =
        jsonDecode(preferences.getString(checkpointKey)!)
            as Map<String, dynamic>;
    expect(
      checkpoint['stage'],
      LegacyGuestImportStage.persistingCompletion.name,
    );
    expect(checkpoint['status'], 'completed');
    expect(checkpoint['elapsedMs'], isA<int>());
    expect(result.copiedAssetCount, 1);
    expect(await guestFile.readAsBytes(), guestBytesBefore);
    await AppDatabase.validateRestoreCandidate(guestSnapshot);
    expect(
      await AppDatabase.inspectFileReadOnly(
        guestSnapshot,
        (database) async =>
            (await database.select(database.conversations).get()).length,
      ),
      1,
    );
    expect(
      await File('${targetFile.path}.pre-legacy-import.snapshot').exists(),
      isTrue,
    );

    final imported = await _openDatabase(targetFile, targetIdentity);
    final importedConversation =
        (await imported.select(imported.conversations).get()).single;
    final importedMessage =
        (await imported.select(imported.messages).get()).single;
    final importedAttachment =
        (await imported.select(imported.attachments).get()).single;
    expect(importedConversation.title, 'Guest conversation');
    expect(importedConversation.syncId, isNull);
    expect(importedConversation.pendingSync, isFalse);
    expect(importedMessage.syncId, isNull);
    expect(importedMessage.pendingSync, isFalse);
    expect(importedAttachment.syncId, isNull);
    expect(importedAttachment.filePath, startsWith(targetAttachments.path));
    expect(importedAttachment.filePath, isNot(contains('target-user-id')));
    expect(await File(importedAttachment.filePath).readAsBytes(), [1, 3, 3, 7]);
    expect(await imported.select(imported.syncQueue).get(), isEmpty);

    final confirmationService = buildService(imported);
    final confirmation = await confirmationService.confirmSync();
    expect(confirmation.confirmed, isTrue);
    expect(confirmation.enqueuedCount, 2);
    expect(await imported.select(imported.syncQueue).get(), hasLength(2));
    expect((await confirmationService.confirmSync()).confirmed, isFalse);
    await imported.close();
  });

  test(
    'upgrade matrix: v34 problem attachments preserve rows and diagnostics',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Workspace with stale attachments',
      );
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'Message metadata must survive',
      );
      final availableMain = File(
        p.join(guestAttachments.path, 'missing-thumbnail-main.txt'),
      );
      await availableMain.writeAsBytes([1, 2, 3]);
      final validMain = File(p.join(guestAttachments.path, 'valid-main.txt'));
      await validMain.writeAsBytes([7, 8, 9]);
      final outsideRoot = File(p.join(root.path, 'outside-root.txt'));
      await outsideRoot.writeAsBytes([4, 5, 6]);
      await guest.batch((batch) {
        batch.insertAll(guest.attachments, [
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: p.join(guestAttachments.path, 'already-missing.txt'),
            fileName: 'already-missing.txt',
            type: AttachmentType.document,
            fileSize: 12,
            syncId: const Value('missing-remote-attachment'),
          ),
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: availableMain.path,
            fileName: 'missing-thumbnail-main.txt',
            type: AttachmentType.document,
            fileSize: 3,
            thumbnailPath: Value(
              p.join(guestAttachments.path, 'missing-thumbnail.png'),
            ),
          ),
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: outsideRoot.path,
            fileName: 'outside-root.txt',
            type: AttachmentType.document,
            fileSize: 3,
          ),
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: validMain.path,
            fileName: 'valid-main.txt',
            type: AttachmentType.document,
            fileSize: 3,
          ),
        ]);
      });
      await guest
          .into(guest.subscriptionCache)
          .insert(
            SubscriptionCacheCompanion.insert(
              userId: targetIdentity.userId!,
              status: SubscriptionPlanStatus.active,
            ),
          );
      await rewindToProductionV34(guest);
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final diagnosticFile = File(
        p.join(root.path, 'unavailable-attachment-diagnostics.txt'),
      );
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final service = buildService(target, diagnosticLogger: diagnosticLogger);
      final detection = await service.detect();
      // Pre-label v34 workspace with cloud linkage: confirmed rather than
      // automatic, for the reason given in the sibling matrix test.
      expect(detection.automaticImportEligible, isFalse);
      expect(detection.rowCount, 6);

      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      final result = await service.importGuestWorkspace();
      await expectSuccessfulAutomaticImport(
        expectedChoice: LegacyGuestWorkspaceChoice.importCompleted,
        service: service,
        result: result,
        guestBytesBefore: guestBytesBefore,
        expectedMeaningfulRows: 6,
        expectedCounts: const _WorkspaceCounts(
          conversations: 1,
          messages: 1,
          attachments: 4,
        ),
        expectedCopiedAssets: 2,
      );

      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.conversations).get()).single.title,
        'Workspace with stale attachments',
      );
      final attachments = await imported.select(imported.attachments).get();
      expect(attachments, hasLength(4));
      final missing = attachments.singleWhere(
        (row) => row.fileName == 'already-missing.txt',
      );
      expect(missing.filePath, startsWith(targetAttachments.path));
      expect(missing.filePath, contains('unavailable-'));
      expect(await File(missing.filePath).exists(), isFalse);
      final available = attachments.singleWhere(
        (row) => row.fileName == 'missing-thumbnail-main.txt',
      );
      expect(await File(available.filePath).readAsBytes(), [1, 2, 3]);
      expect(available.thumbnailPath, isNull);
      final outside = attachments.singleWhere(
        (row) => row.fileName == 'outside-root.txt',
      );
      expect(outside.filePath, startsWith(targetAttachments.path));
      expect(outside.filePath, contains('unavailable-'));
      expect(await File(outside.filePath).exists(), isFalse);
      final valid = attachments.singleWhere(
        (row) => row.fileName == 'valid-main.txt',
      );
      expect(valid.filePath, startsWith(targetAttachments.path));
      expect(await File(valid.filePath).readAsBytes(), [7, 8, 9]);
      await imported.close();

      await diagnosticLogger.waitForPendingWrites();
      final diagnostics = await diagnosticFile.readAsString();
      expect(
        diagnostics,
        contains(
          'stage=attachment_inventory status=observed '
          'elapsedMs=0 count=4',
        ),
      );
      expect(
        diagnostics,
        contains(
          'stage=attachment_main_unavailable status=observed '
          'elapsedMs=0 count=1',
        ),
      );
      expect(
        diagnostics,
        contains(
          'stage=attachment_main_outside_root status=observed '
          'elapsedMs=0 count=1',
        ),
      );
      expect(
        diagnostics,
        contains(
          'stage=attachment_thumbnail_unavailable status=observed '
          'elapsedMs=0 count=1',
        ),
      );
    },
  );

  test(
    'completion persists after replacement invalidates the service provider',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Recovered after rebuild');
      await guest.close();

      var providerMounted = true;
      guard = SyncIdentityGuard(
        identity: targetIdentity,
        currentSupabaseUserId: () => 'target-user-id',
        partitionStatus: () {
          if (!providerMounted) {
            throw StateError('Simulated unmounted provider ref');
          }
          return LocalDataPartitionStatus.ready;
        },
      );
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        afterInstall: () async => providerMounted = false,
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(
        await service.getChoice(),
        LegacyGuestWorkspaceChoice.importCompleted,
      );
      final preferences = await SharedPreferences.getInstance();
      final checkpointKey = preferences.getKeys().singleWhere(
        (key) => key.contains('legacy_guest_import_checkpoint_v1'),
      );
      final checkpoint =
          jsonDecode(preferences.getString(checkpointKey)!)
              as Map<String, dynamic>;
      expect(
        checkpoint['stage'],
        LegacyGuestImportStage.persistingCompletion.name,
      );
      expect(checkpoint['status'], 'completed');
    },
  );

  test('automatic import persists its silent completion mode', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Silent local migration');
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(
      LegacyGuestWorkspaceChoice.automaticImportRequested,
    );

    final result = await service.importGuestWorkspace();

    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    expect(
      await service.getChoice(),
      LegacyGuestWorkspaceChoice.automaticImportCompleted,
    );
  });

  test(
    'automatic importer emits no event when detection is ineligible',
    () async {
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final sentry = _RecordingMigrationSentryService();
      final container = buildAutomaticImportContainer(
        service,
        sentry,
        automaticImportEligible: false,
      );
      addTearDown(container.dispose);

      final result = await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();

      expect(result.outcome, LegacyGuestImportOutcome.explicitChoiceRequired);
      expect(sentry.events, isEmpty);
      await target.close();
    },
  );

  test(
    'real automatic explicit-choice fallback emits one info outcome',
    () async {
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final sentry = _RecordingMigrationSentryService();
      final container = buildAutomaticImportContainer(
        service,
        sentry,
        choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
      );
      addTearDown(container.dispose);

      final result = await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();

      expect(result.outcome, LegacyGuestImportOutcome.explicitChoiceRequired);
      final event = sentry.events.single;
      expect(event.level, SentryLevel.info);
      expect(event.tags, containsPair('migration_outcome', 'fallback'));
      expect(event.tags, containsPair('migration_stage', 'validatingSource'));
      expect(event.tags, containsPair('migration_attempt', 'initial'));
      await target.close();
    },
  );

  test(
    'throwing telemetry does not change a handled migration result',
    () async {
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final container = buildAutomaticImportContainer(
        service,
        _ThrowingMigrationSentryService(),
        choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
      );
      addTearDown(container.dispose);

      final result = await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();

      expect(result.outcome, LegacyGuestImportOutcome.explicitChoiceRequired);
      await target.close();
    },
  );

  test('throwing telemetry does not replace a migration exception', () async {
    guard = SyncIdentityGuard(
      identity: targetIdentity,
      currentSupabaseUserId: () => 'different-user-id',
    );
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    final container = buildAutomaticImportContainer(
      service,
      _ThrowingMigrationSentryService(),
      choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
    );
    addTearDown(container.dispose);

    await expectLater(
      container.read(legacyGuestWorkspaceAutomaticImporterProvider).call(),
      throwsA(isA<SyncOwnershipException>()),
    );
    await target.close();
  });

  test(
    'automatic importer emits one success outcome with its snapshot',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Automatic telemetry success');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final sentry = _RecordingMigrationSentryService();
      final container = buildAutomaticImportContainer(service, sentry);
      addTearDown(container.dispose);

      final result = await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      final event = sentry.events.single;
      expect(event.level, SentryLevel.info);
      expect(event.tags, containsPair('migration_outcome', 'success'));
      expect(
        event.tags,
        containsPair('migration_stage', 'persistingCompletion'),
      );
      expect(event.tags, isNot(contains('migration_error_type')));
      expect(
        event.tags,
        containsPair(
          'migration_schema_from',
          AppDatabase.currentSchemaVersion.toString(),
        ),
      );
      expect(
        event.tags,
        containsPair(
          'migration_schema_to',
          AppDatabase.currentSchemaVersion.toString(),
        ),
      );
      expect(
        event.tags,
        containsPair(
          'migration_item_count',
          result.importedRowCount.toString(),
        ),
      );
      expect(
        int.parse(event.tags!['migration_elapsed_ms']!),
        greaterThanOrEqualTo(0),
      );
      expect(event.tags, containsPair('migration_attempt', 'initial'));
    },
  );

  test(
    'thrown automatic failures emit once and retries are labeled retry',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Automatic telemetry throw');
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final diagnosticFile = File(
        p.join(root.path, 'automatic-attempt-cap-diagnostics.txt'),
      );
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final service = buildService(
        target,
        diagnosticLogger: diagnosticLogger,
        portableSnapshotCreator: (source, destination, identity) async {
          throw StateError('local-only test failure');
        },
      );
      final sentry = _RecordingMigrationSentryService();
      final container = buildAutomaticImportContainer(service, sentry);
      final importer = container.read(
        legacyGuestWorkspaceAutomaticImporterProvider,
      );

      await expectLater(importer(), throwsA(isA<StateError>()));
      expect(sentry.events, hasLength(1));
      await expectLater(importer(), throwsA(isA<StateError>()));

      expect(sentry.events, hasLength(2));
      for (final event in sentry.events) {
        expect(event.level, SentryLevel.error);
        expect(event.tags, containsPair('migration_outcome', 'failed'));
        expect(
          event.tags,
          containsPair('migration_stage', 'creatingPortableStage'),
        );
        expect(event.tags, containsPair('migration_error_type', 'StateError'));
        expect(int.parse(event.tags!['migration_item_count']!), isPositive);
        _expectCurrentSchemaAndTiming(event);
      }
      expect(
        sentry.events.first.tags,
        containsPair('migration_attempt', 'initial'),
      );
      expect(
        sentry.events.last.tags,
        containsPair('migration_attempt', 'retry'),
      );
      expect(
        (await importer()).outcome,
        LegacyGuestImportOutcome.explicitChoiceRequired,
      );
      expect(sentry.events, hasLength(2));
      container.dispose();

      final restartedSentry = _RecordingMigrationSentryService();
      final restarted = buildAutomaticImportContainer(service, restartedSentry);
      addTearDown(restarted.dispose);
      final afterRestart = await restarted
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();
      expect(
        afterRestart.outcome,
        LegacyGuestImportOutcome.explicitChoiceRequired,
      );
      expect(restartedSentry.events, isEmpty);
      final detectionAfterRestart = await service.detect();
      expect(detectionAfterRestart.automaticImportEligible, isFalse);
      expect(detectionAfterRestart.automaticImportAttemptsExhausted, isTrue);
      expect(await guestFile.readAsBytes(), guestBytesBefore);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getInt(
          localDataPreferenceKey(
            targetIdentity,
            'legacy_guest_workspace_automatic_attempt_count_v1',
          ),
        ),
        2,
      );
      expect(
        preferences.getString(
          localDataPreferenceKey(
            targetIdentity,
            'legacy_guest_workspace_automatic_attempt_version_v1',
          ),
        ),
        _testAppVersion,
      );
      await diagnosticLogger.waitForPendingWrites();
      final diagnostics = await diagnosticFile.readAsString();
      expect(diagnostics, contains('migrationOutcome=failed'));
      expect(diagnostics, contains('stage=creating_portable_stage'));
      await target.close();
    },
  );

  test(
    'automatic non-success result emits exactly one failed outcome',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Automatic result failure');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      await insertTestConversation(target, title: 'Occupied target');
      final diagnosticFile = File(
        p.join(root.path, 'automatic-terminal-outcome-diagnostics.txt'),
      );
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final service = buildService(target, diagnosticLogger: diagnosticLogger);
      final sentry = _RecordingMigrationSentryService();
      final container = buildAutomaticImportContainer(service, sentry);
      addTearDown(container.dispose);

      final result = await container
          .read(legacyGuestWorkspaceAutomaticImporterProvider)
          .call();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.unsupportedTargetConflict,
      );
      final event = sentry.events.single;
      expect(event.level, SentryLevel.error);
      expect(event.tags, containsPair('migration_outcome', 'failed'));
      expect(
        event.tags,
        containsPair('migration_stage', 'verifyingEmptyTarget'),
      );
      expect(event.tags, isNot(contains('migration_error_type')));
      expect(int.parse(event.tags!['migration_item_count']!), isPositive);
      expect(event.tags, containsPair('migration_attempt', 'initial'));
      _expectCurrentSchemaAndTiming(event);
      await diagnosticLogger.waitForPendingWrites();
      final diagnostics = await diagnosticFile.readAsString();
      expect(diagnostics, contains('migrationOutcome=failed'));
      expect(
        diagnostics,
        contains('importOutcome=unsupported_target_conflict'),
      );
      await target.close();
    },
  );

  test('persisting completion failure emits one degraded outcome', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Automatic degraded result');
    await guest.close();

    final preferences = await SharedPreferences.getInstance();
    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(
      target,
      choiceWriter: (key, value) {
        if (value == 'automatic_import_completed') {
          return Future.value(false);
        }
        return preferences.setString(key, value);
      },
    );
    final sentry = _RecordingMigrationSentryService();
    final container = buildAutomaticImportContainer(service, sentry);
    addTearDown(container.dispose);

    final result = await container
        .read(legacyGuestWorkspaceAutomaticImporterProvider)
        .call();

    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    final event = sentry.events.single;
    expect(event.level, SentryLevel.warning);
    expect(event.tags, containsPair('migration_outcome', 'degraded'));
    expect(event.tags, containsPair('migration_stage', 'persistingCompletion'));
    expect(event.tags, containsPair('migration_error_type', 'StateError'));
    expect(
      event.tags,
      containsPair('migration_item_count', result.importedRowCount.toString()),
    );
    expect(event.tags, containsPair('migration_attempt', 'initial'));
    _expectCurrentSchemaAndTiming(event);
  });

  test(
    'upgrade matrix: interrupted v34 automatic import restarts idempotently',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Interrupted Guest import',
      );
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'Retried attachment',
      );
      final source = File(
        p.join(guestAttachments.path, 'interrupted-document.txt'),
      );
      final bytes = <int>[2, 4, 6, 8];
      await source.writeAsBytes(bytes);
      final attachmentId = await guest
          .into(guest.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: source.path,
              fileName: p.basename(source.path),
              type: AttachmentType.document,
              fileSize: bytes.length,
            ),
          );
      await rewindToProductionV34(guest);
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final digest = sha256.convert(bytes).toString().substring(0, 16);
      final preparedTarget = File(
        p.join(
          targetAttachments.path,
          'messages',
          '${message.id}',
          'attachments',
          '$attachmentId',
          'file',
          '$digest-${p.basename(source.path)}',
        ),
      );
      await preparedTarget.parent.create(recursive: true);
      await preparedTarget.writeAsBytes(bytes);
      final abandonedStage = File('${preparedTarget.path}.import-abandoned');
      await abandonedStage.writeAsBytes([0]);

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      await service.recordChoice(
        LegacyGuestWorkspaceChoice.automaticImportRequested,
      );
      final preferences = await SharedPreferences.getInstance();
      final checkpointKey = localDataPreferenceKey(
        targetIdentity,
        'legacy_guest_import_checkpoint_v1',
      );
      await preferences.setString(
        checkpointKey,
        jsonEncode({
          'schema': 1,
          'stage': LegacyGuestImportStage.copyingOwnedFiles.name,
          'status': 'started',
          'elapsedMs': 17,
          'count': 3,
        }),
      );

      final result = await runStartupAutomaticImport(service);

      await expectSuccessfulAutomaticImport(
        service: service,
        result: result,
        guestBytesBefore: guestBytesBefore,
        expectedMeaningfulRows: 3,
        expectedCounts: const _WorkspaceCounts(
          conversations: 1,
          messages: 1,
          attachments: 1,
        ),
        expectedCopiedAssets: 0,
      );
      expect(await abandonedStage.exists(), isFalse);
      expect(await preparedTarget.readAsBytes(), bytes);
      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.attachments).get()).single.filePath,
        preparedTarget.path,
      );
      await imported.close();
    },
  );

  test(
    'upgrade matrix: v34 connector metadata is stripped without rejection',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Recoverable conversation');
      final connectorAccountId = await guest
          .into(guest.connectorAccounts)
          .insert(
            ConnectorAccountsCompanion.insert(
              accountUuid: 'legacy-connector-account',
              provider: 'google',
              providerAccountIdHash: 'legacy-account-hash',
            ),
          );
      await guest
          .into(guest.connectorItems)
          .insert(
            ConnectorItemsCompanion.insert(
              itemUuid: 'legacy-connector-item',
              accountId: connectorAccountId,
              provider: 'google',
              itemType: 'email',
              providerItemIdHash: 'legacy-item-hash',
            ),
          );
      await guest
          .into(guest.connectorSyncCursors)
          .insert(
            ConnectorSyncCursorsCompanion.insert(
              accountId: connectorAccountId,
              provider: 'google',
              itemType: 'email',
              cursorKind: 'incremental',
            ),
          );
      await rewindToProductionV34(guest);
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target);
      final detection = await service.detect();
      expect(detection.automaticImportEligible, isTrue);
      expect(detection.rowCount, 4);
      final result = await runStartupAutomaticImport(service);
      await expectSuccessfulAutomaticImport(
        service: service,
        result: result,
        guestBytesBefore: guestBytesBefore,
        expectedMeaningfulRows: 4,
        expectedCounts: const _WorkspaceCounts(
          conversations: 1,
          messages: 0,
          attachments: 0,
        ),
        expectedCopiedAssets: 0,
      );

      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.conversations).get()).single.title,
        'Recoverable conversation',
      );
      expect(await imported.select(imported.connectorAccounts).get(), isEmpty);
      expect(await imported.select(imported.connectorItems).get(), isEmpty);
      expect(
        await imported.select(imported.connectorSyncCursors).get(),
        isEmpty,
      );
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      await imported.close();
    },
  );

  test('rebases every supported file-backed row into account roots', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final runId = await guest
        .into(guest.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Guest run',
            query: 'Import my local artifact',
            status: AgentRunStatus.completed,
          ),
        );
    final workspaceSource = File(
      p.join(guestAgentWorkspaces.path, 'run', 'source.txt'),
    );
    await workspaceSource.parent.create(recursive: true);
    await workspaceSource.writeAsBytes([1, 2, 3]);
    final workspaceFileId = await guest
        .into(guest.agentWorkspaceFiles)
        .insert(
          AgentWorkspaceFilesCompanion.insert(
            runId: runId,
            filePath: workspaceSource.path,
            fileName: 'source.txt',
            kind: AgentWorkspaceFileKind.document,
            fileSize: 3,
          ),
        );
    final artifactSource = File(
      p.join(guestAgentWorkspaces.path, 'run', 'artifact.bin'),
    );
    await artifactSource.writeAsBytes([4, 5, 6]);
    await guest
        .into(guest.agentArtifactRevisions)
        .insert(
          AgentArtifactRevisionsCompanion.insert(
            workspaceFileId: workspaceFileId,
            runId: runId,
            revisionNumber: 1,
            filePath: artifactSource.path,
            fileSize: 3,
          ),
        );

    final projectId = await guest
        .into(guest.projects)
        .insert(ProjectsCompanion.insert(name: 'Guest project'));
    final projectSource = File(
      p.join(guestProjectVaults.path, 'project', 'document.txt'),
    );
    await projectSource.parent.create(recursive: true);
    await projectSource.writeAsBytes([7, 8, 9]);
    final projectFileId = await guest
        .into(guest.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: projectId,
            filePath: projectSource.path,
            fileName: 'document.txt',
            kind: ProjectFileKind.document,
            fileSize: 3,
          ),
        );
    final projectRevisionSource = File(
      p.join(guestProjectVaults.path, 'project', 'revision.txt'),
    );
    await projectRevisionSource.writeAsBytes([10, 11, 12]);
    await guest
        .into(guest.projectFileRevisions)
        .insert(
          ProjectFileRevisionsCompanion.insert(
            projectFileId: projectFileId,
            revisionNumber: 1,
            filePath: projectRevisionSource.path,
            fileSize: 3,
          ),
        );
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

    final result = await service.importGuestWorkspace();

    expect(
      result.outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    expect(result.copiedAssetCount, 4);
    final imported = await _openDatabase(targetFile, targetIdentity);
    final workspaceFile =
        (await imported.select(imported.agentWorkspaceFiles).get()).single;
    final artifactRevision =
        (await imported.select(imported.agentArtifactRevisions).get()).single;
    final projectFile =
        (await imported.select(imported.projectFiles).get()).single;
    final projectRevision =
        (await imported.select(imported.projectFileRevisions).get()).single;
    expect(workspaceFile.filePath, startsWith(targetAgentWorkspaces.path));
    expect(artifactRevision.filePath, startsWith(targetAgentWorkspaces.path));
    expect(projectFile.filePath, startsWith(targetProjectVaults.path));
    expect(projectRevision.filePath, startsWith(targetProjectVaults.path));
    expect(await File(workspaceFile.filePath).readAsBytes(), [1, 2, 3]);
    expect(await File(artifactRevision.filePath).readAsBytes(), [4, 5, 6]);
    expect(await File(projectFile.filePath).readAsBytes(), [7, 8, 9]);
    expect(await File(projectRevision.filePath).readAsBytes(), [10, 11, 12]);
    for (final filePath in [
      workspaceFile.filePath,
      artifactRevision.filePath,
      projectFile.filePath,
      projectRevision.filePath,
    ]) {
      expect(filePath, isNot(contains('target-user-id')));
    }
    await imported.close();
  });

  test(
    'missing agent file is retained as unavailable without aborting import',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(
        guest,
        title: 'Workspace survives a missing agent file',
      );
      final runId = await guest
          .into(guest.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Guest run with missing file',
              query: 'Keep importing',
              status: AgentRunStatus.completed,
            ),
          );
      await guest
          .into(guest.agentWorkspaceFiles)
          .insert(
            AgentWorkspaceFilesCompanion.insert(
              runId: runId,
              filePath: p.join(
                guestAgentWorkspaces.path,
                'missing',
                'source.txt',
              ),
              fileName: 'source.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: 12,
            ),
          );
      final projectId = await guest
          .into(guest.projects)
          .insert(ProjectsCompanion.insert(name: 'Intact project'));
      final projectSource = File(
        p.join(guestProjectVaults.path, 'intact', 'document.txt'),
      );
      await projectSource.parent.create(recursive: true);
      await projectSource.writeAsBytes([4, 2]);
      await guest
          .into(guest.projectFiles)
          .insert(
            ProjectFilesCompanion.insert(
              projectId: projectId,
              filePath: projectSource.path,
              fileName: 'document.txt',
              kind: ProjectFileKind.document,
              fileSize: 2,
            ),
          );
      await guest.close();

      final diagnosticFile = File(
        p.join(root.path, 'unavailable-owned-file-diagnostics.txt'),
      );
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(target, diagnosticLogger: diagnosticLogger);
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(result.copiedAssetCount, 1);
      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.conversations).get()).single.title,
        'Workspace survives a missing agent file',
      );
      final workspaceFile =
          (await imported.select(imported.agentWorkspaceFiles).get()).single;
      expect(workspaceFile.filePath, startsWith(targetAgentWorkspaces.path));
      expect(workspaceFile.filePath, contains('unavailable-source.txt'));
      expect(await File(workspaceFile.filePath).exists(), isFalse);
      final projectFile =
          (await imported.select(imported.projectFiles).get()).single;
      expect(await File(projectFile.filePath).readAsBytes(), [4, 2]);
      await imported.close();

      await diagnosticLogger.waitForPendingWrites();
      expect(
        await diagnosticFile.readAsString(),
        contains(
          'stage=agent_workspace_file_unavailable status=observed '
          'elapsedMs=0 count=1',
        ),
      );
    },
  );

  test(
    'upgrade matrix: non-empty account target falls back to explicit prompt',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest stays quarantined');
      await rewindToProductionV34(guest);
      await guest.close();
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = await _openDatabase(targetFile, targetIdentity);
      await insertTestConversation(target, title: 'Target wins');
      final service = buildService(target);
      final detection = await service.detect();
      expect(detection.hasLegacyData, isTrue);
      expect(detection.rowCount, 1);
      expect(detection.targetIsEmpty, isFalse);
      expect(detection.automaticImportEligible, isFalse);
      expect(detection.choice, isNull);

      final result = await runStartupAutomaticImport(service);

      expect(result.outcome, LegacyGuestImportOutcome.explicitChoiceRequired);
      expect(await service.getChoice(), isNull);
      expect(
        (await target.select(target.conversations).get()).single.title,
        'Target wins',
      );
      expect(await guestFile.readAsBytes(), guestBytesBefore);
      expect(
        await File('${targetFile.path}.pre-legacy-import.snapshot').exists(),
        isFalse,
      );
      await target.close();
    },
  );

  test(
    'remote inventory cannot hide or block an upload-gated local import',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Guest stays local');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      var remoteInventoryCalls = 0;
      final service = buildService(
        target,
        hasAnyRemoteSyncRows: () async {
          remoteInventoryCalls++;
          throw TimeoutException('remote inventory unavailable');
        },
      );

      final detection = await service.detect();
      expect(detection.hasLegacyData, isTrue);
      expect(detection.targetIsEmpty, isTrue);
      expect(remoteInventoryCalls, 0);

      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      expect(
        (await service.importGuestWorkspace()).outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );
      expect(remoteInventoryCalls, 0);

      final imported = await _openDatabase(targetFile, targetIdentity);
      expect(
        (await imported.select(imported.conversations).get()).single.title,
        'Guest stays local',
      );
      expect(await imported.select(imported.syncQueue).get(), isEmpty);

      final diagnosticFile = File(p.join(root.path, 'sync-diagnostics.txt'));
      await diagnosticFile.create();
      final diagnosticLogger = AppLogger.forTesting(logFile: diagnosticFile);
      final confirmationService = buildService(
        imported,
        diagnosticLogger: diagnosticLogger,
        hasAnyRemoteSyncRows: () async {
          remoteInventoryCalls++;
          throw TimeoutException('remote inventory unavailable');
        },
      );
      await expectLater(
        confirmationService.confirmSync(),
        throwsA(isA<TimeoutException>()),
      );
      expect(remoteInventoryCalls, 1);
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      await diagnosticLogger.waitForPendingWrites();
      final diagnostics = await diagnosticFile.readAsString();
      expect(
        diagnostics,
        contains(
          'operation=legacy_guest_sync_confirmation '
          'stage=checking_remote_inventory status=failed',
        ),
      );
      expect(diagnostics, contains('errorCode=timeout'));
      expect(diagnostics, isNot(contains('remote inventory unavailable')));
      await imported.close();
    },
  );

  test(
    'missing-profile inventory conflict preserves imported data and sync gate',
    () async {
      final imported = await _openDatabase(targetFile, targetIdentity);
      await insertTestConversation(
        imported,
        title: 'Imported conversation remains on Home',
      );
      var confirmationRequired = true;
      final service = buildService(
        imported,
        hasAnyRemoteSyncRows: () async => false,
        isSyncConfirmationRequired: () async => confirmationRequired,
        clearSyncConfirmation: () async => confirmationRequired = false,
      );

      final recovery = await service.resumeOwnedRemoteMirror();

      expect(
        recovery.outcome,
        LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
      );
      expect(recovery.confirmed, isFalse);
      expect(confirmationRequired, isTrue);
      expect(
        (await imported.select(imported.conversations).get()).single.title,
        'Imported conversation remains on Home',
      );
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      await imported.close();
    },
  );

  test(
    'U16 imported Hermes rows do not block initial sync confirmation',
    () async {
      final imported = await _openDatabase(targetFile, targetIdentity);
      addTearDown(imported.close);
      final local = await insertTestConversation(imported);
      await insertTestMessage(imported, conversationId: local.id);
      final hermesId = await imported
          .into(imported.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Private imported Hermes title',
              kind: const Value(ConversationKind.hermesRelay),
            ),
          );
      await insertTestMessage(imported, conversationId: hermesId);
      final deleted = await insertTestConversation(imported, isDeleted: true);
      await insertTestMessage(imported, conversationId: deleted.id);
      var required = true;
      final service = buildService(
        imported,
        isSyncConfirmationRequired: () async => required,
        clearSyncConfirmation: () async => required = false,
      );

      expect((await service.confirmSync()).confirmed, isTrue);
      expect(required, isFalse);
      final queue = await imported.select(imported.syncQueue).get();
      expect(queue.map((row) => row.entityType), ['conversation', 'message']);
      expect(queue.first.entityId, local.id);
    },
  );

  test(
    'U17 missing eligible queue rows name entity counts in export',
    () async {
      final imported = await _openDatabase(targetFile, targetIdentity);
      addTearDown(imported.close);
      final local = await insertTestConversation(
        imported,
        title: 'Private title',
      );
      await insertTestMessage(imported, conversationId: local.id);
      await imported.customStatement('''
      CREATE TRIGGER lose_initial_queue AFTER INSERT ON sync_queue
      BEGIN DELETE FROM sync_queue WHERE id = NEW.id; END
    ''');
      final file = File(p.join(root.path, 'coverage-diagnostics.txt'));
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);
      var required = true;
      final service = buildService(
        imported,
        diagnosticLogger: logger,
        isSyncConfirmationRequired: () async => required,
        clearSyncConfirmation: () async => required = false,
      );

      await expectLater(service.confirmSync(), throwsA(isA<Object>()));
      expect(required, isTrue);
      await logger.waitForPendingWrites();
      final output = await file.readAsString();
      expect(output, contains('errorCode=initial_sync_queue_incomplete'));
      expect(output, contains('errorRuntimeType='));
      for (final entity in ['folder', 'toolData', 'agentMemory', 'costEvent']) {
        expect(output, contains('${entity}MissingCount=0'));
      }
      expect(output, contains('conversationMissingCount=1'));
      expect(output, contains('messageMissingCount=1'));
      expect(output, isNot(contains('Private title')));
    },
  );

  /// Imports a Guest workspace holding one row of every kind that syncs, answers
  /// "Sync Now" and pushes to the fake cloud with the key from [readyEncryption].
  Future<void> expectImportReachesCloud(
    MockSyncAuthService auth, {
    required Future<SyncEncryptionService> Function() readyEncryption,
    Future<void> Function(AppDatabase imported)? editBeforeConfirming,
  }) async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    final folder = await insertTestFolder(guest);
    final chat = await insertTestConversation(guest, folderId: folder.id);
    await insertTestMessage(guest, conversationId: chat.id);
    await insertTestToolData(guest, conversationId: chat.id);
    await guest
        .into(guest.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'guest-memory',
            type: AgentMemoryType.memory,
            title: 'Memory',
            summary: 'Summary',
            scope: AgentMemoryScope.conversation,
            conversationId: Value(chat.id),
          ),
        );
    await guest
        .into(guest.costEvents)
        .insert(
          CostEventsCompanion.insert(
            apiKeyHash: 'key-hash',
            modelId: 'test/model',
            cost: 0.01,
          ),
        );
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(target);
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
    expect(
      (await service.importGuestWorkspace()).outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );
    final imported = await _openDatabase(targetFile, targetIdentity);
    addTearDown(imported.close);
    await editBeforeConfirming?.call(imported);
    final edited = await imported.select(imported.syncQueue).get();
    final confirmation = await buildService(imported).confirmSync();
    expect(confirmation.confirmed, isTrue);
    expect(confirmation.enqueuedCount, 6 - edited.length);
    final encryption = await readyEncryption();

    final server = FakeSyncServer.entitled();
    final adapter = FakeSupabaseAdapter(
      server.newClient(userId: 'target-user-id'),
      userEmail: 'target-user-id@test.com',
    );
    addTearDown(() => (adapter.auth as dynamic).dispose());
    final state = SyncStateMachine(
      SentryService(analytics: AnalyticsService()),
    );
    addTearDown(state.dispose);
    final sentTables = <String>[];
    adapter.beforeUpsert = sentTables.add;
    final bases = <String, List<Object?>>{};
    adapter.onUpsertPayload = (table, rows) => (bases[table] ??= []).addAll([
      for (final row in rows) row['base_revision'],
    ]);
    Future<void> runCycle() async {
      final result = await PushPipeline(
        db: imported,
        encryption: encryption,
        auth: auth,
        queueManager: SyncQueueManager(imported),
        supabase: adapter,
        state: state,
      ).drain();
      expect(result.success, isTrue, reason: result.error);
    }

    await runCycle();
    for (final type in [
      SyncEntityType.folder,
      SyncEntityType.conversation,
      SyncEntityType.message,
      SyncEntityType.toolData,
      SyncEntityType.agentMemory,
      SyncEntityType.costEvent,
    ]) {
      expect(
        server.rowCount(userId: 'target-user-id', type: type),
        1,
        reason: type.name,
      );
    }
    expect(await imported.select(imported.syncQueue).get(), isEmpty);
    // The server accepts a first write only as a create without a base.
    expect(bases['sync_tool_data'], [-1]);
    expect(bases['sync_agent_memories'], [-1]);

    sentTables.clear();
    await runCycle();
    expect(sentTables, isEmpty);
  }

  test('a tool record and a memory edited before "Sync Now" arrive once as a '
      'create', () async {
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn('target-user-id');
    final encryption = await initTestEncryption();

    await expectImportReachesCloud(
      auth,
      readyEncryption: () async => encryption,
      editBeforeConfirming: (imported) async {
        final queue = SyncQueueManager(imported);
        final tool = await imported.select(imported.toolData).getSingle();
        final memory = await imported
            .select(imported.agentMemories)
            .getSingle();
        await ToolDataRepository(
          imported,
          queue,
        ).updateRecord(tool.id, {'key': 'edited'});
        await imported.customStatement(
          'UPDATE agent_memories SET pending_sync = 1, '
          'local_revision = local_revision + 1',
        );
        await queue.enqueue(
          entityType: 'agent_memory',
          entityId: memory.id,
          operation: SyncOperation.update,
        );
        final entries = await imported.select(imported.syncQueue).get();
        expect(entries, hasLength(2));
        for (final entry in entries) {
          expect(entry.operation, SyncOperation.update);
          expect(entry.baseRevision, 0);
        }
      },
    );
  });

  test('an import confirmed with a ready key reaches the cloud', () async {
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn('target-user-id');
    final encryption = await initTestEncryption();

    await expectImportReachesCloud(
      auth,
      readyEncryption: () async => encryption,
    );
  });

  test('an import confirmed with a key from 12 words reaches the '
      'cloud', () async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
    final email =
        'fixture@${DeploymentFixtures.production.anonymousEmailDomain}';
    final salt = Uint8List.fromList(List.filled(16, 7));
    final client = SupabaseClient(
      'https://setup.invalid',
      'synthetic-fixture',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    final authorityOwner = SyncAuthService(supabaseClient: client);
    addTearDown(() async {
      await authorityOwner.dispose();
      await client.dispose();
    });
    await Future<void>.delayed(Duration.zero);

    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn('target-user-id');
    when(() => auth.userEmail).thenReturn(email);
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.isAnonymousAccount).thenReturn(true);
    when(
      auth.captureAnonymousSetupAuthority,
    ).thenAnswer((_) => authorityOwner.captureAnonymousSetupAuthority());
    final operation = auth.stubEncryptionIdentityOperation(
      owner: 'target-user-id',
    );
    when(auth.getStoredSalt).thenAnswer((_) async => null);
    when(
      () => auth.getPendingEncryptionIdentity(operation: operation),
    ).thenAnswer((_) async => null);
    when(auth.isArgon2idSyncWriteEnabled).thenAnswer((_) async => false);
    late EncryptedSyncData verifier;
    when(
      () => auth.storeEncryptionIdentity(
        operation: operation,
        salt: salt,
        verifierCiphertext: any(named: 'verifierCiphertext'),
        verifierNonce: any(named: 'verifierNonce'),
      ),
    ).thenAnswer((call) async {
      verifier = EncryptedSyncData(
        encryptedContent: call.namedArguments[#verifierCiphertext] as String,
        nonce: call.namedArguments[#verifierNonce] as String,
      );
      return null;
    });
    final storage = secureStorage(targetIdentity);
    when(() => operation.checkKeyWrite(storage)).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        ...activationOverrides(auth, MockSyncService()),
        syncAuthProvider.overrideWithValue(auth),
        secureStorageProvider.overrideWithValue(storage),
        syncEncryptionProvider.overrideWith(
          () => SyncEncryptionService(
            secureStorage: storage,
            argon2idParameters: _testArgon2idParameters,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(settingsSyncControllerProvider);
    final password = List.filled(12, 'word').join(' ');
    await controller.stagePendingAnonymousEncryptionSetup(
      email: email,
      password: password,
      salt: salt,
      syncChosen: false,
    );
    final setup = jsonDecode(
      (await storage.readPendingAnonymousAccountSetup())!,
    );
    expect(setup['syncChosen'], isFalse);

    await expectImportReachesCloud(
      auth,
      readyEncryption: () async {
        expect(
          await controller.resumePendingAnonymousEncryptionSetup(),
          isTrue,
        );
        expect(await auth.readSyncEnabledRaw(), 'false');
        final secondDevice = createTestEncryptionService();
        await secondDevice.stageCandidateWithPassphrase(password, salt);
        expect(
          await secondDevice.tryDecryptVerifier(
            verifier,
            context: SyncCiphertextContext(
              ownerUserId: auth.userId!,
              recordType: 'user_sync_profiles.verifier_ciphertext',
              recordId: auth.userId!,
              revision: 0,
            ),
          ),
          isTrue,
        );
        await container
            .read(syncUnlockControllerProvider)
            .completeVerifiedUnlock(
              startBackgroundSync: false,
              resetFailedAttempts: false,
            );
        return container.read(syncEncryptionProvider.notifier);
      },
    );
  });

  test('occupied remote account blocks sync after local recovery', () async {
    final guest = await _openDatabase(
      guestFile,
      const LocalDataIdentity.guest(),
    );
    await insertTestConversation(guest, title: 'Recovered locally');
    await guest.close();

    final target = await _openDatabase(targetFile, targetIdentity);
    final service = buildService(
      target,
      hasAnyRemoteSyncRows: () async => true,
    );
    await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
    expect(
      (await service.importGuestWorkspace()).outcome,
      LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
    );

    final imported = await _openDatabase(targetFile, targetIdentity);
    final confirmationService = buildService(
      imported,
      hasAnyRemoteSyncRows: () async => true,
    );
    final confirmation = await confirmationService.confirmSync();

    expect(
      confirmation.outcome,
      LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
    );
    expect(confirmation.enqueuedCount, 0);
    expect(await imported.select(imported.syncQueue).get(), isEmpty);
    expect(
      (await imported.select(imported.conversations).get()).single.title,
      'Recovered locally',
    );
    await imported.close();
  });

  test(
    'deferred sync confirmation rejects a newly occupied remote account',
    () async {
      var remoteHasRows = false;
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      await insertTestConversation(guest, title: 'Imported only while empty');
      await guest.close();

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        hasAnyRemoteSyncRows: () async => remoteHasRows,
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);
      expect(
        (await service.importGuestWorkspace()).outcome,
        LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      );

      final imported = await _openDatabase(targetFile, targetIdentity);
      final confirmationService = buildService(
        imported,
        hasAnyRemoteSyncRows: () async => remoteHasRows,
      );
      remoteHasRows = true;

      final conflict = await confirmationService.confirmSync();

      expect(
        conflict.outcome,
        LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
      );
      expect(conflict.confirmed, isFalse);
      expect(conflict.enqueuedCount, 0);
      expect(await imported.select(imported.syncQueue).get(), isEmpty);
      final installedMarker = await imported
          .customSelect(
            "SELECT COUNT(*) AS count FROM sync_state "
            "WHERE entity_type = '__legacy_guest_import_v1__'",
          )
          .getSingle();
      expect(installedMarker.read<int>('count'), 1);

      remoteHasRows = false;
      expect((await confirmationService.confirmSync()).confirmed, isTrue);
      await imported.close();
    },
  );

  test(
    'final quiesced preflight rejects before activating target assets',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Guest stays local',
      );
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'Guest asset stays local',
      );
      final sourceBytes = <int>[9, 8, 7, 6];
      final source = File(
        p.join(guestAttachments.path, 'rejected-document.txt'),
      );
      await source.writeAsBytes(sourceBytes);
      final attachmentId = await guest
          .into(guest.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: source.path,
              fileName: p.basename(source.path),
              type: AttachmentType.document,
              fileSize: sourceBytes.length,
            ),
          );
      await guest.close();
      final digest = sha256.convert(sourceBytes).toString().substring(0, 16);
      final targetAsset = File(
        p.join(
          targetAttachments.path,
          'messages',
          '${message.id}',
          'attachments',
          '$attachmentId',
          'file',
          '$digest-${p.basename(source.path)}',
        ),
      );

      final target = await _openDatabase(targetFile, targetIdentity);
      final service = buildService(
        target,
        beforePrepare: () async {
          expect(await targetAsset.exists(), isFalse);
          await insertTestConversation(target, title: 'Concurrent account row');
        },
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(
        result.outcome,
        LegacyGuestImportOutcome.unsupportedTargetConflict,
      );
      expect(await targetAsset.exists(), isFalse);
      expect(
        await targetAttachments
            .list(recursive: true)
            .where((entity) => entity is File)
            .toList(),
        isEmpty,
      );
      expect(
        (await target.select(target.conversations).get()).single.title,
        'Concurrent account row',
      );
      await target.close();
    },
  );

  test(
    'failed install restores the target, cleans assets, and retains snapshots',
    () async {
      final guest = await _openDatabase(
        guestFile,
        const LocalDataIdentity.guest(),
      );
      final conversation = await insertTestConversation(
        guest,
        title: 'Never partially installed',
      );
      final message = await insertTestMessage(
        guest,
        conversationId: conversation.id,
        content: 'Never partially installed asset',
      );
      final sourceBytes = <int>[4, 2, 4, 2];
      final source = File(p.join(guestAttachments.path, 'rolled-back.txt'));
      await source.writeAsBytes(sourceBytes);
      final attachmentId = await guest
          .into(guest.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: source.path,
              fileName: p.basename(source.path),
              type: AttachmentType.document,
              fileSize: sourceBytes.length,
            ),
          );
      await guest.close();
      final digest = sha256.convert(sourceBytes).toString().substring(0, 16);
      final targetAsset = File(
        p.join(
          targetAttachments.path,
          'messages',
          '${message.id}',
          'attachments',
          '$attachmentId',
          'file',
          '$digest-${p.basename(source.path)}',
        ),
      );
      final guestBytesBefore = await guestFile.readAsBytes();

      final target = AppDatabase.forTesting(
        NativeDatabase(targetFile),
        localDataIdentity: targetIdentity,
        databaseFileOverride: targetFile,
        beforeRestoreInstall: () => throw StateError('forced install failure'),
      );
      await target.customSelect('SELECT 1').getSingle();
      List<int>? preparedAssetBytes;
      final service = buildService(
        target,
        afterPrepare: () async {
          preparedAssetBytes = await targetAsset.readAsBytes();
        },
      );
      await service.recordChoice(LegacyGuestWorkspaceChoice.importRequested);

      final result = await service.importGuestWorkspace();

      expect(result.outcome, LegacyGuestImportOutcome.installFailedRolledBack);
      expect(preparedAssetBytes, sourceBytes);
      expect(result.rollbackSnapshotRetained, isTrue);
      expect(await guestFile.readAsBytes(), guestBytesBefore);
      expect(await targetAsset.exists(), isFalse);
      expect(
        await File(
          p.join(
            root.path,
            'chatapp.legacy-guest.${targetIdentity.namespace}.snapshot.sqlite',
          ),
        ).exists(),
        isTrue,
      );
      final rollback = File('${targetFile.path}.pre-legacy-import.snapshot');
      expect(await rollback.exists(), isTrue);
      await AppDatabase.validateRestoreCandidate(
        rollback,
        requireCurrentSchema: true,
      );

      final restored = await _openDatabase(targetFile, targetIdentity);
      expect(await restored.select(restored.conversations).get(), isEmpty);
      await restored.close();
    },
  );
}

final class _RecordingMigrationSentryService extends SdkTestSentryService {
  _RecordingMigrationSentryService()
    : super(analytics: AnalyticsService(defaultEnabled: true));

  final events = <SentryEvent>[];

  @override
  bool get isActive => isEnabled;

  @override
  Future<SentryId> captureEvent(SentryEvent event) async {
    events.add(event);
    return const SentryId.empty();
  }
}

final class _ThrowingMigrationSentryService extends SdkTestSentryService {
  _ThrowingMigrationSentryService()
    : super(analytics: AnalyticsService(defaultEnabled: true));

  @override
  void captureLegacyGuestMigrationOutcome({
    required LegacyGuestMigrationOutcome outcome,
    required String stage,
    required String? sanitizedErrorType,
    required int schemaFrom,
    required int schemaTo,
    required int itemCount,
    required int elapsedMs,
    required LegacyGuestMigrationAttempt attempt,
  }) {
    throw StateError('test telemetry failure');
  }
}

final class _RecordingMobileBackupWorkManager
    implements MobileBackupWorkManager {
  final registrations = <String>[];

  @override
  Future<void> initialize() async {}

  @override
  Future<void> registerPeriodicTask({
    required String uniqueName,
    required Duration frequency,
    required Duration initialDelay,
    required String preferenceKey,
    required bool wifiOnly,
  }) async {
    registrations.add(uniqueName);
  }

  @override
  Future<void> cancelByUniqueName(String uniqueName) async {}
}

void _expectCurrentSchemaAndTiming(SentryEvent event) {
  expect(
    event.tags,
    containsPair(
      'migration_schema_from',
      AppDatabase.currentSchemaVersion.toString(),
    ),
  );
  expect(
    event.tags,
    containsPair(
      'migration_schema_to',
      AppDatabase.currentSchemaVersion.toString(),
    ),
  );
  expect(
    int.parse(event.tags!['migration_elapsed_ms']!),
    greaterThanOrEqualTo(0),
  );
}

Future<AppDatabase> _openDatabase(File file, LocalDataIdentity identity) async {
  await file.parent.create(recursive: true);
  final database = AppDatabase.forTesting(
    NativeDatabase(file),
    localDataIdentity: identity,
    databaseFileOverride: file,
  );
  await database.customSelect('SELECT 1').getSingle();
  return database;
}

Future<_WorkspaceCounts> _workspaceCounts(AppDatabase database) async {
  Future<int> count(String table) async {
    final row = await database
        .customSelect('SELECT COUNT(*) AS row_count FROM $table')
        .getSingle();
    return row.read<int>('row_count');
  }

  return _WorkspaceCounts(
    conversations: await count('conversations'),
    messages: await count('messages'),
    attachments: await count('attachments'),
  );
}

final class _WorkspaceCounts {
  const _WorkspaceCounts({
    required this.conversations,
    required this.messages,
    required this.attachments,
  });

  final int conversations;
  final int messages;
  final int attachments;

  @override
  bool operator ==(Object other) =>
      other is _WorkspaceCounts &&
      other.conversations == conversations &&
      other.messages == messages &&
      other.attachments == attachments;

  @override
  int get hashCode => Object.hash(conversations, messages, attachments);

  @override
  String toString() =>
      '_WorkspaceCounts(conversations: $conversations, '
      'messages: $messages, attachments: $attachments)';
}
