// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/sync/sync_conflict_handler.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_database.dart';

class _MockSyncConflictHandler extends Mock implements SyncConflictHandler {}

void main() {
  test('successful resolution refreshes the watched conflict count', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final handler = SyncConflictHandler(db);
    final conflictId = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: '${SyncConflictHandler.conflictPrefix} Local copy',
            agentSettings: Value(
              SyncConflictHandler.markConflictMetadata(
                null,
                sourceLocalId: -1,
                sourceSyncId: null,
              ),
            ),
            pendingSync: const Value(true),
          ),
        );
    final container = ProviderContainer(
      overrides: [syncConflictHandlerProvider.overrideWithValue(handler)],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      conflictCountProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(await container.read(conflictCountProvider.future), 1);

    await container
        .read(settingsSyncControllerProvider)
        .resolveConflict(
          SettingsSyncConflict(
            id: conflictId,
            entityType: 'conversation',
            localId: conflictId,
            localTitle: 'Local copy',
            localUpdatedAt: DateTime(2026),
            hasConflictCopy: true,
          ),
          SettingsConflictResolution.keepRemote,
        );

    expect(await container.read(conflictCountProvider.future), 0);
  });

  test('partial batch success refreshes the watched conflict count', () async {
    final handler = _MockSyncConflictHandler();
    var countReads = 0;
    when(
      () => handler.getConflictCount(),
    ).thenAnswer((_) async => countReads++ == 0 ? 2 : 1);
    when(
      () => handler.resolveAllConflicts(ConflictResolution.keepLocal),
    ).thenAnswer(
      (_) async => const ConflictResolutionBatchResult(resolved: 1, failed: 1),
    );
    final container = ProviderContainer(
      overrides: [syncConflictHandlerProvider.overrideWithValue(handler)],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      conflictCountProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(await container.read(conflictCountProvider.future), 2);

    final result = await container
        .read(settingsSyncControllerProvider)
        .resolveAllConflicts(SettingsConflictResolution.keepLocal);

    expect(result.resolved, 1);
    expect(result.failed, 1);
    expect(await container.read(conflictCountProvider.future), 1);
    verify(handler.getConflictCount).called(2);
  });
}
