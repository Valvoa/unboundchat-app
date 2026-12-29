// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../features/agent/data/providers/agent_chat_settings_provider.dart'
    show agentChatSettingsStorageKey;
import '../../../../features/workspace/data/workspace_providers.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../memory/memory_providers.dart';
import '../tools/runtime_v2_executors.dart';
import 'runtime_v2_data_migrator.dart';

/// The active partition's legacy-data migrator.
///
/// One instance per partition, so startup and post-sync passes share its
/// queue and never run concurrently.
final runtimeV2DataMigratorProvider = FutureProvider<RuntimeV2DataMigrator>((
  ref,
) async {
  final identity = ref.watch(localDataIdentityProvider);
  final db = ref.watch(databaseProvider);
  final memory = ref.watch(memoryRepositoryProvider);
  final filesFuture = ref.watch(workspaceFileStoreProvider.future);
  final skillsFuture = ref.watch(runtimeV2SkillRepositoryProvider.future);
  final preferences = ref.watch(localDataSharedPreferencesProvider(identity));
  await Future.wait<Object?>([filesFuture, skillsFuture, preferences]);
  final files = await filesFuture;
  final skills = await skillsFuture;
  if (!ref.mounted) throw const LocalDataWorkAdmissionException();
  return RuntimeV2DataMigrator(
    db,
    files,
    memory,
    skills: skills,
    legacySettingsJson: () async {
      final prefs = await preferences;
      return prefs.getString(
        localDataPreferenceKey(identity, agentChatSettingsStorageKey),
      );
    },
  );
});

/// Upper bound on one post-sync reconcile pass.
const runtimeV2PostSyncReconcileBudget = Duration(minutes: 5);

/// Reconciles legacy rows a sync pull brought in: folders and folder
/// assignments from older clients, legacy memories, and an edited Assistant
/// prompt while SOUL has never been set.
///
/// The returned future never throws. The sync hook does not await it, so a
/// slow pass cannot hold the sync lock.
final runtimeV2PostSyncReconcileProvider = Provider<Future<void> Function()>(
  (ref) =>
      () => boundedOr<void>(
        () async {
          final migrator = await ref.read(runtimeV2DataMigratorProvider.future);
          await migrator.runPending(
            trigger: RuntimeV2MigrationTrigger.syncPull,
          );
        }(),
        fallback: null,
        within: runtimeV2PostSyncReconcileBudget,
        onFailure: LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {'trigger': LogValue.token('sync_pull')},
      ),
);
