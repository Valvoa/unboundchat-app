// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../domain/agent_memory.dart';
import '../../domain/agent_memory_relevance_scorer.dart';
import '../repositories/agent_memory_repository.dart';

final agentMemoryRelevanceScorerProvider = Provider<AgentMemoryRelevanceScorer>(
  (ref) => const LexicalRelevanceScorer(),
);

final agentMemoryRepositoryProvider = Provider<AgentMemoryRepository>((ref) {
  return AgentMemoryRepository.withScorer(
    ref.watch(databaseProvider),
    syncQueueManager: ref.watch(syncQueueManagerProvider),
    relevanceScorer: ref.watch(agentMemoryRelevanceScorerProvider),
  );
});

final agentMemoriesProvider = StreamProvider.autoDispose
    .family<List<AgentMemory>, AgentMemoryFilter>((ref, filter) {
      return ref.watch(agentMemoryRepositoryProvider).watchMemories(filter);
    });

final agentMemoryHydrationProvider =
    FutureProvider.family<
      List<AgentMemoryHydrationEntry>,
      AgentMemoryHydrationRequest
    >((ref, request) {
      return ref
          .watch(agentMemoryRepositoryProvider)
          .hydrateForAgent(
            request.scope,
            request.limits,
            relevanceQuery: request.relevanceQuery,
          );
    });

final agentMemoryActionsProvider = Provider<AgentMemoryActions>((ref) {
  return AgentMemoryController(ref.watch(agentMemoryRepositoryProvider));
});

abstract class AgentMemoryActions {
  Future<AgentMemory> createApprovedMemory(
    AgentMemoryDraft draft, {
    String actor,
  });

  Future<AgentMemory?> updateMemory(
    String uuid,
    AgentMemoryPatch patch, {
    String actor,
  });

  Future<bool> softDeleteMemory(String uuid, {String actor});

  Future<bool> restoreMemory(String uuid, {String actor});

  Future<String> exportMemories(
    AgentMemoryExportFormat format,
    AgentMemoryFilter filter,
  );
}

class AgentMemoryController implements AgentMemoryActions {
  const AgentMemoryController(this._repository);

  final AgentMemoryRepository _repository;

  @override
  Future<AgentMemory> createApprovedMemory(
    AgentMemoryDraft draft, {
    String actor = 'user',
  }) {
    return _repository.createApprovedMemory(draft, actor: actor);
  }

  @override
  Future<AgentMemory?> updateMemory(
    String uuid,
    AgentMemoryPatch patch, {
    String actor = 'user',
  }) {
    return _repository.updateMemory(uuid, patch, actor: actor);
  }

  @override
  Future<bool> softDeleteMemory(String uuid, {String actor = 'user'}) {
    return _repository.softDeleteMemory(uuid, actor: actor);
  }

  @override
  Future<bool> restoreMemory(String uuid, {String actor = 'user'}) {
    return _repository.restoreMemory(uuid, actor: actor);
  }

  @override
  Future<String> exportMemories(
    AgentMemoryExportFormat format,
    AgentMemoryFilter filter,
  ) {
    return _repository.exportMemories(format, filter);
  }
}
