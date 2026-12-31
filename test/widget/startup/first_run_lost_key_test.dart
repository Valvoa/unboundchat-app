// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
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
  _exerciseLostKey(windows: false);
  _exerciseLostKey(windows: true);
}

void _exerciseLostKey({required bool windows}) {
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  testWidgets(
    windows
        ? 'Windows recovery checks the database before moving the store'
        : 'lost key with user data preserves bytes and retries the real open path',
    (tester) async {
      // Same startup seam as interrupted_first_run_test. No Android power-cut
      // claim: the channel models a key write lost after a successful reply.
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

      final keyFile = File('${root.path}/flutter_secure_storage.dat');
      final previous = File('${keyFile.path}.unreadable');
      late File file;
      late List<int> original;
      await tester.runAsync(() async {
        final first = process();
        await boot(first);
        final db = first.read(databaseProvider);
        expect(await db.select(db.conversations).get(), isEmpty);
        expect(await db.select(db.messages).get(), isEmpty);
        final journal = await db
            .customSelect('PRAGMA journal_mode')
            .getSingle();
        final sync = await db.customSelect('PRAGMA synchronous').getSingle();
        // Only engine settings, never key bytes or user rows.
        debugPrint(
          'Fixture journal_mode=${journal.data.values.single} '
          'synchronous=${sync.data.values.single}',
        );
        await insertTestConversation(db, title: 'must survive');
        await first
            .read(onboardingNotifierProvider.notifier)
            .completeOnboarding();
        await close(first);
        file = await AppDatabase.getDatabaseFile();
        original = await file.readAsBytes();
        final keyName = SecureDatabaseEncryptionKeyStore()
            .physicalKeyForTesting(const LocalDataIdentity.guest());
        expect(secure.remove(keyName), isNotNull);
        if (windows) {
          await keyFile.create();
          await previous.writeAsBytes([1, 2]);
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
      var attempts = 0;
      await tester.runAsync(() async {
        observation = owner
            .wait('local_data', () async {
              attempts++;
              if (windows) {
                await startup.checkWindowsStoreBeforeAuth(cold);
              }
              return boot(cold);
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

      await waitForFailure();
      expect(find.text("Can't open your data"), findsOneWidget);
      for (var retry = 0; retry < 2; retry++) {
        await tester.tap(find.text('Try again'));
        await tester.pump();
        await waitForFailure();
        expect(attempts, retry + 2);
        expect(find.text("Can't open your data"), findsOneWidget);
      }
      await tester.runAsync(() async {
        expect(await file.readAsBytes(), original);
        if (windows) {
          expect(await keyFile.length(), 0);
          expect(await previous.readAsBytes(), [1, 2]);
        }
      });
      expect(
        logs.where(
          (line) =>
              line.contains('event=performance.startup_step.failed') &&
              line.contains('step=local_data') &&
              line.contains('errorType=ApplicationError'),
        ),
        hasLength(3),
      );
      expect(ready.value, isFalse);
      Future<void> confirm() async {
        await tester.tap(find.text('Start fresh on this device…'));
        await tester.pumpAndSettle();
        expect(find.text('Start fresh on this device?'), findsOneWidget);
        expect(
          find.textContaining(
            'The key store of this device is damaged. You will be signed out, and saved API keys have to be entered again. The old file is kept.',
          ),
          windows ? findsOneWidget : findsNothing,
        );
        await tester.tap(find.text('Start fresh'));
      }

      if (windows) {
        for (final plaintext in [if (Platform.isLinux) false, true]) {
          await tester.runAsync(() async {
            if (plaintext) {
              await file.writeAsString('SQLite format 3\u0000');
            } else {
              expect(
                (await Process.run('chmod', ['000', file.path])).exitCode,
                0,
              );
            }
          });
          final firstLog = logs.length;
          await confirm();
          for (var i = 0; i < 1000 && !ready.value; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 10));
            if (logs
                .skip(firstLog)
                .any(
                  (line) =>
                      line.contains('storage.local_data_set_aside.failed'),
                )) {
              break;
            }
          }
          await tester.pumpAndSettle();
          expect(ready.value, isFalse);
          expect(find.textContaining('nothing was changed'), findsOneWidget);
          await tester.runAsync(() async {
            if (!plaintext) {
              expect(
                (await Process.run('chmod', ['600', file.path])).exitCode,
                0,
              );
            }
            expect(await keyFile.exists(), isTrue);
            expect(await keyFile.length(), 0);
            expect(await previous.readAsBytes(), [1, 2]);
            expect(await File('${previous.path}.1').exists(), isFalse);
            expect(
              await Directory('${file.parent.path}/set-aside').exists(),
              isFalse,
            );
            expect(await File('${file.path}.set-aside.json').exists(), isFalse);
            if (plaintext) {
              expect(await file.readAsString(), 'SQLite format 3\u0000');
              await file.writeAsBytes(original);
            } else {
              expect(await file.readAsBytes(), original);
            }
          });
          expect(
            logs
                .skip(firstLog)
                .singleWhere(
                  (line) =>
                      line.contains('storage.local_data_set_aside.failed'),
                ),
            contains('filesMoved=0'),
          );
        }
      }

      await confirm();
      for (var i = 0; i < 1000 && !ready.value; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
      await tester.runAsync(() async {
        final saved = await Directory('${file.parent.path}/set-aside')
            .list(recursive: true)
            .where(
              (entry) => entry is File && entry.path.endsWith('chatapp.sqlite'),
            )
            .cast<File>()
            .toList();
        expect(saved, hasLength(1));
        expect(await saved.single.readAsBytes(), original);
        expect(await file.readAsBytes(), isNot(original));
        if (windows) {
          expect(await previous.readAsBytes(), [1, 2]);
          expect(await File('${previous.path}.1').length(), 0);
          expect(await keyFile.exists(), isFalse);
        }
      });
      final failures = logs
          .where(
            (line) => line.contains('event=performance.startup_step.failed'),
          )
          .toList();
      for (var i = 0; i < failures.length; i++) {
        expect(failures[i], contains('reason=missing_key'));
        expect(failures[i], contains('errorCode=database_encryption_failed'));
        expect(failures[i], contains('attempt=${i + 1}'));
      }
    },
  );
}
