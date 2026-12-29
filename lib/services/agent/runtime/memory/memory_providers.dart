// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../services/sync/sync_providers.dart';
import '../contracts/run_context_registry.dart';
import 'memory_tool.dart';

final memoryRepositoryProvider = Provider<MemoryRepository>((ref) {
  return DriftMemoryRepository(
    ref.watch(databaseProvider),
    ref.watch(syncQueueManagerProvider),
  );
});

final runtimeMemoryCapabilityProvider = Provider<RuntimeMemoryCapability>((
  ref,
) {
  return RuntimeMemoryCapability(
    ref.watch(memoryRepositoryProvider),
    ref.watch(runtimeRunContextRegistryProvider),
  );
});
