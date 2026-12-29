// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';

import '../../../helpers/mock_secure_storage_service.dart';

final _productionPartitionHooksProvider =
    Provider<RiverpodLocalDataPartitionHooks>(
      RiverpodLocalDataPartitionHooks.new,
    );

final class _MockBackupService extends Mock implements BackupService {}

final class _MockBackupScheduler extends Mock implements BackupScheduler {}

void main() {
  test(
    'pending action survives the production invalidate-and-rebuild hook',
    () async {
      final identity = LocalDataIdentity.authenticated('target-account');
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: identity,
      );
      addTearDown(database.close);
      final backupService = _MockBackupService();
      final backupScheduler = _MockBackupScheduler();
      final secureStorage = MockSecureStorageService();
      when(() => secureStorage.localDataIdentity).thenReturn(identity);
      when(backupService.recoverPendingRestore).thenAnswer((_) async {});
      when(backupScheduler.rebindActiveIdentity).thenAnswer((_) async {});

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          taskReminderServiceProvider.overrideWithValue(
            AgentReminderService(
              channelName: () => 'Synthetic tasks',
              channelDescription: () => 'Synthetic reminders',
              platform: TargetPlatform.linux,
            ),
          ),
          backupServiceProvider.overrideWithValue(backupService),
          settingsBackupSchedulerProvider.overrideWithValue(backupScheduler),
          secureStorageProvider.overrideWithValue(secureStorage),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final action = PendingIdentityAction(
        kind: PendingIdentityActionKind.enableSync,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime(2026, 7, 29, 12),
      );
      container.read(pendingIdentityActionProvider.notifier).record(action);
      await container.pump();

      await container
          .read(_productionPartitionHooksProvider)
          .invalidateAndRebuild(identity);

      expect(container.read(pendingIdentityActionProvider), same(action));
      verify(backupService.recoverPendingRestore).called(1);
      verify(backupScheduler.rebindActiveIdentity).called(1);
    },
  );
}
