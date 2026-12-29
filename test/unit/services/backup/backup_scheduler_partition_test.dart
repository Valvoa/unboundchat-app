// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_run_ledger.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/storage/secure_storage_service.dart';

final class _WorkRegistration {
  const _WorkRegistration({
    required this.uniqueName,
    required this.preferenceKey,
  });

  final String uniqueName;
  final String preferenceKey;
}

final class _FakeMobileBackupWorkManager implements MobileBackupWorkManager {
  var initializeCount = 0;
  final registrations = <_WorkRegistration>[];
  final cancellations = <String>[];

  @override
  Future<void> initialize() async {
    initializeCount++;
  }

  @override
  Future<void> registerPeriodicTask({
    required String uniqueName,
    required Duration frequency,
    required Duration initialDelay,
    required String preferenceKey,
    required bool wifiOnly,
  }) async {
    registrations.add(
      _WorkRegistration(uniqueName: uniqueName, preferenceKey: preferenceKey),
    );
  }

  @override
  Future<void> cancelByUniqueName(String uniqueName) async {
    cancellations.add(uniqueName);
  }
}

final class _MockBackupService extends Mock implements BackupService {}

final class _MockS3BackupProvider extends Mock implements S3BackupProvider {}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

const _keyMaterial = BackupEncryptionKeyMaterial(
  passphraseKdfSalt: 'salt',
  passphraseWrappingKey: 'passphrase-key',
  deviceWrappingKey: 'device-key',
  passphraseKdf: BackupPassphraseKdf.argon2id,
  argon2idParameters: crypto_isolate.argon2idV1Parameters,
  argon2idProfileVersion: 1,
);

