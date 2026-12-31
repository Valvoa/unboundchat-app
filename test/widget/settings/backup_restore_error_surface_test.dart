// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/account_deletion.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/backup_progress_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/danger_zone_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/security_key_dialog.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';
import 'package:unboundchat/shared/widgets/google_sign_in_button.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
// ignore: avoid_relative_lib_imports
import '../../../packages/platform_foss/lib/unbound_platform.dart' as foss;
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;

import 'package:unboundchat/shared/widgets/backup_restore_completion_host.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';

const _marker = 'RAW_BACKUP_FAILURE_MARKER';
final _localBackup = LocalBackupInfo(
  filePath: '/private/path/backup.ucbackup',
  fileName: 'backup.ucbackup',
  createdAt: _backupTime,
  fileSize: 128,
);
final _backupTime = DateTime(2026, 7, 28, 12);
const _s3Config = S3BackupConfig(
  endpoint: 'https://s3.example.test',
  region: 'test',
  bucket: 'private-bucket',
);
const _networkConfig = NetworkShareBackupConfig(
  host: 'private-host',
  share: 'private-share',
);
const _stats = BackupStatistics(
  foldersCount: 0,
  systemPromptsCount: 0,
  conversationsCount: 0,
  messagesCount: 0,
  attachmentsCount: 0,
  attachmentsSizeBytes: 0,
);
const _keyMaterial = BackupEncryptionKeyMaterial(
  passphraseKdfSalt: 'salt',
  passphraseWrappingKey: 'passphrase-key',
  deviceWrappingKey: 'device-key',
  passphraseKdf: BackupPassphraseKdf.argon2id,
  argon2idParameters: crypto_isolate.argon2idV1Parameters,
  argon2idProfileVersion: 1,
);

final _l10n = AppLocalizationsEn();

class _MarkedException implements Exception {
  const _MarkedException();

  @override
  String toString() => _marker;
}

class _MockBackupController extends Mock implements SettingsBackupController {}

class _MockSyncController extends Mock implements SettingsSyncController {}

class _ForbiddenGoogleDriveNotifier extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => throw StateError('Hidden Drive must not load');
}

class _IdleGoogleDriveNotifier extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => const GoogleDriveState();
}

class _ConnectedGoogleDriveNotifier extends GoogleDriveStateNotifier {
  void disconnectInFixture() => state = const GoogleDriveState();
  @override
  GoogleDriveState build() =>
      const GoogleDriveState(isConnected: true, isLive: true);
}

class _ResolvedEncryptionNotifier extends BackupEncryptionStateNotifier {
  @override
  BackupEncryptionState build() => const BackupEncryptionState(
    isEncryptionEnabled: true,
    hasEncryptionKey: true,
    isResolved: true,
  );

  @override
  Future<void> waitForResolution() async {}

  @override
  Future<BackupEncryptionKeyMaterial?> getEncryptionKey() async => _keyMaterial;
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  TestWidgetsFlutterBinding.ensureInitialized();

  test('oversized backup explains the limit rather than corruption', () {
    expect(
      lastBackupFailureReason(_l10n, 'backup_size_limit_exceeded'),
      'The selected data exceeds the supported backup size limit. No backup was created.',
    );
  });

  test('unknown backup error shows the localized unknown message', () {
    expect(
      lastBackupFailureReason(_l10n, BackupErrorType.unknown.errorCode),
      _l10n.unknownError,
    );
  });

  test('newer backup versions ask for an update', () {
    expect(
      lastBackupFailureReason(
        _l10n,
        BackupErrorType.incompatibleVersion.errorCode,
      ),
      _l10n.requiredUpdate,
    );
  });

  test('unknown auth and quota use their own localized reasons', () {
    expect(
      lastBackupFailureReason(
        _l10n,
        BackupErrorType.cloudAuthOutcomeUnknown.errorCode,
      ),
      _l10n.backupFailureReasonCloudAuthUnknown,
    );
    expect(
      lastBackupFailureReason(
        _l10n,
        BackupErrorType.storageQuotaOutcomeUnknown.errorCode,
      ),
      _l10n.backupFailureReasonQuotaUnknown,
    );
  });

  late List<String> emittedLines;

