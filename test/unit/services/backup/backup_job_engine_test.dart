// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_job_context.dart';
import 'package:unboundchat/services/backup/backup_job_engine.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_run_ledger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/backup/cloud_providers/cloud_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart' as crypto;

import '../../../helpers/mock_secure_storage_service.dart';

class _Operations extends Mock implements BackupJobOperations {}

class _DriveProvider extends Mock implements CloudProvider {}

const _key = BackupEncryptionKeyMaterial(
  passphraseKdfSalt: 'salt',
  passphraseWrappingKey: 'passphrase',
  deviceWrappingKey: 'device',
  passphraseKdf: BackupPassphraseKdf.argon2id,
  argon2idParameters: crypto.argon2idV1Parameters,
  argon2idProfileVersion: 1,
);

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform oldPaths;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final parent = Directory(
      '${Directory.current.path}/build/backup-core-tests',
    );
    await parent.create(recursive: true);
    root = await parent.createTemp('engine-');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(root.path);
    AppDirectories.clearCache();
  });
  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = oldPaths;
    await root.delete(recursive: true);
  });
  boundaryTests();
  pipelineTests();
  compatibilityTests();
  reportingChoiceTests();
  test('due foreground calls share capture and publish without Home', () async {
    final lifecycle = BackupPartitionLifecycle();
    final engine = BackupJobEngine();
    final operations = _Operations();
    final release = Completer<BackupResult>();
    final entered = Completer<void>();
    var captures = 0;
    var publications = 0;
    final order = <String>[];
    String? marker = 'due';
    final contentTime = DateTime.utc(2026, 8, 1);
    const identity = LocalDataIdentity.guest();
    const settings = ScheduledBackupSettings(
      enabled: true,
      targets: {BackupTarget.local},
    );
    when(
      () => operations.createBackup(
        keyMaterial: _key,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
      ),
    ).thenAnswer((_) {
      captures++;
      entered.complete();
      return release.future;
    });
    when(() => operations.cleanupLocal(settings.keepBackupCount)).thenAnswer((
      _,
    ) async {
      order.add('retention');
    });
    final context = BackupJobContext(
      identity: identity,
      lifetime: BackupCallerLifetime(),
      isReadyPartition: () => true,
      readIdentity: () => identity,
      readLifecycle: () => lifecycle,
      hasEntitlement: () => true,
      readTransports: () async => [ConnectivityResult.none],
      readOperations: () => operations,
      readScheduler: () => BackupJobSchedule(
        readPendingBackup: () async => marker,
        shouldRunBackup: () async => true,
        completePendingBackup: (expected) async {
          if (marker != expected) return false;
          marker = null;
          order.add('clear');
          return true;
        },
      ),
      hooks: BackupJobPresentationHooks(
        disableSchedule: () async => fail('unexpected disable'),
        readSettings: () => settings,
        readEncryption: () => BackupJobEncryption(
          waitForResolution: () async {},
          readState: () => (
            isEncryptionEnabled: true,
            hasEncryptionKey: true,
            isLoading: false,
          ),
          getEncryptionKey: () async => _key,
        ),
        publishSuccess: (identity, info) async {
          publications++;
          expect(info.lastBackupTime, contentTime);
          expect(info.lastTargets, {BackupTarget.local});
          order.add('publish');
        },
        publishFailure: (_, result) async => fail('unexpected failure'),
        invalidateComprehensive: () => order.add('info'),
        invalidateLocal: () => order.add('local'),
        invalidateCloud: (_) => fail('unexpected cloud'),
      ),
    );
    final first = engine.runForeground(
      context,
      mode: BackupForegroundMode.homeMobile,
    );
    await entered.future;
    final second = engine.runForeground(
      context,
      mode: BackupForegroundMode.homeMobile,
    );
    expect(captures, 1);
    release.complete(BackupResult.success(backupContentCreatedAt: contentTime));
    await Future.wait([first, second]);
    expect(publications, 1);
    expect(order, ['clear', 'publish', 'info', 'local', 'retention']);
    expect(marker, isNull);
  });
}

class _Cloud extends Mock implements CloudProvider {}

