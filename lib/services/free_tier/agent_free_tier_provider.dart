// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/chat/presentation/providers/chat_engine_ports.dart';
import '../../features/e2e/data/e2e_gateway_providers.dart';
import '../../features/models/data/repositories/model_repository.dart'
    show selectedModelKeyProvider, ApiProviderType;
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';
import '../subscription/subscription_providers.dart';

/// Local-only bootstrap. Do not initialize topology refresh or relay clients.
final savedFreeTierAgentPresenceProvider = FutureProvider<bool>((ref) async {
  final db = ref.watch(databaseProvider);
  final store = ref.watch(hermesE2eGatewayStoreProvider);
  try {
    final simple = await (db.select(db.hermesGatewayAccounts)..limit(1)).get();
    if (simple.isNotEmpty) return true;
    return (await store.gateways()).isNotEmpty;
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.authFreeTierStatusFailed,
      fields: {'phase': LogValue.token('saved_agent_presence')},
      error: error,
      stackTrace: stackTrace,
    );
    // A failed local read preserves the pre-agent free-tier behaviour.
    return false;
  }
});

/// Session-local settled evidence survives temporary catalog unavailability.
/// A partition change starts again from that partition's saved local rows.
final freeTierAgentAddedProvider =
    AsyncNotifierProvider<FreeTierAgentAdded, bool>(FreeTierAgentAdded.new);

/// Observe data changes as well as the initial asynchronous bootstrap.
Future<bool> watchFreeTierAgentAdded(Ref ref) =>
    ref.watch(freeTierAgentAddedProvider.selectAsync((added) => added));

/// Owns local bootstrap until a ready catalog supplies session evidence.
class FreeTierAgentAdded extends AsyncNotifier<bool> {
  bool? _settled;

  @override
  Future<bool> build() async {
    ref.watch(localDataIdentityProvider);
    _settled = null;
    ref.listen(chatEngineCatalogProvider, (_, next) {
      final catalog = next.asData?.value;
      if (catalog == null || catalog.state != ChatEngineCatalogState.ready) {
        // Catalog owners report read failures; unknown does not revoke evidence.
        return;
      }
      _settled = catalog.agents.isNotEmpty;
      state = AsyncData(_settled!);
    }, fireImmediately: true);
    if (_settled case final bool settled) return settled;
    try {
      final saved = await ref.watch(savedFreeTierAgentPresenceProvider.future);
      return _settled ?? saved;
    } catch (_) {
      // The saved-row owner reports failures; a ready catalog is authoritative.
      if (_settled case final bool settled) return settled;
      return false;
    }
  }
}

/// A saved selection remains meaningful after the free catalog is withheld.
final freeTierSelectedOpenRouterProvider = Provider<bool>((ref) {
  final key = ref.watch(selectedModelKeyProvider);
  return key?.split(':').first.toLowerCase() ==
      ApiProviderType.openRouter.name.toLowerCase();
});

/// Old OpenRouter chats need their own key while the free route is disabled.
/// Other provider keys, self-hosted endpoints, Pro and Apple retain their rules.
final freeTierOffWithAgentProvider = FutureProvider<bool>((ref) async {
  if (!AppConfig.kServerFreeTierEnabled) return false;
  if (ref.watch(entitlementAccessProvider).pro == EntitlementDecision.granted) {
    return false;
  }
  final configured = await ref.watch(configuredProvidersProvider.future);
  if (configured.contains(ApiProvider.openRouter)) return false;
  return watchFreeTierAgentAdded(ref);
});

/// Shared content-free trace for quota presentation and free-route admission.
void traceFreeTierStatus(
  String phase, {
  required bool visible,
  EntitlementDecision? proAccess,
  bool agentAdded = false,
}) {
  AppLogger.instance.event(
    LogEvents.authFreeTierStatusTrace,
    fields: {
      'phase': LogValue.token(phase),
      if (proAccess != null) 'proAccess': LogValue.name(proAccess),
      'visible': LogValue.flag(visible),
      if (agentAdded) 'reason': LogValue.token('agent_connected'),
    },
  );
}