  setUpAll(() {
    registerFallbackValue(const ScheduledBackupSettings());
    registerFallbackValue(_s3Config);
    registerFallbackValue(_networkConfig);
    registerFallbackValue(
      const S3BackupCredentials(accessKeyId: '', secretAccessKey: ''),
    );
    registerFallbackValue(const NetworkShareCredentials());
    registerFallbackValue(CloudProviderType.s3);
    registerFallbackValue(BackupCancellationToken());
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlatformUI.debugIsDesktopOverride = false;
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets('progress dialog localizes and logs a thrown operation error', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => BackupProgressDialog<void>(
                  title: 'Creating backup',
                  failureEvent: LogEvents.backupCreateFailed,
                  operation: (_) => Future<void>.error(
                    const _MarkedException(),
                    StackTrace.current,
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.unknownError);
    _expectEvent(LogEvents.backupCreateFailed, emittedLines);
  });

  testWidgets('database restore failure gives safe retry guidance', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => BackupProgressDialog<void>(
                  title: 'Restoring backup',
                  failureEvent: LogEvents.backupRestoreFailed,
                  operation: (_) => Future<void>.error(
                    const BackupException(
                      _marker,
                      BackupErrorType.databaseError,
                    ),
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    _expectSafeText(_l10n.restoreFailed(_l10n.agentFailureRecoveryRetryLater));
    expect(find.text(_l10n.unknownError), findsNothing);
    _expectEvent(LogEvents.backupRestoreFailed, emittedLines);
  });

  testWidgets('unified restore list failures are localized and logged', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settingsBackupControllerProvider.overrideWithValue(controller),
          googleDriveStateProvider.overrideWith(
            _ConnectedGoogleDriveNotifier.new,
          ),
          localBackupsProvider.overrideWith(
            (_) => Future.error(const _MarkedException(), StackTrace.current),
          ),
          cloudBackupsProvider.overrideWith(
            (_, _) =>
                Future.error(const _MarkedException(), StackTrace.current),
          ),
          s3BackupSnapshotProvider.overrideWith(
            (_) async => const SettingsRemoteBackupSnapshot<S3BackupConfig>(
              isConnected: true,
              config: _s3Config,
            ),
          ),
          networkShareBackupSnapshotProvider.overrideWith(
            (_) async =>
                const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
                  isConnected: true,
                  config: _networkConfig,
                ),
          ),
        ],
        child: const RestoreScreen(source: RestoreSource.all),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(_l10n.couldNotLoadThisSection), findsNWidgets(4));
    expect(find.textContaining(_marker), findsNothing);
    for (final event in [
      LogEvents.backupLocalListLoadFailed,
      LogEvents.backupGoogleDriveListLoadFailed,
      LogEvents.backupS3ListLoadFailed,
      LogEvents.backupNetworkShareListLoadFailed,
    ]) {
      _expectEvent(event, emittedLines);
    }
  });

  testWidgets('full Google Drive restore failure is localized and logged', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          cloudBackupsProvider(CloudProviderType.googleDrive).overrideWith(
            (_) => Future.error(const _MarkedException(), StackTrace.current),
          ),
        ],
        child: const RestoreScreen(source: RestoreSource.googleDrive),
      ),
    );
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.couldNotLoadThisSection);
    _expectEvent(LogEvents.backupGoogleDriveListLoadFailed, emittedLines);
  });

  testWidgets('backup file selection failure does not reveal the exception', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(controller.pickBackupFile).thenThrow(const _MarkedException());

    await tester.pumpWidget(
      createTestApp(
        overrides: _restoreOverrides(controller),
        child: const RestoreScreen(source: RestoreSource.all),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.restoreFromFile));
    await tester.pump();

    _expectSafeText(_l10n.error(_l10n.unknownError));
    _expectEvent(LogEvents.backupPickFileFailed, emittedLines);
  });

  for (final (name, type, cause, code, message) in [
    (
      'oversized backup selection shows the localized size limit and logs its code',
      BackupErrorType.sizeLimitExceeded,
      null,
      AppErrorCode.backupSizeLimitExceeded,
      _l10n.restoreFailed(_l10n.backupFailureReasonSizeLimit),
    ),
    (
      'corrupted backup selection keeps generic feedback and logs its code',
      BackupErrorType.corruptedBackup,
      null,
      AppErrorCode.backupCorrupted,
      _l10n.error(_l10n.unknownError),
    ),
    (
      'staging link refusal keeps generic feedback and logs the file access code',
      BackupErrorType.fileAccessDenied,
      null,
      AppErrorCode.backupFileAccessDenied,
      _l10n.error(_l10n.unknownError),
    ),
    (
      'wrapped picker failure keeps generic feedback and logs the file access code',
      BackupErrorType.fileAccessDenied,
      const _MarkedException(),
      AppErrorCode.backupFileAccessDenied,
      _l10n.error(_l10n.unknownError),
    ),
  ]) {
    testWidgets(name, (tester) async {
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      final selection = Completer<SettingsImportedBackupFile?>();
      when(controller.pickBackupFile).thenAnswer((_) => selection.future);

      await tester.pumpWidget(
        createTestApp(
          overrides: _restoreOverrides(controller),
          child: const RestoreScreen(source: RestoreSource.all),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(_l10n.restoreFromFile));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      selection.completeError(BackupException(_marker, type, cause));
      await tester.pumpAndSettle();

      _expectSafeText(message);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(RestoreScreen), findsOneWidget);
      const event = LogEvents.backupPickFileFailed;
      final failureLines = emittedLines
          .where((line) => line.contains('event=${event.id}'))
          .toList();
      expect(failureLines, hasLength(1));
      _expectCodeOnlyFailure(failureLines, code);
      expect(
        failureLines.single,
        contains('backupErrorType=${LogValue.name(type).encoded}'),
      );
      expect(emittedLines, everyElement(isNot(contains(_marker))));
    });
  }

  testWidgets('backup deletion failure does not reveal the exception', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.deleteLocalBackup(_localBackup.filePath),
    ).thenThrow(const _MarkedException());

    await tester.pumpWidget(
      createTestApp(
        overrides: _restoreOverrides(controller, localBackups: [_localBackup]),
        child: const RestoreScreen(source: RestoreSource.all),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, _l10n.delete));
    await tester.pump();

    _expectSafeText(_l10n.failedToDeleteBackup);
    _expectEvent(LogEvents.backupDeleteFailed, emittedLines);
  });

  for (final type in [
    BackupErrorType.unknown,
    BackupErrorType.incompatibleVersion,
  ]) {
    testWidgets('restore completion maps $type without its raw error string', (
      tester,
    ) async {
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      when(
        () => controller.isBackupFileEncrypted(_localBackup.filePath),
      ).thenAnswer((_) async => false);
      when(
        () => controller.restoreFromFile(
          filePath: _localBackup.filePath,
          securityKey: null,
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((_) async => RestoreResult.failure(_marker, type));

      await tester.pumpWidget(
        createTestApp(
          overrides: _restoreOverrides(
            controller,
            localBackups: [_localBackup],
          ),
          // Restore results are shown by the root completion host (HomeShellGate).
          child: const BackupRestoreCompletionHost(
            child: RestoreScreen(source: RestoreSource.all),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(_localBackup.fileName));
      await tester.pump();
      final restoreButton = find.byIcon(AppIcons.restore);
      expect(restoreButton, findsOneWidget);
      await tester.ensureVisible(restoreButton);
      await tester.tap(restoreButton);
      await tester.pumpAndSettle();
      verify(
        () => controller.restoreFromFile(
          filePath: _localBackup.filePath,
          securityKey: null,
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).called(1);

      _expectSafeText(
        _l10n.restoreFailed(
          type == BackupErrorType.incompatibleVersion
              ? _l10n.requiredUpdate
              : _l10n.unknownError,
        ),
      );
      _expectEvent(LogEvents.backupRestoreFailed, emittedLines);
    });
  }

  testWidgets('FOSS backup hides Google controls and never loads its state', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ..._backupSettingsOverrides(
            _MockBackupController(),
            forbidGoogleDrive: true,
          ),
          googleSignInPortProvider.overrideWithValue(
            foss.platformGoogleAuth.native,
          ),
        ],
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(GoogleSignInButton), findsNothing);
    expect(find.text(_l10n.googleConnectorAuthUnavailable), findsOneWidget);
    final googleToggles = tester
        .widgetList<SettingsToggleRow>(find.byType(SettingsToggleRow))
        .where((row) => row.title == _l10n.googleDrive);
    expect(googleToggles, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('FOSS Google restore route is off before loading backups', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          googleSignInPortProvider.overrideWithValue(
            foss.platformGoogleAuth.native,
          ),
          cloudBackupsProvider.overrideWith(
            (ref, provider) => throw StateError('Hidden Drive must not load'),
          ),
        ],
        child: const RestoreScreen(source: RestoreSource.googleDrive),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(_l10n.googleConnectorAuthUnavailable), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('backup status load failure is localized and logged', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller, backupInfoError: true),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.couldNotLoadThisSection);
    _expectEvent(LogEvents.backupStatusLoadFailed, emittedLines);
  });

  testWidgets('retained last-backup error code is localized and logged', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(
          controller,
          backupInfo: LastBackupInfo(
            lastBackupTime: _backupTime,
            wasSuccessful: false,
            lastErrorCode: AppErrorCode.backupInsufficientStorage,
          ),
        ),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.backupFailed(_l10n.backupFailureReasonStorage));
    _expectEvent(LogEvents.backupLastBackupFailed, emittedLines);
    expect(
      emittedLines.where(
        (line) => line.contains('errorCode=backup_insufficient_storage'),
      ),
      hasLength(1),
    );
  });

  testWidgets('legacy raw last-backup error renders the generic failure', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(
          controller,
          // Shape persisted by builds that stored raw exception text.
          backupInfo: LastBackupInfo.fromJson({
            'last_backup_time': _backupTime.toIso8601String(),
            'was_successful': false,
            'last_error': _marker,
          }),
        ),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.backupFailed(_l10n.unknownError));
    _expectEvent(LogEvents.backupLastBackupFailed, emittedLines);
    expect(emittedLines.where((line) => line.contains(_marker)), isEmpty);
  });

  for (final (action, saved) in [
    for (final settings in <Map<String, Object>>[
      {desktopSettingsLostKey: true},
      {'backup_encryption_enabled': true},
    ])
      for (final action in [_l10n.setupEncryptionPassword, _l10n.backupNow])
        (action, settings),
  ]) {
    testWidgets('missing backup key with ${saved.keys.single} opens setup '
        'from $action', (tester) async {
      await _setLargeViewport(tester);
      SharedPreferences.setMockInitialValues(saved);
      final controller = _MockBackupController();
      final storage = _stableStorage();
      when(
        storage.getBackupEncryptionKeyMaterial,
      ).thenAnswer((_) async => null);
      await tester.pumpWidget(
        createTestApp(
          overrides: _backupSettingsOverrides(controller, storage: storage),
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(action), findsOneWidget);
      await tester.ensureVisible(find.text(action));
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      final dialog = find.byType(SecurityKeyDialog);
      expect(dialog, findsOneWidget);
      expect(tester.widget<SecurityKeyDialog>(dialog).confirmMode, isTrue);
      final cancel = MaterialLocalizations.of(
        tester.element(dialog),
      ).cancelButtonLabel;
      await tester.tap(find.text(cancel));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(find.text(_l10n.setupEncryptionPassword), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('backup_encryption_enabled'),
        saved['backup_encryption_enabled'],
      );
      verifyZeroInteractions(controller);
    });
  }

  testWidgets('encryption-resolution failure uses localized backup copy', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    final storage = _stableStorage();
    when(
      storage.hasBackupEncryptionKey,
    ).thenThrow(SecureStorageException(_marker));

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller, storage: storage),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(_l10n.backupNow));
    await tester.tap(find.text(_l10n.backupNow));
    await tester.pump();

    _expectSafeText(_l10n.backupFailed(_l10n.unknownError));
    _expectEvent(LogEvents.backupEncryptionResolutionFailed, emittedLines);
    expect(
      emittedLines.where(
        (line) =>
            line.contains('event=${LogEvents.uiSectionUnavailable.id}') &&
            line.contains('section=backup_encryption'),
      ),
      hasLength(1),
    );
  });

  testWidgets('backup result shows its localized code, not raw error', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.createBackup(
        backupToLocal: true,
        backupToCloud: false,
        keyMaterial: null,
        onProgress: any(named: 'onProgress'),
        customPath: null,
      ),
    ).thenAnswer(
      (_) async =>
          BackupResult.failure(_marker, BackupErrorType.insufficientStorage),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(_l10n.backupNow));
    await tester.tap(find.text(_l10n.backupNow));
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.backupFailed(_l10n.backupFailureReasonStorage));
    _expectEvent(LogEvents.backupCreateFailed, emittedLines);
    expect(emittedLines.where((line) => line.contains(_marker)), isEmpty);
    expect(
      emittedLines.where(
        (line) => line.contains('errorCode=backup_insufficient_storage'),
      ),
      isNotEmpty,
    );
  });

  testWidgets(
    'unknown upload uses warning copy and does not advance backup timestamp',
    (tester) async {
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      when(
        () => controller.createBackup(
          backupToLocal: true,
          backupToCloud: false,
          keyMaterial: null,
          onProgress: any(named: 'onProgress'),
          customPath: null,
        ),
      ).thenAnswer(
        (_) async => BackupResult.failure(
          _marker,
          BackupErrorType.cloudUploadOutcomeUnknown,
          filePath: '/private/path/unknown.unboundbackup',
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: _backupSettingsOverrides(controller),
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(_l10n.backupNow));
      await tester.tap(find.text(_l10n.backupNow));
      await tester.pumpAndSettle();

      _expectSafeText(_l10n.unknownError);
      expect(find.text(_l10n.backupFailed(_l10n.unknownError)), findsNothing);
      expect(find.byIcon(AppIcons.warningAmberOutlined), findsOneWidget);
      expect(find.byType(MaterialBanner), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_backup_timestamp'), isNull);
      _expectEvent(LogEvents.backupCreateFailed, emittedLines);
    },
  );

  testWidgets(
    'adopted backup records its content time and only confirmed targets',
    (tester) async {
      final contentCreatedAt = DateTime.utc(2026, 7, 30, 18, 24);
      SharedPreferences.setMockInitialValues({
        'scheduled_backup_settings': jsonEncode(
          const ScheduledBackupSettings(
            targets: {BackupTarget.local, BackupTarget.s3},
          ).toJson(),
        ),
      });
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      when(
        () => controller.createBackup(
          backupToLocal: true,
          backupToCloud: false,
          backupToS3: true,
          backupToNetworkShare: false,
          keyMaterial: _keyMaterial,
          onProgress: any(named: 'onProgress'),
          customPath: null,
          cancellationToken: any(named: 'cancellationToken'),
        ),
      ).thenAnswer(
        (_) async => BackupResult.success(
          remoteFileIds: const {CloudProviderType.s3: 'adopted-id'},
          backupContentCreatedAt: contentCreatedAt,
        ),
      );
      when(
        () => controller.cleanupOldBackups(
          local: true,
          cloud: false,
          keepCount: 5,
        ),
      ).thenAnswer((_) async {});
      when(
        () => controller.cleanupOldRemoteBackups(
          providerType: CloudProviderType.s3,
          keepCount: 5,
        ),
      ).thenAnswer((_) async {});

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._backupSettingsOverrides(controller, s3Config: _s3Config),
            backupEncryptionStateProvider.overrideWith(
              _ResolvedEncryptionNotifier.new,
            ),
          ],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: const BackupSettingsScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(_l10n.backupNow));
      await tester.tap(find.text(_l10n.backupNow));
      await tester.pumpAndSettle();

      final preferences = await SharedPreferences.getInstance();
      final stored =
          jsonDecode(preferences.getString('last_backup_info')!)
              as Map<String, dynamic>;
      expect(stored['last_backup_time'], contentCreatedAt.toIso8601String());
      expect(stored['last_targets'], [BackupTarget.s3.name]);
      expect(stored['last_targets'], isNot(contains(BackupTarget.local.name)));
      expect(
        preferences.getString('last_backup_timestamp'),
        contentCreatedAt.toIso8601String(),
      );
    },
  );

  testWidgets('fresh local backup records current time and its real target', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    const filePath = '/private/path/fresh.unboundbackup';
    when(
      () => controller.createBackup(
        backupToLocal: true,
        backupToCloud: false,
        keyMaterial: null,
        onProgress: any(named: 'onProgress'),
        customPath: null,
      ),
    ).thenAnswer((_) async => BackupResult.success(filePath: filePath));
    when(() => controller.fileSize(filePath)).thenAnswer((_) async => 256);
    when(
      () =>
          controller.cleanupOldBackups(local: true, cloud: false, keepCount: 5),
    ).thenAnswer((_) async {});
    final earliestExpectedTime = DateTime.now();

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: const BackupSettingsScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(_l10n.backupNow));
    await tester.tap(find.text(_l10n.backupNow));
    await tester.pumpAndSettle();
    final latestExpectedTime = DateTime.now();

    final preferences = await SharedPreferences.getInstance();
    final stored =
        jsonDecode(preferences.getString('last_backup_info')!)
            as Map<String, dynamic>;
    final storedTime = DateTime.parse(stored['last_backup_time'] as String);
    expect(storedTime.isBefore(earliestExpectedTime), isFalse);
    expect(storedTime.isAfter(latestExpectedTime), isFalse);
    expect(stored['last_targets'], [BackupTarget.local.name]);
    expect(stored['last_backup_size_bytes'], 256);
    expect(stored['last_backup_file_name'], 'fresh.unboundbackup');
  });

  for (final nativeGoogle in [false, true]) {
    testWidgets(
      'default targets write locally with disconnected Drive native=$nativeGoogle',
      (tester) async {
        await _setLargeViewport(tester);
        final controller = _MockBackupController();
        const filePath = '/private/path/fresh.unboundbackup';
        when(
          () => controller.createBackup(
            backupToLocal: true,
            backupToCloud: false,
            keyMaterial: null,
            onProgress: any(named: 'onProgress'),
            customPath: null,
          ),
        ).thenAnswer((_) async => BackupResult.success(filePath: filePath));
        when(() => controller.fileSize(filePath)).thenAnswer((_) async => 256);
        when(
          () => controller.cleanupOldBackups(
            local: true,
            cloud: false,
            keepCount: 5,
          ),
        ).thenAnswer((_) async {});
        final earliestExpectedTime = DateTime.now();

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ..._backupSettingsOverrides(controller),
              nativeGoogleAuthAvailableProvider.overrideWithValue(nativeGoogle),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: const BackupSettingsScreen(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(_l10n.backupNow));
        await tester.tap(find.text(_l10n.backupNow));
        await tester.pumpAndSettle();
        final latestExpectedTime = DateTime.now();

        if (nativeGoogle) {
          final row = tester.widget<SettingsToggleRow>(
            find.widgetWithText(SettingsToggleRow, _l10n.googleDrive),
          );
          expect(row.value, isFalse);
        }
        verifyNever(
          () => controller.ensureGoogleDriveReady(allowUserInteraction: true),
        );
        final preferences = await SharedPreferences.getInstance();
        final stored =
            jsonDecode(preferences.getString('last_backup_info')!)
                as Map<String, dynamic>;
        final storedTime = DateTime.parse(stored['last_backup_time'] as String);
        expect(storedTime.isBefore(earliestExpectedTime), isFalse);
        expect(storedTime.isAfter(latestExpectedTime), isFalse);
        expect(stored['last_targets'], [BackupTarget.local.name]);
        expect(stored['last_backup_size_bytes'], 256);
        expect(stored['last_backup_file_name'], 'fresh.unboundbackup');
      },
    );
  }

  for (final nativeGoogle in [false, true]) {
    testWidgets(
      'legacy targets write locally with disconnected Drive native=$nativeGoogle',
      (tester) async {
        const legacyJson = '{"targets":["local","googleDrive"]}';
        SharedPreferences.setMockInitialValues({
          'scheduled_backup_settings': legacyJson,
        });
        await _setLargeViewport(tester);
        final controller = _MockBackupController();
        const filePath = '/private/path/fresh.unboundbackup';
        when(
          () => controller.createBackup(
            backupToLocal: true,
            backupToCloud: false,
            keyMaterial: null,
            onProgress: any(named: 'onProgress'),
            customPath: null,
          ),
        ).thenAnswer((_) async => BackupResult.success(filePath: filePath));
        when(() => controller.fileSize(filePath)).thenAnswer((_) async => 256);
        when(
          () => controller.cleanupOldBackups(
            local: true,
            cloud: false,
            keepCount: 5,
          ),
        ).thenAnswer((_) async {});
        final earliestExpectedTime = DateTime.now();

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ..._backupSettingsOverrides(controller),
              nativeGoogleAuthAvailableProvider.overrideWithValue(nativeGoogle),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: const BackupSettingsScreen(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(_l10n.backupNow));
        await tester.tap(find.text(_l10n.backupNow));
        await tester.pumpAndSettle();
        final latestExpectedTime = DateTime.now();

        if (nativeGoogle) {
          final row = tester.widget<SettingsToggleRow>(
            find.widgetWithText(SettingsToggleRow, _l10n.googleDrive),
          );
          expect(row.value, isFalse);
        }
        verifyNever(
          () => controller.ensureGoogleDriveReady(allowUserInteraction: true),
        );
        final preferences = await SharedPreferences.getInstance();
        expect(preferences.getString('scheduled_backup_settings'), legacyJson);
        final stored =
            jsonDecode(preferences.getString('last_backup_info')!)
                as Map<String, dynamic>;
        final storedTime = DateTime.parse(stored['last_backup_time'] as String);
        expect(storedTime.isBefore(earliestExpectedTime), isFalse);
        expect(storedTime.isAfter(latestExpectedTime), isFalse);
        expect(stored['last_targets'], [BackupTarget.local.name]);
        expect(stored['last_backup_size_bytes'], 256);
        expect(stored['last_backup_file_name'], 'fresh.unboundbackup');
      },
    );
  }

  testWidgets(
    'legacy connected Drive remains effective without rewriting storage',
    (tester) async {
      const legacyJson = '{"targets":["local","googleDrive"]}';
      SharedPreferences.setMockInitialValues({
        'scheduled_backup_settings': legacyJson,
      });
      await _setLargeViewport(tester);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._backupSettingsOverrides(
              _MockBackupController(),
              googleDriveConnected: true,
            ),
            nativeGoogleAuthAvailableProvider.overrideWithValue(true),
          ],
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(BackupSettingsScreen)),
      );
      expect(container.read(effectiveBackupSettingsProvider).targets, {
        BackupTarget.local,
        BackupTarget.googleDrive,
      });
      final row = tester.widget<SettingsToggleRow>(
        find.widgetWithText(SettingsToggleRow, _l10n.googleDrive),
      );
      expect(row.value, isTrue);
      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getString('scheduled_backup_settings'), legacyJson);
    },
  );

  testWidgets('completed backup warns when damaged attachments were left out', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.createBackup(
        backupToLocal: true,
        backupToCloud: false,
        keyMaterial: null,
        onProgress: any(named: 'onProgress'),
        customPath: null,
      ),
    ).thenAnswer(
      (_) async => BackupResult.success(
        skippedAttachmentIntegrity: const [
          (attachmentId: 7, expectedBytes: 59, actualBytes: 58),
        ],
      ),
    );
    when(
      () =>
          controller.cleanupOldBackups(local: true, cloud: false, keepCount: 5),
    ).thenAnswer((_) async {});

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(_l10n.backupNow));
    await tester.tap(find.text(_l10n.backupNow));
    await tester.pumpAndSettle();

    expect(find.text(_l10n.backupAttachmentsSkippedIntegrity), findsOneWidget);
    expect(find.text(_l10n.backupComplete), findsNothing);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('last_backup_info'), isNotNull);
  });

  testWidgets(
    'post-dispatch cancellation stays unknown and preserves backup timestamp',
    (tester) async {
      const previousTimestamp = '2026-07-01T10:00:00.000';
      SharedPreferences.setMockInitialValues({
        'last_backup_timestamp': previousTimestamp,
        'scheduled_backup_settings': jsonEncode(
          const ScheduledBackupSettings(
            targets: {BackupTarget.local, BackupTarget.s3},
          ).toJson(),
        ),
      });
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      when(
        () => controller.createBackup(
          backupToLocal: true,
          backupToCloud: false,
          backupToS3: true,
          backupToNetworkShare: false,
          keyMaterial: _keyMaterial,
          onProgress: any(named: 'onProgress'),
          customPath: null,
          cancellationToken: any(named: 'cancellationToken'),
        ),
      ).thenAnswer((invocation) async {
        final onProgress =
            invocation.namedArguments[#onProgress] as BackupProgressCallback;
        final cancellationToken =
            invocation.namedArguments[#cancellationToken]
                as BackupCancellationToken;
        onProgress(
          const BackupProgress(stage: BackupStage.uploading, progress: 0.5),
        );
        await cancellationToken.whenCancellationRequested;
        return BackupResult.failure(
          'upload cancellation outcome unknown',
          BackupErrorType.cloudUploadOutcomeUnknown,
          filePath: '/private/path/cancelled-upload.unboundbackup',
        );
      });

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._backupSettingsOverrides(controller, s3Config: _s3Config),
            backupEncryptionStateProvider.overrideWith(
              _ResolvedEncryptionNotifier.new,
            ),
          ],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: const BackupSettingsScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(_l10n.backupNow));
      await tester.tap(find.text(_l10n.backupNow));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text(_l10n.cancel));
      await tester.pumpAndSettle();

      _expectSafeText(_l10n.unknownError);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_backup_timestamp'), previousTimestamp);
    },
  );

  testWidgets(
    'user-enabled Drive then signed out fails before local dispatch',
    (tester) async {
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      when(
        () => controller.saveScheduledBackupSettings(any()),
      ).thenAnswer((_) async {});
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ..._backupSettingsOverrides(controller, googleDriveConnected: true),
            nativeGoogleAuthAvailableProvider.overrideWithValue(true),
          ],
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(BackupSettingsScreen)),
      );
      await container
          .read(scheduledBackupSettingsProvider.notifier)
          .toggleTarget(BackupTarget.googleDrive, true);
      (container.read(googleDriveStateProvider.notifier)
              as _ConnectedGoogleDriveNotifier)
          .disconnectInFixture();
      await tester.pumpAndSettle();
      clearInteractions(controller);
      await tester.tap(find.text(_l10n.backupNow));
      await tester.pumpAndSettle();
      expect(find.text(_l10n.backupFailed(_l10n.googleDrive)), findsOneWidget);
      verifyZeroInteractions(controller);
      expect(
        emittedLines.any(
          (line) =>
              line.contains('backup.create.failed') &&
              line.contains('destination=google_drive'),
        ),
        isTrue,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_backup_timestamp'), isNull);
    },
  );

  testWidgets('Google Drive readiness failure uses localized copy', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.ensureGoogleDriveReady(allowUserInteraction: true),
    ).thenAnswer((_) async => AuthResult.error(_marker));

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(
          controller,
          googleDriveConnected: true,
        ),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(_l10n.backupNow));
    await tester.tap(find.text(_l10n.backupNow));
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.googleDriveConnectionFailed);
    _expectEvent(LogEvents.backupGoogleDriveConnectionFailed, emittedLines);
    _expectCodeOnlyFailure(
      emittedLines,
      AppErrorCode.backupCloudAuthenticationFailed,
    );
  });

  testWidgets('share failure does not reveal the exception', (tester) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(controller.listLocalBackups).thenAnswer((_) async => [_localBackup]);
    when(controller.shareLatestLocalBackup).thenThrow(const _MarkedException());

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.shareBackupFile));
    await tester.pump();

    _expectSafeText(_l10n.failedToShare(_l10n.unknownError));
    _expectEvent(LogEvents.backupShareFailed, emittedLines);
  });

  testWidgets('save-copy failure does not reveal the exception', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(controller.listLocalBackups).thenAnswer((_) async => [_localBackup]);
    when(
      controller.saveLatestLocalBackupCopy,
    ).thenThrow(const _MarkedException());

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.saveBackupCopy));
    await tester.pump();

    _expectSafeText(_l10n.failedToSave(_l10n.unknownError));
    _expectEvent(LogEvents.backupSaveCopyFailed, emittedLines);
  });

  testWidgets('S3 configuration result failure is localized', (tester) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.testS3Config(
        config: any(named: 'config'),
        credentials: any(named: 'credentials'),
        preserveExistingCredentials: false,
      ),
    ).thenAnswer((_) async => AuthResult.success());
    when(
      () => controller.saveS3Config(
        config: any(named: 'config'),
        credentials: any(named: 'credentials'),
        preserveExistingCredentials: false,
      ),
    ).thenAnswer((_) async => AuthResult.error(_marker));

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.addBackupDestination(_l10n.s3Storage)));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(1), 'https://s3.example.test');
    await tester.enterText(fields.at(2), 'test-region');
    await tester.enterText(fields.at(3), 'test-bucket');
    await tester.enterText(fields.at(4), 'access-key');
    await tester.enterText(fields.at(5), 'secret-key');
    await tester.ensureVisible(find.text(_l10n.saveDestination));
    await tester.tap(find.text(_l10n.saveDestination));
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.remoteBackupConfigFailed(_l10n.unknownError));
    _expectEvent(LogEvents.backupS3ConfigFailed, emittedLines);
    _expectCodeOnlyFailure(
      emittedLines,
      AppErrorCode.backupFailureUnclassified,
    );
  });

  testWidgets('network-share configuration result failure is localized', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.testNetworkShareConfig(
        config: any(named: 'config'),
        credentials: any(named: 'credentials'),
        preserveExistingCredentials: false,
      ),
    ).thenAnswer((_) async => AuthResult.success());
    when(
      () => controller.saveNetworkShareConfig(
        config: any(named: 'config'),
        credentials: any(named: 'credentials'),
        preserveExistingCredentials: false,
      ),
    ).thenAnswer((_) async => AuthResult.error(_marker));

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.addBackupDestination(_l10n.networkShare)));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(1), r'\\server\share');
    await tester.ensureVisible(find.text(_l10n.saveDestination));
    await tester.tap(find.text(_l10n.saveDestination));
    await tester.pumpAndSettle();

    _expectSafeText(_l10n.remoteBackupConfigFailed(_l10n.unknownError));
    _expectEvent(LogEvents.backupNetworkShareConfigFailed, emittedLines);
    _expectCodeOnlyFailure(
      emittedLines,
      AppErrorCode.backupFailureUnclassified,
    );
  });

  for (final destination in [
    CloudProviderType.s3,
    CloudProviderType.networkShare,
  ]) {
    testWidgets('${destination.name} connection-test failure is localized', (
      tester,
    ) async {
      await _setLargeViewport(tester);
      final controller = _MockBackupController();
      if (destination == CloudProviderType.s3) {
        when(
          () => controller.testS3Config(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenAnswer((_) async => AuthResult.error(_marker));
      } else {
        when(
          () => controller.testNetworkShareConfig(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenAnswer((_) async => AuthResult.error(_marker));
      }

      await tester.pumpWidget(
        createTestApp(
          overrides: _backupSettingsOverrides(
            controller,
            s3Config: destination == CloudProviderType.s3 ? _s3Config : null,
            networkConfig: destination == CloudProviderType.networkShare
                ? _networkConfig
                : null,
          ),
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(_l10n.testConnection));
      await tester.pump();

      _expectSafeText(_l10n.connectionTestFailed(_l10n.unknownError));
      _expectEvent(
        destination == CloudProviderType.s3
            ? LogEvents.backupS3ConnectionTestFailed
            : LogEvents.backupNetworkShareConnectionTestFailed,
        emittedLines,
      );
      _expectCodeOnlyFailure(
        emittedLines,
        AppErrorCode.backupFailureUnclassified,
      );
    });
  }

  testWidgets('removal warning scrolls above all three choices', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.countRemoteBackups(CloudProviderType.s3),
    ).thenAnswer((_) async => 12);
    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller, s3Config: _s3Config),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(_l10n.delete).first);
    await tester.pumpAndSettle();
    expect(find.text(_l10n.removeDestinationAndDeleteBackups), findsOneWidget);
    await expectDialogScroll(tester);
    await tester.tap(find.text(_l10n.cancel));
    await tester.pumpAndSettle();
  });

  testWidgets('remote destination removal failure is localized', (
    tester,
  ) async {
    await _setLargeViewport(tester);
    final controller = _MockBackupController();
    when(
      () => controller.countRemoteBackups(CloudProviderType.s3),
    ).thenAnswer((_) async => 0);
    when(
      () => controller.deleteRemoteDestination(
        providerType: CloudProviderType.s3,
        purgeBackups: false,
      ),
    ).thenThrow(const _MarkedException());

    await tester.pumpWidget(
      createTestApp(
        overrides: _backupSettingsOverrides(controller, s3Config: _s3Config),
        child: const BackupSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(_l10n.delete).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(_l10n.removeDestinationOnly));
    await tester.pump();

    _expectSafeText(_l10n.backupDestinationRemovalFailed);
    _expectEvent(LogEvents.backupRemoteDestinationRemovalFailed, emittedLines);
  });

  for (final (local, throws) in [
    (false, false),
    (false, true),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      'account deletion ${throws ? 'exception' : 'result failure'} is localized, local cleanup $local',
      (tester) async {
        final controller = _MockSyncController();
        if (throws) {
          when(controller.deleteAccount).thenThrow(
            local
                ? const AccountDeletionException(
                    AppErrorCode.localAccountDeletionCutoverFailed,
                  )
                : const _MarkedException(),
          );
        } else {
          when(controller.deleteAccount).thenAnswer(
            (_) async => SettingsSyncAuthResult(
              errorCode: local
                  ? AppErrorCode.localAccountDeletionCutoverFailed
                  : null,
              success: false,
              error: _marker,
              isNewUser: false,
            ),
          );
        }

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              syncAuthStateProvider.overrideWith(
                (_) => Stream.value(SyncAuthState.authenticated),
              ),
              subscriptionStatusProvider.overrideWithValue(
                AsyncData(SubscriptionStatus.free()),
              ),
            ],
            child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(_l10n.deleteAccount));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'DELETE');
        await tester.pump();
        await tester.tap(
          find.widgetWithText(FilledButton, _l10n.deleteAccount),
        );
        await tester.pumpAndSettle();

        _expectSafeText(
          local
              ? _l10n.syncAccountWipeHandlingFailed
              : _l10n.failedToDeleteAccount,
        );
        _expectEvent(LogEvents.authAccountDeletionFailed, emittedLines);
      },
    );
  }
}