class _Fixture {
  _Fixture({bool remote = false}) {
    settings = ScheduledBackupSettings(
      enabled: true,
      targets: remote
          ? {BackupTarget.local, BackupTarget.s3}
          : {BackupTarget.local},
    );
    when(() => operations.s3).thenReturn(cloud);
    when(() => cloud.isAuthenticated()).thenAnswer((_) async {
      authCalls++;
      return authWait == null ? authenticated : await authWait!.future;
    });
    when(() => cloud.listBackups()).thenAnswer((_) async => []);
    when(() => operations.cleanupLocal(settings.keepBackupCount)).thenAnswer((
      _,
    ) async {
      cleanups++;
    });
    when(
      () => operations.createBackup(
        keyMaterial: _key,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
      ),
    ).thenAnswer((_) => capture());
    when(
      () => operations.createAndUploadBackupToProviders(
        keyMaterial: _key,
        providers: [cloud],
        keepLocal: true,
      ),
    ).thenAnswer((_) => capture());
  }
  final engine = BackupJobEngine();
  final operations = _Operations();
  final cloud = _Cloud();
  final lifecycle = BackupPartitionLifecycle();
  final lifetime = BackupCallerLifetime();
  final identity = LocalDataIdentity.authenticated('account-a');
  late LocalDataIdentity activeIdentity = identity;
  late ScheduledBackupSettings settings;
  String? marker = 'pending';
  bool entitled = true;
  bool encryptionEnabled = true;
  bool hasKey = true;
  bool authenticated = true;
  List<ConnectivityResult> transports = [ConnectivityResult.wifi];
  BackupEncryptionKeyMaterial? key = _key;
  Completer<bool>? authWait;
  Completer<void>? encryptionWait;
  Completer<BackupResult>? captureWait;
  final entered = Completer<void>();
  int captures = 0;
  int publications = 0;
  int disables = 0;
  int cleanups = 0;
  int authCalls = 0;
  int encryptionReads = 0;
  final failures = <BackupResult>[];
  BackupResult result = BackupResult.success(
    remoteFileIds: const {CloudProviderType.s3: 'uploaded'},
  );

  Future<BackupResult> capture() async {
    captures++;
    entered.complete();
    return captureWait == null ? result : await captureWait!.future;
  }

  BackupJobContext get context => BackupJobContext(
    identity: identity,
    lifetime: lifetime,
    isReadyPartition: () => activeIdentity == identity,
    readIdentity: () => activeIdentity,
    readLifecycle: () => lifecycle,
    hasEntitlement: () => entitled,
    readTransports: () async => transports,
    readOperations: () => operations,
    readScheduler: () => BackupJobSchedule(
      readPendingBackup: () async => marker,
      shouldRunBackup: () async => true,
      completePendingBackup: (expected) async {
        if (marker != expected) return false;
        marker = null;
        return true;
      },
    ),
    hooks: BackupJobPresentationHooks(
      disableSchedule: () async {
        disables++;
      },
      readSettings: () => settings,
      readEncryption: () {
        encryptionReads++;
        return BackupJobEncryption(
          waitForResolution: () async {
            await encryptionWait?.future;
          },
          readState: () => (
            isEncryptionEnabled: encryptionEnabled,
            hasEncryptionKey: hasKey,
            isLoading: false,
          ),
          getEncryptionKey: () async => key,
        );
      },
      publishSuccess: (_, info) async {
        publications++;
      },
      publishFailure: (_, result) async {
        failures.add(result);
        return true;
      },
      invalidateComprehensive: () {},
      invalidateLocal: () {},
      invalidateCloud: (_) {},
    ),
  );
  Future<void> run() =>
      engine.runForeground(context, mode: BackupForegroundMode.homeMobile);
}

