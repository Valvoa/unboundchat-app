// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:flutter_test/flutter_test.dart' as test_api show test;
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/restore_open_guard.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_set_aside.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/backup_restore_fixture.dart';
import '../../../helpers/joined_test_body.dart';
import '../../../helpers/mock_services.dart' show MockSyncService;
import '../../../helpers/test_data_builders.dart';

late JoinedTestBody _bodyOwner;

void test(String description, FutureOr<void> Function() body) {
  test_api.test(description, () => _bodyOwner.run(body));
}

class _TestPartitionHooks implements LocalDataPartitionHooks {
  _TestPartitionHooks({required this.syncService});

  final MockSyncService syncService;
  Future<void> Function()? onInvalidateAndRebuild;
  Future<void> Function()? onClose;
  Future<void> Function()? onQuiesce;

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {
    await onClose?.call();
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    syncService.endDatabaseRestore();
    await onInvalidateAndRebuild?.call();
  }

  @override
  Future<void> quiesceBackupsIfActive() async {
    await onQuiesce?.call();
  }

  @override
  Future<void> quiesceSyncIfActive() => syncService.beginDatabaseRestore();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BackupRestoreFixture fixture;
  late _TestPartitionHooks partitionHooks;
  setUp(() async {
    _bodyOwner = JoinedTestBody();
    fixture = BackupRestoreFixture();
    partitionHooks = _TestPartitionHooks(syncService: fixture.sync);
    await fixture.initialize();
  });
  tearDown(() async {
    await _bodyOwner.join();
    await fixture.close();
  });
  for (final scenario in [
    (failRebuild: false, reminderFailure: ''),
    (failRebuild: true, reminderFailure: ''),
    (failRebuild: false, reminderFailure: 'inventory'),
    (failRebuild: false, reminderFailure: 'visibility'),
  ]) {
    final failRebuild = scenario.failRebuild;
    final failReminder = scenario.reminderFailure.isNotEmpty;
    test(
      'U11 fresh Guest production restore failRebuild=$failRebuild'
      '${failReminder ? ' reminder reconciliation throws ${scenario.reminderFailure}' : ''}',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        const identity = LocalDataIdentity.guest();
        final sourceDevice = Directory(p.join(fixture.root.path, 'source'));
        await fixture.destination(
          sourceDevice,
          LocalDataIdentity.authenticated('synthetic-restore-source'),
          hooks: partitionHooks,
        );
        final source = fixture.backup;
        final chats = [
          for (var index = 0; index < 13; index++)
            await insertTestConversation(
              fixture.database,
              title: 'restored chat $index',
            ),
        ];
        final attachments = await AppDirectories.getAttachmentsDirectory(
          identity: fixture.database.localDataIdentity,
        );
        for (var index = 0; index < 36; index++) {
          final message = await insertTestMessage(
            fixture.database,
            conversationId: chats[index % chats.length].id,
            content: 'synthetic restored message $index',
          );
          if (index < 4) {
            final bytes = [index, 42, 17];
            final file = File(p.join(attachments.path, 'fixture-$index.bin'));
            await file.writeAsBytes(bytes, flush: true);
            await fixture.database
                .into(fixture.database.attachments)
                .insert(
                  AttachmentsCompanion.insert(
                    messageId: message.id,
                    filePath: file.path,
                    fileName: 'fixture-$index.bin',
                    type: AttachmentType.document,
                    fileSize: bytes.length,
                  ),
                );
          }
        }
        final created = await source.createBackup(
          customPath: fixture.root.path,
        );
        expect(created.success, isTrue, reason: created.error);
        fixture.secureValues.clear();
        SharedPreferences.setMockInitialValues({});
        await fixture.destination(
          Directory(p.join(fixture.root.path, 'fresh')),
          identity,
          useProductionHooks: true,
        );
        await sourceDevice.delete(recursive: true);
        final db = await AppDatabase.getDatabaseFile(identity: identity);
        await db.writeAsString('lost');
        await LocalDataSetAside().run(
          database: db,
          identity: identity,
          appVersion: 'test',
          reason: 'missing_key',
        );
        final files = BackupFileService(identity: identity);
        final old = await files.saveBackupFile(
          await File(created.filePath!).readAsBytes(),
          await files.generateBackupFileName(),
        );
        await old.setLastModified(DateTime.utc(2020));
        await files.cleanupOldBackups(0);
        expect(await old.exists(), isTrue);
        if (failRebuild) {
          when(
            fixture.scheduler.rebindActiveIdentity,
          ).thenThrow(StateError('PRIVATE_PROVIDER_FAILURE'));
        }
        if (failReminder) {
          when(fixture.reminders.listUnrestricted).thenAnswer((_) async {
            expect(
              lines.any(
                (line) => line.contains(
                  'event=backup.restore.progress phase=committed',
                ),
              ),
              isTrue,
            );
            if (scenario.reminderFailure == 'inventory') {
              throw StateError('PRIVATE_REMINDER_FAILURE');
            }
            return [];
          });
          when(
            fixture.reminders.reconcileVisibility,
          ).thenThrow(StateError('PRIVATE_REMINDER_FAILURE'));
        }
        final result = await fixture.backup.restoreFromFile(
          filePath: created.filePath!,
        );
        expect(result.success, !failRebuild, reason: result.error);
        await files.cleanupOldBackups(0);
        expect(await old.exists(), isTrue);
        if (failRebuild) {
          expect(
            lines.where(
              (line) =>
                  line.contains('event=recovery.provider_rebuild.failed') &&
                  line.contains('provider=settings_backup_scheduler') &&
                  line.contains(
                    'errorCode=local_data_provider_rebuild_failed',
                  ) &&
                  line.contains('errorRuntimeType=StateError'),
            ),
            hasLength(2),
          );
          expect(lines.join('\n'), isNot(contains('PRIVATE_PROVIDER_FAILURE')));
          when(fixture.scheduler.rebindActiveIdentity).thenAnswer((_) async {});
          expect(
            await fixture.container
                .read(localDataPartitionControllerProvider.notifier)
                .retryFailedOperation(),
            isTrue,
          );
          expect(
            await fixture.database.select(fixture.database.conversations).get(),
            isEmpty,
          );
          return;
        }
        expect(
          fixture.container.read(localDataPartitionControllerProvider).isReady,
          isTrue,
        );
        expect(
          await fixture.database.select(fixture.database.conversations).get(),
          hasLength(13),
        );
        expect(
          (await fixture.database.select(fixture.database.messages).get()).map(
            (message) => message.content,
          ),
          [
            for (var index = 0; index < 36; index++)
              'synthetic restored message $index',
          ],
        );
        if (failReminder) {
          expect(
            lines.any(
              (line) =>
                  line.contains('event=backup.restore_cleanup.degraded') &&
                  line.contains('phase=task_reminders'),
            ),
            isTrue,
          );
          expect(lines.join('\n'), isNot(contains('PRIVATE_REMINDER_FAILURE')));
          // Retry native effects on the committed graph without restoring again.
          when(fixture.reminders.listUnrestricted).thenAnswer((_) async => []);
          when(fixture.reminders.reconcileVisibility).thenAnswer((_) async {});
          final repository =
              fixture.container.read(tasksRepositoryProvider)
                  as TaskReminderReconciler;
          expect((await repository.reconcileTaskReminders()).retryCount, 0);
        }
        final restored = await fixture.database
            .select(fixture.database.attachments)
            .get();
        expect(restored, hasLength(4));
        for (var index = 0; index < restored.length; index++) {
          expect(await File(restored[index].filePath).readAsBytes(), [
            index,
            42,
            17,
          ]);
        }
      },
    );
  }
  _registerFreshRestoreTests(
    database: () => fixture.database,
    backup: () => fixture.backup,
    container: () => fixture.container,
    temporaryRoot: () => fixture.root,
    destination: (device, identity) =>
        fixture.destination(device, identity, hooks: partitionHooks),
    hooks: () => partitionHooks,
    reopen: () => fixture.reopen(partitionHooks),
    clearSecureStore: () => fixture.secureValues.clear(),
  );
}