Map<String, Object> _savedSchedule(
  LocalDataIdentity identity,
  ScheduledBackupSettings settings,
) => {
  localDataPreferenceKey(identity, 'scheduled_backup_settings'): jsonEncode(
    settings.toJson(),
  ),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform oldPaths;
  setUp(() async {
    final parent = Directory(
      '${Directory.current.path}/build/backup-core-tests',
    );
    await parent.create(recursive: true);
    root = await parent.createTemp('scheduler-');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(root.path);
    AppDirectories.clearCache();
  });
  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = oldPaths;
    await root.delete(recursive: true);
  });

  testWidgets('desktop next tick runs after an unknown upload throws', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(
      _savedSchedule(
        const LocalDataIdentity.guest(),
        const ScheduledBackupSettings(
          enabled: true,
          preferredHour: 0,
          preferredMinute: 0,
        ),
      ),
    );
    final scheduler = DesktopBackupScheduler();
    final errors = <Object>[];
    var calls = 0;
    runZonedGuarded(() {
      scheduler.startScheduler(() async {
        calls++;
        throw const BackupException(
          'Transport stalled',
          BackupErrorType.cloudUploadOutcomeUnknown,
        );
      });
    }, (error, stack) => errors.add(error));
    try {
      await tester.pump();
      expect(calls, 1);
      await tester.pump(const Duration(minutes: 1));
      expect(calls, 2);
      expect(errors, hasLength(2));
      expect(
        errors,
        everyElement(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.cloudUploadOutcomeUnknown,
          ),
        ),
      );
    } finally {
      scheduler.stopScheduler();
    }
  });

  group('mobile scheduled backup partition binding', () {
    test(
      'outgoing work is cancelled and incoming enabled work gets its marker',
      () async {
        final accountA = LocalDataIdentity.authenticated('account-a');
        final accountB = LocalDataIdentity.authenticated('account-b');
        const enabled = ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local},
        );
        SharedPreferences.setMockInitialValues({
          ..._savedSchedule(accountA, enabled),
          ..._savedSchedule(accountB, enabled),
        });
        final workManager = _FakeMobileBackupWorkManager();
        final schedulerA = MobileBackupScheduler(
          identity: accountA,
          workManager: workManager,
        );
        final schedulerB = MobileBackupScheduler(
          identity: accountB,
          workManager: workManager,
        );

        await schedulerA.rebindActiveIdentity();
        final registrationA = workManager.registrations.single;
        await schedulerA.unbindActiveIdentity();
        await schedulerB.rebindActiveIdentity();
        final registrationB = workManager.registrations.last;

        expect(workManager.cancellations, contains(registrationA.uniqueName));
        expect(registrationB.uniqueName, isNot(registrationA.uniqueName));
        expect(
          registrationB.preferenceKey,
          localDataPreferenceKey(accountB, 'pending_scheduled_backup'),
        );
        expect(registrationB.preferenceKey, isNot(registrationA.preferenceKey));
        expect(registrationA.uniqueName, isNot(contains('account-a')));
        expect(registrationB.uniqueName, isNot(contains('account-b')));
      },
    );

    test(
      'disabled incoming account does not inherit outgoing schedule',
      () async {
        final accountA = LocalDataIdentity.authenticated('enabled-account');
        final accountB = LocalDataIdentity.authenticated('disabled-account');
        const enabled = ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local},
        );
        const disabled = ScheduledBackupSettings(targets: {BackupTarget.local});
        SharedPreferences.setMockInitialValues({
          ..._savedSchedule(accountA, enabled),
          ..._savedSchedule(accountB, disabled),
        });
        final workManager = _FakeMobileBackupWorkManager();
        final schedulerA = MobileBackupScheduler(
          identity: accountA,
          workManager: workManager,
        );
        final schedulerB = MobileBackupScheduler(
          identity: accountB,
          workManager: workManager,
        );

        await schedulerA.rebindActiveIdentity();
        await schedulerA.unbindActiveIdentity();
        await schedulerB.rebindActiveIdentity();

        expect(workManager.registrations, hasLength(1));
        expect(workManager.cancellations, hasLength(3));
        expect(
          workManager.cancellations.last,
          isNot(workManager.registrations.single.uniqueName),
        );
      },
    );

    test(
      'Guest retains the legacy work name and pending preference key',
      () async {
        const guest = LocalDataIdentity.guest();
        SharedPreferences.setMockInitialValues(
          _savedSchedule(
            guest,
            const ScheduledBackupSettings(
              enabled: true,
              targets: {BackupTarget.local},
            ),
          ),
        );
        final workManager = _FakeMobileBackupWorkManager();
        final scheduler = MobileBackupScheduler(
          identity: guest,
          workManager: workManager,
        );

        await scheduler.rebindActiveIdentity();

        expect(
          workManager.registrations.single.uniqueName,
          'unboundchat_scheduled_backup_task',
        );
        expect(
          workManager.registrations.single.preferenceKey,
          'pending_scheduled_backup',
        );
      },
    );

    test(
      'due marker survives scheduler restart and stays with its identity',
      () async {
        final accountA = LocalDataIdentity.authenticated('account-a');
        final accountB = LocalDataIdentity.authenticated('account-b');
        const pendingTimestamp = '2026-09-08T12:00:00.000Z';
        const enabled = ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local},
        );
        SharedPreferences.setMockInitialValues({
          ..._savedSchedule(accountA, enabled),
          ..._savedSchedule(accountB, enabled),
          localDataPreferenceKey(accountA, 'pending_scheduled_backup'):
              pendingTimestamp,
        });

        final beforeRestart = MobileBackupScheduler(
          identity: accountA,
          workManager: _FakeMobileBackupWorkManager(),
        );
        expect(await beforeRestart.readPendingBackup(), pendingTimestamp);

        final afterRestart = MobileBackupScheduler(
          identity: accountA,
          workManager: _FakeMobileBackupWorkManager(),
        );
        final otherIdentity = MobileBackupScheduler(
          identity: accountB,
          workManager: _FakeMobileBackupWorkManager(),
        );

        expect(await afterRestart.readPendingBackup(), pendingTimestamp);
        expect(await afterRestart.shouldRunBackup(), isTrue);
        expect(await otherIdentity.readPendingBackup(), isNull);
      },
    );
  });

  test(
    'unavailable selected destination keeps pending and last success unchanged',
    () async {
      final account = LocalDataIdentity.authenticated('mobile-account');
      const pendingTimestamp = '2026-09-08T12:00:00.000Z';
      const settings = ScheduledBackupSettings(
        enabled: true,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues({
        ..._savedSchedule(account, settings),
        localDataPreferenceKey(account, 'pending_scheduled_backup'):
            pendingTimestamp,
      });
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
      when(
        () => backupService.createBackup(
          keyMaterial: _keyMaterial,
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          onProgress: null,
          customPath: null,
        ),
      ).thenAnswer(
        (_) async => BackupResult.success(filePath: '/local/fallback'),
      );
      final scheduler = MobileBackupScheduler(
        identity: account,
        workManager: _FakeMobileBackupWorkManager(),
      );

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      );

      expect(executed, isFalse);
      verifyNever(
        () => backupService.createBackup(
          keyMaterial: _keyMaterial,
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          onProgress: null,
          customPath: null,
        ),
      );
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        isNull,
      );
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'pending_scheduled_backup'),
        ),
        pendingTimestamp,
      );
    },
  );

  test('mobile scheduled backup reads only its identity backup path', () async {
    final account = LocalDataIdentity.authenticated('mobile-account');
    const pendingTimestamp = '2026-09-08T12:00:00.000Z';
    const accountPath = '/backups/mobile-account';
    const settings = ScheduledBackupSettings(
      enabled: true,
      targets: {BackupTarget.local},
    );
    SharedPreferences.setMockInitialValues({
      ..._savedSchedule(account, settings),
      'custom_backup_path': '/backups/wrong-shared-path',
      localDataPreferenceKey(account, 'custom_backup_path'): accountPath,
      localDataPreferenceKey(account, 'pending_scheduled_backup'):
          pendingTimestamp,
    });
    final backupService = _MockBackupService();
    String? usedPath;
    when(
      () => backupService.createBackup(
        keyMaterial: _keyMaterial,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
        onProgress: null,
        customPath: any(named: 'customPath'),
      ),
    ).thenAnswer((invocation) async {
      usedPath = invocation.namedArguments[#customPath] as String?;
      return BackupResult.success(filePath: '$usedPath/backup');
    });
    final scheduler = MobileBackupScheduler(
      identity: account,
      workManager: _FakeMobileBackupWorkManager(),
    );

    final executed = await scheduler.checkAndExecutePendingBackup(
      keyMaterial: _keyMaterial,
      backupService: backupService,
    );

    expect(executed, isTrue);
    expect(usedPath, accountPath);
  });

  test('stale delayed completion cannot write the account timestamp', () async {
    final accountA = LocalDataIdentity.authenticated('account-a');
    const enabled = ScheduledBackupSettings(
      enabled: true,
      targets: {BackupTarget.local},
    );
    SharedPreferences.setMockInitialValues({
      ..._savedSchedule(accountA, enabled),
      localDataPreferenceKey(accountA, 'pending_scheduled_backup'):
          DateTime.now().toIso8601String(),
    });
    final backupService = _MockBackupService();
    final result = Completer<BackupResult>();
    Future<BackupResult> invokeBackup() => backupService.createBackup(
      keyMaterial: _keyMaterial,
      options: const BackupOptions(
        includeApiKeys: true,
        includeAttachments: true,
        includeSettings: true,
      ),
      onProgress: null,
      customPath: null,
    );
    when(invokeBackup).thenAnswer((_) => result.future);
    final scheduler = MobileBackupScheduler(
      identity: accountA,
      workManager: _FakeMobileBackupWorkManager(),
    );
    var completionIsCurrent = true;

    final execution = scheduler.checkAndExecutePendingBackup(
      keyMaterial: _keyMaterial,
      backupService: backupService,
      completionIsCurrent: () => completionIsCurrent,
    );
    await untilCalled(invokeBackup);
    completionIsCurrent = false;
    result.complete(BackupResult.success(filePath: '/account-a/backup'));

    expect(await execution, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(
        localDataPreferenceKey(accountA, 'last_backup_timestamp'),
      ),
      isNull,
    );
  });

  test('confirmed backup failure retains the monthly pending intent', () async {
    final account = LocalDataIdentity.authenticated('account-a');
    const pendingTimestamp = '2026-07-24T12:00:00.000Z';
    const settings = ScheduledBackupSettings(
      enabled: true,
      frequency: BackupFrequency.monthly,
      targets: {BackupTarget.local},
    );
    SharedPreferences.setMockInitialValues({
      ..._savedSchedule(account, settings),
      localDataPreferenceKey(account, 'pending_scheduled_backup'):
          pendingTimestamp,
    });
    var now = DateTime.utc(2026, 7, 24, 12);
    var repaired = false;
    var calls = 0;
    final backupService = _MockBackupService();
    when(
      () => backupService.createBackup(
        keyMaterial: _keyMaterial,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
        onProgress: null,
        customPath: null,
      ),
    ).thenAnswer((_) async {
      calls++;
      return repaired
          ? BackupResult.success(filePath: '/backups/repaired')
          : BackupResult.failure(
              'provider rejected the upload',
              BackupErrorType.cloudUploadFailed,
            );
    });
    final scheduler = MobileBackupScheduler(
      identity: account,
      runLedger: BackupRunLedger(
        clock: () => now,
        rootDirectory: () async => root,
      ),
      workManager: _FakeMobileBackupWorkManager(),
    );

    final executed = await scheduler.checkAndExecutePendingBackup(
      keyMaterial: _keyMaterial,
      backupService: backupService,
    );

    expect(executed, isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getString(
        localDataPreferenceKey(account, 'pending_scheduled_backup'),
      ),
      pendingTimestamp,
    );
    repaired = true;
    expect(
      await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      ),
      isFalse,
    );
    expect(calls, 1);
    now = now.add(const Duration(minutes: 5));
    final reopened = MobileBackupScheduler(
      identity: account,
      workManager: _FakeMobileBackupWorkManager(),
      runLedger: BackupRunLedger(
        clock: () => now,
        rootDirectory: () async => root,
      ),
    );
    expect(
      await reopened.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      ),
      isTrue,
    );
    expect(calls, 2);
    expect(
      preferences.getString(
        localDataPreferenceKey(account, 'pending_scheduled_backup'),
      ),
      isNull,
    );
  });

  test(
    'mobile unknown upload does not advance timestamp or clear pending intent',
    () async {
      final account = LocalDataIdentity.authenticated('mobile-account');
      const pendingTimestamp = '2026-07-30T12:00:00.000Z';
      const settings = ScheduledBackupSettings(
        enabled: true,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues({
        ..._savedSchedule(account, settings),
        localDataPreferenceKey(account, 'pending_scheduled_backup'):
            pendingTimestamp,
      });
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => true);
      when(
        () => backupService.createAndUploadBackupToProviders(
          keyMaterial: _keyMaterial,
          providers: [s3],
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          customPath: null,
          onProgress: null,
          keepLocal: false,
        ),
      ).thenAnswer(
        (_) async => BackupResult.failure(
          'upload outcome unknown',
          BackupErrorType.cloudUploadOutcomeUnknown,
          filePath: '/backups/unknown.unboundbackup',
          perProviderFailures: const [
            (
              provider: CloudProviderType.s3,
              errorType: BackupErrorType.cloudUploadOutcomeUnknown,
              message: 'S3: upload outcome unknown',
            ),
          ],
        ),
      );
      final scheduler = MobileBackupScheduler(
        identity: account,
        workManager: _FakeMobileBackupWorkManager(),
      );

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      );

      expect(executed, isFalse);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        isNull,
      );
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'pending_scheduled_backup'),
        ),
        pendingTimestamp,
      );
    },
  );

  test(
    'failed backup records the attempt without moving last success time',
    () async {
      final account = LocalDataIdentity.authenticated('mobile-account');
      const previousSuccess = '2026-07-01T12:00:00.000Z';
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(account, 'last_backup_timestamp'):
            previousSuccess,
      });
      final unknown = BackupResult.failure(
        'mixed remote result',
        BackupErrorType.cloudUploadFailed,
        perProviderFailures: const [
          (
            provider: CloudProviderType.googleDrive,
            errorType: BackupErrorType.cloudUploadOutcomeUnknown,
            message: 'Drive: upload outcome unknown',
          ),
        ],
      );

      expect(await updateLastBackupFailureInfo(account, unknown), isFalse);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        previousSuccess,
      );

      final confirmed = BackupResult.failure(
        'provider rejected upload',
        BackupErrorType.cloudUploadFailed,
      );
      expect(await updateLastBackupFailureInfo(account, confirmed), isTrue);
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        previousSuccess,
      );
      final failureInfo = LastBackupInfo.fromJson(
        jsonDecode(
              preferences.getString(
                localDataPreferenceKey(account, 'last_backup_info'),
              )!,
            )
            as Map<String, dynamic>,
      );
      expect(failureInfo.wasSuccessful, isFalse);
      expect(failureInfo.lastErrorCode, AppErrorCode.backupCloudUploadFailed);
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_info'),
        ),
        isNot(contains('provider rejected upload')),
      );
    },
  );

  test(
    'mobile adopted success clears pending, advances time, and runs retention',
    () async {
      final account = LocalDataIdentity.authenticated('mobile-account');
      const pendingTimestamp = '2026-07-30T12:00:00.000Z';
      const settings = ScheduledBackupSettings(
        enabled: true,
        keepBackupCount: 4,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues({
        ..._savedSchedule(account, settings),
        localDataPreferenceKey(account, 'pending_scheduled_backup'):
            pendingTimestamp,
      });
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      final adoptedAt = DateTime.utc(2026, 7, 20, 12);
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => true);
      when(() => s3.listBackups()).thenAnswer((_) async => const []);
      when(
        () => backupService.createAndUploadBackupToProviders(
          keyMaterial: _keyMaterial,
          providers: [s3],
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          customPath: null,
          onProgress: null,
          keepLocal: false,
        ),
      ).thenAnswer(
        (_) async => BackupResult.success(
          remoteFileIds: const {CloudProviderType.s3: 'adopted-id'},
          backupContentCreatedAt: adoptedAt,
        ),
      );
      final scheduler = MobileBackupScheduler(
        identity: account,
        workManager: _FakeMobileBackupWorkManager(),
      );

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      );

      expect(executed, isTrue);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'pending_scheduled_backup'),
        ),
        isNull,
      );
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        adoptedAt.toIso8601String(),
      );
      verify(() => s3.listBackups()).called(1);
      expect(
        await scheduler.shouldRunBackup(),
        isTrue,
        reason: 'the next-due calculation must start at the adopted attempt',
      );
    },
  );

  test(
    'desktop unknown upload does not advance last-backup timestamp',
    () async {
      final account = LocalDataIdentity.authenticated('desktop-account');
      const settings = ScheduledBackupSettings(
        enabled: true,
        preferredHour: 0,
        preferredMinute: 0,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues(_savedSchedule(account, settings));
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => true);
      when(
        () => backupService.createAndUploadBackupToProviders(
          keyMaterial: _keyMaterial,
          providers: [s3],
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          customPath: null,
          onProgress: null,
          keepLocal: false,
        ),
      ).thenAnswer(
        (_) async => BackupResult.failure(
          'upload outcome unknown',
          BackupErrorType.cloudUploadOutcomeUnknown,
          filePath: '/backups/unknown.unboundbackup',
        ),
      );
      final scheduler = DesktopBackupScheduler(identity: account);
      var confirmedFailureCallbacks = 0;

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
        onConfirmedFailure: (result) async {
          confirmedFailureCallbacks++;
        },
      );

      expect(executed, isFalse);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        isNull,
      );
      expect(confirmedFailureCallbacks, 0);
    },
  );

  test(
    'desktop unavailable destination publishes failure without moving success',
    () async {
      final account = LocalDataIdentity.authenticated('desktop-account');
      const previousSuccess = '2026-09-01T08:00:00.000Z';
      const settings = ScheduledBackupSettings(
        enabled: true,
        preferredHour: 0,
        preferredMinute: 0,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues({
        ..._savedSchedule(account, settings),
        localDataPreferenceKey(account, 'last_backup_timestamp'):
            previousSuccess,
      });
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
      final scheduler = DesktopBackupScheduler(identity: account);

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
        onConfirmedFailure: (result) async {
          await updateLastBackupFailureInfo(account, result);
        },
      );

      expect(executed, isFalse);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        previousSuccess,
      );
      final failureInfo = LastBackupInfo.fromJson(
        jsonDecode(
              preferences.getString(
                localDataPreferenceKey(account, 'last_backup_info'),
              )!,
            )
            as Map<String, dynamic>,
      );
      expect(failureInfo.wasSuccessful, isFalse);
      expect(
        failureInfo.lastErrorCode,
        AppErrorCode.backupCloudAuthenticationFailed,
      );
    },
  );

  test('desktop account switch blocks confirmed failure callback', () async {
    final account = LocalDataIdentity.authenticated('desktop-account');
    const settings = ScheduledBackupSettings(
      enabled: true,
      preferredHour: 0,
      preferredMinute: 0,
      targets: {BackupTarget.s3},
    );
    SharedPreferences.setMockInitialValues(_savedSchedule(account, settings));
    final backupService = _MockBackupService();
    final s3 = _MockS3BackupProvider();
    when(() => backupService.s3).thenReturn(s3);
    when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
    final scheduler = DesktopBackupScheduler(identity: account);
    var failurePublications = 0;

    final executed = await scheduler.checkAndExecutePendingBackup(
      keyMaterial: _keyMaterial,
      backupService: backupService,
      completionIsCurrent: () => false,
      onConfirmedFailure: (result) async {
        failurePublications++;
      },
    );

    expect(executed, isFalse);
    expect(failurePublications, 0);
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getString(
        localDataPreferenceKey(account, 'last_backup_info'),
      ),
      isNull,
    );
  });

  test(
    'desktop adopted success advances timestamp and invokes retention path',
    () async {
      final account = LocalDataIdentity.authenticated('desktop-account');
      const settings = ScheduledBackupSettings(
        enabled: true,
        preferredHour: 0,
        preferredMinute: 0,
        keepBackupCount: 3,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues(_savedSchedule(account, settings));
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      final adoptedAt = DateTime.utc(2026, 7, 28, 12);
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => true);
      when(() => s3.listBackups()).thenAnswer((_) async => const []);
      when(
        () => backupService.createAndUploadBackupToProviders(
          keyMaterial: _keyMaterial,
          providers: [s3],
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          customPath: null,
          onProgress: null,
          keepLocal: false,
        ),
      ).thenAnswer(
        (_) async => BackupResult.success(
          remoteFileIds: const {CloudProviderType.s3: 'adopted-id'},
          backupContentCreatedAt: adoptedAt,
        ),
      );
      final scheduler = DesktopBackupScheduler(identity: account);

      final executed = await scheduler.checkAndExecutePendingBackup(
        keyMaterial: _keyMaterial,
        backupService: backupService,
      );

      expect(executed, isTrue);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(
          localDataPreferenceKey(account, 'last_backup_timestamp'),
        ),
        adoptedAt.toIso8601String(),
      );
      verify(() => s3.listBackups()).called(1);
    },
  );

  test(
    'partition quiescence rejects completion and waits for active work',
    () async {
      final lifecycle = BackupPartitionLifecycle();
      final accountA = LocalDataIdentity.authenticated('account-a');
      final accountB = LocalDataIdentity.authenticated('account-b');
      final leaseA = lifecycle.begin(accountA)!;
      SharedPreferences.setMockInitialValues({});
      var quiesced = false;

      final quiesce = lifecycle.quiesce().then((_) => quiesced = true);
      await Future<void>.delayed(Duration.zero);

      expect(quiesced, isFalse);
      expect(lifecycle.isCurrent(leaseA, accountB), isFalse);
      expect(lifecycle.begin(accountB), isNull);
      final committed = await lifecycle.commitIfCurrent(
        lease: leaseA,
        activeIdentity: accountB,
        commit: (capturedIdentity) => updateLastBackupInfo(
          capturedIdentity,
          LastBackupInfo(lastBackupTime: DateTime.now(), wasSuccessful: true),
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(committed, isFalse);
      expect(
        prefs.getString(localDataPreferenceKey(accountA, 'last_backup_info')),
        isNull,
      );
      expect(
        prefs.getString(localDataPreferenceKey(accountB, 'last_backup_info')),
        isNull,
      );
      lifecycle.complete(leaseA);
      await quiesce;
      expect(quiesced, isTrue);

      lifecycle.resume();
      final leaseB = lifecycle.begin(accountB)!;
      expect(
        await lifecycle.commitIfCurrent(
          lease: leaseB,
          activeIdentity: accountB,
          commit: (capturedIdentity) => updateLastBackupInfo(
            capturedIdentity,
            LastBackupInfo(lastBackupTime: DateTime.now(), wasSuccessful: true),
          ),
        ),
        isTrue,
      );
      expect(
        prefs.getString(localDataPreferenceKey(accountA, 'last_backup_info')),
        isNull,
      );
      expect(
        prefs.getString(localDataPreferenceKey(accountB, 'last_backup_info')),
        isNotNull,
      );
      lifecycle.complete(leaseB);
    },
  );

  test('legacy raw last-backup error text is never read back', () {
    final info = LastBackupInfo.fromJson({
      'last_backup_time': '2026-07-30T12:00:00.000Z',
      'was_successful': false,
      'last_error': 'SocketException: host=backup.example.com',
    });

    expect(info.wasSuccessful, isFalse);
    expect(info.lastErrorCode, isNull);
    expect(jsonEncode(info.toJson()), isNot(contains('SocketException')));
  });
}