List<Override> _restoreOverrides(
  SettingsBackupController controller, {
  List<LocalBackupInfo> localBackups = const [],
}) {
  return [
    settingsBackupControllerProvider.overrideWithValue(controller),
    googleDriveStateProvider.overrideWith(_IdleGoogleDriveNotifier.new),
    localBackupsProvider.overrideWith((_) async => localBackups),
    cloudBackupsProvider.overrideWith((_, _) async => const []),
    s3BackupSnapshotProvider.overrideWith(
      (_) async => const SettingsRemoteBackupSnapshot<S3BackupConfig>(
        isConnected: false,
      ),
    ),
    networkShareBackupSnapshotProvider.overrideWith(
      (_) async => const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
        isConnected: false,
      ),
    ),
  ];
}

List<Override> _backupSettingsOverrides(
  SettingsBackupController controller, {
  SecureStorageService? storage,
  LastBackupInfo? backupInfo,
  bool backupInfoError = false,
  bool googleDriveConnected = false,
  bool forbidGoogleDrive = false,
  S3BackupConfig? s3Config,
  NetworkShareBackupConfig? networkConfig,
}) {
  return [
    settingsBackupControllerProvider.overrideWithValue(controller),
    secureStorageProvider.overrideWithValue(storage ?? _stableStorage()),
    googleDriveStateProvider.overrideWith(
      forbidGoogleDrive
          ? _ForbiddenGoogleDriveNotifier.new
          : googleDriveConnected
          ? _ConnectedGoogleDriveNotifier.new
          : _IdleGoogleDriveNotifier.new,
    ),
    s3BackupSnapshotProvider.overrideWith(
      (_) async => SettingsRemoteBackupSnapshot<S3BackupConfig>(
        isConnected: s3Config != null,
        config: s3Config,
      ),
    ),
    networkShareBackupSnapshotProvider.overrideWith(
      (_) async => SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
        isConnected: networkConfig != null,
        config: networkConfig,
      ),
    ),
    comprehensiveBackupInfoProvider.overrideWith(
      (_) => backupInfoError
          ? Future.error(const _MarkedException(), StackTrace.current)
          : Future.value(backupInfo ?? const LastBackupInfo()),
    ),
    estimatedBackupSizeProvider.overrideWith((_) async => _stats),
    sharedFeatureUnlockedProvider.overrideWith((_, _) => true),
    if (googleDriveConnected)
      backupEncryptionStateProvider.overrideWith(
        _ResolvedEncryptionNotifier.new,
      ),
  ];
}

MockSecureStorageService _stableStorage() {
  final storage = MockSecureStorageService();
  when(
    () => storage.localDataIdentity,
  ).thenReturn(const LocalDataIdentity.guest());
  when(storage.hasBackupEncryptionKey).thenAnswer((_) async => false);
  return storage;
}

Future<void> _setLargeViewport(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 3600);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

void _expectSafeText(String message) {
  expect(find.text(message), findsOneWidget);
  expect(find.textContaining(_marker), findsNothing);
}

void _expectEvent(LogEvent event, List<String> lines) {
  expect(
    lines.where((line) => line.contains('event=${event.id}')),
    hasLength(1),
  );
}

void _expectCodeOnlyFailure(List<String> lines, String code) {
  expect(lines.where((line) => line.contains('errorCode=$code')), isNotEmpty);
  expect(lines.where((line) => line.contains(_marker)), isEmpty);
}
