// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import '../../../../core/local_data/identity_pinned_reader.dart';

import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/self_hosted/data/providers/self_hosted_providers.dart';
import '../../../api/codex_service.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../contracts/model_call.dart';
import 'fallback_model_resolver.dart';
import 'plain_model_services.dart';
import 'self_hosted_agent_model_service.dart';

/// Resolves the model's installed provider without changing legacy routing.
class AgentModelResolverImpl implements AgentModelResolver {
  const AgentModelResolverImpl(this.ref, {this.reader});
  final Ref ref;
  final IdentityPinnedReader? reader;

  T _read<T>(ProviderListenable<T> provider) =>
      reader == null ? ref.read(provider) : reader!.read(provider);

  Future<T> _readFuture<T>(FutureProvider<T> provider) =>
      reader == null ? ref.read(provider.future) : reader!.readFuture(provider);

  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async {
    switch (model.provider) {
      case ApiProviderType.openRouter:
        return _readFuture(asyncOpenRouterServiceProvider);
      case ApiProviderType.chatGpt:
        return _readFuture(asyncCodexServiceProvider);
      case ApiProviderType.openAi:
        final service = await _readFuture(asyncOpenAIServiceProvider);
        return service == null ? null : OpenAiPlainModelService(service);
      case ApiProviderType.google:
        final service = await _readFuture(asyncGeminiServiceProvider);
        return service == null ? null : GeminiPlainModelService(service);
      case ApiProviderType.selfHosted:
        final slash = model.id.indexOf('/');
        if (slash <= 0) return null;
        final service = await _readFuture(
          selfHostedServiceProvider(model.id.substring(0, slash)),
        );
        return service == null ? null : SelfHostedAgentModelService(service);
    }
  }

  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) {
    // The proxy does not advertise a reliable tool transport. A known free
    // service stays on the plain path even if catalog metadata says tools.
    final freeProxy =
        model.provider == ApiProviderType.openRouter &&
        (_read(asyncOpenRouterServiceProvider).value?.isFreeTier ?? true);
    final tools =
        model.supportsTools &&
        !freeProxy &&
        model.provider != ApiProviderType.openAi &&
        model.provider != ApiProviderType.google;
    final route = switch (model.provider) {
      ApiProviderType.openRouter when model.id.startsWith('anthropic/') =>
        PromptCacheRoute.anthropicExplicit,
      ApiProviderType.openRouter when model.id.startsWith('google/') =>
        PromptCacheRoute.geminiExplicit,
      ApiProviderType.openRouter => PromptCacheRoute.implicitPrefix,
      ApiProviderType.chatGpt => PromptCacheRoute.codexKey,
      ApiProviderType.openAi => PromptCacheRoute.implicitPrefix,
      _ => PromptCacheRoute.none,
    };
    return ModelCapabilityProfile(
      supportsTools: tools,
      supportsServerWebSearch:
          tools &&
          (model.provider == ApiProviderType.openRouter ||
              model.provider == ApiProviderType.chatGpt),
      supportsVision: model.supportsVision,
      replayKind: switch (model.provider) {
        ApiProviderType.openRouter =>
          ProviderReplayKind.openRouterReasoningDetails,
        ApiProviderType.chatGpt => ProviderReplayKind.codexEncryptedReasoning,
        _ => ProviderReplayKind.none,
      },
      contextLength: model.contextLength ?? 128000,
      cacheRoute: route,
    );
  }

  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) =>
      FallbackModelResolver(ref, reader: reader).fallbackFor(model);
}