void boundaryTests() {
  test(
    'unknown cloud auth stays unknown when a scheduled target is unready',
    () async {
      final operations = _Operations();
      final cloud = _Cloud();
      when(() => operations.googleDrive).thenReturn(cloud);
      when(() => cloud.isAuthenticated()).thenThrow(
        const BackupException(
          'sign-in timed out',
          BackupErrorType.cloudAuthOutcomeUnknown,
        ),
      );
      final failures = <BackupResult>[];

      final result = await prepareHomeShellPendingBackup(
        settings: const ScheduledBackupSettings(
          targets: {BackupTarget.local, BackupTarget.googleDrive},
        ),
        backupService: operations,
        readPendingBackup: () async => 'pending',
        readTransports: () async => [ConnectivityResult.wifi],
        isCurrent: () => true,
        publishConfirmedFailure: (failure) async {
          failures.add(failure);
          return true;
        },
      );

      expect(result, isNull);
      expect(
        failures.single.errorType,
        BackupErrorType.cloudAuthOutcomeUnknown,
      );
    },
  );

  test('scheduled success keeps structured event fields and order', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final f = _Fixture(remote: true);
    await f.run();
    final events = lines
        .where((line) => line.contains('event=backup.'))
        .map((line) => line.substring(line.indexOf('event=')).trim())
        .toList();
    expect(events, [
      'event=backup.pending_check.observed operation=check '
          'entityKind=pending_backup state=started',
      'event=backup.pending_encryption.observed enabled=true '
          'hasKey=true loading=false',
      'event=backup.pending_check.observed operation=target_resolution '
          'entityKind=backup_target local=true googleDrive=false '
          's3=true networkShare=false',
      'event=backup.scheduled_run.started operation=pending_execution '
          'entityKind=backup mode=remote providerCount=1',
      'event=backup.scheduled_run.ok operation=pending_execution '
          'entityKind=backup hasLocalFile=false confirmedTargets=1',
      'event=backup.retention.ok operation=ownership_filter '
          'mode=installation_account_v2 count=0 ownedCount=0 protectedCount=0',
    ]);
  });
  test('denied entitlement disables the existing schedule', () async {
    final f = _Fixture()..entitled = false;
    await f.run();
    expect(f.disables, 1);
    expect(f.captures, 0);
    expect(f.marker, 'pending');
  });
  test('missing marker skips encryption, authentication and status', () async {
    final f = _Fixture(remote: true)..marker = null;
    await f.run();
    expect(f.encryptionReads, 0);
    expect(f.authCalls, 0);
    expect(f.publications, 0);
    expect(f.failures, isEmpty);
  });
  for (final missing in ['disabled', 'no-key', 'missing-material']) {
    test('encryption $missing preserves pending state', () async {
      final f = _Fixture();
      if (missing == 'disabled') f.encryptionEnabled = false;
      if (missing == 'no-key') f.hasKey = false;
      if (missing == 'missing-material') f.key = null;
      await f.run();
      expect(f.captures, 0);
      expect(f.marker, 'pending');
      expect(f.failures, isEmpty);
      final outcomes = await BackupRunLedger().outcomes(f.identity);
      expect(outcomes, hasLength(1));
      expect(outcomes.single.state, BackupRunState.deferred);
      expect(
        outcomes.single.reason,
        missing == 'disabled'
            ? BackupRunReason.encryptionDisabled
            : BackupRunReason.keyLocked,
      );
    });
  }
  test('unresolved encryption waits before capture', () async {
    final wait = Completer<void>();
    final f = _Fixture()..encryptionWait = wait;
    final run = f.run();
    await Future<void>.delayed(Duration.zero);
    expect(f.captures, 0);
    wait.complete();
    await run;
    expect(f.captures, 1);
  });
  test(
    'unavailable selected cloud blocks local capture with exact error',
    () async {
      final f = _Fixture(remote: true)..authenticated = false;
      await f.run();
      expect(f.captures, 0);
      expect(f.marker, 'pending');
      expect(f.failures.single.errorType, BackupErrorType.cloudAuthFailed);
      expect(
        f.failures.single.error,
        'A selected backup destination is unavailable',
      );
    },
  );
  test(
    'scheduled retention protects other accounts and legacy backups',
    () async {
      final f = _Fixture(remote: true);
      final other = LocalDataIdentity.authenticated('account-b');
      final backups = <CloudBackupInfo>[];
      for (final identity in [
        f.identity,
        other,
        const LocalDataIdentity.guest(),
      ]) {
        for (var i = 0; i < 12; i++) {
          backups.add(
            CloudBackupInfo(
              id: '${identity.safeLabel}-$i',
              fileName: await BackupFileService(
                identity: identity,
              ).generateBackupFileName(),
              createdAt: DateTime.utc(
                2026,
                11,
                6,
              ).subtract(Duration(minutes: i)),
              fileSize: 1,
            ),
          );
        }
      }
      final prefs = await SharedPreferences.getInstance();
      final legacyMarker = prefs.getString('backup_installation_marker_v1');
      for (final marker in ['', '${legacyMarker}_', '${'b' * 32}_']) {
        backups.add(
          CloudBackupInfo(
            id: 'protected-$marker',
            fileName:
                'unboundchat_backup_${marker}20260724_120000.unboundbackup',
            createdAt: DateTime.utc(2026, 7, 24),
            fileSize: 1,
          ),
        );
      }
      when(() => f.cloud.listBackups()).thenAnswer((_) async => backups);
      final deleted = <String>[];
      when(() => f.cloud.deleteBackup(any())).thenAnswer((call) async {
        deleted.add(call.positionalArguments.single as String);
      });
      await f.run();
      expect(deleted, [
        for (var i = f.settings.keepBackupCount; i < 12; i++)
          '${f.identity.safeLabel}-$i',
      ]);
    },
  );
  test('remote due execution resolves a target and creates once', () async {
    final f = _Fixture(remote: true);
    await f.run();
    expect(f.authCalls, 1);
    expect(f.captures, 1);
    expect(f.publications, 1);
    expect(f.cleanups, 1);
    verify(() => f.cloud.listBackups()).called(1);
  });
  test('offline remote run is deferred without creating an archive', () async {
    final f = _Fixture(remote: true)..transports = [ConnectivityResult.none];
    await f.run();
    expect(f.captures, 0);
    expect(f.marker, 'pending');
    final outcomes = await BackupRunLedger().outcomes(f.identity);
    expect(outcomes, hasLength(2));
    for (final outcome in outcomes) {
      expect(outcome.state, BackupRunState.deferred);
      expect(outcome.reason, BackupRunReason.networkUnavailable);
    }
  });
  test('stale authentication cannot publish a failure', () async {
    final auth = Completer<bool>();
    final f = _Fixture(remote: true)..authWait = auth;
    final run = f.run();
    await Future<void>.delayed(Duration.zero);
    expect(f.authCalls, 1);
    f.activeIdentity = LocalDataIdentity.authenticated('account-b');
    auth.complete(false);
    await run;
    expect(f.failures, isEmpty);
    expect(f.captures, 0);
  });
  for (final transition in ['A-B', 'A-B-A', 'disposed']) {
    test('$transition completion cannot publish or consume intent', () async {
      final wait = Completer<BackupResult>();
      final f = _Fixture(remote: true)..captureWait = wait;
      final run = f.run();
      await f.entered.future;
      Future<void>? quiesced;
      if (transition == 'disposed') {
        f.lifetime.invalidate();
      } else {
        f.activeIdentity = LocalDataIdentity.authenticated('account-b');
        quiesced = f.lifecycle.quiesce();
        if (transition == 'A-B-A') {
          f.activeIdentity = f.identity;
          f.lifecycle.resume();
        }
      }
      wait.complete(f.result);
      await run;
      await quiesced;
      expect(f.publications, 0);
      expect(f.failures, isEmpty);
      expect(f.marker, 'pending');
      expect(f.cleanups, 0);
    });
  }
  for (final unknown in [false, true]) {
    test(
      'failure unknown=$unknown keeps pending and skips retention',
      () async {
        final f = _Fixture(remote: true);
        f.result = BackupResult.failure(
          'upload rejected',
          unknown
              ? BackupErrorType.cloudUploadOutcomeUnknown
              : BackupErrorType.cloudUploadFailed,
        );
        await f.run();
        expect(f.marker, 'pending');
        expect(f.publications, 0);
        expect(f.cleanups, 0);
        expect(f.failures.length, unknown ? 0 : 1);
        final outcomes = await BackupRunLedger().outcomes(f.identity);
        expect(outcomes, hasLength(2));
        for (final outcome in outcomes) {
          expect(
            outcome.state,
            unknown ? BackupRunState.unknown : BackupRunState.failed,
          );
          expect(
            outcome.reason,
            unknown
                ? BackupRunReason.uploadOutcomeUnknown
                : BackupRunReason.backupFailed,
          );
        }
      },
    );
  }
  test('replacement marker survives completion with no status write', () async {
    final wait = Completer<BackupResult>();
    final f = _Fixture()..captureWait = wait;
    final run = f.run();
    await f.entered.future;
    f.marker = 'replacement';
    wait.complete(f.result);
    await run;
    expect(f.marker, 'replacement');
    expect(f.publications, 0);
    expect(f.cleanups, 0);
  });
}

