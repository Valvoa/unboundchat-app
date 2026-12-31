// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../../../helpers/mock_services.dart';

class _MockBackupController extends Mock implements SettingsBackupController {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MockSecureStorageService storage;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    storage = MockSecureStorageService();
    when(
      () => storage.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
  });

  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  ProviderContainer createContainer() {
    final container = ProviderContainer(
      overrides: [secureStorageProvider.overrideWithValue(storage)],
    );
    addTearDown(container.dispose);
    return container;
  }

  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('first'),
  ]) {
    for (final hasKey in [true, false]) {
      test(
        'lost settings guard backups for ${identity.kind.name} with key $hasKey',
        () async {
          SharedPreferences.setMockInitialValues({
            'desktop_settings_lost_v1': true,
          });
          when(() => storage.localDataIdentity).thenReturn(identity);
          when(
            () => storage.hasBackupEncryptionKey(),
          ).thenAnswer((_) async => hasKey);
          when(
            () => storage.ensureBackupEncryptionVerifier(),
          ).thenAnswer((_) async {});
          when(
            () => storage.ensureBackupV2KeyMaterial(),
          ).thenAnswer((_) async {});
          final container = createContainer();
          final notifier = container.read(
            backupEncryptionStateProvider.notifier,
          );
          await notifier.waitForResolution();
          final state = container.read(backupEncryptionStateProvider);
          expect(state.isEncryptionEnabled, isTrue);
          expect(state.hasEncryptionKey, hasKey);
          await notifier.disableEncryption();
          final prefs = await LocalDataPreferences.getInstance(identity);
          expect(prefs.getBool('backup_encryption_enabled'), isFalse);
          final reopened = createContainer();
          await reopened
              .read(backupEncryptionStateProvider.notifier)
              .waitForResolution();
          expect(
            reopened.read(backupEncryptionStateProvider).isEncryptionEnabled,
            isFalse,
          );
        },
      );
    }
  }

  test(
    'a successful empty key read resolves to configured plaintext',
    () async {
      when(
        () => storage.hasBackupEncryptionKey(),
      ).thenAnswer((_) async => false);
      final container = createContainer();
      final notifier = container.read(backupEncryptionStateProvider.notifier);

      await notifier.waitForResolution();

      final state = container.read(backupEncryptionStateProvider);
      expect(state.isResolved, isTrue);
      expect(container.read(isBackupEncryptionResolvedProvider), isTrue);
      expect(state.isEncryptionEnabled, isFalse);
      expect(state.hasEncryptionKey, isFalse);
    },
  );

  test(
    'persisted encryption resolves only after key material is verified',
    () async {
      SharedPreferences.setMockInitialValues({
        'backup_encryption_enabled': true,
      });
      when(
        () => storage.hasBackupEncryptionKey(),
      ).thenAnswer((_) async => true);
      when(
        () => storage.ensureBackupEncryptionVerifier(),
      ).thenAnswer((_) async {});
      when(() => storage.ensureBackupV2KeyMaterial()).thenAnswer((_) async {});
      final container = createContainer();
      final notifier = container.read(backupEncryptionStateProvider.notifier);

      await notifier.waitForResolution();

      final state = container.read(backupEncryptionStateProvider);
      expect(state.isResolved, isTrue);
      expect(state.isEncryptionEnabled, isTrue);
      expect(state.hasEncryptionKey, isTrue);
    },
  );

  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('first'),
  ]) {
    test('saved encryption without its key stays on for '
        '${identity.kind.name}', () async {
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(identity, 'backup_encryption_enabled'): true,
      });
      when(() => storage.localDataIdentity).thenReturn(identity);
      when(
        () => storage.hasBackupEncryptionKey(),
      ).thenAnswer((_) async => false);
      final container = createContainer();
      final notifier = container.read(backupEncryptionStateProvider.notifier);
      await notifier.waitForResolution();

      final state = container.read(backupEncryptionStateProvider);
      expect(state.isResolved, isTrue);
      expect(state.isEncryptionEnabled, isTrue);
      expect(state.hasEncryptionKey, isFalse);
    });
  }

  test(
    'credential read error remains unresolved and throws typed error',
    () async {
      final error = BackupEncryptionConfigurationReadException(
        cause: StateError('credential store unavailable'),
      );
      when(() => storage.hasBackupEncryptionKey()).thenThrow(error);
      final container = createContainer();
      final notifier = container.read(backupEncryptionStateProvider.notifier);

      await expectLater(notifier.waitForResolution(), throwsA(same(error)));

      final state = container.read(backupEncryptionStateProvider);
      expect(state.error, BackupErrorType.encryptionFailed);
      expect(state.isResolved, isFalse);
      expect(container.read(isBackupEncryptionResolvedProvider), isFalse);
      expect(state.isEncryptionEnabled, isFalse);
      expect(state.hasEncryptionKey, isFalse);
      await expectLater(
        notifier.getEncryptionKey(),
        throwsA(isA<BackupEncryptionConfigurationReadException>()),
      );
      verifyNever(() => storage.getBackupEncryptionKeyMaterial());
    },
  );

  test('failed Google sign-in stores a typed error', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockBackupController();
    when(() => controller.getGoogleDriveSnapshot()).thenAnswer(
      (_) async => const SettingsGoogleDriveSnapshot(isConnected: false),
    );
    when(() => controller.signInToGoogleDrive()).thenAnswer(
      (_) async => AuthResult.error('secret@example.test /private/token'),
    );
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(googleDriveStateProvider.notifier);

    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (!state.isLoading && !ready.isCompleted) ready.complete();
    });
    await ready.future;
    expect(await notifier.signIn(), isFalse);
    expect(
      container.read(googleDriveStateProvider).error,
      BackupErrorType.cloudAuthFailed,
    );
  });

  test('Google sign-in exception keeps an unknown error and a code', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final controller = _MockBackupController();
    when(() => controller.getGoogleDriveSnapshot()).thenAnswer(
      (_) async => const SettingsGoogleDriveSnapshot(isConnected: false),
    );
    when(
      () => controller.signInToGoogleDrive(),
    ).thenThrow(StateError('secret@example.test /private/token'));
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(googleDriveStateProvider.notifier);

    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (!state.isLoading && !ready.isCompleted) ready.complete();
    });
    await ready.future;
    expect(await notifier.signIn(), isFalse);
    expect(
      container.read(googleDriveStateProvider).error,
      BackupErrorType.unknown,
    );
    expect(
      lines.where(
        (line) => line.contains('errorCode=backup_failure_unclassified'),
      ),
      isNotEmpty,
    );
    expect(
      lines.where((line) => line.contains('secret@example.test')),
      isEmpty,
    );
  });

  test('Google connection check keeps an untyped failure unknown', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockBackupController();
    when(
      () => controller.getGoogleDriveSnapshot(),
    ).thenThrow(StateError('fail'));
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    container.read(googleDriveStateProvider.notifier);

    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (!state.isLoading && state.error != null && !ready.isCompleted) {
        ready.complete();
      }
    });
    await ready.future;

    expect(
      container.read(googleDriveStateProvider).error,
      BackupErrorType.unknown,
    );
  });

  test('Google sign-out keeps an untyped failure unknown', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockBackupController();
    when(() => controller.getGoogleDriveSnapshot()).thenAnswer(
      (_) async => const SettingsGoogleDriveSnapshot(isConnected: true),
    );
    when(
      () => controller.signOutFromGoogleDrive(),
    ).thenThrow(StateError('fail'));
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(googleDriveStateProvider.notifier);

    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (state.isConnected && !ready.isCompleted) ready.complete();
    });
    await ready.future;
    await notifier.signOut();

    expect(
      container.read(googleDriveStateProvider).error,
      BackupErrorType.unknown,
    );
  });

  test('Google sign-out uncertainty clears the old connected state', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockBackupController();
    when(() => controller.getGoogleDriveSnapshot()).thenAnswer(
      (_) async =>
          const SettingsGoogleDriveSnapshot(isConnected: true, isLive: true),
    );
    when(() => controller.signOutFromGoogleDrive()).thenThrow(
      const BackupException(
        'remote revocation timed out',
        BackupErrorType.cloudAuthOutcomeUnknown,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(googleDriveStateProvider.notifier);
    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (state.isConnected && !ready.isCompleted) ready.complete();
    });
    await ready.future;

    await notifier.signOut();
    final state = container.read(googleDriveStateProvider);
    expect(state.isConnected, isFalse);
    expect(state.isLive, isFalse);
    expect(state.error, BackupErrorType.cloudAuthOutcomeUnknown);
    expect(state.remoteRevocationUnknown, isTrue);
  });

  for (final errorType in [
    BackupErrorType.cloudAuthOutcomeUnknown,
    BackupErrorType.storageQuotaOutcomeUnknown,
  ]) {
    test('Google refresh keeps honest liveness for $errorType', () async {
      PlatformUI.debugIsDesktopOverride = false;
      final controller = _MockBackupController();
      var reads = 0;
      when(() => controller.getGoogleDriveSnapshot()).thenAnswer((_) async {
        if (++reads == 1) {
          return const SettingsGoogleDriveSnapshot(
            isConnected: true,
            isLive: true,
          );
        }
        throw BackupException('probe timed out', errorType);
      });
      final container = ProviderContainer(
        overrides: [
          settingsBackupControllerProvider.overrideWithValue(controller),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(googleDriveStateProvider.notifier);
      final ready = Completer<void>();
      container.listen(googleDriveStateProvider, (_, state) {
        if (state.isLive && !ready.isCompleted) ready.complete();
      });
      await ready.future;

      await notifier.refresh();
      final state = container.read(googleDriveStateProvider);
      expect(state.isConnected, isTrue);
      expect(
        state.isLive,
        errorType == BackupErrorType.storageQuotaOutcomeUnknown,
      );
      expect(state.error, errorType);
    });
  }

  test('Google sign-in keeps the typed unknown result', () async {
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockBackupController();
    when(() => controller.getGoogleDriveSnapshot()).thenAnswer(
      (_) async => const SettingsGoogleDriveSnapshot(isConnected: true),
    );
    when(() => controller.signInToGoogleDrive()).thenAnswer(
      (_) async => AuthResult.error(
        'probe timed out',
        errorType: BackupErrorType.cloudAuthOutcomeUnknown,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        settingsBackupControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(googleDriveStateProvider.notifier);
    final ready = Completer<void>();
    container.listen(googleDriveStateProvider, (_, state) {
      if (state.isConnected && !ready.isCompleted) ready.complete();
    });
    await ready.future;

    expect(await notifier.signIn(), isFalse);
    final state = container.read(googleDriveStateProvider);
    expect(state.isConnected, isTrue);
    expect(state.isLive, isFalse);
    expect(state.error, BackupErrorType.cloudAuthOutcomeUnknown);
  });
}
