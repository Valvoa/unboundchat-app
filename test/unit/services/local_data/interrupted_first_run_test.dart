// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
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
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/background/hermes_background_send_provider.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/desktop_preferences.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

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
  Completer<void>? firstPinRead;
  (String, String)? refused;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cold_start_fixtures_');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    secure = {};
    heldRead = null;
    firstPinRead = null;
    refused = null;
    SharedPreferences.setMockInitialValues({'app_locale': 'en'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          final args = (call.arguments as Map).cast<String, dynamic>();
          final key = args['key'] as String;
          if ((call.method, key) == refused) {
            throw PlatformException(code: 'unavailable');
          }
          switch (call.method) {
            case 'read':
              if (heldRead != null) return heldRead!.future;
              if (key == 'app_lock_pin_verifier_v1' && firstPinRead != null) {
                final read = firstPinRead!;
                firstPinRead = null;
                await read.future;
              }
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

  ProviderContainer process({
    AppLogger? backgroundLogger,
    DateTime Function()? clock,
  }) {
    final backup = _Backup();
    when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
    return ProviderContainer(
      overrides: [
        backupServiceProvider.overrideWithValue(backup),
        tasksRepositoryProvider.overrideWithValue(_Tasks()),
        if (clock != null)
          appLockServiceProvider.overrideWith(
            () => AppLockService(clock: clock),
          ),
        if (backgroundLogger != null) ...[
          hermesBackgroundSendPlatformProvider.overrideWithValue(
            TargetPlatform.android,
          ),
          hermesBackgroundSendLoggerProvider.overrideWithValue(
            backgroundLogger,
          ),
        ],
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

  void deviceAuthentication(bool supported) {
    const channel = MethodChannel('plugins.flutter.io/local_auth');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          call.method == 'getAvailableBiometrics' ? <String>[] : supported,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  for (final (damaged, supported, expected) in [
    (true, true, AppLockMode.biometric),
    (true, false, AppLockMode.disabled),
    (false, true, AppLockMode.disabled),
  ]) {
    test(
      'device authentication available=$supported, settings reset=$damaged',
      () async {
        deviceAuthentication(supported);
        await File(
          '${root.path}/shared_preferences.json',
        ).writeAsString(damaged ? '{' : '{}');
        SharedPreferences.resetStatic();
        DesktopPreferences.register();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.settingsLost, damaged);
        final cold = ProviderContainer.test();
        await waitForStartupAppLock(cold);
        expect(cold.read(appLockSettingsProvider).mode, expected);
        expect(
          cold.read(isAppLockedProvider),
          expected != AppLockMode.disabled,
        );
        expect(prefs.containsKey('app_lock_mode'), isFalse);
        if (expected == AppLockMode.biometric) {
          final lock = cold.read(appLockServiceProvider.notifier);
          expect(await lock.unlock(biometricAuthenticated: true), isTrue);
          await lock.setMode(AppLockMode.disabled);
          await prefs.reload();
          expect(prefs.getInt('app_lock_mode'), AppLockMode.disabled.index);
          final next = ProviderContainer.test();
          await waitForStartupAppLock(next);
          expect(next.read(isAppLockedProvider), isFalse);
        }
      },
    );
  }

  group('database directory at startup', () {
    late Directory data;
    late SharedPreferences preferences;
    final storage = SecureStorageService();
    late List<String> logs;

    setUp(() async {
      preferences = await SharedPreferences.getInstance();
      data = await AppDirectories.getDatabaseDirectory();
      await storage.saveAppLockPinVerifier('123456');
      await storage.writeAppLockPinThrottle(
        failedAttempts: 3,
        nextAllowedAt: DateTime.utc(2030),
      );
      logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });

    Future<void> expectDrain() async {
      const codec = StandardMethodCodec();
      final reply = await TestDefaultBinaryMessengerBinding
          .instance
          .defaultBinaryMessenger
          .handlePlatformMessage(
            hermesBackgroundSendChannel.name,
            codec.encodeMethodCall(const MethodCall('drain')),
            null,
          );
      expect(codec.decodeEnvelope(reply!), isTrue);
    }

    test(
      'a late PIN read lets background startup continue before setup',
      () async {
        final reply = firstPinRead = Completer<void>();
        final file = await File('${root.path}/send.log').create();
        final cold = process(
          backgroundLogger: AppLogger.forTesting(logFile: file),
        );
        final owner = StartupWaitController();
        addTearDown(() async {
          if (!reply.isCompleted) reply.complete();
          owner.dispose();
          await close(cold);
        });

        await clearPreviousInstallPin(
          preferences,
        ).timeout(InteractionBudgets.storage + const Duration(seconds: 2));
        expect(firstPinRead, isNull);
        expect(
          logs.where(
            (line) =>
                line.contains('timedOut=true') && line.contains('app_lock_pin'),
          ),
          hasLength(1),
        );
        await owner.wait(
          'local_data',
          () => startup.initializeStartupLocalDataIdentity(
            cold,
            allowPersistedFallback: false,
            allowBackgroundRecovery: true,
          ),
        );
        cold.read(hermesBackgroundSendProvider);
        await expectDrain();

        final slow = Completer<void>();
        owner.addListener(() {
          if (owner.state == StartupWaitState.slow && !slow.isCompleted) {
            slow.complete();
          }
        });
        final lock = owner.wait(
          'app_lock',
          () => waitForStartupAppLock(cold),
          within: const Duration(milliseconds: 100),
        );
        await slow.future.timeout(const Duration(seconds: 3));
        expect(cold.read(isAppLockResolvedProvider), isFalse);
        reply.complete();
        await lock.timeout(const Duration(seconds: 3));
        expect(cold.read(isAppLockedProvider), isFalse);
        expect(await storage.hasAppLockPinVerifier(), isFalse);
        expect(await storage.readAppLockPinThrottle(), isNull);

        final service = cold.read(appLockServiceProvider.notifier);
        expect(await service.setPin('654321', forSetup: true), isTrue);
        await service.setMode(AppLockMode.pin);
        final next = ProviderContainer.test();
        await waitForStartupAppLock(next);
        expect(
          await next
              .read(appLockServiceProvider.notifier)
              .unlock(pin: '654321'),
          isTrue,
        );
      },
    );

    test('headless send registers despite a PIN read error', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final file = await File('${root.path}/send.log').create();
      final headless = ProviderContainer.test(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesBackgroundSendPlatformProvider.overrideWithValue(
            TargetPlatform.android,
          ),
          hermesBackgroundSendLoggerProvider.overrideWithValue(
            AppLogger.forTesting(logFile: file),
          ),
        ],
      );
      refused = ('read', 'app_lock_pin_verifier_v1');
      await clearPreviousInstallPin(preferences);
      expect(headless.exists(appLockServiceProvider), isFalse);
      headless.read(hermesBackgroundSendProvider);
      await expectLater(
        waitForStartupAppLock(headless),
        throwsA(isA<SecureStorageException>()),
      );
      await expectDrain();
    });

    testWidgets('a new installation opens after creating its first database', (
      tester,
    ) async {
      final first = process();
      await tester.runAsync(() async {
        await clearPreviousInstallPin(preferences);
        expect(first.exists(appLockServiceProvider), isFalse);
        await boot(first);
        await waitForStartupAppLock(first);
        expect(await (await AppDatabase.getDatabaseFile()).exists(), isTrue);
        expect(first.read(appLockSettingsProvider).mode, AppLockMode.disabled);
        expect(await storage.hasAppLockPinVerifier(), isFalse);
        expect(await storage.readAppLockPinThrottle(), isNull);
        expect(
          logs.where((line) => line.contains('clear_previous_install_pin')),
          hasLength(1),
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: LockOverlay(
            locked: first.read(isAppLockedProvider),
            lock: (_) => const Text('PIN'),
            child: const Text('Home'),
          ),
        ),
      );
      expect(find.text('PIN'), findsNothing);
      expect(find.text('Home'), findsOneWidget);
      await tester.runAsync(() => close(first));
    });

    Future<void> expectPinRetained() async {
      final cold = ProviderContainer.test();
      await waitForStartupAppLock(cold);
      expect(cold.read(appLockSettingsProvider).mode, AppLockMode.pin);
      expect(cold.read(isAppLockedProvider), isTrue);
      expect(await storage.hasAppLockPinVerifier(), isTrue);
      expect((await storage.readAppLockPinThrottle())?.failedAttempts, 3);
    }

    test('device authentication keeps the PIN and delay', () async {
      deviceAuthentication(true);
      SharedPreferences.resetStatic();
      DesktopPreferences.register();
      final saved = await SharedPreferences.getInstance();
      await saved.setInt('app_lock_mode', AppLockMode.pin.index);
      final first = process();
      await boot(first);
      await insertTestConversation(first.read(databaseProvider), title: 'kept');
      await close(first);

      final file = File('${root.path}/shared_preferences.json');
      await file.writeAsString('{', flush: true);
      SharedPreferences.resetStatic();
      DesktopPreferences.register();
      final recovered = await SharedPreferences.getInstance();
      expect(await File('${file.path}.unreadable').readAsString(), '{');
      expect(recovered.settingsLost, isTrue);
      expect(jsonDecode(await file.readAsString()), {
        'flutter.$desktopSettingsLostKey': true,
      });

      var now = DateTime.utc(2030).subtract(const Duration(seconds: 5));
      final cold = process(clock: () => now);
      addTearDown(() => close(cold));
      await clearPreviousInstallPin(recovered);
      expect(logs, isNot(contains(contains('clear_previous_install_pin'))));
      await boot(cold);
      await waitForStartupAppLock(cold);
      expect(cold.read(appLockSettingsProvider).mode, AppLockMode.pin);
      expect(cold.read(isAppLockedProvider), isTrue);
      final lock = cold.read(appLockServiceProvider.notifier);
      expect(await lock.unlock(pin: '123456'), isFalse);
      final delay = await storage.readAppLockPinThrottle();
      expect(delay?.failedAttempts, 3);
      expect(delay?.nextAllowedAt, DateTime.utc(2030));
      now = DateTime.utc(2030);
      expect(await lock.unlock(pin: '123456'), isTrue);
      expect(cold.read(isAppLockedProvider), isFalse);
      final db = cold.read(databaseProvider);
      expect((await db.select(db.conversations).get()).single.title, 'kept');
    });

    test('a saved mode skips cleanup even with an empty directory', () async {
      await preferences.setInt('app_lock_mode', AppLockMode.pin.index);
      await clearPreviousInstallPin(preferences);
      await expectPinRetained();
    });

    for (final name in [
      'chatapp.sqlite',
      'chatapp.account.${LocalDataIdentity.authenticated('other').namespace}.sqlite',
      'chatapp.sqlite-wal',
      'chatapp.sqlite.restore-staged',
      'chatapp.sqlite.restore-rollback',
      'chatapp.sqlite.restore-journal.1',
      'chatapp.sqlite.set-aside.json',
      'set-aside/previous/chatapp.sqlite',
    ]) {
      test('keeps the device PIN with $name', () async {
        await File('${data.path}/$name').create(recursive: true);
        await clearPreviousInstallPin(preferences);
        await expectPinRetained();
      });
    }

    test('directory errors preserve the PIN', () async {
      await data.delete();
      await File(data.path).create();
      await clearPreviousInstallPin(preferences);
      expect(
        logs,
        contains(contains('storage.secure_storage_key_check.degraded')),
      );
      await expectPinRetained();
    });

    for (final (key, restart) in [
      ('app_lock_pin_throttle_v1', false),
      ('app_lock_pin_verifier_v1', false),
      ('app_lock_pin_verifier_v1', true),
    ]) {
      test('finish cleanup at $key (restart $restart)', () async {
        refused = ('delete', key);
        await clearPreviousInstallPin(preferences);
        expect(await storage.hasAppLockPinVerifier(), isTrue);
        expect(
          logs,
          contains(contains('storage.secure_storage_key_check.degraded')),
        );
        refused = null;
        if (restart) {
          SharedPreferences.resetStatic();
          await clearPreviousInstallPin(await SharedPreferences.getInstance());
        }
        await File('${data.path}/chatapp.sqlite').create();
        final cold = ProviderContainer.test();
        await waitForStartupAppLock(cold);
        expect(cold.read(isAppLockedProvider), isFalse);
        expect(await storage.hasAppLockPinVerifier(), isFalse);
        expect(await storage.readAppLockPinThrottle(), isNull);
      });
    }
  });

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

  for (final damage in ['empty', 'truncated', 'binary']) {
    testWidgets('$damage desktop settings allow chats and a clean restart', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final first = process();
        await boot(first);
        await insertTestConversation(
          first.read(databaseProvider),
          title: 'kept',
        );
        final savedKey = secure[keyName()];
        await close(first);

        final file = File('${root.path}/shared_preferences.json');
        final bytes = switch (damage) {
          'empty' => <int>[],
          'binary' => [0xff, 0x80],
          _ => utf8.encode('{"flutter.analytics_enabled":true,'),
        };
        await file.writeAsBytes(bytes);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final temp = File('${file.path}.tmp');
        await temp.writeAsString('{"flutter.analytics_enabled":true}');
        var reports = 0;
        for (final restarted in [false, true]) {
          SharedPreferences.setMockInitialValues({});
          DesktopPreferences.register();
          final analytics = AnalyticsService(
            emitRemotely: true,
            rpc: (_, _) async {
              reports++;
              return 'recorded';
            },
            authBootstrap: () async => null,
          );
          final cold = process();
          try {
            await analytics.bootstrapAuth();
            expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
            expect(analytics.isEnabled, isFalse);
            expect(await boot(cold), const LocalDataIdentity.guest());
            await analytics.initialize();
            await analytics.logEvent('app_started');
            await analytics.flushForTesting();
            expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
            expect(analytics.isEnabled, isFalse);
            expect(
              await cold.read(onboardingCompletedProvider.future),
              restarted,
            );
            if (!restarted) {
              await cold
                  .read(onboardingNotifierProvider.notifier)
                  .completeOnboarding();
            }
            expect(
              cold.read(localDataPartitionAccessProvider),
              LocalDataPartitionAccess.ready,
            );
            final db = cold.read(databaseProvider);
            expect(
              (await db.select(db.conversations).get()).single.title,
              'kept',
            );
            expect(secure[keyName()], savedKey);
          } finally {
            analytics.dispose();
            await close(cold);
          }
        }
        expect(reports, 0);
        expect(temp.existsSync(), isFalse);
        expect(
          logs.where((line) => line.contains('reason=invalid_preferences')),
          hasLength(1),
        );
        expect(await File('${file.path}.unreadable').readAsBytes(), bytes);
      });
    });
  }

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
    expect(find.text('Nothing has been deleted'), findsOneWidget);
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