class _Database extends Mock implements AppDatabase {}

class _FileService extends Mock implements BackupFileService {}

class _Encryption extends Mock implements BackupEncryptionService {}

class _Store extends Mock implements BackupPreferenceStore {}

void pipelineTests() {
  test(
    'extracted multi-target pipeline keeps order and 0.65/0.35 mapping',
    () async {
      const identity = LocalDataIdentity.guest();
      final first = _Cloud();
      final second = _Cloud();
      when(() => first.type).thenReturn(CloudProviderType.googleDrive);
      when(() => first.displayName).thenReturn('Drive');
      when(() => second.type).thenReturn(CloudProviderType.s3);
      when(() => second.displayName).thenReturn('S3');
      final progress = <BackupProgress>[];
      final order = <String>[];
      var releases = 0;
      const options = BackupOptions(includeAttachments: false);
      final engine = BackupJobEngine(
        capture: BackupCaptureContext(
          identity: identity,
          beginOperation: () => BackupJobOperation(
            identity: identity,
            database: _Database(),
            requireCurrent: () {},
            releaseLease: () {
              releases++;
            },
            createTempDirectory: (_) async => throw StateError('unexpected'),
          ),
          encryptionService: _Encryption(),
          fileService: _FileService(),
          secureStorage: MockSecureStorageService(),
          preferenceStore: () async => _Store(),
          preferenceKeys: const {},
          preferenceStorageKey: (_, key) => key,
          readAnalyticsCallback: () => () {},
          readMediaVault: () => null,
          deleteTemporaryDirectory: (_) async => throw StateError('unexpected'),
          readUnknownUploadReconciliation: (_) async => null,
          reconcileUnknownUpload:
              ({
                required provider,
                required fileName,
                required expectedSizeBytes,
              }) async => throw StateError('unexpected'),
          createBackup:
              ({
                securityKey,
                keyMaterial,
                options = BackupOptions.all,
                onProgress,
                customPath,
                cancellationToken,
              }) async {
                order.add('capture');
                expect(options.includeAttachments, isFalse);
                expect(customPath, '/selected/account-path');
                for (final value in [0.0, 0.5, 1.0]) {
                  onProgress!(
                    BackupProgress(
                      stage: BackupStage.creatingArchive,
                      progress: value,
                      processedItems: 2,
                      totalItems: 4,
                    ),
                  );
                }
                return BackupResult.success(
                  filePath: '/selected/account-path/archive',
                );
              },
          uploadBackup:
              ({
                required filePath,
                required provider,
                onProgress,
                deleteLocalAfterUpload = true,
                cancellationToken,
              }) async {
                order.add(provider.displayName);
                expect(filePath, '/selected/account-path/archive');
                expect(deleteLocalAfterUpload, isFalse);
                for (final value in [0.0, 0.5, 1.0]) {
                  onProgress!(
                    BackupProgress(
                      stage: BackupStage.uploading,
                      progress: value,
                    ),
                  );
                }
                return BackupResult.success(
                  cloudFileId: provider.type == CloudProviderType.googleDrive
                      ? 'drive-id'
                      : 's3-id',
                );
              },
        ),
      );
      final result = await engine.createAndUploadBackupToProviders(
        providers: [first, second],
        options: options,
        customPath: '/selected/account-path',
        keepLocal: true,
        onProgress: progress.add,
      );
      expect(order, ['capture', 'Drive', 'S3']);
      expect(releases, 1);
      expect(result.success, isTrue);
      expect(result.filePath, '/selected/account-path/archive');
      expect(result.remoteFileIds, {
        CloudProviderType.googleDrive: 'drive-id',
        CloudProviderType.s3: 's3-id',
      });
      final expected = [
        0.0,
        0.325,
        0.65,
        0.65,
        0.7375,
        0.825,
        0.825,
        0.9125,
        1.0,
      ];
      expect(progress, hasLength(expected.length));
      for (var i = 0; i < expected.length; i++) {
        expect(progress[i].progress, closeTo(expected[i], 0.000001));
        expect(
          progress[i].stage,
          i < 3 ? BackupStage.creatingArchive : BackupStage.uploading,
        );
      }
      expect(progress.first.processedItems, 2);
      expect(progress.first.totalItems, 4);
      expect(progress[3].currentItem, 'Drive');
      expect(progress[6].currentItem, 'S3');
    },
  );
}

