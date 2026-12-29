// SPDX-License-Identifier: MIT
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../api/openrouter/openrouter_client.dart';

enum ProviderReplayKind {
  none,
  openRouterReasoningDetails,
  codexEncryptedReasoning,
}

enum PromptCacheRoute {
  anthropicExplicit,
  geminiExplicit,
  implicitPrefix,
  codexKey,
  none,
}

/// Describes which loop, replay, and cache features a model can support.
class ModelCapabilityProfile {
  const ModelCapabilityProfile({
    required this.supportsTools,
    required this.supportsServerWebSearch,
    required this.supportsVision,
    required this.replayKind,
    required this.contextLength,
    this.maxOutputTokens,
    required this.cacheRoute,
  });
  final bool supportsTools;
  final bool supportsServerWebSearch;
  final bool supportsVision;
  final ProviderReplayKind replayKind;
  final int contextLength;
  final int? maxOutputTokens;
  final PromptCacheRoute cacheRoute;
}

abstract interface class AgentModelResolver {
  Future<AgentModelService?> serviceFor(UnifiedModel model);
  ModelCapabilityProfile profileFor(UnifiedModel model);
  Future<UnifiedModel?> fallbackFor(UnifiedModel model);
}
