// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    hide SettingsSyncResult;

import '../../scenarios/_harness/scenario_harness.dart';

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

class _UninitializedEncryptionService extends SyncEncryptionService {
  @override
  SyncEncryptionState build() => const SyncEncryptionState();
}

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets(
    'background sync clears the global lock after the screen is unmounted',
    (tester) async {
      final syncCompleter = Completer<SettingsSyncResult>();
      final controller = _MockSettingsSyncController();
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingAnonymousEncryptionSetup(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => true);
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingEncryptionIdentity('test passphrase'),
      ).thenAnswer((_) async => null);
      when(() => controller.clearAllSyncIds()).thenAnswer((_) async {});
      when(
        () => controller.enqueueAllForInitialSync(),
      ).thenAnswer((_) async {});
      when(
        () => controller.completeLocalAccountReset(),
      ).thenAnswer((_) async {});
      when(() => controller.pushApiKeys()).thenAnswer((_) async {});
      when(() => controller.sync()).thenAnswer((_) => syncCompleter.future);

      final container = ProviderContainer(
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
          syncEncryptionProvider.overrideWith(
            _UninitializedEncryptionService.new,
          ),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          isSyncReadyProvider.overrideWithValue(false),
          syncUserEmailProvider.overrideWithValue(
            'cycle-safety-user@example.test',
          ),
          hasSyncSaltProvider.overrideWith((_) async => false),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => true,
          ),
        ],
      );
      addTearDown(container.dispose);

      await pumpScreen(
        tester,
        child: UncontrolledProviderScope(
          container: container,
          child: const SyncSettingsScreen(),
        ),
        overrides: const [],
      );
      await tester.pump(const Duration(milliseconds: 600));

      expect(find.text('Enter Passphrase'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'test passphrase');
      await tester.tap(
        find.descendant(
          of: find.byType(SyncPassphraseDialog),
          matching: find.text('Retry'),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      verify(() => controller.sync()).called(1);
      expect(container.read(globalSyncLockProvider), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      syncCompleter.complete(const SettingsSyncResult(success: true));
      await tester.pump();

      expect(container.read(globalSyncLockProvider), isFalse);

      // The external container outlives the screen to observe the lock release.
      // Retire its connectivity monitor before Flutter checks pending timers.
      container.dispose();
      await tester.pump();
    },
  );
}