void compatibilityTests() {
  for (final mode in ['default', 'legacy', 'explicit']) {
    final explicit = mode == 'explicit';
    test('scheduled disconnected Drive selection mode=$mode', () async {
      const identity = LocalDataIdentity.guest();
      final operations = _Operations();
      final drive = _DriveProvider();
      when(() => operations.googleDrive).thenReturn(drive);
      when(drive.isAuthenticated).thenAnswer((_) async => false);
      var captures = 0;
      when(
        () => operations.createBackup(
          keyMaterial: _key,
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
          customPath: null,
          onProgress: null,
        ),
      ).thenAnswer((_) async {
        captures++;
        return BackupResult.success(filePath: '/synthetic/backup');
      });
      when(() => operations.cleanupLocal(5)).thenAnswer((_) async {});
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final success = await BackupJobEngine().executeDesktopCompatibility(
        identity: identity,
        keyMaterial: _key,
        backupService: operations,
        shouldRunBackup: () async => true,
        getSettings: () async => explicit
            ? const ScheduledBackupSettings(
                targets: {BackupTarget.local, BackupTarget.googleDrive},
              )
            : mode == 'legacy'
            ? ScheduledBackupSettings.fromJson({
                'targets': ['local', 'googleDrive'],
              })
            : const ScheduledBackupSettings(),
        completePendingBackup: (_) async => true,
        updateLastBackupTime: (_) async {
          expect(explicit, isFalse);
        },
        onConfirmedFailure: (result) async {
          expect(result.errorType, BackupErrorType.cloudAuthFailed);
        },
      );
      expect(success, !explicit);
      expect(captures, explicit ? 0 : 1);
      final outcomes = await BackupRunLedger().outcomes(identity);
      expect(
        outcomes.map((outcome) => outcome.target).toSet(),
        explicit
            ? {BackupTarget.local, BackupTarget.googleDrive}
            : {BackupTarget.local},
      );
      expect(
        lines.any(
          (line) => line.contains(
            explicit
                ? 'backup.scheduled_result.degraded'
                : 'backup.scheduled_run.ok',
          ),
        ),
        isTrue,
      );
    });
  }

  test(
    'due status is checked again after a manual backup releases the lock',
    () async {
      const identity = LocalDataIdentity.guest();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pending_scheduled_backup', 'manual-race');
      var dueChecks = 0;
      var archiveCalls = 0;
      final operations = _Operations();
      when(
        () => operations.createBackup(
          keyMaterial: _key,
          options: const BackupOptions(
            includeApiKeys: true,
            includeAttachments: true,
            includeSettings: true,
          ),
        ),
      ).thenAnswer((_) async {
        archiveCalls++;
        return BackupResult.success();
      });
      final result = await BackupJobEngine().executeMobileCompatibility(
        identity: identity,
        keyMaterial: _key,
        backupService: operations,
        shouldRunBackup: () async => ++dueChecks == 1,
        getSettings: () async => const ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local},
        ),
        completePendingBackup: (expected) async {
          expect(expected, 'manual-race');
          return prefs.remove('pending_scheduled_backup');
        },
        updateLastBackupTime: (_) async => fail('unexpected timestamp'),
      );
      expect(result, isFalse);
      expect(dueChecks, 2);
      expect(archiveCalls, 0);
      expect(prefs.getString('pending_scheduled_backup'), isNull);
      final outcome = (await BackupRunLedger().outcomes(identity)).single;
      expect(outcome.state, BackupRunState.deferred);
      expect(outcome.reason, BackupRunReason.alreadySatisfied);
    },
  );

  for (final mobile in [true, false]) {
    test(
      'compatibility mobile=$mobile keeps timestamp and cleanup order',
      () async {
        final identity = LocalDataIdentity.authenticated('account-a');
        final preferences = await SharedPreferences.getInstance();
        String key(String value) => localDataPreferenceKey(identity, value);
        await preferences.setString(key('pending_scheduled_backup'), 'pending');
        await preferences.setString('custom_backup_path', '/wrong-account');
        await preferences.setString(key('custom_backup_path'), '/account-a');
        final operations = _Operations();
        final order = <String>[];
        final contentTime = DateTime.utc(2026, 8, 2);
        const settings = ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local},
          keepBackupCount: 3,
        );
        when(
          () => operations.createBackup(
            keyMaterial: _key,
            options: const BackupOptions(
              includeApiKeys: true,
              includeAttachments: true,
              includeSettings: true,
            ),
            customPath: '/account-a',
            onProgress: null,
          ),
        ).thenAnswer((_) async {
          order.add('create');
          return BackupResult.success(
            filePath: '/account-a/backup',
            backupContentCreatedAt: contentTime,
          );
        });
        when(() => operations.cleanupLocal(3)).thenAnswer((_) async {
          order.add('cleanup');
          throw StateError('synthetic cleanup failure');
        });
        final engine = BackupJobEngine();
        final execute = mobile
            ? engine.executeMobileCompatibility
            : engine.executeDesktopCompatibility;
        final success = await execute(
          identity: identity,
          keyMaterial: _key,
          backupService: operations,
          shouldRunBackup: () async => true,
          getSettings: () async => settings,
          completePendingBackup: (expected) async {
            expect(expected, 'pending');
            order.add('clear');
            await preferences.remove(key('pending_scheduled_backup'));
            return true;
          },
          updateLastBackupTime: (time) async {
            expect(time, contentTime);
            order.add('timestamp');
            await preferences.setString(
              key('last_backup_timestamp'),
              time.toIso8601String(),
            );
          },
          onConfirmedFailure: (_) async => fail('unexpected failure status'),
        );
        expect(
          success,
          isTrue,
          reason: 'cleanup cannot undo confirmed success',
        );
        expect(
          order,
          mobile
              ? ['create', 'clear', 'timestamp', 'cleanup']
              : ['create', 'timestamp', 'cleanup'],
        );
        expect(
          preferences.getString(key('last_backup_timestamp')),
          '2026-08-02T00:00:00.000Z',
        );
        expect(preferences.getString(key('last_backup_info')), isNull);
        expect(
          preferences.getString(key('pending_scheduled_backup')),
          mobile ? null : 'pending',
        );
      },
    );
  }
  test(
    'mobile compatibility not-due still removes a replacement marker',
    () async {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('pending_scheduled_backup', 'old');
      final success = await BackupJobEngine().executeMobileCompatibility(
        identity: const LocalDataIdentity.guest(),
        keyMaterial: _key,
        backupService: _Operations(),
        shouldRunBackup: () async {
          await preferences.setString(
            'pending_scheduled_backup',
            'replacement',
          );
          return false;
        },
        getSettings: () async => throw StateError('unexpected'),
        completePendingBackup: (_) async => throw StateError('unexpected'),
        updateLastBackupTime: (_) async => throw StateError('unexpected'),
      );
      expect(success, isFalse);
      expect(preferences.getString('pending_scheduled_backup'), isNull);
    },
  );
}

