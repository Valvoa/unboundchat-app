// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/models/data/repositories/model_repository.dart';
import '../api/openrouter_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Wraps OpenRouter pricing/usage queries for the agent harness.
///
/// The pricing-usage scenario uses [fetchAccountUsage] to compare what
/// OpenRouter reports against what the local CostEvents ledger sums to —
/// any divergence is filed as a finding for the user to investigate.
///
/// Returns structured maps (not the raw [OpenRouterBalance] / [GenerationInfo]
/// classes) so the JSON-RPC bridge can serialize them straight through.
class UsageHandler {
  UsageHandler({required this.container});
  final ProviderContainer container;

  /// Resolves the active OpenRouter service (paid key preferred, free-tier
  /// proxy as fallback). Returns a structured error if neither is available
  /// instead of throwing — the agent treats this as a finding to file, not
  /// a scenario abort.
  Future<OpenRouterService?> _service() async {
    return await container.read(asyncOpenRouterServiceProvider.future);
  }

  /// Fetch OpenRouter account balance + usage rollups.
  ///
  /// Mirrors the same code path the subscription/usage UI uses, so any bug
  /// in [OpenRouterService.getBalance] surfaces here too.
  Future<Map<String, dynamic>> fetchAccountUsage() async {
    final svc = await _service();
    if (svc == null) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessBlocked,
        fields: {
          'operation': LogValue.token('account_usage'),
          'phase': LogValue.token('service_unavailable'),
        },
      );
      return {'available': false, 'reason': 'no_provider_configured'};
    }
    if (svc.isFreeTier) {
      return {'available': false, 'reason': 'free_tier', 'isFreeTier': true};
    }
    try {
      final balance = await svc.getBalance();
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('account_usage'),
          'usage': LogValue.ratio(balance.usage),
          if (balance.limit != null) 'limit': LogValue.ratio(balance.limit!),
          if (balance.limitRemaining != null)
            'remaining': LogValue.ratio(balance.limitRemaining!),
        },
      );
      return {
        'available': true,
        'isFreeTier': balance.isFreeTier,
        'label': balance.label,
        'limit': balance.limit,
        'limitRemaining': balance.limitRemaining,
        'availableBalance': balance.availableBalance,
        'usage': balance.usage,
        'usageDaily': balance.usageDaily,
        'usageWeekly': balance.usageWeekly,
        'usageMonthly': balance.usageMonthly,
      };
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessFailed,
        fields: {'operation': LogValue.token('account_usage')},
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      return {
        'available': false,
        'reason': 'request_failed',
        'error': e.toString(),
      };
    }
  }

  /// Fetch generation cost/metadata for a single OpenRouter generation.
  /// Returns `{available: false}` for free tier or 404.
  Future<Map<String, dynamic>> fetchGenerationInfo(String generationId) async {
    final svc = await _service();
    if (svc == null || svc.isFreeTier) {
      return {
        'available': false,
        'reason': svc == null ? 'no_provider_configured' : 'free_tier',
      };
    }
    try {
      final info = await svc.getGenerationInfo(generationId);
      if (info == null) {
        return {'available': false, 'reason': 'not_found'};
      }
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('generation_info'),
          'modelId': LogValue.token(info.model),
          'totalCost': LogValue.ratio(info.totalCost),
        },
      );
      return {
        'available': true,
        'id': info.id,
        'upstreamId': info.upstreamId,
        'totalCost': info.totalCost,
        'cacheDiscount': info.cacheDiscount,
        'model': info.model,
        'providerName': info.providerName,
        'promptTokens': info.promptTokens,
        'completionTokens': info.completionTokens,
        'nativeCachedTokens': info.nativeCachedTokens,
        'numSearchResults': info.numSearchResults,
        'latencyMs': info.latencyMs,
        'generationTimeMs': info.generationTimeMs,
        'finishReason': info.finishReason,
        'cancelled': info.cancelled,
        'createdAt': info.createdAt?.toIso8601String(),
      };
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessFailed,
        fields: {'operation': LogValue.token('generation_info')},
        error: e,
        stackTrace: st,
        localErrorDetail: true,
      );
      return {
        'available': false,
        'reason': 'request_failed',
        'error': e.toString(),
      };
    }
  }
}
