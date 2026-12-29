// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../core/database/database.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/api/openrouter_service.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../data/stats_repository.dart';

/// Provider for stats repository
final statsRepositoryProvider = Provider<StatsRepository>((ref) {
  final db = ref.watch(databaseProvider);
  return StatsRepository(
    db,
    maintenance: (mutate) =>
        ref.read(_statsResetMaintenanceProvider)(db.localDataIdentity, mutate),
  );
});

// This coordinator must survive the database/provider rebuild performed by
// maintenance. It watches no database-bound providers.
final _statsResetMaintenanceProvider = Provider((ref) {
  return (
    LocalDataIdentity identity,
    Future<void> Function(AppDatabase) mutate,
  ) async {
    final result = await ref
        .read(localDataPartitionControllerProvider.notifier)
        .runQuiescentMaintenance(
          expectedIdentity: identity,
          isCurrent: () =>
              ref.mounted && ref.read(localDataIdentityProvider) == identity,
          // Resolve after draining: an earlier maintenance operation may have
          // rebuilt the graph since this reset was queued.
          mutate: () => mutate(ref.read(databaseProvider)),
          finalize: () async {},
        );
    if (!result.success) throw const LocalDataWorkAdmissionException();
  };
});

/// Provider for usage stats
final usageStatsProvider = FutureProvider<UsageStats>((ref) async {
  final repo = ref.watch(statsRepositoryProvider);
  return repo.getAllStats();
});

/// Provider for OpenRouter balance
final openRouterBalanceProvider = FutureProvider<OpenRouterBalance?>((
  ref,
) async {
  final service = await ref.watch(asyncOpenRouterServiceProvider.future);
  if (service == null || service.isFreeTier) return null;

  // The balance card owns failure diagnostics and explicit refresh. Automatic
  // retries would keep a classified failure in loading instead of that state.
  return service.getBalance();
}, retry: (_, _) => null);