/// A malformed answer never becomes a yes and never erases a refusal.
void reportingChoiceTests() {
  for (final (name, combined, crashOnly, exported) in [
    ('malformed combined, crash-only no', 'yes', false, false),
    ('no, malformed crash-only', false, 'yes', false),
    ('yes, malformed crash-only', true, 'no', null),
    ('malformed combined, no crash-only', 'yes', null, null),
  ]) {
    test('reporting export with $name', () {
      expect(
        BackupReportingChoice.exported(combined, null, crashOnly),
        exported,
      );
    });
  }

  test('reporting export with a malformed unacknowledged-yes guard', () {
    expect(BackupReportingChoice.exported(true, 'yes', null), isNull);
    expect(BackupReportingChoice.exported('yes', false, null), isFalse);
  });

  for (final (name, incoming, local, crashOnly, merged) in [
    ('yes over a malformed answer', true, 'no', null, 'no'),
    ('yes over a malformed crash-only', true, true, 'no', true),
    ('yes into empty with a malformed crash-only', true, null, 'no', null),
    ('no over a malformed answer', false, 'yes', null, false),
    ('malformed over a no', 'yes', false, null, false),
    ('malformed into empty', 'yes', null, null, null),
  ]) {
    test('reporting restore with $name', () {
      expect(
        BackupReportingChoice.merged(
          incoming: incoming,
          local: local,
          localAnswers: [local, crashOnly],
        ),
        merged,
      );
    });
  }
}
