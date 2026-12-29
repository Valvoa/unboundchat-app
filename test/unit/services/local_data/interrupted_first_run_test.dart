// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';

import '../../../helpers/test_data_builders.dart';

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

const _key =
    '000102030405060708090a0b0c0d0e0f'
    '101112131415161718191a1b1c1d1e1f';
const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

void main() {
  late Directory root;
  late PathProviderPlatform oldPaths;
  late Map<String, String> secure;
  Completer<String?>? heldRead;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cold_start_fixtures_');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    secure = {};
    heldRead = null;
    SharedPreferences.setMockInitialValues({'app_locale': 'en'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          final args = (call.arguments as Map).cast<String, dynamic>();
          final key = args['key'] as String;
          switch (call.method) {
            case 'read':
              if (heldRead != null) return heldRead!.future;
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
  });

  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = oldPaths;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await root.delete(recursive: true);
  });

  ProviderContainer process() {
    final backup = _Backup();
    when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
    return ProviderContainer(
      overrides: [
        backupServiceProvider.overrideWithValue(backup),
        tasksRepositoryProvider.overrideWithValue(_Tasks()),
      ],
    );
  }

  Future<LocalDataIdentity> boot(ProviderContainer process) =>
      startup.initializeStartupLocalDataIdentity(
        process,
        allowPersistedFallback: false,
      );

  Future<void> close(ProviderContainer process) async {
    if (process.exists(databaseProvider)) {
      await process.read(databaseProvider).close();
    }
    process.dispose();
  }

  String keyName() => SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
    const LocalDataIdentity.guest(),
  );

  testWidgets('normal first run and second cold launch keep the same guest', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final first = process();
      expect(await boot(first), const LocalDataIdentity.guest());
      expect(await first.read(onboardingCompletedProvider.future), isFalse);
      await first
          .read(onboardingNotifierProvider.notifier)
          .completeOnboarding();
      await insertTestConversation(first.read(databaseProvider), title: 'kept');
      final savedKey = secure[keyName()];
      await close(first);

      final second = process();
      expect(await boot(second), const LocalDataIdentity.guest());
      expect(await second.read(onboardingCompletedProvider.future), isTrue);
      expect(
        second.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.ready,
      );
      expect(
        (await second
                .read(databaseProvider)
                .select(second.read(databaseProvider).conversations)
                .get())
            .single
            .title,
        'kept',
      );
      expect(secure[keyName()], savedKey);
      await close(second);
    });
  });

  for (final savedKey in [false, true]) {
    testWidgets('saved finish, no database, key persisted=$savedKey resumes', (
      tester,
    ) async {
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({'onboarding_completed': true});
        if (savedKey) secure[keyName()] = _key;
        final cold = process();
        expect(await boot(cold), const LocalDataIdentity.guest());
        expect(await cold.read(onboardingCompletedProvider.future), isTrue);
        expect(await (await AppDatabase.getDatabaseFile()).exists(), isTrue);
        expect(secure[keyName()], savedKey ? _key : isNotNull);
        expect(cold.read(localDataPartitionControllerProvider).isReady, isTrue);
        await close(cold);
      });
    });
  }

  testWidgets(
    'an encrypted database with no key shows Try again and keeps bytes',
    (tester) async {
      late File file;
      late List<int> before;
      late String savedKey;
      await tester.runAsync(() async {
        final first = process();
        await boot(first);
        await insertTestConversation(
          first.read(databaseProvider),
          title: 'kept',
        );
        await close(first);
        file = await AppDatabase.getDatabaseFile();
        before = await file.readAsBytes();
        savedKey = secure.remove(keyName())!;
      });
      final cold = process();
      final owner = StartupWaitController();
      late Future<LocalDataIdentity> completion;
      await tester.pumpWidget(
        startup.startupLoadingSurface(cold, startup: owner),
      );
      await tester.runAsync(() async {
        completion = owner.wait('local_data', () => boot(cold));
        // Real database work runs in another isolate, outside the fake clock.
        for (var i = 0; i < 1000 && !owner.needsRetry; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      expect(owner.needsRetry, isTrue);
      await tester.pumpAndSettle();
      final retry = find.byKey(const ValueKey('startup_retry'));
      expect(retry, findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(secure[keyName()], isNull);
      await tester.runAsync(
        () async => expect(await file.readAsBytes(), before),
      );

      LocalDataIdentity? result;
      await tester.runAsync(() async {
        secure[keyName()] = savedKey;
        unawaited(completion.then((identity) => result = identity));
      });
      await tester.tap(retry);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        for (var i = 0; i < 1000 && result == null && !owner.needsRetry; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      expect(
        result,
        const LocalDataIdentity.guest(),
        reason:
            'Try again must reopen a settled failed database, not cache its error',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        final db = cold.read(databaseProvider);
        expect((await db.select(db.conversations).get()).single.title, 'kept');
        await close(cold);
      });
      owner.dispose();
    },
  );

  for (final canonicalPresent in [false, true]) {
    testWidgets(
      'interrupted encryption file swap, canonical=$canonicalPresent resumes without loss',
      (tester) async {
        await tester.runAsync(() async {
          secure[keyName()] = _key;
          SharedPreferences.setMockInitialValues({
            'onboarding_completed': true,
          });
          final plain = AppDatabase.unencryptedForTesting();
          await insertTestConversation(plain, title: 'kept through file swap');
          await plain.close();
          final file = await AppDatabase.getDatabaseFile();
          final rollback = File('${file.path}.encryption-rollback');
          if (canonicalPresent) {
            final plaintext = await file.readAsBytes();
            await DatabaseEncryptionManager.instance.prepare(
              file,
              const LocalDataIdentity.guest(),
            );
            await rollback.writeAsBytes(plaintext, flush: true);
          } else {
            await file.rename(rollback.path);
            await File(
              '${file.path}.encryption-staging',
            ).writeAsString('unfinished staging', flush: true);
          }
          final cold = process();
          expect(await boot(cold), const LocalDataIdentity.guest());
          final db = cold.read(databaseProvider);
          expect(
            (await db.select(db.conversations).get()).single.title,
            'kept through file swap',
          );
          expect(await rollback.exists(), isFalse);
          expect(secure[keyName()], _key);
          await close(cold);
        });
      },
    );
  }

  testWidgets('an unresolved recovery can be retried from the startup view', (
    tester,
  ) async {
    final cold = process();
    final owner = StartupWaitController();
    var attempts = 0;
    final recovery = StartupRecoveryController(
      attempt: (_) async => ++attempts == 1
          ? const StartupRecoveryResult(StartupRecoveryStatus.unresolved)
          : const StartupRecoveryResult.ready(),
    );
    late Future<LocalDataIdentity> initialization;
    await tester.runAsync(() async {
      initialization = startup.initializeStartupLocalDataIdentity(
        cold,
        allowPersistedFallback: false,
        recovery: recovery,
        onRecoveryCreated: owner.observeRecovery,
      );
    });
    final completion = owner.wait(
      'local_data',
      () => initialization,
      onRetry: () => unawaited(recovery.retry()),
    );
    await tester.pumpWidget(
      startup.startupLoadingSurface(cold, startup: owner),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    expect(attempts, 1);
    await tester.tap(find.byKey(const ValueKey('startup_retry')));
    await tester.runAsync(
      () => initialization.timeout(const Duration(seconds: 10)),
    );
    await tester.pump();
    await completion;
    expect(attempts, 2);
    expect(cold.read(localDataPartitionControllerProvider).isReady, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => close(cold));
    owner.dispose();
  });

  testWidgets(
    'a keystore read with no reply is visible and late reply resumes',
    (tester) async {
      heldRead = Completer<String?>();
      final cold = process();
      final owner = StartupWaitController();
      StartupRecoveryController? recovery;
      late Future<LocalDataIdentity> initialization;
      await tester.runAsync(() async {
        initialization = startup.initializeStartupLocalDataIdentity(
          cold,
          allowPersistedFallback: false,
          onRecoveryCreated: (value) {
            recovery = value;
            owner.observeRecovery(value);
          },
        );
      });
      final completion = owner.wait(
        'local_data',
        () => initialization,
        onRetry: () {
          if (recovery != null) unawaited(recovery!.retry());
        },
      );
      await tester.pumpWidget(
        startup.startupLoadingSurface(cold, startup: owner),
      );
      await tester.pump(const Duration(seconds: 20));
      await tester.pumpAndSettle();
      expect(find.text('Taking longer than usual…'), findsOneWidget);
      expect(find.byKey(const ValueKey('startup_retry')), findsNothing);
      expect(cold.exists(databaseProvider), isFalse);
      final read = heldRead!;
      heldRead = null;
      await tester.runAsync(() async {
        read.complete(null);
        await initialization.timeout(const Duration(seconds: 10));
      });
      await tester.pump();
      await completion;
      expect(cold.read(localDataPartitionControllerProvider).isReady, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => close(cold));
      owner.dispose();
    },
  );
}