void _registerFreshRestoreTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required ProviderContainer Function() container,
  required Directory Function() temporaryRoot,
  required Future<void> Function(Directory, LocalDataIdentity) destination,
  required _TestPartitionHooks Function() hooks,
  required Future<void> Function() reopen,
  required void Function() clearSecureStore,
}) {
  for (final signedIn in [true, false]) {
    for (final failRebuild in [false, true]) {
      test(
        'E16 fresh restore signedIn=$signedIn failRebuild=$failRebuild',
        () async {
          final sourceDevice = Directory(
            p.join(temporaryRoot().path, 'source-device'),
          );
          await destination(
            sourceDevice,
            LocalDataIdentity.authenticated('fresh-restore-account'),
          );
          await (await SharedPreferences.getInstance()).setString(
            'theme_mode_v3',
            'light',
          );
          final chat = await insertTestConversation(
            database(),
            title: 'backup chat',
          );
          await insertTestMessage(
            database(),
            conversationId: chat.id,
            content: 'hello',
          );
          await insertTestMessage(
            database(),
            conversationId: chat.id,
            content: 'ACCOUNT BACKUP READY.',
            role: MessageRole.assistant,
          );
          final created = await backup().createBackup(
            customPath: temporaryRoot().path,
            options: const BackupOptions(includeApiKeys: false),
          );
          expect(created.success, isTrue, reason: created.error);
          // Mirror pm clear: only the exported file survives app storage.
          await HermesMediaVault.releaseClosedPartition(
            database().localDataIdentity,
          );
          clearSecureStore();
          SharedPreferences.setMockInitialValues({});
          final identity = signedIn
              ? LocalDataIdentity.authenticated('fresh-restore-account')
              : const LocalDataIdentity.guest();
          final device = Directory(
            p.join(temporaryRoot().path, 'fresh-device'),
          );
          await destination(device, identity);
          await sourceDevice.delete(recursive: true);
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool('onboarding_completed', true);
          await prefs.setString('theme_mode_v3', 'dark');
          expect(
            await container().read(syncAuthProvider).isSyncEnabled(),
            isFalse,
          );
          if (failRebuild) {
            final previous = await insertTestConversation(
              database(),
              title: 'keep me',
            );
            await insertTestMessage(
              database(),
              conversationId: previous.id,
              content: 'old first',
            );
            await insertTestMessage(
              database(),
              conversationId: previous.id,
              content: 'old second',
            );
          }
          var rebuilds = 0;
          hooks().onClose = () => database().close();
          hooks().onInvalidateAndRebuild = () async {
            await reopen();
            rebuilds++;
            // This is the real device-reminder reconciliation that production
            // runs even when a freshly onboarded workspace has no tasks.
            await RestoreGuard.pass(
              () => DriftTasksRepository(
                database(),
                admission: container().read(
                  localDataWorkAdmissionBarrierProvider,
                ),
              ).reconcileTaskReminders(),
            );
            if (failRebuild) {
              throw StateError('forced persistent rebuild failure');
            }
          };
          final result = await backup().restoreFromFile(
            filePath: created.filePath!,
          );
          expect(result.success, !failRebuild, reason: result.error);
          if (failRebuild) {
            expect(result.errorType, BackupErrorType.databaseError);
            // The graph can stay blocked, but disk rollback must be complete.
            expect(rebuilds, 2);
          }
          await prefs.reload();
          expect(
            prefs.getString('theme_mode_v3'),
            failRebuild ? 'dark' : 'light',
            reason: 'Preferences must roll back even when both rebuilds fail',
          );
          hooks().onClose = null;
          hooks().onInvalidateAndRebuild = null;
          await destination(device, identity);
          await backup().recoverPendingRestore();
          expect(
            (await database().select(database().conversations).get())
                .single
                .title,
            failRebuild ? 'keep me' : 'backup chat',
          );
          expect(
            (await database().select(database().messages).get()).map(
              (m) => m.content,
            ),
            failRebuild
                ? ['old first', 'old second']
                : ['hello', 'ACCOUNT BACKUP READY.'],
          );
        },
      );
    }
  }
}
