// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_set_aside.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_data_builders.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

class _Backup extends Mock implements BackupService {}

class _Client extends Mock implements SupabaseClient {}

class _Auth extends Mock implements GoTrueClient {}

class _Tasks extends Mock implements TasksRepository, TaskReminderReconciler {
  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() async =>
      const TaskReminderReconciliationReport();
}

// The real startup fixture has no background consumers. These hooks still run
// through the production partition controller and await the database close.
class _StartupHooks extends Mock implements LocalDataPartitionHooks {
  _StartupHooks(this.container);
  final ProviderContainer container;
  int rebuilds = 0;
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {
    if (container.exists(databaseProvider)) {
      await container.read(databaseProvider).close();
    }
  }

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {
    rebuilds++;
    container.invalidate(databaseProvider);
  }
}

void main() {
  PackageInfo.setMockInitialValues(
    appName: 'UnboundChat',
    packageName: 'test.unboundchat',
    version: '1.5.180',
    buildNumber: '565',
    buildSignature: '',
  );
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  for (final guestFailed in [true, false]) {
    for (final scenario in [
      for (final reason in ['missing_key', 'malformed_key', 'decrypt_failed'])
        (reason: reason, interruption: null),
      if (!guestFailed)
        for (final reason in ['malformed_key', 'decrypt_failed'])
          (reason: reason, interruption: 'plan_published'),
      for (final step in ['plan_published', 'file_moved'])
        (reason: 'missing_key', interruption: step),
    ]) {
      final reason = scenario.reason;
      final interruption = scenario.interruption;
      final partitionKind = guestFailed ? 'guest' : 'account';
      testWidgets(
        'signed-in $partitionKind $reason interruption=$interruption recovers only the failed partition',
        (tester) async {
          // Real SQLCipher files, restored auth and recovery; only background
          // consumers and platform storage are replaced by deterministic fixtures.
          final root = (await tester.runAsync(
            () => Directory(
              '${Directory.current.path}/build',
            ).createTemp('startup-brick-'),
          ))!;
          final oldPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _Paths(root.absolute.path);
          AppDirectories.clearCache();
          SharedPreferences.setMockInitialValues({'app_locale': 'en'});
          final secure = <String, String>{};
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(channel, (call) async {
            final args = (call.arguments as Map).cast<String, dynamic>();
            final key = args['key'] as String;
            switch (call.method) {
              case 'read':
                return secure[key];
              case 'write':
                secure[key] = args['value'] as String;
                return null;
              case 'delete':
                secure.remove(key);
                return null;
              default:
                throw StateError('unexpected secure storage call');
            }
          });
          final processes = <ProviderContainer>[];
          ProviderContainer process() {
            final backup = _Backup();
            when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
            final result = ProviderContainer(
              overrides: [
                localDataPartitionHooksProvider.overrideWith(
                  (ref) => _StartupHooks(ref.container),
                ),
                backupServiceProvider.overrideWithValue(backup),
                tasksRepositoryProvider.overrideWithValue(_Tasks()),
              ],
            );
            processes.add(result);
            return result;
          }

          Future<void> close(ProviderContainer container) async {
            if (container.exists(databaseProvider)) {
              await container.read(databaseProvider).close();
            }
            container.dispose();
            processes.remove(container);
          }

          Future<LocalDataIdentity> boot(ProviderContainer container) =>
              startup.initializeStartupLocalDataIdentity(
                container,
                allowPersistedFallback: false,
              );

          final account = LocalDataIdentity.authenticated('synthetic-account');
          final client = _Client();
          final auth = _Auth();
          when(() => client.auth).thenReturn(auth);
          when(() => auth.currentUser).thenReturn(
            User(
              id: account.userId!,
              appMetadata: {},
              userMetadata: {},
              aud: 'authenticated',
              createdAt: '2026-10-29T00:00:00Z',
            ),
          );
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => const Stream.empty());
          final owner = StartupWaitController();
          var stopping = false;
          final ready = ValueNotifier(false);
          Future<void>? observation;
          addTearDown(() async {
            stopping = true;
            await tester.pumpWidget(const SizedBox.shrink());
            owner.dispose();
            await tester.pump();
            await tester.runAsync(() async {
              await observation;
              for (final container in processes.toList()) {
                await close(container);
              }
              AppDirectories.clearCache();
              PathProviderPlatform.instance = oldPaths;
              messenger.setMockMethodCallHandler(channel, null);
              AppLogger.instance.clearSessionSink();
              await root.delete(recursive: true);
            });
            ready.dispose();
          });

          late File file;
          late List<int> original;
          late File accountFile;
          late List<int> accountBytes;
          late Map<String, String> accountKeys;
          await tester.runAsync(() async {
            final first = process();
            await boot(first);
            final db = first.read(databaseProvider);
            expect(await db.select(db.conversations).get(), isEmpty);
            expect(await db.select(db.messages).get(), isEmpty);
            await insertTestConversation(db, title: 'guest sentinel');
            await close(first);
            file = await AppDatabase.getDatabaseFile();
            original = await file.readAsBytes();
            final accountDb = AppDatabase(identity: account);
            await insertTestConversation(accountDb, title: 'account sentinel');
            await accountDb.close();
            accountFile = await AppDatabase.getDatabaseFile(identity: account);
            accountBytes = await accountFile.readAsBytes();
            accountKeys = Map.of(secure);
            final keyName = SecureDatabaseEncryptionKeyStore()
                .physicalKeyForTesting(
                  guestFailed ? const LocalDataIdentity.guest() : account,
                );
            switch (reason) {
              case 'missing_key':
                secure.remove(keyName);
              case 'malformed_key':
                secure[keyName] = 'synthetic-malformed-key';
              case 'decrypt_failed':
                secure[keyName] = List.filled(64, '0').join();
            }
            if (interruption != null) {
              final failed = guestFailed ? file : accountFile;
              final failedIdentity = guestFailed
                  ? const LocalDataIdentity.guest()
                  : account;
              await expectLater(
                LocalDataSetAside(
                  afterStep: (step) async {
                    if (step == interruption ||
                        (interruption == 'file_moved' &&
                            step ==
                                'file_moved_${failed.uri.pathSegments.last}')) {
                      throw StateError('synthetic process interruption');
                    }
                  },
                ).run(
                  database: failed,
                  identity: failedIdentity,
                  appVersion: 'test',
                  reason: reason,
                ),
                throwsStateError,
              );
            }
          });
          final cold = process();
          await tester.pumpWidget(
            ValueListenableBuilder<bool>(
              valueListenable: ready,
              builder: (_, loaded, child) => loaded
                  ? const MaterialApp(home: Text('home'))
                  : startup.startupLoadingSurface(cold, startup: owner),
            ),
          );
          await tester.runAsync(() async {
            observation = owner
                .wait('local_data', () {
                  return startup.initializeStartupLocalDataIdentity(
                    cold,
                    allowPersistedFallback: false,
                    restoredClient: client,
                  );
                })
                .then<void>((_) {
                  ready.value = true;
                })
                .catchError((Object error) {
                  if (!stopping) {
                    Error.throwWithStackTrace(error, StackTrace.current);
                  }
                });
          });
          Future<void> waitForFailure() async {
            for (var i = 0; i < 1000 && !ready.value; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump(const Duration(milliseconds: 10));
              if (owner.state == StartupWaitState.failed) {
                break;
              }
            }
            expect(owner.state, StartupWaitState.failed);
            await tester.pumpAndSettle();
          }

          if (interruption == null ||
              (!guestFailed && interruption == 'plan_published')) {
            await waitForFailure();
            expect(find.text("Can't open your data"), findsOneWidget);
            if (interruption == 'plan_published') {
              // The real replacement hook opens the database and would hide
              // a still-missing key behind a generic replacement failure.
              final hooks =
                  cold.read(localDataPartitionHooksProvider) as _StartupHooks;
              expect(hooks.rebuilds, 0);
            }
            expect(cold.read(localDataIdentityProvider), account);
            await tester.runAsync(() async {
              expect(await LocalDataSetAside.hasPending(accountFile), isFalse);
              expect(await accountFile.readAsBytes(), accountBytes);
              expect(await file.readAsBytes(), original);
            });
            expect(ready.value, isFalse);
            expect(
              logs.any(
                (line) =>
                    line.contains('event=ui.startup_database.failed') &&
                    line.contains('partitionKind=$partitionKind') &&
                    line.contains('reason=$reason') &&
                    line.contains('errorCode=database_encryption_failed') &&
                    line.contains('errorType='),
              ),
              isTrue,
            );
            await tester.tap(find.text('Start fresh on this device…'));
            await tester.pumpAndSettle();
            expect(find.text('Start fresh on this device?'), findsOneWidget);
            await tester.tap(find.text('Start fresh'));
          }
          for (var i = 0; i < 1000 && !ready.value; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 10));
          }
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            final failedFile = guestFailed ? file : accountFile;
            final preservedFile = guestFailed ? accountFile : file;
            final preservedOriginal = guestFailed ? accountBytes : original;
            expect(
              await preservedFile.exists(),
              isTrue,
              reason:
                  '$partitionKind failure must never move the other database',
            );
            expect(await preservedFile.readAsBytes(), preservedOriginal);
            final receipts = await Directory('${file.parent.path}/set-aside')
                .list(recursive: true)
                .where(
                  (entry) =>
                      entry is File && entry.path.endsWith('receipt.json'),
                )
                .cast<File>()
                .toList();
            expect(receipts, hasLength(1));
            final receipt =
                jsonDecode(await receipts.single.readAsString()) as Map;
            expect(receipt['database'], failedFile.uri.pathSegments.last);
            expect(receipt['reason'], reason);
            expect(
              await File(
                '${receipts.single.parent.path}/${receipt['database']}',
              ).readAsBytes(),
              guestFailed ? original : accountBytes,
            );
            final failedIdentity = guestFailed
                ? const LocalDataIdentity.guest()
                : account;
            final failedKey = SecureDatabaseEncryptionKeyStore()
                .physicalKeyForTesting(failedIdentity);
            for (final entry in accountKeys.entries.where(
              (e) => e.key != failedKey,
            )) {
              expect(secure[entry.key], entry.value);
            }
            final active = cold.read(databaseProvider);
            if (guestFailed) {
              expect(
                (await active.select(active.conversations).get()).single.title,
                'account sentinel',
              );
            } else {
              expect(await active.select(active.conversations).get(), isEmpty);
              expect(secure[failedKey], isNotNull);
            }
            await close(cold);
            final guest = AppDatabase();
            try {
              final rows = await guest.select(guest.conversations).get();
              if (guestFailed) {
                // Account startup need not create an unused Guest database.
                // Opening it proves a fresh workspace and a usable key.
                expect(rows, isEmpty);
                expect(secure[failedKey], isNotNull);
              } else {
                expect(rows.single.title, 'guest sentinel');
              }
            } finally {
              await guest.close();
            }
          });
          for (final outcome in ['started', 'ok']) {
            expect(
              logs.any(
                (line) =>
                    line.contains(
                      'event=storage.local_data_set_aside.$outcome',
                    ) &&
                    line.contains('partitionKind=$partitionKind') &&
                    line.contains('reason=$reason'),
              ),
              isTrue,
            );
          }
          expect(find.text('home'), findsOneWidget);
        },
      );
    }
  }
}
